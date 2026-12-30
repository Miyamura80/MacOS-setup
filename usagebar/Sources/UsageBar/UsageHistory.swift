import Foundation

enum UsageHistoryRange: String, CaseIterable {
    case day = "24h", week = "7d", month = "30d"
    var duration: TimeInterval {
        switch self {
        case .day: return 86_400
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        }
    }
}

struct UsageSample: Codable, Identifiable, Equatable {
    let meter: Meter
    let date: Date
    let used: Double
    let resetsAt: Date?
    // Optional so existing history remains readable without assigning today's plan to it.
    let plan: String?
    let segment: Date?

    var bucket: String {
        "\(meter.rawValue):\(floor(date.timeIntervalSince1970 / 300)):\(segment?.timeIntervalSince1970 ?? 0)"
    }
    var id: String { "\(meter.rawValue):\(date.timeIntervalSince1970)" }
}

struct UsageHistoryPoint: Identifiable {
    let sample: UsageSample
    var id: String { sample.id }
    let startsSegment: Bool
    let endsSegment: Bool
    var series: String { "\(sample.meter.rawValue):\(sample.segment?.timeIntervalSince1970 ?? 0)" }
}

struct UsageHistory: Codable {
    private(set) var version = 1
    private(set) var samples: [UsageSample] = []

    private static let maxSamples = (Int(UsageHistoryRange.month.duration / 300) + 1) * Meter.allCases.count

    // One successful provider response is a snapshot. Both windows must move to
    // the new series together, even when only one window is added or removed.
    mutating func record(_ provider: UsageProvider, windows: [Meter: UsageWindow],
                         at date: Date = Date(), planChanged: Bool = false) {
        let meters = provider.meters.filter { windows[$0] != nil }
        guard !meters.isEmpty else { return }
        let previous = samples.last { $0.meter.provider == provider && $0.date <= date }
        let oldMeters = provider.meters.filter { meter in
            guard let previous else { return false }
            return samples.last(where: { $0.meter == meter && $0.date <= date })?.date == previous.date
        }
        let tier = meters.compactMap { windows[$0]?.plan }.first
        let changed = planChanged || oldMeters != meters ||
            (tier != nil && previous?.plan != nil && tier != previous?.plan)
        let segment = previous != nil && changed ? date : previous?.segment
        let plan = tier ?? (changed ? nil : previous?.plan)
        let bucket = floor(date.timeIntervalSince1970 / 300)
        samples.removeAll {
            $0.meter.provider == provider && $0.date <= date && $0.segment == segment &&
                floor($0.date.timeIntervalSince1970 / 300) == bucket
        }
        for meter in meters {
            guard let window = windows[meter] else { continue }
            samples.append(UsageSample(meter: meter, date: date, used: window.used, resetsAt: window.resetsAt,
                                       plan: plan, segment: segment))
        }
        prune(now: date)
    }

    mutating func prune(now: Date = Date()) {
        let earliest = now.addingTimeInterval(-UsageHistoryRange.month.duration)
        // A clock rollback can put valid readings in the future. Hide them at
        // query time, keeping them available when the clock catches up.
        samples = Array(samples.filter {
            $0.used.isFinite && (0...100).contains($0.used) && $0.date >= earliest &&
                ($0.resetsAt?.timeIntervalSince1970.isFinite ?? true)
        }.sorted { $0.date < $1.date }.suffix(Self.maxSamples))
    }

    mutating func clear(meters: [Meter] = Meter.allCases) {
        samples.removeAll { meters.contains($0.meter) }
    }

    mutating func merge(_ existing: UsageHistory, now: Date) {
        var buckets: [String: UsageSample] = [:]
        for sample in existing.samples + samples {
            let key = sample.bucket
            if let previous = buckets[key], previous.date > sample.date { continue }
            buckets[key] = sample
        }
        samples = Array(buckets.values)
        prune(now: now)
    }

    func points(for meter: Meter, range: UsageHistoryRange, now: Date) -> [UsageHistoryPoint] {
        let earliest = now.addingTimeInterval(-range.duration)
        let selected = samples.filter { $0.meter == meter && $0.date >= earliest && $0.date <= now }
        return selected.indices.map { index in
            let sample = selected[index]
            let previous = index > 0 ? selected[index - 1].segment : nil
            let starts = sample.segment != previous && (sample.segment ?? .distantPast) >= earliest
            let ends = index + 1 == selected.count || selected[index + 1].segment != sample.segment
            return UsageHistoryPoint(sample: sample, startsSegment: starts, endsSegment: ends)
        }
    }

