import JMAP
import JavaScriptKit
import MailCore
import WorkerKit

/// Authentication for users (HTTP Basic, bearer tokens, and the web
/// session cookie) and for the administrator (the ADMIN_TOKEN secret).
enum Auth {
    static let iterations = 100_000 // the Workers maximum for PBKDF2
    static let sessionCookie = "fm_session"
    static let adminCookie = "fm_admin"
    static let tokenPrefix = "fm_"

    /// A successful sign-in, cached per isolate so that clients sending
    /// Basic credentials on every request don't pay for PBKDF2 each time.
    struct CacheEntry {
        var context: AccountContext
        var quotaBytes: Int64
        var expires: Int64
    }

    nonisolated(unsafe) static var cache: [String: CacheEntry] = [:]
    static let cacheSeconds: Int64 = 120

    // MARK: Passwords

    static func hash(password: String) async throws -> Directory.PasswordHash {
        let salt = JS.randomBytes(16)
        let derived = try await JS.pbkdf2(password: password, salt: salt, iterations: iterations)
        return Directory.PasswordHash(hash: Base64.encode(derived), salt: Base64.encode(salt), iterations: Int64(iterations))
    }

    static func verify(password: String, against stored: Directory.PasswordHash) async throws -> Bool {
        let derived = try await JS.pbkdf2(password: password, salt: Base64.decode(stored.salt), iterations: Int(stored.iterations))
        return JS.constantTimeEqual(derived, Base64.decode(stored.hash))
    }

    static func validatePassword(_ password: String) -> String? {
        if password.count < 10 { return "Passwords must be at least 10 characters." }
        if password.utf8.count > 1024 { return "That password is too long." }
        return nil
    }

    // MARK: Tokens

    /// A new random token and the hash the directory stores for it.
    static func newToken() async throws -> (token: String, hash: String) {
        let token = tokenPrefix + Base64.encode(JS.randomBytes(32), url: true)
        return (token, try await JS.sha256Hex(token))
    }

    // MARK: Users

    /// The signed-in account for a request, from its Authorization header or,
    /// when `allowCookie`, its session cookie.
    static func user(_ req: Request, env: Env, allowCookie: Bool) async throws -> CacheEntry? {
        let directory = DirectoryClient(env)
        let now = JS.now()
        let authorization = req.headers.get("authorization")?.trimmed ?? ""
        var credential = authorization
        if credential.isEmpty, allowCookie, let cookie = cookie(req, sessionCookie) {
            credential = "Bearer " + cookie
        }
        guard !credential.isEmpty else { return nil }

        let cacheKey = try await JS.sha256Hex(credential)
        if let entry = cache[cacheKey], entry.expires > now { return entry }

        var address: String?
        if credential.asciiLowercased.hasPrefix("basic ") {
            let decoded = String(decoding: Base64.decode(String(credential.dropFirst(6))), as: UTF8.self)
            guard let (user, password) = decoded.splitOnceColon() else { return nil }
            guard let stored = try await directory.call("passwordHash", ["address": .string(user)]).passwordHash,
                  try await verify(password: password, against: stored) else { return nil }
            address = user.asciiLowercased
        } else if credential.asciiLowercased.hasPrefix("bearer ") {
            let token = String(credential.dropFirst(7)).trimmed
            guard token.hasPrefix(tokenPrefix) else { return nil }
            address = try await directory.call("tokenOwner", ["hash": .string(try await JS.sha256Hex(token))]).string
        }
        guard let address,
              let account = try await directory.call("account", ["address": .string(address)]).object,
              account["disabled"]?.bool != true,
              let context = AccountContext(directoryAccount: .object(account)) else { return nil }
        let entry = CacheEntry(context: context, quotaBytes: account["quotaBytes"]?.int ?? 0, expires: now + cacheSeconds)
        if cache.count > 1000 { cache.removeAll() }
        cache[cacheKey] = entry
        return entry
    }

    /// Forgets cached sign-ins (after a password change or sign-out).
    static func flushCache() {
        cache.removeAll()
    }

    // MARK: Administrator

    /// Whether the request carries the ADMIN_TOKEN secret, as a bearer
    /// token or (for the admin pages) as the admin cookie.
    static func isAdmin(_ req: Request, env: Env) async throws -> Bool {
        guard let secret = env.secret("ADMIN_TOKEN"), secret.count >= 16 else { return false }
        if let header = req.headers.get("authorization"), header.asciiLowercased.hasPrefix("bearer ") {
            let presented = Array(String(header.dropFirst(7)).trimmed.utf8)
            return JS.constantTimeEqual(try await JS.sha256(presented), try await JS.sha256(Array(secret.utf8)))
        }
        if let cookie = cookie(req, adminCookie) {
            return JS.constantTimeEqual(Array(cookie.utf8), Array(try await adminCookieValue(secret).utf8))
        }
        return false
    }

    /// The admin cookie: a hash of the secret, so the secret itself never
    /// sits in the browser.
    static func adminCookieValue(_ secret: String) async throws -> String {
        try await JS.sha256Hex("flaremail-admin-cookie:" + secret)
    }

    // MARK: Cookies

    static func cookie(_ req: Request, _ name: String) -> String? {
        guard let header = req.headers.get("cookie") else { return nil }
        for part in header.split(separator: ";") {
            let pair = part.trimmed
            if pair.hasPrefix(name + "=") {
                return String(pair.dropFirst(name.count + 1))
            }
        }
        return nil
    }

    static func setCookie(_ name: String, _ value: String, maxAge: Int, path: String = "/") -> String {
        "\(name)=\(value); Path=\(path); Max-Age=\(maxAge); HttpOnly; Secure; SameSite=Strict"
    }
}

extension JSON {
    var passwordHash: Directory.PasswordHash? {
        guard let hash = self["hash"]?.string, let salt = self["salt"]?.string, let iterations = self["iterations"]?.int else { return nil }
        return Directory.PasswordHash(hash: hash, salt: salt, iterations: iterations)
    }
}

extension Directory.PasswordHash {
    var json: JSON {
        ["hash": .string(hash), "salt": .string(salt), "iterations": .int(iterations)]
    }
}

extension String {
    func splitOnceColon() -> (String, String)? {
        guard let index = firstIndex(of: ":") else { return nil }
        return (String(self[..<index]), String(self[self.index(after: index)...]))
    }
}
