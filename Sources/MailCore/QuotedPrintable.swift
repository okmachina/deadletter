/// Quoted-printable (RFC 2045 §6.7) and the "Q" encoding of RFC 2047 headers.
public enum QuotedPrintable {
    /// Decodes a quoted-printable body. Soft line breaks (`=` at the end of a
    /// line) are removed, hard line breaks are normalized to CRLF, and a
    /// malformed `=` escape is kept literally.
    public static func decode(_ input: some Collection<UInt8>, header: Bool = false) -> [UInt8] {
        let bytes = Array(input)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "=") {
                // Soft line break: "=" then optional trailing whitespace, then (CR)LF.
                var lookahead = index + 1
                while lookahead < bytes.count, bytes[lookahead] == 0x20 || bytes[lookahead] == 0x09 { lookahead += 1 }
                if lookahead < bytes.count, bytes[lookahead] == Bytes.cr, lookahead + 1 < bytes.count, bytes[lookahead + 1] == Bytes.lf {
                    index = lookahead + 2
                    continue
                }
                if lookahead < bytes.count, bytes[lookahead] == Bytes.lf {
                    index = lookahead + 1
                    continue
                }
                if lookahead == bytes.count {
                    index = lookahead
                    continue
                }
                if index + 2 < bytes.count, let high = Hex.value(bytes[index + 1]), let low = Hex.value(bytes[index + 2]) {
                    output.append(high << 4 | low)
                    index += 3
                    continue
                }
                output.append(byte)
                index += 1
            } else if header, byte == UInt8(ascii: "_") {
                output.append(0x20)
                index += 1
            } else {
                output.append(byte)
                index += 1
            }
        }
        return output
    }

    /// Encodes `bytes` as a quoted-printable body with lines of at most 76
    /// characters. Line breaks in the input (LF or CRLF) become CRLF.
    public static func encode(_ input: some Collection<UInt8>) -> String {
        let bytes = Array(input)
        var output: [UInt8] = []
        var line: [UInt8] = []

        func flush(soft: Bool) {
            output.append(contentsOf: line)
            if soft { output.append(UInt8(ascii: "=")) }
            output.append(Bytes.cr)
            output.append(Bytes.lf)
            line.removeAll(keepingCapacity: true)
        }

        func append(_ token: [UInt8]) {
            if line.count + token.count > 75 { flush(soft: true) }
            line.append(contentsOf: token)
        }

        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == Bytes.cr, index + 1 < bytes.count, bytes[index + 1] == Bytes.lf {
                index += 1
                continue
            }
            if byte == Bytes.lf {
                // Trailing whitespace before a hard break must be encoded.
                if let last = line.last, last == 0x20 || last == 0x09 {
                    line.removeLast()
                    append(escape(last))
                }
                flush(soft: false)
                index += 1
                continue
            }
            let printable = (byte >= 33 && byte <= 126 && byte != UInt8(ascii: "=")) || byte == 0x20 || byte == 0x09
            // A line starting with "." or "From " is safer encoded.
            if printable && !(line.isEmpty && byte == UInt8(ascii: ".")) {
                append([byte])
            } else {
                append(escape(byte))
            }
            index += 1
        }
        if let last = line.last, last == 0x20 || last == 0x09 {
            line.removeLast()
            append(escape(last))
        }
        output.append(contentsOf: line)
        return String(decoding: output, as: UTF8.self)
    }

    static func escape(_ byte: UInt8) -> [UInt8] {
        [UInt8(ascii: "="), Hex.digits[Int(byte >> 4)], Hex.digits[Int(byte & 0x0F)]]
    }
}
