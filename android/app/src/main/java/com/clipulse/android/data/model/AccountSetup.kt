package com.clipulse.android.data.model

/** What an account with nothing synced still needs before it shows usage. */
sealed interface AccountSetup {
    /**
     * No computer among its devices. One that is signed in but not paired has no device row, so
     * it is this one too: the card gives steps and never says that no computer is signed in.
     * [signInEmail]: the address to sign in with there; null when nobody would type it.
     */
    data class NoComputer(val signInEmail: String?) : AccountSetup

    /** A computer is paired and nothing from it has arrived: the one seen last. */
    data class NothingSent(val computerName: String, val lastSeenAt: String?) : AccountSetup
}

/** The Apple apps' rule (`OverviewSyncSetup`), for what this app fetches. */
object AccountSetupRule {
    /**
     * Whether nothing of what was fetched is synced data. The server answers an empty account
     * with zeros, so a dashboard that arrived says nothing by itself. Online devices and alerts
     * do not count: a computer that is online and sends nothing is who the card is for. Nor does
     * a quota nobody measured ([ProviderUsage.isPlaceholderQuota]), or a provider's name alone.
     */
    fun nothingSynced(
        dashboard: DashboardSummary? = null,
        providers: List<ProviderUsage> = emptyList(),
        dailyUsage: List<DailyUsage> = emptyList(),
        sessions: List<SessionRecord> = emptyList(),
    ): Boolean {
        // != 0, not > 0: a count past Int.MAX_VALUE arrives negative.
        val dashboardHasData = dashboard != null && (
            dashboard.totalUsageToday != 0 ||
                dashboard.totalEstimatedCostToday > 0 ||
                dashboard.totalRequestsToday != 0 ||
                dashboard.activeSessions != 0 ||
                dashboard.providerBreakdown.any { it.usage != 0 || it.estimatedCost > 0 }
            )
        return !dashboardHasData &&
            providers.all { it.isPlaceholderQuota } &&
            dailyUsage.isEmpty() &&
            sessions.isEmpty()
    }

    /** One computer, not a list: reinstalling the helper adds a second row with the same name. */
    fun setupFor(devices: List<DeviceRecord>, accountEmail: String?): AccountSetup {
        // The times are ISO text from one server, so they sort as text. Equal times: the smaller
        // id, so the name does not change between refreshes that list the devices in another order.
        val latest = devices.filter { it.isComputer }
            .maxWithOrNull(compareBy<DeviceRecord> { it.lastSyncAt ?: "" }.thenByDescending { it.id })
            ?: return AccountSetup.NoComputer(typeable(accountEmail))
        return AccountSetup.NothingSent(
            computerName = latest.name.ifBlank { latest.system }.ifBlank { latest.type },
            lastSeenAt = latest.lastSyncAt,
        )
    }

    /** Apple's relay address opens the account too, but nobody knows theirs by heart. */
    private fun typeable(email: String?): String? =
        email?.trim()?.takeIf { it.isNotEmpty() && !it.endsWith("@privaterelay.appleid.com", ignoreCase = true) }
}
