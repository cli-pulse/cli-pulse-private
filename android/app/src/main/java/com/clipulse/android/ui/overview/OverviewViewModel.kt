package com.clipulse.android.ui.overview

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.clipulse.android.data.model.*
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.repository.DashboardRepository
import com.clipulse.android.data.repository.ExportKind
import com.clipulse.android.data.repository.ExportRows
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import java.io.File
import javax.inject.Inject
import com.clipulse.android.ui.common.UiError

data class OverviewUiState(
    val isLoading: Boolean = true,
    val dashboard: DashboardSummary? = null,
    val costForecast: CostForecast? = null,
    val error: UiError? = null,
    /**
     * The last load worked. Only then does the setup card say anything. Not read off [error]:
     * a failed export sets that too, and must not take the card away.
     */
    val loaded: Boolean = false,
    /** What the account still needs before it shows usage; null once something has synced. */
    val setup: AccountSetup? = null,
    /** An export is fetching or writing; the export button waits. */
    val isExporting: Boolean = false,
    /**
     * Counts the errors reported. The snackbar is keyed by it, not by [error]: the same error
     * twice in a row (two failed exports offline, say) compares equal, and keyed by the error
     * the second would show nothing.
     */
    val errorEvent: Int = 0,
)

@HiltViewModel
class OverviewViewModel @Inject constructor(
    private val repository: DashboardRepository,
) : ViewModel() {

    private val _state = MutableStateFlow(OverviewUiState())
    val state: StateFlow<OverviewUiState> = _state

    // Iter2 (Change 9): lifecycle-aware polling — Composable toggles via setPolling.
    private val _isPolling = MutableStateFlow(true)

    /**
     * Two loads can be out at once: "Check again" while the automatic check runs. Each takes the
     * next number as it starts, and once a newer one has worked and is shown, an older one changes
     * nothing: not the figures, the card or the error. A newer one that failed has shown nothing
     * that an older one's figures could cover, so they are still shown. The figures themselves are
     * read from the repository, which keeps the answer of each flow's newest request whatever
     * order the answers come back in. These numbers alone could not: a newer load would read the
     * older one's late answer there and show it as its own. Main thread only, and declared above
     * `init`, which starts the first one.
     */
    private var loadsStarted = 0
    private var newestShown = 0

    init {
        refresh()
        startAutoRefresh()
    }

    fun setPolling(active: Boolean) { _isPolling.value = active }

    private suspend fun load(number: Int) {
        repository.refreshDashboard()
        // Its own 30 days: the flow may hold the Cost analysis tab's 7 by now.
        val month = repository.refreshDailyUsage(30)
        val setup = repository.accountSetup()
        if (number < newestShown) return
        newestShown = number
        _state.value = _state.value.copy(
            loaded = true,
            dashboard = repository.dashboard.value,
            costForecast = CostForecastEngine.forecast(month),
            setup = setup,
            error = null,
        )
    }

    fun refresh() {
        viewModelScope.launch {
            val number = ++loadsStarted
            _state.value = _state.value.copy(isLoading = true, error = null)
            try {
                load(number)
                _state.value = _state.value.copy(isLoading = false)
            } catch (e: Exception) {
                _state.value = _state.value.copy(isLoading = false)
                if (number < newestShown) return@launch
                _state.value = _state.value.copy(loaded = false)
                reportError(UiError.from(e))
            }
        }
    }

    /** Shows [error] (nothing for null: an operation of a session that has ended). */
    private fun reportError(error: UiError?) {
        error ?: return
        _state.value = _state.value.copy(error = error, errorEvent = _state.value.errorEvent + 1)
    }

    /** An export started here and not finished (main thread only). */
    private var exporting = false

    /**
     * Fetches what [kind] needs for the current session, has [write] write the file under the
     * session lock, and returns the file to share. Null when another export is still running,
     * when a fetch failed or [write] wrote nothing (the writers return null on a disk error;
     * either way an error is shown), or when the session ended meanwhile (nothing is shown: its
     * screens are going). The file is never written for, or shared after, a session other than
     * the one its rows came from.
     */
    suspend fun export(kind: ExportKind, write: (ExportRows) -> File?): File? {
        if (exporting) return null
        exporting = true
        // A new try: an old error must not stay on screen (and the same error again must show).
        _state.value = _state.value.copy(isExporting = true, error = null)
        return try {
            val rows = repository.exportRows(kind)
            val file = repository.writeExport(rows) { write(rows) }
            when {
                !repository.isCurrent(rows) -> null
                file == null -> {
                    reportError(UiError.Unknown(null))
                    null
                }
                else -> file
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            reportError(UiError.from(e))
            null
        } finally {
            exporting = false
            _state.value = _state.value.copy(isExporting = false)
        }
    }

    private fun startAutoRefresh() {
        viewModelScope.launch {
            while (true) {
                delay(60_000) // Match iOS 60s minimum
                if (!_isPolling.value) continue
                try {
                    // While the account looks empty, or has not loaded, look at all of it: the
                    // card says that usage appears by itself.
                    if (!_state.value.loaded || _state.value.setup != null) {
                        load(++loadsStarted)
                    } else {
                        repository.refreshDashboard()
                        _state.value = _state.value.copy(dashboard = repository.dashboard.value, error = null)
                    }
                } catch (e: ApiError.TokenExpired) {
                    reportError(UiError.SessionExpired)
                    break // Stop auto-refresh on auth failure
                } catch (e: ApiError.SessionSuperseded) {
                    // The session this screen belongs to was replaced or signed out; its screens
                    // are about to go. Stop quietly: nothing here is an error for the next one.
                    break
                } catch (_: Exception) { }
            }
        }
    }
}
