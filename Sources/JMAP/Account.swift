import MailCore

/// One JMAP account: a user's mail, stored in a SQLite database (a Durable
/// Object's own storage) with message sources in a blob store (R2).
///
/// All JMAP data types share one modification sequence number; every type's
/// state string is its current value. That makes some `/changes` calls
/// return nothing new, which RFC 8620 allows, in exchange for one counter.
public final class MailAccount: MethodHandler {
    public let db: SQLDatabase
    public let blobs: BlobStore
    public let transport: MailTransport?
    public let accountID: String
    /// The account's own address: its login name and default identity.
    public let address: String
    /// Addresses the account may send from: exact addresses, or `*@domain`.
    public var senderAddresses: [String]
    public let environment: Environment
    /// Advertised in responses; changes only when the session would.
    public var sessionState = "fm1"
    /// Blob keys of destroyed messages, deleted after the SQL changes commit.
    var pendingBlobDeletes: [String] = []

    public init(
        db: SQLDatabase,
        blobs: BlobStore,
        transport: MailTransport?,
        accountID: String,
        address: String,
        senderAddresses: [String] = [],
        environment: Environment
    ) throws {
        self.db = db
        self.blobs = blobs
        self.transport = transport
        self.accountID = accountID
        self.address = address.asciiLowercased
        self.senderAddresses = ([address] + senderAddresses).map(\.asciiLowercased)
        self.environment = environment
        try migrate()
    }

    // MARK: Schema

    static let schemaVersion: Int64 = 3

