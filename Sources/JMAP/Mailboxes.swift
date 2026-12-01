import MailCore

/// Mailbox and Thread (RFC 8621 §2, §3).
extension MailAccount {
    static let mailboxRoles: Set<String> = [
        "all", "archive", "drafts", "flagged", "important", "inbox", "junk", "sent", "subscribed", "trash",
    ]

    struct MailboxRow {
        var id: String
        var name: String
        var parentID: String?
        var role: String?
        var sortOrder: Int64
        var subscribed: Bool

        init(_ row: SQLRow) {
            id = row["id"]?.text ?? ""
            name = row["name"]?.text ?? ""
            parentID = row["parent_id"]?.text
            role = row["role"]?.text
            sortOrder = row["sort_order"]?.int ?? 0
            subscribed = row["subscribed"]?.bool ?? true
        }
    }

    func mailboxRows() throws -> [MailboxRow] {
        try db.execute("SELECT * FROM mailboxes WHERE destroyed = 0 ORDER BY sort_order, name").map(MailboxRow.init)
    }

    /// The id of the mailbox with `role`.
    public func mailboxID(role: String) throws -> String? {
        try db.execute("SELECT id FROM mailboxes WHERE role = ? AND destroyed = 0", .text(role)).first?["id"]?.text
    }

    func mailboxExists(_ id: String) throws -> Bool {
        try !db.execute("SELECT 1 FROM mailboxes WHERE id = ? AND destroyed = 0", .text(id)).isEmpty
    }

    func mailboxJSON(_ mailbox: MailboxRow) throws -> [String: JSON] {
        let counts = try db.execute(
            """
            SELECT COUNT(*) AS total,
                   SUM(CASE WHEN NOT EXISTS (SELECT 1 FROM email_keywords k WHERE k.email_id = m.email_id AND k.keyword = '$seen') THEN 1 ELSE 0 END) AS unread,
                   COUNT(DISTINCT e.thread_id) AS threads
            FROM email_mailboxes m JOIN emails e ON e.id = m.email_id
            WHERE m.mailbox_id = ?
            """,
            .text(mailbox.id)
        ).first ?? [:]
        let unreadThreads = try db.execute(
            """
            SELECT COUNT(DISTINCT e.thread_id) AS n FROM email_mailboxes m JOIN emails e ON e.id = m.email_id
            WHERE m.mailbox_id = ? AND NOT EXISTS (SELECT 1 FROM email_keywords k WHERE k.email_id = e.id AND k.keyword = '$seen')
            """,
            .text(mailbox.id)
        ).first?["n"]?.int ?? 0
        return [
            "id": .string(mailbox.id),
            "name": .string(mailbox.name),
            "parentId": JSON(mailbox.parentID),
            "role": JSON(mailbox.role),
            "sortOrder": .int(mailbox.sortOrder),
            "totalEmails": .int(counts["total"]?.int ?? 0),
            "unreadEmails": .int(counts["unread"]?.int ?? 0),
            "totalThreads": .int(counts["threads"]?.int ?? 0),
            "unreadThreads": .int(unreadThreads),
            "myRights": [
                "mayReadItems": true, "mayAddItems": true, "mayRemoveItems": true, "maySetSeen": true,
                "maySetKeywords": true, "mayCreateChild": true, "mayRename": true,
                "mayDelete": .bool(mailbox.role != "inbox"), "maySubmit": true,
            ],
            "isSubscribed": .bool(mailbox.subscribed),
        ]
    }

    func mailboxGet(_ arguments: [String: JSON]) throws -> JSON {
        let ids = try requestedIDs(arguments)
        let rows = try mailboxRows()
        var list: [JSON] = []
        var notFound: [String] = []
        let properties = properties(arguments)
        if let ids {
            for id in ids {
                if let row = rows.first(where: { $0.id == id }) {
                    list.append(project(try mailboxJSON(row), properties))
                } else {
                    notFound.append(id)
                }
            }
        } else {
            list = try rows.map { project(try mailboxJSON($0), properties) }
        }
        return ["accountId": .string(accountID), "state": .string(state), "list": .array(list), "notFound": JSON(notFound)]
    }

