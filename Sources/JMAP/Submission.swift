import MailCore

/// Identity, EmailSubmission (RFC 8621 §6, §7) and VacationResponse (§8).
extension MailAccount {
    // MARK: Identity

    /// Whether the account may send as `address`.
    public func maySend(as address: String) -> Bool {
        let lower = address.asciiLowercased
        let domain = EmailAddress(address: lower).domain
        return senderAddresses.contains { $0 == lower || $0 == "*@\(domain)" }
    }

    func identityJSON(_ row: SQLRow) -> [String: JSON] {
        [
            "id": JSON(row["id"]?.text),
            "name": .string(row["name"]?.text ?? ""),
            "email": .string(row["email"]?.text ?? ""),
            "replyTo": row["reply_to"]?.json ?? .null,
            "bcc": row["bcc"]?.json ?? .null,
            "textSignature": .string(row["text_signature"]?.text ?? ""),
            "htmlSignature": .string(row["html_signature"]?.text ?? ""),
            "mayDelete": .bool(row["may_delete"]?.bool ?? true),
        ]
    }

    func identityGet(_ arguments: [String: JSON]) throws -> JSON {
        let rows = try db.execute("SELECT * FROM identities WHERE destroyed = 0 ORDER BY created, id")
        return genericGet(arguments, rows: rows, render: identityJSON)
    }

    /// A `/get` response over already-fetched rows.
    func genericGet(_ arguments: [String: JSON], rows: [SQLRow], render: (SQLRow) -> [String: JSON]) -> JSON {
        let properties = properties(arguments)
        var list: [JSON] = []
        var notFound: [String] = []
        if let ids = arguments["ids"]?.strings, arguments["ids"]?.isNull == false {
            for id in ids {
                if let row = rows.first(where: { $0["id"]?.text == id }) {
                    list.append(project(render(row), properties))
                } else {
                    notFound.append(id)
                }
            }
        } else {
            list = rows.map { project(render($0), properties) }
        }
        return ["accountId": .string(accountID), "state": .string(state), "list": .array(list), "notFound": JSON(notFound)]
    }

