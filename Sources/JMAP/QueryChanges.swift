import MailCore

/// `/queryChanges` (RFC 8620 §5.5) for Mailbox, Email and EmailSubmission,
/// backed by the `changes_log` journal (schema v2, see `Account.migrate`).
///
/// Design
/// ------
///
/// A query result at an old state cannot be rebuilt from current rows
/// alone: membership can change without the row changing (an email moved
/// out of a mailbox, a keyword removed), and destroyed rows lose their
/// mailbox/keyword membership entirely. So every mutation writes one
/// journal row carrying the filter-relevant fields *before* the change:
///
/// - email: `mailboxIds` + `keywords` on update, plus `search` on destroy
///   (destroy nulls the `search` column, and the other filter fields —
///   subject, addresses, dates, size, thread — survive in the row);
/// - mailbox: `name`, `parentId`, `role`, `sortOrder`, `isSubscribed`;
/// - submission: `identityId`, `emailId`, `threadId`, `undoStatus`,
///   `sendAt`.
///
/// `created` entries carry no snapshot. `touchMailboxes` bumps need no
/// entry: mailbox filters cannot see counts, so they cannot change query
/// membership.
///
/// Rebuilding the result at `since`:
/// 1. The current result comes from the existing `/query` code (SQL for
///    Email, Swift predicates for Mailbox/Submission) — authoritative.
/// 2. An id whose state did not change since `since` (no journal entry)
///    has the same membership then as now.
/// 3. Every other candidate — journal ids with an entry after `since` —
///    is reconstructed at `since` from the first entry after `since`:
///    its snapshot is the state just before that change. `created` as
///    the first entry means it did not exist yet. The filter is then
///    evaluated on the reconstructed object (in Swift for Email, reusing
///    the existing Swift predicates for Mailbox/Submission).
/// 4. `added = current − atSince`, `removed = atSince − current`.
///
/// Each added/removed id is attributed the modseq its membership flipped
/// at, found by replaying that id's entries forward from `since` and
/// re-evaluating membership after each one. `maxChanges`/`hasMoreChanges`
/// follow the existing `/changes` rule: never split one modseq's changes.
///
/// `collapseThreads` (Email only): the at-since result is collapsed the
/// same way, ordering the at-since matches with a Swift comparator that
/// mirrors the SQL order (immutable sort keys, plus keywords). A collapsed
/// change is attributed the earliest journal entry after `since` in its
/// thread: the representative can only change because of a change in the
/// thread, and attributing the earliest such entry is the safe direction
/// for paging — it can duplicate a change across `maxChanges` pages, but
/// never lose one.
///
/// States at or before `journal_start` predate the journal and answer
/// `cannotCalculateChanges`, as do states newer than the current modseq.
extension MailAccount {
    enum QueryChangesType {
        case mailbox, email, submission
    }

    // MARK: Journal

    /// One mutation, as recorded in `changes_log`.
    struct JournalEntry {
        var modseq: Int64
        /// "created" (no snapshot), "updated" or "destroyed".
        var kind: String
        /// The filter-relevant fields before the change, if any.
        var snapshot: JSON?
    }

    /// Records one mutation. Callers pass the state *before* the change.
    func journal(type: String, id: String, kind: String, snapshot: JSON?, modseq: Int64) throws {
        try db.execute(
            "INSERT INTO changes_log (modseq, type, id, kind, snapshot) VALUES (?, ?, ?, ?, ?)",
            .int(modseq), .text(type), .text(id), .text(kind), snapshot.map { $0.sql } ?? .null
        )
    }

    /// An object's journal entries after `since`, oldest first.
    func journalEntries(type: String, id: String, after since: Int64) throws -> [JournalEntry] {
        try db.execute(
            "SELECT modseq, kind, snapshot FROM changes_log WHERE type = ? AND id = ? AND modseq > ? ORDER BY modseq, seq",
            .text(type), .text(id), .int(since)
        ).map {
            JournalEntry(
                modseq: $0["modseq"]?.int ?? 0,
                kind: $0["kind"]?.text ?? "",
                snapshot: $0["snapshot"]?.text.flatMap { try? JSON.parse($0) }
            )
        }
    }