    func mailboxQuery(_ arguments: [String: JSON]) throws -> JSON {
        let ids = try mailboxQueryIDs(arguments).map(\.id)
        return try queryResponse(ids, arguments: arguments, canCalculate: true)
    }

    /// The Mailbox/query result as ordered rows, before position/limit paging.
    func mailboxQueryIDs(_ arguments: [String: JSON]) throws -> [MailboxRow] {
        var rows = try mailboxRows()
        if let filter = arguments["filter"], !filter.isNull {
            rows = try rows.filter { try mailboxMatches($0, filter) }
        }
        if let sort = arguments["sort"]?.array, !sort.isEmpty {
            for comparator in sort.reversed() {
                let ascending = comparator["isAscending"]?.bool ?? true
                switch comparator["property"]?.string {
                case "sortOrder": rows = rows.stableSorted { ascending ? $0.sortOrder < $1.sortOrder : $0.sortOrder > $1.sortOrder }
                case "name": rows = rows.stableSorted { ascending ? $0.name < $1.name : $0.name > $1.name }
                default: throw MethodError.unsupportedSort
                }
            }
        }
        if arguments["sortAsTree"]?.bool == true {
            var ordered: [MailboxRow] = []
            func visit(_ parent: String?) {
                for row in rows where row.parentID == parent {
                    ordered.append(row)
                    visit(row.id)
                }
            }
            visit(nil)
            // Keep any whose parent was filtered out.
            ordered += rows.filter { row in !ordered.contains { $0.id == row.id } }
            rows = ordered
        }
        return rows
    }

    func mailboxMatches(_ row: MailboxRow, _ filter: JSON) throws -> Bool {
        if let op = filter["operator"]?.string, let conditions = filter["conditions"]?.array {
            let results = try conditions.map { try mailboxMatches(row, $0) }
            switch op {
            case "AND": return results.allSatisfy { $0 }
            case "OR": return results.contains(true)
            case "NOT": return !results.contains(true)
            default: throw MethodError.unsupportedFilter
            }
        }
        guard let object = filter.object else { throw MethodError.unsupportedFilter }
        for (key, value) in object {
            switch key {
            case "parentId": if row.parentID != value.string { return false }
            case "name": if !row.name.asciiLowercased.contains((value.string ?? "").asciiLowercased) { return false }
            case "role": if row.role != value.string { return false }
            case "hasAnyRole": if (row.role != nil) != (value.bool ?? false) { return false }
            case "isSubscribed": if row.subscribed != (value.bool ?? false) { return false }
            default: throw MethodError.unsupportedFilter
            }
        }
        return true
    }

    /// The common `/query` response: position, anchor and limit over `ids`.
    /// `canCalculate` is true when `/queryChanges` can answer changes for
    /// this query (see QueryChanges.swift).
    func queryResponse(_ ids: [String], arguments: [String: JSON], collapse: Bool = false, canCalculate: Bool = false) throws -> JSON {
        var position = Int(arguments["position"]?.int ?? 0)
        if let anchor = arguments["anchor"]?.string {
            guard let index = ids.firstIndex(of: anchor) else { throw MethodError.anchorNotFound }
            position = index + Int(arguments["anchorOffset"]?.int ?? 0)
            if position < 0 { position = 0 }
        } else if position < 0 {
            position = max(0, ids.count + position)
        }
        var slice: [String] = []
        if position < ids.count {
            var end = ids.count
            if let limit = arguments["limit"]?.int {
                guard limit >= 0 else { throw MethodError.invalidArguments("limit must not be negative") }
                end = min(ids.count, position + Int(limit))
            }
            slice = Array(ids[position..<end])
        }
        var response: [String: JSON] = [
            "accountId": .string(accountID),
            "queryState": .string(state),
            "canCalculateChanges": .bool(canCalculate),
            "position": .int(Int64(position)),
            "ids": JSON(slice),
        ]
        if collapse { response["collapseThreads"] = true }
        // Counting is free here, so total is always included.
        response["total"] = .int(Int64(ids.count))
        if arguments["limit"] != nil { response["limit"] = .int(Int64(slice.count)) }
        return .object(response)
    }

