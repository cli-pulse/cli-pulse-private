package com.clipulse.android.ui.sessions

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.clipulse.android.data.model.AccountSetup
import com.clipulse.android.data.model.SessionRecord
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

data class SessionsUiState(
    val isLoading: Boolean = true,
    val sessions: List<SessionRecord> = emptyList(),
    val error: UiError? = null,
    /** The last load worked. Only then does an empty list, or the setup card, say anything. */
    val loaded: Boolean = false,
    /** What the account still needs before it shows usage; null once something has synced. */
    val setup: AccountSetup? = null,
) {
    /** Nothing to list, and that is known. */
    val isEmpty: Boolean get() = loaded && sessions.isEmpty()
}

@HiltViewModel
class SessionsViewModel @Inject constructor(
    private val supabase: SupabaseClient,
    private val repository: DashboardRepository,
) : ViewModel() {

    private val _state = MutableStateFlow(SessionsUiState())
    val state: StateFlow<SessionsUiState> = _state

    // Iter2 (Change 9): lifecycle-aware polling. Composable host toggles
    // setPolling on ON_START / ON_STOP so backgrounded app doesn't poll.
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
                try {
                    load(loads.next())
                } catch (_: Exception) { }
            }
        }
    }

    fun setPolling(active: Boolean) { _isPolling.value = active }

    private suspend fun load(number: Int) {
        val sessions = supabase.sessions()
        val setup = if (sessions.isEmpty()) repository.accountSetup() else null
        if (!loads.claim(number)) return
        _state.value = _state.value.copy(loaded = true, sessions = sessions, setup = setup, error = null)
    }

    fun refresh() {
        viewModelScope.launch {
            val number = loads.next()
            _state.value = _state.value.copy(isLoading = true, error = null)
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
}