    /// Ids of one type with a journal entry after `since`.
    func journalChangedIDs(type: String, after since: Int64) throws -> [String] {
        try db.execute(
            "SELECT DISTINCT id FROM changes_log WHERE type = ? AND modseq > ?",
            .text(type), .int(since)
        ).compactMap { $0["id"]?.text }
    }

    // MARK: Entry point

    func queryChanges(_ arguments: [String: JSON], type: QueryChangesType) throws -> JSON {
        guard let sinceString = arguments["sinceQueryState"]?.string ?? arguments["sinceState"]?.string else {
            throw MethodError.invalidArguments("sinceQueryState is required")
        }
        guard let since = Int64(sinceString), since >= journalStart, since <= modseq else {
            throw MethodError.cannotCalculateChanges
        }
        let maxChanges = arguments["maxChanges"]?.int.map { Int($0) }
        if let maxChanges, maxChanges <= 0 {
            throw MethodError.invalidArguments("maxChanges must be positive")
        }
        let result: (added: [(id: String, modseq: Int64)], removed: [(id: String, modseq: Int64)], total: Int)
        switch type {
        case .mailbox: result = try mailboxQueryChanges(arguments, since: since)
        case .email: result = try emailQueryChanges(arguments, since: since)
        case .submission: result = try submissionQueryChanges(arguments, since: since)
        }
        return queryChangesResponse(
            since: sinceString, added: result.added, removed: result.removed, total: result.total, maxChanges: maxChanges
        )
    }

    /// The `/queryChanges` response over already-computed changes, applying
    /// `maxChanges` with the `/changes` rule: never split one modseq.
    private func queryChangesResponse(
        since: String, added: [(id: String, modseq: Int64)], removed: [(id: String, modseq: Int64)],
        total: Int, maxChanges: Int?
    ) -> JSON {
        struct Change {
            var id: String
            var modseq: Int64
            var added: Bool
        }
        var changes = added.map { Change(id: $0.id, modseq: $0.modseq, added: true) }
        changes += removed.map { Change(id: $0.id, modseq: $0.modseq, added: false) }
        changes.sort { ($0.modseq, $0.id) < ($1.modseq, $1.id) }
        var addedOut: [String] = [], removedOut: [String] = []
        var newState = modseq
        var hasMore = false
        var count = 0
        var lastModseq: Int64 = Int64(since) ?? 0
        for change in changes {
            if let maxChanges, count >= maxChanges, change.modseq != lastModseq {
                hasMore = true
                newState = lastModseq
                break
            }
            lastModseq = change.modseq
            if change.added { addedOut.append(change.id) } else { removedOut.append(change.id) }
            count += 1
        }
        return [
            "accountId": .string(accountID),
            "oldState": .string(since),
            "newState": .string(String(newState)),
            "hasMoreChanges": .bool(hasMore),
            "added": JSON(addedOut),
            "removed": JSON(removedOut),
            "total": .int(Int64(total)),
        ]
    }

    /// The modseq an id's membership flipped at, by replaying its entries
    /// forward from `since`. `memberAfterEntry` answers membership just
    /// after `entries[index]`. Falls back to the last entry if no flip is
    /// found (the net change is real; only the attribution is uncertain —
    /// this happens if the filter evaluator and the `/query` SQL disagree).
    private func flipModseq(
        entries: [JournalEntry], atSinceMember: Bool, memberAfterEntry: (Int) throws -> Bool
    ) throws -> Int64 {
        var member = atSinceMember
        for (index, entry) in entries.enumerated() {
            let after = try memberAfterEntry(index)
            if after != member { return entry.modseq }
            member = after
        }
        return entries.last?.modseq ?? modseq
    }

    // MARK: Snapshots

    /// An email's filter-relevant fields before a change. `search` is only
    /// needed on destroy (updates never touch it); it can be large, so it
    /// is left out of update entries.
    func emailChangeSnapshot(id: String, includeSearch: Bool) throws -> JSON {
        let mailboxIDs = try db.execute(
            "SELECT mailbox_id FROM email_mailboxes WHERE email_id = ?", .text(id)
        ).compactMap { $0["mailbox_id"]?.text }
        let keywords = try db.execute(
            "SELECT keyword FROM email_keywords WHERE email_id = ?", .text(id)
        ).compactMap { $0["keyword"]?.text }
        var snapshot: [String: JSON] = ["mailboxIds": JSON(mailboxIDs), "keywords": JSON(keywords)]
        if includeSearch {
            snapshot["search"] = .string(
                try db.execute("SELECT search FROM emails WHERE id = ?", .text(id)).first?["search"]?.text ?? ""
            )
        }
        return .object(snapshot)
    }