    func mailboxSet(_ arguments: [String: JSON], context: RequestContext) throws -> JSON {
        try checkState(arguments)
        let oldState = state
        var created: [String: JSON] = [:], updated: [String: JSON] = [:], destroyed: [String] = []
        var notCreated: [String: JSON] = [:], notUpdated: [String: JSON] = [:], notDestroyed: [String: JSON] = [:]
        var modseq: Int64?
        func nextModseq() throws -> Int64 {
            if let modseq { return modseq }
            let value = try bump()
            modseq = value
            return value
        }

        // Creates may reference each other's creation ids as parentId, so
        // create parents first: repeat until no pending create can proceed.
        var pending = (arguments["create"]?.object ?? [:]).sorted { $0.key < $1.key }
        while !pending.isEmpty {
            var deferred: [(key: String, value: JSON)] = []
            for (creationID, object) in pending {
                if let parent = object["parentId"]?.string, parent.hasPrefix("#"), context.resolve(parent) == nil,
                   pending.contains(where: { "#" + $0.key == parent }) {
                    deferred.append((creationID, object))
                    continue
                }
                do {
                    let id = try createMailbox(object, context: context, modseq: try nextModseq())
                    context.createdIDs[creationID] = id
                    created[creationID] = [
                        "id": .string(id), "totalEmails": 0, "unreadEmails": 0, "totalThreads": 0, "unreadThreads": 0,
                        "myRights": try mailboxJSON(MailboxRow(try db.execute("SELECT * FROM mailboxes WHERE id = ?", .text(id))[0]))["myRights"]!,
                    ]
                } catch let error as SetError {
                    notCreated[creationID] = error.json
                }
            }
            if deferred.count == pending.count {
                // A cycle of references: none can be created.
                for (creationID, _) in deferred {
                    notCreated[creationID] = SetError.invalidProperties(["parentId"], "Unresolvable parent").json
                }
                break
            }
            pending = deferred
        }
        for (rawID, patch) in arguments["update"]?.object ?? [:] {
            guard let id = context.resolve(rawID) else {
                notUpdated[rawID] = SetError.notFound.json
                continue
            }
            do {
                try updateMailbox(id, patch, context: context, modseq: try nextModseq())
                updated[id] = .null
            } catch let error as SetError {
                notUpdated[id] = error.json
            }
        }
        let removeEmails = arguments["onDestroyRemoveEmails"]?.bool ?? false
        for rawID in arguments["destroy"]?.strings ?? [] {
            guard let id = context.resolve(rawID) else {
                notDestroyed[rawID] = SetError.notFound.json
                continue
            }
            do {
                try destroyMailbox(id, removeEmails: removeEmails, modseq: try nextModseq())
                destroyed.append(id)
            } catch let error as SetError {
                notDestroyed[id] = error.json
            }
        }
        return setResponse(oldState: oldState, created: created, updated: updated, destroyed: destroyed,
                           notCreated: notCreated, notUpdated: notUpdated, notDestroyed: notDestroyed)
    }

    func setResponse(
        oldState: String, created: [String: JSON], updated: [String: JSON], destroyed: [String],
        notCreated: [String: JSON], notUpdated: [String: JSON], notDestroyed: [String: JSON]
    ) -> JSON {
        [
            "accountId": .string(accountID),
            "oldState": .string(oldState),
            "newState": .string(state),
            "created": created.isEmpty ? .null : .object(created),
            "updated": updated.isEmpty ? .null : .object(updated),
            "destroyed": destroyed.isEmpty ? .null : JSON(destroyed),
            "notCreated": notCreated.isEmpty ? .null : .object(notCreated),
            "notUpdated": notUpdated.isEmpty ? .null : .object(notUpdated),
            "notDestroyed": notDestroyed.isEmpty ? .null : .object(notDestroyed),
        ]
    }

