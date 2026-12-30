import Foundation
import Darwin

// Fake transport: all credentials are test literals; no requests leave the process.
final class MockUsageProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.unsupportedURL) }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

extension UsageChecks {
    static func strictDecoding() throws {
        for payload in [
            #"{"five_hour":{"utilization":true}}"#,
            #"{"five_hour":{"utilization":1,"resets_at":true}}"#,
            #"{"five_hour":{"utilization":1,"resets_at":"bad date"}}"#,
            #"{"five_hour":"not a window"}"#
        ] { try rejects { _ = try UsageParser.claude(Data(payload.utf8)) } }
        let wrongBucket = Data(#"{"rateLimitsByLimitId":{"other":{}},"rateLimits":{"secondary":{"usedPercent":50,"windowDurationMins":10080}}}"#.utf8)
        try rejects { _ = try UsageParser.codex(wrongBucket) }
        let wrongLegacy = Data(#"{"rateLimits":{"limitId":"other","secondary":{"usedPercent":50,"windowDurationMins":10080}}}"#.utf8)
        try rejects { _ = try UsageParser.codex(wrongLegacy) }
        let nullDuration = Data(#"{"rateLimits":{"primary":{"windowDurationMins":null},"secondary":{"usedPercent":5,"windowDurationMins":10080}}}"#.utf8)
        try expect(try UsageParser.codex(nullDuration)[.codexWeek]?.used == 5, "An unreported primary duration cannot hide a valid weekly window")
    }

    static func credentials() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let valid = Data(#"{"claudeAiOauth":{"accessToken":"test-only","expiresAt":1800001000000}}"#.utf8)
        try expect(try ClaudeProvider.token(from: valid, now: now) == "test-only", "Read a non-expired test token")
        for payload in [
            #"{"claudeAiOauth":{"accessToken":"test-only","expiresAt":1700000000000}}"#,
            #"{"claudeAiOauth":{"accessToken":"test-only","expiresAt":true}}"#,
            #"{"claudeAiOauth":{"accessToken":" "}}"#,
            #"{"accessToken":"test-only"}"#
        ] { try rejects { _ = try ClaudeProvider.token(from: Data(payload.utf8), now: now) } }
        let home = URL(fileURLWithPath: "/test-home")
        try expect(ClaudeProvider.credentialDirectory(environment: [:], home: home).path == "/test-home/.claude", "Default credentials directory")
        let services = ClaudeProvider.keychainServices(environment: [:], home: home)
        try expect(services.count == 2 && services[0] == "Claude Code-credentials", "Prefer the standard default login and recover earlier explicitly selected default logins")
        let explicit = ClaudeProvider.keychainServices(environment: ["CLAUDE_CONFIG_DIR": "/test-home/.claude"], home: home)
        try expect(explicit == [services[1]], "An explicitly selected directory uses only its hashed Keychain service")
        try expect(explicit == ["Claude Code-credentials-e3dba04f"], "Match the Claude CLI's SHA-256 service suffix")
        let custom = ClaudeProvider.keychainServices(environment: ["CLAUDE_CONFIG_DIR": "/other-profile"], home: home)
        try expect(custom.count == 1 && !services.contains(custom[0]), "Never fall back to a different profile's login")
        try expect(ClaudeProvider.keychainServices(environment: ["CLAUDE_SECURESTORAGE_CONFIG_DIR": ""], home: home) == ["Claude Code-credentials"], "Respect the CLI's explicit default secure-storage override")
        try expect(ClaudeProvider.credentialDirectory(environment: ["CLAUDE_CONFIG_DIR": "/other-profile"], home: home).path == "/other-profile", "Keep custom profiles isolated")
        let cache = ClaudeAccessTokenCache()
        cache.store(ClaudeAccessToken(token: "fixture-access-token", expiresAt: now.addingTimeInterval(60), plan: "Max"), for: "profile-a")
        try expect(cache.token(for: "profile-a", now: now)?.token == "fixture-access-token", "Reuse an authorized access token between refreshes")
        try expect(cache.token(for: "profile-b", now: now) == nil, "Never reuse another profile's token")
        try expect(cache.token(for: "profile-a", now: now.addingTimeInterval(60)) == nil, "Discard cached credentials when they expire")
        cache.store(ClaudeAccessToken(token: "replacement", expiresAt: now.addingTimeInterval(60), plan: "Max"), for: "profile-a")
        cache.removeAll()
        try expect(cache.token(for: "profile-a", now: now) == nil, "Discard cached credentials for a new sign-in or rejected token")
    }

    static func claudeTransport() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockUsageProtocol.self]
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel(); MockUsageProtocol.handler = nil }
        MockUsageProtocol.handler = { request in
            try expect(request.url?.absoluteString == "https://api.anthropic.com/api/oauth/usage", "Only send credentials to Anthropic's usage endpoint")
            try expect(request.cachePolicy == .reloadIgnoringLocalCacheData &&
                       request.value(forHTTPHeaderField: "Cache-Control") == "no-cache", "Request fresh usage rather than a cached response")
            try expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-only", "Send the test access token")
            try expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20", "Send the required beta header")
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"five_hour":{"utilization":10},"seven_day":{"utilization":20}}"#.utf8))
        }
        let windows = try await ClaudeProvider.fetch(token: "test-only", session: session)
        try expect(windows[.claudeWeek]?.used == 20, "Decode the HTTP response")
        for status in [401, 403, 429, 500, 302] {
            MockUsageProtocol.handler = { request in
                (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "3600"])!, Data())
            }
            let now = Date()
            do {
                _ = try await ClaudeProvider.fetch(token: "test-only", session: session, now: now)
                throw Failure(description: "Expected HTTP \(status) to fail")
            } catch let failure as Failure { throw failure }
            catch {
                if status == 429 {
                    guard case UsageError.throttled(let retry) = error else { throw error }
                    try expect(retry == now.addingTimeInterval(3600), "Honor Retry-After")
                }
            }
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for header in [nil, "0", "-1", "NaN", "Infinity", "invalid"] as [String?] {
            try expect(ClaudeProvider.retryDate(header, now: now) == now.addingTimeInterval(900), "Bound invalid and zero Retry-After values")
        }
        try expect(ClaudeProvider.retryDate("Fri, 15 Jan 2027 09:00:00 GMT", now: now) > now.addingTimeInterval(900), "Accept HTTP-date Retry-After")
        let redirect = HTTPURLResponse(url: URL(string: "https://api.anthropic.com")!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        var refused = false
        NoRedirects().urlSession(session, task: session.dataTask(with: URL(string: "https://api.anthropic.com")!),
            willPerformHTTPRedirection: redirect, newRequest: URLRequest(url: URL(string: "https://example.invalid")!)) {
                refused = $0 == nil
            }
        try expect(refused, "Refuse redirects before any credentials can be forwarded")
    }

    static func codexTransport() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("UsageBar-RPC-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("codex-fixture")
        func fixture(_ body: String) throws {
            try ("#!/bin/sh\n" + body).write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        }
        try fixture(#"""
        IFS= read -r first
        case "$first" in *initialize*) ;; *) exit 2 ;; esac
        printf '%s\n' '{"id":99,"error":{"message":"unrelated"}}'
        printf '%s' '{"id":1,'
        /bin/sleep 0.02
        printf '%s\n' '"result":{}}'
        IFS= read -r ack
        case "$ack" in *initialized*) ;; *) exit 3 ;; esac
        IFS= read -r request
        case "$request" in *rateLimits*) ;; *) exit 4 ;; esac
        case "$request" in *params*) exit 5 ;; esac
        printf '%s\n' '{"id":2,"result":{"rateLimits":{"secondary":{"usedPercent":37,"windowDurationMins":10080}}}}'
        exec /bin/sleep 30
        """#)
        try expect(try CodexProvider.readLimits(executableURL: script, timeout: 2)[.codexWeek]?.used == 37, "RPC handshake, fragmented lines, unrelated IDs, and decoding")
        // Close the input pipe before replying, forcing the client's next write to encounter EPIPE.
        for _ in 0..<3 {
            try fixture(#"""
            IFS= read -r first
            exec 0<&-
            printf '%s\n' '{"id":1,"result":{}}'
            exit 0
            """#)
            try rejects { _ = try CodexProvider.readLimits(executableURL: script, timeout: 1) }
        }
        try fixture("exit 0\n")
        try rejects { _ = try CodexProvider.readLimits(executableURL: script, timeout: 1) }
        try fixture(#"""
        IFS= read -r first
        printf '%s\n' '{"id":1,"result":[]}'
        """#)
        try rejects { _ = try CodexProvider.readLimits(executableURL: script, timeout: 1) }
        try fixture("exec /usr/bin/head -c 2000001 /dev/zero\n")
        try rejects { _ = try CodexProvider.readLimits(executableURL: script, timeout: 2) }
        try fixture(#"""
        echo $$ > "${0%/*}/pid"
        trap '' TERM
        exec /bin/sleep 30
        """#)
        let start = ProcessInfo.processInfo.systemUptime
        try rejects { _ = try CodexProvider.readLimits(executableURL: script, timeout: 2) }
        try expect(ProcessInfo.processInfo.systemUptime - start < 6, "Bound a hung subprocess including forced termination")
        let pidText = try String(contentsOf: directory.appendingPathComponent("pid"), encoding: .utf8)
        guard let pid = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw Failure(description: "Fixture PID missing") }
        try expect(kill(pid, 0) == -1 && errno == ESRCH, "Reap a child that ignores SIGTERM")
    }
}

extension UsageChecks {
    static func antigravityUsage() throws {
        func response(_ buckets: String) -> String {
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0}]},{"buckets":[\#(buckets)]}]}}}"#
        }
        let json = response(#"{"id":"gemini-5h","window":"5h","remaining_fraction":0.34886,"reset_time":"2026-12-12T18:04:02Z"},{"id":"gemini-weekly","window":"weekly","remaining_fraction":1}"#)
        let executable = FileManager.default.temporaryDirectory.appendingPathComponent("UsageBar-agy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: executable) }
        func fixture(_ body: String) throws {
            try ("#!/bin/sh\n" + body).write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        try fixture("""
        test "$#" = 2 && test "$1" = usage && test "$2" = --json || exit 1
        printf '%s' '\(json)'
        """)
        let windows = try AntigravityProvider.readLimits(executableURL: executable)
        try expect(windows.count == 2 && windows[.geminiWeek]?.used == 0 && windows[.geminiWeek]?.resetsAt == nil,
                   "Use only Gemini buckets and preserve 100% remaining without a reset")
        try expect(windows[.geminiSession]?.percentageText == "65%" &&
                   windows[.geminiSession]?.resetsAt == ISO8601DateFormatter().date(from: "2026-12-12T18:04:02Z"),
                   "Convert the remaining fraction to usage and parse the Gemini reset")
        let weekly = #"{"id":"gemini-weekly","remaining_fraction":0}"#
        let partial = try AntigravityProvider.parse(Data(response(weekly).utf8))
        try expect(partial[.geminiWeek]?.used == 100 && partial[.geminiSession] == nil, "Missing limits stay unavailable")
        for buckets in ["", weekly + "," + weekly, #"{"id":"gemini-5h"}"#,
                        #"{"id":"gemini-5h","remaining_fraction":true}"#, #"{"id":"gemini-5h","remaining_fraction":1.1}"#,
                        #"{"id":"gemini-5h","remaining_fraction":-1}"#, #"{"id":"gemini-5h","remaining_fraction":0,"reset_time":"bad"}"#] {
            try rejects { _ = try AntigravityProvider.parse(Data(response(buckets).utf8)) }
        }
        try fixture("printf '%s' '\(json)'\nexit 1")
        try rejects { _ = try AntigravityProvider.readLimits(executableURL: executable) }
        try fixture("exec /bin/sleep 30")
        let start = ProcessInfo.processInfo.systemUptime
        try rejects { _ = try AntigravityProvider.readLimits(executableURL: executable, timeout: 0.1) }
        try expect(ProcessInfo.processInfo.systemUptime - start < 3, "Stop a hung agy CLI")
    }
}

extension UsageChecks {
    static func subscriptionMetadata() throws {
        let codex = try UsageParser.codex(Data(#"{"rateLimitsByLimitId":{"codex":{"planType":"plus","primary":{"usedPercent":51,"windowDurationMins":300,"resetsAt":1800000000},"secondary":{"usedPercent":34,"windowDurationMins":10080,"resetsAt":1800600000}}}}"#.utf8))
        try expect(codex[.codexWeek]?.used == 34 && codex[.codexSession]?.used == 51 &&
                   codex[.codexSession]?.resetsAt == Date(timeIntervalSince1970: 1_800_000_000) &&
                   codex[.codexWeek]?.plan == "Plus", "Read both Plus percentages and their independent resets")
        try rejects { _ = try UsageParser.codex(Data(#"{"rateLimits":{"primary":{"usedPercent":3,"windowDurationMins":300},"secondary":{"usedPercent":9,"windowDurationMins":300}}}"#.utf8)) }
        let login = Data(#"{"claudeAiOauth":{"accessToken":"test-only","subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}"#.utf8)
        let tier = try ClaudeProvider.credential(from: login).plan
        let fallback = try UsageParser.claude(Data(#"{"seven_day":{"utilization":2}}"#.utf8), credentialPlan: tier)
        let fresh = try UsageParser.claude(Data(#"{"subscription_type":"pro","five_hour":{"utilization":32}}"#.utf8), credentialPlan: tier)
        try expect(fallback[.claudeWeek]?.plan == "Max 5×" && fresh[.claudeSession]?.plan == "Pro",
                   "Prefer live Claude metadata over the approved login's tier")
        let agy = try AntigravityProvider.parse(Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"tier":"google-ai-ultra","groups":[{"buckets":[{"id":"gemini-5h","remaining_fraction":0.25}]}]}}}"#.utf8))
        try expect(agy[.geminiSession]?.plan == "Ultra" && agy[.geminiSession]?.used == 75, "Honor a reported Gemini tier")
        try expect(UsageParser.plan("private-account-name") == nil, "Ignore arbitrary provider text")
    }
}