    /// A mailbox's filter/sort-relevant fields before a change.
    func mailboxChangeSnapshot(row: SQLRow) -> JSON {
        let mailbox = MailboxRow(row)
        return [
            "name": .string(mailbox.name),
            "parentId": JSON(mailbox.parentID),
            "role": JSON(mailbox.role),
            "sortOrder": .int(mailbox.sortOrder),
            "isSubscribed": .bool(mailbox.subscribed),
        ]
    }

    /// A submission's filter-relevant fields before a change.
    func submissionChangeSnapshot(row: SQLRow) -> JSON {
        [
            "identityId": JSON(row["identity_id"]?.text),
            "emailId": JSON(row["email_id"]?.text),
            "threadId": JSON(row["thread_id"]?.text),
            "undoStatus": JSON(row["undo_status"]?.text),
            "sendAt": .int(row["send_at"]?.int ?? 0),
        ]
    }

    // MARK: Mailbox

    private func mailboxQueryChanges(_ arguments: [String: JSON], since: Int64) throws
        -> (added: [(id: String, modseq: Int64)], removed: [(id: String, modseq: Int64)], total: Int)
    {
        let currentRows = try mailboxQueryIDs(arguments)
        let currentSet = Set(currentRows.map(\.id))
        let filter = arguments["filter"]
        var atSince = Set<String>()
        let changedIDs = try journalChangedIDs(type: "mailbox", after: since)
        for id in currentSet.union(changedIDs) {
            guard let row = try mailboxRowAt(id: id, since: since) else { continue }
            if let filter, !filter.isNull, try !mailboxMatches(row, filter) { continue }
            atSince.insert(id)
        }
        var added: [(id: String, modseq: Int64)] = []
        var removed: [(id: String, modseq: Int64)] = []
        for id in currentSet.subtracting(atSince) {
            let entries = try journalEntries(type: "mailbox", id: id, after: since)
            added.append((id, try mailboxFlipModseq(id: id, entries: entries, atSinceMember: false, filter: filter, since: since)))
        }
        for id in atSince.subtracting(currentSet) {
            let entries = try journalEntries(type: "mailbox", id: id, after: since)
            removed.append((id, try mailboxFlipModseq(id: id, entries: entries, atSinceMember: true, filter: filter, since: since)))
        }
        return (added, removed, currentRows.count)
    }

    private func mailboxFlipModseq(
        id: String, entries: [JournalEntry], atSinceMember: Bool, filter: JSON?, since: Int64
    ) throws -> Int64 {
        try flipModseq(entries: entries, atSinceMember: atSinceMember) { index in
            let entry = entries[index]
            if entry.kind == "destroyed" { return false }
            let row: MailboxRow?
            if index + 1 < entries.count, let snapshot = entries[index + 1].snapshot {
                row = mailboxRowFromSnapshot(id: id, snapshot: snapshot)
            } else {
                row = try mailboxRow(id: id)
            }
            guard let row else { return false }
            if let filter, !filter.isNull { return try mailboxMatches(row, filter) }
            return true
        }
    }

    /// A mailbox row as it was at `since`, or nil if it did not exist then.
    func mailboxRowAt(id: String, since: Int64) throws -> MailboxRow? {
        guard let row = try db.execute("SELECT * FROM mailboxes WHERE id = ?", .text(id)).first else { return nil }
        guard (row["created"]?.int ?? 0) <= since else { return nil }
        if row["destroyed"]?.bool == true, (row["updated"]?.int ?? 0) <= since { return nil }
        let entries = try journalEntries(type: "mailbox", id: id, after: since)
        guard let first = entries.first else { return MailboxRow(row) }
        guard first.kind != "created", let snapshot = first.snapshot else { return nil }
        return mailboxRowFromSnapshot(id: id, snapshot: snapshot)
    }

    private func mailboxRow(id: String) throws -> MailboxRow? {
        guard let row = try db.execute(
            "SELECT * FROM mailboxes WHERE id = ? AND destroyed = 0", .text(id)
        ).first else { return nil }
        return MailboxRow(row)
    }

