import Foundation
import ServiceManagement
import PeekAPICore

func testCreditsDecoding() throws {
    let json = """
    {
        "data": {
            "total_credits": 25.50,
            "total_usage": 7.10
        }
    }
    """.data(using: .utf8)!

    let envelope = try JSONDecoder().decode(CreditsEnvelope.self, from: json)
    assert(envelope.data.totalCredits == 25.50, "totalCredits mismatch")
    assert(envelope.data.totalUsage == 7.10, "totalUsage mismatch")
    assert(abs(envelope.data.remainingBalance - 18.40) < 0.001, "remainingBalance mismatch")
    print("  ✅ Credits decoding & balance check passed")
}

func testActivityProcessingAndGrouping() {
    let client = OpenRouterClient()
    let fixedDate = Date(timeIntervalSince1970: 1776600000)
    let formatter = DateFormatter()
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd"
    let todayString = formatter.string(from: fixedDate)

    let items = [
        ActivityItem(
            date: todayString,
            model: "google/gemini-2.5-flash",
            providerName: "Google",
            usage: 0.0,
            byokUsageInference: 0.28,
            requests: 10
        ),
        ActivityItem(
            date: todayString,
            model: "deepseek/deepseek-chat",
            providerName: "DeepSeek",
            usage: 0.0,
            byokUsageInference: 0.11,
            requests: 5
        ),
        ActivityItem(
            date: todayString,
            model: "anthropic/claude-3.5-haiku",
            providerName: "OpenRouter",
            usage: 0.07,
            byokUsageInference: 0.0,
            requests: 2
        ),
        ActivityItem(
            date: "2020-01-01",
            model: "openai/gpt-4o",
            providerName: "OpenAI",
            usage: 1.50,
            byokUsageInference: 0.0,
            requests: 1
        )
    ]

    let snapshot = client.processActivityItems(items, relativeTo: fixedDate)

    assert(abs(snapshot.todaySpend - 0.46) < 0.001, "todaySpend mismatch")
    assert(snapshot.topModelsToday.count == 3, "topModelsToday count mismatch")

    let gemini = snapshot.topModelsToday[0]
    assert(gemini.rawModelId == "google/gemini-2.5-flash", "first model mismatch")
    assert(abs(gemini.cost - 0.28) < 0.001, "gemini cost mismatch")
    assert(gemini.isBYOK == true, "gemini isBYOK mismatch")

    let deepseek = snapshot.topModelsToday[1]
    assert(deepseek.rawModelId == "deepseek/deepseek-chat", "second model mismatch")
    assert(deepseek.isBYOK == true, "deepseek isBYOK mismatch")

    let claude = snapshot.topModelsToday[2]
    assert(claude.rawModelId == "anthropic/claude-3.5-haiku", "third model mismatch")
    assert(claude.isBYOK == false, "claude isBYOK mismatch")

    print("  ✅ Activity aggregation, BYOK detection & ranking passed")
}

func testModelCleanNames() {
    assert(ModelSpendSummary.cleanName(for: "google/gemini-2.5-flash") == "Gemini 2.5 Flash", "cleanName mismatch")
    assert(ModelSpendSummary.cleanName(for: "anthropic/claude-3.5-haiku") == "Claude 3.5 Haiku", "cleanName mismatch")
    assert(ModelSpendSummary.cleanName(for: "deepseek/deepseek-r1") == "Deepseek R1", "cleanName mismatch")
    print("  ✅ Model display name cleaning passed")
}

