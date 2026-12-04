package com.clipulse.android.ui.settings

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.clipulse.android.data.model.SettingsSnapshot
import com.clipulse.android.data.model.UserIdentity
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.EndReason
import com.clipulse.android.data.remote.OAuthDeepLinkNoticeReason
import com.clipulse.android.data.remote.SessionContext
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.remote.WebhookTestResult
import com.clipulse.android.data.session.SessionLifecycle
import com.clipulse.android.di.ApplicationScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import javax.inject.Inject
import com.clipulse.android.ui.common.BrowserTrip
import com.clipulse.android.ui.common.UiError

data class SettingsUiState(
    val userName: String? = null,
    val userEmail: String? = null,
    val tier: String = "free",
    val settings: SettingsSnapshot? = null,
    val isLoading: Boolean = true,
    val deleteError: UiError? = null,
    val webhookEnabled: Boolean = false,
    val webhookUrl: String? = null,
    val webhookFilterSeverities: List<String> = emptyList(),
    val webhookFilterTypes: List<String> = emptyList(),
    val isDemoMode: Boolean = false,
    val linkedIdentities: List<UserIdentity> = emptyList(),
    val isLinkingIdentity: Boolean = false,
    /** A link has just opened the browser: the rows wait. */
    val browserOpening: Boolean = false,
    val linkIdentityError: UiError? = null,
    /** How a link's browser trip ended that brought no code back; gone with the next link or unlink. */
    val linkNotice: OAuthDeepLinkNoticeReason? = null,
    /** One message for the settings and webhook controls, shown once as a snackbar. */
    val notice: SettingsNotice? = null,
)

/**
 * A [message] with its own [id]: two equal outcomes in a row (two sent tests, two failed saves
 * offline) are two notices, each shown, and acknowledging one never clears the next.
 */
data class SettingsNotice(val id: Int, val message: SettingsMessage)

/** What a settings or webhook action reports (it used to fail, or be skipped, silently). */
sealed class SettingsMessage {
    data class LoadFailed(val cause: UiError) : SettingsMessage()
    data class SaveFailed(val cause: UiError) : SettingsMessage()
    data object WebhookTestSent : SettingsMessage()
    data object WebhookTestNotConfigured : SettingsMessage()
    data object WebhookTestFiltered : SettingsMessage()
    data class WebhookTestFailed(val cause: UiError) : SettingsMessage()
}

/**
 * Settings for ONE session: the one current when the view model was created ([owner]).
 * Every call it makes, destructive ones included, runs for that session and ends only that
 * session (`endIfCurrent(owner)`): if another account has signed in by the time a queued
 * tap runs, the tap does nothing to it. The gate drops this view model when the session
 * changes, but asynchronously, so the ownership check cannot rely on that.
 */
