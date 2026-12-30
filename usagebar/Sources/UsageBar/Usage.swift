import Foundation
import CoreFoundation

struct UsageWindow: Equatable, Sendable {
    let used: Double
    let resetsAt: Date?
    let plan: String?
    var percentageText: String { used > 0 && used < 1 ? "<1%" : "\(Int(used.rounded()))%" }

    init(used: Double, resetsAt: Date?, plan: String? = nil) throws {
        guard used.isFinite, (0...100).contains(used),
              resetsAt?.timeIntervalSince1970.isFinite ?? true else { throw UsageError.invalidResponse }
        self.used = used
        self.resetsAt = resetsAt
        self.plan = plan
    }
}

enum UsageProvider: String, CaseIterable, Identifiable {
    case codex, claude, antigravity
    var id: Self { self }
    var title: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .antigravity: return "Gemini · Antigravity"
        }
    }
    var meters: [Meter] { Meter.allCases.filter { $0.provider == self } }

    func visibleMeters(in readings: [Meter: Reading]) -> [Meter] {
        let reported = meters.filter { readings[$0]?.window != nil }
        return reported.isEmpty ? meters : reported
    }

    func plan(in readings: [Meter: Reading]) -> String? {
        meters.compactMap { readings[$0]?.window?.plan }.first
    }
}

enum Meter: String, CaseIterable, Identifiable, Codable {
    case codexWeek, codexSession, claudeWeek, claudeSession, geminiWeek, geminiSession
    var id: Self { self }
    var provider: UsageProvider {
        switch self {
        case .codexWeek, .codexSession: return .codex
        case .claudeWeek, .claudeSession: return .claude
        case .geminiWeek, .geminiSession: return .antigravity
        }
    }
    var title: String { provider.title }
    var period: String { self == .codexSession || self == .claudeSession || self == .geminiSession ? "5 hours" : "Weekly" }
}

struct Reading {
    var window: UsageWindow?
    var fetchedAt: Date?
    var error: String?

    func isStale(at now: Date = Date()) -> Bool {
        guard let fetchedAt else { return true }
        return error != nil || now.timeIntervalSince(fetchedAt) > 600 ||
            (window?.resetsAt.map { $0 <= now } ?? false)
    }
}

enum UsageError: LocalizedError {
    case message(String)
    case invalidResponse
    case keychainAccessRequired
    case claudeSignInRequired
    case throttled(Date)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .invalidResponse: return "Usage data was not recognized. Open the provider’s usage page to check."
        case .keychainAccessRequired: return "Allow Keychain access to connect Claude Code’s sign-in."
        case .claudeSignInRequired: return "Claude’s sign-in could not be renewed. Click Reconnect to sign in again."
        case .throttled(let date): return "Claude limited usage checks. Retrying after \(date.formatted(date: .omitted, time: .shortened))."
        }
    }
}

enum UsageParser {
    // Only copy recognized public tier labels into history, never arbitrary provider
    // strings, account IDs, or the contents of a credential.
    static func plan(_ value: Any?) -> String? {
        guard let name = value as? String else { return nil }
        switch name.lowercased().replacingOccurrences(of: "_", with: "-") {
        case "free", "free-tier": return "Free"
        case "go": return "Go"
        case "plus", "google-ai-plus": return "Plus"
        case "pro", "google-ai-pro", "claude-pro": return "Pro"
        case "pro-lite": return "Pro Lite"
        case "max", "claude-max": return "Max"
        case "default-claude-max-5x", "max-5x": return "Max 5×"
        case "default-claude-max-20x", "max-20x": return "Max 20×"
        case "ultra", "google-ai-ultra": return "Ultra"
        case "team": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "edu": return "Edu"
        default: return nil
        }
    }

    static func codex(_ data: Data) throws -> [Meter: UsageWindow] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.invalidResponse
        }
        let result = root["result"] as? [String: Any] ?? root
        let bucket: [String: Any]
        if let buckets = result["rateLimitsByLimitId"] as? [String: Any] {
            // A present multi-bucket result is authoritative, even if Codex is absent.
            guard let codex = buckets["codex"] as? [String: Any] else { throw noCodexLimits }
            bucket = codex
        } else {
            guard let legacy = result["rateLimits"] as? [String: Any],
                  legacy["limitId"] == nil || legacy["limitId"] is NSNull || legacy["limitId"] as? String == "codex" else {
                throw noCodexLimits
            }
            bucket = legacy
        }
        // Select by duration, never assume that secondary means weekly.
        let tier = plan(bucket["planType"])
        var windows: [Meter: UsageWindow] = [:]
        for key in ["primary", "secondary"] {
            guard let window = bucket[key] as? [String: Any],
                  let duration = window["windowDurationMins"], !(duration is NSNull) else { continue }
            let meter: Meter
            switch try number(duration) {
            case 10_080: meter = .codexWeek
            case 300: meter = .codexSession
            default: continue
            }
            guard windows[meter] == nil else { throw UsageError.invalidResponse }
            windows[meter] = try UsageWindow(used: number(window["usedPercent"]),
                                             resetsAt: date(window["resetsAt"]), plan: tier)
        }
        guard !windows.isEmpty else { throw noCodexLimits }
        return windows
    }

    private static var noCodexLimits: UsageError {
        .message("No Codex subscription limits. Sign in with ChatGPT using codex login.")
    }

    static func claude(_ data: Data, credentialPlan: String? = nil) throws -> [Meter: UsageWindow] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.invalidResponse
        }
        var windows: [Meter: UsageWindow] = [:]
        let tier = plan(root["rate_limit_tier"]) ?? plan(root["subscription_type"]) ?? plan(root["plan"]) ?? credentialPlan
        if let rawLimits = root["limits"], !(rawLimits is NSNull) {
            guard let limits = rawLimits as? [[String: Any]] else { throw UsageError.invalidResponse }
            for (kind, meter) in [("weekly_all", Meter.claudeWeek), ("session", Meter.claudeSession)] {
                let matches = limits.filter {
                    $0["kind"] as? String == kind && ($0["scope"] == nil || $0["scope"] is NSNull)
                }
                guard matches.count <= 1 else { throw UsageError.invalidResponse }
                if let value = matches.first {
                    // is_active describes the limiting quota, not whether a
                    // window's usage is valid; inactive session entries can be used.
                    windows[meter] = try UsageWindow(used: number(value["percent"]), resetsAt: date(value["resets_at"]), plan: tier)
                }
            }
        }
        for (key, meter) in [("seven_day", Meter.claudeWeek), ("five_hour", Meter.claudeSession)] {
            if windows[meter] != nil { continue }
            guard let raw = root[key], !(raw is NSNull) else { continue }
            guard let value = raw as? [String: Any] else { throw UsageError.invalidResponse }
            windows[meter] = try UsageWindow(used: number(value["utilization"]), resetsAt: date(value["resets_at"]), plan: tier)
        }
        guard !windows.isEmpty else { throw UsageError.invalidResponse }
        return windows
    }

    static func number(_ value: Any?) throws -> Double {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { throw UsageError.invalidResponse }
        return value.doubleValue
    }

    static func date(_ value: Any?) throws -> Date? {
        guard let value, !(value is NSNull) else { return nil }
        if value is NSNumber { return Date(timeIntervalSince1970: try number(value)) }
        guard let text = value as? String else { throw UsageError.invalidResponse }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text) else {
            throw UsageError.invalidResponse
        }
        return date
    }
}
