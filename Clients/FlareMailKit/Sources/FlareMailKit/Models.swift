import Foundation

/// A JMAP Session resource (RFC 8620 §2): where the API is and which account to use.
public struct JMAPSession: Sendable, Decodable, Equatable {
    public var username: String
    public var apiUrl: String
    public var downloadUrl: String
    public var uploadUrl: String
    public var eventSourceUrl: String?
    public var primaryAccounts: [String: String]
    public var state: String

    /// The account that holds the user's mail.
    public var mailAccountID: String? {
        primaryAccounts["urn:ietf:params:jmap:mail"]
    }
}

/// An email address with an optional display name.
public struct EmailAddress: Sendable, Codable, Hashable {
    public var name: String?
    public var email: String

    public init(name: String? = nil, email: String) {
        self.name = name
        self.email = email
    }

    /// The name, or the address when there is none.
    public var displayName: String {
        if let name, !name.isEmpty { return name }
        return email
    }
}

/// A folder of mail.
public struct Mailbox: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var parentId: String?
    public var role: String?
    public var sortOrder: Int
    public var totalEmails: Int
    public var unreadEmails: Int

    /// Standard mailboxes first, in a conventional order, then the rest by sort order and name.
    public static func ordered(_ mailboxes: [Mailbox]) -> [Mailbox] {
        let roles = ["inbox", "drafts", "sent", "archive", "junk", "trash"]
        return mailboxes.sorted { a, b in
            let ra = a.role.flatMap(roles.firstIndex(of:)) ?? roles.count
            let rb = b.role.flatMap(roles.firstIndex(of:)) ?? roles.count
            if ra != rb { return ra < rb }
            if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}

/// An email in a list: what a row needs.
public struct EmailSummary: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var threadId: String
    public var mailboxIds: [String: Bool]
    public var keywords: [String: Bool]
    public var from: [EmailAddress]?
    public var to: [EmailAddress]?
    public var subject: String?
    public var preview: String
    public var receivedAt: Date
    public var hasAttachment: Bool

    public var isSeen: Bool { keywords["$seen"] == true }
    public var isFlagged: Bool { keywords["$flagged"] == true }
    public var isDraft: Bool { keywords["$draft"] == true }

    static let properties = ["id", "threadId", "mailboxIds", "keywords", "from", "to", "subject", "preview", "receivedAt", "hasAttachment"]
}

/// A file attached to an email.
public struct Attachment: Sendable, Hashable, Identifiable {
    public var blobId: String
    public var name: String?
    public var type: String
    public var size: Int

    public var id: String { blobId }
}

/// An email with its body, for reading.
public struct EmailDetail: Sendable, Hashable, Identifiable {
    public var summary: EmailSummary
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var replyTo: [EmailAddress]
    public var sentAt: Date?
    public var messageId: [String]
    public var references: [String]
    /// The plain-text body (converted from the HTML part when there is no text part).
    public var textBody: String
    /// The HTML body, when the message has one.
    public var htmlBody: String?
    public var attachments: [Attachment]

    public var id: String { summary.id }
}

/// A message to send.
public struct Draft: Sendable, Hashable {
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    public var body: String
    /// Message-IDs (without angle brackets) this replies to.
    public var inReplyTo: [String]
    public var references: [String]
    /// Uploaded blobs to attach.
    public var attachments: [Attachment]

    public init(
        to: [EmailAddress] = [], cc: [EmailAddress] = [], bcc: [EmailAddress] = [], subject: String = "", body: String = "",
        inReplyTo: [String] = [], references: [String] = [], attachments: [Attachment] = []
    ) {
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.inReplyTo = inReplyTo
        self.references = references
        self.attachments = attachments
    }

    /// A reply to `email`, quoting its text.
    public static func reply(to email: EmailDetail, all: Bool = false, me: String? = nil) -> Draft {
        let recipients = email.replyTo.isEmpty ? (email.summary.from ?? []) : email.replyTo
        var cc: [EmailAddress] = []
        if all {
            cc = ((email.summary.to ?? []) + email.cc).filter { address in
                address.email.lowercased() != me?.lowercased() && !recipients.contains { $0.email.lowercased() == address.email.lowercased() }
            }
        }
        let subject = email.summary.subject ?? ""
        let quoted = email.textBody.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        let sender = email.summary.from?.first?.displayName ?? "someone"
        return Draft(
            to: recipients, cc: cc,
            subject: subject.lowercased().hasPrefix("re:") ? subject : "Re: \(subject)",
            body: "\n\n\(sender) wrote:\n\(quoted)\n",
            inReplyTo: email.messageId,
            references: email.references + email.messageId
        )
    }
}

/// One page of an email list.
public struct EmailPage: Sendable {
    public var emails: [EmailSummary]
    public var position: Int
    public var total: Int

    public var hasMore: Bool { position + emails.count < total }
}