@HiltViewModel
class SettingsViewModel @Inject constructor(
    private val supabase: SupabaseClient,
    private val tokenStore: TokenStore,
    private val lifecycle: SessionLifecycle,
    @ApplicationScope private val appScope: CoroutineScope,
) : ViewModel() {

    /** The session this screen belongs to; null if it opened with none (it then does nothing). */
    private val owner: SessionContext? = tokenStore.snapshot()
    private val isDemo = owner?.isDemo == true

    private val _state = MutableStateFlow(
        SettingsUiState(
            // Demo mode's name is copy, rendered by SettingsScreen in the app's language.
            userName = if (isDemo) null else tokenStore.userName,
            userEmail = if (isDemo) "demo@clipulse.app" else tokenStore.userEmail,
            isDemoMode = isDemo,
        )
    )
    val state: StateFlow<SettingsUiState> = _state

    /**
     * Every write to the account's settings goes through this, one at a time and in tap order
     * (the lock is fair): two quick chip taps, or Save and Test, used to race, and the server
     * could keep the older one.
     */
    private val writes = Mutex()

    // ── Edits and reloads (main thread only) ──
    //
    // The screen shows a setting from the server's answer, except the filter chips, which change
    // at once when tapped. One rule keeps that true with writes queued on [writes]:
    //  - a reload's answer is applied only if no edit was in flight when it started, none has
    //    started since (its answer may predate them), and no newer reload was applied;
    //  - when the last edit in flight finishes, one reload runs if the server may hold
    //    something the screen does not show yet ([needsReload]).
    // So two quick edits make one reload after both; an edit queued behind another is never
    // covered by the first one's reload; a reload skipped because of an edit that then failed
    // is replaced; and an older answer never covers a newer one.

    /** Edits started and not finished. */
    private var editsInFlight = 0

    /** Edits started so far. */
    private var editSeq = 0

    /** Reloads started so far, and the newest whose answer was applied. */
    private var loadSeq = 0
    private var appliedLoad = 0

    /** The server may hold something the screen does not show (true until the first load). */
    private var needsReload = true

    /**
     * A load has answered (applied, or failed while current). [SettingsUiState.isLoading] is the
     * first load's spinner: only that clears it, never a later reload (the field is shared with
     * account deletion's spinner).
     */
    private var firstLoadDone = false

    /** Chip taps so far: a failed chip write rolls back only if no newer tap came after it. */
    private var filterRevision = 0
    private var noticeId = 0

    private fun editStarted() {
        editsInFlight++
        editSeq++
    }

    /** [changedServer]: the edit wrote something whose effect the screen learns only by reloading. */
    private fun editFinished(changedServer: Boolean) {
        editsInFlight--
        if (changedServer) needsReload = true
        if (editsInFlight == 0 && needsReload) loadSettings()
    }

    /** The webhook filter the server holds, as last read or written; a failed write goes back to it. */
    private var confirmedFilter: Pair<List<String>, List<String>> = emptyList<String>() to emptyList()

    init {
        loadSettings()
        refreshLinkedIdentities()
    }

    /** The screen is done with notice [id]; forget it unless a newer one replaced it meanwhile. */
    fun noticeShown(id: Int) {
        if (_state.value.notice?.id == id) _state.value = _state.value.copy(notice = null)
    }

    private fun report(message: SettingsMessage) {
        _state.value = _state.value.copy(notice = SettingsNotice(++noticeId, message))
    }

    // ── Identity linking ─────────────────────────────

    fun refreshLinkedIdentities() {
        val session = owner?.takeIf { !it.isDemo } ?: return
        viewModelScope.launch {
            try {
                val list = supabase.userIdentities(session)
                _state.value = _state.value.copy(linkedIdentities = list)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // Non-fatal — surface via linkIdentityError if something important failed
                showLinkError(UiError.action(UiError.Action.LoadLinkedAccounts, e))
            }
        }
    }

    /** What the last link or unlink ran into (null: nothing), in place of any message before it. */
    private fun showLinkError(error: UiError?) {
        _state.value = _state.value.copy(linkIdentityError = error, linkNotice = null)
    }

    /** A link between its tap and its URL (main thread only). */
    private var linkStarting = false

    /** From the browser opening until this screen is in front again. */
    private val trip = BrowserTrip(viewModelScope) { _state.value = _state.value.copy(browserOpening = it) }

    /** Settings is in front: no browser covers it. */
    fun screenResumed() = trip.ended()

    /**
     * Start a link-identity flow: fetch authorize URL, persist pending-flow record to survive
     * process death during the browser round-trip. Returns the URL to open, or null on error
     * or when the session ended meanwhile.
     * A second tap while one is starting, or before the browser covers this screen, also gets
     * null, as on the sign-in form (LoginViewModel.startOAuthLogin): the server would refuse
     * the first tab's code.
     */
    suspend fun startLinkIdentity(provider: String): String? {
        if (linkStarting || _state.value.browserOpening) return null
        linkStarting = true
        showLinkError(null)
        return try {
            val session = owner ?: throw ApiError.TokenExpired
            val (url, verifier) = supabase.linkIdentityAuthorizeUrl(provider, session)
            val saved = tokenStore.savePendingOAuthFlow(
                TokenStore.PendingOAuthFlow(
                    kind = "link",
                    provider = provider,
                    codeVerifier = verifier,
                    createdAt = System.currentTimeMillis(),
                    // The callback completes the link for this session only.
                    sessionId = session.sessionId,
                )
            )
            if (saved) trip.started()
            url.takeIf { saved }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            showLinkError(UiError.action(UiError.Action.StartLink, e))
            null
        } finally {
            linkStarting = false
        }
    }

    /** Exchanges and unlinks out: the rows are busy while there is one (main thread only). */
    private var linkWork = 0

    /** Link exchanges started so far: an older one's failure says nothing once a newer one started. */
    private var linkExchanges = 0

    /** Notices shown so far: a check that outlasts its own notice leaves the next one alone. */
    private var linkNotices = 0

    private fun linkWorkStarted() {
        linkWork++
        _state.value = _state.value.copy(isLinkingIdentity = true)
        showLinkError(null)
    }

    private fun linkWorkFinished() {
        linkWork--
        _state.value = _state.value.copy(isLinkingIdentity = linkWork > 0)
    }

    /**
     * Completes a link for the session the flow belongs to ([sessionId], bound when
     * the flow was claimed). Ignored if that is not this screen's session, or the flow could
     * not be bound to one (null).
     */
    fun completeLinkIdentity(code: String, codeVerifier: String, sessionId: String?) {
        if (sessionId == null || sessionId != owner?.sessionId) return
        val shown = _state.value.linkedIdentities
        val mine = ++linkExchanges
        viewModelScope.launch {
            linkWorkStarted()
            try {
                supabase.exchangeOAuthCodeForLink(code, codeVerifier, sessionId)
                val list = supabase.userIdentities(tokenStore.snapshotIfCurrent(sessionId) ?: throw ApiError.SessionSuperseded)
                _state.value = _state.value.copy(linkedIdentities = list)
                // An older link's callback may have ended badly while this one was out.
                showLinkError(null)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val linked = linkedAfterAll(sessionId, shown)
                if (mine == linkExchanges) showLinkError(if (linked) null else UiError.action(UiError.Action.Link, e))
            } finally {
                linkWorkFinished()
            }
        }
    }

    /** A link's browser trip brought no code back: says so, unless the account is linked after all. */
    fun linkTripEnded(reason: OAuthDeepLinkNoticeReason) {
        val shown = _state.value.linkedIdentities
        val mine = ++linkNotices
        _state.value = _state.value.copy(linkIdentityError = null, linkNotice = reason)
        val session = owner?.takeIf { !it.isDemo } ?: return
        if (reason == OAuthDeepLinkNoticeReason.CANCELLED) return
        viewModelScope.launch {
            val linked = linkedAfterAll(session.sessionId, shown)
            if (linked && mine == linkNotices) _state.value = _state.value.copy(linkNotice = null)
        }
    }

    /** The screen went away: [SettingsUiState.linkNotice] is not shown again when it comes back. */
    fun forgetLinkNotice() {
        _state.value = _state.value.copy(linkNotice = null)
    }

    /**
     * After a link that failed on this phone: reads the identities again, and returns whether
     * there is one the screen did not show before ([shown]), so the link was made.
     *
     * Supabase Auth adds the identity when the provider comes back, before it redirects with
     * the code (supabase/auth external.go). It stays when the code is then refused (an older
     * tab's) or its exchange is lost, and linking it again only brings `identity_already_exists`
     * and no code. Without this read the row would say "not linked", with no way to unlink it,
     * until the app starts again. An empty [shown] was never loaded and proves nothing.
     */
    private suspend fun linkedAfterAll(sessionId: String, shown: List<UserIdentity>): Boolean {
        val list = try {
            supabase.userIdentities(tokenStore.snapshotIfCurrent(sessionId) ?: return false)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return false
        }
        _state.value = _state.value.copy(linkedIdentities = list)
        return shown.isNotEmpty() && list.any { identity -> shown.none { it.id == identity.id } }
    }

    fun unlinkIdentity(identity: UserIdentity) {
        val session = owner ?: return
        viewModelScope.launch {
            linkWorkStarted()
            try {
                supabase.unlinkIdentity(identity.id, session)
                val list = supabase.userIdentities(session)
                _state.value = _state.value.copy(linkedIdentities = list)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                showLinkError(UiError.action(UiError.Action.Unlink, e))
            } finally {
                linkWorkFinished()
            }
        }
    }

    /**
     * Reads the account's settings and applies the answer under the rule above. An answer that
     * is not current is a no-op, tier and spinner included. A current failure is reported only
     * while the screen has no settings: otherwise a reload follows an edit that has already
     * reported its own outcome, which a failed reload must not cover.
     */
    private fun loadSettings() {
        // Demo mode has no account settings: leaving `settings` null keeps the notification
        // and threshold cards, which only edit a real account, off the screen.
        val session = owner
        if (session == null || session.isDemo) {
            _state.value = _state.value.copy(tier = "free", isLoading = false)
            return
        }
        // Only called with no edit in flight (init, and editFinished at zero), so an edit
        // started since is what makes the answer stale.
        val load = ++loadSeq
        val editsAtStart = editSeq
        viewModelScope.launch {
            try {
                val tier = supabase.serverTier(session)
                val settings = supabase.settings(session)
                // load > appliedLoad is defensive: an older reload also has an older editSeq.
                if (editsAtStart != editSeq || load <= appliedLoad) return@launch
                appliedLoad = load
                needsReload = false
                val filter = settings.webhookEventFilter
                confirmedFilter = (filter?.severities ?: emptyList()) to (filter?.types ?: emptyList())
                val spinner = if (firstLoadDone) _state.value.isLoading else false
                firstLoadDone = true
                _state.value = _state.value.copy(
                    tier = tier,
                    isLoading = spinner,
                    settings = settings,
                    webhookEnabled = settings.webhookEnabled,
                    webhookUrl = settings.webhookUrl,
                    webhookFilterSeverities = confirmedFilter.first,
                    webhookFilterTypes = confirmedFilter.second,
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (editsAtStart != editSeq || load <= appliedLoad) return@launch
                if (!firstLoadDone) {
                    firstLoadDone = true
                    _state.value = _state.value.copy(isLoading = false)
                }
                // Only while the screen has no settings and nothing else waits to be shown: an
                // edit's own outcome (a sent test, a failed save) matters more than the reload
                // that followed it, and the single notice slot would lose it.
                if (_state.value.settings == null && _state.value.notice == null) {
                    UiError.from(e)?.let { report(SettingsMessage.LoadFailed(it)) }
                }
            }
        }
    }

    /**
     * Writes one setting, then reloads so the screen shows what the server holds. A failed
     * write is reported and not reloaded: the screen changes a setting only from the server's
     * answer, so it still shows the old value.
     */
    fun updateSetting(key: String, value: Any) {
        // Demo mode has no account settings (the screen shows no controls for them).
        val session = owner?.takeIf { !it.isDemo } ?: return
        editStarted()
        viewModelScope.launch {
            var saved = false
            try {
                val patch = org.json.JSONObject().apply { put(key, value) }
                writes.withLock { supabase.updateSettings(patch, session) }
                saved = true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                UiError.from(e)?.let { report(SettingsMessage.SaveFailed(it)) }
            } finally {
                editFinished(changedServer = saved)
            }
        }
    }

    /**
     * The Test button: saves [url], then, only if that worked, sends a test alert and says
     * what happened (sent, not sent and why, or failed). Both run in one turn of [writes], so
     * the test cannot overtake the save of the URL it is meant to test, nor another edit
     * slip between them. They used to start at the same moment.
     */
    fun saveAndTestWebhook(url: String) {
        val session = owner?.takeIf { !it.isDemo } ?: return
        editStarted()
        viewModelScope.launch {
            var saved = false
            try {
                saved = writes.withLock {
                    try {
                        val patch = org.json.JSONObject().apply { put("webhook_url", url) }
                        supabase.updateSettings(patch, session)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        UiError.from(e)?.let { report(SettingsMessage.SaveFailed(it)) }
                        return@withLock false
                    }
                    val result = try {
                        supabase.testWebhook(session)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        UiError.from(e)?.let { report(SettingsMessage.WebhookTestFailed(it)) }
                        return@withLock true
                    }
                    report(
                        when (result) {
                            WebhookTestResult.Sent -> SettingsMessage.WebhookTestSent
                            WebhookTestResult.NotConfigured -> SettingsMessage.WebhookTestNotConfigured
                            WebhookTestResult.Filtered -> SettingsMessage.WebhookTestFiltered
                            WebhookTestResult.NotSent -> SettingsMessage.WebhookTestFailed(UiError.Unknown(null))
                        }
                    )
                    true
                }
            } finally {
                // A saved URL is shown from the server's answer; one that could not be saved
                // changed nothing there.
                editFinished(changedServer = saved)
            }
        }
    }

    /**
     * Ends demo mode through the same transition as any other end, for this screen's demo
     * session only; the lifecycle empties the repository's demo rows. Navigation follows the
     * session state, not this call.
     */
    fun exitDemoMode() {
        val demo = owner?.takeIf { it.isDemo } ?: return
        supabase.clearDemoState()
        appScope.launch {
            lifecycle.endIfCurrent(demo.sessionId, EndReason.DemoExit)
        }
    }

    fun toggleWebhookFilterSeverity(severity: String) {
        if (owner == null || isDemo) return
        val current = _state.value.webhookFilterSeverities.toMutableList()
        if (current.contains(severity)) current.remove(severity) else current.add(severity)
        _state.value = _state.value.copy(webhookFilterSeverities = current)
        pushWebhookFilter(current, _state.value.webhookFilterTypes)
    }

    fun toggleWebhookFilterType(type: String) {
        if (owner == null || isDemo) return
        val current = _state.value.webhookFilterTypes.toMutableList()
        if (current.contains(type)) current.remove(type) else current.add(type)
        _state.value = _state.value.copy(webhookFilterTypes = current)
        pushWebhookFilter(_state.value.webhookFilterSeverities, current)
    }

    /**
     * Writes the chips as they are now. The chips change at once; if the write fails, they go
     * back to what the server holds, unless a newer tap came after this one (its write carries
     * this change too, and settles the chips).
     */
    private fun pushWebhookFilter(severities: List<String>, types: List<String>) {
        val session = owner?.takeIf { !it.isDemo } ?: return
        editStarted()
        val edit = ++filterRevision
        viewModelScope.launch {
            try {
                val filterJson = org.json.JSONObject().apply {
                    if (severities.isNotEmpty()) put("severities", org.json.JSONArray(severities))
                    if (types.isNotEmpty()) put("types", org.json.JSONArray(types))
                }
                val patch = org.json.JSONObject().apply {
                    put("webhook_event_filter", if (severities.isEmpty() && types.isEmpty()) org.json.JSONObject.NULL else filterJson)
                }
                writes.withLock {
                    supabase.updateSettings(patch, session)
                    // Written in tap order, so the server now holds this filter.
                    confirmedFilter = severities to types
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (edit == filterRevision) {
                    _state.value = _state.value.copy(
                        webhookFilterSeverities = confirmedFilter.first,
                        webhookFilterTypes = confirmedFilter.second,
                    )
                }
                UiError.from(e)?.let { report(SettingsMessage.SaveFailed(it)) }
            } finally {
                // The chips already show what was written (or were rolled back): a chip write
                // needs no reload of its own.
                editFinished(changedServer = false)
            }
        }
    }

    /**
     * Ends THIS screen's session (never one that signed in since), then ends that session, and
     * only that one, on the server (`scope=local`: the account's other devices stay signed in)
     * with exactly what the end removed: the pair captured in the same commit, so the
     * revocation can never use a rotated pair, half of two pairs, or a later account's. Both
     * run in the app's scope: the session's view models are cleared as soon as the sign-in
     * screen shows. Revoking touches nothing on this device, so it cannot undo a sign-in that
     * happens while it is still running.
     */
    fun signOut() {
        val session = owner?.takeIf { !it.isDemo } ?: return
        appScope.launch {
            val ended = lifecycle.endIfCurrent(session.sessionId, EndReason.UserSignedOut) ?: return@launch
            try {
                supabase.revokeSession(ended)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Best effort: the session has already ended on this phone.
            }
        }
    }

    /**
     * Deletes the account of THIS screen's session. The client only asks the server; once it
     * confirms, the same job ends exactly that session, which deletes what the phone keeps for
     * it. The sign-in screen follows from the session state.
     *
     * The request and the end run in the app's scope, not this screen's: leaving Settings (or
     * the end itself closing it) while the request is out must not leave the phone signed in
     * to an account the server has deleted. This screen only shows the outcome, if it is
     * still there.
     *
     * Bound to the session of the tap: if another account signed in while the request was
     * out, the answer does nothing to it and shows nothing (an answer that arrives after the
     * switch is refused by the client the same way, as a superseded operation, which shows no
     * error).
     *
     * A failed or unconfirmed request causes no deletion-specific teardown on the phone, and
     * is reported. That includes a deletion the server carried out whose answer never arrived:
     * the phone stays signed in until its next request, which the server refuses
     * (`user_not_found`), and that ends the session (D1). The one session end that can happen
     * while the request is out is the client's own: the server definitively refused the
     * session. That session is then over, and it is reported as such, not as a failed deletion.
     */
    fun deleteAccount() {
        val session = owner?.takeIf { !it.isDemo } ?: return
        // The spinner is deletion's from here: a first load still out must not clear it.
        firstLoadDone = true
        viewModelScope.launch {
            _state.value = _state.value.copy(isLoading = true, deleteError = null)
            val deletion = appScope.async {
                supabase.deleteAccount(session)
                lifecycle.endIfCurrent(session.sessionId, EndReason.AccountDeleted)
            }
            try {
                deletion.await()
                _state.value = _state.value.copy(isLoading = false)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(
                    isLoading = false,
                    deleteError = if (e is ApiError.TokenExpired) {
                        UiError.from(e)
                    } else {
                        UiError.action(UiError.Action.DeleteAccount, e)
                    },
                )
            }
        }
    }
}
