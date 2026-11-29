import Testing
import MailCore
@testable import JMAP

final class Clock: @unchecked Sendable {
    var now: Int64 = 1_796_000_000
}

struct Fixture {
    let account: MailAccount
    let blobs: MemoryBlobStore
    let transport: RecordingTransport
    let clock: Clock

    init() throws {
        let clock = Clock()
        let counter = Counter()
        blobs = MemoryBlobStore()
        transport = RecordingTransport()
        self.clock = clock
        account = try MailAccount(
            db: SQLiteDatabase(), blobs: blobs, transport: transport, accountID: "acc1",
            address: "jane@example.com", senderAddresses: ["*@jane.dev"],
            environment: Environment(now: { clock.now }, randomID: { counter.next() })
        )
    }

    final class Counter: @unchecked Sendable {
        var value = 0
        func next() -> String {
            value += 1
            return "x\(value)"
        }
    }

    /// Sends a request with the given method calls and returns the method responses.
    func request(_ calls: [JSON], using: [String] = [Capability.core, Capability.mail, Capability.submission]) async throws -> [JSON] {
        let body: JSON = ["using": JSON(using), "methodCalls": .array(calls)]
        let (status, response) = await account.handle(requestBody: Array(body.serialized().utf8))
        #expect(status == 200, "\(response.serialized())")
        return response["methodResponses"]?.array ?? []
    }

    func call(_ name: String, _ arguments: [String: JSON]) async throws -> JSON {
        var arguments = arguments
        arguments["accountId"] = "acc1"
        let responses = try await request([[.string(name), .object(arguments), "c0"]])
        let response = try #require(responses.first)
        #expect(response.array?[0].string == name, "\(response.serialized())")
        return response.array?[1] ?? .null
    }

    func mailbox(_ role: String) throws -> String {
        try #require(try account.mailboxID(role: role))
    }
}

func message(subject: String, from: String = "alice@example.org", messageID: String, inReplyTo: String? = nil, body: String = "Hello there") -> [UInt8] {
    var lines = [
        "From: Alice <\(from)>",
        "To: jane@example.com",
        "Subject: \(subject)",
        "Date: Sun, 29 Nov 2026 10:00:00 +0000",
        "Message-ID: <\(messageID)>",
    ]
    if let inReplyTo { lines += ["In-Reply-To: <\(inReplyTo)>", "References: <\(inReplyTo)>"] }
    lines += ["Content-Type: text/plain; charset=utf-8", "", body, ""]
    return Array(lines.joined(separator: "\r\n").utf8)
}

