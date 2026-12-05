package com.clipulse.android.ui.alerts

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.data.model.AlertRecord
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.repository.DashboardRepository
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import javax.inject.Inject
import com.clipulse.android.ui.common.LoadOrder
import com.clipulse.android.ui.common.UiError

data class AlertsUiState(
    val isLoading: Boolean = true,
    val alerts: List<AlertRecord> = emptyList(),
    val error: UiError? = null,
    val mutationError: UiError? = null,
    /** The last load worked. Only then does an empty list, or the setup card, say anything. */
    val loaded: Boolean = false,
    /** What the account still needs before it shows usage; null once something has synced. */
    val setup: AccountSetup? = null,
) {
    /** Nothing to list, and that is known. */
    val isEmpty: Boolean get() = loaded && alerts.isEmpty()
}

@HiltViewModel
class AlertsViewModel @Inject constructor(
    private val supabase: SupabaseClient,
    private val repository: DashboardRepository,
) : ViewModel() {

    private val _state = MutableStateFlow(AlertsUiState())
    val state: StateFlow<AlertsUiState> = _state

    // Iter2 (Change 9): lifecycle-aware polling. Composable toggles
    // setPolling(true) on ON_START and setPolling(false) on ON_STOP so a
    // backgrounded app doesn't burn battery polling Supabase every 30s.
    private val _isPolling = MutableStateFlow(true)

    /**
     * Keeps a slow automatic check from replacing what a newer "Check again" showed. Declared
     * above `init`, which starts the first load.
     */
    private val loads = LoadOrder()

    init {
        refresh()
        startAutoRefresh()
    }

    private fun startAutoRefresh() {
        viewModelScope.launch {
            while (true) {
                delay(30_000)
                if (!_isPolling.value) continue
                repository.maybeEvaluateBudgetAlerts()
                try {
                    load(loads.next())
                } catch (_: Exception) { }
            }
        }
    }

    fun setPolling(active: Boolean) { _isPolling.value = active }

    private suspend fun load(number: Int) {
        val alerts = supabase.alerts()
        val setup = if (alerts.isEmpty()) repository.accountSetup() else null
        if (!loads.claim(number)) return
        _state.value = _state.value.copy(loaded = true, alerts = alerts, setup = setup, error = null)
    }

    fun refresh() {
        viewModelScope.launch {
            _state.value = _state.value.copy(isLoading = true, error = null)
            repository.maybeEvaluateBudgetAlerts()
            // Numbered after the budget check, as the poll is. That check can be slow, and a poll
            // that starts meanwhile reads the list first, so it is the older load.
            val number = loads.next()
            try {
                load(number)
                _state.value = _state.value.copy(isLoading = false)
            } catch (e: Exception) {
                _state.value = _state.value.copy(isLoading = false)
                // A newer load is shown: this one's error must not cover its rows.
                if (loads.newerShown(number)) return@launch
                _state.value = _state.value.copy(loaded = false, error = UiError.from(e))
            }
        }
    }

    fun acknowledge(id: String) {
        viewModelScope.launch {
            _state.value = _state.value.copy(mutationError = null)
            try {
                supabase.acknowledgeAlert(id)
                refresh()
            } catch (e: Exception) {
                _state.value = _state.value.copy(mutationError = UiError.action(UiError.Action.Acknowledge, e))
            }
        }
    }

    fun resolve(id: String) {
        viewModelScope.launch {
            _state.value = _state.value.copy(mutationError = null)
            try {
                supabase.resolveAlert(id)
                refresh()
            } catch (e: Exception) {
                _state.value = _state.value.copy(mutationError = UiError.action(UiError.Action.Resolve, e))
            }
        }
    }

    fun snooze(id: String, minutes: Int = 60) {
        viewModelScope.launch {
            _state.value = _state.value.copy(mutationError = null)
            try {
                supabase.snoozeAlert(id, minutes)
                refresh()
            } catch (e: Exception) {
                _state.value = _state.value.copy(mutationError = UiError.action(UiError.Action.Snooze, e))
            }
        }
    }

    fun clearMutationError() {
        _state.value = _state.value.copy(mutationError = null)
    }
}
