package com.clipulse.android.ui.login

import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.OAuthDeepLinkNoticeReason
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.session.SessionLifecycle
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import javax.inject.Inject
import com.clipulse.android.ui.common.BrowserTrip
import com.clipulse.android.ui.common.UiError

data class LoginUiState(
    val isLoading: Boolean = false,
    /** Never together with [browserNotice]: the form shows how the last thing ended. */
    val error: UiError? = null,
    /** How a browser sign-in ended that brought no code back; gone with the next thing the form does. */
    val browserNotice: OAuthDeepLinkNoticeReason? = null,
    /**
     * The session a sign-in on this screen installed. The screen hands it to the gate, which
     * shows the tabs only if it is still the current session. Not a Boolean: "signed in" says
     * nothing about WHICH session, and A -> signed out -> B would look the same as A.
     */
    val completedSessionId: String? = null,
    val showOtpInput: Boolean = false,
    val otpEmail: String = "",
    /** A code was sent to this address and can still be typed: the email form offers the way back to it. */
    val sentCodeEmail: String? = null,
    /** The code form's code replaced an earlier one, which no longer works. */
    val otpResent: Boolean = false,
    /** A browser sign-in has just opened the browser: its button waits. */
    val browserOpening: Boolean = false,
)

/**
 * The sign-in form. It does not restore saved sessions (SessionGateViewModel does, once per
 * session, in the Activity's scope) and never clears credentials: a session ends only through
 * TokenStore.endIfCurrent.
 */
