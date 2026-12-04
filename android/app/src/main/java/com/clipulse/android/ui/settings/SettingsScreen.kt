package com.clipulse.android.ui.settings

import android.content.Intent
import android.net.Uri
import java.util.Locale
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Logout
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.compose.LifecycleResumeEffect
import com.clipulse.android.MainActivity
import com.clipulse.android.R
import com.clipulse.android.data.model.UserIdentity
import com.clipulse.android.data.remote.OAuthDeepLinkCallback
import com.clipulse.android.data.remote.OAuthDeepLinkNotice
import com.clipulse.android.data.remote.OAuthDeepLinkNoticeReason
import kotlinx.coroutines.launch
import com.clipulse.android.ui.common.PrivacyPolicyLink
import com.clipulse.android.ui.common.text
import com.clipulse.android.ui.navigation.LocalSnackbarHostState
import com.clipulse.android.ui.common.DataTokenDisplay
import com.clipulse.android.ui.common.tokenLabel
import androidx.compose.ui.semantics.heading

@Composable
fun SettingsScreen(
    viewModel: SettingsViewModel = hiltViewModel(),
    linkCallback: OAuthDeepLinkCallback? = null,
    linkNotice: OAuthDeepLinkNotice? = null,
    onManageSubscription: () -> Unit = {},
    onViewDevices: () -> Unit = {},
) {
    val state by viewModel.state.collectAsState()

    // Sign-out, demo exit and account deletion only END the session (through the view model).
    // The navigation gate sees the session change and leaves the tabs; this screen has no
    // callback for it, so a tap and the state change it causes cannot leave the tabs twice.
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    var pendingIdentityToUnlink by remember { mutableStateOf<UserIdentity?>(null) }

    // A settings or webhook action's result (a failed save or load; the test webhook sent, not
    // sent and why, or failed), once as a snackbar. Keyed by the notice's id, so two equal
    // results in a row both show. It is acknowledged when the snackbar ends however it ends
    // (finally: a rotation or a tab switch cancels it), so it never shows twice; a newer
    // notice replaces one still showing.
    val snackbar = LocalSnackbarHostState.current
    val notice = state.notice
    val noticeText = notice?.message?.text()
    LaunchedEffect(notice?.id) {
        val shown = notice ?: return@LaunchedEffect
        try {
            noticeText?.let { snackbar.showSnackbar(it) }
        } finally {
            viewModel.noticeShown(shown.id)
        }
    }

    // Handle deep-link callback from identity-linking OAuth flow (claimed by
    // OAuthCallbackViewModel, with its flow's verifier and session).
    LaunchedEffect(linkCallback) {
        val cb = linkCallback ?: return@LaunchedEffect
        viewModel.completeLinkIdentity(cb.code, cb.codeVerifier, cb.sessionId)
        (context as? MainActivity)?.consumePendingCallback()
    }

    // Surface non-success link-flow deep-link outcomes inline, until this screen is left. A
    // rotation disposes it too, but does not leave it: the notice is already consumed here, so
    // only the view model, which outlives the rotation, can still show it.
    LaunchedEffect(linkNotice) {
        val notice = linkNotice ?: return@LaunchedEffect
        viewModel.linkTripEnded(notice.reason)
        (context as? MainActivity)?.consumePendingNotice()
    }
    DisposableEffect(viewModel) {
        onDispose {
            if ((context as? MainActivity)?.isChangingConfigurations != true) viewModel.forgetLinkNotice()
        }
    }

    // Back from the browser, or it never came: the linked accounts' buttons work again.
    LifecycleResumeEffect(viewModel) {
        viewModel.screenResumed()
        onPauseOrDispose { }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
    ) {
        Text(stringResource(R.string.tab_settings), style = MaterialTheme.typography.headlineMedium, modifier = Modifier.semantics { heading() })
        Spacer(Modifier.height(16.dp))

        // Account info
        Card(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.padding(16.dp)) {
                Text(stringResource(R.string.settings_account), style = MaterialTheme.typography.titleMedium)
                Spacer(Modifier.height(8.dp))
                (if (state.isDemoMode) stringResource(R.string.settings_demo_user) else state.userName)?.let { name ->
                    Text(name, style = MaterialTheme.typography.bodyMedium)
                }
                state.userEmail?.let { email ->
                    Text(email, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                Spacer(Modifier.height(8.dp))
                Text(stringResource(R.string.settings_tier, tokenLabel(state.tier, DataTokenDisplay.accountTier(state.tier))), style = MaterialTheme.typography.labelMedium)
                Spacer(Modifier.height(8.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = onManageSubscription, modifier = Modifier.weight(1f)) {
                        Text(stringResource(R.string.settings_subscription))
                    }
                    OutlinedButton(onClick = onViewDevices, modifier = Modifier.weight(1f)) {
                        Text(stringResource(R.string.settings_devices))
                    }
                }
            }
        }

        Spacer(Modifier.height(16.dp))

        // Linked Accounts
        if (!state.isDemoMode) {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp)) {
                    Text(stringResource(R.string.account_linked_accounts), style = MaterialTheme.typography.titleMedium)
                    Spacer(Modifier.height(4.dp))
                    Text(
                        stringResource(R.string.account_linked_accounts_footer),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Spacer(Modifier.height(12.dp))

                    val externalProviders = listOf("google", "github")
                    externalProviders.forEach { provider ->
                        val linked = state.linkedIdentities.firstOrNull { it.provider == provider }
                        // Prevent leaving the account with zero sign-in methods. Email is a
                        // valid sign-in method (password + OTP), so total count > 1 is enough.
                        val totalCount = state.linkedIdentities.size
                        LinkedAccountRow(
                            providerLabel = providerDisplayName(provider),
                            linkedIdentity = linked,
                            canUnlink = totalCount > 1,
                            isBusy = state.isLinkingIdentity || state.browserOpening,
                            onLink = {
                                scope.launch {
                                    val url = viewModel.startLinkIdentity(provider) ?: return@launch
                                    try {
                                        context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                                    } catch (_: Exception) {
                                        // No browser, or one that may not be opened: it used to crash the app.
                                        viewModel.screenResumed()
                                        viewModel.linkTripEnded(OAuthDeepLinkNoticeReason.FAILED)
                                    }
                                }
                            },
                            onUnlinkRequest = { pendingIdentityToUnlink = linked },
                        )
                        Spacer(Modifier.height(8.dp))
                    }

                    state.linkNotice?.let { reason ->
                        Text(
                            stringResource(
                                when (reason) {
                                    OAuthDeepLinkNoticeReason.CANCELLED -> R.string.oauth_link_cancelled
                                    OAuthDeepLinkNoticeReason.FAILED -> R.string.oauth_link_failed
                                    OAuthDeepLinkNoticeReason.MALFORMED -> R.string.oauth_link_malformed
                                },
                            ),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error,
                        )
                    }

                    state.linkIdentityError?.let { err ->
                        Text(
                            err.text(),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error,
                        )
                    }
                }
            }

            Spacer(Modifier.height(16.dp))
        }

        // Confirm unlink dialog
        pendingIdentityToUnlink?.let { identity ->
            AlertDialog(
                onDismissRequest = { pendingIdentityToUnlink = null },
                title = { Text(stringResource(R.string.account_unlink_confirm_title, providerDisplayName(identity.provider))) },
                text = { Text(stringResource(R.string.account_unlink_message, providerDisplayName(identity.provider))) },
                confirmButton = {
                    TextButton(onClick = {
                        viewModel.unlinkIdentity(identity)
                        pendingIdentityToUnlink = null
                    }) {
                        Text(stringResource(R.string.account_unlink), color = MaterialTheme.colorScheme.error)
                    }
                },
                dismissButton = {
                    TextButton(onClick = { pendingIdentityToUnlink = null }) { Text(stringResource(R.string.cancel)) }
                },
            )
        }

        // Settings from server (editable)
        val settings = state.settings
        if (settings != null) {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp)) {
                    Text(stringResource(R.string.settings_notifications), style = MaterialTheme.typography.titleMedium)
                    Spacer(Modifier.height(8.dp))

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text(stringResource(R.string.settings_enabled), modifier = Modifier.weight(1f))
                        Switch(
                            checked = settings.notificationsEnabled,
                            onCheckedChange = { viewModel.updateSetting("notifications_enabled", it) },
                        )
                    }
                }
            }

            Spacer(Modifier.height(16.dp))

            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp)) {
                    Text(stringResource(R.string.settings_thresholds), style = MaterialTheme.typography.titleMedium)
                    Spacer(Modifier.height(8.dp))

                    EditableSettingRow(stringResource(R.string.settings_threshold_usage_spike), settings.usageSpikeThreshold) {
                        viewModel.updateSetting("usage_spike_threshold", it)
                    }
                    EditableDecimalRow(stringResource(R.string.settings_threshold_project_budget), settings.projectBudgetThresholdUsd) {
                        viewModel.updateSetting("project_budget_threshold_usd", it)
                    }
                    EditableSettingRow(stringResource(R.string.settings_threshold_long_session), settings.sessionTooLongThresholdMinutes) {
                        viewModel.updateSetting("session_too_long_threshold_minutes", it)
                    }
                    EditableSettingRow(stringResource(R.string.settings_threshold_offline_grace), settings.offlineGracePeriodMinutes) {
                        viewModel.updateSetting("offline_grace_period_minutes", it)
                    }
                    EditableSettingRow(stringResource(R.string.settings_threshold_data_retention), settings.dataRetentionDays) {
                        viewModel.updateSetting("data_retention_days", maxOf(1, it))
                    }
                }
            }
        }

        // Integrations (Webhook) edit a real account's settings; demo mode has none.
        if (!state.isDemoMode) {
            Spacer(Modifier.height(16.dp))
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp)) {
                    Text(stringResource(R.string.settings_integrations), style = MaterialTheme.typography.titleMedium)
                    Spacer(Modifier.height(8.dp))

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text(stringResource(R.string.settings_webhook_notifications), modifier = Modifier.weight(1f))
                        Switch(
                            checked = state.webhookEnabled,
                            onCheckedChange = { viewModel.updateSetting("webhook_enabled", it) },
                        )
                    }

                    if (state.webhookEnabled) {
                        Spacer(Modifier.height(8.dp))
                        var webhookText by remember(state.webhookUrl) { mutableStateOf(state.webhookUrl ?: "") }
                        OutlinedTextField(
                            value = webhookText,
                            onValueChange = { webhookText = it },
                            label = { Text(stringResource(R.string.settings_webhook_url_hint)) },
                            modifier = Modifier.fillMaxWidth(),
                            singleLine = true,
                        )
                        Spacer(Modifier.height(8.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedButton(
                                onClick = { viewModel.updateSetting("webhook_url", webhookText) },
                                enabled = webhookText.isNotBlank(),
                            ) { Text(stringResource(R.string.settings_save_url)) }
                            OutlinedButton(
                                // Saves the URL, then tests it (in that order), and reports.
                                onClick = { viewModel.saveAndTestWebhook(webhookText) },
                                enabled = webhookText.isNotBlank(),
                            ) { Text(stringResource(R.string.settings_test)) }
                        }

                        // Event filter section
                        Spacer(Modifier.height(12.dp))
                        Text(
                            stringResource(R.string.settings_event_filter),
                            style = MaterialTheme.typography.labelLarge,
                        )
                        Text(
                            stringResource(R.string.settings_event_filter_hint),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Spacer(Modifier.height(4.dp))

                        // Severity filter chips
                        Text(stringResource(R.string.settings_filter_severities), style = MaterialTheme.typography.labelMedium)
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            listOf("Critical", "Warning", "Info").forEach { severity ->
                                val selected = state.webhookFilterSeverities.contains(severity)
                                FilterChip(
                                    selected = selected,
                                    onClick = { viewModel.toggleWebhookFilterSeverity(severity) },
                                    label = { Text(tokenLabel(severity, DataTokenDisplay.severity(severity)), style = MaterialTheme.typography.bodySmall) },
                                )
                            }
                        }

                        // Type filter chips
                        Text(stringResource(R.string.settings_filter_types), style = MaterialTheme.typography.labelMedium)
                        Row(
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            modifier = Modifier.horizontalScroll(rememberScrollState()),
                        ) {
                            listOf("cost_spike", "quota_exceeded", "session_long", "device_offline").forEach { type ->
                                val selected = state.webhookFilterTypes.contains(type)
                                FilterChip(
                                    selected = selected,
                                    onClick = { viewModel.toggleWebhookFilterType(type) },
                                    label = { Text(tokenLabel(type.replace("_", " "), DataTokenDisplay.webhookType(type)), style = MaterialTheme.typography.bodySmall) },
                                )
                            }
                        }
                    }
                }
            }

        }

        // About: the privacy policy is reachable in the app (also in demo mode).
        Spacer(Modifier.height(16.dp))
        Card(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.padding(16.dp)) {
                Text(stringResource(R.string.settings_about), style = MaterialTheme.typography.titleMedium)
                Spacer(Modifier.height(4.dp))
                PrivacyPolicyLink()
            }
        }
        Spacer(Modifier.height(24.dp))

        // Demo mode exit or Sign out
        if (state.isDemoMode) {
            OutlinedButton(
                onClick = { viewModel.exitDemoMode() },
                modifier = Modifier.fillMaxWidth(),
                colors = ButtonDefaults.outlinedButtonColors(contentColor = MaterialTheme.colorScheme.tertiary),
            ) {
                Icon(Icons.Filled.ExitToApp, contentDescription = null)
                Spacer(Modifier.width(8.dp))
                Text(stringResource(R.string.settings_exit_demo))
            }
        } else {
            OutlinedButton(
                onClick = { viewModel.signOut() },
                modifier = Modifier.fillMaxWidth(),
            ) {
                Icon(Icons.AutoMirrored.Filled.Logout, contentDescription = null)
                Spacer(Modifier.width(8.dp))
                Text(stringResource(R.string.sign_out))
            }
        }

        Spacer(Modifier.height(12.dp))

        state.deleteError?.let { error ->
            Spacer(Modifier.height(8.dp))
            Card(
                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(error.text(), modifier = Modifier.padding(16.dp), color = MaterialTheme.colorScheme.onErrorContainer)
            }
        }

        // Delete account: demo mode has no account to delete.
        if (!state.isDemoMode) {
            var showDeleteConfirm by remember { mutableStateOf(false) }
            TextButton(
                onClick = { showDeleteConfirm = true },
                modifier = Modifier.fillMaxWidth(),
                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) {
                Text(stringResource(R.string.delete_account))
            }

            if (showDeleteConfirm) {
                AlertDialog(
                    onDismissRequest = { showDeleteConfirm = false },
                    title = { Text(stringResource(R.string.settings_delete_title)) },
                    text = { Text(stringResource(R.string.settings_delete_message)) },
                    confirmButton = {
                        TextButton(
                            onClick = {
                                showDeleteConfirm = false
                                viewModel.deleteAccount()
                            },
                            colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        ) {
                            Text(stringResource(R.string.delete))
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = { showDeleteConfirm = false }) {
                            Text(stringResource(R.string.cancel))
                        }
                    },
                )
            }
        }
    }
}