    private func validateMailbox(name: String, parentID: String?, role: String?, excluding id: String?) throws {
        guard !name.trimmed.isEmpty, name.utf8.count <= 255 else {
            throw SetError.invalidProperties(["name"], "The name must be 1-255 octets")
        }
        if let parentID {
            guard try mailboxExists(parentID) else { throw SetError.invalidProperties(["parentId"], "No such parent") }
            // No cycles: walk up from the parent.
            var cursor: String? = parentID
            var depth = 0
            while let current = cursor {
                if current == id { throw SetError.invalidProperties(["parentId"], "A mailbox cannot be its own ancestor") }
                cursor = try db.execute("SELECT parent_id FROM mailboxes WHERE id = ?", .text(current)).first?["parent_id"]?.text
                depth += 1
                if depth > 10 { throw SetError.invalidProperties(["parentId"], "Mailboxes nest at most 10 deep") }
            }
        }
        let siblings = try db.execute(
            "SELECT id FROM mailboxes WHERE destroyed = 0 AND lower(name) = lower(?) AND parent_id IS ? AND id IS NOT ?",
            .text(name), SQLValue(parentID), SQLValue(id)
        )
        if !siblings.isEmpty { throw SetError("alreadyExists", "A sibling mailbox already has that name") }
        if let role {
            guard Self.mailboxRoles.contains(role) else { throw SetError.invalidProperties(["role"], "Unknown role") }
            let holders = try db.execute("SELECT id FROM mailboxes WHERE destroyed = 0 AND role = ? AND id IS NOT ?", .text(role), SQLValue(id))
            if !holders.isEmpty { throw SetError.invalidProperties(["role"], "Another mailbox has that role") }
        }
    }

    private func createMailbox(_ object: JSON, context: RequestContext, modseq: Int64) throws -> String {
        guard let object = object.object else { throw SetError.invalidProperties([], "Not an object") }
        let allowed: Set<String> = ["name", "parentId", "role", "sortOrder", "isSubscribed"]
        let unknown = object.keys.filter { !allowed.contains($0) && !["totalEmails", "unreadEmails", "totalThreads", "unreadThreads", "myRights", "id"].contains($0) }
        if !unknown.isEmpty { throw SetError.invalidProperties(unknown) }
        guard let name = object["name"]?.string else { throw SetError.invalidProperties(["name"], "name is required") }
        var parentID: String?
        if let parent = object["parentId"], !parent.isNull {
            guard let raw = parent.string, let resolved = context.resolve(raw) else { throw SetError.invalidProperties(["parentId"]) }
            parentID = resolved
        }
        let role = object["role"]?.string?.asciiLowercased
        try validateMailbox(name: name, parentID: parentID, role: role, excluding: nil)
        let id = newID("m")
        try db.execute(
            "INSERT INTO mailboxes (id, name, parent_id, role, sort_order, subscribed, created, updated) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            .text(id), .text(name), SQLValue(parentID), SQLValue(role), .int(object["sortOrder"]?.int ?? 0),
            SQLValue(object["isSubscribed"]?.bool ?? true), .int(modseq), .int(modseq)
        )
        try journal(type: "mailbox", id: id, kind: "created", snapshot: nil, modseq: modseq)
        return id
    }

