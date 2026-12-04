package com.clipulse.android.data.model

data class ProviderUsage(
    val provider: String,
    val todayUsage: Int = 0,
    val weekUsage: Int = 0,
    val estimatedCostToday: Double = 0.0,
    val estimatedCostWeek: Double = 0.0,
    val estimatedCost30Day: Double = 0.0,
    val costStatusToday: String = "Estimated",
    val costStatusWeek: String = "Estimated",
    val quota: Int? = null,
    val remaining: Int? = null,
    val planType: String? = null,
    val resetTime: String? = null,
    val tiers: List<TierDTO> = emptyList(),
    val statusText: String = "Operational",
    val trend: List<UsagePoint> = emptyList(),
    val recentSessions: List<String> = emptyList(),
    val recentErrors: List<String> = emptyList(),
    val metadata: ProviderMetadata? = null,
) {
    val providerKind: ProviderKind? get() = ProviderKind.fromString(provider)

    val usagePercent: Double
        get() {
            val q = quota ?: return 0.0
            if (q <= 0) return 0.0
            val used = q - (remaining ?: 0)
            return (used.toDouble() / q).coerceIn(0.0, 1.0)
        }

    /**
     * A quota nobody measured. Helpers up to 1.64 sent "100 of 100 left" for a tool that had
     * reported a status and no numbers, and those rows are still stored. Nothing else comes
     * with one: no window, no reset time, no usage. They are not data. Counted as data, one of
     * them hides the setup card for good.
     *
     * The Apple apps' rule (`ProviderUsage.isPlaceholderQuota`) must stay the same: same name,
     * same cases.
     */
    val isPlaceholderQuota: Boolean
        get() = quota == 100 && remaining == 100 &&
            tiers.isEmpty() && resetTime == null &&
            todayUsage == 0 && weekUsage == 0 &&
            estimatedCostToday == 0.0 && estimatedCostWeek == 0.0 && estimatedCost30Day == 0.0
}

data class TierDTO(
    val name: String,
    val quota: Int,
    val remaining: Int,
    val resetTime: String? = null,
)

data class ProviderMetadata(
    val displayName: String,
    val category: String,
    val supportsExactCost: Boolean = false,
    val supportsQuota: Boolean = true,
    val defaultQuota: Int? = null,
)