    func identitySet(_ arguments: [String: JSON], context: RequestContext) throws -> JSON {
        try checkState(arguments)
        let oldState = state
        var created: [String: JSON] = [:], updated: [String: JSON] = [:], destroyed: [String] = []
        var notCreated: [String: JSON] = [:], notUpdated: [String: JSON] = [:], notDestroyed: [String: JSON] = [:]
        let modseq = try bump()

        func addressList(_ value: JSON?, _ key: String) throws -> SQLValue {
            guard let value, !value.isNull else { return .null }
            guard let list = value.array, list.allSatisfy({ EmailAddress(json: $0) != nil }) else {
                throw SetError.invalidProperties([key])
            }
            return value.sql
        }

        for (creationID, object) in arguments["create"]?.object ?? [:] {
            do {
                guard let email = object["email"]?.string?.asciiLowercased else {
                    throw SetError.invalidProperties(["email"], "email is required")
                }
                guard maySend(as: email) else { throw SetError("forbiddenFrom", "This account cannot send as \(email)") }
                let id = newID("i")
                try db.execute(
                    """
                    INSERT INTO identities (id, name, email, reply_to, bcc, text_signature, html_signature, may_delete, created, updated)
                    VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, ?)
                    """,
                    .text(id), .text(object["name"]?.string ?? ""), .text(email),
                    try addressList(object["replyTo"], "replyTo"), try addressList(object["bcc"], "bcc"),
                    .text(object["textSignature"]?.string ?? ""), .text(object["htmlSignature"]?.string ?? ""),
                    .int(modseq), .int(modseq)
                )
                context.createdIDs[creationID] = id
                created[creationID] = ["id": .string(id), "mayDelete": true]
            } catch let error as SetError {
                notCreated[creationID] = error.json
            }
        }
        for (rawID, patch) in arguments["update"]?.object ?? [:] {
            guard let id = context.resolve(rawID),
                  try !db.execute("SELECT 1 FROM identities WHERE id = ? AND destroyed = 0", .text(id)).isEmpty else {
                notUpdated[rawID] = SetError.notFound.json
                continue
            }
            do {
                for (key, value) in patch.object ?? [:] {
                    let column: String
                    var sqlValue: SQLValue
                    switch key {
                    case "name": column = "name"; sqlValue = .text(value.string ?? "")
                    case "textSignature": column = "text_signature"; sqlValue = .text(value.string ?? "")
                    case "htmlSignature": column = "html_signature"; sqlValue = .text(value.string ?? "")
                    case "replyTo": column = "reply_to"; sqlValue = try addressList(value, key)
                    case "bcc": column = "bcc"; sqlValue = try addressList(value, key)
                    default: throw SetError.invalidProperties([key], "\(key) cannot be changed")
                    }
                    try db.execute("UPDATE identities SET \(column) = ?, updated = ? WHERE id = ?", sqlValue, .int(modseq), .text(id))
                }
                updated[id] = .null
            } catch let error as SetError {
                notUpdated[id] = error.json
            }
        }
        for rawID in arguments["destroy"]?.strings ?? [] {
            guard let id = context.resolve(rawID),
                  let row = try db.execute("SELECT may_delete FROM identities WHERE id = ? AND destroyed = 0", .text(id)).first else {
                notDestroyed[rawID] = SetError.notFound.json
                continue
            }
            if row["may_delete"]?.bool == false {
                notDestroyed[id] = SetError.forbidden.json
                continue
            }
            try db.execute("UPDATE identities SET destroyed = 1, updated = ? WHERE id = ?", .int(modseq), .text(id))
            destroyed.append(id)
        }
        return setResponse(oldState: oldState, created: created, updated: updated, destroyed: destroyed,
                           notCreated: notCreated, notUpdated: notUpdated, notDestroyed: notDestroyed)
    }

    // MARK: EmailSubmission

    func submissionJSON(_ row: SQLRow) -> [String: JSON] {
        [
            "id": JSON(row["id"]?.text),
            "identityId": JSON(row["identity_id"]?.text),
            "emailId": JSON(row["email_id"]?.text),
            "threadId": JSON(row["thread_id"]?.text),
            "envelope": row["envelope"]?.json ?? .null,
            "sendAt": .string(MailDate.utc(row["send_at"]?.int ?? 0)),
            "undoStatus": .string(row["undo_status"]?.text ?? "final"),
            "deliveryStatus": row["delivery_status"]?.json ?? .null,
            "dsnBlobIds": [],
            "mdnBlobIds": [],
        ]
    }

    func submissionGet(_ arguments: [String: JSON]) throws -> JSON {
        let rows = try db.execute("SELECT * FROM submissions WHERE destroyed = 0 ORDER BY send_at DESC")
        return genericGet(arguments, rows: rows, render: submissionJSON)
    }

    func submissionQuery(_ arguments: [String: JSON]) throws -> JSON {
        let rows = try submissionQueryRows(arguments)
        return try queryResponse(rows.compactMap { $0["id"]?.text }, arguments: arguments, canCalculate: true)
    }

    /// The EmailSubmission/query result as rows, before position/limit paging.
    func submissionQueryRows(_ arguments: [String: JSON]) throws -> [SQLRow] {
        var rows = try db.execute("SELECT * FROM submissions WHERE destroyed = 0 ORDER BY send_at DESC, id")
        if let filter = arguments["filter"]?.object {
            rows = rows.filter { submissionMatches($0, filter) }
        }
        if let sort = arguments["sort"]?.array?.first, let property = sort["property"]?.string {
            let ascending = sort["isAscending"]?.bool ?? true
            let column = ["emailId": "email_id", "threadId": "thread_id", "sentAt": "send_at"][property]
            guard let column else { throw MethodError.unsupportedSort }
            rows = rows.stableSorted { a, b in
                let x = a[column]?.text ?? "", y = b[column]?.text ?? ""
                if column == "send_at" { return ascending ? (a[column]?.int ?? 0) < (b[column]?.int ?? 0) : (a[column]?.int ?? 0) > (b[column]?.int ?? 0) }
                return ascending ? x < y : x > y
            }
        }
        return rows
    }

