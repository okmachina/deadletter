/// A parsed MIME entity (RFC 2045/2046): a whole message or one of its parts.
public struct MIMEPart: Sendable {
    public var headers: HeaderFields
    /// The undecoded body bytes (still in their Content-Transfer-Encoding).
    public var rawBody: ArraySlice<UInt8>
    /// The child parts of a `multipart/*` entity.
    public var parts: [MIMEPart]
    /// The JMAP partId: "1", "1.2", …; the top-level entity has "0" when it
    /// is not multipart, "" otherwise.
    public var partID: String
    /// The byte range of the whole entity (headers + body) in the message.
    public var range: Range<Int>

    public var contentType: ParameterizedValue {
        guard let raw = headers["content-type"] else {
            return ParameterizedValue(value: "text/plain", parameters: ["charset": "us-ascii"])
        }
        let parsed = ParameterizedValue.parse(raw)
        if !parsed.value.contains("/") {
            return ParameterizedValue(value: "text/plain", parameters: parsed.parameters)
        }
        return parsed
    }

    /// The media type, lowercased, such as `text/html`.
    public var mediaType: String { contentType.value }

    public var isMultipart: Bool { mediaType.hasPrefix("multipart/") }

    public var charset: String? { contentType["charset"] }

    public var disposition: ParameterizedValue? {
        headers["content-disposition"].map(ParameterizedValue.parse)
    }

    /// The file name, from Content-Disposition's `filename` or Content-Type's `name`.
    public var filename: String? {
        let name = disposition?["filename"] ?? contentType["name"]
        return name.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The Content-ID without angle brackets.
    public var contentID: String? {
        guard var id = headers["content-id"]?.trimmed, !id.isEmpty else { return nil }
        if id.hasPrefix("<") { id.removeFirst() }
        if id.hasSuffix(">") { id.removeLast() }
        return id
    }

    public var transferEncoding: String {
        headers["content-transfer-encoding"]?.trimmed.asciiLowercased ?? "7bit"
    }

    /// Whether the part is meant to be shown to the reader rather than saved.
    public var isAttachment: Bool {
        if disposition?.value == "attachment" { return true }
        if isMultipart { return false }
        let type = mediaType
        if type == "text/plain" || type == "text/html" { return filename != nil && disposition?.value != "inline" }
        return true
    }

    /// The body with its Content-Transfer-Encoding removed.
    public var decodedBody: [UInt8] {
        switch transferEncoding {
        case "base64": return Base64.decode(rawBody)
        case "quoted-printable": return QuotedPrintable.decode(rawBody)
        default: return Array(rawBody)
        }
    }

    /// The decoded body as text in its declared charset.
    public var text: String {
        Charset.decode(decodedBody, charset: charset)
    }

    /// Every part in depth-first order, including this one.
    public var allParts: [MIMEPart] {
        [self] + parts.flatMap(\.allParts)
    }

    /// The part with JMAP `partID`.
    public func part(withID id: String) -> MIMEPart? {
        allParts.first { $0.partID == id && !$0.isMultipart }
    }

    /// Parses a complete message.
    public static func parse(_ bytes: [UInt8]) -> MIMEPart {
        let part = parse(bytes[...], partID: "", depth: 0)
        return part
    }

    static func parse(_ bytes: ArraySlice<UInt8>, partID: String, depth: Int) -> MIMEPart {
        let (headers, bodyStart) = HeaderFields.parse(bytes)
        var part = MIMEPart(
            headers: headers,
            rawBody: bytes[bodyStart..<bytes.endIndex],
            parts: [],
            partID: partID,
            range: bytes.startIndex..<bytes.endIndex
        )
        if part.isMultipart, depth < 32, let boundary = part.contentType["boundary"], !boundary.isEmpty {
            let bodies = splitMultipart(part.rawBody, boundary: boundary)
            part.parts = bodies.enumerated().map { index, body in
                let childID = partID.isEmpty ? String(index + 1) : "\(partID).\(index + 1)"
                return parse(body, partID: childID, depth: depth + 1)
            }
        } else if partID.isEmpty {
            part.partID = "1"
        }
        return part
    }

    /// The bodies between `--boundary` delimiter lines, up to `--boundary--`.
    static func splitMultipart(_ body: ArraySlice<UInt8>, boundary: String) -> [ArraySlice<UInt8>] {
        let delimiter = Array("--\(boundary)".utf8)
        var parts: [ArraySlice<UInt8>] = []
        var partStart: Int?
        var lineStart = body.startIndex

        while lineStart < body.endIndex {
            var lineEnd = lineStart
            while lineEnd < body.endIndex, body[lineEnd] != Bytes.lf { lineEnd += 1 }
            let line = body[lineStart..<lineEnd]
            if line.starts(with: delimiter) {
                let rest = line.dropFirst(delimiter.count)
                let isClose = rest.starts(with: [0x2D, 0x2D])
                let trailing = isClose ? rest.dropFirst(2) : rest
                if trailing.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == Bytes.cr }) {
                    if let start = partStart {
                        // The CRLF before the delimiter belongs to it.
                        var end = lineStart
                        if end > start, body[end - 1] == Bytes.lf { end -= 1 }
                        if end > start, body[end - 1] == Bytes.cr { end -= 1 }
                        parts.append(body[start..<max(start, end)])
                    }
                    if isClose { return parts }
                    partStart = lineEnd < body.endIndex ? lineEnd + 1 : lineEnd
                }
            }
            lineStart = lineEnd < body.endIndex ? lineEnd + 1 : lineEnd
        }
        // No closing delimiter: keep what we have.
        if let start = partStart, start < body.endIndex {
            parts.append(body[start..<body.endIndex])
        }
        return parts
    }
}

