/// RFC 2047 encoded-words in header values: `=?charset?B?…?=` and `=?charset?Q?…?=`.
public enum EncodedWord {
    /// Decodes every encoded-word in `value`. Whitespace between two adjacent
    /// encoded-words is dropped, as the RFC requires.
    public static func decode(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        let scalars = Array(value.unicodeScalars)
        var output = ""
        var pendingWhitespace = ""
        var lastWasEncoded = false
        var index = 0

        while index < scalars.count {
            if scalars[index] == "=", index + 1 < scalars.count, scalars[index + 1] == "?",
               let (decoded, end) = parseWord(scalars, at: index) {
                if !lastWasEncoded { output += pendingWhitespace }
                pendingWhitespace = ""
                output += decoded
                lastWasEncoded = true
                index = end
                continue
            }
            let scalar = scalars[index]
            if scalar == " " || scalar == "\t" || scalar == "\r" || scalar == "\n" {
                pendingWhitespace.unicodeScalars.append(scalar)
            } else {
                output += pendingWhitespace
                pendingWhitespace = ""
                output.unicodeScalars.append(scalar)
                lastWasEncoded = false
            }
            index += 1
        }
        return output + pendingWhitespace
    }

    /// Parses `=?charset?enc?text?=` starting at `start`; returns the decoded
    /// text and the index just past the word.
    private static func parseWord(_ scalars: [Unicode.Scalar], at start: Int) -> (String, Int)? {
        var index = start + 2
        func readUntilQuestion() -> String? {
            var part = ""
            while index < scalars.count, scalars[index] != "?" {
                let scalar = scalars[index]
                if scalar == " " || scalar == "\t" { return nil }
                part.unicodeScalars.append(scalar)
                index += 1
            }
            guard index < scalars.count else { return nil }
            index += 1 // the "?"
            return part
        }
        guard var charset = readUntilQuestion(), let encoding = readUntilQuestion() else { return nil }
        // RFC 2231 language suffix: charset*lang.
        if let star = charset.firstIndex(of: "*") { charset = String(charset[..<star]) }
        var text: [UInt8] = []
        while index + 1 < scalars.count, !(scalars[index] == "?" && scalars[index + 1] == "=") {
            let scalar = scalars[index]
            guard scalar.isASCII, scalar != " " else { return nil }
            text.append(UInt8(scalar.value))
            index += 1
        }
        guard index + 1 < scalars.count else { return nil }
        let bytes: [UInt8]
        switch encoding.asciiLowercased {
        case "b": bytes = Base64.decode(text)
        case "q": bytes = QuotedPrintable.decode(text, header: true)
        default: return nil
        }
        return (Charset.decode(bytes, charset: charset), index + 2)
    }

    /// Encodes `value` for a header if it is not plain ASCII, as one or more
    /// `=?UTF-8?B?…?=` words of at most 75 characters each, never splitting a
    /// character across words.
    public static func encodeIfNeeded(_ value: String) -> String {
        if value.isASCII && !value.contains("=?") { return value }
        var words: [String] = []
        var chunk: [UInt8] = []
        // 75 - "=?UTF-8?B?".count - "?=".count = 63 base64 chars = 45 bytes.
        for character in value {
            let bytes = Array(String(character).utf8)
            if chunk.count + bytes.count > 45 {
                words.append("=?UTF-8?B?\(Base64.encode(chunk))?=")
                chunk.removeAll()
            }
            chunk.append(contentsOf: bytes)
        }
        if !chunk.isEmpty { words.append("=?UTF-8?B?\(Base64.encode(chunk))?=") }
        return words.joined(separator: "\r\n ")
    }
}