    private func mailboxRowFromSnapshot(id: String, snapshot: JSON) -> MailboxRow {
        MailboxRow([
            "id": .text(id),
            "name": .text(snapshot["name"]?.string ?? ""),
            "parent_id": snapshot["parentId"]?.string.map(SQLValue.text) ?? .null,
            "role": snapshot["role"]?.string.map(SQLValue.text) ?? .null,
            "sort_order": .int(snapshot["sortOrder"]?.int ?? 0),
            "subscribed": .int((snapshot["isSubscribed"]?.bool ?? true) ? 1 : 0),
        ])
    }

    // MARK: EmailSubmission

    private func submissionQueryChanges(_ arguments: [String: JSON], since: Int64) throws
        -> (added: [(id: String, modseq: Int64)], removed: [(id: String, modseq: Int64)], total: Int)
    {
        let currentRows = try submissionQueryRows(arguments)
        let currentSet = Set(currentRows.compactMap { $0["id"]?.text })
        let filter = arguments["filter"]?.object
        var atSince = Set<String>()
        let changedIDs = try journalChangedIDs(type: "submission", after: since)
        for id in currentSet.union(changedIDs) {
            guard let row = try submissionRowAt(id: id, since: since) else { continue }
            if let filter, !submissionMatches(row, filter) { continue }
            atSince.insert(id)
        }
        var added: [(id: String, modseq: Int64)] = []
        var removed: [(id: String, modseq: Int64)] = []
        for id in currentSet.subtracting(atSince) {
            let entries = try journalEntries(type: "submission", id: id, after: since)
            added.append((id, try submissionFlipModseq(id: id, entries: entries, atSinceMember: false, filter: filter)))
        }
        for id in atSince.subtracting(currentSet) {
            let entries = try journalEntries(type: "submission", id: id, after: since)
            removed.append((id, try submissionFlipModseq(id: id, entries: entries, atSinceMember: true, filter: filter)))
        }
        return (added, removed, currentRows.count)
    }

    private func submissionFlipModseq(
        id: String, entries: [JournalEntry], atSinceMember: Bool, filter: [String: JSON]?
    ) throws -> Int64 {
        try flipModseq(entries: entries, atSinceMember: atSinceMember) { index in
            let entry = entries[index]
            if entry.kind == "destroyed" { return false }
            let row: SQLRow?
            if index + 1 < entries.count, let snapshot = entries[index + 1].snapshot {
                row = submissionRowFromSnapshot(id: id, snapshot: snapshot)
            } else {
                row = try submissionRow(id: id)
            }
            guard let row else { return false }
            if let filter { return submissionMatches(row, filter) }
            return true
        }
    }

    /// A submission row as it was at `since`, or nil if it did not exist then.
    func submissionRowAt(id: String, since: Int64) throws -> SQLRow? {
        guard let row = try db.execute("SELECT * FROM submissions WHERE id = ?", .text(id)).first else { return nil }
        guard (row["created"]?.int ?? 0) <= since else { return nil }
        if row["destroyed"]?.bool == true, (row["updated"]?.int ?? 0) <= since { return nil }
        let entries = try journalEntries(type: "submission", id: id, after: since)
        guard let first = entries.first else { return row }
        guard first.kind != "created", let snapshot = first.snapshot else { return nil }
        return submissionRowFromSnapshot(id: id, snapshot: snapshot)
    }

    private func submissionRow(id: String) throws -> SQLRow? {
        try db.execute("SELECT * FROM submissions WHERE id = ? AND destroyed = 0", .text(id)).first
    }

    private func submissionRowFromSnapshot(id: String, snapshot: JSON) -> SQLRow {
        [
            "id": .text(id),
            "identity_id": snapshot["identityId"]?.string.map(SQLValue.text) ?? .null,
            "email_id": snapshot["emailId"]?.string.map(SQLValue.text) ?? .null,
            "thread_id": snapshot["threadId"]?.string.map(SQLValue.text) ?? .null,
            "undo_status": snapshot["undoStatus"]?.string.map(SQLValue.text) ?? .null,
            "send_at": snapshot["sendAt"]?.int.map(SQLValue.int) ?? .null,
        ]
    }

    // MARK: Email

