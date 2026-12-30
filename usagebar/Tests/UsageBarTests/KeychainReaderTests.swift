import Foundation

extension UsageChecks {
    static func keychainReader() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("UsageBar-keychain-reader-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("security")
        let marker = directory.appendingPathComponent("security.started")
        func fixture(_ body: String) throws {
            try ("#!/bin/sh\n" + body).write(to: executable, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        try fixture(#"""
        test "$#" = 6 && test "$1" = find-generic-password || exit 10
        test "$2" = -a && test "$3" = fixture-account || exit 11
        test "$4" = -s && test "$5" = fixture-service && test "$6" = -w || exit 12
        printf started > "$0.started"
        printf '%s\n' '{"claudeAiOauth":{"accessToken":"fixture-token"}}'
        """#)
        try rejects {
            _ = try ClaudeKeychainReader.read(service: "fixture-service", account: "fixture-account", allowPrompt: false,
                                              executableURL: executable, unlocked: { false })
        }
        try expect(!manager.fileExists(atPath: marker.path), "A locked Keychain must not launch the reader during routine refresh")
        let data = try ClaudeKeychainReader.read(service: "fixture-service", account: "fixture-account", allowPrompt: false,
                                                 executableURL: executable, unlocked: { true })
        try expect(data != nil && (try ClaudeProvider.token(from: data!)) == "fixture-token", "Read credentials through a private pipe with exact account and service arguments")
        let explicit = try ClaudeKeychainReader.read(service: "fixture-service", account: "fixture-account", allowPrompt: true,
                                                     executableURL: executable, unlocked: { false })
        try expect(explicit != nil, "An explicit permission action can attempt to unlock the Keychain")
        try fixture("exit 44\n")
        try expect(try ClaudeKeychainReader.read(service: "fixture-service", account: "fixture-account", allowPrompt: false,
                                                 executableURL: executable, unlocked: { true }) == nil, "A missing item permits only the configured profile fallback")
        try fixture("printf 'do-not-display-fixture' >&2\nexit 36\n")
        do {
            _ = try ClaudeKeychainReader.read(service: "fixture-service", account: "fixture-account", allowPrompt: false,
                                              executableURL: executable, unlocked: { true })
            throw Failure(description: "Reader failure must request explicit access")
        } catch UsageError.keychainAccessRequired {}
        try fixture("exec /usr/bin/head -c 1000001 /dev/zero\n")
        try rejects {
            _ = try ClaudeKeychainReader.read(service: "fixture-service", account: "fixture-account", allowPrompt: false,
                                              executableURL: executable, unlocked: { true })
        }
        try fixture("trap '' TERM\nexec /bin/sleep 30\n")
        let start = ProcessInfo.processInfo.systemUptime
        try rejects {
            _ = try ClaudeKeychainReader.read(service: "fixture-service", account: "fixture-account", allowPrompt: false,
                                              executableURL: executable, unlocked: { true }, timeout: 0.1)
        }
        try expect(ProcessInfo.processInfo.systemUptime - start < 3, "Bound and clean up a stalled reader")
    }
}