    /// Whether a submission row matches a FilterCondition object. Used by
    /// both /query and /queryChanges (on reconstructed rows).
    func submissionMatches(_ row: SQLRow, _ filter: [String: JSON]) -> Bool {
        for (key, value) in filter {
            switch key {
            case "identityIds": if !(value.strings ?? []).contains(row["identity_id"]?.text ?? "") { return false }
            case "emailIds": if !(value.strings ?? []).contains(row["email_id"]?.text ?? "") { return false }
            case "threadIds": if !(value.strings ?? []).contains(row["thread_id"]?.text ?? "") { return false }
            case "undoStatus": if value.string != row["undo_status"]?.text { return false }
            case "before": if let date = value.string.flatMap(MailDate.parseRFC3339), (row["send_at"]?.int ?? 0) >= date { return false }
            case "after": if let date = value.string.flatMap(MailDate.parseRFC3339), (row["send_at"]?.int ?? 0) < date { return false }
            default: return false
            }
        }
        return true
    }

    func submissionSet(_ arguments: [String: JSON], context: RequestContext) async throws -> [(String, JSON)] {
        try checkState(arguments)
        let oldState = state
        var created: [String: JSON] = [:], destroyed: [String] = []
        var notCreated: [String: JSON] = [:], notUpdated: [String: JSON] = [:], notDestroyed: [String: JSON] = [:]
        var succeeded: [String: String] = [:] // creation id → submission id

        for (creationID, object) in (arguments["create"]?.object ?? [:]).sorted(by: { $0.key < $1.key }) {
            do {
                let id = try await submit(object, context: context)
                context.createdIDs[creationID] = id
                succeeded[creationID] = id
                created[creationID] = ["id": .string(id), "undoStatus": "final"]
            } catch let error as SetError {
                notCreated[creationID] = error.json
            }
        }
        // Sent mail cannot be recalled: every submission is final at once.
        for (rawID, _) in arguments["update"]?.object ?? [:] {
            notUpdated[rawID] = SetError("cannotUnsend", "Submissions are sent immediately").json
        }
        if let ids = arguments["destroy"]?.strings, !ids.isEmpty {
            let modseq = try bump()
            for rawID in ids {
                guard let id = context.resolve(rawID),
                      let row = try db.execute("SELECT * FROM submissions WHERE id = ? AND destroyed = 0", .text(id)).first else {
                    notDestroyed[rawID] = SetError.notFound.json
                    continue
                }
                try journal(type: "submission", id: id, kind: "destroyed", snapshot: submissionChangeSnapshot(row: row), modseq: modseq)
                try db.execute("UPDATE submissions SET destroyed = 1, updated = ? WHERE id = ?", .int(modseq), .text(id))
                destroyed.append(id)
            }
        }

        var responses: [(String, JSON)] = [("EmailSubmission/set", setResponse(
            oldState: oldState, created: created, updated: [:], destroyed: destroyed,
            notCreated: notCreated, notUpdated: notUpdated, notDestroyed: notDestroyed
        ))]

        // onSuccessUpdateEmail / onSuccessDestroyEmail: an implicit Email/set.
        var emailUpdates: [String: JSON] = [:]
        var emailDestroys: [String] = []
        for (key, patch) in arguments["onSuccessUpdateEmail"]?.object ?? [:] {
            if let emailID = submissionEmail(key, succeeded: succeeded) { emailUpdates[emailID] = patch }
        }
        for key in arguments["onSuccessDestroyEmail"]?.strings ?? [] {
            if let emailID = submissionEmail(key, succeeded: succeeded) { emailDestroys.append(emailID) }
        }
        if !emailUpdates.isEmpty || !emailDestroys.isEmpty {
            var emailArguments: [String: JSON] = ["accountId": .string(accountID)]
            if !emailUpdates.isEmpty { emailArguments["update"] = .object(emailUpdates) }
            if !emailDestroys.isEmpty { emailArguments["destroy"] = JSON(emailDestroys) }
            responses.append(("Email/set", try await emailSet(emailArguments, context: context)))
        }
        return responses
    }

