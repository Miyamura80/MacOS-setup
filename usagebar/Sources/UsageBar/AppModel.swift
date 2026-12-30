import AppKit
import Combine
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var readings: [Meter: Reading] = [:]
    @Published private(set) var refreshingCodex = false
    @Published private(set) var refreshingAntigravity = false
    @Published private(set) var refreshingClaude = false
    @Published private(set) var claudeNeedsAccess = false
    @Published private(set) var claudeNeedsSignIn = false
    @Published var loginError: String?
    @Published private(set) var loginEnabled = false
    @Published private(set) var claudeRetryAt: Date?
    @Published private(set) var claudeSignInMessage: String?
    @Published private(set) var openingClaudeSignIn = false
    @Published private(set) var claudeSignInNeedsCode = false
    @Published var claudeSignInCode = ""
    @Published private(set) var history = UsageHistory()
    @Published private(set) var historyError: String?
    @Published var historyRange: UsageHistoryRange = .week
    @Published var historySelection: Date?
    @Published var confirmHistoryClear = false
    var refreshing: Bool { refreshingCodex || refreshingClaude || refreshingAntigravity }

    func isRefreshing(_ provider: UsageProvider) -> Bool {
        switch provider {
        case .codex: return refreshingCodex
        case .claude: return refreshingClaude
        case .antigravity: return refreshingAntigravity
        }
    }

    let demo: Bool
    private var timer: Timer?
    private var started = false
    private var claudeSignInTask: Task<Void, Never>?
    private var submittedClaudeCode: String?
    private var pendingPlanChanges: Set<UsageProvider> = []
    private let historyStore: UsageHistoryStore?
    private var historyWritesBlocked = false
    private let codexFetch: @Sendable () async throws -> [Meter: UsageWindow]
    private let claudeFetch: @Sendable (Bool) async throws -> [Meter: UsageWindow]
    private let antigravityFetch: @Sendable () async throws -> [Meter: UsageWindow]
    private let loginStatus: () -> SMAppService.Status
    private let changeLogin: (Bool) throws -> Void
    var onUpdate: (() -> Void)?

    init(demo: Bool = false, historyStore: UsageHistoryStore? = nil,
         codexFetch: @escaping @Sendable () async throws -> [Meter: UsageWindow] = { try await CodexProvider.fetch() },
         claudeFetch: @escaping @Sendable (Bool) async throws -> [Meter: UsageWindow] = { try await ClaudeProvider.fetch(allowKeychainPrompt: $0) },
         antigravityFetch: @escaping @Sendable () async throws -> [Meter: UsageWindow] = { try await AntigravityProvider.fetch() },
         loginStatus: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
         changeLogin: @escaping (Bool) throws -> Void = {
             if $0 { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
         }) {
        self.demo = demo
        self.codexFetch = codexFetch
        self.claudeFetch = claudeFetch
        self.antigravityFetch = antigravityFetch
        self.loginStatus = loginStatus
        self.changeLogin = changeLogin
        self.historyStore = demo ? nil : historyStore
        if let store = self.historyStore {
            do { history = try store.load() }
            catch {
                historyError = "Saved history could not be loaded. New readings are kept for this session."
                historyWritesBlocked = true // Keep the store available for an explicit clear.
            }
        }
        refreshLoginStatus()
        if demo {
            historyRange = .day
            history = .demo(now: Date())
            for sample in history.samples.suffix(Meter.allCases.count) {
                readings[sample.meter] = Reading(window: try? UsageWindow(used: sample.used, resetsAt: sample.resetsAt, plan: sample.plan),
                                                 fetchedAt: sample.date)
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        guard !demo else { onUpdate?(); return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh(manual: Bool = false) {
        guard !demo else { return }
        // Claude Code may have updated the subscription on its stored login.
        if manual && !refreshingClaude { ClaudeProvider.clearCachedCredentials() }
        refreshCodex()
        refreshClaude()
        refreshAntigravity()
    }

    private func refreshAntigravity() {
        guard !refreshingAntigravity else { return }
        refreshingAntigravity = true
        Task {
            defer { refreshingAntigravity = false; onUpdate?() }
            do { set(.antigravity, windows: try await antigravityFetch()) }
            catch {
                for meter in UsageProvider.antigravity.meters { fail(meter, error: error) }
            }
        }
    }

    private func refreshCodex() {
        guard !refreshingCodex else { return }
        refreshingCodex = true
        Task {
            defer { refreshingCodex = false; onUpdate?() }
            do { set(.codex, windows: try await codexFetch()) }
            catch { for meter in UsageProvider.codex.meters { fail(meter, error: error) } }
        }
    }

    func refreshClaude(allowKeychainPrompt: Bool = false) {
        guard !demo, !refreshingClaude, claudeRetryAt.map({ $0 <= Date() }) ?? true else { return }
        refreshingClaude = true
        Task {
            defer {
                refreshingClaude = false
                if !openingClaudeSignIn { claudeSignInMessage = nil }
                onUpdate?()
            }
            do {
                let windows = try await claudeFetch(allowKeychainPrompt)
                claudeRetryAt = nil
                claudeNeedsAccess = false
                claudeNeedsSignIn = false
                set(.claude, windows: windows)
            } catch {
                claudeNeedsAccess = false
                claudeNeedsSignIn = false
                if case UsageError.throttled(let date) = error { claudeRetryAt = date }
                if case UsageError.keychainAccessRequired = error { claudeNeedsAccess = true }
                if case UsageError.claudeSignInRequired = error { claudeNeedsSignIn = true }
                fail(.claudeWeek, error: error)
                fail(.claudeSession, error: error)
            }
        }
    }

    func markPlanChange(_ provider: UsageProvider) {
        guard !demo else { return }
        pendingPlanChanges.insert(provider)
        historySelection = nil
        switch provider {
        case .codex: refreshCodex()
        case .claude:
            ClaudeProvider.clearCachedCredentials()
            refreshClaude()
        case .antigravity: refreshAntigravity()
        }
    }

    private func set(_ provider: UsageProvider, windows: [Meter: UsageWindow]) {
        let now = Date()
        for meter in provider.meters {
            guard let window = windows[meter] else {
                readings[meter] = Reading(error: "This account didn’t report this usage window.")
                continue
            }
            readings[meter] = Reading(window: window, fetchedAt: now)
        }
        guard !windows.isEmpty else { return }
        history.record(provider, windows: windows, at: now, planChanged: pendingPlanChanges.remove(provider) != nil)
        saveHistory()
    }

    private func saveHistory() {
        guard let store = historyStore, !historyWritesBlocked else { return }
        do { history = try store.save(history); historyError = nil }
        catch { historyError = "History is available for this session but could not be saved." }
    }

    func clearHistory() {
        do {
            try historyStore?.clear()
            historyWritesBlocked = false
            history.clear()
            pendingPlanChanges.removeAll()
            historySelection = nil
            historyError = nil
        } catch { historyError = "History could not be cleared. Saved readings were kept." }
    }

    func finishClaudeSignIn() {
        // Reauthentication does not imply an account change or authorize deleting
        // prior observations. History is removed only through Clear Usage History.
        claudeSignInMessage = "Signed in to Claude."
        refreshClaude(allowKeychainPrompt: true)
    }

    private func fail(_ meter: Meter, error: Error) {
        var reading = readings[meter] ?? Reading()
        reading.error = error.localizedDescription
        readings[meter] = reading
    }

    func refreshLoginStatus() {
        let status = loginStatus()
        loginEnabled = status == .enabled
        loginError = status == .requiresApproval
            ? "Allow UsageBar in System Settings → General → Login Items." : nil
    }

    func signInToClaude() {
        guard !demo, !openingClaudeSignIn else { return }
        ClaudeProvider.clearCachedCredentials()
        openingClaudeSignIn = true
        claudeSignInNeedsCode = false
        claudeSignInCode = ""
        submittedClaudeCode = nil
        claudeSignInMessage = "Opening Claude sign-in…"
        claudeSignInTask = Task { [self] in
            defer {
                openingClaudeSignIn = false
                claudeSignInNeedsCode = false
                claudeSignInCode = ""
                submittedClaudeCode = nil
                claudeSignInTask = nil
            }
            do {
                try await ClaudeSignIn.run(manualCode: { await self.takeClaudeCode() }) { url in
                    try await MainActor.run { [self] in
                        guard NSWorkspace.shared.open(ClaudeSignIn.browserURL(url)) else {
                            throw UsageError.message("Could not open your browser. Try again.")
                        }
                        self.claudeSignInNeedsCode = !ClaudeSignIn.usesLocalCallback(url)
                        self.claudeSignInMessage = self.claudeSignInNeedsCode
                            ? "Sign in in your browser, then paste the authorization code below."
                            : "Complete sign-in in your browser."
                    }
                }
                try Task.checkCancellation()
                finishClaudeSignIn()
            } catch is CancellationError {
                claudeSignInMessage = "Sign-in cancelled."
            } catch {
                claudeSignInMessage = error.localizedDescription
            }
        }
    }

    func submitClaudeSignInCode() {
        let code = claudeSignInCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = code.split(separator: "#", omittingEmptySubsequences: false)
        guard openingClaudeSignIn, claudeSignInNeedsCode, parts.count == 2,
              parts.allSatisfy({ !$0.isEmpty }), code.utf8.count <= 8192,
              !code.contains("\n"), !code.contains("\r") else {
            claudeSignInMessage = "Paste the full authorization code shown by Claude, including the # section."
            return
        }
        submittedClaudeCode = code
        claudeSignInCode = ""
        claudeSignInMessage = "Completing Claude sign-in…"
    }

    private func takeClaudeCode() -> String? {
        defer { submittedClaudeCode = nil }
        return submittedClaudeCode
    }

    func cancelClaudeSignIn() {
        claudeSignInTask?.cancel()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            let status = loginStatus()
            if enabled && status != .enabled && status != .requiresApproval { try changeLogin(true) }
            if !enabled && status != .notRegistered { try changeLogin(false) }
            refreshLoginStatus()
        } catch {
            loginEnabled = loginStatus() == .enabled
            loginError = error.localizedDescription
        }
    }
}
