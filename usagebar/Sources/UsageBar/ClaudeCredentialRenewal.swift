import Foundation
import Darwin

extension ClaudeProvider {
    // Delegate renewal and credential writes to the unmodified Claude CLI.
    // Secrets are passed through its environment, never arguments, files or logs.
    static func renewCredentials(from data: Data, environment: [String: String],
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                 executableURL: URL? = nil, timeout: TimeInterval = 30) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let refresh = oauth["refreshToken"] as? String, !refresh.isEmpty,
              let scopes = oauth["scopes"] as? [String], !scopes.isEmpty,
              scopes.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) }) else {
            throw UsageError.claudeSignInRequired
        }
        let process = Process()
        process.executableURL = try executableURL ?? ClaudeSignIn.executable(environment: environment, home: home)
        process.arguments = ["auth", "login"]
        process.currentDirectoryURL = home
        var childEnvironment = environment
        for name in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"] {
            childEnvironment.removeValue(forKey: name)
        }
        childEnvironment["CLAUDE_CODE_OAUTH_REFRESH_TOKEN"] = refresh
        childEnvironment["CLAUDE_CODE_OAUTH_SCOPES"] = scopes.joined(separator: " ")
        childEnvironment["BROWSER"] = "/usr/bin/true"
        childEnvironment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home.path)/.local/bin:" + (environment["PATH"] ?? "")
        process.environment = childEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                let deadline = ProcessInfo.processInfo.systemUptime + 1
                while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline { usleep(10_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw UsageError.claudeSignInRequired }
            usleep(20_000)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UsageError.claudeSignInRequired }
    }
}
