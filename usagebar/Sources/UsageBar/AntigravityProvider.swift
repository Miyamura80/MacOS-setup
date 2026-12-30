import Foundation

enum AntigravityProvider {
    static func fetch() async throws -> [Meter: UsageWindow] {
        try await Task.detached(priority: .utility) { try readLimits() }.value
    }

    private static func executable() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] +
            (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let path = paths.map({ "\($0)/agy" }).first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw UsageError.message("Install the Antigravity CLI and run agy login in Terminal.")
        }
        return URL(fileURLWithPath: path)
    }

    static func readLimits(executableURL: URL? = nil, timeout: TimeInterval = 25) throws -> [Meter: UsageWindow] {
        let process = Process()
        process.executableURL = try executableURL ?? executable()
        process.arguments = ["usage", "--json"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let data = try CommandOutput.read(process, timeout: timeout,
                                          failure: .message("Antigravity usage check timed out. Try refreshing."))
        guard process.terminationStatus == 0 else { throw checkFailed }
        return try parse(data)
    }

    private static var checkFailed: UsageError {
        .message("Couldn’t check Gemini usage. Run agy usage in Terminal and sign in if prompted.")
    }

    static func parse(_ data: Data) throws -> [Meter: UsageWindow] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["status"] as? String == "SUCCESS",
              let command = root["command"] as? [String: Any], command["name"] as? String == "usage",
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else { throw checkFailed }
        let tier = UsageParser.plan(payload["plan"]) ?? UsageParser.plan(payload["tier"]) ?? UsageParser.plan(payload["plan_type"])
        var windows: [Meter: UsageWindow] = [:]
        for group in groups {
            // The same durations also appear under Antigravity's third-party model quota.
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                let meter: Meter
                switch bucket["id"] as? String {
                case "gemini-weekly": meter = .geminiWeek
                case "gemini-5h": meter = .geminiSession
                default: continue
                }
                guard windows[meter] == nil else { throw UsageError.invalidResponse }
                let remaining = try UsageParser.number(bucket["remaining_fraction"])
                guard (0...1).contains(remaining) else { throw UsageError.invalidResponse }
                windows[meter] = try UsageWindow(used: 100 - remaining * 100,
                                                  resetsAt: UsageParser.date(bucket["reset_time"]), plan: tier)
            }
        }
        guard !windows.isEmpty else { throw UsageError.message("Antigravity didn’t report a Gemini quota.") }
        return windows
    }
}