@MainActor
func testSpendEngineThresholds() {
    let tempConfig = FileManager.default.temporaryDirectory.appendingPathComponent("peek_test_config_\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tempConfig) }
    let isolatedResolver = KeyResolver(configFileURL: tempConfig)
    let engine = SpendEngine(keyResolver: isolatedResolver)

    // 1. Test calendar days in month & daily rate math
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!

    let feb2026 = cal.date(from: DateComponents(year: 2026, month: 2, day: 15))!
    let feb2024Leap = cal.date(from: DateComponents(year: 2024, month: 2, day: 15))!
    let nov2026 = cal.date(from: DateComponents(year: 2026, month: 11, day: 3))!
    let oct2026 = cal.date(from: DateComponents(year: 2026, month: 10, day: 20))!

    assert(SpendEngine.daysInMonth(for: feb2026, calendar: cal) == 28, "Feb 2026 should have 28 days")
    assert(SpendEngine.daysInMonth(for: feb2024Leap, calendar: cal) == 29, "Feb 2024 leap year should have 29 days")
    assert(SpendEngine.daysInMonth(for: nov2026, calendar: cal) == 30, "Nov 2026 should have 30 days")
    assert(SpendEngine.daysInMonth(for: oct2026, calendar: cal) == 31, "Oct 2026 should have 31 days")

    let rate30 = SpendEngine.calculateDailyRate(monthlyBudget: 30.0, on: nov2026, calendar: cal)
    assert(abs(rate30 - 1.00) < 0.0001, "Daily rate for $30 in 30-day month should be $1.00")

    // 2. Test dynamic status thresholds (Warning > 1.0x, Alert > 3.0x)
    assert(engine.calculateStatus(for: 0.0, dailyRate: 1.00) == .normal, "0.0 status mismatch")
    assert(engine.calculateStatus(for: 0.80, dailyRate: 1.00) == .normal, "0.80 status mismatch")
    assert(engine.calculateStatus(for: 1.00, dailyRate: 1.00) == .normal, "1.00 exact 1.0x should be normal")

    assert(engine.calculateStatus(for: 1.01, dailyRate: 1.00) == .warning, "1.01 (>1.0x) should be warning")
    assert(engine.calculateStatus(for: 2.50, dailyRate: 1.00) == .warning, "2.50 (<=3.0x) should be warning")
    assert(engine.calculateStatus(for: 3.00, dailyRate: 1.00) == .warning, "3.00 exact 3.0x should be warning")

    assert(engine.calculateStatus(for: 3.01, dailyRate: 1.00) == .alert, "3.01 (>3.0x) should be alert")
    assert(engine.calculateStatus(for: 5.00, dailyRate: 1.00) == .alert, "5.00 should be alert")

    // 3. Test UI strings & percentage
    engine.isKeyConfigured = false
    assert(engine.menuBarTitle == "⚡ Setup Key", "menuBarTitle unconfigured mismatch")

    engine.isKeyConfigured = true
    engine.connectionState = .active
    engine.todaySpend = 0.46
    assert(engine.menuBarTitle == "⚡ $0.46 today", "menuBarTitle formatted mismatch")

    engine.monthlyBudget = 25.00
    engine.monthSpend = 12.50
    assert(engine.monthPercentage == 50, "monthPercentage mismatch")

    // 4. Test saveBudget validation and persistence
    assert(engine.saveBudget("invalid") == false, "saveBudget should reject non-numeric input")
    assert(engine.budgetErrorMessage != nil, "budgetErrorMessage should be set on invalid input")
    assert(engine.saveBudget("-10") == false, "saveBudget should reject negative budget")

    engine.todaySpend = 3.50
    assert(engine.saveBudget("$60.00") == true, "saveBudget should accept currency-prefixed positive input")
    assert(engine.budgetErrorMessage == nil, "budgetErrorMessage should clear on valid save")
    assert(engine.monthlyBudget == 60.00, "monthlyBudget should update to 60.00")
    assert(isolatedResolver.resolveBudgetTarget() == 60.00, "Persisted budget target should be 60.00")

    print("  ✅ SpendEngine dynamic pacing thresholds, calendar math & budget persistence passed")
}

func testKeyResolverCommandAndConfig() throws {
    let resolver = KeyResolver()
    let echoResult = resolver.executeKeyCommand("echo 'sk-or-v1-bw-secret-demo'")
    assert(echoResult == "sk-or-v1-bw-secret-demo", "executeKeyCommand echo mismatch")

    let failResult = resolver.executeKeyCommand("exit 1")
    assert(failResult == nil, "executeKeyCommand failure mismatch")

    let jsonWithKey = """
    {
        "key": "sk-or-v1-direct",
        "monthly_budget_target": 45.5
    }
    """.data(using: .utf8)!

    let config1 = try JSONDecoder().decode(KeyResolver.PeekConfigFile.self, from: jsonWithKey)
    assert(config1.key == "sk-or-v1-direct", "config1 key mismatch")
    assert(config1.keyCommand == nil, "config1 keyCommand mismatch")
    assert(config1.monthlyBudgetTarget == 45.5, "config1 monthlyBudgetTarget mismatch")

    let jsonWithCommandAndStringBudget = """
    {
        "key_command": "bw get password openrouter-management",
        "monthly_budget_target": "$100.00"
    }
    """.data(using: .utf8)!

    let config2 = try JSONDecoder().decode(KeyResolver.PeekConfigFile.self, from: jsonWithCommandAndStringBudget)
    assert(config2.keyCommand == "bw get password openrouter-management", "config2 keyCommand mismatch")
    assert(config2.key == nil, "config2 key mismatch")
    assert(config2.monthlyBudgetTarget == 100.0, "config2 string monthlyBudgetTarget mismatch")

    // Test atomic non-destructive config updates (key + budget preserve each other)
    let tempConfig = FileManager.default.temporaryDirectory.appendingPathComponent("peek_atomic_\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tempConfig) }
    let isolatedResolver = KeyResolver(configFileURL: tempConfig)

    assert(isolatedResolver.saveKey("sk-or-v1-preserved-key") == true, "saveKey failed")
    assert(isolatedResolver.saveBudgetTarget(75.0) == true, "saveBudgetTarget failed")

    let loaded = isolatedResolver.loadConfigFile()
    assert(loaded?.key == "sk-or-v1-preserved-key", "saveBudgetTarget should preserve existing key")
    assert(loaded?.monthlyBudgetTarget == 75.0, "saveBudgetTarget should persist monthly_budget_target")

    assert(isolatedResolver.saveKey("sk-or-v1-updated-key") == true, "second saveKey failed")
    let reloaded = isolatedResolver.loadConfigFile()
    assert(reloaded?.key == "sk-or-v1-updated-key", "updated key mismatch")
    assert(reloaded?.monthlyBudgetTarget == 75.0, "saveKey should preserve existing monthly_budget_target")

    // Test .env parsing
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let dotEnvContent = """
    # Comments
    SOME_VAR=hello
    OPENROUTER_MANAGEMENT_KEY="sk-or-v1-dotenv-secret"
    """
    try dotEnvContent.write(to: tmpDir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    let envParsed = resolver.resolveFromDotEnv(directory: tmpDir.path)
    assert(envParsed == "sk-or-v1-dotenv-secret", "dotEnv parsing mismatch")
    try? FileManager.default.removeItem(at: tmpDir)

    print("  ✅ KeyResolver command execution, config file decoding, atomic persistence & .env parsing passed")
}

func testRealtimeAnalyticsProcessingAndMerging() throws {
    let json = """
    {
        "data": {
            "data": [
                {
                    "model": "muse/spark-1.3-contributor",
                    "total_usage": 0.195,
                    "byok_usage": 0.195
                },
                {
                    "model": "mimo/v2.5",
                    "total_usage": 0.00709,
                    "byok_usage": 0.0
                }
            ]
        }
    }
    """.data(using: .utf8)!

    let envelope = try JSONDecoder().decode(AnalyticsQueryEnvelope.self, from: json)
    assert(envelope.items.count == 2, "AnalyticsQueryEnvelope item count mismatch")
    assert(envelope.items[0].cost == 0.195, "first item cost mismatch")
    assert(envelope.items[0].isBYOK == true, "first item isBYOK mismatch")
    assert(envelope.items[1].isBYOK == false, "second item isBYOK mismatch")

    let sgt = TimeZone(secondsFromGMT: 8 * 3600)!
    let client = OpenRouterClient()

    // 2026-10-20 13:00:00 SGT = 2026-10-20 05:00:00 UTC = 1792472400
    let testDate = Date(timeIntervalSince1970: 1792472400)

    let monthItems = [
        AnalyticsQueryItem(model: "openai/gpt-4o", totalUsage: 10.90),
        AnalyticsQueryItem(model: "muse/spark-1.3-contributor", totalUsage: 0.195, byokUsage: 0.195),
        AnalyticsQueryItem(model: "mimo/v2.5", totalUsage: 0.00709, byokUsage: 0.0)
    ]

    let snapshot = client.processRealtimeSnapshot(
        today: envelope.items,
        month: monthItems,
        relativeTo: testDate,
        timeZone: sgt
    )

    assert(snapshot.todayDateUTC == "2026-10-20", "today date mismatch under SGT")
    assert(abs(snapshot.todaySpend - 0.20209) < 0.0001, "todaySpend mismatch")
    assert(abs(snapshot.monthToDateSpend - (10.90 + 0.20209)) < 0.0001, "monthToDateSpend mismatch")
    assert(snapshot.topModelsToday.count == 2, "topModelsToday count mismatch")
    assert(snapshot.topModelsToday[0].displayName == "Spark 1.3 Contributor", "top model name mismatch")
    assert(snapshot.topModelsToday[0].isBYOK == true, "top model BYOK mismatch")
    assert(snapshot.topModelsToday[1].isBYOK == false, "second model BYOK mismatch")

    print("  ✅ Real-time Analytics query decoding, SGT timezone & snapshot aggregation passed")
}

func testRealtimeSnapshotAndDateFormatAlignment() throws {
    let client = OpenRouterClient()
    let sgt = TimeZone(secondsFromGMT: 8 * 3600)!
    let testDate = Date(timeIntervalSince1970: 1792472400) // 2026-10-20 13:00 SGT

    // 1. Test processRealtimeSnapshot
    let todayItems = [
        AnalyticsQueryItem(model: "xiaomi/mimo-v2.6-flash-20260921", totalUsage: 0.66, byokUsage: 0.64),
        AnalyticsQueryItem(model: "deepseek/deepseek-v4.1-flash-20261017", totalUsage: 0.46, byokUsage: 0.30)
    ]
    let monthItems = [
        AnalyticsQueryItem(model: "qwen/qwen3.8-omni-flash-20260918", totalUsage: 3.12),
        AnalyticsQueryItem(model: "anthropic/claude-haiku-5.5-20261007", totalUsage: 2.29),
        AnalyticsQueryItem(model: "xiaomi/mimo-v2.6-flash-20260921", totalUsage: 0.66),
        AnalyticsQueryItem(model: "deepseek/deepseek-v4.1-flash-20261017", totalUsage: 0.46)
    ]

    let snapshot = client.processRealtimeSnapshot(today: todayItems, month: monthItems, relativeTo: testDate, timeZone: sgt)
    assert(snapshot.todayDateUTC == "2026-10-20", "today date mismatch")
    assert(abs(snapshot.todaySpend - 1.12) < 0.001, "todaySpend mismatch")
    assert(abs(snapshot.monthToDateSpend - 6.53) < 0.001, "monthToDateSpend mismatch")
    assert(snapshot.topModelsToday.count == 2, "topModelsToday count mismatch")
    assert(snapshot.topModelsToday[0].displayName == "Mimo V2.6 Flash", "top model display name mismatch")
    assert(snapshot.topModelsToday[0].isBYOK == true, "top model BYOK mismatch")

    // 2. Test date format handling with OpenRouter's "YYYY-MM-DD 00:00:00" strings in activity fallback
    let activityWithTimestamps = [
        ActivityItem(date: "2026-10-20 00:00:00", model: "openai/gpt-4o", usage: 0.75),
        ActivityItem(date: "2026-10-19 00:00:00", model: "openai/gpt-4o", usage: 1.25)
    ]
    let fallbackSnapshot = client.processActivityItems(activityWithTimestamps, relativeTo: testDate, timeZone: sgt)
    assert(abs(fallbackSnapshot.todaySpend - 0.75) < 0.001, "fallback todaySpend should match timestamped date")
    assert(abs(fallbackSnapshot.monthToDateSpend - 2.00) < 0.001, "fallback monthToDateSpend mismatch")

    print("  ✅ Real-time Snapshot & OpenRouter timestamped activity date alignment passed")
}

final class MockLaunchService: LaunchServiceProtocol {
    var status: SMAppService.Status = .notRegistered
    var shouldFail: Bool = false
    var openedSystemSettings: Bool = false

    func register() throws {
        if shouldFail {
            throw NSError(domain: "SMAppServiceError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Permission denied"])
        }
        status = .enabled
    }

    func unregister() throws {
        if shouldFail {
            throw NSError(domain: "SMAppServiceError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unregister failed"])
        }
        status = .notRegistered
    }

    func openSystemSettings() {
        openedSystemSettings = true
    }
}

@MainActor
func testLaunchAtLoginManager() {
    let mock = MockLaunchService()
    let manager = LaunchAtLoginManager(service: mock)

    assert(!manager.isEnabled, "Initial state should be disabled")
    assert(manager.status == .notRegistered, "Initial status should be notRegistered")

    // Test enabling
    manager.setLaunchAtLogin(true)
    assert(manager.isEnabled, "Should be enabled after setLaunchAtLogin(true)")
    assert(manager.status == .enabled, "Status should be enabled")
    assert(manager.errorMessage == nil, "Error message should be nil")

    // Test disabling
    manager.setLaunchAtLogin(false)
    assert(!manager.isEnabled, "Should be disabled after setLaunchAtLogin(false)")
    assert(manager.status == .notRegistered, "Status should be notRegistered")

    // Test failure handling
    mock.shouldFail = true
    manager.setLaunchAtLogin(true)
    assert(!manager.isEnabled, "Should remain disabled on failure")
    assert(manager.errorMessage != nil, "Error message should be set on failure")

    // Test requires approval state
    mock.shouldFail = false
    mock.status = .requiresApproval
    manager.refreshStatus()
    assert(!manager.isEnabled, "requiresApproval should not be considered enabled")
    assert(manager.status == .requiresApproval, "Status should reflect requiresApproval")

    // Test openSystemSettings
    manager.openSystemSettings()
    assert(mock.openedSystemSettings, "openSystemSettings should delegate to service")

    // Test CLI argument parsing
    assert(LaunchAtLoginManager.handleCommandLineArgs(["peek", "api", "login", "status"], manager: manager) == true)
    assert(LaunchAtLoginManager.handleCommandLineArgs(["peek", "api", "login", "on"], manager: manager) == true)
    assert(LaunchAtLoginManager.handleCommandLineArgs(["peek", "api", "login", "off"], manager: manager) == true)
    assert(LaunchAtLoginManager.handleCommandLineArgs(["peek", "api"], manager: manager) == false)
    assert(LaunchAtLoginManager.handleCommandLineArgs(["peek"], manager: manager) == false)

    print("  ✅ LaunchAtLoginManager registration, unregistration, status & CLI checks passed")
}

func testModelPricingDecodingAndTooltip() throws {
    let json = """
    {
        "data": [
            {
                "id": "deepseek/deepseek-chat",
                "name": "DeepSeek: DeepSeek V3",
                "context_length": 64000,
                "pricing": {
                    "prompt": "0.00000014",
                    "completion": "0.00000028"
                }
            },
            {
                "id": "anthropic/claude-3.5-sonnet",
                "name": "Claude 3.5 Sonnet",
                "context_length": 200000,
                "pricing": {
                    "prompt": 0.000003,
                    "completion": 0.000015
                }
            }
        ]
    }
    """.data(using: .utf8)!

    let envelope = try JSONDecoder().decode(ModelCatalogEnvelope.self, from: json)
    assert(envelope.data.count == 2, "Model catalog count mismatch")

    let deepseek = envelope.data[0]
    assert(deepseek.id == "deepseek/deepseek-chat", "Model ID mismatch")
    assert(abs(deepseek.pricing.promptPerMillion - 0.14) < 0.001, "DeepSeek promptPerMillion mismatch")
    assert(abs(deepseek.pricing.completionPerMillion - 0.28) < 0.001, "DeepSeek completionPerMillion mismatch")

    let sonnet = envelope.data[1]
    assert(abs(sonnet.pricing.promptPerMillion - 3.00) < 0.001, "Sonnet promptPerMillion mismatch")
    assert(abs(sonnet.pricing.completionPerMillion - 15.00) < 0.001, "Sonnet completionPerMillion mismatch")

    // Verify ModelSpendSummary tooltip formatting
    let summaryWithPricing = ModelSpendSummary(
        rawModelId: deepseek.id,
        displayName: "DeepSeek V3",
        cost: 0.11,
        percentage: 24.0,
        isBYOK: true,
        pricing: deepseek.pricing
    )
    let expectedTooltip = "Input:  $0.14 / 1M tokens\nOutput: $0.28 / 1M tokens"
    assert(summaryWithPricing.pricingTooltip == expectedTooltip, "Tooltip text mismatch:\n'\(summaryWithPricing.pricingTooltip)' vs '\(expectedTooltip)'")

    let summaryWithoutPricing = ModelSpendSummary(
        rawModelId: "custom/unknown",
        displayName: "Unknown",
        cost: 0.05,
        percentage: 10.0,
        isBYOK: false
    )
    assert(summaryWithoutPricing.pricingTooltip == "Pricing unavailable", "Fallback tooltip mismatch")

    // Verify OpenRouterClient caching with isolated temp file
    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("peek_test_cache_\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tempURL) }
    let client = OpenRouterClient(cacheFileURL: tempURL)
    var catalogMap: [String: ModelCatalogItem] = [:]
    for item in envelope.data {
        catalogMap[item.id] = item
    }
    client.saveModelCatalogToCache(catalogMap)

    let loaded = client.loadCachedModelCatalog(maxAge: 3600)
    assert(loaded != nil, "Failed to load cached model catalog")
    assert(loaded?["deepseek/deepseek-chat"]?.pricing.promptPerMillion == deepseek.pricing.promptPerMillion, "Cached item mismatch")

    // Verify date-versioned slug lookup & deterministic shortest-prefix fallback
    let pricingMap = catalogMap.mapValues { $0.pricing }
    assert(catalogMap.lookupItem(for: "deepseek/deepseek-chat-20261017")?.id == "deepseek/deepseek-chat", "Date slug item lookup mismatch")
    assert(pricingMap.lookupPricing(for: "anthropic/claude-3.5-sonnet-20260922")?.promptPerMillion == 3.00, "Date slug pricing lookup mismatch")

    let prefixMap: [String: ModelPricing] = [
        "anthropic/claude-3.5-sonnet:beta": ModelPricing(prompt: 0.000009, completion: 0.000018),
        "anthropic/claude-3.5-sonnet-v2": ModelPricing(prompt: 0.000003, completion: 0.000015)
    ]
    assert(abs((prefixMap.lookupPricing(for: "anthropic/claude-3.5-sonnet")?.promptPerMillion ?? 0) - 3.00) < 0.001, "Prefix fallback should deterministically pick shortest matching key")

    // Verify dynamic pricing overrides (peak vs off-peak time of day)
    let overridesJSON = """
    {
        "prompt": "0.00000015",
        "completion": "0.0000006",
        "overrides": [
            {
                "utc_days": ["saturday", "sunday"],
                "prompt": "0.00000015",
                "completion": "0.0000006"
            },
            {
                "utc_days": ["monday", "tuesday", "wednesday", "thursday", "friday"],
                "utc_start": 600,
                "utc_end": 1000,
                "prompt": "0.0000003",
                "completion": "0.0000012"
            },
            {
                "utc_days": ["monday", "tuesday", "wednesday", "thursday", "friday"],
                "utc_start": 1000,
                "utc_end": 0,
                "prompt": "0.00000015",
                "completion": "0.0000006"
            },
            {
                "min_prompt_tokens": 32000,
                "prompt": "0.000001",
                "completion": "0.000005"
            }
        ]
    }
    """.data(using: .utf8)!

    let dynamicPricing = try JSONDecoder().decode(ModelPricing.self, from: overridesJSON)
    assert(dynamicPricing.overrides?.count == 4, "Overrides count mismatch")

    var utcCalendar = Calendar(identifier: .gregorian)
    utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!

    // Test Wednesday 08:30 UTC -> Peak ($0.30 / $1.20)
    let wednesdayPeak = utcCalendar.date(from: DateComponents(year: 2026, month: 11, day: 4, hour: 8, minute: 30))!
    assert(abs(dynamicPricing.effectivePromptPerMillion(at: wednesdayPeak) - 0.30) < 0.001, "Wednesday peak prompt rate mismatch")
    assert(abs(dynamicPricing.effectiveCompletionPerMillion(at: wednesdayPeak) - 1.20) < 0.001, "Wednesday peak completion rate mismatch")

    // Test Wednesday 13:30 UTC -> Off-Peak ($0.15 / $0.60)
    let wednesdayOffPeak = utcCalendar.date(from: DateComponents(year: 2026, month: 11, day: 4, hour: 13, minute: 30))!
    assert(abs(dynamicPricing.effectivePromptPerMillion(at: wednesdayOffPeak) - 0.15) < 0.001, "Wednesday off-peak prompt rate mismatch")
    assert(abs(dynamicPricing.effectiveCompletionPerMillion(at: wednesdayOffPeak) - 0.60) < 0.001, "Wednesday off-peak completion rate mismatch")

    // Test Sunday 12:00 UTC -> Weekend ($0.15 / $0.60)
    let sundayOffPeak = utcCalendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12, minute: 0))!
    assert(abs(dynamicPricing.effectivePromptPerMillion(at: sundayOffPeak) - 0.15) < 0.001, "Sunday prompt rate mismatch")
    assert(abs(dynamicPricing.effectiveCompletionPerMillion(at: sundayOffPeak) - 0.60) < 0.001, "Sunday completion rate mismatch")

    // Test midnight wrap-around (e.g. 1500 to 0100)
    let midnightWrapPricing = ModelPricing(
        prompt: 0.00000015,
        completion: 0.0000006,
        overrides: [
            PricingOverride(utcStart: 1500, utcEnd: 100, prompt: 0.000000075, completion: 0.0000003)
        ]
    )
    let nightTime = utcCalendar.date(from: DateComponents(year: 2026, month: 11, day: 4, hour: 18, minute: 0))!
    assert(abs(midnightWrapPricing.effectivePromptPerMillion(at: nightTime) - 0.075) < 0.001, "Midnight wrap 18:00 rate mismatch")
    let earlyMorning = utcCalendar.date(from: DateComponents(year: 2026, month: 11, day: 4, hour: 0, minute: 30))!
    assert(abs(midnightWrapPricing.effectivePromptPerMillion(at: earlyMorning) - 0.075) < 0.001, "Midnight wrap 00:30 rate mismatch")
    let dayTime = utcCalendar.date(from: DateComponents(year: 2026, month: 11, day: 4, hour: 10, minute: 0))!
    assert(abs(midnightWrapPricing.effectivePromptPerMillion(at: dayTime) - 0.15) < 0.001, "Midnight wrap daytime fallback mismatch")

    // Tooltip with dynamic pricing
    let dynamicSummary = ModelSpendSummary(
        rawModelId: "deepseek/deepseek-v4.1-flash",
        displayName: "DeepSeek V4.1 Flash",
        cost: 0.02,
        percentage: 4.0,
        isBYOK: true,
        pricing: dynamicPricing
    )
    assert(dynamicSummary.pricingTooltip(at: wednesdayPeak).contains("$0.30"), "Peak tooltip should show $0.30")
    assert(dynamicSummary.pricingTooltip(at: wednesdayOffPeak).contains("$0.15"), "Off-peak tooltip should show $0.15")

    print("  ✅ Model pricing decoding (string/float), dynamic overrides (peak/off-peak), per-million math, tooltip & disk cache checks passed")
}

