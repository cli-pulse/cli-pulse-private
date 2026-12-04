package com.clipulse.android.ui.devices

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import com.clipulse.android.R
import com.clipulse.android.ui.components.LifecyclePollingEffect
import com.clipulse.android.ui.components.SetupCard
import com.clipulse.android.ui.navigation.LocalSnackbarHostState
import com.clipulse.android.ui.theme.PulseSuccess
import com.clipulse.android.ui.theme.PulseWarning
import kotlin.math.roundToInt
import com.clipulse.android.ui.common.text
import com.clipulse.android.ui.common.DataTokenDisplay
import com.clipulse.android.ui.common.tokenLabel
import com.clipulse.android.ui.common.DateDisplay
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DevicesScreen(
    viewModel: DevicesViewModel = hiltViewModel(),
) {
    LifecyclePollingEffect(viewModel::setPolling)
    val state by viewModel.state.collectAsState()
    val snackbar = LocalSnackbarHostState.current
    val errorText = state.error?.text()
    LaunchedEffect(state.error) {
        errorText?.let { snackbar.showSnackbar(it) }
    }

    PullToRefreshBox(
        isRefreshing = state.isLoading,
        onRefresh = { viewModel.refresh() },
        modifier = Modifier.fillMaxSize(),
    ) {
        LazyColumn(
            modifier = Modifier.fillMaxSize().padding(horizontal = 16.dp),
            contentPadding = PaddingValues(vertical = 16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item {
                Text(stringResource(R.string.screen_devices), style = MaterialTheme.typography.headlineMedium, modifier = Modifier.semantics { heading() })
                Spacer(Modifier.height(4.dp))
                // Not "0 devices" when the list could not be loaded.
                if (state.loaded || state.devices.isNotEmpty()) {
                    Text(
                        // v1.21 E6: pluralStringResource handles "1 device" vs "N
                        // devices" via the language's own plural rules.
                        pluralStringResource(
                            R.plurals.devices_registered_count,
                            state.devices.size,
                            state.devices.size,
                        ),
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }

            if (state.error != null) {
                item {
                    Card(
                        colors = CardDefaults.cardColors(
                            containerColor = MaterialTheme.colorScheme.errorContainer,
                        ),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(
                            state.error?.text() ?: stringResource(R.string.error_unknown),
                            modifier = Modifier.padding(16.dp),
                            color = MaterialTheme.colorScheme.onErrorContainer,
                        )
                    }
                }
            }

            if (state.isEmpty) {
                item {
                    val setup = state.setup
                    if (setup != null) {
                        SetupCard(setup, isChecking = state.isLoading, onCheckAgain = viewModel::refresh)
                    } else {
                        Card(modifier = Modifier.fillMaxWidth()) {
                            Column(
                                modifier = Modifier.padding(24.dp).fillMaxWidth(),
                                horizontalAlignment = Alignment.CenterHorizontally,
                            ) {
                                Text(
                                    stringResource(R.string.devices_empty_title),
                                    style = MaterialTheme.typography.titleMedium,
                                )
                                Spacer(Modifier.height(8.dp))
                                Text(
                                    stringResource(R.string.devices_empty_body),
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        }
                    }
                }
            }

            items(state.devices, key = { it.id }) { device ->
                DeviceCard(device)
            }
        }
    }
}

@Composable
private fun DeviceCard(device: com.clipulse.android.data.model.DeviceRecord) {
    // v1.21 E1: route status colors through theme-aware palette so the badge
    // stays visible against PulseBackgroundDark. PulseSuccess / PulseWarning
    // are the cli-pulse brand semantic colors, MaterialTheme.colorScheme
    // .outline supplies the "neutral / offline" tone in either light or dark.
    val statusColor = when (device.status) {
        "Online" -> PulseSuccess
        "Degraded" -> PulseWarning
        else -> MaterialTheme.colorScheme.outline
    }

    OutlinedCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        device.name,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.Medium,
                    )
                    Text(
                        "${device.type} · ${device.system}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                // Was an AssistChip with `onClick = {}` — the only one in the
                // Android source. Material3 gives AssistChip Role.Button
                // semantics and ripple by default, so TalkBack announced
                // "button" and activating it did nothing. A status readout is
                // not an action; render it as one.
                Surface(
                    shape = MaterialTheme.shapes.small,
                    color = MaterialTheme.colorScheme.surfaceVariant,
                ) {
                    Text(
                        tokenLabel(device.status, DataTokenDisplay.deviceStatus(device.status)),
                        color = statusColor,
                        style = MaterialTheme.typography.labelMedium,
                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                    )
                }
            }

            if (device.helperVersion.isNotBlank()) {
                Spacer(Modifier.height(8.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        stringResource(R.string.card_helper_version, device.helperVersion),
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    device.lastSyncAt?.let {
                        Text(
                            stringResource(
                                R.string.card_last_seen,
                                DateDisplay.dateTime(it, LocalConfiguration.current.locales[0]) ?: it.take(16).replace("T", " "),
                            ),
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }

            // CPU/Memory if available
            if ((device.cpuUsage ?: 0) > 0 || (device.memoryUsage ?: 0) > 0) {
                Spacer(Modifier.height(8.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    device.cpuUsage?.let {
                        Text(
                            stringResource(R.string.card_cpu_pct, it),
                            style = MaterialTheme.typography.labelSmall,
                        )
                    }
                    device.memoryUsage?.let {
                        Text(
                            stringResource(R.string.card_memory_pct, it),
                            style = MaterialTheme.typography.labelSmall,
                        )
                    }
                }
            }

            // v0.63 (System Monitor): read-only machine-health sensors synced from
            // the Mac's helper. Capability-gated so we never show a reading the
            // device can't report (no fan on a fanless Air, no battery on a mini).
            if (device.hasDeviceHealth) {
                Spacer(Modifier.height(8.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    device.thermalState?.let { ts ->
                        Text(
                            stringResource(thermalLabelRes(ts)),
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.Medium,
                            color = thermalColor(ts),
                        )
                    }
                    if (device.sensorCan("temps")) device.cpuTempC?.let {
                        Text(
                            stringResource(R.string.card_cpu_temp, it.roundToInt()),
                            style = MaterialTheme.typography.labelSmall,
                        )
                    }
                    if (device.sensorCan("fans")) device.fanRpm?.let {
                        Text(
                            stringResource(R.string.card_fan_rpm, it),
                            style = MaterialTheme.typography.labelSmall,
                        )
                    }
                    if (device.sensorCan("power")) device.systemPowerW?.let {
                        Text(
                            stringResource(R.string.card_power_w, it),
                            style = MaterialTheme.typography.labelSmall,
                        )
                    }
                }
                if (device.batteryChargePct != null || device.batteryHealthPct != null) {
                    Spacer(Modifier.height(4.dp))
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        device.batteryChargePct?.let {
                            Text(
                                stringResource(R.string.card_battery_charge, it),
                                style = MaterialTheme.typography.labelSmall,
                            )
                        }
                        device.batteryHealthPct?.let {
                            Text(
                                stringResource(R.string.card_battery_health, it.roundToInt()),
                                style = MaterialTheme.typography.labelSmall,
                            )
                        }
                        device.batteryCycleCount?.let {
                            Text(
                                pluralStringResource(R.plurals.card_battery_cycles, it, it),
                                style = MaterialTheme.typography.labelSmall,
                            )
                        }
                    }
                }
            }
        }
    }
}

private fun thermalLabelRes(state: Int): Int = when (state) {
    0 -> R.string.thermal_nominal
    1 -> R.string.thermal_fair
    2 -> R.string.thermal_serious
    else -> R.string.thermal_critical
}

private fun thermalColor(state: Int): Color = when (state) {
    0 -> PulseSuccess
    1 -> Color(0xFFEAB308)
    2 -> PulseWarning
    else -> Color(0xFFEF4444)
}
