import Foundation
import ServiceManagement

private actor RefreshFixture {
    private var continuation: CheckedContinuation<[Meter: UsageWindow], Error>?
    private var codexCalls = 0
    private var released = false
    private var antigravityCalls = 0
    func antigravity() throws -> [Meter: UsageWindow] {
        antigravityCalls += 1
        guard antigravityCalls == 1 else { throw UsageError.message("Test offline") }
        return [.geminiWeek: try UsageWindow(used: 16, resetsAt: nil),
                .geminiSession: try UsageWindow(used: 65, resetsAt: nil)]
    }
    func codex() throws -> [Meter: UsageWindow] {
        codexCalls += 1
        if codexCalls == 3 { throw UsageError.message("Test offline") }
        return [.codexWeek: try UsageWindow(used: Double(codexCalls), resetsAt: nil)]
    }
    func blockedClaude() async throws -> [Meter: UsageWindow] {
        if released { return [:] }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func releaseClaude() { released = true; continuation?.resume(returning: [:]); continuation = nil }
}

extension UsageChecks {
    @MainActor
    static func reconnectPreservesHistory() async throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("UsageBar-reconnect-history-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: directory) }
        let store = UsageHistoryStore(url: directory.appendingPathComponent("history.json"))
        let now = Date()
        var history = UsageHistory()
        for provider in UsageProvider.allCases {
            let window = try UsageWindow(used: 15, resetsAt: now.addingTimeInterval(3600))
            let windows = Dictionary(uniqueKeysWithValues: provider.meters.map { ($0, window) })
            history.record(provider, windows: windows, at: now.addingTimeInterval(-3600))
        }
        try store.save(history)
        let oldIDs = Set(history.samples.map(\.id))
        let model = AppModel(historyStore: store, claudeFetch: { allowPrompt in
            try expect(allowPrompt, "A completed explicit sign-in can request credential access")
            return [.claudeWeek: try UsageWindow(used: 20, resetsAt: now.addingTimeInterval(3600)),
                    .claudeSession: try UsageWindow(used: 5, resetsAt: now.addingTimeInterval(7200))]
        })
        model.finishClaudeSignIn()
        try await waitUntil { !model.refreshingClaude }
        try expect(oldIDs.isSubset(of: Set(model.history.samples.map(\.id))), "Reconnect must retain all earlier readings")
        try expect(oldIDs.isSubset(of: Set(try store.load().samples.map(\.id))), "Reconnect must preserve earlier readings on disk")
        try expect(model.history.samples.count == oldIDs.count + 2, "Append fresh Claude readings after reconnect without deleting the old ones")
        model.clearHistory()
        try expect(model.history.samples.isEmpty && (try store.load()).samples.isEmpty, "An explicit clear still removes recorded history")

        try store.save(history)
        try store.save(history)
        let unreadable = Data(#"{"version":99,"samples":[]}"#.utf8)
        try unreadable.write(to: store.url)
        let recovery = AppModel(historyStore: store, claudeFetch: { _ in
            [.claudeWeek: try UsageWindow(used: 25, resetsAt: nil)]
        })
        recovery.refreshClaude()
        try await waitUntil { !recovery.refreshingClaude }
        try expect(recovery.historyError != nil && (try Data(contentsOf: store.url)) == unreadable,
                   "Do not overwrite unreadable history on refresh")
        recovery.clearHistory()
        try expect(recovery.historyError == nil && !manager.fileExists(atPath: store.url.path) &&
                   !manager.fileExists(atPath: store.backupDirectory.path),
                   "Confirmed clear removes the unreadable file and its backups")
        recovery.refreshClaude()
        try await waitUntil { !recovery.refreshingClaude }
        try expect(try store.load().samples.map(\.used) == [25], "Resume saving after an explicit clear")
    }

    @MainActor
    static func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !predicate() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure(description: "Model condition timed out") }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    @MainActor
    static func independentRefreshes() async throws {
        let fixture = RefreshFixture()
        let model = AppModel(codexFetch: { try await fixture.codex() },
                             claudeFetch: { _ in try await fixture.blockedClaude() },
                             antigravityFetch: { try await fixture.antigravity() })
        model.refresh()
        try await waitUntil { !model.refreshingCodex && !model.refreshingAntigravity && model.refreshingClaude }
        try expect(model.readings[.codexWeek]?.window?.used == 1, "Codex completes while Claude waits")
        try expect(model.readings[.geminiWeek]?.window?.used == 16 && model.readings[.geminiSession]?.window?.used == 65,
                   "Both Gemini limits update while Claude waits")
        model.refresh()
        try await waitUntil { !model.refreshingCodex && !model.refreshingAntigravity }
        for meter in UsageProvider.antigravity.meters {
            try expect(model.readings[meter]?.window != nil && model.readings[meter]?.isStale() == true,
                       "Offline Antigravity keeps its last reading marked stale")
            try expect(model.history.samples.filter { $0.meter == meter }.map(\.used) == [meter == .geminiWeek ? 16 : 65],
                       "A failed Gemini check records no new data")
        }
        try expect(model.readings[.codexWeek]?.window?.used == 2, "A blocked Claude check cannot prevent another Codex refresh")
        model.refresh()
        try await waitUntil { !model.refreshingCodex }
        try expect(model.readings[.codexWeek]?.window?.used == 2, "Retain cached usage after failure")
        try expect(model.readings[.codexWeek]?.isStale() == true, "Mark retained data stale")
        try expect(model.history.samples.filter({ $0.meter == .codexWeek }).last?.used == 2 &&
                   model.history.samples.filter({ $0.meter == .codexWeek }).allSatisfy({ [1, 2].contains($0.used) }),
                   "Record successful readings, coalesce quick refreshes, and never append failed checks as zero")
        await fixture.releaseClaude()
        try await waitUntil { !model.refreshingClaude }
        // Force release-before-registration rather than relying on the scheduler to expose it.
        let earlyFixture = RefreshFixture()
        await earlyFixture.releaseClaude()
        let earlyModel = AppModel(claudeFetch: { _ in try await earlyFixture.blockedClaude() })
        earlyModel.refreshClaude()
        try await waitUntil { !earlyModel.refreshingClaude }
    }

    @MainActor
    static func cooldownAndKeychain() async throws {
        let model = AppModel(codexFetch: { [.codexWeek: try UsageWindow(used: 0, resetsAt: nil)] }, claudeFetch: { _ in
            throw UsageError.throttled(Date().addingTimeInterval(900))
        }, antigravityFetch: { [:] })
        model.refresh()
        try await waitUntil { !model.refreshing }
        try expect(model.claudeRetryAt != nil, "Record Claude cooldown")
        model.refreshClaude(allowKeychainPrompt: true)
        try expect(!model.refreshingClaude, "Manual and explicit-auth refreshes cannot bypass cooldown")
        let keychain = AppModel(codexFetch: { [.codexWeek: try UsageWindow(used: 0, resetsAt: nil)] }, claudeFetch: { allowPrompt in
            if !allowPrompt { throw UsageError.keychainAccessRequired }
            return [.claudeWeek: try UsageWindow(used: 50, resetsAt: nil)]
        }, antigravityFetch: { [:] })
        keychain.refresh()
        try await waitUntil { !keychain.refreshing }
        try expect(keychain.claudeNeedsAccess, "Expose an explicit Keychain action after a non-interactive check")
        keychain.refreshClaude(allowKeychainPrompt: true)
        try await waitUntil { !keychain.refreshingClaude }
        try expect(!keychain.claudeNeedsAccess && keychain.readings[.claudeWeek]?.window?.used == 50, "Explicit access can recover the provider")
        try expect(keychain.readings[.claudeSession]?.window == nil, "A missing session window stays unavailable")
        let expired = AppModel(codexFetch: { [.codexWeek: try UsageWindow(used: 2, resetsAt: nil)] }, claudeFetch: { _ in
            throw UsageError.claudeSignInRequired
        }, antigravityFetch: { [:] })
        expired.refresh()
        try await waitUntil { !expired.refreshing }
        try expect(expired.claudeNeedsSignIn && !expired.claudeNeedsAccess, "Offer Reconnect when credential renewal cannot complete")
        try expect(expired.readings[.codexWeek]?.window?.used == 2, "Claude renewal failure never blocks Codex refresh")
        try expect(expired.history.samples.allSatisfy({ $0.meter == .codexWeek }), "Do not record authentication failures as zero usage")
    }
}

@MainActor
private final class LoginFixture {
    var status = SMAppService.Status.requiresApproval
    var changes: [Bool] = []
    func change(_ enabled: Bool) { changes.append(enabled); status = enabled ? .enabled : .notRegistered }
}

extension UsageChecks {
    @MainActor
    static func loginState() throws {
        let fixture = LoginFixture()
        let model = AppModel(loginStatus: { fixture.status }, changeLogin: { fixture.change($0) })
        try expect(!model.loginEnabled && model.loginError != nil, "Expose pending System Settings approval")
        fixture.status = .enabled
        model.setLaunchAtLogin(true)
        try expect(fixture.changes.isEmpty, "A stale off-state must not unregister an approved service")
        try expect(model.loginEnabled && model.loginError == nil, "Re-read external approval")
        model.setLaunchAtLogin(false)
        try expect(fixture.changes == [false] && !model.loginEnabled, "Honor the requested disabled state")
        fixture.status = .enabled
        model.refreshLoginStatus()
        try expect(model.loginEnabled, "Refresh state after returning from System Settings")
    }
}

extension UsageChecks {
    @MainActor
    static func subscriptionRefresh() async throws {
        let model = AppModel(codexFetch: { [.codexSession: try UsageWindow(used: 19, resetsAt: nil)] },
                             claudeFetch: { _ in [.claudeWeek: try UsageWindow(used: 20, resetsAt: nil)] },
                             antigravityFetch: { [.geminiWeek: try UsageWindow(used: 40, resetsAt: nil)] })
        model.refresh()
        try await waitUntil { !model.refreshing }
        try expect(UsageProvider.codex.visibleMeters(in: model.readings) == [.codexSession] &&
                   UsageProvider.claude.visibleMeters(in: model.readings) == [.claudeWeek] &&
                   UsageProvider.antigravity.visibleMeters(in: model.readings) == [.geminiWeek],
                   "Show only reported windows in the tray and provider rows")
        model.markPlanChange(.antigravity)
        try await waitUntil { !model.refreshing }
        let points = model.history.points(for: .geminiWeek, range: .week, now: Date())
        try expect(points.count == 2 && points.last?.startsSegment == true,
                   "Mark a change when no tier is available and the meters stay the same")
        try expect(model.history.samples.filter { $0.meter.provider != .antigravity }.allSatisfy { $0.segment == nil },
                   "A manual marker applies only to the selected provider")
    }
}
