/// A message's or MIME part's header section (RFC 5322 §2.2), in order.
public struct HeaderFields: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public var name: String
        /// The unfolded raw value, without the leading space.
        public var value: String
    }

    public var fields: [Field]

    public init(_ fields: [Field] = []) {
        self.fields = fields
    }

    /// The first raw value of `name`, case-insensitively.
    public subscript(name: String) -> String? {
        let key = name.asciiLowercased
        return fields.first { $0.name.asciiLowercased == key }?.value
    }

    /// Every raw value of `name`, case-insensitively.
    public func all(_ name: String) -> [String] {
        let key = name.asciiLowercased
        return fields.filter { $0.name.asciiLowercased == key }.map(\.value)
    }

    /// The first value of `name` with RFC 2047 encoded-words decoded.
    public func decoded(_ name: String) -> String? {
        self[name].map { EncodedWord.decode($0).trimmed }
    }

    /// Parses the header section at the start of `bytes`, which ends at the
    /// first empty line. Returns the fields and the index of the body.
    public static func parse(_ bytes: ArraySlice<UInt8>) -> (HeaderFields, bodyStart: Int) {
        var fields: [Field] = []
        var index = bytes.startIndex
        var current: (name: String, value: [UInt8])?

        func finish() {
            if let current {
                fields.append(Field(name: current.name, value: String(decoding: current.value, as: UTF8.self).trimmed))
            }
            current = nil
        }

        while index < bytes.endIndex {
            // Find the end of this line.
            var lineEnd = index
            while lineEnd < bytes.endIndex, bytes[lineEnd] != Bytes.lf { lineEnd += 1 }
            let next = lineEnd < bytes.endIndex ? lineEnd + 1 : lineEnd
            var contentEnd = lineEnd
            if contentEnd > index, bytes[contentEnd - 1] == Bytes.cr { contentEnd -= 1 }
            let line = bytes[index..<contentEnd]

            if line.isEmpty {
                finish()
                return (HeaderFields(fields), next)
            }
            if line.first == 0x20 || line.first == 0x09 {
                // Folded continuation of the previous field.
                if current != nil {
                    current!.value.append(0x20)
                    current!.value.append(contentsOf: line.drop { $0 == 0x20 || $0 == 0x09 })
                }
            } else if let colon = line.firstIndex(of: UInt8(ascii: ":")) {
                finish()
                let name = String(decoding: bytes[line.startIndex..<colon], as: UTF8.self).trimmed
                current = (name, Array(bytes[(colon + 1)..<line.endIndex]))
            } else if fields.isEmpty && current == nil && line.starts(with: Array("From ".utf8)) {
                // An mbox "From " separator line: skip it.
            } else {
                // Not a header line: the header section is malformed, so
                // treat the rest as the body.
                finish()
                return (HeaderFields(fields), index)
            }
            index = next
        }
        finish()
        return (HeaderFields(fields), bytes.endIndex)
    }
}

/// A structured header value with parameters, such as `Content-Type` or
/// `Content-Disposition` (RFC 2045, with RFC 2231 extended parameters).
public struct ParameterizedValue: Sendable, Equatable {
    /// The value before the first `;`, lowercased: `text/plain`, `attachment`.
    public var value: String
    /// Parameter names are lowercased; values are decoded.
    public var parameters: [String: String]

    public init(value: String, parameters: [String: String] = [:]) {
        self.value = value
        self.parameters = parameters
    }

    public subscript(parameter: String) -> String? {
        parameters[parameter.asciiLowercased]
    }

    public static func parse(_ raw: String) -> ParameterizedValue {
        let segments = splitParameters(raw)
        let value = (segments.first ?? "").trimmed.asciiLowercased
        var plain: [String: String] = [:]
        // name -> [(index, extended, value)] for RFC 2231 continuations.
        var continuations: [String: [(Int, Bool, String)]] = [:]

        for segment in segments.dropFirst() {
            guard let (rawName, rawValue) = segment.splitOnce("=") else { continue }
            var name = rawName.trimmed.asciiLowercased
            var parameterValue = rawValue.trimmed
            if parameterValue.hasPrefix("\""), parameterValue.hasSuffix("\""), parameterValue.count >= 2 {
                parameterValue = unquote(String(parameterValue.dropFirst().dropLast()))
            }
            var extended = false
            if name.hasSuffix("*") {
                extended = true
                name.removeLast()
            }
            if let star = name.firstIndex(of: "*"), let section = Int(name[name.index(after: star)...]) {
                continuations[String(name[..<star]), default: []].append((section, extended, parameterValue))
            } else if extended {
                continuations[name, default: []].append((0, true, parameterValue))
            } else {
                plain[name] = EncodedWord.decode(parameterValue)
            }
        }

        for (name, sections) in continuations {
            let ordered = sections.sorted { $0.0 < $1.0 }
            var charset: String?
            var bytes: [UInt8] = []
            for (offset, section) in ordered.enumerated() {
                var text = section.2
                if section.1 {
                    if offset == 0 {
                        // charset'language'value
                        let parts = text.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                        if parts.count == 3 {
                            charset = String(parts[0])
                            text = String(parts[2])
                        }
                    }
                    bytes.append(contentsOf: Percent.decode(text))
                } else {
                    bytes.append(contentsOf: Array(text.utf8))
                }
            }
            plain[name] = Charset.decode(bytes, charset: charset)
        }
        return ParameterizedValue(value: value, parameters: plain)
    }

    /// Splits on `;` outside quoted strings.
    private static func splitParameters(_ raw: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for character in raw {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            switch character {
            case "\\" where inQuotes:
                current.append(character)
                escaped = true
            case "\"":
                inQuotes.toggle()
                current.append(character)
            case ";" where !inQuotes:
                segments.append(current)
                current = ""
            default:
                current.append(character)
            }
        }
        segments.append(current)
        return segments
    }

    static func unquote(_ string: String) -> String {
        var result = ""
        var escaped = false
        for character in string {
            if escaped {
                result.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        return result
    }
}
