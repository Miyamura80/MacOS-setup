import Foundation
import CryptoKit

// Never forward subscription credentials to redirects or persist them in app preferences.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum ClaudeProvider {
    private static let tokenCache = ClaudeAccessTokenCache()

    static func clearCachedCredentials() { tokenCache.removeAll() }

    static func fetch(allowKeychainPrompt: Bool = false) async throws -> [Meter: UsageWindow] {
        let credential = try await Task.detached(priority: .utility) {
            try accessToken(allowKeychainPrompt: allowKeychainPrompt)
        }.value
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await fetch(token: credential.token, session: session, credentialPlan: credential.plan)
    }

    // Injectable transport keeps the regression suite independent of accounts and network access.
    static func fetch(token: String, session: URLSession, now: Date = Date(), credentialPlan: String? = nil) async throws -> [Meter: UsageWindow] {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw UsageError.invalidResponse }
        switch response.statusCode {
        case 200: return try UsageParser.claude(data, credentialPlan: credentialPlan)
        case 401, 403:
            clearCachedCredentials()
            throw UsageError.claudeSignInRequired
        case 429:
            throw UsageError.throttled(retryDate(response.value(forHTTPHeaderField: "Retry-After"), now: now))
        default: throw UsageError.message("Claude usage is unavailable (HTTP \(response.statusCode)). Try again later.")
        }
    }

    static func retryDate(_ header: String?, now: Date) -> Date {
        let earliest = now.addingTimeInterval(900)
        guard let header else { return earliest }
        if let seconds = Double(header) {
            guard seconds.isFinite, seconds >= 0, seconds <= 30 * 86_400 else { return earliest }
            return max(earliest, now.addingTimeInterval(seconds))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return max(earliest, formatter.date(from: header) ?? earliest)
    }

    static func credentialDirectory(environment: [String: String], home: URL) -> URL {
        guard let configured = environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty else {
            return home.appendingPathComponent(".claude").standardizedFileURL
        }
        return URL(fileURLWithPath: (configured as NSString).expandingTildeInPath).standardizedFileURL
    }

    static func keychainServices(environment: [String: String], home: URL) -> [String] {
        let base = "Claude Code-credentials"
        func profiled(_ path: String) -> String {
            let digest = SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
            let suffix = digest.map { String(format: "%02x", $0) }.joined().prefix(8)
            return "\(base)-\(suffix)"
        }
        if let secureDirectory = environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] {
            return [secureDirectory.isEmpty ? base : profiled(secureDirectory)]
        }
        let directory = credentialDirectory(environment: environment, home: home)
        if let configured = environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty {
            return [profiled(directory.path)]
        }
        // Earlier UsageBar builds explicitly set the default directory at sign-in,
        // which gives that same directory a suffixed service in Claude Code.
        return [base, profiled(directory.path)]
    }

    private static func accessToken(allowKeychainPrompt: Bool, allowRenewal: Bool = true) throws -> ClaudeAccessToken {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        let directory = credentialDirectory(environment: environment, home: home)
        let isDefaultProfile = directory.path == home.appendingPathComponent(".claude").standardizedFileURL.path
        let services = keychainServices(environment: environment, home: home)
        let cacheKey = ([directory.path] + services).joined(separator: "\u{0}")
        if !allowKeychainPrompt, let cached = tokenCache.token(for: cacheKey) { return cached }
        var credentialData: Data?
        var sourceService: String?
        // Query only the selected profile's exact service names, never other profiles.
        for service in services {
            credentialData = try ClaudeKeychainReader.read(service: service, account: NSUserName(), allowPrompt: allowKeychainPrompt)
            if credentialData != nil { sourceService = service; break }
        }
        if credentialData == nil {
            credentialData = try? Data(contentsOf: directory.appendingPathComponent(".credentials.json"))
        }
        guard let data = credentialData else {
            throw UsageError.message(isDefaultProfile
                ? "Sign in to Claude Code with /login to connect your subscription."
                : "This Claude profile has no sign-in. Sign in to Claude Code for this profile, then refresh.")
        }
        let record: ClaudeAccessToken
        do { record = try credential(from: data) }
        catch UsageError.claudeSignInRequired {
            guard allowRenewal else { throw UsageError.claudeSignInRequired }
            var renewalEnvironment = environment
            // Preserve the older explicitly selected default profile when that
            // is the service we actually read, rather than writing another login.
            if sourceService != nil, sourceService != "Claude Code-credentials",
               environment["CLAUDE_CONFIG_DIR"]?.isEmpty ?? true,
               environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == nil {
                renewalEnvironment["CLAUDE_CONFIG_DIR"] = directory.path
            }
            try renewCredentials(from: data, environment: renewalEnvironment)
            clearCachedCredentials()
            return try accessToken(allowKeychainPrompt: allowKeychainPrompt, allowRenewal: false)
        }
        tokenCache.store(record, for: cacheKey)
        return record
    }

    static func token(from data: Data, now: Date = Date()) throws -> String {
        try credential(from: data, now: now).token
    }

    static func credential(from data: Data, now: Date = Date()) throws -> ClaudeAccessToken {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UsageError.message("No Claude subscription sign-in. Open Claude Code and run /login.")
        }
        // The caller delegates expired-token renewal and writes to Claude Code.
        var expiresAt = now.addingTimeInterval(600)
        if let expiry = oauth["expiresAt"] {
            guard let expiry = try? UsageParser.number(expiry), expiry / 1000 > now.timeIntervalSince1970 else {
                throw UsageError.claudeSignInRequired
            }
            expiresAt = Date(timeIntervalSince1970: (try UsageParser.number(expiry)) / 1000)
        }
        let plan = UsageParser.plan(oauth["rateLimitTier"]) ?? UsageParser.plan(oauth["subscriptionType"])
        return ClaudeAccessToken(token: token, expiresAt: expiresAt, plan: plan)
    }
}

struct ClaudeAccessToken: Sendable {
    let token: String
    let expiresAt: Date
    let plan: String?
}

// Access tokens only: never retain refresh tokens or write credentials to disk.
final class ClaudeAccessTokenCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: ClaudeAccessToken] = [:]

    func token(for key: String, now: Date = Date()) -> ClaudeAccessToken? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        guard entry.expiresAt > now else { entries.removeValue(forKey: key); return nil }
        return entry
    }

    func store(_ token: ClaudeAccessToken, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        entries[key] = token
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }
}