    /// An email's filter/sort-relevant fields, as seen by `/query`.
    struct EmailView {
        var id: String
        var mailboxIDs: Set<String>
        var keywords: Set<String>
        var receivedAt: Int64
        var sentAt: Int64?
        var size: Int64
        var hasAttachment: Bool
        /// Lowercased, like the `search` column.
        var search: String
        var subject: String
        /// The raw address JSON text, as the filter's LIKE sees it.
        var from: String
        var to: String
        var cc: String
        var bcc: String
        /// First address's name, else its email, lowercased — the sort key.
        var fromSort: String
        var toSort: String
        /// Message-IDs, bracket-stripped, as stored.
        var messageIDs: Set<String>
        var threadID: String
        var created: Int64
    }

    private func emailQueryChanges(_ arguments: [String: JSON], since: Int64) throws
        -> (added: [(id: String, modseq: Int64)], removed: [(id: String, modseq: Int64)], total: Int)
    {
        let pairs = try emailQueryPairs(arguments)
        let collapse = arguments["collapseThreads"]?.bool ?? false
        let currentAll = pairs.map(\.id)
        let currentResult = collapse ? collapsePairs(pairs) : currentAll
        let currentSet = Set(currentResult)
        let filter = arguments["filter"]

        // Membership at `since`, uncollapsed: every id that could match
        // then is either in the current result or has a journal entry.
        var atSinceViews: [String: EmailView] = [:]
        let changedIDs = try journalChangedIDs(type: "email", after: since)
        for id in Set(currentAll).union(changedIDs) {
            guard let view = try emailViewAt(id: id, since: since),
                  try emailMatchesFilter(filter, view, since: since) else { continue }
            atSinceViews[id] = view
        }
        let atSinceSet: Set<String>
        if collapse {
            atSinceSet = Set(collapseViews(try sortViews(Array(atSinceViews.values), arguments: arguments)))
        } else {
            atSinceSet = Set(atSinceViews.keys)
        }

        var added: [(id: String, modseq: Int64)] = []
        var removed: [(id: String, modseq: Int64)] = []
        for id in currentSet.subtracting(atSinceSet) {
            if collapse {
                let threadID = pairs.first { $0.id == id }?.threadID ?? ""
                added.append((id, try earliestThreadChangeModseq(threadID: threadID, since: since)))
            } else {
                let entries = try journalEntries(type: "email", id: id, after: since)
                added.append((id, try emailFlipModseq(id: id, entries: entries, atSinceMember: false, filter: filter, since: since)))
            }
        }
        for id in atSinceSet.subtracting(currentSet) {
            if collapse {
                let threadID = atSinceViews[id]?.threadID ?? ""
                removed.append((id, try earliestThreadChangeModseq(threadID: threadID, since: since)))
            } else {
                let entries = try journalEntries(type: "email", id: id, after: since)
                removed.append((id, try emailFlipModseq(id: id, entries: entries, atSinceMember: true, filter: filter, since: since)))
            }
        }
        return (added, removed, currentResult.count)
    }

