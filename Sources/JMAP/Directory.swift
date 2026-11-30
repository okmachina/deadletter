import MailCore

/// The provider's directory: hosted domains, accounts, aliases and API
/// tokens. It runs in one Durable Object; per-account mail lives elsewhere.
///
/// Password hashing happens in the Worker (with WebCrypto), so this stores
/// and compares only derived values.
public final class Directory {
    public let db: SQLDatabase
    public let environment: Environment

    public init(db: SQLDatabase, environment: Environment) throws {
        self.db = db
        self.environment = environment
        try db.execute("CREATE TABLE IF NOT EXISTS domains (name TEXT PRIMARY KEY, created_at INTEGER NOT NULL)")
        try db.execute(
            """
            CREATE TABLE IF NOT EXISTS accounts (
              address TEXT PRIMARY KEY, account_id TEXT NOT NULL UNIQUE, name TEXT NOT NULL DEFAULT '',
              password_hash TEXT NOT NULL, password_salt TEXT NOT NULL, password_iterations INTEGER NOT NULL,
              quota_bytes INTEGER NOT NULL DEFAULT 0, forward_to TEXT, disabled INTEGER NOT NULL DEFAULT 0,
              created_at INTEGER NOT NULL)
            """
        )
        try db.execute("CREATE TABLE IF NOT EXISTS aliases (address TEXT PRIMARY KEY, target TEXT NOT NULL, created_at INTEGER NOT NULL)")
        try db.execute(
            """
            CREATE TABLE IF NOT EXISTS tokens (
              hash TEXT PRIMARY KEY, address TEXT NOT NULL, label TEXT NOT NULL DEFAULT '',
              created_at INTEGER NOT NULL, expires_at INTEGER)
            """
        )
    }

    public struct DirectoryError: Error, CustomStringConvertible {
        public var status: Int
        public var description: String
        public init(_ status: Int, _ description: String) {
            self.status = status
            self.description = description
        }
    }

    // MARK: Domains

    public func addDomain(_ raw: String) throws -> String {
        let name = raw.trimmed.asciiLowercased
        guard EmailAddress.isValidDomain(name) else { throw DirectoryError(400, "Invalid domain name") }
        try db.execute("INSERT OR IGNORE INTO domains (name, created_at) VALUES (?, ?)", .text(name), .int(environment.now()))
        return name
    }

    public func domains() throws -> [String] {
        try db.execute("SELECT name FROM domains ORDER BY name").compactMap { $0["name"]?.text }
    }

    public func removeDomain(_ raw: String) throws {
        let name = raw.asciiLowercased
        let users = try db.execute("SELECT 1 FROM accounts WHERE address LIKE ? LIMIT 1", .text("%@\(name)"))
        guard users.isEmpty else { throw DirectoryError(409, "The domain still has accounts") }
        try db.execute("DELETE FROM aliases WHERE address LIKE ?", .text("%@\(name)"))
        try db.execute("DELETE FROM domains WHERE name = ?", .text(name))
    }

    func hasDomain(_ name: String) throws -> Bool {
        try !db.execute("SELECT 1 FROM domains WHERE name = ?", .text(name.asciiLowercased)).isEmpty
    }

    // MARK: Accounts

    public struct Account: Sendable {
        public var address: String
        public var accountID: String
        public var name: String
        public var quotaBytes: Int64
        public var forwardTo: [String]
        public var disabled: Bool
        public var createdAt: Int64

        init(_ row: SQLRow) {
            address = row["address"]?.text ?? ""
            accountID = row["account_id"]?.text ?? ""
            name = row["name"]?.text ?? ""
            quotaBytes = row["quota_bytes"]?.int ?? 0
            forwardTo = row["forward_to"]?.json.strings ?? []
            disabled = row["disabled"]?.bool ?? false
            createdAt = row["created_at"]?.int ?? 0
        }

        public var json: JSON {
            [
                "address": .string(address), "accountId": .string(accountID), "name": .string(name),
                "quotaBytes": .int(quotaBytes), "forwardTo": JSON(forwardTo), "disabled": .bool(disabled),
                "createdAt": .string(MailDate.utc(createdAt)),
            ]
        }
    }

    public struct PasswordHash: Sendable {
        public var hash: String
        public var salt: String
        public var iterations: Int64

        public init(hash: String, salt: String, iterations: Int64) {
            self.hash = hash
            self.salt = salt
            self.iterations = iterations
        }
    }