    /// The email of the submission `key` names (`#creationId` or an id) if it succeeded.
    private func submissionEmail(_ key: String, succeeded: [String: String]) -> String? {
        let submissionID: String?
        if key.hasPrefix("#") { submissionID = succeeded[String(key.dropFirst())] } else {
            submissionID = succeeded.values.contains(key) ? key : nil
        }
        guard let submissionID else { return nil }
        return (try? db.execute("SELECT email_id FROM submissions WHERE id = ?", .text(submissionID)))?.first?["email_id"]?.text
    }

    /// Validates and sends one EmailSubmission create; returns its id.
    private func submit(_ object: JSON, context: RequestContext) async throws -> String {
        guard let transport else { throw SetError("forbiddenToSend", "Sending is not configured on this server") }
        guard let identityID = object["identityId"]?.string.flatMap(context.resolve),
              let identity = try db.execute("SELECT * FROM identities WHERE id = ? AND destroyed = 0", .text(identityID)).first else {
            throw SetError.invalidProperties(["identityId"], "No such identity")
        }
        guard let emailID = object["emailId"]?.string.flatMap(context.resolve),
              let email = try db.execute("SELECT * FROM emails WHERE id = ? AND destroyed = 0", .text(emailID)).first,
              let blobID = email["blob_id"]?.text else {
            throw SetError("invalidEmail", "No such email", properties: ["emailId"])
        }
        guard let raw = try await blobs.get(blobKey(blobID)) else {
            throw SetError("invalidEmail", "The email's source is missing")
        }
        let identityEmail = identity["email"]?.text ?? address
        let fromAddresses = (email["from_addr"]?.json.array ?? []).compactMap(EmailAddress.init(json:))
        guard !fromAddresses.isEmpty else { throw SetError("invalidEmail", "The email has no From address", properties: ["from"]) }
        for from in fromAddresses where !maySend(as: from.address) {
            throw SetError("forbiddenFrom", "This account cannot send as \(from.address)")
        }

        var mailFrom = identityEmail
        var recipients: [String]
        if let envelope = object["envelope"], !envelope.isNull {
            guard let from = envelope["mailFrom"]?["email"]?.string,
                  let rcpt = envelope["rcptTo"]?.array?.compactMap({ $0["email"]?.string }) else {
                throw SetError.invalidProperties(["envelope"])
            }
            guard maySend(as: from) else { throw SetError("forbiddenMailFrom", "This account cannot send as \(from)") }
            mailFrom = from
            recipients = rcpt
        } else {
            recipients = []
            for column in ["to_addr", "cc_addr", "bcc_addr"] {
                for address in (email[column]?.json.array ?? []).compactMap(EmailAddress.init(json:)) {
                    recipients.append(address.address)
                }
            }
        }
        var seen = Set<String>()
        recipients = recipients.filter { seen.insert($0.asciiLowercased).inserted }
        guard !recipients.isEmpty else { throw SetError("noRecipients", "The email has no recipients") }
        guard recipients.count <= 100 else { throw SetError("tooManyRecipients", "At most 100 recipients", properties: ["envelope"]) }
        let invalid = recipients.filter { !EmailAddress.isValid($0) }
        guard invalid.isEmpty else {
            throw SetError("invalidRecipients", "Invalid recipient addresses", properties: ["envelope"])
        }

        let outgoing = Self.removingHeader("bcc", from: raw)
        do {
            try await transport.send(from: mailFrom, recipients: recipients, raw: outgoing)
        } catch {
            throw SetError("forbiddenToSend", "The message could not be sent: \(error)")
        }

        let modseq = try bump()
        let id = newID("S")
        var status: [String: JSON] = [:]
        for recipient in recipients {
            status[recipient] = ["smtpReply": "250 2.0.0 Accepted", "delivered": "unknown", "displayed": "unknown"]
        }
        let envelope: JSON = [
            "mailFrom": ["email": .string(mailFrom), "parameters": .null],
            "rcptTo": .array(recipients.map { ["email": .string($0), "parameters": .null] }),
        ]
        try db.execute(
            """
            INSERT INTO submissions (id, identity_id, email_id, thread_id, envelope, send_at, undo_status, delivery_status, created, updated)
            VALUES (?, ?, ?, ?, ?, ?, 'final', ?, ?, ?)
            """,
            .text(id), .text(identityID), .text(emailID), SQLValue(email["thread_id"]?.text), envelope.sql,
            .int(environment.now()), JSON.object(status).sql, .int(modseq), .int(modseq)
        )
        try journal(type: "submission", id: id, kind: "created", snapshot: nil, modseq: modseq)
        return id
    }

