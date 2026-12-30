import Foundation

extension UsageChecks {
    static func usageHistory() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var history = UsageHistory()
        try history.record(.codex, windows: [.codexWeek: UsageWindow(used: 1, resetsAt: nil)], at: now.addingTimeInterval(-31 * 86_400))
        try history.record(.codex, windows: [.codexWeek: UsageWindow(used: 5, resetsAt: nil)], at: now.addingTimeInterval(-2 * 86_400))
        try history.record(.codex, windows: [.codexWeek: UsageWindow(used: 10, resetsAt: nil)], at: now.addingTimeInterval(-600))
        try history.record(.codex, windows: [.codexWeek: UsageWindow(used: 12, resetsAt: nil)], at: now.addingTimeInterval(-590))
        try expect(history.samples.filter { $0.meter == .codexWeek }.count == 2, "Retain 30 days and coalesce repeated checks in one five-minute bucket")
        try expect(history.points(for: .codexWeek, range: .day, now: now).map(\.sample.used) == [12], "Filter the selected graph range")
        try expect(history.points(for: .codexWeek, range: .week, now: now).count == 2, "Retain earlier points for longer ranges")

        var sessions = UsageHistory()
        let reset = now.addingTimeInterval(-300)
        try sessions.record(.claude, windows: [.claudeSession: UsageWindow(used: 60, resetsAt: reset)], at: now.addingTimeInterval(-900))
        try sessions.record(.claude, windows: [.claudeSession: UsageWindow(used: 65, resetsAt: reset)], at: now.addingTimeInterval(-600))
        try sessions.record(.claude, windows: [.claudeSession: UsageWindow(used: 3, resetsAt: now.addingTimeInterval(17_700))], at: now)
        let points = sessions.points(for: .claudeSession, range: .day, now: now)
        try expect(points.map(\.sample.used) == [60, 65, 3] && Set(points.map(\.series)).count == 1, "Keep points in one continuous series across quota resets")
        let gaps = history.points(for: .codexWeek, range: .week, now: now)
        try expect(gaps.count == 2 && gaps[0].sample.date < gaps[1].sample.date, "Retain both endpoints across overnight gaps")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("UsageBar-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageHistoryStore(url: directory.appendingPathComponent("history.json"))
        try expect(try store.load(now: now).samples.isEmpty, "Start with empty history instead of invented past readings")
        try store.save(history, now: now)
        try expect(try store.load(now: now).samples == history.samples, "Restore recorded history between launches")
        let permissions = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        try expect(permissions?.intValue == 0o600, "Keep saved usage history private to the user")
        history.clear()
        let preserved = try store.save(history, now: now)
        try expect(preserved.samples.count == 2 && (try store.load(now: now)).samples.count == 2,
                   "An empty ordinary save cannot wipe existing history")
        let firstBackups = try FileManager.default.contentsOfDirectory(at: store.backupDirectory, includingPropertiesForKeys: nil)
        try expect(firstBackups.count == 1, "Back up the previous snapshot before replacing the history file")
        let savedBackup = try JSONDecoder().decode(UsageHistory.self, from: Data(contentsOf: firstBackups[0]))
        try expect(savedBackup.samples.count == 2, "A backup preserves the readings from before the save")
        let earlier = now.addingTimeInterval(-3600)
        var rolledBack = try store.load(now: earlier)
        try expect(rolledBack.points(for: .codexWeek, range: .day, now: earlier).isEmpty,
                   "Hide future readings when the clock moves backward")
        try rolledBack.record(.codex, windows: [.codexWeek: UsageWindow(used: 8, resetsAt: nil)], at: earlier)
        try store.save(rolledBack, now: earlier)
        try expect(try store.load(now: now).samples.map(\.used) == [5, 8, 12],
                   "Saving after a clock rollback preserves readings when the clock catches up")
        for day in 1...9 { try store.save(history, now: now.addingTimeInterval(Double(day) * 86_400)) }
        let retainedBackups = try FileManager.default.contentsOfDirectory(at: store.backupDirectory, includingPropertiesForKeys: nil)
        try expect(retainedBackups.count == 7, "Retain seven daily backup snapshots")
        try store.clear()
        try expect(try store.load(now: now).samples.isEmpty, "Clear persisted history")
        try expect(!FileManager.default.fileExists(atPath: store.backupDirectory.path), "An explicit clear removes backups as well")
        try Data(#"{"version":99,"samples":[]}"#.utf8).write(to: store.url)
        try rejects { _ = try store.load(now: now) }
        try rejects { _ = try store.save(history, now: now) }
        try expect(try String(contentsOf: store.url, encoding: .utf8).contains("99"), "Do not overwrite an unsupported history file")
    }
}

extension UsageChecks {
    static func subscriptionHistory() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("UsageBar-tiers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageHistoryStore(url: directory.appendingPathComponent("history.json"))
        let legacy = Data(#"{"version":1,"samples":[{"meter":"codexWeek","date":821692700,"used":14}]}"#.utf8)
        var history = try JSONDecoder().decode(UsageHistory.self, from: legacy)
        let old = history.samples[0]
        try expect(old.plan == nil && old.segment == nil, "Legacy history has no inferred plan")

        func windows(_ provider: UsageProvider, _ plan: String?, _ used: Double) throws -> [Meter: UsageWindow] {
            let window = try UsageWindow(used: used, resetsAt: nil, plan: plan)
            return Dictionary(uniqueKeysWithValues: provider.meters.map { ($0, window) })
        }
        try history.record(.codex, windows: windows(.codex, "Pro", 20), at: start)
        try history.record(.claude, windows: windows(.claude, "Max 5×", 12), at: start)
        try history.record(.antigravity, windows: windows(.antigravity, nil, 42), at: start)
        try store.save(history, now: start)
        let change = start.addingTimeInterval(10)
        let now = start.addingTimeInterval(20)
        try history.record(.codex, windows: windows(.codex, "Plus", 51), at: change)
        try history.record(.claude, windows: windows(.claude, "Pro", 35), at: change)
        try history.record(.antigravity, windows: [.geminiWeek: UsageWindow(used: 1, resetsAt: nil)], at: change)
        try store.save(history, now: change)
        history = try store.load(now: change)
        try history.record(.codex, windows: windows(.codex, "Plus", 52), at: now)
        try store.save(history, now: now)
        history = try store.load(now: now)
        try expect(history.samples.contains(old), "Keep unlabeled observations after a plan change and reload")
        for meter in Meter.allCases where meter != .geminiSession {
            let points = history.points(for: meter, range: .day, now: now)
            let recent = points.suffix(2)
            try expect(recent.count == 2 && recent.first?.series != recent.last?.series && recent.last?.startsSegment == true,
                       "Separate changed subscriptions or window sets within one bucket for \(meter)")
        }
        let current = history.snapshot(for: .codex, range: .day, now: now, selection: nil)
        let previous = history.snapshot(for: .codex, range: .day, now: now, selection: start)
        try expect(current[.codexSession]?.used == 52 && current[.codexWeek]?.plan == "Plus" &&
                   previous[.codexSession]?.used == 20 && previous[.codexWeek]?.plan == "Pro",
                   "Inspect each plan at the original percentages without rescaling")
        try expect(history.samples.filter { $0.meter == .codexSession }.count == 2,
                   "Repeated checks on the same plan still coalesce")
        let gemini = history.snapshot(for: .antigravity, range: .day, now: now, selection: nil)
        try expect(gemini[.geminiWeek]?.used == 1 && gemini[.geminiSession] == nil, "Never show a retired window as current")
        let later = now.addingTimeInterval(600)
        try history.record(.codex, windows: windows(.codex, "Pro", 3), at: later)
        let returns = history.points(for: .codexSession, range: .day, now: later)
        try expect(Set(returns.map(\.series)).count == 3, "Returning to a previous plan must not reconnect its old line")
    }
}
