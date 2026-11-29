import Testing
@testable import MailCore

@Suite struct EncodingTests {
    @Test func base64RoundTrip() {
        for text in ["", "f", "fo", "foo", "foob", "fooba", "foobar", "héllo wörld ✓"] {
            let bytes = Array(text.utf8)
            #expect(Base64.decode(Base64.encode(bytes)) == bytes)
        }
        #expect(Base64.encode(Array("foobar".utf8)) == "Zm9vYmFy")
        #expect(Base64.encode(Array("fo".utf8)) == "Zm8=")
        #expect(Base64.encode(Array("fo".utf8), url: true) == "Zm8")
        #expect(String(decoding: Base64.decode("Zm9v\r\nYmFy"), as: UTF8.self) == "foobar")
    }

    @Test func base64LineWrapping() {
        let encoded = Base64.encode([UInt8](repeating: 0x41, count: 100), lineLength: 76)
        let lines = encoded.split(separator: "\r\n")
        #expect(lines.count == 2)
        #expect(lines[0].count == 76)
    }

    @Test func quotedPrintable() {
        let decoded = QuotedPrintable.decode(Array("caf=C3=A9 =\r\nau lait=\nx".utf8))
        #expect(String(decoding: decoded, as: UTF8.self) == "café au laitx")
        let text = "naïve line that is quite long and keeps going past the seventy-six character limit for sure"
        let encoded = QuotedPrintable.encode(Array(text.utf8))
        #expect(encoded.split(separator: "\r\n").allSatisfy { $0.count <= 76 })
        #expect(String(decoding: QuotedPrintable.decode(Array(encoded.utf8)), as: UTF8.self) == text)
        #expect(QuotedPrintable.encode(Array("trailing \nx".utf8)) == "trailing=20\r\nx")
    }

    @Test func encodedWords() {
        #expect(EncodedWord.decode("=?UTF-8?B?w6l0w6k=?=") == "été")
        #expect(EncodedWord.decode("=?iso-8859-1?Q?caf=E9_cr=E8me?=") == "café crème")
        // Whitespace between adjacent encoded words disappears.
        #expect(EncodedWord.decode("=?UTF-8?Q?a?= =?UTF-8?Q?b?= c") == "ab c")
        #expect(EncodedWord.decode("plain text") == "plain text")
        let long = String(repeating: "ünïcødé ", count: 20)
        let encoded = EncodedWord.encodeIfNeeded(long)
        #expect(encoded.split(separator: "\r\n ").allSatisfy { $0.count <= 75 })
        #expect(EncodedWord.decode(encoded.replacingFolds()) == long)
    }

    @Test func charsets() {
        #expect(Charset.decode([0x93, 0x68, 0x69, 0x94], charset: "windows-1252") == "\u{201C}hi\u{201D}")
        #expect(Charset.decode([0xE9], charset: "ISO-8859-1") == "é")
        #expect(Charset.decode([0xA4], charset: "iso-8859-15") == "€")
        #expect(Charset.decode([0xE9], charset: "x-unknown") == "é")
    }
}

@Suite struct HeaderTests {
    @Test func unfoldingAndLookup() {
        let raw = Array("Subject: hello\r\n  world\r\nX-Two: 1\r\nx-two: 2\r\n\r\nbody".utf8)
        let (headers, bodyStart) = HeaderFields.parse(raw[...])
        #expect(headers["subject"] == "hello world")
        #expect(headers.all("X-TWO") == ["1", "2"])
        #expect(String(decoding: raw[bodyStart...], as: UTF8.self) == "body")
    }

