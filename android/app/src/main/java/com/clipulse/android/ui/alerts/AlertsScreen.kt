package com.clipulse.android.ui.alerts

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Snooze
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import com.clipulse.android.R
import com.clipulse.android.data.model.AlertRecord
import com.clipulse.android.data.model.AlertSeverity
import com.clipulse.android.ui.components.ErrorCard
import com.clipulse.android.ui.components.LifecyclePollingEffect
import com.clipulse.android.ui.components.SetupCard
import com.clipulse.android.ui.components.StatusBadge
import com.clipulse.android.ui.navigation.LocalSnackbarHostState
import com.clipulse.android.ui.theme.SeverityCritical
import com.clipulse.android.ui.theme.SeverityInfo
import com.clipulse.android.ui.theme.SeverityWarning
import com.clipulse.android.ui.common.text
import com.clipulse.android.ui.common.DataTokenDisplay
import com.clipulse.android.ui.common.tokenLabel
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AlertsScreen(
    viewModel: AlertsViewModel = hiltViewModel(),
) {
    LifecyclePollingEffect(viewModel::setPolling)
    val state by viewModel.state.collectAsState()
    val snackbar = LocalSnackbarHostState.current
    val errorText = state.error?.text()
    LaunchedEffect(state.error) {
        errorText?.let { snackbar.showSnackbar(it) }
    }
    // Acknowledge / resolve / snooze failures used to be stored and never shown.
    val mutationErrorText = state.mutationError?.text()
    LaunchedEffect(state.mutationError) {
        mutationErrorText?.let {
            snackbar.showSnackbar(it)
            viewModel.clearMutationError()
        }
    }

    PullToRefreshBox(
        isRefreshing = state.isLoading,
        onRefresh = { viewModel.refresh() },
    ) {
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item {
                Text(stringResource(R.string.screen_alerts), style = MaterialTheme.typography.headlineMedium, modifier = Modifier.semantics { heading() })
                Spacer(Modifier.height(8.dp))
            }

            state.error?.let { error ->
                item { ErrorCard(error) }
            }

            items(state.alerts, key = { it.id }) { alert ->
                AlertCard(
                    alert = alert,
                    onAcknowledge = { viewModel.acknowledge(alert.id) },
                    onResolve = { viewModel.resolve(alert.id) },
                    onSnooze = { viewModel.snooze(alert.id) },
                )
            }

            if (state.isEmpty) {
                item {
                    val setup = state.setup
                    if (setup != null) {
                        SetupCard(setup, isChecking = state.isLoading, onCheckAgain = viewModel::refresh)
                    } else {
                        Text(
                            stringResource(R.string.alerts_empty),
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.padding(32.dp),
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun AlertCard(
    alert: AlertRecord,
    onAcknowledge: () -> Unit,
    onResolve: () -> Unit,
    onSnooze: () -> Unit,
) {
    val severityColor = when (alert.alertSeverity) {
        AlertSeverity.Critical -> SeverityCritical
        AlertSeverity.Warning -> SeverityWarning
        AlertSeverity.Info -> SeverityInfo
        null -> SeverityInfo
    }

    Card(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                StatusBadge(tokenLabel(alert.severity, DataTokenDisplay.severity(alert.severity)), severityColor)
                if (alert.relatedProvider != null) {
                    Text(alert.relatedProvider, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            Spacer(Modifier.height(8.dp))
            // Stored English stays as it is; only the rendering is translated.
            val kind = remember(alert.id, alert.title, alert.message) { AlertPresentation.classify(alert) }
            Text(alert.displayTitle(kind), style = MaterialTheme.typography.titleSmall)
            Spacer(Modifier.height(4.dp))
            Text(alert.displayMessage(kind), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)

            if (!alert.isResolved) {
                Spacer(Modifier.height(12.dp))
                // Wraps: translated labels at large font scale overflowed a single row.
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (!alert.isRead) {
                        FilledTonalButton(onClick = onAcknowledge, contentPadding = PaddingValues(horizontal = 12.dp)) {
                            Text(stringResource(R.string.alert_action_ack), style = MaterialTheme.typography.labelSmall)
                        }
                    }
                    FilledTonalButton(onClick = onResolve, contentPadding = PaddingValues(horizontal = 12.dp)) {
                        Icon(Icons.Default.Check, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(4.dp))
                        Text(stringResource(R.string.alert_action_resolve), style = MaterialTheme.typography.labelSmall)
                    }
                    FilledTonalButton(onClick = onSnooze, contentPadding = PaddingValues(horizontal = 12.dp)) {
                        Icon(Icons.Default.Snooze, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(4.dp))
                        Text(stringResource(R.string.alert_action_snooze_duration_1h), style = MaterialTheme.typography.labelSmall)
                    }
                }
            }
        }
    }
}
