import Foundation

extension UsageChecks {
    static func claudeSignInCommand() async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent("UsageBar sign-in '\(UUID().uuidString)")
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        let executable = home.appendingPathComponent("claude ' $HOME; ignored")
        let result = home.appendingPathComponent("result")
        let profile = home.appendingPathComponent("profile ' $HOME; ignored")
        let url = "https://claude.ai/oauth/authorize?response_type=code&client_id=fixture&state=fixture&code_challenge=fixture&code_challenge_method=S256&redirect_uri=http%3A%2F%2Flocalhost%3A12345%2Fcallback"
        try expect(ClaudeSignIn.authorizationURL(in: "\u{1b}]8;;\(url)\u{7}Sign in\u{1b}]8;;\u{7}")?.absoluteString == url,
                   "Extract the original authorization URL from terminal hyperlinks without altering OAuth parameters")
        try expect(ClaudeSignIn.authorizationURL(in: url) == nil, "Wait for a complete URL before presenting a streamed link")
        let manualURL = url.replacingOccurrences(of: "claude.ai/oauth/authorize", with: "claude.com/cai/oauth/authorize")
            .replacingOccurrences(of: "http%3A%2F%2Flocalhost%3A12345%2Fcallback",
                                  with: "https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback")
        try expect(ClaudeSignIn.authorizationURL(in: manualURL + "\n")?.absoluteString == manualURL,
                   "Accept the hosted code callback printed by the real Claude CLI")
        try expect(!ClaudeSignIn.usesLocalCallback(URL(string: manualURL)!), "Identify when a code must be pasted")
        try expect(ClaudeSignIn.browserURL(URL(string: manualURL + "&reauth=1&from=logout")!).absoluteString == manualURL,
                   "Remove explicit logout and reauth parameters while preserving the authorization request")
        for invalid in [url.replacingOccurrences(of: "claude.ai", with: "claude.ai.evil.test"),
                        url.replacingOccurrences(of: "localhost", with: "evil.test"),
                        url.replacingOccurrences(of: "S256", with: "plain"),
                        "https://claude.ai/login?reauth=1"] {
            try expect(ClaudeSignIn.authorizationURL(in: invalid + "\n") == nil, "Reject unexpected hosts, redirects, and incomplete authorization URLs")
        }
        try """
        #!/bin/sh
        printf '%s\\n' "$CLAUDE_CONFIG_DIR" "$PWD" "$@" > "$USAGEBAR_SIGN_IN_RESULT"
        printf '%s\\n' "$USAGEBAR_SIGN_IN_URL"
        if [ "$USAGEBAR_SIGN_IN_READ" = 1 ]; then
            IFS= read -r code
            printf '%s\\n' "$code" >> "$USAGEBAR_SIGN_IN_RESULT"
            exit 0
        fi
        if [ "$USAGEBAR_SIGN_IN_WAIT" = 1 ]; then exec /bin/sleep 30; fi
        exit "$USAGEBAR_SIGN_IN_EXIT"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var environment = ["CLAUDE_CONFIG_DIR": profile.path, "USAGEBAR_SIGN_IN_RESULT": result.path,
                           "USAGEBAR_SIGN_IN_URL": url]
        for status in [0, 1] {
            environment["USAGEBAR_SIGN_IN_EXIT"] = String(status)
            var succeeded = false
            do {
                try await ClaudeSignIn.run(executableURL: executable, environment: environment, home: home, timeout: 5) { authorization in
                    try expect(authorization.absoluteString == url, "Present the CLI's original URL")
                }
                succeeded = true
            } catch {
                if status == 0 { throw error }
            }
            try expect(succeeded == (status == 0), "Do not report a failed CLI login as successful")
            let arguments = try String(contentsOf: result, encoding: .utf8).components(separatedBy: "\n")
            try expect(arguments.count >= 4 &&
                       URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath().path == profile.resolvingSymlinksInPath().path &&
                       URL(fileURLWithPath: arguments[1]).resolvingSymlinksInPath().path == home.resolvingSymlinksInPath().path &&
                       Array(arguments[2..<4]) == ["auth", "login"],
                       "Pass paths literally and preserve the selected profile without a shell")
        }
        environment["USAGEBAR_SIGN_IN_URL"] = manualURL
        environment["USAGEBAR_SIGN_IN_READ"] = "1"
        let fixture = ClaudeCodeFixture()
        try await ClaudeSignIn.run(executableURL: executable, environment: environment, home: home, timeout: 5,
                                   manualCode: { await fixture.take() }) { authorization in
            try expect(authorization.absoluteString == manualURL, "Open the hosted manual-code link directly")
        }
        try expect(try String(contentsOf: result, encoding: .utf8).components(separatedBy: "\n").contains("fixture#state"),
                   "Pass the pasted authorization code to the pending CLI without shell interpretation")
        environment.removeValue(forKey: "USAGEBAR_SIGN_IN_READ")
        environment["USAGEBAR_SIGN_IN_WAIT"] = "1"
        let started = ProcessInfo.processInfo.systemUptime
        let cancellation = Task {
            try await ClaudeSignIn.run(executableURL: executable, environment: environment, home: home, timeout: 5) { _ in }
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        cancellation.cancel()
        do {
            try await cancellation.value
            throw Failure(description: "Cancelling sign-in must stop the CLI")
        } catch is CancellationError {}
        try expect(ProcessInfo.processInfo.systemUptime - started < 3, "Cancel promptly while the CLI is waiting for browser approval")
    }
}

private actor ClaudeCodeFixture {
    private var code: String? = "fixture#state"
    func take() -> String? {
        defer { code = nil }
        return code
    }
}