    private func updateMailbox(_ id: String, _ patch: JSON, context: RequestContext, modseq: Int64) throws {
        guard let rowData = try db.execute("SELECT * FROM mailboxes WHERE id = ? AND destroyed = 0", .text(id)).first else {
            throw SetError.notFound
        }
        guard let patch = patch.object else { throw SetError.invalidProperties([]) }
        var row = MailboxRow(rowData)
        for (key, value) in patch {
            switch key {
            case "name":
                guard let name = value.string else { throw SetError.invalidProperties(["name"]) }
                row.name = name
            case "parentId":
                if value.isNull { row.parentID = nil } else {
                    guard let raw = value.string, let resolved = context.resolve(raw) else { throw SetError.invalidProperties(["parentId"]) }
                    row.parentID = resolved
                }
            case "role":
                row.role = value.string?.asciiLowercased
            case "sortOrder":
                guard let order = value.int else { throw SetError.invalidProperties(["sortOrder"]) }
                row.sortOrder = order
            case "isSubscribed":
                row.subscribed = value.bool ?? true
            default:
                throw SetError.invalidProperties([key], "\(key) cannot be changed")
            }
        }
        try validateMailbox(name: row.name, parentID: row.parentID, role: row.role, excluding: id)
        try journal(type: "mailbox", id: id, kind: "updated", snapshot: mailboxChangeSnapshot(row: rowData), modseq: modseq)
        try db.execute(
            "UPDATE mailboxes SET name = ?, parent_id = ?, role = ?, sort_order = ?, subscribed = ?, updated = ? WHERE id = ?",
            .text(row.name), SQLValue(row.parentID), SQLValue(row.role), .int(row.sortOrder), SQLValue(row.subscribed), .int(modseq), .text(id)
        )
    }

    private func destroyMailbox(_ id: String, removeEmails: Bool, modseq: Int64) throws {
        guard try mailboxExists(id) else { throw SetError.notFound }
        if try !db.execute("SELECT 1 FROM mailboxes WHERE parent_id = ? AND destroyed = 0", .text(id)).isEmpty {
            throw SetError("mailboxHasChild")
        }
        let emails = try db.execute("SELECT email_id FROM email_mailboxes WHERE mailbox_id = ?", .text(id)).compactMap { $0["email_id"]?.text }
        if !emails.isEmpty && !removeEmails { throw SetError("mailboxHasEmail") }
        let row = try db.execute("SELECT * FROM mailboxes WHERE id = ?", .text(id)).first ?? [:]
        try journal(type: "mailbox", id: id, kind: "destroyed", snapshot: mailboxChangeSnapshot(row: row), modseq: modseq)
        try db.execute("DELETE FROM email_mailboxes WHERE mailbox_id = ?", .text(id))
        for emailID in emails {
            // An email in no other mailbox is destroyed with it.
            if try db.execute("SELECT 1 FROM email_mailboxes WHERE email_id = ?", .text(emailID)).isEmpty {
                try destroyEmailRow(emailID, modseq: modseq)
            } else {
                try db.execute("UPDATE emails SET updated = ? WHERE id = ?", .int(modseq), .text(emailID))
            }
        }
        try db.execute("UPDATE mailboxes SET destroyed = 1, role = NULL, updated = ? WHERE id = ?", .int(modseq), .text(id))
    }

    /// Marks mailboxes changed, as their counts are part of their state.
    func touchMailboxes(_ ids: some Collection<String>, modseq: Int64) throws {
        guard !ids.isEmpty else { return }
        try db.execute("UPDATE mailboxes SET updated = ? WHERE id IN \(placeholders(ids.count))", [.int(modseq)] + ids.map(SQLValue.text))
    }

    // MARK: Thread

    func threadGet(_ arguments: [String: JSON]) throws -> JSON {
        guard let ids = try requestedIDs(arguments) else {
            throw MethodError.invalidArguments("Thread/get requires ids")
        }
        var list: [JSON] = []
        var notFound: [String] = []
        for id in ids {
            let emails = try db.execute(
                "SELECT id FROM emails WHERE thread_id = ? AND destroyed = 0 ORDER BY received_at, id", .text(id)
            ).compactMap { $0["id"]?.text }
            if emails.isEmpty { notFound.append(id) } else { list.append(["id": .string(id), "emailIds": JSON(emails)]) }
        }
        return ["accountId": .string(accountID), "state": .string(state), "list": .array(list), "notFound": JSON(notFound)]
    }
}

extension Array {
    func stableSorted(by areInIncreasingOrder: (Element, Element) -> Bool) -> [Element] {
        enumerated().sorted { a, b in
            if areInIncreasingOrder(a.element, b.element) { return true }
            if areInIncreasingOrder(b.element, a.element) { return false }
            return a.offset < b.offset
        }.map(\.element)
    }
}