    private func migrate() throws {
        try db.execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")
        let version = try db.execute("SELECT value FROM meta WHERE key = 'schema'").first?["value"]?.int ?? 0
        guard version < Self.schemaVersion else { return }

        let statements = [
            """
            CREATE TABLE IF NOT EXISTS mailboxes (
              id TEXT PRIMARY KEY, name TEXT NOT NULL, parent_id TEXT, role TEXT,
              sort_order INTEGER NOT NULL DEFAULT 0, subscribed INTEGER NOT NULL DEFAULT 1,
              created INTEGER NOT NULL, updated INTEGER NOT NULL, destroyed INTEGER NOT NULL DEFAULT 0)
            """,
            "CREATE TABLE IF NOT EXISTS threads (id TEXT PRIMARY KEY, created INTEGER NOT NULL, updated INTEGER NOT NULL, destroyed INTEGER NOT NULL DEFAULT 0)",
            """
            CREATE TABLE IF NOT EXISTS emails (
              id TEXT PRIMARY KEY, blob_id TEXT NOT NULL, thread_id TEXT NOT NULL, size INTEGER NOT NULL,
              received_at INTEGER NOT NULL, sent_at INTEGER, message_id TEXT, in_reply_to TEXT, refs TEXT,
              subject TEXT, sender TEXT, from_addr TEXT, to_addr TEXT, cc_addr TEXT, bcc_addr TEXT, reply_to TEXT,
              preview TEXT, has_attachment INTEGER NOT NULL DEFAULT 0, keywords TEXT NOT NULL DEFAULT '{}',
              search TEXT, created INTEGER NOT NULL, updated INTEGER NOT NULL, destroyed INTEGER NOT NULL DEFAULT 0)
            """,
            "CREATE INDEX IF NOT EXISTS emails_thread ON emails(thread_id)",
            "CREATE INDEX IF NOT EXISTS emails_received ON emails(received_at)",
            "CREATE INDEX IF NOT EXISTS emails_updated ON emails(updated)",
            // Full-text search (schema v3): an FTS5 index over the combined
            // `search` text, kept in sync by triggers on `emails`. The
            // `id` column is stored, not indexed, so the index can be
            // joined back to the message. Destroyed rows have `search`
            // NULL, so the destroy trigger drops their index row; updates
            // never touch `search`, but the update trigger keeps the index
            // right if one ever does. The index duplicates the search
            // text (already a copy of data in the blob); a contentless or
            // external-content table would halve that at the cost of
            // trigger complexity — a follow-up, not this spike.
            "CREATE VIRTUAL TABLE IF NOT EXISTS emails_fts USING fts5(id UNINDEXED, text)",
            """
            CREATE TRIGGER IF NOT EXISTS emails_fts_insert AFTER INSERT ON emails
            WHEN NEW.search IS NOT NULL BEGIN
              INSERT INTO emails_fts(id, text) VALUES (NEW.id, NEW.search);
            END
            """,
            """
            CREATE TRIGGER IF NOT EXISTS emails_fts_update AFTER UPDATE OF search ON emails
            WHEN NEW.search IS NOT NULL BEGIN
              DELETE FROM emails_fts WHERE id = OLD.id;
              INSERT INTO emails_fts(id, text) VALUES (NEW.id, NEW.search);
            END
            """,
            """
            CREATE TRIGGER IF NOT EXISTS emails_fts_destroy AFTER UPDATE OF search ON emails
            WHEN NEW.search IS NULL BEGIN
              DELETE FROM emails_fts WHERE id = OLD.id;
            END
            """,
            "CREATE TABLE IF NOT EXISTS email_mailboxes (email_id TEXT NOT NULL, mailbox_id TEXT NOT NULL, PRIMARY KEY (email_id, mailbox_id))",
            "CREATE INDEX IF NOT EXISTS email_mailboxes_mailbox ON email_mailboxes(mailbox_id)",
            "CREATE TABLE IF NOT EXISTS email_keywords (email_id TEXT NOT NULL, keyword TEXT NOT NULL, PRIMARY KEY (email_id, keyword))",
            "CREATE INDEX IF NOT EXISTS email_keywords_keyword ON email_keywords(keyword)",
            "CREATE TABLE IF NOT EXISTS email_refs (email_id TEXT NOT NULL, message_id TEXT NOT NULL, PRIMARY KEY (email_id, message_id))",
            "CREATE INDEX IF NOT EXISTS email_refs_message ON email_refs(message_id)",
            "CREATE TABLE IF NOT EXISTS blobs (id TEXT PRIMARY KEY, size INTEGER NOT NULL, type TEXT, created_at INTEGER NOT NULL)",
            """
            CREATE TABLE IF NOT EXISTS identities (
              id TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '', email TEXT NOT NULL, reply_to TEXT, bcc TEXT,
              text_signature TEXT NOT NULL DEFAULT '', html_signature TEXT NOT NULL DEFAULT '',
              may_delete INTEGER NOT NULL DEFAULT 1, created INTEGER NOT NULL, updated INTEGER NOT NULL,
              destroyed INTEGER NOT NULL DEFAULT 0)
            """,
            """
            CREATE TABLE IF NOT EXISTS submissions (
              id TEXT PRIMARY KEY, identity_id TEXT NOT NULL, email_id TEXT NOT NULL, thread_id TEXT NOT NULL,
              envelope TEXT, send_at INTEGER NOT NULL, undo_status TEXT NOT NULL, delivery_status TEXT,
              created INTEGER NOT NULL, updated INTEGER NOT NULL, destroyed INTEGER NOT NULL DEFAULT 0)
            """,
            """
            CREATE TABLE IF NOT EXISTS vacation (
              id TEXT PRIMARY KEY, is_enabled INTEGER NOT NULL DEFAULT 0, from_date INTEGER, to_date INTEGER,
              subject TEXT, text_body TEXT, html_body TEXT)
            """,
            "CREATE TABLE IF NOT EXISTS vacation_sent (address TEXT PRIMARY KEY, sent_at INTEGER NOT NULL)",
            // The change journal for /queryChanges (RFC 8620 §5.5): one row
            // per mutation, carrying the filter-relevant fields *before* the
            // change, so a query result at an old state can be rebuilt.
            // kind is 'created' (snapshot NULL), 'updated' or 'destroyed'.
            """
            CREATE TABLE IF NOT EXISTS changes_log (
              seq INTEGER PRIMARY KEY, modseq INTEGER NOT NULL, type TEXT NOT NULL,
              id TEXT NOT NULL, kind TEXT NOT NULL, snapshot TEXT)
            """,
            "CREATE INDEX IF NOT EXISTS changes_log_modseq ON changes_log(modseq, type)",
            "CREATE INDEX IF NOT EXISTS changes_log_id ON changes_log(type, id, modseq)",
        ]
        for statement in statements {
            try db.execute(statement)
        }
        // Schema v3: index rows that predate the FTS table (schema v2
        // databases keep their mail; the triggers only fire on new
        // changes). The NOT IN keeps a re-run after an interrupted
        // migration from duplicating rows.
        try db.execute(
            """
            INSERT INTO emails_fts(id, text)
            SELECT id, search FROM emails
            WHERE search IS NOT NULL AND destroyed = 0 AND id NOT IN (SELECT id FROM emails_fts)
            """
        )

        if version == 0 {
            try db.execute("INSERT OR IGNORE INTO meta (key, value) VALUES ('modseq', '0')")
            let modseq = try bump()
            for (index, (name, role)) in [
                ("Inbox", "inbox"), ("Drafts", "drafts"), ("Sent", "sent"),
                ("Archive", "archive"), ("Junk", "junk"), ("Trash", "trash"),
            ].enumerated() {
                let id = newID("m")
                try db.execute(
                    "INSERT INTO mailboxes (id, name, role, sort_order, created, updated) VALUES (?, ?, ?, ?, ?, ?)",
                    .text(id), .text(name), .text(role), .int(Int64(index * 10)), .int(modseq), .int(modseq)
                )
                try journal(type: "mailbox", id: id, kind: "created", snapshot: nil, modseq: modseq)
            }
            try db.execute(
                "INSERT INTO identities (id, name, email, may_delete, created, updated) VALUES (?, '', ?, 0, ?, ?)",
                .text(newID("i")), .text(address), .int(modseq), .int(modseq)
            )
            // The initial mailboxes are journaled, so even state "0" can be
            // reconstructed: nothing existed yet, everything is added.
            try db.execute("INSERT OR IGNORE INTO meta (key, value) VALUES ('journal_start', '0')")
        } else if version < 2 {
            // An upgraded database has no journal for its past: states at or
            // before the migration modseq cannot be reconstructed.
            try db.execute("INSERT OR IGNORE INTO meta (key, value) VALUES ('journal_start', ?)", .text(String(modseq)))
        }
        try db.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('schema', ?)", .text(String(Self.schemaVersion)))
    }

