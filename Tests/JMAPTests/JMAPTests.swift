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

    @Test func ftsSearchFindsByWordAndPrefix() async throws {
        // FTS5 word-prefix semantics (see FTSSearch): a term matches when
        // it is a prefix of a word, not a substring anywhere.
        let fixture = try Fixture()
        try await fixture.account.deliver(message(subject: "Quarterly report", messageID: "fts-1@x.org", body: "Numbers inside"))
        try await fixture.account.deliver(message(subject: "Lunch", from: "bob@x.org", messageID: "fts-2@x.org", body: "Pizza 100%"))
        try await fixture.account.deliver(message(subject: "Hello", messageID: "fts-3@x.org", body: "Hello there"))

        let byWord = try await fixture.call("Email/query", ["filter": ["text": "report"]])
        #expect(byWord["ids"]?.array?.count == 1)
        let byBody = try await fixture.call("Email/query", ["filter": ["body": "numbers"]])
        #expect(byBody["ids"]?.array?.count == 1)
        let byAddress = try await fixture.call("Email/query", ["filter": ["text": "bob"]])
        #expect(byAddress["ids"]?.array?.count == 1)
        // Prefix, not substring: "rep" matches "report", "eport" does not.
        let byPrefix = try await fixture.call("Email/query", ["filter": ["text": "rep"]])
        #expect(byPrefix["ids"]?.array?.count == 1)
        let byMidWord = try await fixture.call("Email/query", ["filter": ["text": "eport"]])
        #expect(byMidWord["ids"]?.array?.isEmpty == true)
        // Several words AND together; one missing word matches nothing.
        let multi = try await fixture.call("Email/query", ["filter": ["text": "quarterly numbers"]])
        #expect(multi["ids"]?.array?.count == 1)
        let multiMiss = try await fixture.call("Email/query", ["filter": ["text": "quarterly pizza"]])
        #expect(multiMiss["ids"]?.array?.isEmpty == true)
        // Punctuation only has no words and matches nothing; "100%" still works.
        let punct = try await fixture.call("Email/query", ["filter": ["text": "!!!"]])
        #expect(punct["ids"]?.array?.isEmpty == true)
        let percent = try await fixture.call("Email/query", ["filter": ["body": "100%"]])
        #expect(percent["ids"]?.array?.count == 1)
        // Case-insensitive.
        let upper = try await fixture.call("Email/query", ["filter": ["text": "REPORT"]])
        #expect(upper["ids"]?.array?.count == 1)
        // NOT and OR around a text condition (the MATCH lives in a
        // subquery, so these work — a bare MATCH under NOT/OR would not).
        let not = try await fixture.call("Email/query", ["filter": ["operator": "NOT", "conditions": [["text": "pizza"]]]])
        #expect(not["ids"]?.array?.count == 2)
        let or = try await fixture.call("Email/query", ["filter": ["operator": "OR", "conditions": [["text": "pizza"], ["text": "hello"]]]])
        #expect(or["ids"]?.array?.count == 2)
        // A text condition AND-ed with a non-text condition.
        let inbox = try fixture.mailbox("inbox")
        let and = try await fixture.call("Email/query", ["filter": ["operator": "AND", "conditions": [["text": "pizza"], ["inMailbox": .string(inbox)]]]])
        #expect(and["ids"]?.array?.count == 1)
    }

    @Test func ftsIndexFollowsIngestAndDestroy() async throws {
        let fixture = try Fixture()
        let id = try await fixture.account.deliver(message(subject: "Indexed", messageID: "fts-idx@x.org", body: "findable words"))
        // The insert trigger indexed the row.
        let indexed = try fixture.account.db.execute("SELECT id FROM emails_fts WHERE emails_fts MATCH 'findable'")
        #expect(indexed.compactMap { $0["id"]?.text } == [id])
        // Moving mailboxes and changing keywords leaves the index alone.
        let inbox = try fixture.mailbox("inbox"), archive = try fixture.mailbox("archive")
        _ = try await fixture.call("Email/set", ["update": [.init(id): ["mailboxIds/\(inbox)": nil, "mailboxIds/\(archive)": true, "keywords/$seen": true]]])
        let still = try fixture.account.db.execute("SELECT id FROM emails_fts WHERE emails_fts MATCH 'findable'")
        #expect(still.compactMap { $0["id"]?.text } == [id])
        // Destroying drops the index row (search is nulled).
        _ = try await fixture.call("Email/set", ["destroy": [.string(id)]])
        let gone = try fixture.account.db.execute("SELECT id FROM emails_fts WHERE emails_fts MATCH 'findable'")
        #expect(gone.isEmpty)
        let goneByQuery = try await fixture.call("Email/query", ["filter": ["text": "findable"]])
        #expect(goneByQuery["ids"]?.array?.isEmpty == true)
    }

    @Test func ftsRelevanceSort() async throws {
        let fixture = try Fixture()
        // Same subject; A repeats the term, B says it once, C not at all.
        let a = try await fixture.account.deliver(message(subject: "Fruit", messageID: "fts-r1@x.org", body: "apple apple apple"))
        let b = try await fixture.account.deliver(message(subject: "Fruit", messageID: "fts-r2@x.org", body: "apple"))
        let c = try await fixture.account.deliver(message(subject: "Fruit", messageID: "fts-r3@x.org", body: "orange"))
        let ranked = try await fixture.call("Email/query", ["filter": ["text": "apple"], "sort": [["property": "relevance"]]])
        #expect(ranked["ids"]?.array?.compactMap { $0.string } == [a, b])
        // Relevance with no text filter has nothing to rank by.
        let responses = try await fixture.request([
            ["Email/query", ["accountId": "acc1", "sort": [["property": "relevance"]]], "q"],
        ])
        #expect(responses[0].array?[0].string == "error")
        #expect(responses[0].array?[1]["type"] == "unsupportedSort")
        _ = c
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

@Suite struct QueryChangesTests {
    @Test func emailQueryChangesBasic() async throws {
        let fixture = try Fixture()
        let inbox = try fixture.mailbox("inbox"), archive = try fixture.mailbox("archive")
        let s0 = fixture.account.state

        let a = try await fixture.account.deliver(message(subject: "First", messageID: "qc-a@x.org"))
        let s1 = fixture.account.state
        let b = try await fixture.account.deliver(message(subject: "Second", messageID: "qc-b@x.org"))
        let s2 = fixture.account.state

        // B arrived after s1; A is unchanged since s0.
        let sinceS1 = try await fixture.call("Email/queryChanges", ["sinceQueryState": .string(s1)])
        #expect(Set(sinceS1["added"]?.strings ?? []) == [b])
        #expect(sinceS1["removed"]?.array?.isEmpty == true)
        #expect(sinceS1["total"] == 2)
        #expect(sinceS1["newState"] == .string(s2))
        #expect(sinceS1["hasMoreChanges"] == false)
        let sinceS0 = try await fixture.call("Email/queryChanges", ["sinceQueryState": "0"])
        #expect(Set(sinceS0["added"]?.strings ?? []) == [a, b])

        // Move A to Archive and destroy B.
        _ = try await fixture.call("Email/set", ["update": [
            .init(a): ["mailboxIds/\(inbox)": nil, "mailboxIds/\(archive)": true, "keywords/$seen": true],
        ]])
        _ = try await fixture.call("Email/set", ["destroy": [.string(b)]])

        // From s2, in the Inbox both are gone; overall only B is gone.
        let inboxChanges = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s2), "filter": ["inMailbox": .string(inbox)],
        ])
        #expect(Set(inboxChanges["removed"]?.strings ?? []) == [a, b])
        #expect(inboxChanges["total"] == 0)
        let allChanges = try await fixture.call("Email/queryChanges", ["sinceQueryState": .string(s2)])
        #expect(Set(allChanges["removed"]?.strings ?? []) == [b])
        #expect(allChanges["total"] == 1)
        // B was created and destroyed after s1: net, nothing changed.
        let netS1 = try await fixture.call("Email/queryChanges", ["sinceQueryState": .string(s1)])
        #expect(netS1["added"]?.array?.isEmpty == true)
        #expect(netS1["removed"]?.array?.isEmpty == true)
        #expect(netS1["total"] == 1)
        _ = s0
    }

    @Test func emailQueryChangesMembershipChangeRemoval() async throws {
        // The case a created/destroyed approximation misses: an email that
        // leaves a filtered mailbox without being destroyed.
        let fixture = try Fixture()
        let inbox = try fixture.mailbox("inbox"), archive = try fixture.mailbox("archive")
        let a = try await fixture.account.deliver(message(subject: "Mover", messageID: "qc-m@x.org"))
        let s0 = fixture.account.state

        let archived = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s0), "filter": ["inMailbox": .string(archive)],
        ])
        #expect(archived["added"]?.array?.isEmpty == true)

        _ = try await fixture.call("Email/set", ["update": [
            .init(a): ["mailboxIds/\(inbox)": nil, "mailboxIds/\(archive)": true],
        ]])
        let movedIn = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s0), "filter": ["inMailbox": .string(archive)],
        ])
        #expect(movedIn["added"] == [.string(a)])
        let s1 = fixture.account.state

        _ = try await fixture.call("Email/set", ["update": [
            .init(a): ["mailboxIds/\(archive)": nil, "mailboxIds/\(inbox)": true],
        ]])
        let movedOut = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s1), "filter": ["inMailbox": .string(archive)],
        ])
        #expect(movedOut["removed"] == [.string(a)])
        #expect(movedOut["total"] == 0)
    }

    @Test func emailQueryChangesKeywordAndTextFilters() async throws {
        let fixture = try Fixture()
        let a = try await fixture.account.deliver(
            message(subject: "Quarterly report", messageID: "qc-t@x.org", body: "Numbers inside")
        )
        let s0 = fixture.account.state

        // A text match survives destroy: the snapshot keeps `search`.
        _ = try await fixture.call("Email/set", ["destroy": [.string(a)]])
        let textChanges = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s0), "filter": ["text": "report"],
        ])
        #expect(textChanges["removed"] == [.string(a)])
        #expect(textChanges["total"] == 0)

        // Keyword membership flips both ways.
        let b = try await fixture.account.deliver(message(subject: "Flagged", messageID: "qc-k@x.org"))
        let s1 = fixture.account.state
        _ = try await fixture.call("Email/set", ["update": [.init(b): ["keywords/$flagged": true]]])
        let flagged = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s1), "filter": ["hasKeyword": "$flagged"],
        ])
        #expect(flagged["added"] == [.string(b)])
        let s2 = fixture.account.state
        _ = try await fixture.call("Email/set", ["update": [.init(b): ["keywords/$flagged": nil]]])
        let unflagged = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s2), "filter": ["hasKeyword": "$flagged"],
        ])
        #expect(unflagged["removed"] == [.string(b)])
    }

    @Test func emailQueryChangesMaxChangesAndNoSplit() async throws {
        let fixture = try Fixture()
        let inbox = try fixture.mailbox("inbox"), archive = try fixture.mailbox("archive")
        let s0 = fixture.account.state
        let a = try await fixture.account.deliver(message(subject: "One", messageID: "qc-1@x.org"))
        let b = try await fixture.account.deliver(message(subject: "Two", messageID: "qc-2@x.org"))
        let c = try await fixture.account.deliver(message(subject: "Three", messageID: "qc-3@x.org"))

        let page1 = try await fixture.call("Email/queryChanges", ["sinceQueryState": .string(s0), "maxChanges": 2])
        #expect(page1["added"] == [.string(a), .string(b)])
        #expect(page1["hasMoreChanges"] == true)
        let newState = try #require(page1["newState"]?.string)
        let page2 = try await fixture.call("Email/queryChanges", ["sinceQueryState": .string(newState)])
        #expect(page2["added"] == [.string(c)])
        #expect(page2["hasMoreChanges"] == false)

        // One Email/set moves both A and B at a single modseq: maxChanges=1
        // must not split them — both are reported, with hasMoreChanges false.
        let s1 = fixture.account.state
        _ = try await fixture.call("Email/set", ["update": [
            .init(a): ["mailboxIds/\(inbox)": nil, "mailboxIds/\(archive)": true],
            .init(b): ["mailboxIds/\(inbox)": nil, "mailboxIds/\(archive)": true],
        ]])
        let moved = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s1), "filter": ["inMailbox": .string(inbox)], "maxChanges": 1,
        ])
        #expect(Set(moved["removed"]?.strings ?? []) == [a, b])
        #expect(moved["hasMoreChanges"] == false)
    }

    @Test func emailQueryChangesCollapseThreads() async throws {
        let fixture = try Fixture()
        let s0 = fixture.account.state
        let a = try await fixture.account.deliver(message(subject: "First", messageID: "qc-c1@x.org"))
        let b = try await fixture.account.deliver(
            message(subject: "Re: First", messageID: "qc-c2@x.org", inReplyTo: "qc-c1@x.org", body: "Reply")
        )
        let c = try await fixture.account.deliver(message(subject: "Other", messageID: "qc-c3@x.org"))

        // Collapsed: the reply B represents its thread, C its own.
        let collapsed = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s0), "collapseThreads": true,
        ])
        #expect(Set(collapsed["added"]?.strings ?? []) == [b, c])
        #expect(collapsed["total"] == 2)
        let s1 = fixture.account.state

        // Destroying the representative promotes A in its place.
        _ = try await fixture.call("Email/set", ["destroy": [.string(b)]])
        let promoted = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s1), "collapseThreads": true,
        ])
        #expect(promoted["added"] == [.string(a)])
        #expect(promoted["removed"] == [.string(b)])
        #expect(promoted["total"] == 2)
    }

    @Test func emailQueryChangesTextFilterPrefixAndCollapse() async throws {
        // The Swift mirror must agree with the FTS MATCH, including prefix
        // matching, at an old state — and under collapseThreads, where it
        // also has to reproduce the SQL order.
        let fixture = try Fixture()
        let a = try await fixture.account.deliver(message(subject: "First report", messageID: "fts-qc1@x.org", body: "Numbers"))
        let s0 = fixture.account.state
        let b = try await fixture.account.deliver(
            message(subject: "Re: First report", messageID: "fts-qc2@x.org", inReplyTo: "fts-qc1@x.org", body: "More numbers")
        )

        // A mid-word substring matches nothing, live or at an old state.
        let midWord = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s0), "filter": ["text": "eport"],
        ])
        #expect(midWord["added"]?.array?.isEmpty == true)
        #expect(midWord["total"] == 0)

        // A prefix filter matches both; collapsed, the reply B represents
        // the thread now and A represented it at s0.
        let collapsed = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": .string(s0), "filter": ["text": "rep"], "collapseThreads": true,
        ])
        #expect(collapsed["added"] == [.string(b)])
        #expect(collapsed["removed"] == [.string(a)])
        #expect(collapsed["total"] == 1)
        _ = a
    }

    @Test func emailQueryChangesRelevanceSortNeedsNoCollapse() async throws {
        // Relevance is a bm25 rank over the FTS index, which only holds
        // current text: the mirror cannot reproduce it at an old state,
        // so collapseThreads + relevance fails loudly.
        let fixture = try Fixture()
        _ = try await fixture.account.deliver(message(subject: "Report", messageID: "fts-rs@x.org", body: "numbers"))
        let responses = try await fixture.request([
            ["Email/queryChanges", ["accountId": "acc1", "sinceQueryState": "0", "filter": ["text": "report"],
             "sort": [["property": "relevance"]], "collapseThreads": true], "c"],
        ])
        #expect(responses[0].array?[0].string == "error")
        #expect(responses[0].array?[1]["type"] == "unsupportedSort")
        // Without collapseThreads the same call works: the order is
        // irrelevant to the added/removed sets.
        let ok = try await fixture.call("Email/queryChanges", [
            "sinceQueryState": "0", "filter": ["text": "report"], "sort": [["property": "relevance"]],
        ])
        #expect(ok["added"]?.array?.count == 1)
    }

    @Test func emailQueryChangesCannotCalculate() async throws {
        let fixture = try Fixture()
        _ = try await fixture.account.deliver(message(subject: "Hi", messageID: "qc-e@x.org"))
        for since in ["999999", "-1", "not-a-state"] {
            let responses = try await fixture.request([
                ["Email/queryChanges", ["accountId": "acc1", "sinceQueryState": .string(since)], "c"],
            ])
            #expect(responses[0].array?[0].string == "error", "\(since): \(responses)")
            #expect(responses[0].array?[1]["type"] == "cannotCalculateChanges")
        }
        // Missing sinceQueryState is invalidArguments, not cannotCalculate.
        let missing = try await fixture.request([
            ["Email/queryChanges", ["accountId": "acc1"], "c"],
        ])
        #expect(missing[0].array?[1]["type"] == "invalidArguments")
    }

    @Test func emailFilterEvaluatorAgreesWithQuery() async throws {
        let fixture = try Fixture()
        let inbox = try fixture.mailbox("inbox")
        let a = try await fixture.account.deliver(message(subject: "Alpha", messageID: "qc-f1@x.org", body: "hello world"))
        let b = try await fixture.account.deliver(
            message(subject: "Re: Alpha", messageID: "qc-f2@x.org", inReplyTo: "qc-f1@x.org", body: "reply here")
        )
        let c = try await fixture.account.deliver(
            message(subject: "Beta", from: "bob@x.org", messageID: "qc-f3@x.org", body: "Pizza 100%")
        )
        _ = try await fixture.call("Email/set", ["update": [.init(a): ["keywords/$seen": true]]])
        let since = Int64(fixture.account.state) ?? 0

        let filters: [JSON] = [
            ["inMailbox": .string(inbox)],
            ["hasKeyword": "$seen"],
            ["notKeyword": "$seen"],
            ["text": "pizza"],
            ["text": "rep"],
            ["text": "eport"],
            ["text": "hello world"],
            ["text": "!!!"],
            ["operator": "NOT", "conditions": [["text": "pizza"]]],
            ["operator": "OR", "conditions": [["text": "pizza"], ["text": "hello"]]],
            ["operator": "AND", "conditions": [["text": "pizza"], ["inMailbox": .string(inbox)]]],
            ["subject": "alpha"],
            ["from": "bob@"],
            ["operator": "OR", "conditions": [["subject": "beta"], ["subject": "alpha"]]],
            ["operator": "NOT", "conditions": [["subject": "beta"]]],
            ["before": "2026-11-29T00:00:00Z"],
            ["after": "2026-12-01T00:00:00Z"],
            ["minSize": 100000],
            ["hasAttachment": false],
            ["header": ["Message-ID", "qc-f1@x.org"]],
            ["allInThreadHaveKeyword": "$seen"],
            ["someInThreadHaveKeyword": "$seen"],
            ["noneInThreadHaveKeyword": "$seen"],
        ]
        let allIDs = try await fixture.call("Email/query", [:])["ids"]!.array!.compactMap { $0.string }
        for filter in filters {
            let queried = try await fixture.call("Email/query", ["filter": filter])["ids"]!.array!.compactMap { $0.string }
            var evaluated: [String] = []
            for id in allIDs {
                guard let view = try fixture.account.emailView(id: id) else { continue }
                if try fixture.account.emailMatchesFilter(filter, view, since: since) { evaluated.append(id) }
            }
            #expect(Set(queried) == Set(evaluated), "filter \(filter.serialized()): query \(queried) vs evaluator \(evaluated)")
        }
        _ = b
        _ = c
    }

    @Test func mailboxQueryChanges() async throws {
        let fixture = try Fixture()
        // The initial mailboxes are journaled, so state "0" reconstructs.
        let fromZero = try await fixture.call("Mailbox/queryChanges", ["sinceQueryState": "0"])
        #expect(fromZero["added"]?.array?.count == 6)
        #expect(fromZero["total"] == 6)

        let s0 = fixture.account.state
        let created = try await fixture.call("Mailbox/set", ["create": ["p": ["name": "Projects"]]])
        let project = try #require(created["created"]?["p"]?["id"]?.string)
        let added = try await fixture.call("Mailbox/queryChanges", ["sinceQueryState": .string(s0)])
        #expect(added["added"] == [.string(project)])
        #expect(added["total"] == 7)
        let s1 = fixture.account.state

        // A rename flips filter membership via the snapshot, not the row.
        _ = try await fixture.call("Mailbox/set", ["update": [.init(project): ["name": "Work"]]])
        let renamedIn = try await fixture.call("Mailbox/queryChanges", [
            "sinceQueryState": .string(s1), "filter": ["name": "work"],
        ])
        #expect(renamedIn["added"] == [.string(project)])
        let renamedOut = try await fixture.call("Mailbox/queryChanges", [
            "sinceQueryState": .string(s1), "filter": ["name": "projects"],
        ])
        #expect(renamedOut["removed"] == [.string(project)])

        // Destroyed after s1: gone from s1's view, net nothing from s0.
        let s2 = fixture.account.state
        _ = try await fixture.call("Mailbox/set", ["destroy": [.string(project)]])
        let destroyed = try await fixture.call("Mailbox/queryChanges", ["sinceQueryState": .string(s2)])
        #expect(destroyed["removed"] == [.string(project)])
        let net = try await fixture.call("Mailbox/queryChanges", ["sinceQueryState": .string(s0)])
        #expect(net["added"]?.array?.isEmpty == true)
        #expect(net["removed"]?.array?.isEmpty == true)

        // An untouched filter sees nothing.
        let untouched = try await fixture.call("Mailbox/queryChanges", [
            "sinceQueryState": .string(s0), "filter": ["role": "inbox"],
        ])
        #expect(untouched["added"]?.array?.isEmpty == true)
        #expect(untouched["removed"]?.array?.isEmpty == true)
        #expect(untouched["total"] == 1)
    }

    @Test func submissionQueryChanges() async throws {
        let fixture = try Fixture()
        let drafts = try fixture.mailbox("drafts")
        let identity = try await fixture.call("Identity/get", [:])["list"]!.array![0]["id"]!.string!
        let s0 = fixture.account.state
        let responses = try await fixture.request([
            ["Email/set", ["accountId": "acc1", "create": ["d": [
                "mailboxIds": [.init(drafts): true],
                "from": [["email": "jane@example.com"]], "to": [["email": "bob@example.org"]],
                "subject": "To send",
                "bodyValues": ["t": ["value": "x"]], "textBody": [["partId": "t"]],
            ]]], "e"],
            ["EmailSubmission/set", ["accountId": "acc1",
                "create": ["s": ["identityId": .string(identity), "emailId": "#d"]]], "s"],
        ])
        let submission = try #require(responses[1].array?[1]["created"]?["s"]?["id"]?.string)
        let added = try await fixture.call("EmailSubmission/queryChanges", ["sinceQueryState": .string(s0)])
        #expect(added["added"] == [.string(submission)])
        #expect(added["total"] == 1)
        let filtered = try await fixture.call("EmailSubmission/queryChanges", [
            "sinceQueryState": .string(s0), "filter": ["undoStatus": "final"],
        ])
        #expect(filtered["added"] == [.string(submission)])

        let s1 = fixture.account.state
        _ = try await fixture.call("EmailSubmission/set", ["destroy": [.string(submission)]])
        let destroyed = try await fixture.call("EmailSubmission/queryChanges", ["sinceQueryState": .string(s1)])
        #expect(destroyed["removed"] == [.string(submission)])
        let net = try await fixture.call("EmailSubmission/queryChanges", ["sinceQueryState": .string(s0)])
        #expect(net["added"]?.array?.isEmpty == true)
        #expect(net["removed"]?.array?.isEmpty == true)
    }

    @Test func queryResponsesAdvertiseCanCalculateChanges() async throws {
        let fixture = try Fixture()
        _ = try await fixture.account.deliver(message(subject: "Hi", messageID: "qc-g@x.org"))
        #expect(try await fixture.call("Email/query", [:])["canCalculateChanges"] == true)
        #expect(try await fixture.call("Mailbox/query", [:])["canCalculateChanges"] == true)
        #expect(try await fixture.call("EmailSubmission/query", [:])["canCalculateChanges"] == true)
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
