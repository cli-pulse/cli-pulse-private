package com.clipulse.android.ui.usage

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.clipulse.android.data.model.DailyUsage
import com.clipulse.android.data.repository.DashboardRepository
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import javax.inject.Inject
import com.clipulse.android.ui.common.UiError

data class DailyUsageUiState(
    val isLoading: Boolean = true,
    val dailyUsage: List<DailyUsage> = emptyList(),
    val error: UiError? = null,
    /** The range the loaded data covers; the screen's selected tab follows it. */
    val days: Int = 30,
)

@HiltViewModel
class DailyUsageViewModel @Inject constructor(
    private val repository: DashboardRepository,
) : ViewModel() {

    private val _state = MutableStateFlow(DailyUsageUiState())
    val state: StateFlow<DailyUsageUiState> = _state

    /**
     * The load of the range chosen last. A tab tapped while another range loads replaces that
     * load: up to 1.64 the earlier one could finish last and put its range under the newer tab.
     * Declared above `init`, which starts the first one.
     */
    private var loadJob: Job? = null

    init {
        refresh()
    }

    fun refresh(days: Int = 30) {
        loadJob?.cancel()
        loadJob = viewModelScope.launch {
            val shown = _state.value
            _state.value = shown.copy(
                isLoading = true,
                error = null,
                days = days,
                // Another range's rows must not stay under this tab if its load fails.
                dailyUsage = if (shown.days == days) shown.dailyUsage else emptyList(),
            )
            try {
                // This range's rows: the shared flow holds whichever range wrote last.
                val rows = repository.refreshDailyUsage(days)
                _state.value = _state.value.copy(
                    isLoading = false,
                    dailyUsage = rows,
                )
            } catch (e: CancellationException) {
                // Replaced by the next range's load, which shows its own state.
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = UiError.from(e),
                )
            }
        }
    }

    /** Aggregate cost by date (sum across all providers/models). */
    fun costByDate(): Map<String, Double> =
        _state.value.dailyUsage
            .groupBy { it.date }
            .mapValues { (_, items) -> items.sumOf { it.cost } }
            .toSortedMap()

    /** Aggregate cost by provider (sum across all dates). */
    fun costByProvider(): Map<String, Double> =
        _state.value.dailyUsage
            .groupBy { it.provider }
            .mapValues { (_, items) -> items.sumOf { it.cost } }

    /** Aggregate cost by model (sum across all dates). */
    fun costByModel(): Map<String, Double> =
        _state.value.dailyUsage
            .groupBy { it.model }
            .mapValues { (_, items) -> items.sumOf { it.cost } }
}
