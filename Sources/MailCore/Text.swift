// Small string and byte helpers. MailCore deliberately avoids Foundation so
// that the WebAssembly worker stays small; these cover what it would provide.

extension StringProtocol {
    /// The string without leading and trailing spaces, tabs, CRs and LFs.
    public var trimmed: String {
        let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" || $0 == "\r\n" }
        guard let start = firstIndex(where: { !isSpace($0) }) else { return "" }
        let end = lastIndex(where: { !isSpace($0) })!
        return String(self[start...end])
    }

    /// ASCII-only lowercasing, for protocol tokens such as header names.
    public var asciiLowercased: String {
        String(decoding: utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }, as: UTF8.self)
    }

    /// Whether every scalar is 7-bit ASCII.
    public var isASCII: Bool {
        utf8.allSatisfy { $0 < 0x80 }
    }
}

extension String {
    /// Splits on `separator`, at most once.
    func splitOnce(_ separator: Character) -> (String, String)? {
        guard let found = firstIndex(of: separator) else { return nil }
        return (String(self[..<found]), String(self[self.index(after: found)...]))
    }

    /// Case-insensitive (ASCII) substring search.
    func asciiContains(_ needle: String) -> Bool {
        asciiLowercased.contains(needle.asciiLowercased)
    }
}

enum Bytes {
    static let cr: UInt8 = 0x0D
    static let lf: UInt8 = 0x0A

    /// Splits `bytes` into lines, accepting both CRLF and bare LF endings. The
    /// line terminators are not included.
    static func lines(_ bytes: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
        var result: [ArraySlice<UInt8>] = []
        var start = bytes.startIndex
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if bytes[index] == lf {
                var end = index
                if end > start, bytes[end - 1] == cr { end -= 1 }
                result.append(bytes[start..<end])
                start = index + 1
            }
            index += 1
        }
        if start < bytes.endIndex {
            result.append(bytes[start..<bytes.endIndex])
        }
        return result
    }

    /// The index of the first occurrence of `needle` in `haystack`, at or after `from`.
    static func firstIndex(of needle: [UInt8], in haystack: ArraySlice<UInt8>, from: Int? = nil) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        var index = from ?? haystack.startIndex
        let last = haystack.endIndex - needle.count
        let first = needle[0]
        while index <= last {
            if haystack[index] == first {
                var match = true
                for offset in 1..<needle.count where haystack[index + offset] != needle[offset] {
                    match = false
                    break
                }
                if match { return index }
            }
            index += 1
        }
        return nil
    }
}

/// Percent-decoding, as used by RFC 2231 parameter values.
enum Percent {
    static func decode(_ string: String) -> [UInt8] {
        var output: [UInt8] = []
        let bytes = Array(string.utf8)
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count,
               let high = Hex.value(bytes[index + 1]), let low = Hex.value(bytes[index + 2]) {
                output.append(high << 4 | low)
                index += 3
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return output
    }
}

enum Hex {
    static let digits = Array("0123456789ABCDEF".utf8)

    static func value(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    /// Lowercase hex of `bytes`.
    public static func lower(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Lowercase hex of `bytes`.
public func hexString(_ bytes: [UInt8]) -> String {
    Hex.lower(bytes)
}
