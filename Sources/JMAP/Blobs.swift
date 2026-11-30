import MailCore

/// Blob upload and download (RFC 8620 §6).
extension MailAccount {
    /// The bytes and type of `blobID`: an uploaded blob, a message source,
    /// or a part of a message (`<message blob>_<part id>`).
    public func blob(_ blobID: String) async throws -> (bytes: [UInt8], type: String?)? {
        guard Self.isValidID(blobID) else { return nil }
        if let separator = blobID.firstIndex(of: "_") {
            let messageBlob = String(blobID[..<separator])
            let partID = String(blobID[blobID.index(after: separator)...]).map { $0 == "-" ? "." : $0 }
            guard try isKnownBlob(messageBlob), let raw = try await blobs.get(blobKey(messageBlob)) else { return nil }
            guard let part = MIMEPart.parse(raw).part(withID: String(partID)) else { return nil }
            var type = part.mediaType
            if type.hasPrefix("text/"), let charset = part.charset { type += ";charset=\(charset)" }
            return (part.decodedBody, type)
        }
        guard let type = try blobType(blobID), let bytes = try await blobs.get(blobKey(blobID)) else { return nil }
        return (bytes, type)
    }

    private func isKnownBlob(_ blobID: String) throws -> Bool {
        try blobType(blobID) != nil
    }

    /// The stored type of a blob this account owns, or nil.
    private func blobType(_ blobID: String) throws -> String? {
        if let row = try db.execute("SELECT type FROM blobs WHERE id = ?", .text(blobID)).first {
            return row["type"]?.text ?? "application/octet-stream"
        }
        if try !db.execute("SELECT 1 FROM emails WHERE blob_id = ? AND destroyed = 0 LIMIT 1", .text(blobID)).isEmpty {
            return "message/rfc822"
        }
        return nil
    }

    /// Stores an upload and returns the upload response object.
    public func upload(_ bytes: [UInt8], type: String?) async throws -> JSON {
        let blobID = newID("U")
        let contentType = type.flatMap { $0.isEmpty ? nil : $0 } ?? "application/octet-stream"
        try await blobs.put(blobKey(blobID), bytes, contentType: contentType)
        try db.execute(
            "INSERT INTO blobs (id, size, type, created_at) VALUES (?, ?, ?, ?)",
            .text(blobID), .int(Int64(bytes.count)), .text(contentType), .int(environment.now())
        )
        return ["accountId": .string(accountID), "blobId": .string(blobID), "type": .string(contentType), "size": .int(Int64(bytes.count))]
    }

    /// Deletes uploads older than `age` seconds that no message uses.
    public func expireUploads(olderThan age: Int64 = 7 * 86400) async throws {
        let rows = try db.execute("SELECT id FROM blobs WHERE created_at < ?", .int(environment.now() - age))
        let ids = rows.compactMap { $0["id"]?.text }
        guard !ids.isEmpty else { return }
        try db.execute("DELETE FROM blobs WHERE id IN \(placeholders(ids.count))", ids.map(SQLValue.text))
        try await blobs.delete(ids.map(blobKey))
    }

    /// Removes everything the account stores; returns the blob keys to delete.
    public func destroyAll() async throws {
        var keys = try db.execute("SELECT blob_id FROM emails").compactMap { $0["blob_id"]?.text }.map(blobKey)
        keys += try db.execute("SELECT id FROM blobs").compactMap { $0["id"]?.text }.map(blobKey)
        for table in ["emails", "email_mailboxes", "email_keywords", "email_refs", "threads", "blobs", "submissions", "vacation_sent"] {
            try db.execute("DELETE FROM \(table)")
        }
        var index = 0
        while index < keys.count {
            try await blobs.delete(Array(keys[index..<min(keys.count, index + 1000)]))
            index += 1000
        }
    }

    /// JMAP `Id`: 1–255 characters of the URL-safe base64 alphabet.
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 255 && id.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
        }
    }
}