@Suite struct JMAPRequestTests {
    @Test func echoAndErrors() async throws {
        let fixture = try Fixture()
        let responses = try await fixture.request([
            ["Core/echo", ["hello": "world"], "a"],
            ["Nope/get", ["accountId": "acc1"], "b"],
            ["Mailbox/get", ["accountId": "someone-else"], "c"],
        ])
        #expect(responses[0] == ["Core/echo", ["hello": "world"], "a"])
        #expect(responses[1].array?[1]["type"] == "unknownMethod")
        #expect(responses[2].array?[1]["type"] == "accountNotFound")

        let (status, problem) = await fixture.account.handle(requestBody: Array("{".utf8))
        #expect(status == 400)
        #expect(problem["type"] == "urn:ietf:params:jmap:error:notJSON")
        let (unknownStatus, unknown) = await fixture.account.handle(requestBody: Array(#"{"using":["urn:x"],"methodCalls":[]}"#.utf8))
        #expect(unknownStatus == 400)
        #expect(unknown["type"] == "urn:ietf:params:jmap:error:unknownCapability")
    }

    @Test func pointerEvaluation() {
        let value: JSON = ["list": [["id": "a", "emailIds": ["1", "2"]], ["id": "b", "emailIds": ["3"]]]]
        #expect(RequestProcessor.evaluatePointer("/list/*/emailIds", in: value) == ["1", "2", "3"])
        #expect(RequestProcessor.evaluatePointer("/list/1/id", in: value) == "b")
        #expect(RequestProcessor.evaluatePointer("/missing", in: value) == nil)
    }

    @Test func jsonRoundTrip() throws {
        let text = #"{"a":[1,-2.5,true,null,"x\né😀"],"b":{}}"#
        let value = try JSON.parse(text)
        #expect(value["a"]?.array?[4] == "x\né😀")
        #expect(try JSON.parse(value.serialized()) == value)
        #expect(throws: JSONParseError.self) { try JSON.parse("[1,]") }
    }
}

@Suite struct MailTests {
    @Test func defaultMailboxesAndIdentity() async throws {
        let fixture = try Fixture()
        let mailboxes = try await fixture.call("Mailbox/get", ["ids": nil])
        let roles = Set(mailboxes["list"]?.array?.compactMap { $0["role"]?.string } ?? [])
        #expect(roles == ["inbox", "drafts", "sent", "archive", "junk", "trash"])
        let identities = try await fixture.call("Identity/get", [:])
        #expect(identities["list"]?.array?.first?["email"] == "jane@example.com")
        #expect(identities["list"]?.array?.first?["mayDelete"] == false)
    }

    @Test func deliveryQueryAndGetWithBackReferences() async throws {
        let fixture = try Fixture()
        let inbox = try fixture.mailbox("inbox")
        try await fixture.account.deliver(message(subject: "First", messageID: "one@example.org"))
        fixture.clock.now += 60
        try await fixture.account.deliver(message(subject: "Re: First", messageID: "two@example.org", inReplyTo: "one@example.org", body: "Reply body"))
        fixture.clock.now += 60
        try await fixture.account.deliver(message(subject: "Unrelated", messageID: "three@example.org"))
        // A retried delivery is not stored twice.
        try await fixture.account.deliver(message(subject: "Unrelated", messageID: "three@example.org"))

        let responses = try await fixture.request([
            ["Email/query", ["accountId": "acc1", "filter": ["inMailbox": .string(inbox)], "sort": [["property": "receivedAt", "isAscending": false]], "collapseThreads": true, "calculateTotal": true], "q"],
            ["Email/get", ["accountId": "acc1", "#ids": ["resultOf": "q", "name": "Email/query", "path": "/ids"], "properties": ["subject", "threadId", "preview", "from"]], "g"],
            ["Thread/get", ["accountId": "acc1", "#ids": ["resultOf": "g", "name": "Email/get", "path": "/list/*/threadId"]], "t"],
        ])
        let query = responses[0].array![1]
        #expect(query["ids"]?.array?.count == 2)
        #expect(query["total"] == 2)
        let list = responses[1].array![1]["list"]!.array!
        #expect(list.map { $0["subject"]?.string } == ["Unrelated", "Re: First"])
        #expect(list[1]["preview"] == "Reply body")
        #expect(list[1]["from"] == [["name": "Alice", "email": "alice@example.org"]])
        let threads = responses[2].array![1]["list"]!.array!
        #expect(threads.map { $0["emailIds"]?.array?.count } == [1, 2])

        let mailboxes = try await fixture.call("Mailbox/get", ["ids": [.string(inbox)]])
        let counts = mailboxes["list"]!.array![0]
        #expect(counts["totalEmails"] == 3)
        #expect(counts["unreadEmails"] == 3)
        #expect(counts["totalThreads"] == 2)
    }

    @Test func sameSecondArrivalsKeepTheirOrder() async throws {
        let fixture = try Fixture()
        for index in 0..<5 {
            try await fixture.account.deliver(message(subject: "n\(index)", messageID: "same\(index)@example.org"))
        }
        let responses = try await fixture.request([
            ["Email/query", ["accountId": "acc1", "sort": [["property": "receivedAt", "isAscending": true]]], "q"],
            ["Email/get", ["accountId": "acc1", "#ids": ["resultOf": "q", "name": "Email/query", "path": "/ids"], "properties": ["subject"]], "g"],
        ])
        let subjects = responses[1].array![1]["list"]!.array!.compactMap { $0["subject"]?.string }
        #expect(subjects == ["n0", "n1", "n2", "n3", "n4"])
        let newestFirst = try await fixture.call("Email/query", [:])["ids"]!.array!
        #expect(newestFirst.first == responses[0].array![1]["ids"]!.array!.last)
    }

    @Test func bodyValuesAndHeaders() async throws {
        let fixture = try Fixture()
        let id = try await fixture.account.deliver(Array(MIMETestsMessage.raw.utf8))
        let result = try await fixture.call("Email/get", [
            "ids": [.string(id)],
            "properties": ["textBody", "htmlBody", "attachments", "bodyValues", "header:Subject:asText", "header:X-Custom", "hasAttachment"],
            "fetchTextBodyValues": true, "fetchHTMLBodyValues": true,
        ])
        let email = result["list"]!.array![0]
        #expect(email["header:Subject:asText"] == "Café")
        #expect(email["header:X-Custom"] == " value")
        #expect(email["hasAttachment"] == true)
        let textPart = email["textBody"]!.array![0]
        let partID = textPart["partId"]!.string!
        #expect(email["bodyValues"]?[partID]?["value"] == "Hello café\n")
        let attachment = email["attachments"]!.array![0]
        #expect(attachment["name"] == "report.pdf")
        let blob = try await fixture.account.blob(attachment["blobId"]!.string!)
        #expect(blob?.bytes == Array("%PDF-".utf8))
        #expect(blob?.type == "application/pdf")
    }

    @Test func keywordsMoveAndChanges() async throws {
        let fixture = try Fixture()
        let inbox = try fixture.mailbox("inbox"), archive = try fixture.mailbox("archive")
        let id = try await fixture.account.deliver(message(subject: "Hi", messageID: "k@example.org"))
        let state = try await fixture.call("Email/get", ["ids": [.string(id)], "properties": ["id"]])["state"]!.string!

        let set = try await fixture.call("Email/set", ["update": [
            .init(id): ["keywords/$seen": true, "mailboxIds/\(inbox)": nil, "mailboxIds/\(archive)": true],
        ]])
        #expect(set["updated"]?.object?.keys.contains(id) == true)

        let changes = try await fixture.call("Email/changes", ["sinceState": .string(state)])
        #expect(changes["updated"] == [.string(id)])
        let mailboxChanges = try await fixture.call("Mailbox/changes", ["sinceState": .string(state)])
        #expect(Set(mailboxChanges["updated"]?.strings ?? []) == [inbox, archive])

        let unread = try await fixture.call("Email/query", ["filter": ["notKeyword": "$seen"]])
        #expect(unread["ids"] == [])
        let archived = try await fixture.call("Email/query", ["filter": ["inMailbox": .string(archive)]])
        #expect(archived["ids"] == [.string(id)])

        // An email must stay in some mailbox.
        let invalid = try await fixture.call("Email/set", ["update": [.init(id): ["mailboxIds": [:]]]])
        #expect(invalid["notUpdated"]?[id]?["type"] == "invalidProperties")

        let destroyed = try await fixture.call("Email/set", ["destroy": [.string(id)]])
        #expect(destroyed["destroyed"] == [.string(id)])
        #expect(fixture.blobs.objects.isEmpty)
        let after = try await fixture.call("Email/changes", ["sinceState": .string(state)])
        #expect(after["destroyed"] == [.string(id)])
    }

    @Test func textSearchAndSnippets() async throws {
        let fixture = try Fixture()
        try await fixture.account.deliver(message(subject: "Quarterly report", messageID: "s1@x.org", body: "Numbers inside"))
        try await fixture.account.deliver(message(subject: "Lunch", from: "bob@x.org", messageID: "s2@x.org", body: "Pizza 100%"))
        let byText = try await fixture.call("Email/query", ["filter": ["text": "numbers"]])
        #expect(byText["ids"]?.array?.count == 1)
        let byFrom = try await fixture.call("Email/query", ["filter": ["from": "bob@"]])
        #expect(byFrom["ids"]?.array?.count == 1)
        let percent = try await fixture.call("Email/query", ["filter": ["body": "100%"]])
        #expect(percent["ids"]?.array?.count == 1)
        let or = try await fixture.call("Email/query", ["filter": ["operator": "OR", "conditions": [["subject": "lunch"], ["subject": "report"]]]])
        #expect(or["ids"]?.array?.count == 2)
        let not = try await fixture.call("Email/query", ["filter": ["operator": "NOT", "conditions": [["subject": "lunch"]]]])
        #expect(not["ids"]?.array?.count == 1)
        let snippets = try await fixture.call("SearchSnippet/get", ["filter": ["text": "report"], "emailIds": byText["ids"]!])
        #expect(snippets["list"]?.array?.first?["subject"] == "Quarterly <mark>report</mark>")
    }

    @Test func draftAndSubmission() async throws {
        let fixture = try Fixture()
        let drafts = try fixture.mailbox("drafts"), sent = try fixture.mailbox("sent")
        let identity = try await fixture.call("Identity/get", [:])["list"]!.array![0]["id"]!.string!
        let upload = try await fixture.account.upload(Array("attachment bytes".utf8), type: "text/plain")

        let responses = try await fixture.request([
            ["Email/set", ["accountId": "acc1", "create": ["d1": [
                "mailboxIds": [.init(drafts): true],
                "keywords": ["$draft": true, "$seen": true],
                "from": [["name": "Jane", "email": "jane@example.com"]],
                "to": [["name": "Bob", "email": "bob@example.org"]],
                "bcc": [["email": "secret@example.net"]],
                "subject": "Plans ✈",
                "bodyValues": ["t": ["value": "See you there.\n"]],
                "textBody": [["partId": "t", "type": "text/plain"]],
                "attachments": [["blobId": upload["blobId"]!, "name": "notes.txt", "type": "text/plain"]],
            ]]], "e"],
            ["EmailSubmission/set", ["accountId": "acc1",
                "create": ["s1": ["identityId": .string(identity), "emailId": "#d1"]],
                "onSuccessUpdateEmail": ["#s1": ["mailboxIds/\(drafts)": nil, "mailboxIds/\(sent)": true, "keywords/$draft": nil]],
            ], "s"],
        ])
        #expect(responses.map { $0.array?[0].string } == ["Email/set", "EmailSubmission/set", "Email/set"])
        let emailID = try #require(responses[0].array?[1]["created"]?["d1"]?["id"]?.string)
        #expect(responses[1].array?[1]["created"]?["s1"]?["undoStatus"] == "final")

        let sentMessage = try #require(fixture.transport.sent.first)
        #expect(sentMessage.from == "jane@example.com")
        #expect(sentMessage.recipients == ["bob@example.org", "secret@example.net"])
        let sentText = String(decoding: sentMessage.raw, as: UTF8.self)
        #expect(!sentText.contains("secret@example.net"))
        let parsed = MIMEPart.parse(sentMessage.raw)
        #expect(parsed.headers.decoded("subject") == "Plans ✈")
        #expect(MessageBodyStructure(parsed).attachments.first?.filename == "notes.txt")

        let email = try await fixture.call("Email/get", ["ids": [.string(emailID)], "properties": ["mailboxIds", "keywords", "bcc"]])["list"]!.array![0]
        #expect(email["mailboxIds"] == [.init(sent): true])
        #expect(email["keywords"] == ["$seen": true])
        // The stored copy keeps Bcc.
        #expect(email["bcc"] == [["name": nil, "email": "secret@example.net"]])
    }

    @Test func cannotSendAsSomeoneElse() async throws {
        let fixture = try Fixture()
        let drafts = try fixture.mailbox("drafts")
        let identity = try await fixture.call("Identity/get", [:])["list"]!.array![0]["id"]!.string!
        let responses = try await fixture.request([
            ["Email/set", ["accountId": "acc1", "create": ["d": [
                "mailboxIds": [.init(drafts): true],
                "from": [["email": "ceo@bank.example"]], "to": [["email": "bob@example.org"]],
                "bodyValues": ["t": ["value": "x"]], "textBody": [["partId": "t"]],
            ]]], "e"],
            ["EmailSubmission/set", ["accountId": "acc1", "create": ["s": ["identityId": .string(identity), "emailId": "#d"]]], "s"],
        ])
        #expect(responses[1].array?[1]["notCreated"]?["s"]?["type"] == "forbiddenFrom")
        #expect(fixture.transport.sent.isEmpty)

        // A wildcard sender domain allows an identity there.
        let created = try await fixture.call("Identity/set", ["create": ["i": ["email": "hello@jane.dev", "name": "Jane"]]])
        #expect(created["created"]?["i"] != nil)
        let refused = try await fixture.call("Identity/set", ["create": ["i": ["email": "x@other.dev"]]])
        #expect(refused["notCreated"]?["i"]?["type"] == "forbiddenFrom")
    }

    @Test func mailboxSet() async throws {
        let fixture = try Fixture()
        let created = try await fixture.call("Mailbox/set", ["create": [
            "p": ["name": "Projects"],
            "c": ["name": "Flaremail", "parentId": "#p"],
        ]])
        let parent = try #require(created["created"]?["p"]?["id"]?.string)
        let duplicate = try await fixture.call("Mailbox/set", ["create": ["d": ["name": "projects"]]])
        #expect(duplicate["notCreated"]?["d"]?["type"] == "alreadyExists")
        let hasChild = try await fixture.call("Mailbox/set", ["destroy": [.string(parent)]])
        #expect(hasChild["notDestroyed"]?[parent]?["type"] == "mailboxHasChild")
        let tree = try await fixture.call("Mailbox/query", ["filter": ["parentId": .string(parent)]])
        #expect(tree["ids"]?.array?.count == 1)
    }

    @Test func vacationResponse() async throws {
        let fixture = try Fixture()
        _ = try await fixture.call("VacationResponse/set", ["update": ["singleton": ["isEnabled": true, "subject": "Away", "textBody": "Back Monday"]]])
        try await fixture.account.deliver(message(subject: "Hello", messageID: "v1@example.org"))
        try await fixture.account.deliver(message(subject: "Again", messageID: "v2@example.org"))
        #expect(fixture.transport.sent.count == 1)
        let reply = MIMEPart.parse(fixture.transport.sent[0].raw)
        #expect(reply.headers["auto-submitted"] == "auto-replied")
        #expect(reply.headers["in-reply-to"] == "<v1@example.org>")
        #expect(fixture.transport.sent[0].recipients == ["alice@example.org"])
    }

    @Test func importAndParse() async throws {
        let fixture = try Fixture()
        let inbox = try fixture.mailbox("inbox")
        let upload = try await fixture.account.upload(message(subject: "Imported", messageID: "imp@x.org"), type: "message/rfc822")
        let parsed = try await fixture.call("Email/parse", ["blobIds": [upload["blobId"]!], "properties": ["subject"]])
        #expect(parsed["parsed"]?[upload["blobId"]!.string!]?["subject"] == "Imported")
        let imported = try await fixture.call("Email/import", ["emails": ["i": ["blobId": upload["blobId"]!, "mailboxIds": [.init(inbox): true], "keywords": ["$seen": true]]]])
        #expect(imported["created"]?["i"]?["id"] != nil)
    }
}

@Suite struct DirectoryTests {
    @Test func routing() throws {
        let directory = try Directory(db: SQLiteDatabase(), environment: Environment(now: { 1_000 }, randomID: { "r" }))
        _ = try directory.addDomain("Example.com")
        let hash = Directory.PasswordHash(hash: "h", salt: "s", iterations: 1)
        let jane = try directory.createAccount(address: "Jane@example.com", name: "Jane", password: hash, quotaBytes: 0)
        #expect(jane.address == "jane@example.com")
        #expect(throws: Directory.DirectoryError.self) {
            try directory.createAccount(address: "x@other.com", name: "", password: hash, quotaBytes: 0)
        }
        try directory.addAlias("hello@example.com", target: "jane@example.com")
        #expect(try directory.resolve("JANE+news@example.com")?.account.address == "jane@example.com")
        #expect(try directory.resolve("hello@example.com")?.account.address == "jane@example.com")
        #expect(try directory.resolve("nobody@example.com") == nil)
        #expect(try directory.resolve("jane@other.com") == nil)
        try directory.addAlias("*@example.com", target: "jane@example.com")
        #expect(try directory.resolve("nobody@example.com")?.account.address == "jane@example.com")
        #expect(try directory.senderAddresses("jane@example.com").sorted() == ["*@example.com", "hello@example.com"])
    }

    @Test func tokens() throws {
        let clock = Clock()
        clock.now = 1_000
        let directory = try Directory(db: SQLiteDatabase(), environment: Environment(now: { clock.now }, randomID: { "r" }))
        _ = try directory.addDomain("example.com")
        _ = try directory.createAccount(address: "a@example.com", name: "", password: .init(hash: "h", salt: "s", iterations: 1), quotaBytes: 0)
        try directory.addToken(hash: "abc", address: "a@example.com", label: "cli", expiresAt: 2_000)
        #expect(try directory.tokenOwner(hash: "abc") == "a@example.com")
        clock.now = 3_000
        #expect(try directory.tokenOwner(hash: "abc") == nil)
    }
}

enum MIMETestsMessage {
    static let raw = """
        From: Alice <alice@example.com>\r
        To: jane@example.com\r
        Subject: =?UTF-8?Q?Caf=C3=A9?=\r
        X-Custom: value\r
        Message-ID: <mime@example.com>\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="outer"\r
        \r
        --outer\r
        Content-Type: multipart/alternative; boundary=inner\r
        \r
        --inner\r
        Content-Type: text/plain; charset=utf-8\r
        Content-Transfer-Encoding: quoted-printable\r
        \r
        Hello caf=C3=A9\r
        \r
        --inner\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <p>Hello <b>café</b></p>\r
        --inner--\r
        --outer\r
        Content-Type: application/pdf; name=report.pdf\r
        Content-Disposition: attachment; filename=report.pdf\r
        Content-Transfer-Encoding: base64\r
        \r
        JVBERi0=\r
        --outer--\r

        """
}
