import Foundation
import KeychainInteraction

enum ClaudeKeychainReader {
    static func isUnlocked() -> Bool {
        var unlocked = false
        return UsageBarKeychainIsUnlocked(&unlocked) == 0 && unlocked
    }

    // Claude Code creates these items for Apple's signed security tool. Use that
    // stable reader rather than registering each ad-hoc UsageBar build in the
    // item's ACL. Credential bytes stay in a private pipe and are never logged.
    static func read(service: String, account: String, allowPrompt: Bool,
                     executableURL: URL = URL(fileURLWithPath: "/usr/bin/security"),
                     unlocked: () -> Bool = { isUnlocked() }, timeout: TimeInterval? = nil) throws -> Data? {
        guard allowPrompt || unlocked() else { throw UsageError.keychainAccessRequired }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["find-generic-password", "-a", account, "-s", service, "-w"]
        let data = try CommandOutput.read(process, timeout: timeout ?? (allowPrompt ? 90 : 4),
                                          failure: .keychainAccessRequired)
        switch process.terminationStatus {
        case 0: return data
        case 44: return nil // errSecItemNotFound returned by security(1).
        default: throw UsageError.keychainAccessRequired
        }
    }
}