    @Test func parameters() {
        let value = ParameterizedValue.parse(#"multipart/mixed; boundary="a;b"; charset=UTF-8"#)
        #expect(value.value == "multipart/mixed")
        #expect(value["boundary"] == "a;b")
        let rfc2231 = ParameterizedValue.parse("attachment; filename*0*=UTF-8''r%C3%A9sum; filename*1=\"e.pdf\"")
        #expect(rfc2231["filename"] == "résume.pdf")
        let encoded = ParameterizedValue.parse(#"attachment; filename="=?UTF-8?B?w6l0w6kucGRm?=""#)
        #expect(encoded["filename"] == "été.pdf")
    }

    @Test func addresses() {
        let list = EmailAddress.parseList(#""Doe, Jane" <jane@example.com>, bob@example.org (Bob), =?UTF-8?B?w4lsaXNl?= <elise@example.fr>, team: a@x.io, b@x.io;"#)
        #expect(list.map(\.address) == ["jane@example.com", "bob@example.org", "elise@example.fr", "a@x.io", "b@x.io"])
        #expect(list[0].name == "Doe, Jane")
        #expect(list[1].name == "Bob")
        #expect(list[2].name == "Élise")
        #expect(EmailAddress(name: "Doe, Jane", address: "j@x.io").headerValue == #""Doe, Jane" <j@x.io>"#)
        #expect(EmailAddress.canonicalize("Jane+News@Example.COM") == "jane@example.com")
        #expect(EmailAddress.isValid("a.b@example.com"))
        #expect(!EmailAddress.isValid("a..b@example.com"))
        #expect(!EmailAddress.isValid("ab@localhost"))
        #expect(MessageIDList.parse("<a@b> <c@d>") == ["<a@b>", "<c@d>"])
    }

    @Test func dates() {
        #expect(MailDate.rfc5322(0) == "Thu, 1 Jan 1970 00:00:00 +0000")
        #expect(MailDate.utc(1_796_000_000) == "2026-11-30T00:53:20Z")
        #expect(MailDate.parseRFC3339("2026-11-30T00:53:20Z") == 1_796_000_000)
        #expect(MailDate.parseRFC3339("2026-11-30T01:53:20+01:00") == 1_796_000_000)
        #expect(MailDate.parseRFC5322("Mon, 30 Nov 2026 01:53:20 +0100") == 1_796_000_000)
        #expect(MailDate.parseRFC5322("30 Nov 2026 00:53:20 GMT") == 1_796_000_000)
        #expect(MailDate.parseRFC5322("garbage") == nil)
    }
}

@Suite struct MIMETests {
    static let multipart = """
        From: Alice <alice@example.com>\r
        To: bob@example.org\r
        Subject: =?UTF-8?Q?Caf=C3=A9?=\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="outer"\r
        \r
        preamble\r
        --outer\r
        Content-Type: multipart/alternative; boundary=inner\r
        \r
        --inner\r
        Content-Type: text/plain; charset=utf-8\r
        Content-Transfer-Encoding: quoted-printable\r
        \r
        Hello caf=C3=A9\r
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
        epilogue\r

        """

    @Test func parsesNestedMultipart() {
        let root = MIMEPart.parse(Array(Self.multipart.utf8))
        #expect(root.isMultipart)
        #expect(root.parts.count == 2)
        #expect(root.parts[0].parts.count == 2)
        #expect(root.parts[0].parts[0].partID == "1.1")
        #expect(root.parts[0].parts[0].text == "Hello café")
        #expect(root.parts[1].filename == "report.pdf")
        #expect(root.parts[1].decodedBody == Array("%PDF-".utf8))
        #expect(root.headers.decoded("subject") == "Café")
    }

    @Test func bodyStructure() {
        let structure = MessageBodyStructure(MIMEPart.parse(Array(Self.multipart.utf8)))
        #expect(structure.textBody.map(\.mediaType) == ["text/plain"])
        #expect(structure.htmlBody.map(\.mediaType) == ["text/html"])
        #expect(structure.attachments.map(\.filename) == ["report.pdf"])
    }

    @Test func singlePart() {
        let root = MIMEPart.parse(Array("Subject: x\r\n\r\njust text\r\n".utf8))
        #expect(!root.isMultipart)
        #expect(root.partID == "1")
        let structure = MessageBodyStructure(root)
        #expect(structure.textBody.count == 1)
        #expect(structure.htmlBody.count == 1)
    }

    @Test func htmlOnlyAlternative() {
        let raw = "Content-Type: multipart/alternative; boundary=b\r\n\r\n--b\r\nContent-Type: text/html\r\n\r\n<p>x</p>\r\n--b--\r\n"
        let structure = MessageBodyStructure(MIMEPart.parse(Array(raw.utf8)))
        #expect(structure.textBody.map(\.mediaType) == ["text/html"])
    }

    @Test func previews() {
        #expect(Preview.make(text: "Hi Bob,\n\n> quoted\nthanks   a lot", html: nil) == "Hi Bob, thanks a lot")
        #expect(Preview.make(text: nil, html: "<style>p{}</style><p>Hello&nbsp;<b>there</b> &amp; you</p>") == "Hello there & you")
    }

    @Test func builderRoundTrip() {
        var builder = MessageBuilder(date: 1_796_000_000, messageID: "<id@example.com>", boundarySeed: { "seed" })
        builder.from = [EmailAddress(name: "Zoë", address: "zoe@example.com")]
        builder.to = [EmailAddress(address: "bob@example.org")]
        builder.bcc = [EmailAddress(address: "hidden@example.org")]
        builder.subject = "Résumé attached"
        builder.textBody = "Ciao — see attached.\n"
        builder.htmlBody = "<p>Ciao</p>"
        builder.attachments = [.init(filename: "a.txt", contentType: "text/plain", data: Array("abc".utf8))]
        let raw = builder.build()
        let text = String(decoding: raw, as: UTF8.self)
        #expect(!text.contains("hidden@example.org"))
        #expect(text.contains("\r\nMIME-Version: 1.0\r\n"))

        let root = MIMEPart.parse(raw)
        #expect(root.headers.decoded("subject") == "Résumé attached")
        #expect(EmailAddress.parseList(root.headers["from"]!).first?.name == "Zoë")
        let structure = MessageBodyStructure(root)
        #expect(structure.textBody.first?.text == "Ciao — see attached.\r\n")
        #expect(structure.htmlBody.first?.mediaType == "text/html")
        #expect(structure.attachments.first?.decodedBody == Array("abc".utf8))
        #expect(structure.attachments.first?.filename == "a.txt")
    }
}

extension String {
    func replacingFolds() -> String {
        split(separator: "\r\n ").joined()
    }
}