    // MARK: State

    /// The current modification sequence number.
    var modseq: Int64 {
        (try? db.execute("SELECT value FROM meta WHERE key = 'modseq'").first?["value"]?.int) ?? 0
    }

    /// The state string of every data type.
    public var state: String { String(modseq) }

    /// The oldest state `/queryChanges` can reconstruct: states at or
    /// before this predate the change journal.
    var journalStart: Int64 {
        (try? db.execute("SELECT value FROM meta WHERE key = 'journal_start'").first?["value"]?.int) ?? 0
    }

    /// Advances and returns the modification sequence number.
    func bump() throws -> Int64 {
        let next = modseq + 1
        try db.execute("UPDATE meta SET value = ? WHERE key = 'modseq'", .text(String(next)))
        return next
    }

    func newID(_ prefix: String) -> String {
        prefix + environment.randomID()
    }

    func blobKey(_ blobID: String) -> String {
        "\(accountID)/\(blobID)"
    }

    // MARK: Dispatch

    func call(_ name: String, _ arguments: [String: JSON], context: RequestContext) async throws -> [(String, JSON)] {
        if name == "Core/echo" {
            return [(name, .object(arguments))]
        }
        if let accountID = arguments["accountId"]?.string, accountID != self.accountID {
            throw MethodError.accountNotFound
        }
        if arguments["accountId"] == nil, name != "Core/echo" {
            throw MethodError.invalidArguments("accountId is required")
        }
        switch name {
        case "Mailbox/get": return [(name, try mailboxGet(arguments))]
        case "Mailbox/changes": return [(name, try changes(arguments, table: "mailboxes", extra: ["updatedProperties": .null]))]
        case "Mailbox/query": return [(name, try mailboxQuery(arguments))]
        case "Mailbox/queryChanges": return [(name, try queryChanges(arguments, type: .mailbox))]
        case "Email/queryChanges": return [(name, try queryChanges(arguments, type: .email))]
        case "EmailSubmission/queryChanges": return [(name, try queryChanges(arguments, type: .submission))]
        case "Mailbox/set": return [(name, try mailboxSet(arguments, context: context))]
        case "Thread/get": return [(name, try threadGet(arguments))]
        case "Thread/changes": return [(name, try changes(arguments, table: "threads"))]
        case "Email/get": return [(name, try await emailGet(arguments))]
        case "Email/changes": return [(name, try changes(arguments, table: "emails"))]
        case "Email/query": return [(name, try emailQuery(arguments))]
        case "Email/set": return [(name, try await emailSet(arguments, context: context))]
        case "Email/import": return [(name, try await emailImport(arguments, context: context))]
        case "Email/parse": return [(name, try await emailParse(arguments))]
        case "Email/copy": throw MethodError("fromAccountNotFound", "Only one account is available")
        case "SearchSnippet/get": return [(name, try searchSnippetGet(arguments))]
        case "Identity/get": return [(name, try identityGet(arguments))]
        case "Identity/changes": return [(name, try changes(arguments, table: "identities"))]
        case "Identity/set": return [(name, try identitySet(arguments, context: context))]
        case "EmailSubmission/get": return [(name, try submissionGet(arguments))]
        case "EmailSubmission/changes": return [(name, try changes(arguments, table: "submissions"))]
        case "EmailSubmission/query": return [(name, try submissionQuery(arguments))]
        case "EmailSubmission/set": return try await submissionSet(arguments, context: context)
        case "VacationResponse/get": return [(name, try vacationGet(arguments))]
        case "VacationResponse/set": return [(name, try vacationSet(arguments))]
        default: throw MethodError.unknownMethod
        }
    }

