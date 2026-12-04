package com.clipulse.android.ui.login

import android.content.Intent
import android.net.Uri
import android.util.Log
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.credentials.CredentialManager
import androidx.credentials.GetCredentialRequest
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.compose.LifecycleResumeEffect
import com.google.android.libraries.identity.googleid.GetGoogleIdOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import com.clipulse.android.MainActivity
import com.clipulse.android.R
import com.clipulse.android.data.remote.OAuthDeepLinkCallback
import com.clipulse.android.data.remote.OAuthDeepLinkNotice
import com.clipulse.android.data.remote.OAuthDeepLinkNoticeReason
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import com.clipulse.android.ui.common.PrivacyPolicyLink
import com.clipulse.android.ui.common.UiError
import com.clipulse.android.ui.common.text
import com.clipulse.android.util.failureSummary

/**
 * The sign-in form, and the spinner while the gate checks a saved session ([restoring]).
 * [onLoggedIn] gets the id of the session a sign-in here installed; the gate ignores it if
 * that session is no longer the current one. This screen never restores a session itself.
 */
@Composable
fun LoginScreen(
    viewModel: LoginViewModel = hiltViewModel(),
    restoring: Boolean = false,
    sessionNotice: UiError? = null,
    loginCallback: OAuthDeepLinkCallback? = null,
    loginNotice: OAuthDeepLinkNotice? = null,
    onLoggedIn: (String) -> Unit,
) {
    val viewModelState by viewModel.state.collectAsState()
    // While the gate checks a saved session, the form is replaced by the spinner.
    val state = if (restoring) viewModelState.copy(isLoading = true) else viewModelState
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    LaunchedEffect(viewModelState.completedSessionId) {
        viewModelState.completedSessionId?.let(onLoggedIn)
    }

    // Handle deep-link OAuth callback (claimed by OAuthCallbackViewModel, with its flow's verifier).
    LaunchedEffect(loginCallback) {
        val cb = loginCallback ?: return@LaunchedEffect
        viewModel.exchangeOAuthCode(cb.code, cb.codeVerifier, cb.authGeneration)
        (context as? MainActivity)?.consumePendingCallback()
    }

    // Surface a non-success deep-link outcome (cancel / error / malformed) as an inline error.
    LaunchedEffect(loginNotice) {
        val notice = loginNotice ?: return@LaunchedEffect
        viewModel.browserSignInEnded(notice.reason)
        (context as? MainActivity)?.consumePendingNotice()
    }

    // Back from the browser, or it never came: the GitHub button works again.
    LifecycleResumeEffect(viewModel) {
        viewModel.screenResumed()
        onPauseOrDispose { }
    }

    // The address survives Android dropping the process while the user reads the mail, as the
    // code form does (LoginViewModel). The password and the code stay out of the saved state.
    var email by rememberSaveable { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var otpCode by remember { mutableStateOf("") }
    var showPasswordLogin by rememberSaveable { mutableStateOf(false) }

    // System Back on the code form returns to the email form, as the button there does. On
    // Android 12+ Back would otherwise only send the app to the background, form and all.
    BackHandler(enabled = state.showOtpInput && !state.isLoading) {
        otpCode = ""
        viewModel.resetOtp()
    }

    Surface(
        modifier = Modifier.fillMaxSize(),
        color = MaterialTheme.colorScheme.background,
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                // enableEdgeToEdge() is on and no parent Scaffold supplies insets for this screen.
                .windowInsetsPadding(WindowInsets.safeDrawing)
                .verticalScroll(rememberScrollState())
                .padding(32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center,
        ) {
            Text(
                stringResource(R.string.app_name),
                style = MaterialTheme.typography.headlineLarge,
                color = MaterialTheme.colorScheme.primary,
            )
            Spacer(Modifier.height(8.dp))
            Text(
                stringResource(R.string.auth_tagline),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
            )
            Spacer(Modifier.height(4.dp))
            // Before an account: nothing shows here without the Mac app.
            Text(
                stringResource(R.string.auth_needs_mac),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
            )
            Spacer(Modifier.height(48.dp))

            if (state.isLoading) {
                CircularProgressIndicator()
                PrivacyPolicyLink()
                return@Column
            }

            state.browserNotice?.let { reason ->
                Text(
                    stringResource(
                        when (reason) {
                            OAuthDeepLinkNoticeReason.CANCELLED -> R.string.oauth_sign_in_cancelled
                            OAuthDeepLinkNoticeReason.FAILED -> R.string.oauth_sign_in_failed
                            OAuthDeepLinkNoticeReason.MALFORMED -> R.string.oauth_sign_in_malformed
                        },
                    ),
                    color = MaterialTheme.colorScheme.error,
                    style = MaterialTheme.typography.bodySmall,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.padding(bottom = 16.dp),
                )
            }

            (state.error ?: sessionNotice)?.let { error ->
                Text(
                    error.text(),
                    color = MaterialTheme.colorScheme.error,
                    style = MaterialTheme.typography.bodySmall,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.padding(bottom = 16.dp),
                )
            }

            if (state.showOtpInput) {
                // OTP verification
                Text(
                    stringResource(
                        if (state.otpResent) R.string.auth_otp_resent_to else R.string.auth_otp_sent_to,
                        state.otpEmail,
                    ),
                    style = MaterialTheme.typography.bodyMedium,
                    textAlign = TextAlign.Center,
                )
                Spacer(Modifier.height(16.dp))
                OutlinedTextField(
                    value = otpCode,
                    onValueChange = { otpCode = it },
                    label = { Text(stringResource(R.string.auth_otp_code_label)) },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(16.dp))
                Button(
                    onClick = { viewModel.verifyOTP(otpCode) },
                    modifier = Modifier.fillMaxWidth(),
                    enabled = otpCode.isNotBlank(),
                ) {
                    Text(stringResource(R.string.verify))
                }
                Spacer(Modifier.height(8.dp))
                TextButton(onClick = {
                    otpCode = ""
                    viewModel.resendOTP()
                }) {
                    Text(stringResource(R.string.auth_resend_code))
                }
                // A mistyped address: back to the email form, which still holds the address as
                // typed and the way back here.
                TextButton(onClick = {
                    otpCode = ""
                    viewModel.resetOtp()
                }) {
                    Text(stringResource(R.string.auth_back_to_email))
                }
            } else if (showPasswordLogin) {
                // Password login
                OutlinedTextField(
                    value = email,
                    onValueChange = { email = it },
                    label = { Text(stringResource(R.string.auth_email_label)) },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email),
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(12.dp))
                OutlinedTextField(
                    value = password,
                    onValueChange = { password = it },
                    label = { Text(stringResource(R.string.auth_password_label)) },
                    visualTransformation = PasswordVisualTransformation(),
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(16.dp))
                Button(
                    onClick = { viewModel.signInWithPassword(email, password) },
                    modifier = Modifier.fillMaxWidth(),
                    enabled = email.isNotBlank() && password.isNotBlank(),
                ) {
                    Text(stringResource(R.string.sign_in_button))
                }
                Spacer(Modifier.height(8.dp))
                TextButton(onClick = { showPasswordLogin = false }) {
                    Text(stringResource(R.string.auth_back_to_email))
                }
            } else {
                // Email OTP flow (primary)
                OutlinedTextField(
                    value = email,
                    onValueChange = { email = it },
                    label = { Text(stringResource(R.string.auth_email_label)) },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email),
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(Modifier.height(16.dp))
                Button(
                    onClick = { viewModel.sendOTP(email) },
                    modifier = Modifier.fillMaxWidth(),
                    enabled = email.contains("@"),
                ) {
                    Text(stringResource(R.string.send_verification_code))
                }
                state.sentCodeEmail?.let { address ->
                    Spacer(Modifier.height(8.dp))
                    TextButton(onClick = viewModel::openSentCode) {
                        Text(stringResource(R.string.auth_enter_sent_code, address), textAlign = TextAlign.Center)
                    }
                }
                Spacer(Modifier.height(24.dp))
                HorizontalDivider()
                Spacer(Modifier.height(24.dp))

                // Google Sign-In via Credential Manager
                OutlinedButton(
                    onClick = {
                        val lookup = viewModel.googleLookupStarted()
                        scope.launch {
                            try {
                                val googleIdOption = GetGoogleIdOption.Builder()
                                    .setFilterByAuthorizedAccounts(false)
                                    .setServerClientId(com.clipulse.android.BuildConfig.GOOGLE_WEB_CLIENT_ID)
                                    .build()
                                val request = GetCredentialRequest.Builder()
                                    .addCredentialOption(googleIdOption)
                                    .build()
                                val credentialManager = CredentialManager.create(context)
                                val result = credentialManager.getCredential(context, request)
                                val credential = result.credential
                                val googleIdToken = GoogleIdTokenCredential.createFrom(credential.data)
                                viewModel.signInWithGoogle(
                                    idToken = googleIdToken.idToken,
                                    name = googleIdToken.displayName,
                                    email = googleIdToken.id,
                                )
                            } catch (e: CancellationException) {
                                throw e   // the screen left composition: not a sign-in failure
                            } catch (e: Exception) {
                                // A cancel in the account picker shows nothing; any other
                                // failure on the device now shows an error on this screen,
                                // unless something newer started after this lookup.
                                if (viewModel.googleSignInFailed(lookup, e)) {
                                    Log.w("LoginScreen", "Google Sign-In failed: ${failureSummary(e)}")
                                }
                            }
                        }
                    },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(stringResource(R.string.sign_in_google))
                }
                Spacer(Modifier.height(12.dp))

                // GitHub Sign-In via Supabase OAuth PKCE
                OutlinedButton(
                    onClick = {
                        scope.launch {
                            // The flow is saved (on an IO thread) before the browser opens; a
                            // second tap before the browser covers this screen is ignored.
                            viewModel.startOAuthLogin("github") { url ->
                                context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                            }
                        }
                    },
                    modifier = Modifier.fillMaxWidth(),
                    enabled = !state.browserOpening,
                ) {
                    Text(stringResource(R.string.sign_in_github))
                }
                Spacer(Modifier.height(12.dp))
                TextButton(onClick = { showPasswordLogin = true }) {
                    Text(stringResource(R.string.sign_in_password))
                }
                Spacer(Modifier.height(24.dp))
                TextButton(onClick = {
                    viewModel.enterDemoMode()
                }) {
                    Text(stringResource(R.string.try_demo), color = MaterialTheme.colorScheme.tertiary)
                }
            }
            PrivacyPolicyLink()
        }
    }
}