    /// `raw` without any `name` header fields (folded lines included).
    static func removingHeader(_ name: String, from raw: [UInt8]) -> [UInt8] {
        let (_, bodyStart) = HeaderFields.parse(raw[...])
        let lower = name.asciiLowercased
        var output: [UInt8] = []
        var skipping = false
        var index = 0
        while index < bodyStart {
            var end = index
            while end < bodyStart, raw[end] != 0x0A { end += 1 }
            let line = raw[index..<min(end + 1, bodyStart)]
            if line.first == 0x20 || line.first == 0x09 {
                if !skipping { output.append(contentsOf: line) }
            } else {
                let fieldName = String(decoding: line.prefix { $0 != UInt8(ascii: ":") }, as: UTF8.self).trimmed.asciiLowercased
                skipping = fieldName == lower
                if !skipping { output.append(contentsOf: line) }
            }
            index = end + 1
        }
        output.append(contentsOf: raw[bodyStart...])
        return output
    }

    // MARK: VacationResponse

    func vacationJSON() throws -> [String: JSON] {
        let row = try db.execute("SELECT * FROM vacation WHERE id = 'singleton'").first ?? [:]
        return [
            "id": "singleton",
            "isEnabled": .bool(row["is_enabled"]?.bool ?? false),
            "fromDate": row["from_date"]?.int.map { .string(MailDate.utc($0)) } ?? .null,
            "toDate": row["to_date"]?.int.map { .string(MailDate.utc($0)) } ?? .null,
            "subject": JSON(row["subject"]?.text),
            "textBody": JSON(row["text_body"]?.text),
            "htmlBody": JSON(row["html_body"]?.text),
        ]
    }

    func vacationGet(_ arguments: [String: JSON]) throws -> JSON {
        let object = try vacationJSON()
        var list: [JSON] = []
        var notFound: [String] = []
        if let ids = arguments["ids"]?.strings, arguments["ids"]?.isNull == false {
            for id in ids { if id == "singleton" { list.append(project(object, properties(arguments))) } else { notFound.append(id) } }
        } else {
            list = [project(object, properties(arguments))]
        }
        return ["accountId": .string(accountID), "state": .string(state), "list": .array(list), "notFound": JSON(notFound)]
    }

