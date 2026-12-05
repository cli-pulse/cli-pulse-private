package com.clipulse.android.data.repository

import com.clipulse.android.data.DemoDataProvider
import com.clipulse.android.data.local.*
import com.clipulse.android.data.model.*
import com.clipulse.android.data.remote.ApiError
import com.clipulse.android.data.remote.SessionContext
import com.clipulse.android.data.remote.SupabaseClient
import com.clipulse.android.data.remote.TokenStore
import com.clipulse.android.data.remote.string
import com.clipulse.android.data.remote.stringOrNull
import com.clipulse.android.data.session.SessionLifecycle
import com.clipulse.android.data.session.SessionScopedState
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/** Days of daily usage an export covers (the Overview's range). */
private const val EXPORT_DAYS = 30

/** How far back a sign of use is looked for before an account is called empty (as on iPhone). */
private const val SETUP_DAYS = 365

/**
 * The order of one flow's requests. A refresh takes the next number before it fetches, and its
 * answer is written (the flow and Room) only if no request that started after it has written
 * already. Answers come back in any order: an older one that comes back last ("Check again"
 * while a slow check is out, or another screen's refresh) must not cover a newer one. Requests
 * start on any thread, six at once from [DashboardRepository.refreshAll], so the numbers are
 * atomic. The check and the write run inside [SessionLifecycle.write], whose lock runs one block
 * at a time, on whichever thread the caller is on.
 */
private class WriteOrder {
    private val started = AtomicLong()

    /** The newest number written. Changed inside [SessionLifecycle.write] only. */
    @Volatile
    private var written = 0L

    /** The next number, taken as a request starts. */
    fun next(): Long = started.incrementAndGet()

    /** The newest number written so far: changed means an answer was written since. */
    val writtenSoFar: Long get() = written

    /** Whether [number]'s answer may be written; when it may, it is the newest written from now on. */
    fun claim(number: Long): Boolean {
        if (written >= number) return false
        written = number
        return true
    }
}

/** What an Overview export holds. */
enum class ExportKind { Sessions, Providers, Alerts, CostReport, PdfReport }

/**
 * The rows of one export, all fetched for one session ([ctx]): an export never mixes two
 * accounts' rows, and its file is written only while that session is current
 * ([DashboardRepository.writeExport]).
 */
class ExportRows internal constructor(
    val ctx: SessionContext,
    val dashboard: DashboardSummary?,
    val providers: List<ProviderUsage>,
    val sessions: List<SessionRecord>,
    val alerts: List<AlertRecord>,
    val dailyUsage: List<DailyUsage>,
)

/**
 * The signed-in session's rows, in memory (the flows) and in Room. Every write goes through
 * [SessionLifecycle.write] for the session the fetch was made for: it waits for a previous
 * session's teardown and is dropped if that session is no longer current, so a response that
 * comes back after a sign-out, or after the next account signed in, is never shown or cached.
 */
