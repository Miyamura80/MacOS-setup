import Foundation
import Darwin

enum ClaudeSignIn {
    static func executable(environment: [String: String], home: URL) throws -> URL {
        let candidates = [home.appendingPathComponent(".local/bin/claude").path,
                          "/opt/homebrew/bin/claude", "/usr/local/bin/claude"] +
            (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/claude" }
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw UsageError.message("Install Claude Code to sign in, then try again.")
        }
        return URL(fileURLWithPath: path)
    }

    // The CLI owns PKCE, its loopback callback, and credential storage. Only its
    // authorization URL is handed to the system browser; output stays in memory.
    static func run(executableURL: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
                    home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: TimeInterval = 900,
                    manualCode: @escaping @Sendable () async -> String? = { nil },
                    authorize: @escaping @Sendable (URL) async throws -> Void) async throws {
        let worker = Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = try executableURL ?? executable(environment: environment, home: home)
            process.arguments = ["auth", "login"]
            process.currentDirectoryURL = home
            var childEnvironment = environment
            // Preserve an unset default profile: explicitly setting .claude changes
            // Claude Code's config file location and Keychain service name.
            childEnvironment["BROWSER"] = "/usr/bin/true"
            childEnvironment["NO_COLOR"] = "1"
            childEnvironment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home.path)/.local/bin:" + (environment["PATH"] ?? "")
            for name in ["CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "CLAUDE_CODE_OAUTH_SCOPES", "CLAUDE_CODE_OAUTH_TOKEN",
                         "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"] {
                childEnvironment.removeValue(forKey: name)
            }
            process.environment = childEnvironment
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw UsageError.message("Could not prepare Claude sign-in. Try again.")
            }
            try process.run()
            defer {
                try? input.fileHandleForWriting.close()
                if process.isRunning {
                    process.terminate()
                    let deadline = ProcessInfo.processInfo.systemUptime + 1
                    while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline { usleep(10_000) }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
                process.waitUntilExit()
                try? output.fileHandleForReading.close()
            }
            var buffer = Data()
            var presented = false
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            let linkDeadline = ProcessInfo.processInfo.systemUptime + min(30, timeout)
            while true {
                try Task.checkCancellation()
                if presented, let code = await manualCode() {
                    try input.fileHandleForWriting.write(contentsOf: Data((code + "\n").utf8))
                }
                if !presented, ProcessInfo.processInfo.systemUptime >= linkDeadline {
                    throw UsageError.message("Claude Code did not provide a compatible sign-in link. Update Claude Code and try again.")
                }
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw UsageError.message("Claude sign-in timed out. Try again.")
                }
                var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 100)
                if ready > 0 {
                    // FileHandle.read(upToCount:) can wait for more output. A
                    // single POSIX read returns the available authorization link.
                    var bytes = [UInt8](repeating: 0, count: 4096)
                    let count = read(descriptor.fd, &bytes, bytes.count)
                    if count == 0 { break }
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw UsageError.message("Could not read Claude's sign-in response. Try again.")
                    }
                    buffer.append(contentsOf: bytes.prefix(count))
                    if buffer.count > 65_536 { buffer.removeFirst(buffer.count - 65_536) }
                    if !presented, let url = authorizationURL(in: String(decoding: buffer, as: UTF8.self)) {
                        presented = true
                        try await authorize(url)
                    }
                } else if !process.isRunning { break }
            }
            // EOF is not proof of process exit: preserve cancellation/timeout handling
            // for a CLI that closes output before finishing its credential writes.
            while process.isRunning {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw UsageError.message("Claude sign-in timed out. Try again.")
                }
                usleep(20_000)
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0, presented else {
                throw UsageError.message("Claude sign-in did not complete. Try again, or sign in using Claude Code.")
            }
        }
        try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    static func authorizationURL(in output: String) -> URL? {
        // Wait for a delimiter so a pipe chunk cannot truncate the OAuth state.
        guard let regex = try? NSRegularExpression(pattern: "https://[^\\s\\x00-\\x20\\x7f-\\x9f<>\"']+(?=[\\s\\x00-\\x20\\x7f-\\x9f<>\"'])") else { return nil }
        for match in regex.matches(in: output, range: NSRange(output.startIndex..., in: output)) {
            guard let range = Range(match.range, in: output), let components = URLComponents(string: String(output[range])),
                  components.user == nil, components.password == nil, components.port == nil,
                  (components.host == "claude.ai" && components.path == "/oauth/authorize") ||
                  (components.host == "claude.com" && components.path == "/cai/oauth/authorize") else { continue }
            let items = components.queryItems ?? []
            func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
            guard value("response_type") == "code", value("state")?.isEmpty == false,
                  value("client_id")?.isEmpty == false, value("code_challenge")?.isEmpty == false,
                  value("code_challenge_method") == "S256",
                  let url = components.url,
                  let redirect = value("redirect_uri").flatMap(URLComponents.init(string:)),
                  redirect.user == nil, redirect.password == nil else { continue }
            let hosted = redirect.scheme == "https" && redirect.host == "platform.claude.com" &&
                redirect.path == "/oauth/code/callback" && redirect.port == nil
            guard hosted || usesLocalCallback(url) else { continue }
            return url
        }
        return nil
    }

    static func usesLocalCallback(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let address = items.first(where: { $0.name == "redirect_uri" })?.value,
              let redirect = URLComponents(string: address), redirect.scheme == "http",
              ["localhost", "127.0.0.1", "::1"].contains(redirect.host ?? ""),
              redirect.user == nil, redirect.password == nil, redirect.path == "/callback",
              let port = redirect.port else { return false }
        return (1...65535).contains(port)
    }

    static func browserURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.percentEncodedQuery = components.percentEncodedQuery?
            .split(separator: "&", omittingEmptySubsequences: false).filter { item in
                let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(pair[0]).removingPercentEncoding
                let value = pair.count > 1 ? String(pair[1]).removingPercentEncoding : nil
                return name != "reauth" && !(name == "from" && value == "logout")
            }.joined(separator: "&")
        return components.url ?? url
    }
}