    func vacationSet(_ arguments: [String: JSON]) throws -> JSON {
        try checkState(arguments)
        let oldState = state
        var notCreated: [String: JSON] = [:], notUpdated: [String: JSON] = [:], notDestroyed: [String: JSON] = [:]
        var updated: [String: JSON] = [:]
        for (creationID, _) in arguments["create"]?.object ?? [:] { notCreated[creationID] = SetError("singleton").json }
        for id in arguments["destroy"]?.strings ?? [] { notDestroyed[id] = SetError("singleton").json }
        for (id, patch) in arguments["update"]?.object ?? [:] {
            guard id == "singleton" else { notUpdated[id] = SetError.notFound.json; continue }
            var current = try vacationJSON()
            for (key, value) in patch.object ?? [:] {
                guard ["isEnabled", "fromDate", "toDate", "subject", "textBody", "htmlBody"].contains(key) else {
                    notUpdated[id] = SetError.invalidProperties([key]).json
                    continue
                }
                current[key] = value
            }
            if notUpdated[id] != nil { continue }
            _ = try bump()
            try db.execute(
                """
                INSERT OR REPLACE INTO vacation (id, is_enabled, from_date, to_date, subject, text_body, html_body)
                VALUES ('singleton', ?, ?, ?, ?, ?, ?)
                """,
                SQLValue(current["isEnabled"]?.bool ?? false),
                current["fromDate"]?.string.flatMap(MailDate.parseRFC3339).map(SQLValue.int) ?? .null,
                current["toDate"]?.string.flatMap(MailDate.parseRFC3339).map(SQLValue.int) ?? .null,
                SQLValue(current["subject"]?.string), SQLValue(current["textBody"]?.string), SQLValue(current["htmlBody"]?.string)
            )
            try db.execute("DELETE FROM vacation_sent")
            updated[id] = .null
        }
        return setResponse(oldState: oldState, created: [:], updated: updated, destroyed: [],
                           notCreated: notCreated, notUpdated: notUpdated, notDestroyed: notDestroyed)
    }

    /// Sends the vacation response to the sender of `message`, at most once
    /// a week per sender, and never to automated or list mail (RFC 3834).
    func sendVacationResponse(to message: ParsedEmail) async {
        guard let transport,
              let row = try? db.execute("SELECT * FROM vacation WHERE id = 'singleton' AND is_enabled = 1").first else { return }
        let now = environment.now()
        if let from = row["from_date"]?.int, now < from { return }
        if let to = row["to_date"]?.int, now >= to { return }

        let headers = message.root.headers
        if let auto = headers["auto-submitted"]?.trimmed.asciiLowercased, auto != "no" { return }
        if headers["list-id"] != nil || headers["list-unsubscribe"] != nil { return }
        if let precedence = headers["precedence"]?.trimmed.asciiLowercased, ["bulk", "list", "junk"].contains(precedence) { return }
        guard let sender = (message.replyTo.first ?? message.from.first)?.address.asciiLowercased else { return }
        let local = EmailAddress(address: sender).localPart
        if ["mailer-daemon", "postmaster", "noreply", "no-reply", "donotreply"].contains(where: { local.hasPrefix($0) }) { return }
        if sender == address { return }
        if let last = try? db.execute("SELECT sent_at FROM vacation_sent WHERE address = ?", .text(sender)).first?["sent_at"]?.int,
           now - last < 7 * 86400 { return }

        var builder = MessageBuilder(date: now, messageID: MessageBuilder.newMessageID(domain: EmailAddress(address: address).domain))
        builder.from = [EmailAddress(address: address)]
        builder.to = [EmailAddress(address: sender)]
        builder.subject = row["subject"]?.text ?? "Auto: \(message.subject ?? "")"
        builder.textBody = row["text_body"]?.text ?? (row["html_body"]?.text).map(HTML.toText) ?? "I am away."
        builder.htmlBody = row["html_body"]?.text
        builder.inReplyTo = message.messageID.map { "<\($0)>" }
        builder.references = (message.references + message.messageID).map { "<\($0)>" }
        builder.extraHeaders = [("Auto-Submitted", "auto-replied")]
        do {
            try await transport.send(from: address, recipients: [sender], raw: builder.build())
            try db.execute("INSERT OR REPLACE INTO vacation_sent (address, sent_at) VALUES (?, ?)", .text(sender), .int(now))
        } catch {
            // A failed auto-reply must not fail delivery.
        }
    }
}
