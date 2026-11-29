import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// How the client signs in.
public enum Credentials: Sendable, Hashable {
    /// The account's address and password (HTTP Basic).
    case password(username: String, password: String)
    /// An app token (`fm_…`), sent as a bearer token.
    case token(String)

    var authorization: String {
        switch self {
        case .password(let username, let password):
            return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        case .token(let token):
            return "Bearer " + token
        }
    }
}

/// Sends HTTP requests. `URLSession` in apps; something in-process in tests.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw JMAPError.invalidResponse("not an HTTP response") }
        return (data, http)
    }
}

public enum JMAPError: Error, Sendable, Equatable, LocalizedError {
    /// Wrong address, password or token.
    case unauthorized
    /// An HTTP error, with the server's problem detail when it sent one.
    case http(status: Int, detail: String?)
    /// A method call failed (RFC 8620 §3.6.2).
    case method(type: String, description: String?)
    /// A create, update or destroy was refused (RFC 8620 §5.3).
    case notSaved(type: String, description: String?)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return "The address, password or token is not correct."
        case .http(let status, let detail): return detail ?? "The server answered with HTTP \(status)."
        case .method(let type, let description), .notSaved(let type, let description): return description ?? type
        case .invalidResponse(let detail): return "The server sent an unexpected response: \(detail)"
        }
    }
}