    /// First id per thread, in order — the `/query` collapse rule.
    private func collapsePairs(_ pairs: [(id: String, threadID: String)]) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        for pair in pairs where seen.insert(pair.threadID).inserted { ids.append(pair.id) }
        return ids
    }

    private func collapseViews(_ views: [EmailView]) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        for view in views where seen.insert(view.threadID).inserted { ids.append(view.id) }
        return ids
    }

    /// The earliest journal entry after `since` for any email in a thread:
    /// the safe attribution for a collapsed change (see the header comment).
    private func earliestThreadChangeModseq(threadID: String, since: Int64) throws -> Int64 {
        let members = try db.execute(
            "SELECT id FROM emails WHERE thread_id = ?", .text(threadID)
        ).compactMap { $0["id"]?.text }
        var earliest: Int64?
        for id in members {
            if let first = try journalEntries(type: "email", id: id, after: since).first {
                earliest = min(earliest ?? first.modseq, first.modseq)
            }
        }
        return earliest ?? modseq
    }

    private func emailFlipModseq(
        id: String, entries: [JournalEntry], atSinceMember: Bool, filter: JSON?, since: Int64
    ) throws -> Int64 {
        let row = try db.execute("SELECT * FROM emails WHERE id = ?", .text(id)).first
        return try flipModseq(entries: entries, atSinceMember: atSinceMember) { index in
            let entry = entries[index]
            if entry.kind == "destroyed" { return false }
            if index + 1 < entries.count, let snapshot = entries[index + 1].snapshot, let row {
                let view = emailViewFromRow(
                    row,
                    mailboxIDs: Set(snapshot["mailboxIds"]?.strings ?? []),
                    keywords: Set(snapshot["keywords"]?.strings ?? []),
                    search: snapshot["search"]?.string ?? row["search"]?.text ?? ""
                )
                return try emailMatchesFilter(filter, view, since: since)
            }
            guard let view = try emailView(id: id) else { return false }
            return try emailMatchesFilter(filter, view, since: since)
        }
    }

    /// An email's current view, or nil if it is destroyed or unknown.
    func emailView(id: String) throws -> EmailView? {
        guard let row = try db.execute(
            "SELECT * FROM emails WHERE id = ? AND destroyed = 0", .text(id)
        ).first else { return nil }
        return try emailViewFromRow(row)
    }

    /// An email's view as it was at `since`, or nil if it did not exist then.
    func emailViewAt(id: String, since: Int64) throws -> EmailView? {
        guard let row = try db.execute("SELECT * FROM emails WHERE id = ?", .text(id)).first else { return nil }
        guard (row["created"]?.int ?? 0) <= since else { return nil }
        if row["destroyed"]?.bool == true, (row["updated"]?.int ?? 0) <= since { return nil }
        let entries = try journalEntries(type: "email", id: id, after: since)
        guard let first = entries.first else { return try emailViewFromRow(row) }
        guard first.kind != "created", let snapshot = first.snapshot else { return nil }
        return emailViewFromRow(
            row,
            mailboxIDs: Set(snapshot["mailboxIds"]?.strings ?? []),
            keywords: Set(snapshot["keywords"]?.strings ?? []),
            search: snapshot["search"]?.string ?? row["search"]?.text ?? ""
        )
    }

    private func emailViewFromRow(_ row: SQLRow) throws -> EmailView {
        let id = row["id"]?.text ?? ""
        let mailboxIDs = try db.execute(
            "SELECT mailbox_id FROM email_mailboxes WHERE email_id = ?", .text(id)
        ).compactMap { $0["mailbox_id"]?.text }
        let keywords = try db.execute(
            "SELECT keyword FROM email_keywords WHERE email_id = ?", .text(id)
        ).compactMap { $0["keyword"]?.text }
        return emailViewFromRow(
            row, mailboxIDs: Set(mailboxIDs), keywords: Set(keywords), search: row["search"]?.text ?? ""
        )
    }

    private func emailViewFromRow(
        _ row: SQLRow, mailboxIDs: Set<String>, keywords: Set<String>, search: String
    ) -> EmailView {
        func addresses(_ column: String) -> String { row[column]?.text ?? "" }
        func messageIDs(_ columns: String...) -> Set<String> {
            Set(columns.flatMap { row[$0]?.json.array?.compactMap(\.string) ?? [] })
        }
        return EmailView(
            id: row["id"]?.text ?? "",
            mailboxIDs: mailboxIDs,
            keywords: keywords,
            receivedAt: row["received_at"]?.int ?? 0,
            sentAt: row["sent_at"]?.int,
            size: row["size"]?.int ?? 0,
            hasAttachment: row["has_attachment"]?.bool ?? false,
            search: search,
            subject: row["subject"]?.text ?? "",
            from: addresses("from_addr"),
            to: addresses("to_addr"),
            cc: addresses("cc_addr"),
            bcc: addresses("bcc_addr"),
            fromSort: Self.firstAddressSortKey(addresses("from_addr")),
            toSort: Self.firstAddressSortKey(addresses("to_addr")),
            messageIDs: messageIDs("message_id", "in_reply_to", "refs"),
            threadID: row["thread_id"]?.text ?? "",
            created: row["created"]?.int ?? 0
        )
    }

    /// The first address's name, else its email, lowercased — the sort key
    /// `Email/query` uses for `from`/`to`.
    static func firstAddressSortKey(_ jsonText: String) -> String {
        guard let parsed = try? JSON.parse(jsonText), let first = parsed.array?.first else { return "" }
        return (first["name"]?.string ?? first["email"]?.string ?? "").lowercased()
    }

    /// The ids of a thread's emails that were alive at `since`.
    func threadMemberIDs(_ threadID: String, at since: Int64) throws -> [String] {
        try db.execute(
            "SELECT id FROM emails WHERE thread_id = ? AND created <= ? AND (destroyed = 0 OR updated > ?)",
            .text(threadID), .int(since), .int(since)
        ).compactMap { $0["id"]?.text }
    }

    /// An email's keywords at `since`, or nil if it did not exist then.
    func keywordsAt(_ emailID: String, since: Int64) throws -> Set<String>? {
        guard let row = try db.execute(
            "SELECT created, updated, destroyed FROM emails WHERE id = ?", .text(emailID)
        ).first else { return nil }
        guard (row["created"]?.int ?? 0) <= since else { return nil }
        if row["destroyed"]?.bool == true, (row["updated"]?.int ?? 0) <= since { return nil }
        let entries = try journalEntries(type: "email", id: emailID, after: since)
        if let first = entries.first, first.kind != "created", let snapshot = first.snapshot {
            return Set(snapshot["keywords"]?.strings ?? [])
        }
        let rows = try db.execute("SELECT keyword FROM email_keywords WHERE email_id = ?", .text(emailID))
        return Set(rows.compactMap { $0["keyword"]?.text })
    }

    // MARK: Email filter evaluation (Swift mirror of `filterSQL`)

    /// Whether `view` matches an Email FilterOperator/FilterCondition, as
    /// it was at `since` (thread filters consult the journal). Must agree
    /// with `filterSQL` on current rows; the tests check this.
    func emailMatchesFilter(_ filter: JSON?, _ view: EmailView, since: Int64) throws -> Bool {
        guard let filter, !filter.isNull else { return true }
        if let op = filter["operator"]?.string {
            guard let conditions = filter["conditions"]?.array else { throw MethodError.unsupportedFilter }
            if conditions.isEmpty { return op != "OR" }
            switch op {
            case "AND":
                for condition in conditions {
                    guard try emailMatchesFilter(condition, view, since: since) else { return false }
                }
                return true
            case "OR":
                for condition in conditions {
                    if try emailMatchesFilter(condition, view, since: since) { return true }
                }
                return false
            case "NOT":
                for condition in conditions {
                    if try emailMatchesFilter(condition, view, since: since) { return false }
                }
                return true
            default: throw MethodError.unsupportedFilter
            }
        }
        guard let condition = filter.object else { throw MethodError.unsupportedFilter }
        for (key, value) in condition {
            switch key {
            case "inMailbox":
                guard let id = value.string else { throw MethodError.unsupportedFilter }
                if !view.mailboxIDs.contains(id) { return false }
            case "inMailboxOtherThan":
                let ids = Set(value.strings ?? [])
                if view.mailboxIDs.subtracting(ids).isEmpty { return false }
            case "before":
                guard let date = value.string.flatMap(MailDate.parseRFC3339) else { throw MethodError.unsupportedFilter }
                if view.receivedAt >= date { return false }
            case "after":
                guard let date = value.string.flatMap(MailDate.parseRFC3339) else { throw MethodError.unsupportedFilter }
                if view.receivedAt < date { return false }
            case "minSize":
                guard let size = value.int else { throw MethodError.unsupportedFilter }
                if view.size < size { return false }
            case "maxSize":
                guard let size = value.int else { throw MethodError.unsupportedFilter }
                if view.size >= size { return false }
            case "hasKeyword":
                guard let keyword = value.string?.asciiLowercased else { throw MethodError.unsupportedFilter }
                if !view.keywords.contains(keyword) { return false }
            case "notKeyword":
                guard let keyword = value.string?.asciiLowercased else { throw MethodError.unsupportedFilter }
                if view.keywords.contains(keyword) { return false }
            case "allInThreadHaveKeyword", "someInThreadHaveKeyword", "noneInThreadHaveKeyword":
                guard let keyword = value.string?.asciiLowercased else { throw MethodError.unsupportedFilter }
                let members = try threadMemberIDs(view.threadID, at: since)
                var all = true, some = false
                for member in members {
                    let has = try keywordsAt(member, since: since)?.contains(keyword) ?? false
                    if has { some = true } else { all = false }
                }
                if key == "allInThreadHaveKeyword", !all { return false }
                if key == "someInThreadHaveKeyword", !some { return false }
                if key == "noneInThreadHaveKeyword", some { return false }
            case "hasAttachment":
                if view.hasAttachment != (value.bool ?? false) { return false }
            case "text", "body":
                guard let text = value.string else { throw MethodError.unsupportedFilter }
                // Same rule as the SQL MATCH (see FTSSearch): word-prefix
                // matching over the combined search text, not substring.
                if !FTSSearch.matches(searchText: view.search, query: text) { return false }
            case "from", "to", "cc", "bcc":
                guard let text = value.string else { throw MethodError.unsupportedFilter }
                let column = key == "from" ? view.from : key == "to" ? view.to : key == "cc" ? view.cc : view.bcc
                if !column.lowercased().contains(text.lowercased()) { return false }
            case "subject":
                guard let text = value.string else { throw MethodError.unsupportedFilter }
                if !view.subject.lowercased().contains(text.lowercased()) { return false }
            case "header":
                guard let pair = value.strings, pair.count == 2, pair[0].asciiLowercased == "message-id" else {
                    throw MethodError.unsupportedFilter
                }
                if !view.messageIDs.contains(ParsedEmail.stripBrackets(pair[1].trimmed)) { return false }
            default:
                throw MethodError("unsupportedFilter", "Unsupported filter property \(key)")
            }
        }
        return true
    }

    // MARK: Email sort (Swift mirror of `emailQueryPairs`, for collapse)

    /// Sorts views the way `emailQueryPairs` orders rows, so a collapsed
    /// result can be rebuilt at an old state.
    func sortViews(_ views: [EmailView], arguments: [String: JSON]) throws -> [EmailView] {
        let comparators = try (arguments["sort"]?.array ?? []).map { comparator -> SortKey in
            let ascending = comparator["isAscending"]?.bool ?? false
            switch comparator["property"]?.string {
            case "receivedAt", "sentAt", "size", "subject", "from", "to":
                return SortKey(property: comparator["property"]!.string!, ascending: ascending)
            case "hasKeyword", "allInThreadHaveKeyword", "someInThreadHaveKeyword":
                guard let keyword = comparator["keyword"]?.string else { throw MethodError.unsupportedSort }
                return SortKey(property: comparator["property"]!.string!, ascending: ascending, keyword: keyword)
            case "relevance":
                // A relevance rank is a bm25 value over the FTS index,
                // which only holds current text: the mirror cannot
                // reproduce the rank a result had at `since`. Fail loudly
                // instead of ordering differently from `/query`, so
                // Email/queryChanges with collapseThreads and a relevance
                // sort is unsupported. Without collapseThreads the order
                // is irrelevant to the added/removed sets, so that
                // combination keeps working.
                throw MethodError.unsupportedSort
            default:
                throw MethodError.unsupportedSort
            }
        }
        let firstAscending = comparators.first?.ascending ?? false
        return views.stableSorted { a, b in emailSortLess(a, b, keys: comparators, firstAscending: firstAscending) }
    }

    private struct SortKey {
        var property: String
        var ascending: Bool
        var keyword: String?
    }

    private func emailSortLess(_ a: EmailView, _ b: EmailView, keys: [SortKey], firstAscending: Bool) -> Bool {
        func compare<T: Comparable>(_ x: T, _ y: T) -> Int { x < y ? -1 : (x > y ? 1 : 0) }
        for key in keys {
            let result: Int
            switch key.property {
            case "receivedAt": result = compare(a.receivedAt, b.receivedAt)
            case "sentAt": result = compare(a.sentAt ?? a.receivedAt, b.sentAt ?? b.receivedAt)
            case "size": result = compare(a.size, b.size)
            case "subject": result = compare(a.subject.lowercased(), b.subject.lowercased())
            case "from": result = compare(a.fromSort, b.fromSort)
            case "to": result = compare(a.toSort, b.toSort)
            case "hasKeyword", "allInThreadHaveKeyword", "someInThreadHaveKeyword":
                // The SQL orders by the email's own keyword here.
                result = compare(a.keywords.contains(key.keyword ?? "") ? 1 : 0, b.keywords.contains(key.keyword ?? "") ? 1 : 0)
            default:
                result = 0
            }
            if result != 0 { return key.ascending ? result < 0 : result > 0 }
        }
        // Tie-breaks mirror emailQueryPairs: arrival order, in the direction
        // of the first comparator, then id descending.
        if a.created != b.created { return firstAscending ? a.created < b.created : a.created > b.created }
        return a.id > b.id
    }
}
