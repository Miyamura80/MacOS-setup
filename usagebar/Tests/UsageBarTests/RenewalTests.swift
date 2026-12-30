import Foundation

extension UsageChecks {
    static func claudeRenewal() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("UsageBar-renewal-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("claude")
        let credential = Data(#"{"claudeAiOauth":{"accessToken":"expired-fixture","refreshToken":"refresh-fixture","scopes":["user:profile","user:inference"],"expiresAt":1}}"#.utf8)
        let script = #"""
        #!/bin/sh
        test "$1" = auth && test "$2" = login || exit 10
        test "$#" = 2 || exit 11
        test "$CLAUDE_CODE_OAUTH_REFRESH_TOKEN" = refresh-fixture || exit 12
        test "$CLAUDE_CODE_OAUTH_SCOPES" = 'user:profile user:inference' || exit 13
        test "$CLAUDE_CONFIG_DIR" = /fixture-profile || exit 14
        test -z "$ANTHROPIC_API_KEY$ANTHROPIC_AUTH_TOKEN$CLAUDE_CODE_OAUTH_TOKEN" || exit 15
        exit 0
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let environment = ["CLAUDE_CONFIG_DIR": "/fixture-profile", "ANTHROPIC_API_KEY": "do-not-use",
                           "ANTHROPIC_AUTH_TOKEN": "do-not-use", "CLAUDE_CODE_OAUTH_TOKEN": "do-not-use"]
        try ClaudeProvider.renewCredentials(from: credential, environment: environment, home: directory, executableURL: executable, timeout: 2)
        try rejects {
            try ClaudeProvider.renewCredentials(from: Data(#"{"claudeAiOauth":{"refreshToken":"fixture"}}"#.utf8),
                                                environment: environment, home: directory, executableURL: executable)
        }
        try "#!/bin/sh\nexit 1\n".write(to: executable, atomically: true, encoding: .utf8)
        try rejects { try ClaudeProvider.renewCredentials(from: credential, environment: environment, home: directory, executableURL: executable) }
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: executable, atomically: true, encoding: .utf8)
        let start = ProcessInfo.processInfo.systemUptime
        try rejects { try ClaudeProvider.renewCredentials(from: credential, environment: environment, home: directory, executableURL: executable, timeout: 0.1) }
        try expect(ProcessInfo.processInfo.systemUptime - start < 3, "Bound a stalled renewal and clean up the CLI")
    }
}
