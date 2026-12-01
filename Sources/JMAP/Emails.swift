import MailCore

/// Email (RFC 8621 §4): storage, get, query, set, import and parse.
extension MailAccount {
    // MARK: Ingest

    /// Stores a message and indexes it. Returns its id, blob id, thread id and size.
    @discardableResult
    func ingest(
        _ raw: [UInt8], mailboxIDs: [String], keywords: Set<String>, receivedAt: Int64? = nil,
        existingBlobID: String? = nil
    ) async throws -> (id: String, blobID: String, threadID: String, size: Int64) {
        let blobID = existingBlobID ?? newID("G")
        if existingBlobID == nil {
            try await blobs.put(blobKey(blobID), raw, contentType: "message/rfc822")
        }
        // Everything below is synchronous, so no other request interleaves.
        let parsed = ParsedEmail(raw)
        let modseq = try bump()
        let id = newID("M")
        let threadID = try assignThread(parsed, modseq: modseq)
        let now = receivedAt ?? environment.now()
        let keywordObject = JSON.object(Dictionary(uniqueKeysWithValues: keywords.map { ($0, JSON.bool(true)) }))
        try db.execute(
            """
            INSERT INTO emails (id, blob_id, thread_id, size, received_at, sent_at, message_id, in_reply_to, refs, subject,
              sender, from_addr, to_addr, cc_addr, bcc_addr, reply_to, preview, has_attachment, keywords, search, created, updated)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(id), .text(blobID), .text(threadID), .int(Int64(raw.count)), .int(now), parsed.sentAt.map(SQLValue.int) ?? .null,
                parsed.messageID.isEmpty ? .null : JSON(parsed.messageID).sql,
                parsed.inReplyTo.isEmpty ? .null : JSON(parsed.inReplyTo).sql,
                parsed.references.isEmpty ? .null : JSON(parsed.references).sql,
                SQLValue(parsed.subject),
                parsed.sender.json.sql, parsed.from.json.sql, parsed.to.json.sql, parsed.cc.json.sql, parsed.bcc.json.sql,
                parsed.replyTo.json.sql, .text(parsed.preview), SQLValue(parsed.hasAttachment), keywordObject.sql,
                .text(parsed.searchText), .int(modseq), .int(modseq),
            ]
        )
        for keyword in keywords {
            try db.execute("INSERT OR IGNORE INTO email_keywords (email_id, keyword) VALUES (?, ?)", .text(id), .text(keyword))
        }
        for mailbox in Set(mailboxIDs) {
            try db.execute("INSERT OR IGNORE INTO email_mailboxes (email_id, mailbox_id) VALUES (?, ?)", .text(id), .text(mailbox))
        }
        for reference in Set(parsed.messageID + parsed.inReplyTo + parsed.references) {
            try db.execute("INSERT OR IGNORE INTO email_refs (email_id, message_id) VALUES (?, ?)", .text(id), .text(reference))
        }
        try journal(type: "email", id: id, kind: "created", snapshot: nil, modseq: modseq)
        try touchMailboxes(Set(mailboxIDs), modseq: modseq)
        return (id, blobID, threadID, Int64(raw.count))
    }

    /// Finds the thread of any message this one references or that
    /// references it, or starts a new one.
    private func assignThread(_ parsed: ParsedEmail, modseq: Int64) throws -> String {
        let related = Array(Set(parsed.messageID + parsed.inReplyTo + parsed.references))
        if !related.isEmpty {
            let rows = try db.execute(
                """
                SELECT e.thread_id FROM email_refs r JOIN emails e ON e.id = r.email_id
                WHERE e.destroyed = 0 AND r.message_id IN \(placeholders(related.count))
                ORDER BY e.received_at LIMIT 1
                """,
                related.map(SQLValue.text)
            )
            if let threadID = rows.first?["thread_id"]?.text {
                try db.execute("UPDATE threads SET updated = ?, destroyed = 0 WHERE id = ?", .int(modseq), .text(threadID))
                return threadID
            }
        }
        let threadID = newID("T")
        try db.execute("INSERT INTO threads (id, created, updated) VALUES (?, ?, ?)", .text(threadID), .int(modseq), .int(modseq))
        return threadID
    }

    /// Delivers an incoming message to the Inbox, or to `mailboxRole`.
    /// A message whose Message-ID and size match one already delivered in
    /// the last week is not stored twice (a retried delivery).
    @discardableResult
    public func deliver(_ raw: [UInt8], mailboxRole: String = "inbox", receivedAt: Int64? = nil) async throws -> String {
        let parsed = ParsedEmail(raw)
        if let messageID = parsed.messageID.first {
            let since = (receivedAt ?? environment.now()) - 7 * 86400
            let existing = try db.execute(
                "SELECT id FROM emails WHERE destroyed = 0 AND message_id = ? AND size = ? AND received_at > ? LIMIT 1",
                JSON([messageID]).sql, .int(Int64(raw.count)), .int(since)
            )
            if let id = existing.first?["id"]?.text { return id }
        }
        guard let mailbox = try mailboxID(role: mailboxRole) ?? mailboxID(role: "inbox") else {
            throw MethodError("serverFail", "The account has no inbox")
        }
        let id = try await ingest(raw, mailboxIDs: [mailbox], keywords: [], receivedAt: receivedAt).id
        if mailboxRole == "inbox" {
            await sendVacationResponse(to: parsed)
        }
        return id
    }

    /// The total size of all stored messages, for quota checks.
    public func usedBytes() throws -> Int64 {
        try db.execute("SELECT COALESCE(SUM(size), 0) AS n FROM emails WHERE destroyed = 0").first?["n"]?.int ?? 0
    }

    func destroyEmailRow(_ id: String, modseq: Int64) throws {
        guard let row = try db.execute("SELECT thread_id, blob_id FROM emails WHERE id = ? AND destroyed = 0", .text(id)).first else {
            throw SetError.notFound
        }
        // Journal the pre-destroy membership/keywords/search before the
        // membership rows are deleted and `search` is nulled.
        try journal(type: "email", id: id, kind: "destroyed", snapshot: try emailChangeSnapshot(id: id, includeSearch: true), modseq: modseq)
        let mailboxes = try db.execute("SELECT mailbox_id FROM email_mailboxes WHERE email_id = ?", .text(id)).compactMap { $0["mailbox_id"]?.text }
        try db.execute("DELETE FROM email_mailboxes WHERE email_id = ?", .text(id))
        try db.execute("DELETE FROM email_keywords WHERE email_id = ?", .text(id))
        try db.execute("DELETE FROM email_refs WHERE email_id = ?", .text(id))
        try db.execute(
            "UPDATE emails SET destroyed = 1, updated = ?, search = NULL WHERE id = ?", .int(modseq), .text(id)
        )
        try touchMailboxes(mailboxes, modseq: modseq)
        if let threadID = row["thread_id"]?.text {
            let remaining = try db.execute("SELECT 1 FROM emails WHERE thread_id = ? AND destroyed = 0 LIMIT 1", .text(threadID))
            try db.execute(
                "UPDATE threads SET updated = ?, destroyed = ? WHERE id = ?", .int(modseq), SQLValue(remaining.isEmpty), .text(threadID)
            )
        }
        if let blobID = row["blob_id"]?.text {
            pendingBlobDeletes.append(blobKey(blobID))
        }
    }

    /// Deletes the sources of destroyed messages (after the SQL changes).
    func flushBlobDeletes() async {
        let keys = pendingBlobDeletes
        pendingBlobDeletes.removeAll()
        guard !keys.isEmpty else { return }
        // A blob may be shared by a re-imported message; keep it if so.
        var unused: [String] = []
        for key in keys {
            let blobID = String(key.dropFirst(accountID.count + 1))
            if try! db.execute("SELECT 1 FROM emails WHERE blob_id = ? AND destroyed = 0 LIMIT 1", .text(blobID)).isEmpty {
                unused.append(key)
            }
        }
        try? await blobs.delete(unused)
    }

    // MARK: Email/get

    static let defaultEmailProperties = [
        "id", "blobId", "threadId", "mailboxIds", "keywords", "size", "receivedAt", "messageId", "inReplyTo",
        "references", "sender", "from", "to", "cc", "bcc", "replyTo", "subject", "sentAt", "hasAttachment",
        "preview", "bodyValues", "textBody", "htmlBody", "attachments",
    ]

    static let bodyDependentProperties: Set<String> = ["headers", "bodyStructure", "bodyValues", "textBody", "htmlBody", "attachments"]

    func emailGet(_ arguments: [String: JSON]) async throws -> JSON {
        guard let ids = try requestedIDs(arguments) else {
            // Fetching every message is not useful; RFC 8621 allows refusing it.
            throw MethodError("requestTooLarge", "Email/get requires ids")
        }
        let properties = properties(arguments) ?? Self.defaultEmailProperties
        let bodyProperties = arguments["bodyProperties"]?.strings ?? EmailRendering.defaultBodyProperties
        let options = BodyValueOptions(arguments)
        let needsBody = properties.contains { Self.bodyDependentProperties.contains($0) || $0.hasPrefix("header:") }

        var list: [JSON] = []
        var notFound: [String] = []
        for id in ids {
            guard let row = try db.execute("SELECT * FROM emails WHERE id = ? AND destroyed = 0", .text(id)).first else {
                notFound.append(id)
                continue
            }
            var parsed: ParsedEmail?
            if needsBody, let blobID = row["blob_id"]?.text, let raw = try await blobs.get(blobKey(blobID)) {
                parsed = ParsedEmail(raw)
            }
            list.append(try emailJSON(row: row, parsed: parsed, properties: properties, bodyProperties: bodyProperties, options: options))
        }
        return ["accountId": .string(accountID), "state": .string(state), "list": .array(list), "notFound": JSON(notFound)]
    }

    struct BodyValueOptions {
        var text = false
        var html = false
        var all = false
        var maxBytes = 0

        init(_ arguments: [String: JSON]) {
            text = arguments["fetchTextBodyValues"]?.bool ?? false
            html = arguments["fetchHTMLBodyValues"]?.bool ?? false
            all = arguments["fetchAllBodyValues"]?.bool ?? false
            maxBytes = Int(arguments["maxBodyValueBytes"]?.int ?? 0)
        }
    }

    /// An Email object from its row (nil for Email/parse) and, for the
    /// body properties, its parsed source.
    func emailJSON(
        row: SQLRow?, parsed: ParsedEmail?, properties: [String], bodyProperties: [String], options: BodyValueOptions,
        blobID explicitBlobID: String? = nil
    ) throws -> JSON {
        let id = row?["id"]?.text
        let blobID = row?["blob_id"]?.text ?? explicitBlobID
        var object: [String: JSON] = [:]
        if let id { object["id"] = .string(id) }

        func addresses(_ column: String, _ fallback: [EmailAddress]?) -> JSON {
            if let row { return row[column]?.json ?? .null }
            return fallback?.json ?? .null
        }
        func ids(_ column: String, _ fallback: [String]?) -> JSON {
            if let row { return row[column]?.json ?? .null }
            guard let fallback, !fallback.isEmpty else { return .null }
            return JSON(fallback)
        }

        for property in properties {
            switch property {
            case "id": break
            case "blobId": object[property] = JSON(blobID)
            case "threadId": object[property] = JSON(row?["thread_id"]?.text)
            case "mailboxIds":
                guard let id else { object[property] = .null; break }
                let mailboxes = try db.execute("SELECT mailbox_id FROM email_mailboxes WHERE email_id = ?", .text(id))
                object[property] = .object(Dictionary(uniqueKeysWithValues: mailboxes.compactMap { $0["mailbox_id"]?.text }.map { ($0, JSON.bool(true)) }))
            case "keywords":
                object[property] = row?["keywords"]?.json ?? (row == nil ? .null : [:])
            case "size": object[property] = .int(row?["size"]?.int ?? Int64(parsed?.root.range.count ?? 0))
            case "receivedAt": object[property] = row?["received_at"]?.int.map { .string(MailDate.utc($0)) } ?? .null
            case "messageId": object[property] = ids("message_id", parsed?.messageID)
            case "inReplyTo": object[property] = ids("in_reply_to", parsed?.inReplyTo)
            case "references": object[property] = ids("refs", parsed?.references)
            case "sender": object[property] = addresses("sender", parsed?.sender)
            case "from": object[property] = addresses("from_addr", parsed?.from)
            case "to": object[property] = addresses("to_addr", parsed?.to)
            case "cc": object[property] = addresses("cc_addr", parsed?.cc)
            case "bcc": object[property] = addresses("bcc_addr", parsed?.bcc)
            case "replyTo": object[property] = addresses("reply_to", parsed?.replyTo)
            case "subject": object[property] = row.map { JSON($0["subject"]?.text) } ?? JSON(parsed?.subject)
            case "sentAt":
                let sentAt = row?["sent_at"]?.int ?? parsed?.sentAt
                object[property] = sentAt.map { .string(MailDate.utc($0)) } ?? .null
            case "hasAttachment": object[property] = .bool(row?["has_attachment"]?.bool ?? parsed?.hasAttachment ?? false)
            case "preview": object[property] = .string(row?["preview"]?.text ?? parsed?.preview ?? "")
            case "headers":
                object[property] = parsed.map { EmailRendering.headersJSON($0.root.headers) } ?? .null
            case "bodyStructure":
                object[property] = parsed.map {
                    EmailRendering.bodyPart($0.root, blobID: blobID, properties: bodyProperties + ["subParts"])
                } ?? .null
            case "textBody", "htmlBody", "attachments":
                guard let parsed else { object[property] = .null; break }
                let parts = property == "textBody" ? parsed.structure.textBody
                    : property == "htmlBody" ? parsed.structure.htmlBody : parsed.structure.attachments
                object[property] = .array(parts.map { EmailRendering.bodyPart($0, blobID: blobID, properties: bodyProperties) })
            case "bodyValues":
                guard let parsed else { object[property] = .null; break }
                var values: [String: JSON] = [:]
                var wanted: [MIMEPart] = []
                if options.all {
                    wanted = parsed.root.allParts.filter { !$0.isMultipart && $0.mediaType.hasPrefix("text/") }
                } else {
                    if options.text { wanted += parsed.structure.textBody }
                    if options.html { wanted += parsed.structure.htmlBody }
                }
                for part in wanted where part.mediaType.hasPrefix("text/") {
                    values[part.partID] = EmailRendering.bodyValue(part, maxBytes: options.maxBytes)
                }
                object[property] = .object(values)
            default:
                if property.hasPrefix("header:") {
                    object[property] = parsed.map { EmailRendering.headerValue(property, in: $0.root.headers) } ?? .null
                } else {
                    throw MethodError.invalidArguments("Unknown property \(property)")
                }
            }
        }
        return .object(object)
    }

    // MARK: Email/parse

    func emailParse(_ arguments: [String: JSON]) async throws -> JSON {
        let blobIDs = arguments["blobIds"]?.strings ?? []
        let properties = properties(arguments) ?? [
            "messageId", "inReplyTo", "references", "sender", "from", "to", "cc", "bcc", "replyTo", "subject",
            "sentAt", "hasAttachment", "preview", "bodyValues", "textBody", "htmlBody", "attachments",
        ]
        let bodyProperties = arguments["bodyProperties"]?.strings ?? EmailRendering.defaultBodyProperties
        var parsedObjects: [String: JSON] = [:]
        var notParsable: [String] = []
        var notFound: [String] = []
        for blobID in blobIDs {
            guard let raw = try await blob(blobID) else {
                notFound.append(blobID)
                continue
            }
            if raw.bytes.isEmpty { notParsable.append(blobID); continue }
            let parsed = ParsedEmail(raw.bytes)
            parsedObjects[blobID] = try emailJSON(
                row: nil, parsed: parsed, properties: properties.filter { !["id", "threadId", "mailboxIds", "keywords", "receivedAt"].contains($0) },
                bodyProperties: bodyProperties, options: BodyValueOptions(arguments), blobID: blobID
            )
        }
        return [
            "accountId": .string(accountID),
            "parsed": parsedObjects.isEmpty ? .null : .object(parsedObjects),
            "notParsable": notParsable.isEmpty ? .null : JSON(notParsable),
            "notFound": notFound.isEmpty ? .null : JSON(notFound),
        ]
    }

    // MARK: Email/query

    func emailQuery(_ arguments: [String: JSON]) throws -> JSON {
        let pairs = try emailQueryPairs(arguments)
        let collapse = arguments["collapseThreads"]?.bool ?? false
        var ids: [String] = []
        if collapse {
            var seenThreads = Set<String>()
            for pair in pairs where seenThreads.insert(pair.threadID).inserted {
                ids.append(pair.id)
            }
        } else {
            ids = pairs.map(\.id)
        }
        return try queryResponse(ids, arguments: arguments, collapse: collapse, canCalculate: true)
    }

    /// The Email/query result as ordered (id, threadId) pairs, before
    /// collapsing threads and before position/limit paging.
    func emailQueryPairs(_ arguments: [String: JSON]) throws -> [(id: String, threadID: String)] {
        var bindings: [SQLValue] = []
        var whereClause = "e.destroyed = 0"
        if let filter = arguments["filter"], !filter.isNull {
            whereClause += " AND " + (try filterSQL(filter, &bindings))
        }
        var orderTerms: [String] = []
        for comparator in arguments["sort"]?.array ?? [] {
            let direction = (comparator["isAscending"]?.bool ?? false) ? "ASC" : "DESC"
            switch comparator["property"]?.string {
            case "receivedAt": orderTerms.append("e.received_at \(direction)")
            case "sentAt": orderTerms.append("COALESCE(e.sent_at, e.received_at) \(direction)")
            case "size": orderTerms.append("e.size \(direction)")
            case "subject": orderTerms.append("lower(COALESCE(e.subject, '')) \(direction)")
            case "from": orderTerms.append("lower(COALESCE(json_extract(e.from_addr, '$[0].name'), json_extract(e.from_addr, '$[0].email'), '')) \(direction)")
            case "to": orderTerms.append("lower(COALESCE(json_extract(e.to_addr, '$[0].name'), json_extract(e.to_addr, '$[0].email'), '')) \(direction)")
            case "hasKeyword", "allInThreadHaveKeyword", "someInThreadHaveKeyword":
                guard let keyword = comparator["keyword"]?.string else { throw MethodError.unsupportedSort }
                bindings.append(.text(keyword))
                orderTerms.append("EXISTS (SELECT 1 FROM email_keywords k WHERE k.email_id = e.id AND k.keyword = ?) \(direction)")
            case "relevance":
                // Ranked by bm25 over the filter's positive text/body
                // terms, most relevant first by default (bm25 is
                // negative, so the default direction is ASC). A message
                // matching none of the terms has no rank and sorts last.
                // With no text terms at all there is nothing to rank by.
                // The rank is a correlated subquery so the filter keeps
                // its own MATCH subqueries and their NOT/OR semantics.
                guard let expression = FTSSearch.rankingExpression(arguments["filter"]) else {
                    throw MethodError.unsupportedSort
                }
                bindings.append(.text(expression))
                let rankDirection = (comparator["isAscending"]?.bool ?? false) ? "DESC" : "ASC"
                orderTerms.append("COALESCE((SELECT bm25(emails_fts) FROM emails_fts WHERE emails_fts MATCH ? AND emails_fts.id = e.id), 0) \(rankDirection)")
            default:
                throw MethodError.unsupportedSort
            }
        }
        if orderTerms.isEmpty { orderTerms.append("e.received_at DESC") }
        // Times have one-second resolution: break ties by arrival order, in
        // the direction of the first comparator.
        let firstAscending = arguments["sort"]?.array?.first?["isAscending"]?.bool ?? false
        orderTerms.append("e.created \(firstAscending ? "ASC" : "DESC")")
        orderTerms.append("e.id DESC")

        let rows = try db.execute(
            "SELECT e.id, e.thread_id FROM emails e WHERE \(whereClause) ORDER BY \(orderTerms.joined(separator: ", "))",
            bindings
        )
        return rows.compactMap { row in
            guard let id = row["id"]?.text, let threadID = row["thread_id"]?.text else { return nil }
            return (id, threadID)
        }
    }

    /// Escapes `%`, `_` and `\` for a LIKE pattern with ESCAPE '\'.
    func likePattern(_ text: String) -> SQLValue {
        var escaped = ""
        for character in text.lowercased() {
            if character == "%" || character == "_" || character == "\\" { escaped.append("\\") }
            escaped.append(character)
        }
        return .text("%\(escaped)%")
    }

    /// Translates an Email FilterOperator/FilterCondition to SQL.
    func filterSQL(_ filter: JSON, _ bindings: inout [SQLValue]) throws -> String {
        if let op = filter["operator"]?.string {
            guard let conditions = filter["conditions"]?.array else { throw MethodError.unsupportedFilter }
            if conditions.isEmpty { return op == "OR" ? "0" : "1" }
            let parts = try conditions.map { "(" + (try filterSQL($0, &bindings)) + ")" }
            switch op {
            case "AND": return parts.joined(separator: " AND ")
            case "OR": return parts.joined(separator: " OR ")
            case "NOT": return "NOT (" + parts.joined(separator: " OR ") + ")"
            default: throw MethodError.unsupportedFilter
            }
        }
        guard let condition = filter.object else { throw MethodError.unsupportedFilter }
        var clauses: [String] = []
        for (key, value) in condition {
            switch key {
            case "inMailbox":
                guard let id = value.string else { throw MethodError.unsupportedFilter }
                bindings.append(.text(id))
                clauses.append("EXISTS (SELECT 1 FROM email_mailboxes m WHERE m.email_id = e.id AND m.mailbox_id = ?)")
            case "inMailboxOtherThan":
                let ids = value.strings ?? []
                bindings.append(contentsOf: ids.map(SQLValue.text))
                clauses.append("EXISTS (SELECT 1 FROM email_mailboxes m WHERE m.email_id = e.id AND m.mailbox_id NOT IN \(placeholders(ids.count)))")
                if ids.isEmpty { bindings.append(.text("")) }
            case "before", "after":
                guard let date = value.string.flatMap(MailDate.parseRFC3339) else { throw MethodError.unsupportedFilter }
                bindings.append(.int(date))
                clauses.append(key == "before" ? "e.received_at < ?" : "e.received_at >= ?")
            case "minSize", "maxSize":
                guard let size = value.int else { throw MethodError.unsupportedFilter }
                bindings.append(.int(size))
                clauses.append(key == "minSize" ? "e.size >= ?" : "e.size < ?")
            case "hasKeyword", "notKeyword":
                guard let keyword = value.string?.asciiLowercased else { throw MethodError.unsupportedFilter }
                bindings.append(.text(keyword))
                clauses.append((key == "notKeyword" ? "NOT " : "") + "EXISTS (SELECT 1 FROM email_keywords k WHERE k.email_id = e.id AND k.keyword = ?)")
            case "allInThreadHaveKeyword", "someInThreadHaveKeyword", "noneInThreadHaveKeyword":
                guard let keyword = value.string?.asciiLowercased else { throw MethodError.unsupportedFilter }
                bindings.append(.text(keyword))
                let has = "EXISTS (SELECT 1 FROM email_keywords k WHERE k.email_id = t.id AND k.keyword = ?)"
                switch key {
                case "allInThreadHaveKeyword":
                    clauses.append("NOT EXISTS (SELECT 1 FROM emails t WHERE t.thread_id = e.thread_id AND t.destroyed = 0 AND NOT \(has))")
                case "someInThreadHaveKeyword":
                    clauses.append("EXISTS (SELECT 1 FROM emails t WHERE t.thread_id = e.thread_id AND t.destroyed = 0 AND \(has))")
                default:
                    clauses.append("NOT EXISTS (SELECT 1 FROM emails t WHERE t.thread_id = e.thread_id AND t.destroyed = 0 AND \(has))")
                }
            case "hasAttachment":
                bindings.append(SQLValue(value.bool ?? false))
                clauses.append("e.has_attachment = ?")
            case "text", "body":
                guard let text = value.string else { throw MethodError.unsupportedFilter }
                if let expression = FTSSearch.matchExpression(text) {
                    bindings.append(.text(expression))
                    // The MATCH lives in its own subquery: FTS5 rejects
                    // MATCH under NOT, or OR-ed with a non-FTS condition
                    // ("unable to use function MATCH in the requested
                    // context"), but a self-contained subquery can appear
                    // anywhere a predicate can. `text` and `body` are
                    // still the same search (see FTSSearch).
                    clauses.append("e.id IN (SELECT id FROM emails_fts WHERE emails_fts MATCH ?)")
                } else {
                    // No searchable words (e.g. only punctuation): FTS5
                    // cannot express it, and an empty MATCH is a syntax
                    // error, so the condition matches nothing.
                    clauses.append("0")
                }
            case "from", "to", "cc", "bcc":
                guard let text = value.string else { throw MethodError.unsupportedFilter }
                bindings.append(likePattern(text))
                let column = key == "from" ? "from_addr" : key == "to" ? "to_addr" : key == "cc" ? "cc_addr" : "bcc_addr"
                clauses.append("lower(COALESCE(e.\(column), '')) LIKE ? ESCAPE '\\'")
            case "subject":
                guard let text = value.string else { throw MethodError.unsupportedFilter }
                bindings.append(likePattern(text))
                clauses.append("lower(COALESCE(e.subject, '')) LIKE ? ESCAPE '\\'")
            case "header":
                // Only Message-ID lookups are supported, through the reference index.
                guard let pair = value.strings, pair.count == 2, pair[0].asciiLowercased == "message-id" else {
                    throw MethodError.unsupportedFilter
                }
                bindings.append(.text(ParsedEmail.stripBrackets(pair[1].trimmed)))
                clauses.append("EXISTS (SELECT 1 FROM email_refs r WHERE r.email_id = e.id AND r.message_id = ?)")
            default:
                throw MethodError("unsupportedFilter", "Unsupported filter property \(key)")
            }
        }
        return clauses.isEmpty ? "1" : clauses.joined(separator: " AND ")
    }

    // MARK: Email/set

    func emailSet(_ arguments: [String: JSON], context: RequestContext) async throws -> JSON {
        try checkState(arguments)
        let oldState = state
        var created: [String: JSON] = [:], updated: [String: JSON] = [:], destroyed: [String] = []
        var notCreated: [String: JSON] = [:], notUpdated: [String: JSON] = [:], notDestroyed: [String: JSON] = [:]

        let creates = arguments["create"]?.object ?? [:]
        let updates = arguments["update"]?.object ?? [:]
        let destroys = arguments["destroy"]?.strings ?? []
        guard creates.count + updates.count + destroys.count <= Limits.maxObjectsInSet else {
            throw MethodError.requestTooLarge
        }

        for (creationID, object) in creates.sorted(by: { $0.key < $1.key }) {
            do {
                let result = try await createEmail(object, context: context)
                context.createdIDs[creationID] = result.id
                created[creationID] = [
                    "id": .string(result.id), "blobId": .string(result.blobID),
                    "threadId": .string(result.threadID), "size": .int(result.size),
                ]
            } catch let error as SetError {
                notCreated[creationID] = error.json
            }
        }

        if !updates.isEmpty {
            let modseq = try bump()
            for (rawID, patch) in updates {
                guard let id = context.resolve(rawID) else {
                    notUpdated[rawID] = SetError.notFound.json
                    continue
                }
                do {
                    try updateEmail(id, patch, context: context, modseq: modseq)
                    updated[id] = .null
                } catch let error as SetError {
                    notUpdated[id] = error.json
                }
            }
        }

        if !destroys.isEmpty {
            let modseq = try bump()
            for rawID in destroys {
                guard let id = context.resolve(rawID) else {
                    notDestroyed[rawID] = SetError.notFound.json
                    continue
                }
                do {
                    try destroyEmailRow(id, modseq: modseq)
                    destroyed.append(id)
                } catch let error as SetError {
                    notDestroyed[id] = error.json
                }
            }
            await flushBlobDeletes()
        }
        return setResponse(oldState: oldState, created: created, updated: updated, destroyed: destroyed,
                           notCreated: notCreated, notUpdated: notUpdated, notDestroyed: notDestroyed)
    }

    /// Parses a `mailboxIds` value, resolving creation ids.
    private func mailboxIDs(_ value: JSON?, context: RequestContext) throws -> [String] {
        guard let object = value?.object, !object.isEmpty else {
            throw SetError.invalidProperties(["mailboxIds"], "An email must be in at least one mailbox")
        }
        var ids: [String] = []
        for (raw, flag) in object where flag.bool == true {
            guard let id = context.resolve(raw), try mailboxExists(id) else {
                throw SetError.invalidProperties(["mailboxIds"], "No mailbox \(raw)")
            }
            ids.append(id)
        }
        if ids.isEmpty { throw SetError.invalidProperties(["mailboxIds"]) }
        return ids
    }

    private func keywordSet(_ value: JSON?) throws -> Set<String> {
        guard let value, !value.isNull else { return [] }
        guard let object = value.object else { throw SetError.invalidProperties(["keywords"]) }
        var keywords = Set<String>()
        for (keyword, flag) in object where flag.bool == true {
            guard Self.isValidKeyword(keyword) else { throw SetError.invalidProperties(["keywords"], "Invalid keyword \(keyword)") }
            keywords.insert(keyword.asciiLowercased)
        }
        return keywords
    }

    static func isValidKeyword(_ keyword: String) -> Bool {
        let forbidden: Set<Character> = ["(", ")", "{", "]", "%", "*", "\"", "\\", " "]
        return !keyword.isEmpty && keyword.utf8.count <= 255
            && keyword.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
            && !keyword.contains { forbidden.contains($0) }
    }

    private func createEmail(_ value: JSON, context: RequestContext) async throws -> (id: String, blobID: String, threadID: String, size: Int64) {
        guard let object = value.object else { throw SetError.invalidProperties([]) }
        let mailboxes = try mailboxIDs(object["mailboxIds"], context: context)
        let keywords = try keywordSet(object["keywords"])
        if object["bodyStructure"] != nil {
            throw SetError.invalidProperties(["bodyStructure"], "Use textBody, htmlBody and attachments")
        }
        if let headers = object["headers"], !(headers.array?.isEmpty ?? true) {
            throw SetError.invalidProperties(["headers"], "Setting raw headers is not supported")
        }

        func addresses(_ key: String) throws -> [EmailAddress] {
            guard let value = object[key], !value.isNull else { return [] }
            guard let list = value.array else { throw SetError.invalidProperties([key]) }
            return try list.map {
                guard let address = EmailAddress(json: $0), EmailAddress.isValid(address.address) else {
                    throw SetError.invalidProperties([key], "Invalid address")
                }
                return address
            }
        }
        let now = environment.now()
        let sentAt = object["sentAt"]?.string.flatMap(MailDate.parseRFC3339) ?? now
        let from = try addresses("from")
        let domain = (from.first ?? EmailAddress(address: address)).domain
        let messageID = object["messageId"]?.strings?.first.map { "<\($0)>" } ?? MessageBuilder.newMessageID(domain: domain)
        var builder = MessageBuilder(date: sentAt, messageID: messageID)
        builder.from = from
        builder.to = try addresses("to")
        builder.cc = try addresses("cc")
        builder.bcc = try addresses("bcc")
        builder.replyTo = try addresses("replyTo")
        builder.sender = try addresses("sender").first
        builder.includeBcc = true
        builder.subject = object["subject"]?.string
        builder.inReplyTo = (object["inReplyTo"]?.strings ?? []).map { "<\($0)>" }
        builder.references = (object["references"]?.strings ?? []).map { "<\($0)>" }
        for (key, value) in object where key.hasPrefix("header:") {
            // header:Name:asText style custom headers.
            let parts = key.split(separator: ":").map(String.init)
            guard parts.count >= 2, let text = value.string else { throw SetError.invalidProperties([key]) }
            builder.extraHeaders.append((parts[1], EncodedWord.encodeIfNeeded(text)))
        }

        let bodyValues = object["bodyValues"]?.object ?? [:]
        func bodyText(_ key: String, type: String) throws -> String? {
            guard let parts = object[key]?.array, !parts.isEmpty else { return nil }
            guard parts.count == 1, let partID = parts[0]["partId"]?.string,
                  let value = bodyValues[partID]?["value"]?.string else {
                throw SetError.invalidProperties([key], "\(key) must be one part referencing bodyValues")
            }
            if let declared = parts[0]["type"]?.string, declared != type {
                throw SetError.invalidProperties([key], "\(key) must be \(type)")
            }
            return value
        }
        builder.textBody = try bodyText("textBody", type: "text/plain")
        builder.htmlBody = try bodyText("htmlBody", type: "text/html")

        for attachment in object["attachments"]?.array ?? [] {
            guard let blobID = attachment["blobId"]?.string, let data = try await blob(blobID) else {
                throw SetError("blobNotFound", "Attachment blob not found", properties: ["attachments"])
            }
            builder.attachments.append(MessageBuilder.Attachment(
                filename: attachment["name"]?.string,
                contentType: attachment["type"]?.string ?? data.type ?? "application/octet-stream",
                data: data.bytes,
                contentID: attachment["cid"]?.string,
                inline: attachment["disposition"]?.string == "inline"
            ))
        }
        let raw = builder.build()
        let receivedAt = object["receivedAt"]?.string.flatMap(MailDate.parseRFC3339)
        return try await ingest(raw, mailboxIDs: mailboxes, keywords: keywords, receivedAt: receivedAt)
    }

    func updateEmail(_ id: String, _ patchValue: JSON, context: RequestContext, modseq: Int64) throws {
        guard let row = try db.execute("SELECT keywords FROM emails WHERE id = ? AND destroyed = 0", .text(id)).first else {
            throw SetError.notFound
        }
        guard let patch = patchValue.object else { throw SetError.invalidProperties([]) }
        var keywords = Set((row["keywords"]?.json.object ?? [:]).keys)
        let originalKeywords = keywords
        let originalMailboxes = Set(try db.execute("SELECT mailbox_id FROM email_mailboxes WHERE email_id = ?", .text(id)).compactMap { $0["mailbox_id"]?.text })
        var mailboxes = originalMailboxes

        for (path, value) in patch {
            if path == "keywords" {
                keywords = try keywordSet(value)
            } else if path.hasPrefix("keywords/") {
                let keyword = String(path.dropFirst("keywords/".count)).asciiLowercased
                guard Self.isValidKeyword(keyword) else { throw SetError.invalidProperties([path]) }
                if value.bool == true { keywords.insert(keyword) } else if value.isNull { keywords.remove(keyword) } else {
                    throw SetError.invalidProperties([path])
                }
            } else if path == "mailboxIds" {
                mailboxes = Set(try mailboxIDs(value, context: context))
            } else if path.hasPrefix("mailboxIds/") {
                let raw = String(path.dropFirst("mailboxIds/".count))
                guard let mailbox = context.resolve(raw) else { throw SetError.invalidProperties([path]) }
                if value.bool == true {
                    guard try mailboxExists(mailbox) else { throw SetError.invalidProperties([path], "No such mailbox") }
                    mailboxes.insert(mailbox)
                } else if value.isNull {
                    mailboxes.remove(mailbox)
                } else {
                    throw SetError.invalidProperties([path])
                }
            } else {
                throw SetError.invalidProperties([path], "Only keywords and mailboxIds can be changed")
            }
        }
        if mailboxes.isEmpty { throw SetError.invalidProperties(["mailboxIds"], "An email must be in at least one mailbox") }

        // Journal the pre-change membership/keywords before mutating, so
        // /queryChanges can rebuild the result at an older state.
        let snapshot: JSON = [
            "mailboxIds": JSON(Array(originalMailboxes).sorted()),
            "keywords": JSON(Array(originalKeywords).sorted()),
        ]
        try journal(type: "email", id: id, kind: "updated", snapshot: snapshot, modseq: modseq)
        let keywordObject = JSON.object(Dictionary(uniqueKeysWithValues: keywords.sorted().map { ($0, JSON.bool(true)) }))
        try db.execute("UPDATE emails SET keywords = ?, updated = ? WHERE id = ?", keywordObject.sql, .int(modseq), .text(id))
        for keyword in originalKeywords.subtracting(keywords) {
            try db.execute("DELETE FROM email_keywords WHERE email_id = ? AND keyword = ?", .text(id), .text(keyword))
        }
        for keyword in keywords.subtracting(originalKeywords) {
            try db.execute("INSERT OR IGNORE INTO email_keywords (email_id, keyword) VALUES (?, ?)", .text(id), .text(keyword))
        }
        for mailbox in originalMailboxes.subtracting(mailboxes) {
            try db.execute("DELETE FROM email_mailboxes WHERE email_id = ? AND mailbox_id = ?", .text(id), .text(mailbox))
        }
        for mailbox in mailboxes.subtracting(originalMailboxes) {
            try db.execute("INSERT OR IGNORE INTO email_mailboxes (email_id, mailbox_id) VALUES (?, ?)", .text(id), .text(mailbox))
        }
        // Counts change with membership and with $seen.
        var touched = originalMailboxes.symmetricDifference(mailboxes)
        if originalKeywords.contains("$seen") != keywords.contains("$seen") {
            touched.formUnion(mailboxes)
        }
        try touchMailboxes(touched, modseq: modseq)
        // Thread "changes" include changes to its emails' keywords per some clients; not required.
    }

    // MARK: Email/import

    func emailImport(_ arguments: [String: JSON], context: RequestContext) async throws -> JSON {
        try checkState(arguments)
        let oldState = state
        var created: [String: JSON] = [:]
        var notCreated: [String: JSON] = [:]
        for (creationID, object) in arguments["emails"]?.object ?? [:] {
            do {
                guard let blobID = object["blobId"]?.string.flatMap(context.resolve), let data = try await blob(blobID) else {
                    throw SetError("blobNotFound", "Blob not found", properties: ["blobId"])
                }
                let mailboxes = try mailboxIDs(object["mailboxIds"], context: context)
                let keywords = try keywordSet(object["keywords"])
                let receivedAt = object["receivedAt"]?.string.flatMap(MailDate.parseRFC3339)
                let result = try await ingest(data.bytes, mailboxIDs: mailboxes, keywords: keywords, receivedAt: receivedAt)
                context.createdIDs[creationID] = result.id
                created[creationID] = [
                    "id": .string(result.id), "blobId": .string(result.blobID),
                    "threadId": .string(result.threadID), "size": .int(result.size),
                ]
            } catch let error as SetError {
                notCreated[creationID] = error.json
            }
        }
        return [
            "accountId": .string(accountID), "oldState": .string(oldState), "newState": .string(state),
            "created": created.isEmpty ? .null : .object(created),
            "notCreated": notCreated.isEmpty ? .null : .object(notCreated),
        ]
    }

    // MARK: SearchSnippet/get

    func searchSnippetGet(_ arguments: [String: JSON]) throws -> JSON {
        let ids = arguments["emailIds"]?.strings ?? []
        var terms: [String] = []
        func collect(_ filter: JSON?) {
            guard let filter else { return }
            if let conditions = filter["conditions"]?.array, filter["operator"]?.string != "NOT" {
                conditions.forEach(collect)
            }
            for key in ["text", "subject", "body"] {
                if let term = filter[key]?.string, !term.isEmpty { terms.append(term) }
            }
        }
        collect(arguments["filter"])
        var list: [JSON] = []
        var notFound: [String] = []
        for id in ids {
            guard let row = try db.execute("SELECT subject, preview FROM emails WHERE id = ? AND destroyed = 0", .text(id)).first else {
                notFound.append(id)
                continue
            }
            list.append([
                "emailId": .string(id),
                "subject": Self.highlight(row["subject"]?.text, terms),
                "preview": Self.highlight(row["preview"]?.text, terms),
            ])
        }
        return ["accountId": .string(accountID), "list": .array(list), "notFound": notFound.isEmpty ? .null : JSON(notFound)]
    }

    /// HTML-escapes `text` and wraps matches of `terms` in `<mark>`; nil if nothing matched.
    static func highlight(_ text: String?, _ terms: [String]) -> JSON {
        guard let text, !terms.isEmpty else { return .null }
        let lower = Array(text.lowercased())
        let characters = Array(text)
        guard lower.count == characters.count else { return .null }
        var marked = [Bool](repeating: false, count: characters.count)
        for term in terms {
            let needle = Array(term.lowercased())
            guard !needle.isEmpty, needle.count <= lower.count else { continue }
            var index = 0
            while index + needle.count <= lower.count {
                if Array(lower[index..<(index + needle.count)]) == needle {
                    for offset in 0..<needle.count { marked[index + offset] = true }
                    index += needle.count
                } else {
                    index += 1
                }
            }
        }
        guard marked.contains(true) else { return .null }
        var output = ""
        var open = false
        for (index, character) in characters.enumerated() {
            if marked[index] && !open { output += "<mark>"; open = true }
            if !marked[index] && open { output += "</mark>"; open = false }
            switch character {
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            case "&": output += "&amp;"
            case "\"": output += "&quot;"
            default: output.append(character)
            }
        }
        if open { output += "</mark>" }
        return .string(output)
    }
}