/// The displayable structure of a message, as JMAP `textBody`, `htmlBody`
/// and `attachments` describe it: RFC 8621 §4.1.4's parseStructure.
public struct MessageBodyStructure: Sendable {
    public var textBody: [MIMEPart] = []
    public var htmlBody: [MIMEPart] = []
    public var attachments: [MIMEPart] = []

    private final class List {
        var parts: [MIMEPart] = []
    }

    public init(_ root: MIMEPart) {
        let text = List(), html = List(), attachments = List()
        Self.walk([root], multipartType: "mixed", inAlternative: false, html: html, text: text, attachments: attachments)
        textBody = text.parts
        htmlBody = html.parts
        self.attachments = attachments.parts
    }

    static func isInlineMediaType(_ type: String) -> Bool {
        type.hasPrefix("image/") || type.hasPrefix("audio/") || type.hasPrefix("video/")
    }

    private static func walk(
        _ parts: [MIMEPart], multipartType: String, inAlternative: Bool,
        html htmlIn: List?, text textIn: List?, attachments: List
    ) {
        var html = htmlIn
        var text = textIn
        let textLength = text?.parts.count ?? -1
        let htmlLength = html?.parts.count ?? -1

        for (index, part) in parts.enumerated() {
            let type = part.mediaType
            let isInline = part.disposition?.value != "attachment"
                && (type == "text/plain" || type == "text/html" || isInlineMediaType(type))
                && (index == 0 || (multipartType != "related" && (isInlineMediaType(type) || part.filename == nil)))

            if part.isMultipart {
                let subtype = String(type.dropFirst("multipart/".count))
                walk(part.parts, multipartType: subtype, inAlternative: inAlternative || subtype == "alternative",
                     html: html, text: text, attachments: attachments)
            } else if isInline {
                if multipartType == "alternative" {
                    switch type {
                    case "text/plain": text?.parts.append(part)
                    case "text/html": html?.parts.append(part)
                    default: attachments.parts.append(part)
                    }
                    continue
                } else if inAlternative {
                    if type == "text/plain" { html = nil }
                    if type == "text/html" { text = nil }
                }
                text?.parts.append(part)
                html?.parts.append(part)
                if (text == nil || html == nil) && isInlineMediaType(type) {
                    attachments.parts.append(part)
                }
            } else {
                attachments.parts.append(part)
            }
        }

        if multipartType == "alternative", let text, let html {
            if textLength == text.parts.count && htmlLength != html.parts.count {
                text.parts.append(contentsOf: html.parts[htmlLength...])
            }
            if htmlLength == html.parts.count && textLength != text.parts.count {
                html.parts.append(contentsOf: text.parts[textLength...])
            }
        }
    }
}

/// A plain-text preview of a message body, at most `limit` characters.
public enum Preview {
    public static func make(text: String?, html: String?, limit: Int = 256) -> String {
        let source = text.map(stripQuotes) ?? html.map(HTML.toText) ?? ""
        var result = ""
        var lastWasSpace = true
        for character in source {
            if character.isWhitespace {
                if !lastWasSpace { result.append(" ") }
                lastWasSpace = true
            } else {
                result.append(character)
                lastWasSpace = false
            }
            if result.count >= limit { break }
        }
        return result.trimmed
    }

    /// Drops quoted reply lines (`> …`), which make poor previews.
    static func stripQuotes(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix(">") }
            .joined(separator: "\n")
    }
}

/// Just enough HTML handling for previews and search.
public enum HTML {
    /// Strips tags, drops `<style>`/`<script>`/`<head>` content, turns block
    /// tags into line breaks and decodes common entities.
    public static func toText(_ html: String) -> String {
        var output = ""
        var index = html.startIndex
        var skipUntil: String?
        while index < html.endIndex {
            let character = html[index]
            if character == "<" {
                guard let close = html[index...].firstIndex(of: ">") else { break }
                let tag = html[html.index(after: index)..<close].asciiLowercased
                var name = String(tag.prefix { $0 != " " && $0 != "\t" && $0 != "\n" && $0 != "\r" })
                if name.count > 1, name.hasSuffix("/") { name.removeLast() }
                if let waiting = skipUntil {
                    if name == "/" + waiting { skipUntil = nil }
                } else if name == "style" || name == "script" || name == "head" || name == "title" {
                    skipUntil = name
                } else if ["br", "p", "/p", "div", "/div", "tr", "/tr", "li", "h1", "h2", "h3", "/h1", "/h2", "/h3"].contains(name) {
                    output.append("\n")
                }
                index = html.index(after: close)
                continue
            }
            if skipUntil == nil {
                if character == "&", let semicolon = html[index...].prefix(10).firstIndex(of: ";") {
                    let entity = String(html[html.index(after: index)..<semicolon])
                    if let decoded = decodeEntity(entity) {
                        output.append(decoded)
                        index = html.index(after: semicolon)
                        continue
                    }
                }
                output.append(character)
            }
            index = html.index(after: index)
        }
        return output
    }

    static func decodeEntity(_ entity: String) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos", "#39": return "'"
        case "nbsp": return " "
        case "zwnj", "zwj", "#8203", "#847", "shy": return ""
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X"), let value = UInt32(entity.dropFirst(2), radix: 16), let scalar = Unicode.Scalar(value) {
                return String(Character(scalar))
            }
            if entity.hasPrefix("#"), let value = UInt32(entity.dropFirst()), let scalar = Unicode.Scalar(value) {
                return String(Character(scalar))
            }
            return nil
        }
    }
}