    public func createAccount(address raw: String, name: String, password: PasswordHash, quotaBytes: Int64) throws -> Account {
        let address = raw.trimmed.asciiLowercased
        guard EmailAddress.isValid(address), !address.contains("+") else { throw DirectoryError(400, "Invalid address") }
        guard try hasDomain(EmailAddress(address: address).domain) else {
            throw DirectoryError(400, "\(EmailAddress(address: address).domain) is not a hosted domain")
        }
        guard try db.execute("SELECT 1 FROM accounts WHERE address = ?", .text(address)).isEmpty,
              try db.execute("SELECT 1 FROM aliases WHERE address = ?", .text(address)).isEmpty else {
            throw DirectoryError(409, "\(address) already exists")
        }
        try db.execute(
            """
            INSERT INTO accounts (address, account_id, name, password_hash, password_salt, password_iterations, quota_bytes, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            .text(address), .text("a" + environment.randomID()), .text(name), .text(password.hash), .text(password.salt),
            .int(password.iterations), .int(quotaBytes), .int(environment.now())
        )
        return try account(address)!
    }

    public func account(_ address: String) throws -> Account? {
        try db.execute("SELECT * FROM accounts WHERE address = ?", .text(address.asciiLowercased)).first.map(Account.init)
    }

    public func accounts() throws -> [Account] {
        try db.execute("SELECT * FROM accounts ORDER BY address").map(Account.init)
    }

    public func passwordHash(_ address: String) throws -> PasswordHash? {
        guard let row = try db.execute(
            "SELECT password_hash, password_salt, password_iterations FROM accounts WHERE address = ? AND disabled = 0",
            .text(address.asciiLowercased)
        ).first else { return nil }
        return PasswordHash(hash: row["password_hash"]?.text ?? "", salt: row["password_salt"]?.text ?? "",
                            iterations: row["password_iterations"]?.int ?? 0)
    }

    public func setPassword(_ address: String, _ password: PasswordHash) throws {
        try requireAccount(address)
        try db.execute(
            "UPDATE accounts SET password_hash = ?, password_salt = ?, password_iterations = ? WHERE address = ?",
            .text(password.hash), .text(password.salt), .int(password.iterations), .text(address.asciiLowercased)
        )
        // A new password revokes existing tokens.
        try db.execute("DELETE FROM tokens WHERE address = ?", .text(address.asciiLowercased))
    }

    public func updateAccount(_ address: String, _ patch: JSON) throws -> Account {
        try requireAccount(address)
        let key = SQLValue.text(address.asciiLowercased)
        for (field, value) in patch.object ?? [:] {
            switch field {
            case "name":
                try db.execute("UPDATE accounts SET name = ? WHERE address = ?", .text(value.string ?? ""), key)
            case "quotaBytes":
                guard let quota = value.int, quota >= 0 else { throw DirectoryError(400, "quotaBytes must be a non-negative integer") }
                try db.execute("UPDATE accounts SET quota_bytes = ? WHERE address = ?", .int(quota), key)
            case "disabled":
                try db.execute("UPDATE accounts SET disabled = ? WHERE address = ?", SQLValue(value.bool ?? false), key)
            case "forwardTo":
                let list = value.strings ?? []
                guard list.allSatisfy(EmailAddress.isValid) else { throw DirectoryError(400, "Invalid forwarding address") }
                try db.execute("UPDATE accounts SET forward_to = ? WHERE address = ?", list.isEmpty ? .null : JSON(list).sql, key)
            default:
                throw DirectoryError(400, "Unknown field \(field)")
            }
        }
        return try account(address)!
    }

    /// Deletes the account and its aliases; returns its account id so its
    /// mail can be destroyed too.
    public func deleteAccount(_ address: String) throws -> String {
        guard let account = try account(address) else { throw DirectoryError(404, "No such account") }
        try db.execute("DELETE FROM aliases WHERE target = ?", .text(account.address))
        try db.execute("DELETE FROM tokens WHERE address = ?", .text(account.address))
        try db.execute("DELETE FROM accounts WHERE address = ?", .text(account.address))
        return account.accountID
    }

    private func requireAccount(_ address: String) throws {
        guard try account(address) != nil else { throw DirectoryError(404, "No such account") }
    }

    // MARK: Aliases

    /// Adds `address` (or `*@domain`, a catch-all) delivering to account `target`.
    public func addAlias(_ raw: String, target rawTarget: String) throws {
        let address = raw.trimmed.asciiLowercased
        let target = rawTarget.trimmed.asciiLowercased
        let isCatchAll = address.hasPrefix("*@")
        let domain = EmailAddress(address: address).domain
        guard isCatchAll ? EmailAddress.isValidDomain(domain) : EmailAddress.isValid(address) else {
            throw DirectoryError(400, "Invalid alias address")
        }
        guard try hasDomain(domain) else { throw DirectoryError(400, "\(domain) is not a hosted domain") }
        guard try account(target) != nil else { throw DirectoryError(400, "No account \(target)") }
        guard try account(address) == nil else { throw DirectoryError(409, "\(address) is an account") }
        try db.execute(
            "INSERT OR REPLACE INTO aliases (address, target, created_at) VALUES (?, ?, ?)",
            .text(address), .text(target), .int(environment.now())
        )
    }

    public func removeAlias(_ address: String) throws {
        try db.execute("DELETE FROM aliases WHERE address = ?", .text(address.asciiLowercased))
    }

    public func aliases() throws -> [(address: String, target: String)] {
        try db.execute("SELECT address, target FROM aliases ORDER BY address").map {
            ($0["address"]?.text ?? "", $0["target"]?.text ?? "")
        }
    }

    /// Addresses `account` may send from: its aliases (catch-alls as `*@domain`).
    public func senderAddresses(_ account: String) throws -> [String] {
        try db.execute("SELECT address FROM aliases WHERE target = ?", .text(account.asciiLowercased)).compactMap { $0["address"]?.text }
    }

    // MARK: Routing

    public struct Route: Sendable {
        public var account: Account
        public var forwardTo: [String]
    }

    /// The account that receives mail for `recipient`, or nil to reject it.
    /// Subaddresses (`user+tag@`) go to `user@`; then exact aliases; then
    /// the domain's catch-all.
    public func resolve(_ recipient: String) throws -> Route? {
        let canonical = EmailAddress.canonicalize(recipient)
        let lower = recipient.trimmed.asciiLowercased
        let domain = EmailAddress(address: canonical).domain
        guard try hasDomain(domain) else { return nil }
        for candidate in Set([lower, canonical]).sorted(by: { $0.count > $1.count }) {
            if let account = try account(candidate), !account.disabled {
                return Route(account: account, forwardTo: account.forwardTo)
            }
            if let target = try db.execute("SELECT target FROM aliases WHERE address = ?", .text(candidate)).first?["target"]?.text,
               let account = try account(target), !account.disabled {
                return Route(account: account, forwardTo: account.forwardTo)
            }
        }
        if let target = try db.execute("SELECT target FROM aliases WHERE address = ?", .text("*@\(domain)")).first?["target"]?.text,
           let account = try account(target), !account.disabled {
            return Route(account: account, forwardTo: account.forwardTo)
        }
        return nil
    }

    // MARK: Tokens

    /// Records an API token by the hex SHA-256 of its secret.
    public func addToken(hash: String, address: String, label: String, expiresAt: Int64?) throws {
        try requireAccount(address)
        try db.execute(
            "INSERT INTO tokens (hash, address, label, created_at, expires_at) VALUES (?, ?, ?, ?, ?)",
            .text(hash), .text(address.asciiLowercased), .text(label), .int(environment.now()), expiresAt.map(SQLValue.int) ?? .null
        )
    }

    /// The account address a token hash belongs to, if it is valid.
    public func tokenOwner(hash: String) throws -> String? {
        guard let row = try db.execute(
            """
            SELECT t.address, t.expires_at FROM tokens t JOIN accounts a ON a.address = t.address
            WHERE t.hash = ? AND a.disabled = 0
            """,
            .text(hash)
        ).first else { return nil }
        if let expires = row["expires_at"]?.int, expires <= environment.now() {
            try db.execute("DELETE FROM tokens WHERE hash = ?", .text(hash))
            return nil
        }
        return row["address"]?.text
    }

    public func revokeToken(hash: String) throws {
        try db.execute("DELETE FROM tokens WHERE hash = ?", .text(hash))
    }

    /// Revokes `address`'s token whose listed id (a hash prefix) is `id`.
    public func revokeToken(id: String, address: String) throws {
        guard id.count >= 12, id.allSatisfy({ $0.isHexDigit }) else { throw DirectoryError(400, "Invalid token id") }
        try db.execute(
            "DELETE FROM tokens WHERE address = ? AND substr(hash, 1, ?) = ?",
            .text(address.asciiLowercased), .int(Int64(id.count)), .text(id)
        )
    }

    public func tokens(_ address: String) throws -> [JSON] {
        try db.execute("SELECT hash, label, created_at, expires_at FROM tokens WHERE address = ? ORDER BY created_at", .text(address.asciiLowercased)).map {
            [
                "id": .string(String(($0["hash"]?.text ?? "").prefix(12))),
                "label": .string($0["label"]?.text ?? ""),
                "createdAt": .string(MailDate.utc($0["created_at"]?.int ?? 0)),
                "expiresAt": $0["expires_at"]?.int.map { .string(MailDate.utc($0)) } ?? .null,
            ]
        }
    }
}
