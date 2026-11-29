/// Composes an RFC 5322 message with MIME structure, using CRLF line endings.
public struct MessageBuilder: Sendable {
    public struct Attachment: Sendable {
        public var filename: String?
        public var contentType: String
        public var data: [UInt8]
        public var contentID: String?
        public var inline: Bool

        public init(filename: String?, contentType: String, data: [UInt8], contentID: String? = nil, inline: Bool = false) {
            self.filename = filename
            self.contentType = contentType
            self.data = data
            self.contentID = contentID
            self.inline = inline
        }
    }

    public var from: [EmailAddress] = []
    public var sender: EmailAddress?
    public var to: [EmailAddress] = []
    public var cc: [EmailAddress] = []
    public var bcc: [EmailAddress] = []
    public var replyTo: [EmailAddress] = []
    public var subject: String?
    public var date: Int64
    public var messageID: String
    public var inReplyTo: [String] = []
    public var references: [String] = []
    public var textBody: String?
    public var htmlBody: String?
    public var attachments: [Attachment] = []
    /// Extra raw headers, already encoded.
    public var extraHeaders: [(String, String)] = []
    /// Includes the Bcc header (for a stored draft, not a sent message).
    public var includeBcc = false

    /// A source of random boundaries; tests can make it deterministic.
    public var boundarySeed: @Sendable () -> String

    public init(date: Int64, messageID: String, boundarySeed: @escaping @Sendable () -> String = MessageBuilder.randomToken) {
        self.date = date
        self.messageID = messageID
        self.boundarySeed = boundarySeed
    }

    @Sendable public static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return hexString((0..<12).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    /// A new Message-ID at `domain`.
    public static func newMessageID(domain: String) -> String {
        "<\(randomToken())@\(domain)>"
    }

    public func build() -> [UInt8] {
        var out = ""
        func header(_ name: String, _ value: String) {
            out += "\(name): \(value)\r\n"
        }
        func addresses(_ name: String, _ list: [EmailAddress]) {
            guard !list.isEmpty else { return }
            header(name, list.map(\.headerValue).joined(separator: ",\r\n "))
        }

        header("Date", MailDate.rfc5322(date))
        addresses("From", from)
        if let sender { header("Sender", sender.headerValue) }
        addresses("Reply-To", replyTo)
        addresses("To", to)
        addresses("Cc", cc)
        if includeBcc { addresses("Bcc", bcc) }
        if let subject { header("Subject", EncodedWord.encodeIfNeeded(subject)) }
        header("Message-ID", messageID)
        if !inReplyTo.isEmpty { header("In-Reply-To", inReplyTo.joined(separator: " ")) }
        if !references.isEmpty { header("References", references.joined(separator: "\r\n ")) }
        for (name, value) in extraHeaders { header(name, value) }
        header("MIME-Version", "1.0")

        out += body()
        return Array(out.utf8)
    }

    private func textPart(_ text: String, subtype: String) -> String {
        let normalized = text
        let needsEncoding = !normalized.isASCII || normalized.split(separator: "\n").contains { $0.utf8.count > 76 }
        if needsEncoding {
            return "Content-Type: text/\(subtype); charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n"
                + QuotedPrintable.encode(Array(normalized.utf8)) + "\r\n"
        }
        let crlf = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasSuffix("\r") ? String($0.dropLast()) : String($0) }
            .joined(separator: "\r\n")
        return "Content-Type: text/\(subtype); charset=utf-8\r\nContent-Transfer-Encoding: 7bit\r\n\r\n" + crlf + "\r\n"
    }

    private func attachmentPart(_ attachment: Attachment) -> String {
        var headers = "Content-Type: \(attachment.contentType)"
        if let filename = attachment.filename {
            headers += "; name=\(parameterValue(filename))"
        }
        headers += "\r\nContent-Transfer-Encoding: base64\r\n"
        headers += "Content-Disposition: \(attachment.inline ? "inline" : "attachment")"
        if let filename = attachment.filename {
            headers += "; filename=\(parameterValue(filename))"
        }
        headers += "\r\n"
        if let id = attachment.contentID { headers += "Content-ID: <\(id)>\r\n" }
        return headers + "\r\n" + Base64.encode(attachment.data, lineLength: 76) + "\r\n"
    }

    private func parameterValue(_ value: String) -> String {
        if !value.isASCII { return "\"\(EncodedWord.encodeIfNeeded(value).replacingNewlines())\"" }
        var quoted = "\""
        for character in value {
            if character == "\"" || character == "\\" { quoted.append("\\") }
            quoted.append(character)
        }
        return quoted + "\""
    }

    private func multipart(_ subtype: String, _ parts: [String]) -> String {
        let boundary = "=_fm_\(boundarySeed())_\(subtype)"
        var out = "Content-Type: multipart/\(subtype); boundary=\"\(boundary)\"\r\n\r\n"
        for part in parts {
            out += "--\(boundary)\r\n" + part
        }
        return out + "--\(boundary)--\r\n"
    }

    private func body() -> String {
        var alternatives: [String] = []
        if let textBody { alternatives.append(textPart(textBody, subtype: "plain")) }
        if let htmlBody { alternatives.append(textPart(htmlBody, subtype: "html")) }
        if alternatives.isEmpty { alternatives.append(textPart("", subtype: "plain")) }
        var main = alternatives.count == 1 ? alternatives[0] : multipart("alternative", alternatives)

        let inline = attachments.filter { $0.inline && $0.contentID != nil }
        let regular = attachments.filter { !($0.inline && $0.contentID != nil) }
        if !inline.isEmpty {
            main = multipart("related", [main] + inline.map(attachmentPart))
        }
        if !regular.isEmpty {
            main = multipart("mixed", [main] + regular.map(attachmentPart))
        }
        return main
    }
}

extension String {
    fileprivate func replacingNewlines() -> String {
        String(filter { $0 != "\r" && $0 != "\n" && $0 != "\r\n" })
    }
}