// H-7 (2026-06-07 review): the decimal field must use a FIXED locale for the
// machine round-trip. With the default locale, `String.format("%.2f", 1.5)` in a
// comma-decimal region (de/es/fr) renders "1,50"; the input filter then strips
// the comma → "150"; `toDoubleOrNull()` → 150.0 — a silent 100× that quietly
// disabled the budget alert. Display/parse with Locale.ROOT, and accept either
// separator on input so a user typing their locale's comma still works.

/// Format for the editable decimal field — always '.' decimal, locale-independent.
internal fun formatDecimalRoot(value: Double): String = String.format(Locale.ROOT, "%.2f", value)

/// Keep only digits and decimal separators (either '.' or ',') as the user types.
internal fun sanitizeDecimalInput(raw: String): String =
    raw.filter { c -> c.isDigit() || c == '.' || c == ',' }

/// Parse the field text → Double, normalizing a comma decimal to '.'. Returns
/// null for empty / malformed input (e.g. "1.5.0"), leaving the value unchanged.
internal fun parseDecimalInput(text: String): Double? = text.replace(',', '.').toDoubleOrNull()

@Composable
private fun EditableDecimalRow(label: String, currentValue: Double, onUpdate: (Double) -> Unit) {
    var editing by remember { mutableStateOf(false) }
    var textValue by remember(currentValue) { mutableStateOf(formatDecimalRoot(currentValue)) }

    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(label, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
        if (editing) {
            OutlinedTextField(
                value = textValue,
                onValueChange = { textValue = sanitizeDecimalInput(it) },
                modifier = Modifier.width(100.dp).semantics { contentDescription = label },
                singleLine = true,
                textStyle = MaterialTheme.typography.bodyMedium,
            )
            IconButton(onClick = {
                editing = false
                parseDecimalInput(textValue)?.let { onUpdate(it) }
            }) { Icon(Icons.Filled.Check, contentDescription = stringResource(R.string.save)) }
        } else {
            TextButton(onClick = { editing = true }) {
                Text(formatDecimalRoot(currentValue))
            }
        }
    }
}