/// A JMAP client for one flaremail (or any JMAP) account.
///
///     let client = JMAPClient(server: URL(string: "https://mail.example.com")!,
///                             credentials: .password(username: "jane@example.com", password: "…"))
///     let inbox = try await client.mailboxes().first { $0.role == "inbox" }!
///     let page = try await client.emails(in: inbox.id)
public actor JMAPClient {
    public nonisolated let sessionURL: URL
    let credentials: Credentials
    let transport: HTTPTransport

    public private(set) var session: JMAPSession?
    private var identityID: String?
    private var mailboxesByRole: [String: String] = [:]

    static let using: JSONValue = [
        "urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail", "urn:ietf:params:jmap:submission",
    ]

    /// `server` is the service's origin (its session lives at
    /// `/.well-known/jmap`) or the session URL itself.
    public init(server: URL, credentials: Credentials, transport: HTTPTransport = URLSessionTransport()) {
        sessionURL = server.path.isEmpty || server.path == "/" ? server.appendingPathComponent(".well-known/jmap") : server
        self.credentials = credentials
        self.transport = transport
    }

    // MARK: Session and raw calls

    /// Fetches the session; called on first use, or again to check credentials.
    @discardableResult
    public func connect() async throws -> JMAPSession {
        var request = URLRequest(url: sessionURL)
        request.setValue(credentials.authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await perform(request)
        let decoded = try JSONDecoder().decode(JMAPSession.self, from: data)
        session = decoded
        return decoded
    }

    private func currentSession() async throws -> JMAPSession {
        if let session { return session }
        return try await connect()
    }

    public func accountID() async throws -> String {
        guard let id = try await currentSession().mailAccountID else {
            throw JMAPError.invalidResponse("the session has no mail account")
        }
        return id
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200..<300:
            return data
        case 401, 403:
            throw JMAPError.unauthorized
        default:
            let problem = try? JSONDecoder().decode(JSONValue.self, from: data)
            throw JMAPError.http(status: response.statusCode, detail: problem?["detail"]?.string)
        }
    }

    /// Sends method calls in one request and returns each response's
    /// arguments, in order, keyed by call id. `accountId` is added to every
    /// call that doesn't set one.
    public func call(_ calls: [(name: String, arguments: [String: JSONValue], id: String)]) async throws -> [(name: String, arguments: JSONValue, id: String)] {
        let session = try await currentSession()
        let account = try await accountID()
        guard let url = URL(string: session.apiUrl) else { throw JMAPError.invalidResponse("bad apiUrl") }
        let methodCalls: [JSONValue] = calls.map { call in
            var arguments = call.arguments
            if arguments["accountId"] == nil { arguments["accountId"] = .string(account) }
            return [.string(call.name), .object(arguments), .string(call.id)]
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(credentials.authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object(["using": Self.using, "methodCalls": .array(methodCalls)]))
        let body = try JSONDecoder().decode(JSONValue.self, from: try await perform(request))
        guard let responses = body["methodResponses"]?.array else {
            throw JMAPError.invalidResponse("no methodResponses")
        }
        return try responses.map { response in
            guard let triple = response.array, triple.count == 3, let name = triple[0].string, let id = triple[2].string else {
                throw JMAPError.invalidResponse("malformed method response")
            }
            if name == "error" {
                throw JMAPError.method(type: triple[1]["type"]?.string ?? "serverFail", description: triple[1]["description"]?.string)
            }
            return (name, triple[1], id)
        }
    }

    private func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        guard let response = try await call([(name, arguments, "0")]).first else {
            throw JMAPError.invalidResponse("no response to \(name)")
        }
        return response.arguments
    }

    // MARK: Mailboxes

    public func mailboxes() async throws -> [Mailbox] {
        let response = try await call("Mailbox/get", [
            "ids": nil,
            "properties": ["id", "name", "parentId", "role", "sortOrder", "totalEmails", "unreadEmails"],
        ])
        let mailboxes = try (response["list"] ?? []).decode([Mailbox].self)
        mailboxesByRole = Dictionary(mailboxes.compactMap { box in box.role.map { ($0, box.id) } }, uniquingKeysWith: { a, _ in a })
        return Mailbox.ordered(mailboxes)
    }

    /// The id of the mailbox with `role` (`inbox`, `sent`, `trash`, …).
    public func mailboxID(role: String) async throws -> String? {
        if mailboxesByRole.isEmpty { _ = try await mailboxes() }
        return mailboxesByRole[role]
    }

    // MARK: Listing and reading

    /// A page of emails in `mailbox`, newest first, optionally matching `search`.
    public func emails(in mailbox: String?, search: String? = nil, position: Int = 0, limit: Int = 50) async throws -> EmailPage {
        var filter: [String: JSONValue] = [:]
        if let mailbox { filter["inMailbox"] = .string(mailbox) }
        if let search, !search.isEmpty { filter["text"] = .string(search) }
        let responses = try await call([
            ("Email/query", [
                "filter": filter.isEmpty ? .null : .object(filter),
                "sort": [["property": "receivedAt", "isAscending": false]],
                "position": .number(Double(position)), "limit": .number(Double(limit)), "calculateTotal": true,
            ], "q"),
            ("Email/get", [
                "#ids": ["resultOf": "q", "name": "Email/query", "path": "/ids"],
                "properties": JSONValue(EmailSummary.properties),
            ], "g"),
        ])
        guard responses.count == 2 else { throw JMAPError.invalidResponse("expected two responses") }
        let query = responses[0].arguments
        let emails = try (responses[1].arguments["list"] ?? []).decode([EmailSummary].self)
        // Email/get returns the list in the order asked, but keep the query's order regardless.
        let order = (query["ids"]?.array ?? []).compactMap(\.string)
        let sorted = order.compactMap { id in emails.first { $0.id == id } }
        return EmailPage(emails: sorted, position: query["position"]?.int ?? position, total: query["total"]?.int ?? sorted.count)
    }

    /// An email with its text and HTML bodies and attachments.
    public func email(_ id: String) async throws -> EmailDetail {
        let response = try await call("Email/get", [
            "ids": [.string(id)],
            "properties": JSONValue(EmailSummary.properties + [
                "cc", "bcc", "replyTo", "sentAt", "messageId", "references", "textBody", "htmlBody", "attachments", "bodyValues",
            ]),
            "fetchTextBodyValues": true, "fetchHTMLBodyValues": true,
            "bodyProperties": ["partId", "blobId", "size", "name", "type"],
        ])
        guard let object = response["list"]?.array?.first else {
            throw JMAPError.notSaved(type: "notFound", description: "The email no longer exists.")
        }
        let summary = try object.decode(EmailSummary.self)
        let values = object["bodyValues"]?.object ?? [:]
        func text(_ parts: JSONValue?, type: String) -> String? {
            let matching = (parts?.array ?? []).filter { $0["type"]?.string == type }
            let texts = matching.compactMap { $0["partId"]?.string.flatMap { values[$0]?["value"]?.string } }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        }
        let html = text(object["htmlBody"], type: "text/html")
        let plain = text(object["textBody"], type: "text/plain") ?? html.map(Self.plainText(fromHTML:)) ?? ""
        let attachments: [Attachment] = (object["attachments"]?.array ?? []).compactMap { part in
            guard let blobId = part["blobId"]?.string else { return nil }
            return Attachment(blobId: blobId, name: part["name"]?.string, type: part["type"]?.string ?? "application/octet-stream", size: part["size"]?.int ?? 0)
        }
        func addresses(_ key: String) -> [EmailAddress] {
            (try? object[key]?.decode([EmailAddress].self)) ?? []
        }
        return EmailDetail(
            summary: summary, cc: addresses("cc"), bcc: addresses("bcc"), replyTo: addresses("replyTo"),
            sentAt: try? object["sentAt"]?.decode(Date.self),
            messageId: (object["messageId"]?.array ?? []).compactMap(\.string),
            references: (object["references"]?.array ?? []).compactMap(\.string),
            textBody: plain, htmlBody: html, attachments: attachments
        )
    }

    /// A rough plain-text rendering, for messages with only an HTML body.
    static func plainText(fromHTML html: String) -> String {
        var text = ""
        var inTag = false
        for character in html {
            if character == "<" { inTag = true; continue }
            if character == ">" { inTag = false; continue }
            if !inTag { text.append(character) }
        }
        return text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: Changing emails

    private func update(_ patches: [String: JSONValue]) async throws {
        let response = try await call("Email/set", ["update": .object(patches)])
        if let (_, error) = response["notUpdated"]?.object?.first {
            throw JMAPError.notSaved(type: error["type"]?.string ?? "notUpdated", description: error["description"]?.string)
        }
    }

    public func setSeen(_ ids: [String], _ seen: Bool) async throws {
        try await update(Dictionary(ids.map { ($0, ["keywords/$seen": seen ? true : nil]) }, uniquingKeysWith: { a, _ in a }))
    }

    public func setFlagged(_ ids: [String], _ flagged: Bool) async throws {
        try await update(Dictionary(ids.map { ($0, ["keywords/$flagged": flagged ? true : nil]) }, uniquingKeysWith: { a, _ in a }))
    }

    /// Moves emails into `mailbox`, out of every other mailbox.
    public func move(_ ids: [String], to mailbox: String) async throws {
        try await update(Dictionary(ids.map { ($0, ["mailboxIds": JSONValue(set: [mailbox])]) }, uniquingKeysWith: { a, _ in a }))
    }

    /// Moves emails to the Trash, or destroys them if they are already there.
    public func delete(_ emails: [EmailSummary]) async throws {
        let trash = try await mailboxID(role: "trash")
        let inTrash = emails.filter { email in trash.map { email.mailboxIds[$0] == true } ?? true }.map(\.id)
        let elsewhere = emails.map(\.id).filter { !inTrash.contains($0) }
        if let trash, !elsewhere.isEmpty { try await move(elsewhere, to: trash) }
        if !inTrash.isEmpty {
            let response = try await call("Email/set", ["destroy": JSONValue(inTrash)])
            if let (_, error) = response["notDestroyed"]?.object?.first {
                throw JMAPError.notSaved(type: error["type"]?.string ?? "notDestroyed", description: error["description"]?.string)
            }
        }
    }

    // MARK: Sending

    private func identity() async throws -> (id: String, email: String, name: String) {
        let response = try await call("Identity/get", ["ids": nil])
        let session = try await currentSession()
        let identities = response["list"]?.array ?? []
        let chosen = identities.first { $0["email"]?.string?.lowercased() == session.username.lowercased() } ?? identities.first
        guard let chosen, let id = chosen["id"]?.string, let email = chosen["email"]?.string else {
            throw JMAPError.invalidResponse("the account has no identity to send from")
        }
        identityID = id
        return (id, email, chosen["name"]?.string ?? "")
    }

    /// Sends `draft` and files it in Sent. Returns the sent email's id.
    @discardableResult
    public func send(_ draft: Draft) async throws -> String {
        let me = try await identity()
        guard let drafts = try await mailboxID(role: "drafts"), let sent = try await mailboxID(role: "sent") else {
            throw JMAPError.invalidResponse("the account has no Drafts or Sent mailbox")
        }
        var email: [String: JSONValue] = [
            "mailboxIds": JSONValue(set: [drafts]),
            "keywords": JSONValue(set: ["$draft", "$seen"]),
            "from": [["name": me.name.isEmpty ? JSONValue.null : .string(me.name), "email": .string(me.email)]],
            "to": try JSONValue(encoding: draft.to),
            "subject": .string(draft.subject),
            "bodyValues": ["body": ["value": .string(draft.body)]],
            "textBody": [["partId": "body", "type": "text/plain"]],
        ]
        if !draft.cc.isEmpty { email["cc"] = try JSONValue(encoding: draft.cc) }
        if !draft.bcc.isEmpty { email["bcc"] = try JSONValue(encoding: draft.bcc) }
        if !draft.inReplyTo.isEmpty { email["inReplyTo"] = JSONValue(draft.inReplyTo) }
        if !draft.references.isEmpty { email["references"] = JSONValue(draft.references) }
        if !draft.attachments.isEmpty {
            email["attachments"] = .array(draft.attachments.map { attachment in
                ["blobId": .string(attachment.blobId), "type": .string(attachment.type),
                 "name": attachment.name.map(JSONValue.string) ?? .null, "disposition": "attachment"]
            })
        }

        let responses = try await call([
            ("Email/set", ["create": ["draft": .object(email)]], "e"),
            ("EmailSubmission/set", [
                "create": ["send": ["identityId": .string(me.id), "emailId": "#draft"]],
                "onSuccessUpdateEmail": ["#send": [
                    "mailboxIds/\(drafts)": nil, "mailboxIds/\(sent)": true, "keywords/$draft": nil,
                ]],
            ], "s"),
        ])
        let created = responses.first { $0.id == "e" }?.arguments
        if let error = created?["notCreated"]?["draft"] {
            throw JMAPError.notSaved(type: error["type"]?.string ?? "notCreated", description: error["description"]?.string)
        }
        guard let emailID = created?["created"]?["draft"]?["id"]?.string else {
            throw JMAPError.invalidResponse("the draft was not created")
        }
        let submission = responses.first { $0.name == "EmailSubmission/set" }?.arguments
        if let error = submission?["notCreated"]?["send"] {
            throw JMAPError.notSaved(type: error["type"]?.string ?? "notCreated", description: error["description"]?.string)
        }
        return emailID
    }

    // MARK: Blobs

    /// Uploads a file to attach to a draft.
    public func upload(_ data: Data, type: String, name: String?) async throws -> Attachment {
        let session = try await currentSession()
        let account = try await accountID()
        guard let url = URL(string: session.uploadUrl.replacingOccurrences(of: "{accountId}", with: Self.encode(account))) else {
            throw JMAPError.invalidResponse("bad uploadUrl")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(credentials.authorization, forHTTPHeaderField: "Authorization")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let response = try JSONDecoder().decode(JSONValue.self, from: try await perform(request))
        guard let blobId = response["blobId"]?.string else { throw JMAPError.invalidResponse("no blobId") }
        return Attachment(blobId: blobId, name: name, type: response["type"]?.string ?? type, size: response["size"]?.int ?? data.count)
    }

    /// Downloads an attachment's bytes.
    public func download(_ attachment: Attachment) async throws -> Data {
        let session = try await currentSession()
        let account = try await accountID()
        let path = session.downloadUrl
            .replacingOccurrences(of: "{accountId}", with: Self.encode(account))
            .replacingOccurrences(of: "{blobId}", with: Self.encode(attachment.blobId))
            .replacingOccurrences(of: "{name}", with: Self.encode(attachment.name ?? "attachment"))
            .replacingOccurrences(of: "{type}", with: Self.encode(attachment.type))
        guard let url = URL(string: path) else { throw JMAPError.invalidResponse("bad downloadUrl") }
        var request = URLRequest(url: url)
        request.setValue(credentials.authorization, forHTTPHeaderField: "Authorization")
        return try await perform(request)
    }

    static func encode(_ component: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return component.addingPercentEncoding(withAllowedCharacters: allowed) ?? component
    }
}