    /// Answers a JMAP API request body. Request-level problems are returned
    /// as an RFC 7807 problem object with `status`.
    public func handle(requestBody: [UInt8]) async -> (status: Int, body: JSON) {
        let json: JSON
        do {
            json = try JSON.parse(requestBody)
        } catch {
            return (400, RequestError.notJSON(error.description).json)
        }
        do {
            return (200, try await RequestProcessor.process(json, handler: self))
        } catch {
            return (error.status, error.json)
        }
    }

    // MARK: Shared method helpers

    /// `ifInState` checking for `/set` methods.
    func checkState(_ arguments: [String: JSON]) throws {
        if let expected = arguments["ifInState"]?.string, expected != state {
            throw MethodError.stateMismatch
        }
    }

    /// The `ids` argument of a `/get`: `nil` means all.
    func requestedIDs(_ arguments: [String: JSON], context: RequestContext? = nil) throws -> [String]? {
        guard let ids = arguments["ids"], !ids.isNull else { return nil }
        guard let list = ids.strings, list.count == ids.array?.count else {
            throw MethodError.invalidArguments("ids must be an array of strings")
        }
        guard list.count <= Limits.maxObjectsInGet else { throw MethodError.requestTooLarge }
        return list.map { context?.resolve($0) ?? $0 }
    }

    /// Restricts `object` to `properties` (always keeping `id`).
    func project(_ object: [String: JSON], _ properties: [String]?) -> JSON {
        guard let properties else { return .object(object) }
        var output: [String: JSON] = ["id": object["id"] ?? .null]
        for property in properties {
            if let value = object[property] { output[property] = value }
        }
        return .object(output)
    }

    func properties(_ arguments: [String: JSON]) -> [String]? {
        guard let value = arguments["properties"], !value.isNull else { return nil }
        return value.strings
    }

    /// A standard `/changes` response over a table with `created`,
    /// `updated` and `destroyed` columns.
    func changes(_ arguments: [String: JSON], table: String, extra: [String: JSON] = [:]) throws -> JSON {
        guard let since = arguments["sinceState"]?.string else {
            throw MethodError.invalidArguments("sinceState is required")
        }
        guard let sinceValue = Int64(since), sinceValue <= modseq else {
            throw MethodError.cannotCalculateChanges
        }
        let maxChanges = arguments["maxChanges"]?.int.map { Int($0) }
        if let maxChanges, maxChanges <= 0 {
            throw MethodError.invalidArguments("maxChanges must be positive")
        }
        let rows = try db.execute(
            "SELECT id, created, updated, destroyed FROM \(table) WHERE updated > ? ORDER BY updated, id",
            .int(sinceValue)
        )
        var created: [String] = [], updated: [String] = [], destroyed: [String] = []
        var newState = modseq
        var hasMore = false
        var count = 0
        var lastModseq: Int64 = sinceValue
        for row in rows {
            let rowModseq = row["updated"]?.int ?? 0
            if let maxChanges, count >= maxChanges, rowModseq != lastModseq {
                hasMore = true
                newState = lastModseq
                break
            }
            lastModseq = rowModseq
            let id = row["id"]?.text ?? ""
            let isNew = (row["created"]?.int ?? 0) > sinceValue
            if row["destroyed"]?.bool == true {
                if !isNew { destroyed.append(id) }
            } else if isNew {
                created.append(id)
            } else {
                updated.append(id)
            }
            count += 1
        }
        var response: [String: JSON] = [
            "accountId": .string(accountID),
            "oldState": .string(since),
            "newState": .string(String(newState)),
            "hasMoreChanges": .bool(hasMore),
            "created": JSON(created),
            "updated": JSON(updated),
            "destroyed": JSON(destroyed),
        ]
        for (key, value) in extra { response[key] = value }
        return .object(response)
    }

    /// Builds `IN (?, ?, …)` for `values`.
    func placeholders(_ count: Int) -> String {
        "(" + Array(repeating: "?", count: max(count, 1)).joined(separator: ", ") + ")"
    }
}