@MainActor
func testConnectionHealthStates() {
    let tempConfig = FileManager.default.temporaryDirectory.appendingPathComponent("peek_health_test_\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tempConfig) }
    let resolver = KeyResolver(configFileURL: tempConfig)
    let engine = SpendEngine(keyResolver: resolver)

    let now = Date(timeIntervalSince1970: 1792472400)

    // 1. Unconfigured state
    assert(!engine.isKeyConfigured, "Initial isKeyConfigured should be false without key")
    assert(engine.connectionState == .unauthorized, "Initial state without key should be unauthorized")
    assert(engine.menuBarTitle == "⚡ Setup Key", "menuBarTitle should prompt Setup Key")
    assert(engine.footerStatusText(relativeTo: now) == "No Management Key", "footer status should indicate no key")

    // 2. Unauthorized state with configured key
    engine.isKeyConfigured = true
    engine.connectionState = .unauthorized
    assert(engine.menuBarTitle == "⚡ Key Error", "menuBarTitle should show Key Error on unauthorized")
    assert(engine.footerStatusText(relativeTo: now) == "Invalid Management Key", "footer status should indicate invalid key")

    // 3. Syncing state (initial vs subsequent)
    engine.connectionState = .syncing
    engine.lastUpdated = nil
    assert(engine.menuBarTitle == "⚡ Loading...", "menuBarTitle should show Loading... on initial sync")
    assert(engine.footerStatusText(relativeTo: now) == "Syncing...", "footer status should show Syncing...")

    engine.lastUpdated = now.addingTimeInterval(-60)
    engine.todaySpend = 1.25
    assert(engine.menuBarTitle == "⚡ $1.25 today", "menuBarTitle should preserve spend during subsequent sync")

    // 4. Active state with relative time formatting
    engine.connectionState = .active
    assert(engine.menuBarTitle == "⚡ $1.25 today", "menuBarTitle active mismatch")
    assert(engine.footerStatusText(relativeTo: now) == "Synced 1m ago", "footer status relative time mismatch")

    let thirtySecAgo = now.addingTimeInterval(-30)
    engine.lastUpdated = thirtySecAgo
    assert(engine.footerStatusText(relativeTo: now) == "Synced just now", "footer status 'just now' mismatch")

    let twoHoursAgo = now.addingTimeInterval(-7200)
    engine.lastUpdated = twoHoursAgo
    assert(engine.footerStatusText(relativeTo: now) == "Synced 2h ago", "footer status '2h ago' mismatch")

    let oneDayAgo = now.addingTimeInterval(-86400)
    engine.lastUpdated = oneDayAgo
    assert(engine.footerStatusText(relativeTo: now) == "Synced 1d ago", "footer status '1d ago' mismatch")

    // 5. Offline state (with and without cached data)
    engine.connectionState = .offline
    engine.lastUpdated = nil
    assert(engine.menuBarTitle == "⚡ Offline", "menuBarTitle offline without cached data mismatch")
    assert(engine.footerStatusText(relativeTo: now) == "Offline", "footer status offline without cached data mismatch")

    engine.lastUpdated = now.addingTimeInterval(-300)
    assert(engine.menuBarTitle == "⚡ $1.25 today ⚠️", "menuBarTitle offline with cached data mismatch")
    assert(engine.footerStatusText(relativeTo: now) == "Offline · Synced 5m ago", "footer status offline with cached data mismatch")

    print("  ✅ Connection & Authentication Health States (active, syncing, unauthorized, offline) passed")
}

@MainActor
func testSpikeguardDetection() {
    let engine = SpendEngine()
    engine.notificationsEnabled = false
    engine.spikeguardThreshold = 0.75
    let models = [ModelSpendSummary(rawModelId: "xiaomi/mimo-v2.6-flash", displayName: "MiMo V2.6-flash", cost: 1.20, percentage: 80.0, isBYOK: true)]
    let now = Date()

    // 1. Normal incremental spend under threshold: no alert
    engine.evaluateSpikeguard(previousSpend: 0.10, currentSpend: 0.30, topModels: models, isWakeup: false, now: now)
    assert(engine.activeSpikeAlert == nil, "Spike alert should not trigger under threshold")

    // 2. Spend surge >= $0.75: triggers alert with correct delta, model, and status
    engine.evaluateSpikeguard(previousSpend: 0.30, currentSpend: 1.25, topModels: models, isWakeup: false, now: now)
    assert(engine.activeSpikeAlert != nil, "Spike alert should trigger for +$0.95 delta")
    assert(abs(engine.activeSpikeAlert!.delta - 0.95) < 0.001, "Delta should match 0.95")
    assert(engine.activeSpikeAlert!.topModel == "MiMo V2.6-flash", "Top model mismatch")
    assert(!engine.activeSpikeAlert!.isOvernight, "Should not be flagged as overnight")
    assert(engine.menuBarTitle.hasPrefix("⚠️"), "Menu bar title should reflect active spike alert")

    // 3. Cooldown: second surge within 30m is suppressed
    engine.evaluateSpikeguard(previousSpend: 1.25, currentSpend: 2.20, topModels: models, isWakeup: false, now: now.addingTimeInterval(300))
    assert(abs(engine.activeSpikeAlert!.delta - 0.95) < 0.001, "Alert should not have updated during cooldown")

    // 4. Wakeup: overnight surge bypasses cooldown and marks isOvernight = true
    engine.evaluateSpikeguard(previousSpend: 2.20, currentSpend: 3.50, topModels: models, isWakeup: true, now: now.addingTimeInterval(600))
    assert(engine.activeSpikeAlert != nil, "Wakeup surge should fire")
    assert(abs(engine.activeSpikeAlert!.delta - 1.30) < 0.001, "Wakeup delta should be 1.30")
    assert(engine.activeSpikeAlert!.isOvernight, "Wakeup surge must be flagged isOvernight")

    // 5. Midnight rollover: spend reset does not trigger false alert
    engine.evaluateSpikeguard(previousSpend: 3.50, currentSpend: 0.05, topModels: models, isWakeup: false, now: now.addingTimeInterval(3600))
    assert(abs(engine.activeSpikeAlert!.delta - 1.30) < 0.001, "Midnight reset should not trigger spike")

    // 6. Dismiss alert
    engine.dismissSpikeAlert()
    assert(engine.activeSpikeAlert == nil, "Dismiss should clear active alert")

    print("  ✅ Spikeguard surge velocity, wake-from-sleep delta & cooldown checks passed")
}

// MARK: - Main Test Runner
@main
struct PeekCheckRunner {
    static func main() async {
        print("🚀 Running peek-api self-checks...")
        do {
            try testCreditsDecoding()
            testActivityProcessingAndGrouping()
            testModelCleanNames()
            testSpendEngineThresholds()
            testConnectionHealthStates()
            testSpikeguardDetection()
            try testKeyResolverCommandAndConfig()
            try testRealtimeAnalyticsProcessingAndMerging()
            try testRealtimeSnapshotAndDateFormatAlignment()
            testLaunchAtLoginManager()
            try testModelPricingDecodingAndTooltip()
            print("\n🎉 ALL CHECKS PASSED (11/11 suites)")
        } catch {
            print("❌ Check failed with error: \(error)")
            exit(1)
        }
    }
}
