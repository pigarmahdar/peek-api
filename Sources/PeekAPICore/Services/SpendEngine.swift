import Foundation
import Combine
@preconcurrency import UserNotifications

@MainActor
public final class SpendEngine: ObservableObject {
    @Published public var todaySpend: Double = 0.0
    @Published public var monthSpend: Double = 0.0
    @Published public var walletBalance: Double = 0.0
    @Published public var models: [ModelSpendSummary] = []
    @Published public var status: SpendingStatus = .normal
    @Published public var isLoading: Bool = false
    @Published public var lastUpdated: Date?
    @Published public var errorMessage: String?
    @Published public var isKeyConfigured: Bool = false
    @Published public var connectionState: ConnectionState = .offline
    @Published public var inputKey: String = ""
    @Published public var isEditingKey: Bool = false
    @Published public var hoveredModelId: String? = nil
    @Published public private(set) var modelCatalog: [String: ModelCatalogItem] = [:]

    // Spikeguard Pacing & Overnight Flags
    @Published public var activeSpikeAlert: SpikeAlert? = nil
    public var spikeguardThreshold: Double = 0.75
    public var lastAlertDate: Date? = nil
    public var notificationsEnabled: Bool = true

    public private(set) var modelPricingMap: [String: ModelPricing] = [:]

    // Budget Pacing Configurations
    @Published public var monthlyBudget: Double = 25.00
    @Published public var inputBudget: String = "25.00"
    @Published public var budgetErrorMessage: String? = nil

    public var dailyBudget: Double {
        Self.calculateDailyRate(monthlyBudget: monthlyBudget, on: Date())
    }

    public static func daysInMonth(for date: Date = Date(), calendar: Calendar = .current) -> Int {
        calendar.range(of: .day, in: .month, for: date)?.count ?? 30
    }

    public static func calculateDailyRate(monthlyBudget: Double, on date: Date = Date(), calendar: Calendar = .current) -> Double {
        guard monthlyBudget > 0 else { return 0.0 }
        let days = Double(daysInMonth(for: date, calendar: calendar))
        return monthlyBudget / days
    }

    private let client: OpenRouterClient
    private let keyResolver: KeyResolver
    private var pollingTimer: AnyCancellable?

    public init(client: OpenRouterClient = OpenRouterClient(), keyResolver: KeyResolver = .shared) {
        self.client = client
        self.keyResolver = keyResolver
        self.isKeyConfigured = keyResolver.resolveKey() != nil
        self.connectionState = self.isKeyConfigured ? .offline : .unauthorized
        if let config = keyResolver.loadConfigFile() {
            if let configuredBudget = config.monthlyBudgetTarget, configuredBudget > 0 {
                self.monthlyBudget = configuredBudget
            }
            if let configuredThreshold = config.spikeguardThreshold, configuredThreshold > 0 {
                self.spikeguardThreshold = configuredThreshold
            }
        }
        self.inputBudget = String(format: "%.2f", self.monthlyBudget)
        Task { [weak self] in
            await self?.refreshModelCatalogIfNeeded()
        }
    }

    // MARK: - Menu Bar Display Strings

    public var menuBarTitle: String {
        if !isKeyConfigured {
            return "⚡ Setup Key"
        }
        if connectionState == .unauthorized {
            return "⚡ Key Error"
        }
        if connectionState == .syncing && lastUpdated == nil {
            return "⚡ Loading..."
        }
        if let alert = activeSpikeAlert, Date().timeIntervalSince(alert.timestamp) < 1800 {
            return "⚠️ $\(String(format: "%.2f", todaySpend)) today"
        }
        if connectionState == .offline {
            if lastUpdated != nil {
                return "⚡ $\(String(format: "%.2f", todaySpend)) today ⚠️"
            } else {
                return "⚡ Offline"
            }
        }
        return "⚡ $\(String(format: "%.2f", todaySpend)) today"
    }

    public static func relativeTimeString(from date: Date, to now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 {
            return "just now"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m ago"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h ago"
        }
        let days = hours / 24
        return "\(days)d ago"
    }

    public func footerStatusText(relativeTo now: Date = Date()) -> String {
        switch connectionState {
        case .syncing:
            return "Syncing..."
        case .unauthorized:
            return isKeyConfigured ? "Invalid Management Key" : "No Management Key"
        case .offline:
            if let last = lastUpdated {
                return "Offline · Synced \(Self.relativeTimeString(from: last, to: now))"
            } else {
                return "Offline"
            }
        case .active:
            if let last = lastUpdated {
                return "Synced \(Self.relativeTimeString(from: last, to: now))"
            } else {
                return "Active"
            }
        }
    }

    public var monthPercentage: Int {
        guard monthlyBudget > 0 else { return 0 }
        return Int((monthSpend / monthlyBudget) * 100.0)
    }

    // MARK: - Polling & Refresh

