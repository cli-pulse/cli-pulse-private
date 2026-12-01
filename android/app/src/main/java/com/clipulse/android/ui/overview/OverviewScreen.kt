package com.clipulse.android.ui.overview

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.FileDownload
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import com.clipulse.android.R
import com.clipulse.android.data.model.CostForecast
import com.clipulse.android.data.model.CostForecastEngine
import com.clipulse.android.data.repository.ExportKind
import com.clipulse.android.ui.components.LifecyclePollingEffect
import com.clipulse.android.ui.components.MetricCard
import com.clipulse.android.ui.components.formatCost
import com.clipulse.android.ui.components.formatUsage
import com.clipulse.android.util.ExportUtil
import com.clipulse.android.util.PdfReportGenerator
import com.clipulse.android.ui.navigation.LocalSnackbarHostState
import androidx.compose.material.icons.filled.Analytics
import androidx.compose.material.icons.filled.TrendingUp
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.background
import com.clipulse.android.ui.common.text
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun OverviewScreen(
    viewModel: OverviewViewModel = hiltViewModel(),
    onCostAnalysis: () -> Unit = {},
) {
    LifecyclePollingEffect(viewModel::setPolling)
    val state by viewModel.state.collectAsState()
    val context = LocalContext.current
    val snackbar = LocalSnackbarHostState.current
    var showExportMenu by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val errorText = state.error?.text()
    // Keyed by the error's occurrence, so the same error again shows again.
    LaunchedEffect(state.errorEvent) {
        errorText?.let { snackbar.showSnackbar(it) }
    }

    PullToRefreshBox(
        isRefreshing = state.isLoading,
        onRefresh = { viewModel.refresh() },
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .verticalScroll(rememberScrollState())
                .padding(16.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    stringResource(R.string.tab_overview),
                    style = MaterialTheme.typography.headlineMedium,
                    modifier = Modifier.semantics { heading() },
                )
                Box {
                    IconButton(onClick = { showExportMenu = true }, enabled = !state.isExporting) {
                        Icon(Icons.Default.FileDownload, contentDescription = stringResource(R.string.export_data))
                    }
                    DropdownMenu(expanded = showExportMenu, onDismissRequest = { showExportMenu = false }) {
                        // Each export fetches its rows for the current session first, then writes
                        // the file under the session lock (OverviewViewModel.export).
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.export_sessions)) },
                            onClick = {
                                showExportMenu = false
                                scope.launch {
                                    viewModel.export(ExportKind.Sessions) { ExportUtil.exportSessionsCSV(context, it.sessions) }
                                        ?.let { ExportUtil.shareFile(context, it) }
                                }
                            },
                        )
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.export_providers)) },
                            onClick = {
                                showExportMenu = false
                                scope.launch {
                                    viewModel.export(ExportKind.Providers) { ExportUtil.exportProviderSummaryCSV(context, it.providers) }
                                        ?.let { ExportUtil.shareFile(context, it) }
                                }
                            },
                        )
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.export_alerts)) },
                            onClick = {
                                showExportMenu = false
                                scope.launch {
                                    viewModel.export(ExportKind.Alerts) { ExportUtil.exportAlertsCSV(context, it.alerts) }
                                        ?.let { ExportUtil.shareFile(context, it) }
                                }
                            },
                        )
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.export_cost_report)) },
                            onClick = {
                                showExportMenu = false
                                scope.launch {
                                    viewModel.export(ExportKind.CostReport) { ExportUtil.exportCostReportCSV(context, it.dailyUsage) }
                                        ?.let { ExportUtil.shareFile(context, it) }
                                }
                            },
                        )
                        HorizontalDivider()
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.export_pdf_report)) },
                            onClick = {
                                showExportMenu = false
                                scope.launch {
                                    viewModel.export(ExportKind.PdfReport) { rows ->
                                        PdfReportGenerator.generate(
                                            context = context,
                                            dashboard = rows.dashboard,
                                            providers = rows.providers,
                                            sessions = rows.sessions,
                                            dailyUsage = rows.dailyUsage,
                                            costForecast = CostForecastEngine.forecast(rows.dailyUsage),
                                        )
                                    }?.let { ExportUtil.shareFile(context, it, "application/pdf") }
                                }
                            },
                        )
                    }
                }
            }
            Spacer(Modifier.height(16.dp))

            state.error?.let { error ->
                Card(
                    colors = CardDefaults.cardColors(
                        containerColor = MaterialTheme.colorScheme.errorContainer,
                    ),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        error.text(),
                        modifier = Modifier.padding(16.dp),
                        color = MaterialTheme.colorScheme.onErrorContainer,
                    )
                }
                Spacer(Modifier.height(16.dp))
            }

            val d = state.dashboard
            if (d != null) {
                // Top metrics row
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    MetricCard(
                        title = stringResource(R.string.today_usage),
                        value = formatUsage(d.totalUsageToday),
                        modifier = Modifier.weight(1f),
                    )
                    MetricCard(
                        title = stringResource(R.string.estimated_cost),
                        value = formatCost(d.totalEstimatedCostToday),
                        modifier = Modifier.weight(1f),
                    )
                }
                Spacer(Modifier.height(12.dp))

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    MetricCard(
                        title = stringResource(R.string.active_sessions),
                        value = d.activeSessions.toString(),
                        modifier = Modifier.weight(1f),
                    )
                    MetricCard(
                        title = stringResource(R.string.online_devices),
                        value = d.onlineDevices.toString(),
                        modifier = Modifier.weight(1f),
                    )
                }
                Spacer(Modifier.height(12.dp))

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    MetricCard(
                        title = stringResource(R.string.overview_requests),
                        value = d.totalRequestsToday.toString(),
                        modifier = Modifier.weight(1f),
                    )
                    MetricCard(
                        title = stringResource(R.string.unresolved_alerts),
                        value = d.unresolvedAlerts.toString(),
                        subtitle = when {
                            d.alertSummary.critical > 0 -> pluralStringResource(
                                R.plurals.overview_alerts_critical_count, d.alertSummary.critical, d.alertSummary.critical,
                            )
                            d.alertSummary.warning > 0 -> pluralStringResource(
                                R.plurals.overview_alerts_warning_count, d.alertSummary.warning, d.alertSummary.warning,
                            )
                            else -> null
                        },
                        modifier = Modifier.weight(1f),
                    )
                }
                Spacer(Modifier.height(16.dp))

                // Cost Analysis entry point
                OutlinedButton(
                    onClick = onCostAnalysis,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Icon(Icons.Default.Analytics, contentDescription = null)
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.cost_analysis_title))
                }

                // Cost Forecast card
                state.costForecast?.let { forecast ->
                    Spacer(Modifier.height(12.dp))
                    ForecastCard(forecast)
                }
            } else if (!state.isLoading) {
                Box(
                    modifier = Modifier.fillMaxWidth().padding(48.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        stringResource(R.string.overview_no_data),
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

@Composable
private fun ForecastCard(forecast: CostForecast) {
    Card(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(
                    Icons.Default.TrendingUp,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.primary,
                )
                Spacer(Modifier.width(8.dp))
                Text(
                    stringResource(R.string.forecast_title),
                    style = MaterialTheme.typography.titleMedium,
                )
            }

            if (!forecast.isReliable) {
                Spacer(Modifier.height(8.dp))
                Text(
                    stringResource(R.string.forecast_insufficient),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }

            Spacer(Modifier.height(12.dp))

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Column {
                    Text(
                        stringResource(R.string.forecast_month_end),
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Text(
                        formatCost(forecast.predictedMonthTotal),
                        style = MaterialTheme.typography.headlineSmall,
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
                Column(horizontalAlignment = Alignment.End) {
                    Text(
                        stringResource(R.string.forecast_so_far),
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Text(
                        formatCost(forecast.actualToDate),
                        style = MaterialTheme.typography.titleMedium,
                    )
                }
            }

            // Progress bar
            Spacer(Modifier.height(8.dp))
            val progress = if (forecast.daysInMonth > 0) {
                forecast.currentDayOfMonth.toFloat() / forecast.daysInMonth
            } else 0f
            LinearProgressIndicator(
                progress = { progress },
                modifier = Modifier.fillMaxWidth().height(6.dp).clip(MaterialTheme.shapes.small),
                color = MaterialTheme.colorScheme.primary,
                trackColor = MaterialTheme.colorScheme.surfaceVariant,
            )
            Text(
                stringResource(R.string.pdf_progress_value, forecast.currentDayOfMonth, forecast.daysInMonth),
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(top = 2.dp),
            )

            // Confidence range
            if (forecast.isReliable) {
                Spacer(Modifier.height(8.dp))
                Text(
                    stringResource(R.string.forecast_confidence),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    "${formatCost(forecast.lowerBound)} — ${formatCost(forecast.upperBound)}",
                    style = MaterialTheme.typography.bodySmall,
                )
            }
        }
    }
}
