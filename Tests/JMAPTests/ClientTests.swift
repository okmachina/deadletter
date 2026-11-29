import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import FlareMailKit
import JMAP
import MailCore

/// Answers FlareMailKit's HTTP requests with the real JMAP server code, the
/// way the worker's routes do, without a network.
final class InProcessServer: HTTPTransport, @unchecked Sendable {
    let fixture: Fixture
    let authorization = "Basic " + Data("jane@example.com:secret password".utf8).base64EncodedString()
    let base = "https://mail.test"

    init() throws {
        fixture = try Fixture()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        func respond(_ status: Int, _ body: Data, type: String = "application/json") -> (Data, HTTPURLResponse) {
            (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!)
        }
        guard request.value(forHTTPHeaderField: "Authorization") == authorization else {
            return respond(401, Data(#"{"detail":"Authentication required"}"#.utf8))
        }
        let account = fixture.account
        let segments = url.path.split(separator: "/").map(String.init)
        switch (request.httpMethod ?? "GET", url.path) {
        case ("GET", "/.well-known/jmap"):
            let session = Session.object(username: "jane@example.com", accountID: account.accountID, baseURL: base)
            return respond(200, Data(session.serialized().utf8))
        case ("POST", "/jmap/api"):
            let (status, body) = await account.handle(requestBody: Array(request.httpBody ?? Data()))
            return respond(status, Data(body.serialized().utf8))
        default:
            break
        }
        if segments.count == 3, segments[0] == "jmap", segments[1] == "upload", segments[2] == account.accountID {
            let result = try await account.upload(Array(request.httpBody ?? Data()), type: request.value(forHTTPHeaderField: "Content-Type"))
            return respond(201, Data(result.serialized().utf8))
        }
        if segments.count >= 4, segments[0] == "jmap", segments[1] == "download", segments[2] == account.accountID,
           let blob = try await account.blob(segments[3]) {
            return respond(200, Data(blob.bytes), type: blob.type ?? "application/octet-stream")
        }
        return respond(404, Data(#"{"detail":"Not Found"}"#.utf8))
    }
}

@Suite struct ClientTests {
    let server: InProcessServer
    let client: JMAPClient

    init() throws {
        server = try InProcessServer()
        client = JMAPClient(
            server: URL(string: "https://mail.test")!,
            credentials: .password(username: "jane@example.com", password: "secret password"),
            transport: server
        )
    }

    @Test func connectsAndRejectsBadCredentials() async throws {
        let session = try await client.connect()
        #expect(session.username == "jane@example.com")
        #expect(session.mailAccountID == "acc1")

        let wrong = JMAPClient(server: URL(string: "https://mail.test")!, credentials: .token("fm_nope"), transport: server)
        await #expect(throws: JMAPError.unauthorized) { try await wrong.connect() }
    }

    @Test func listsMailboxesInConventionalOrder() async throws {
        let mailboxes = try await client.mailboxes()
        #expect(mailboxes.map(\.role) == ["inbox", "drafts", "sent", "archive", "junk", "trash"])
    }

    @Test func pagesAndReadsMail() async throws {
        for index in 0..<5 {
            try await server.fixture.account.deliver(message(subject: "Message \(index)", messageID: "c\(index)@example.org"))
        }
        let inbox = try #require(try await client.mailboxID(role: "inbox"))
        let first = try await client.emails(in: inbox, limit: 3)
        #expect(first.emails.map(\.subject) == ["Message 4", "Message 3", "Message 2"])
        #expect(first.total == 5)
        #expect(first.hasMore)
        let second = try await client.emails(in: inbox, position: 3, limit: 3)
        #expect(second.emails.map(\.subject) == ["Message 1", "Message 0"])
        #expect(!second.hasMore)

        let detail = try await client.email(first.emails[0].id)
        #expect(detail.textBody.contains("Hello there"))
        #expect(detail.summary.from?.first == EmailAddress(name: "Alice", email: "alice@example.org"))
        #expect(detail.messageId == ["c4@example.org"])

        let found = try await client.emails(in: nil, search: "message 3")
        #expect(found.emails.map(\.subject) == ["Message 3"])
    }

    @Test func marksMovesAndDeletes() async throws {
        try await server.fixture.account.deliver(message(subject: "Keep or toss", messageID: "k@example.org"))
        let inbox = try #require(try await client.mailboxID(role: "inbox"))
        let archive = try #require(try await client.mailboxID(role: "archive"))
        let trash = try #require(try await client.mailboxID(role: "trash"))
        var email = try #require(try await client.emails(in: inbox).emails.first)
        #expect(!email.isSeen)

        try await client.setSeen([email.id], true)
        try await client.setFlagged([email.id], true)
        email = try #require(try await client.emails(in: inbox).emails.first)
        #expect(email.isSeen && email.isFlagged)
        let unread = try await client.mailboxes().first { $0.role == "inbox" }?.unreadEmails
        #expect(unread == 0)

        try await client.move([email.id], to: archive)
        #expect(try await client.emails(in: inbox).emails.isEmpty)
        email = try #require(try await client.emails(in: archive).emails.first)

        try await client.delete([email])
        email = try #require(try await client.emails(in: trash).emails.first)
        try await client.delete([email])
        #expect(try await client.emails(in: nil).emails.isEmpty)
    }

    @Test func sendsWithAttachmentsAndFilesInSent() async throws {
        let attachment = try await client.upload(Data("notes".utf8), type: "text/plain", name: "notes.txt")
        var draft = Draft(to: [EmailAddress(name: "Bob", email: "bob@example.org")], subject: "Plans", body: "See attached.")
        draft.attachments = [attachment]
        let id = try await client.send(draft)

        let sent = try #require(server.fixture.transport.sent.first)
        #expect(sent.recipients == ["bob@example.org"])
        let parsed = MIMEPart.parse(sent.raw)
        #expect(parsed.headers.decoded("subject") == "Plans")
        #expect(MessageBodyStructure(parsed).attachments.first?.filename == "notes.txt")

        let sentBox = try #require(try await client.mailboxID(role: "sent"))
        let filed = try await client.emails(in: sentBox).emails
        #expect(filed.map(\.id) == [id])
        #expect(filed.first?.isDraft == false)

        let detail = try await client.email(id)
        let downloaded = try await client.download(try #require(detail.attachments.first))
        #expect(downloaded == Data("notes".utf8))
    }

    @Test func repliesQuoteAndThread() async throws {
        try await server.fixture.account.deliver(message(subject: "Lunch?", messageID: "lunch@example.org", body: "Noon?"))
        let summary = try #require(try await client.emails(in: nil).emails.first)
        let original = try await client.email(summary.id)
        let reply = Draft.reply(to: original)
        #expect(reply.subject == "Re: Lunch?")
        #expect(reply.to == [EmailAddress(name: "Alice", email: "alice@example.org")])
        #expect(reply.inReplyTo == ["lunch@example.org"])
        #expect(reply.body.contains("> Noon?"))

        let id = try await client.send(reply)
        let sent = try await client.emails(in: nil).emails
        #expect(sent.first { $0.id == id }?.threadId == summary.threadId)
    }
}