    public func startPolling(interval: TimeInterval = 300) { // 5 minutes default
        Task {
            await refresh()
        }

        pollingTimer?.cancel()
        pollingTimer = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { [weak self] in
                    await self?.refresh()
                }
            }
    }

    public func refresh(isWakeup: Bool = false) async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil

        let resolver = self.keyResolver
        let (resolvedKey, config) = await Task.detached(priority: .userInitiated) {
            (resolver.resolveKey(), resolver.loadConfigFile())
        }.value

        isKeyConfigured = resolvedKey != nil
        if let configuredBudget = config?.monthlyBudgetTarget, configuredBudget > 0 {
            self.monthlyBudget = configuredBudget
            if !isEditingKey {
                self.inputBudget = String(format: "%.2f", configuredBudget)
            }
        }
        if let configuredThreshold = config?.spikeguardThreshold, configuredThreshold > 0 {
            self.spikeguardThreshold = configuredThreshold
        }

        guard isKeyConfigured else {
            isLoading = false
            connectionState = .unauthorized
            errorMessage = OpenRouterError.missingKey.localizedDescription
            return
        }

        connectionState = .syncing

        do {
            async let creditsTask = client.fetchCredits()
            async let activityTask = client.fetchActivity(modelPricing: self.modelPricingMap)

            let (credits, activity) = try await (creditsTask, activityTask)

            let previousTodaySpend = self.todaySpend
            let hadPreviousData = self.lastUpdated != nil

            self.walletBalance = credits.remainingBalance
            self.todaySpend = activity.todaySpend
            self.monthSpend = activity.monthToDateSpend
            self.models = activity.topModelsToday
            self.status = calculateStatus(for: activity.todaySpend)
            self.lastUpdated = Date()
            self.errorMessage = nil
            self.connectionState = .active

            if hadPreviousData {
                evaluateSpikeguard(previousSpend: previousTodaySpend, currentSpend: activity.todaySpend, topModels: activity.topModelsToday, isWakeup: isWakeup)
            }

            // Refresh model catalog in background if not loaded or cache needs update
            Task { [weak self] in
                await self?.refreshModelCatalogIfNeeded()
            }
        } catch let error as OpenRouterError {
            self.errorMessage = error.localizedDescription
            if error == .missingKey || error == .unauthorized {
                self.connectionState = .unauthorized
            } else {
                self.connectionState = .offline
            }
        } catch {
            self.errorMessage = error.localizedDescription
            self.connectionState = .offline
        }

        isLoading = false
    }

    public func refreshModelCatalogIfNeeded(forceRefresh: Bool = false) async {
        do {
            let catalog = try await client.fetchModelCatalog(forceRefresh: forceRefresh)
            self.modelCatalog = catalog
            self.modelPricingMap = catalog.mapValues { $0.pricing }
            attachPricingToModels()
        } catch {
            // Non-fatal background error
        }
    }

    private func attachPricingToModels() {
        guard !modelCatalog.isEmpty else { return }
        self.models = self.models.map { item in
            guard item.pricing == nil, let catalogItem = modelCatalog.lookupItem(for: item.rawModelId) else {
                return item
            }
            return ModelSpendSummary(
                rawModelId: item.rawModelId,
                displayName: item.displayName,
                cost: item.cost,
                percentage: item.percentage,
                isBYOK: item.isBYOK,
                pricing: catalogItem.pricing
            )
        }
    }

    public func calculateStatus(for spend: Double, dailyRate: Double? = nil) -> SpendingStatus {
        let rate = dailyRate ?? dailyBudget
        guard rate > 0 else {
            return spend > 0 ? .alert : .normal
        }
        if spend > rate * 3.0 {
            return .alert
        } else if spend > rate * 1.0 {
            return .warning
        } else {
            return .normal
        }
    }

    @discardableResult
    public func saveBudget(_ text: String) -> Bool {
        let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "$ ").union(.whitespacesAndNewlines))
        guard let value = Double(cleaned), value > 0 else {
            self.budgetErrorMessage = "Enter a valid budget amount (> $0)"
            return false
        }
        self.budgetErrorMessage = nil
        self.monthlyBudget = value
        self.inputBudget = String(format: "%.2f", value)
        self.status = calculateStatus(for: todaySpend)
        return keyResolver.saveBudgetTarget(value)
    }

    // MARK: - Spikeguard Surge Detection

    public func evaluateSpikeguard(previousSpend: Double, currentSpend: Double, topModels: [ModelSpendSummary], isWakeup: Bool = false, now: Date = Date()) {
        guard currentSpend >= previousSpend else { return }
        let delta = currentSpend - previousSpend
        guard delta >= spikeguardThreshold else { return }

        // Cooldown: suppress alerts within 30m unless waking from sleep
        if !isWakeup, let last = lastAlertDate, now.timeIntervalSince(last) < 1800 {
            return
        }

        lastAlertDate = now
        let topModelName = topModels.first?.displayName ?? "Unknown Model"
        let alert = SpikeAlert(delta: delta, topModel: topModelName, timestamp: now, isOvernight: isWakeup)
        self.activeSpikeAlert = alert
        sendSpikeNotification(alert)
    }

    public func dismissSpikeAlert() {
        self.activeSpikeAlert = nil
    }

    public func sendSpikeNotification(_ alert: SpikeAlert) {
        guard notificationsEnabled else { return }

        let title = alert.isOvernight ? "⚠️ Spikeguard: Overnight Surge" : "⚠️ Spikeguard: Spend Spike Alert"
        let formattedDelta = String(format: "$%.2f", alert.delta)
        let body = "+\(formattedDelta) surge detected (Top: \(alert.topModel))"

        if Bundle.main.bundleIdentifier != nil {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                if granted {
                    UNUserNotificationCenter.current().add(request)
                }
            }
        } else {
            // Fallback for terminal/CLI binary execution (pass strings via argv to avoid AppleScript escaping issues)
            let script = """
            on run argv
                display notification (item 1 of argv) with title (item 2 of argv) sound name "default"
            end run
            """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script, body, title]
            try? process.run()
        }
    }

    public func saveKey(_ key: String) async -> Bool {
        let success = keyResolver.saveKey(key)
        if success {
            self.isKeyConfigured = true
            await refresh()
        }
        return success
    }
}