class DashboardRepository(
    private val supabase: SupabaseClient,
    private val cache: CacheDao,
    private val tokenStore: TokenStore,
    private val lifecycle: SessionLifecycle,
    /** Where an export file is written and rendered: off the main thread (tests pass their own). */
    private val exportDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : SessionScopedState {
    init {
        lifecycle.register(this)
    }

    val isDemoMode: Boolean get() = tokenStore.isDemoMode
    private val _dashboard = MutableStateFlow<DashboardSummary?>(null)
    val dashboard: StateFlow<DashboardSummary?> = _dashboard

    private val _providers = MutableStateFlow<List<ProviderUsage>>(emptyList())
    val providers: StateFlow<List<ProviderUsage>> = _providers

    private val _sessions = MutableStateFlow<List<SessionRecord>>(emptyList())
    val sessions: StateFlow<List<SessionRecord>> = _sessions

    private val _devices = MutableStateFlow<List<DeviceRecord>>(emptyList())
    val devices: StateFlow<List<DeviceRecord>> = _devices

    private val _alerts = MutableStateFlow<List<AlertRecord>>(emptyList())
    val alerts: StateFlow<List<AlertRecord>> = _alerts

    private val _dailyUsage = MutableStateFlow<List<DailyUsage>>(emptyList())
    val dailyUsage: StateFlow<List<DailyUsage>> = _dailyUsage

    /**
     * One [WriteOrder] per flow, for the life of this singleton. Not reset with the flows
     * ([reset]): a new session's requests take their numbers after the old session's last write,
     * so the old numbers never stop them, and an old answer still out is dropped by
     * [SessionLifecycle.write] whatever its number.
     */
    private val dashboardOrder = WriteOrder()
    private val providersOrder = WriteOrder()
    private val sessionsOrder = WriteOrder()
    private val devicesOrder = WriteOrder()
    private val alertsOrder = WriteOrder()

    /**
     * Daily usage is ordered for each range on its own. Overview asks for 30 days and the Cost
     * analysis tabs for 7, 14 or 30, into the same flow: ordered across ranges, a 7-day answer
     * would be dropped for a later 30-day one. Each caller uses the rows [refreshDailyUsage]
     * returns for its range ([dailyUsageByRange]), never the flow, which holds whichever range
     * wrote last.
     */
    private val dailyUsageOrders = ConcurrentHashMap<Int, WriteOrder>()

    /**
     * The rows of the newest answer written for each range, which [refreshDailyUsage] returns.
     * The flow holds whichever range wrote last, so a caller whose answer was dropped for a newer
     * one of its range reads its range here, not another range's rows from the flow.
     */
    private val dailyUsageByRange = ConcurrentHashMap<Int, List<DailyUsage>>()

    /** Daily-usage answers written, of any range, for [loadFromCache]. Changed inside [SessionLifecycle.write] only. */
    @Volatile
    private var dailyUsageWrites = 0L

    /**
     * Iter2 follow-up (Gemini caught): the budget-RPC throttle was originally
     * placed on `AlertsViewModel`, but ViewModels are scoped to NavBackStackEntry
     * and get destroyed on tab navigation, dropping the throttle. Repository
     * is `@Singleton` (see AppModule.provideDashboardRepository), so this
     * lastBudgetEvalAtMs survives across all tabs and the entire app session.
     */
    @Volatile
    private var lastBudgetEvalAtMs: Long = 0L
    private val budgetEvalCooldownMs = 5 * 60 * 1000L

    /**
     * Best-effort. Trigger `evaluate_budget_alerts` server-side at most once
     * per 5 minutes. Failures are swallowed because alert delivery is not on
     * the critical path of the alerts list rendering.
     */
    suspend fun maybeEvaluateBudgetAlerts() {
        // Demo mode has no account to evaluate, and must not use up the next account's turn.
        if (isDemoMode) return
        val now = System.currentTimeMillis()
        if (now - lastBudgetEvalAtMs < budgetEvalCooldownMs) return
        lastBudgetEvalAtMs = now
        runCatching { supabase.evaluateBudgetAlerts() }
    }

    /**
     * Something has synced to this session's account, which stays true until the session ends.
     * Read and written inside [SessionLifecycle.write] (and [reset]) only.
     */
    private var somethingSynced = false

    /** [somethingSynced], after a look at what is in memory now. Inside [SessionLifecycle.write] only. */
    private fun knowsOfUsage(): Boolean {
        if (!AccountSetupRule.nothingSynced(dashboard = _dashboard.value, dailyUsage = _dailyUsage.value)) {
            somethingSynced = true
        }
        return somethingSynced
    }

    /**
     * What the account still needs before it shows usage, or null: something has synced, or this
     * is demo mode, which is not an account. An account with usage is asked about once per
     * session: one request at most if a provider has usage or a quota, two if only an older
     * day shows it. An empty account costs three each time. Throws like a refresh: a check that
     * failed says nothing about the account, and the caller shows the error. The flows and Room
     * are left as they are: this is a check, not a refresh.
     */
    suspend fun accountSetup(): AccountSetup? {
        val ctx = currentSession()
        if (ctx.isDemo) return null
        if (lifecycle.write(ctx) { knowsOfUsage() }) return null
        if (hasSynced(ctx)) {
            lifecycle.write(ctx) { somethingSynced = true }
            return null
        }
        val devices = supabase.devices(ctx)
        return lifecycle.write(ctx) {
            // Asked again: a newer refresh may have brought usage while this one waited.
            if (knowsOfUsage()) null else AccountSetupRule.setupFor(devices, tokenStore.userEmail)
        }
    }

    private suspend fun hasSynced(ctx: SessionContext): Boolean {
        // One row for each provider with usage in the last 30 days or a quota.
        if (!AccountSetupRule.nothingSynced(providers = supabase.providers(ctx))) return true
        return !AccountSetupRule.nothingSynced(dailyUsage = supabase.dailyUsage(SETUP_DAYS, ctx))
    }

    /** The session a refresh runs for, read once; none means there is nothing to fetch. */
    private fun currentSession(): SessionContext = tokenStore.snapshot() ?: throw ApiError.TokenExpired

    /**
     * Load cached data into StateFlows, for the current session only. A flow is filled only if
     * no answer was written to it while this load waited for the lock: whenever its request
     * started, that answer is newer than anything cached, and the cache keeps fewer of its
     * fields. Nothing is claimed: cached rows are an earlier answer, so a fetch that is out and
     * comes back after this load still writes.
     */
    suspend fun loadFromCache() {
        val ctx = tokenStore.snapshot() ?: return
        // Demo mode never shows an account's cached rows.
        if (ctx.isDemo) return lifecycle.write(ctx) { loadDemoData() }
        val dashboardWritten = dashboardOrder.writtenSoFar
        val providersWritten = providersOrder.writtenSoFar
        val sessionsWritten = sessionsOrder.writtenSoFar
        val alertsWritten = alertsOrder.writtenSoFar
        val devicesWritten = devicesOrder.writtenSoFar
        val dailyUsageWritten = dailyUsageWrites
        lifecycle.write(ctx) {
            if (dashboardOrder.writtenSoFar == dashboardWritten) {
                cache.getDashboard()?.let { cached ->
                    parseDashboard(cached.json)?.let { _dashboard.value = it }
                }
            }
            if (providersOrder.writtenSoFar == providersWritten) {
                val cachedProviders = cache.getProviders().mapNotNull { parseProvider(it.json) }
                if (cachedProviders.isNotEmpty()) _providers.value = cachedProviders
            }
            if (sessionsOrder.writtenSoFar == sessionsWritten) {
                val cachedSessions = cache.getSessions().mapNotNull { parseSession(it.json) }
                if (cachedSessions.isNotEmpty()) _sessions.value = cachedSessions
            }
            if (alertsOrder.writtenSoFar == alertsWritten) {
                val cachedAlerts = cache.getAlerts().mapNotNull { parseAlert(it.json) }
                if (cachedAlerts.isNotEmpty()) _alerts.value = cachedAlerts
            }
            if (devicesOrder.writtenSoFar == devicesWritten) {
                val cachedDevices = cache.getDevices().mapNotNull { parseDevice(it.json) }
                if (cachedDevices.isNotEmpty()) _devices.value = cachedDevices
            }
            if (dailyUsageWrites == dailyUsageWritten) {
                val cachedDailyUsage = cache.getDailyUsage().mapNotNull { parseDailyUsage(it.json) }
                if (cachedDailyUsage.isNotEmpty()) _dailyUsage.value = cachedDailyUsage
            }
            Unit
        }
    }

    /**
     * Demo data into every StateFlow, for demo mode. Every refresh below does this instead of
     * fetching, and never writes Room, so demo rows cannot outlive demo mode and Overview's
     * export menu (which reads these flows) has the same data the tabs show. Called inside
     * [SessionLifecycle.write] only. It takes no [WriteOrder] number: nothing is fetched, so
     * nothing comes back late, and no signed-in session's answer reaches demo mode
     * ([SessionLifecycle.write] drops it).
     */
    private fun loadDemoData(days: Int = 30) {
        _dashboard.value = DemoDataProvider.dashboard()
        _providers.value = DemoDataProvider.providers()
        _sessions.value = DemoDataProvider.sessions()
        _devices.value = DemoDataProvider.devices()
        _alerts.value = DemoDataProvider.alerts()
        _dailyUsage.value = DemoDataProvider.dailyUsage(days)
    }

    /**
     * Forget everything this singleton holds for the session that ended (sign-out, account
     * deletion, demo exit, a refusal): Overview's export menu reads these flows, and the next
     * account must not export the last one's rows while its own first fetch is still out.
     * Called by [SessionLifecycle] at the end and again by the teardown. The write orders are
     * kept (see [dashboardOrder]).
     */
    override fun reset() {
        lastBudgetEvalAtMs = 0L
        somethingSynced = false
        _dashboard.value = null
        _providers.value = emptyList()
        _sessions.value = emptyList()
        _devices.value = emptyList()
        _alerts.value = emptyList()
        _dailyUsage.value = emptyList()
        dailyUsageByRange.clear()
    }

    suspend fun refreshAll() = coroutineScope {
        val ctx = currentSession()
        if (ctx.isDemo) {
            lifecycle.write(ctx) { loadDemoData() }
            return@coroutineScope
        }
        // Run all fetches in parallel (like iOS async let pattern)
        launch { refreshDashboard() }
        launch { refreshProviders() }
        launch { refreshSessions() }
        launch { refreshAlerts() }
        launch { refreshDevices() }
        launch { refreshDailyUsage() }
    }

    // Each refresh below takes its flow's number before it fetches and writes nothing, the flow
    // or Room, when a request that started after it has already written ([WriteOrder]). It
    // returns normally then: the flow holds the newer answer for its caller to read
    // ([refreshDailyUsage] returns its range's rows instead).

    suspend fun refreshDashboard() {
        val ctx = currentSession()
        if (ctx.isDemo) return lifecycle.write(ctx) { loadDemoData() }
        val number = dashboardOrder.next()
        val data = supabase.dashboard(ctx)
        lifecycle.write(ctx) {
            if (!dashboardOrder.claim(number)) return@write
            _dashboard.value = data
            cache.saveDashboard(CachedDashboard(json = serializeDashboard(data)))
        }
    }

    suspend fun refreshProviders() {
        val ctx = currentSession()
        if (ctx.isDemo) return lifecycle.write(ctx) { loadDemoData() }
        val number = providersOrder.next()
        val data = supabase.providers(ctx)
        lifecycle.write(ctx) {
            if (!providersOrder.claim(number)) return@write
            _providers.value = data
            cache.replaceProviders(data.map { CachedProvider(provider = it.provider, json = serializeProvider(it)) })
        }
    }

    suspend fun refreshSessions() {
        val ctx = currentSession()
        if (ctx.isDemo) return lifecycle.write(ctx) { loadDemoData() }
        val number = sessionsOrder.next()
        val data = supabase.sessions(ctx)
        lifecycle.write(ctx) {
            if (!sessionsOrder.claim(number)) return@write
            _sessions.value = data
            cache.replaceSessions(data.map { CachedSession(id = it.id, json = serializeSession(it)) })
        }
    }

    suspend fun refreshDevices() {
        val ctx = currentSession()
        if (ctx.isDemo) return lifecycle.write(ctx) { loadDemoData() }
        val number = devicesOrder.next()
        val data = supabase.devices(ctx)
        lifecycle.write(ctx) {
            if (!devicesOrder.claim(number)) return@write
            _devices.value = data
            cache.replaceDevices(data.map { CachedDevice(id = it.id, json = serializeDevice(it)) })
        }
    }

    suspend fun refreshAlerts() {
        val ctx = currentSession()
        if (ctx.isDemo) return lifecycle.write(ctx) { loadDemoData() }
        val number = alertsOrder.next()
        val data = supabase.alerts(ctx)
        lifecycle.write(ctx) {
            if (!alertsOrder.claim(number)) return@write
            _alerts.value = data
            cache.replaceAlerts(data.map { CachedAlert(id = it.id, json = serializeAlert(it)) })
        }
    }

    /**
     * Fetches [days] of daily usage and returns that range's rows: this answer's, or a newer one's
     * of the same range when this one was dropped. Callers use what it returns, not [dailyUsage],
     * which holds whichever range wrote last (another screen may ask for another range meanwhile).
     */
    suspend fun refreshDailyUsage(days: Int = 30): List<DailyUsage> {
        val ctx = currentSession()
        if (ctx.isDemo) return lifecycle.write(ctx) { loadDemoData(days); _dailyUsage.value }
        val order = dailyUsageOrders.getOrPut(days) { WriteOrder() }
        val number = order.next()
        val data = supabase.dailyUsage(days, ctx)
        return lifecycle.write(ctx) {
            if (!order.claim(number)) return@write dailyUsageByRange[days] ?: data
            dailyUsageWrites++
            dailyUsageByRange[days] = data
            _dailyUsage.value = data
            cache.replaceDailyUsage(data.map {
                CachedDailyUsage(id = "${it.date}-${it.provider}-${it.model}", json = serializeDailyUsage(it))
            })
            data
        }
    }

    // ── Exports ──────────────────────────────────────────────────────────

    /**
     * Fetches what [kind] needs, all for the session current now (read once). Exports used to
     * read the flows, which nothing fills for sessions, providers and alerts (their tabs fetch
     * through their own view models), so a signed-in account's CSV held only its header and
     * the PDF's provider and session tables were empty. Demo mode gets the demo rows and no
     * request. The flows and Room are left as they are: an export is not a refresh.
     */
    suspend fun exportRows(kind: ExportKind): ExportRows = coroutineScope {
        val ctx = currentSession()
        if (ctx.isDemo) {
            return@coroutineScope ExportRows(
                ctx = ctx,
                dashboard = DemoDataProvider.dashboard(),
                providers = DemoDataProvider.providers(),
                sessions = DemoDataProvider.sessions(),
                alerts = DemoDataProvider.alerts(),
                dailyUsage = DemoDataProvider.dailyUsage(EXPORT_DAYS),
            )
        }
        val pdf = kind == ExportKind.PdfReport
        val dashboard = if (pdf) async { supabase.dashboard(ctx) } else null
        val providers = if (pdf || kind == ExportKind.Providers) async { supabase.providers(ctx) } else null
        val sessions = if (pdf || kind == ExportKind.Sessions) async { supabase.sessions(ctx) } else null
        val alerts = if (kind == ExportKind.Alerts) async { supabase.alerts(ctx) } else null
        val dailyUsage = if (pdf || kind == ExportKind.CostReport) async { supabase.dailyUsage(EXPORT_DAYS, ctx) } else null
        ExportRows(
            ctx = ctx,
            dashboard = dashboard?.await(),
            providers = providers?.await().orEmpty(),
            sessions = sessions?.await().orEmpty(),
            alerts = alerts?.await().orEmpty(),
            dailyUsage = dailyUsage?.await().orEmpty(),
        )
    }

    /**
     * Runs [write] (which writes the export file) under the session lock, only while [rows]'
     * session is current: [ApiError.SessionSuperseded] once it has ended. So a file is either
     * written before that session's teardown (which deletes it) or not at all. The writing
     * and the PDF's rendering run on [exportDispatcher], not on the main thread that taps.
     */
    suspend fun <T> writeExport(rows: ExportRows, write: suspend () -> T): T =
        lifecycle.write(rows.ctx) { withContext(exportDispatcher) { write() } }

    /** Whether [rows]' session is still the current one (checked again before sharing). */
    fun isCurrent(rows: ExportRows): Boolean = tokenStore.sessionId == rows.ctx.sessionId

    suspend fun acknowledgeAlert(id: String) {
        supabase.acknowledgeAlert(id)
        refreshAlerts()
    }

    suspend fun resolveAlert(id: String) {
        supabase.resolveAlert(id)
        refreshAlerts()
    }

    suspend fun snoozeAlert(id: String, minutes: Int) {
        supabase.snoozeAlert(id, minutes)
        refreshAlerts()
    }

    // ── Serialization (lightweight JSON) ──

    private fun serializeDashboard(d: DashboardSummary): String = JSONObject().apply {
        put("totalUsageToday", d.totalUsageToday)
        put("totalEstimatedCostToday", d.totalEstimatedCostToday)
        put("totalRequestsToday", d.totalRequestsToday)
        put("activeSessions", d.activeSessions)
        put("onlineDevices", d.onlineDevices)
        put("unresolvedAlerts", d.unresolvedAlerts)
    }.toString()

    private fun parseDashboard(json: String): DashboardSummary? = try {
        val j = JSONObject(json)
        DashboardSummary(
            totalUsageToday = j.optInt("totalUsageToday"),
            totalEstimatedCostToday = j.optDouble("totalEstimatedCostToday", 0.0),
            totalRequestsToday = j.optInt("totalRequestsToday"),
            activeSessions = j.optInt("activeSessions"),
            onlineDevices = j.optInt("onlineDevices"),
            unresolvedAlerts = j.optInt("unresolvedAlerts"),
            alertSummary = AlertSummaryDTO(info = j.optInt("unresolvedAlerts")),
        )
    } catch (_: Exception) { null }

    private fun serializeProvider(p: ProviderUsage): String = JSONObject().apply {
        put("provider", p.provider)
        put("todayUsage", p.todayUsage)
        put("weekUsage", p.weekUsage)
        put("estimatedCostWeek", p.estimatedCostWeek)
        if (p.quota != null) put("quota", p.quota)
        if (p.remaining != null) put("remaining", p.remaining)
        if (p.planType != null) put("planType", p.planType)
        if (p.resetTime != null) put("resetTime", p.resetTime)
        put("statusText", p.statusText)
        put("tiers", JSONArray().apply {
            p.tiers.forEach { t ->
                put(JSONObject().apply {
                    put("name", t.name)
                    put("quota", t.quota)
                    put("remaining", t.remaining)
                    if (t.resetTime != null) put("resetTime", t.resetTime)
                })
            }
        })
    }.toString()

    private fun parseProvider(json: String): ProviderUsage? = try {
        val j = JSONObject(json)
        val tiersArr = j.optJSONArray("tiers")
        val tiers = if (tiersArr != null) (0 until tiersArr.length()).map { i ->
            val t = tiersArr.getJSONObject(i)
            TierDTO(t.string("name"), t.optInt("quota"), t.optInt("remaining"),
                t.stringOrNull("resetTime"))
        } else emptyList()
        ProviderUsage(
            provider = j.string("provider"),
            todayUsage = j.optInt("todayUsage"),
            weekUsage = j.optInt("weekUsage"),
            estimatedCostWeek = j.optDouble("estimatedCostWeek", 0.0),
            quota = if (j.has("quota")) j.optInt("quota") else null,
            remaining = if (j.has("remaining")) j.optInt("remaining") else null,
            planType = j.stringOrNull("planType"),
            resetTime = j.stringOrNull("resetTime"),
            statusText = j.string("statusText", "Operational"),
            tiers = tiers,
        )
    } catch (_: Exception) { null }

    private fun serializeSession(s: SessionRecord): String = JSONObject().apply {
        put("id", s.id); put("name", s.name); put("provider", s.provider)
        put("project", s.project); put("deviceName", s.deviceName)
        put("startedAt", s.startedAt); put("lastActiveAt", s.lastActiveAt)
        put("status", s.status); put("totalUsage", s.totalUsage)
        put("estimatedCost", s.estimatedCost); put("requests", s.requests)
        put("errorCount", s.errorCount)
    }.toString()

    private fun parseSession(json: String): SessionRecord? = try {
        val j = JSONObject(json)
        SessionRecord(
            id = j.string("id"), name = j.string("name"),
            provider = j.string("provider"), project = j.string("project"),
            deviceName = j.string("deviceName"), startedAt = j.string("startedAt"),
            lastActiveAt = j.string("lastActiveAt"), status = j.string("status", "Running"),
            totalUsage = j.optInt("totalUsage"), estimatedCost = j.optDouble("estimatedCost", 0.0),
            costStatus = "Estimated", requests = j.optInt("requests"),
            errorCount = j.optInt("errorCount"),
        )
    } catch (_: Exception) { null }

    private fun serializeAlert(a: AlertRecord): String = JSONObject().apply {
        put("id", a.id); put("type", a.type); put("severity", a.severity)
        put("title", a.title); put("message", a.message)
        put("createdAt", a.createdAt); put("isRead", a.isRead)
        put("isResolved", a.isResolved)
    }.toString()

    private fun parseAlert(json: String): AlertRecord? = try {
        val j = JSONObject(json)
        AlertRecord(
            id = j.string("id"), type = j.string("type"),
            severity = j.string("severity", "Info"), title = j.string("title"),
            message = j.string("message"), createdAt = j.string("createdAt"),
            isRead = j.optBoolean("isRead"), isResolved = j.optBoolean("isResolved"),
        )
    } catch (_: Exception) { null }

    private fun serializeDevice(d: DeviceRecord): String = JSONObject().apply {
        put("id", d.id); put("name", d.name); put("type", d.type)
        put("system", d.system); put("status", d.status)
        if (d.lastSyncAt != null) put("lastSyncAt", d.lastSyncAt)
        put("helperVersion", d.helperVersion)
        // v0.60: round-trip the plan map through the existing JSON blob cache
        // (no Room schema/version bump needed).
        if (d.providerPlanStatus.isNotEmpty()) {
            put("providerPlanStatus", JSONObject(d.providerPlanStatus as Map<*, *>))
        }
    }.toString()

    private fun parseDevice(json: String): DeviceRecord? = try {
        val j = JSONObject(json)
        val plan = j.optJSONObject("providerPlanStatus")?.let { obj ->
            val out = LinkedHashMap<String, String>()
            val keys = obj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                val v = obj.string(k)
                if (v == "on_plan" || v == "off_plan") out[k] = v
            }
            out
        } ?: emptyMap()
        DeviceRecord(
            id = j.string("id"), name = j.string("name"),
            type = j.string("type", "macOS"), system = j.string("system"),
            status = j.string("status", "Offline"),
            lastSyncAt = j.stringOrNull("lastSyncAt"),
            helperVersion = j.string("helperVersion"),
            currentSessionCount = 0,
            providerPlanStatus = plan,
        )
    } catch (_: Exception) { null }

    private fun serializeDailyUsage(d: DailyUsage): String = JSONObject().apply {
        put("date", d.date); put("provider", d.provider); put("model", d.model)
        put("inputTokens", d.inputTokens); put("cachedTokens", d.cachedTokens)
        put("outputTokens", d.outputTokens); put("cost", d.cost)
    }.toString()

    private fun parseDailyUsage(json: String): DailyUsage? = try {
        val j = JSONObject(json)
        DailyUsage(
            date = j.string("date"),
            provider = j.string("provider"),
            model = j.string("model"),
            inputTokens = j.optInt("inputTokens"),
            cachedTokens = j.optInt("cachedTokens"),
            outputTokens = j.optInt("outputTokens"),
            cost = j.optDouble("cost", 0.0),
        )
    } catch (_: Exception) { null }
}
