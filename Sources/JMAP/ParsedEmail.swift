import MailCore

/// The facts about a message that are stored as columns, extracted once at
/// delivery.
struct ParsedEmail {
    var root: MIMEPart
    var structure: MessageBodyStructure
    var subject: String?
    var from: [EmailAddress]
    var sender: [EmailAddress]
    var to: [EmailAddress]
    var cc: [EmailAddress]
    var bcc: [EmailAddress]
    var replyTo: [EmailAddress]
    var messageID: [String]
    var inReplyTo: [String]
    var references: [String]
    var sentAt: Int64?
    var preview: String
    var hasAttachment: Bool
    var searchText: String

    init(_ raw: [UInt8]) {
        root = MIMEPart.parse(raw)
        structure = MessageBodyStructure(root)
        let headers = root.headers
        subject = headers.decoded("subject")
        func addresses(_ name: String) -> [EmailAddress] {
            headers.all(name).flatMap(EmailAddress.parseList)
        }
        from = addresses("from")
        sender = addresses("sender")
        to = addresses("to")
        cc = addresses("cc")
        bcc = addresses("bcc")
        replyTo = addresses("reply-to")
        messageID = MessageIDList.parse(headers["message-id"]).map(Self.stripBrackets)
        inReplyTo = MessageIDList.parse(headers["in-reply-to"]).map(Self.stripBrackets)
        references = MessageIDList.parse(headers["references"]).map(Self.stripBrackets)
        sentAt = headers["date"].flatMap(MailDate.parseRFC5322)

        let text = structure.textBody.first { $0.mediaType == "text/plain" }?.text
        let html = structure.htmlBody.first { $0.mediaType == "text/html" }?.text
        preview = Preview.make(text: text, html: text == nil ? html : nil)
        hasAttachment = structure.attachments.contains { part in
            // Inline images referenced from HTML don't count.
            !(part.disposition?.value == "inline" && part.contentID != nil)
        }

        var search = [subject ?? ""]
        for list in [from, to, cc, bcc] {
            for address in list { search.append("\(address.name ?? "") \(address.address)") }
        }
        let body = text ?? html.map(HTML.toText) ?? ""
        search.append(String(body.prefix(65536)))
        searchText = search.joined(separator: "\n").lowercased()
    }

    static func stripBrackets(_ id: String) -> String {
        var id = id
        if id.hasPrefix("<") { id.removeFirst() }
        if id.hasSuffix(">") { id.removeLast() }
        return id
    }
}

/// Renders parts of a parsed message as JMAP objects (RFC 8621 §4.1).
enum EmailRendering {
    static let defaultBodyProperties = ["partId", "blobId", "size", "name", "type", "charset", "disposition", "cid", "language", "location"]

    static func headersJSON(_ headers: HeaderFields) -> JSON {
        .array(headers.fields.map { ["name": .string($0.name), "value": .string(" " + $0.value)] })
    }

    /// The blob id of a non-multipart part of the message stored as `blobID`.
    static func partBlobID(_ blobID: String, _ partID: String) -> String {
        "\(blobID)_\(partID.replacingDots())"
    }

    static func bodyPart(_ part: MIMEPart, blobID: String?, properties: [String]) -> JSON {
        var object: [String: JSON] = [:]
        for property in properties {
            switch property {
            case "partId": object[property] = part.isMultipart ? .null : .string(part.partID)
            case "blobId": object[property] = part.isMultipart || blobID == nil ? .null : .string(partBlobID(blobID!, part.partID))
            case "size": object[property] = .int(Int64(part.isMultipart ? 0 : part.decodedBody.count))
            case "headers": object[property] = headersJSON(part.headers)
            case "name": object[property] = JSON(part.filename)
            case "type": object[property] = .string(part.mediaType)
            case "charset": object[property] = part.mediaType.hasPrefix("text/") ? .string(part.charset ?? "us-ascii") : JSON(part.charset)
            case "disposition": object[property] = JSON(part.disposition?.value)
            case "cid": object[property] = JSON(part.contentID)
            case "language":
                object[property] = part.headers["content-language"].map { value in
                    JSON(value.split(separator: ",").map { $0.trimmed })
                } ?? .null
            case "location": object[property] = JSON(part.headers["content-location"]?.trimmed)
            case "subParts":
                object[property] = part.isMultipart ? .array(part.parts.map { bodyPart($0, blobID: blobID, properties: properties) }) : .null
            default:
                if property.hasPrefix("header:") {
                    object[property] = headerValue(property, in: part.headers)
                }
            }
        }
        return .object(object)
    }

    /// A `header:Name[:asForm][:all]` property (RFC 8621 §4.1.2).
    static func headerValue(_ property: String, in headers: HeaderFields) -> JSON {
        var components = property.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard components.count >= 2 else { return .null }
        components.removeFirst()
        let name = components.removeFirst()
        var all = false
        if components.last == "all" {
            all = true
            components.removeLast()
        }
        let form = components.first ?? "asRaw"
        let values = headers.all(name)
        func convert(_ raw: String) -> JSON {
            switch form {
            case "asText": return .string(EncodedWord.decode(raw).trimmed)
            case "asAddresses": return .array(EmailAddress.parseList(raw).map(\.json))
            case "asGroupedAddresses": return [["name": .null, "addresses": .array(EmailAddress.parseList(raw).map(\.json))]]
            case "asMessageIds":
                let ids = MessageIDList.parse(raw).map(ParsedEmail.stripBrackets)
                return ids.isEmpty ? .null : JSON(ids)
            case "asDate": return MailDate.parseRFC5322(raw).map { .string(MailDate.utc($0)) } ?? .null
            case "asURLs":
                let urls = raw.split(separator: ",").compactMap { item -> String? in
                    let token = item.trimmed
                    guard token.hasPrefix("<"), token.hasSuffix(">") else { return nil }
                    return String(token.dropFirst().dropLast())
                }
                return urls.isEmpty ? .null : JSON(urls)
            default: return .string(" " + raw)
            }
        }
        if all { return .array(values.map(convert)) }
        return values.last.map(convert) ?? .null
    }

    /// A `bodyValues` entry for a text part.
    static func bodyValue(_ part: MIMEPart, maxBytes: Int) -> JSON {
        var text = part.text
        if part.mediaType == "text/plain" || part.mediaType == "text/html" {
            text = text.replacingCRLF()
        }
        var truncated = false
        if maxBytes > 0, text.utf8.count > maxBytes {
            var prefix = ""
            var count = 0
            for character in text {
                let size = String(character).utf8.count
                if count + size > maxBytes { break }
                prefix.append(character)
                count += size
            }
            text = prefix
            truncated = true
        }
        let problem = text.unicodeScalars.contains("\u{FFFD}")
        return ["value": .string(text), "isEncodingProblem": .bool(problem), "isTruncated": .bool(truncated)]
    }
}

extension String {
    fileprivate func replacingDots() -> String {
        String(map { $0 == "." ? "-" : $0 })
    }

    fileprivate func replacingCRLF() -> String {
        var result = ""
        result.reserveCapacity(utf8.count)
        for scalar in unicodeScalars where scalar != "\r" {
            result.unicodeScalars.append(scalar)
        }
        return result
    }
}