    // Inspect a single provider response. Taking the nearest sample for each
    // meter independently could bring back a retired quota from an older plan.
    func snapshot(for provider: UsageProvider, range: UsageHistoryRange, now: Date,
                  selection: Date?) -> [Meter: UsageSample] {
        let earliest = now.addingTimeInterval(-range.duration)
        let visible = samples.filter { $0.meter.provider == provider && $0.date >= earliest && $0.date <= now }
        guard var closest = visible.last else { return [:] }
        if let time = selection {
            for sample in visible where abs(sample.date.timeIntervalSince(time)) < abs(closest.date.timeIntervalSince(time)) {
                closest = sample
            }
        }
        var result: [Meter: UsageSample] = [:]
        for sample in visible where sample.date == closest.date { result[sample.meter] = sample }
        return result
    }

    static func demo(now: Date) -> UsageHistory {
        var history = UsageHistory()
        for index in 0...144 {
            let date = now.addingTimeInterval(Double(index - 144) * 600)
            var windows: [Meter: UsageWindow] = [:]
            for meter in Meter.allCases {
                let used: Double
                let reset: Date
                switch meter {
                case .codexWeek:
                    used = index < 72 ? 40 + Double(index) / 3 : 9 + 29 * Double(index - 72) / 72
                    reset = now.addingTimeInterval(259_200)
                case .codexSession:
                    used = Double((index + 21) % 30) * 2
                    reset = date.addingTimeInterval(Double(30 - (index + 21) % 30) * 600)
                case .claudeWeek:
                    used = 22 + 42 * Double(index) / 144
                    reset = now.addingTimeInterval(259_200)
                case .geminiWeek:
                    used = 4 + 12 * Double(index) / 144
                    reset = now.addingTimeInterval(518_400)
                case .geminiSession:
                    used = Double((index + 26) % 30) * 3.25
                    reset = date.addingTimeInterval(Double(30 - (index + 26) % 30) * 600)
                case .claudeSession:
                    used = Double(index % 30) * 21 / 24
                    reset = date.addingTimeInterval(Double(30 - index % 30) * 600)
                }
                let tier = meter.provider == .codex ? (index < 72 ? "Pro" : "Plus") : nil
                windows[meter] = try? UsageWindow(used: used, resetsAt: reset, plan: tier)
            }
            for provider in UsageProvider.allCases {
                history.record(provider, windows: windows, at: date)
            }
        }
        return history
    }
}

struct UsageHistoryStore {
    let url: URL
    var backupDirectory: URL {
        url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-backups", isDirectory: true)
    }
    static var local: UsageHistoryStore {
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/UsageBar")
        return UsageHistoryStore(url: directory.appendingPathComponent("usage-history.json"))
    }

    func load(now: Date = Date()) throws -> UsageHistory {
        guard FileManager.default.fileExists(atPath: url.path) else { return UsageHistory() }
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        guard (size?.intValue ?? Int.max) < 12_000_000 else { throw UsageError.message("Saved usage history is too large.") }
        var history = try JSONDecoder().decode(UsageHistory.self, from: Data(contentsOf: url))
        guard history.version == 1 else { throw UsageError.message("Saved usage history uses a newer format.") }
        history.prune(now: now)
        return history
    }

    @discardableResult
    func save(_ history: UsageHistory, now: Date = Date()) throws -> UsageHistory {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var snapshot = history
        if FileManager.default.fileExists(atPath: url.path) {
            let existing = try load(now: now)
            // Ordinary saves cannot delete existing observations. Only clear()
            // deliberately removes history, after an explicit UI confirmation.
            snapshot.merge(existing, now: now)
            try backup(existing, now: now)
        }
        snapshot.prune(now: now)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return snapshot
    }

    private func backup(_ history: UsageHistory, now: Date) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: backupDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let day = String(ISO8601DateFormatter().string(from: now).prefix(10))
        let destination = backupDirectory.appendingPathComponent(day + ".json")
        if !manager.fileExists(atPath: destination.path) {
            try JSONEncoder().encode(history).write(to: destination, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
        let backups = try manager.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in backups.dropFirst(7) { try manager.removeItem(at: old) }
    }

    func clear() throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: backupDirectory.path) { try manager.removeItem(at: backupDirectory) }
        if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
    }
}