@Composable
private fun EditableSettingRow(label: String, currentValue: Int, onUpdate: (Int) -> Unit) {
    var editing by remember { mutableStateOf(false) }
    var textValue by remember(currentValue) { mutableStateOf(currentValue.toString()) }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(label, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
        if (editing) {
            OutlinedTextField(
                value = textValue,
                onValueChange = { textValue = it.filter { c -> c.isDigit() } },
                modifier = Modifier.width(100.dp).semantics { contentDescription = label },
                singleLine = true,
                textStyle = MaterialTheme.typography.bodyMedium,
            )
            IconButton(onClick = {
                editing = false
                textValue.toIntOrNull()?.let { onUpdate(it) }
            }) {
                Icon(Icons.Filled.Check, contentDescription = stringResource(R.string.save))
            }
        } else {
            TextButton(onClick = { editing = true }) {
                Text(currentValue.toString())
            }
        }
    }
}

@Composable
private fun LinkedAccountRow(
    providerLabel: String,
    linkedIdentity: UserIdentity?,
    canUnlink: Boolean,
    isBusy: Boolean,
    onLink: () -> Unit,
    onUnlinkRequest: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(providerLabel, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            if (linkedIdentity != null) {
                Text(
                    linkedIdentity.email ?: stringResource(R.string.account_linked_status),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            } else {
                Text(
                    stringResource(R.string.account_not_linked_status),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        if (linkedIdentity != null) {
            TextButton(
                onClick = onUnlinkRequest,
                enabled = canUnlink && !isBusy,
                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) {
                Text(stringResource(R.string.account_unlink))
            }
        } else {
            OutlinedButton(
                onClick = onLink,
                enabled = !isBusy,
            ) {
                Text(stringResource(R.string.account_link))
            }
        }
    }
}

@Composable
private fun providerDisplayName(provider: String): String = when (provider.lowercase()) {
    "google" -> "Google"
    "github" -> "GitHub"
    "apple" -> "Apple"
    "email" -> stringResource(R.string.auth_email_label)
    else -> provider.replaceFirstChar { it.uppercase() }
}

/** The sentence for a settings or webhook message, in the app's language. */
@Composable
private fun SettingsMessage.text(): String = when (this) {
    is SettingsMessage.LoadFailed -> stringResource(R.string.settings_load_failed, cause.text())
    is SettingsMessage.SaveFailed -> stringResource(R.string.settings_save_failed, cause.text())
    SettingsMessage.WebhookTestSent -> stringResource(R.string.webhook_test_sent)
    SettingsMessage.WebhookTestNotConfigured -> stringResource(R.string.webhook_test_not_configured)
    SettingsMessage.WebhookTestFiltered -> stringResource(R.string.webhook_test_filtered)
    is SettingsMessage.WebhookTestFailed -> stringResource(R.string.webhook_test_failed, cause.text())
}