@HiltViewModel
class LoginViewModel internal constructor(
    private val handle: SavedStateHandle,
    private val supabase: SupabaseClient,
    private val tokenStore: TokenStore,
    private val lifecycle: SessionLifecycle,
    private val nowMillis: () -> Long,
) : ViewModel() {
    @Inject
    constructor(
        handle: SavedStateHandle,
        supabase: SupabaseClient,
        tokenStore: TokenStore,
        lifecycle: SessionLifecycle,
    ) : this(handle, supabase, tokenStore, lifecycle, System::currentTimeMillis)

    /**
     * The last code sent, also after Back and after Android dropped this process while the user
     * read the mail ([handle], the saved state): the code in the mailbox still works, and a new
     * one is refused for a minute. Never the code itself or a password. Forgotten when a
     * session starts ([forgetCode]).
     */
    private var sentCode: SentCode? = restoredCode()

    private val _state = MutableStateFlow(initialState())
    val state: StateFlow<LoginUiState> = _state

    private fun restoredCode(): SentCode? {
        val email = handle.get<String>(KEY_CODE_EMAIL) ?: return null
        val code = SentCode(email, handle.get<Long>(KEY_CODE_SENT_AT) ?: 0L)
        // With a session in the store the sign-in finished after this state was saved (the app
        // was in the background, and Android dropped it): the code is spent.
        if (tokenStore.sessionId == null && code.isUsable(nowMillis())) return code
        clearSavedCode()
        return null
    }

    private fun initialState(): LoginUiState {
        val code = sentCode ?: return LoginUiState()
        val open = handle.get<Boolean>(KEY_CODE_FORM) == true
        return LoginUiState(
            showOtpInput = open,
            otpEmail = if (open) code.email else "",
            sentCodeEmail = code.email,
        )
    }

    private fun clearSavedCode() {
        handle.remove<String>(KEY_CODE_EMAIL)
        handle.remove<Long>(KEY_CODE_SENT_AT)
        handle.remove<Boolean>(KEY_CODE_FORM)
    }

    /**
     * A session started, or the code is too old. This view model outlives a sign-in in the
     * Activity's store, so the address would otherwise stay in the saved state.
     */
    private fun forgetCode() {
        sentCode = null
        clearSavedCode()
        _state.value = _state.value.copy(sentCodeEmail = null)
    }

    /** The latest sign-in attempt started here; an older one's result is dropped (main thread only). */
    private var attempt = 0

    /**
     * Counts everything the screen starts: a sign-in (a browser sign-in's code exchange
     * included), a code request, going back, opening the code form again, demo mode, a browser
     * sign-in, a Google account lookup (main thread only). A code request's answer, a Google
     * lookup's failure and a browser's that did not open change the screen only if nothing newer
     * started meanwhile (see [sendOTP], [googleSignInFailed], [startOAuthLogin]): none may
     * reopen the code form, clear another operation's spinner or cover it with an old error.
     */
    private var screenOperation = 0

    /**
     * Runs one sign-in attempt. Only the latest attempt may change the screen: an older one
     * that answers last neither completes nor shows its error. [ApiError.SessionSuperseded]
     * (a newer sign-in won in the client) is not an error.
     *
     * One exception: an attempt whose session is the current one completes even if another
     * started after it. That other one can only be a browser callback that lost (an older
     * flow's, which the server refuses, or one this sign-in had overtaken): a newer sign-in
     * would have kept this session from being installed. Without the exception the form would
     * stay over a signed-in session.
     */
    private fun signIn(work: suspend () -> String) {
        val mine = ++attempt
        ++screenOperation
        _state.value = _state.value.copy(isLoading = true, error = null, browserNotice = null)
        viewModelScope.launch {
            try {
                val sessionId = work()
                if (mine == attempt || sessionId == tokenStore.sessionId) {
                    forgetCode()
                    _state.value = _state.value.copy(isLoading = false, completedSessionId = sessionId)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: ApiError.SessionSuperseded) {
                if (mine == attempt) _state.value = _state.value.copy(isLoading = false)
            } catch (e: Exception) {
                if (mine == attempt) failed(e)
            }
        }
    }

    /** The screen's current operation failed: [e] is what it shows now. */
    private fun failed(e: Exception) {
        _state.value = _state.value.copy(isLoading = false, error = UiError.from(e), browserNotice = null)
    }

    private fun installed(sessionId: String?): String = sessionId ?: throw ApiError.SessionSuperseded

    fun signInWithGoogle(idToken: String, name: String?, email: String?) =
        signIn { installed(supabase.signInWithGoogle(idToken, name, email).sessionId) }

    /** A Google account lookup the screen started; hand it back to [googleSignInFailed]. */
    class GoogleLookup internal constructor(internal val operation: Int)

    /** Call when the Google button starts a Credential Manager lookup (main thread only). */
    fun googleLookupStarted(): GoogleLookup = GoogleLookup(++screenOperation)

    /**
     * A Google sign-in that failed on the device, before our server saw a token: no Google
     * account on it, Play services missing or out of date, an interrupted request. It used to
     * be logged and nothing else, so the button seemed to do nothing. It is shown only if
     * nothing newer started after [lookup]: a lookup can fail late, after the user went on to a
     * code request or a password sign-in, and must not clear that one's spinner or cover it
     * with an old error. Returns false for a cancel (the user's choice: nothing to show or
     * log), true for a failure, shown or not.
     */
    fun googleSignInFailed(lookup: GoogleLookup, e: Exception): Boolean {
        if (e is GetCredentialCancellationException) return false
        if (lookup.operation == screenOperation) failed(e)
        return true
    }

    /**
     * Asks for a code. Refused for asking again too soon, for an address that has a usable code
     * already, it opens the form to type that one: after a stray Back the code in the mailbox
     * could not be typed, and a new one not be had.
     */
    fun sendOTP(email: String) {
        val address = email.trim()
        val earlier = sentCode?.takeIf { it.isFor(address) && it.isUsable(nowMillis()) }
        val mine = ++screenOperation
        // Before launching, as signIn does: on a dispatcher that does not start it at once, a
        // resetOtp() in between must not be followed by a spinner it can never clear.
        _state.value = _state.value.copy(isLoading = true, error = null, browserNotice = null)
        viewModelScope.launch {
            try {
                supabase.sendOTP(address)
                if (mine == screenOperation) {
                    val code = SentCode(address, nowMillis())
                    sentCode = code
                    handle[KEY_CODE_EMAIL] = code.email
                    handle[KEY_CODE_SENT_AT] = code.sentAtMillis
                    _state.value = _state.value.copy(otpResent = earlier != null)
                    openCodeForm(code, error = null)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (mine != screenOperation) return@launch
                if (earlier != null && UiError.from(e) == UiError.RateLimited) {
                    openCodeForm(earlier, UiError.CodeAlreadySent)
                } else {
                    failed(e)
                }
            }
        }
    }

    /** A new code for the address of the code form. The earlier code stops working if one is sent. */
    fun resendOTP() = sendOTP(_state.value.otpEmail)

    /** From the email form back to the code form, for the code sent last; no request. */
    fun openSentCode() {
        val code = sentCode ?: return
        ++screenOperation
        if (code.isUsable(nowMillis())) {
            openCodeForm(code, error = null)
        } else {
            forgetCode()
            _state.value = _state.value.copy(error = UiError.CodeInvalidOrExpired, browserNotice = null)
        }
    }

    private fun openCodeForm(code: SentCode, error: UiError?) {
        handle[KEY_CODE_FORM] = true
        _state.value = _state.value.copy(
            isLoading = false,
            showOtpInput = true,
            otpEmail = code.email,
            sentCodeEmail = code.email,
            error = error,
            browserNotice = null,
        )
    }

    /**
     * Back from the code form to the email form. Nothing else ever turns
     * [LoginUiState.showOtpInput] off, and the form lives in the Activity's view model, so a
     * mistyped address or an expired code could only be escaped by killing the app. The code
     * itself is kept: [openSentCode] goes back to it.
     */
    fun resetOtp() {
        ++screenOperation
        if (sentCode != null) handle[KEY_CODE_FORM] = false
        _state.value = _state.value.copy(
            isLoading = false,
            showOtpInput = false,
            otpEmail = "",
            otpResent = false,
            error = null,
            browserNotice = null,
        )
    }

    fun verifyOTP(code: String) {
        val email = _state.value.otpEmail
        signIn { installed(supabase.verifyOTP(email, code).sessionId) }
    }

    fun signInWithPassword(email: String, password: String) =
        signIn { installed(supabase.signInWithPassword(email, password).sessionId) }

    /** A browser sign-in between its tap and the browser opening (main thread only). */
    private var oauthStarting = false

    /** From the browser opening until this screen is in front again. */
    private val trip = BrowserTrip(viewModelScope) { _state.value = _state.value.copy(browserOpening = it) }

    /** The sign-in screen is in front: no browser covers it. */
    fun screenResumed() = trip.ended()

    /**
     * Start a login OAuth flow: build the Supabase authorize URL and persist the pending-flow
     * record (kind/provider/verifier) so we survive process death during the browser
     * round-trip. The flow starts a new sign-in generation, saved with it: its callback may
     * install a session only if nothing newer started meanwhile. Then [open] gets the URL.
     * Suspends while the store saves the flow on an IO thread, never blocking the main thread
     * on the store's lock.
     *
     * A second tap while one is starting, or before the browser covers this screen
     * ([BrowserTrip]), does nothing: two flows would open two browser tabs, the second
     * overwriting the first's pending record, and the server would refuse the first tab's code.
     *
     * If [open] throws (a phone without a browser, or one that may not open it), the form says
     * that something went wrong. It used to crash the app.
     */
    suspend fun startOAuthLogin(provider: String, open: (String) -> Unit) {
        if (oauthStarting || _state.value.browserOpening) return
        oauthStarting = true
        val mine = ++screenOperation
        _state.value = _state.value.copy(error = null, browserNotice = null)
        try {
            val (url, verifier) = supabase.oauthAuthorizeUrl(provider)
            tokenStore.beginOAuthLogin(
                TokenStore.PendingOAuthFlow(
                    kind = "login",
                    provider = provider,
                    codeVerifier = verifier,
                    createdAt = System.currentTimeMillis(),
                )
            )
            trip.started()
            open(url)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            trip.ended()
            if (mine == screenOperation) failed(e)
        } finally {
            oauthStarting = false
        }
    }

    /** A browser sign-in brought no code back (a cancel, an error). */
    fun browserSignInEnded(reason: OAuthDeepLinkNoticeReason) {
        _state.value = _state.value.copy(error = null, browserNotice = reason)
    }

    /**
     * Exchange an OAuth authorization code obtained via deep link, under the sign-in
     * generation the browser flow started with. A flow that something newer has overtaken
     * (its callback was claimed just before) is not an attempt: counted as one, it would end
     * the spinner of the sign-in that is out, and that one's failure would not be shown.
     */
    fun exchangeOAuthCode(code: String, codeVerifier: String, authGeneration: Long?) {
        if (authGeneration == null || authGeneration != tokenStore.authGeneration) return
        signIn { supabase.exchangeOAuthCode(code, codeVerifier, authGeneration) }
    }

    /**
     * Demo mode is a session of its own, with a synthetic id; it needs no check. Entering it
     * abandons every sign-in still out (their answers install nothing).
     */
    fun enterDemoMode() {
        val mine = ++attempt
        ++screenOperation
        viewModelScope.launch {
            val sessionId = lifecycle.enterDemoMode()
            if (mine == attempt) {
                forgetCode()
                _state.value = _state.value.copy(isLoading = false, error = null, completedSessionId = sessionId)
            }
        }
    }

    internal companion object {
        const val KEY_CODE_EMAIL = "login_code_email"
        const val KEY_CODE_SENT_AT = "login_code_sent_at"
        const val KEY_CODE_FORM = "login_code_form"
    }
}
