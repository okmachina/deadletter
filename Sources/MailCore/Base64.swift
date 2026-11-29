/// Base64 (RFC 4648), tolerant on decode as mail requires: whitespace, line
/// breaks and stray characters are skipped, and missing padding is accepted.
public enum Base64 {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    private static let urlAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    private static let decodeTable: [Int8] = {
        var table = [Int8](repeating: -1, count: 256)
        for (index, byte) in alphabet.enumerated() { table[Int(byte)] = Int8(index) }
        // Accept the URL-safe alphabet too.
        table[Int(UInt8(ascii: "-"))] = 62
        table[Int(UInt8(ascii: "_"))] = 63
        return table
    }()

    /// Encodes `bytes`. With `lineLength`, inserts CRLF every `lineLength`
    /// characters, as MIME bodies need (76).
    public static func encode(_ bytes: some Collection<UInt8>, lineLength: Int? = nil, url: Bool = false) -> String {
        let table = url ? urlAlphabet : alphabet
        let input = Array(bytes)
        var output: [UInt8] = []
        output.reserveCapacity((input.count + 2) / 3 * 4 + input.count / 57 * 2)
        var column = 0
        var index = 0
        func emit(_ byte: UInt8) {
            if let lineLength, column == lineLength {
                output.append(Bytes.cr)
                output.append(Bytes.lf)
                column = 0
            }
            output.append(byte)
            column += 1
        }
        while index + 2 < input.count {
            let value = UInt32(input[index]) << 16 | UInt32(input[index + 1]) << 8 | UInt32(input[index + 2])
            emit(table[Int(value >> 18 & 0x3F)])
            emit(table[Int(value >> 12 & 0x3F)])
            emit(table[Int(value >> 6 & 0x3F)])
            emit(table[Int(value & 0x3F)])
            index += 3
        }
        let remaining = input.count - index
        if remaining > 0 {
            var value = UInt32(input[index]) << 16
            if remaining == 2 { value |= UInt32(input[index + 1]) << 8 }
            emit(table[Int(value >> 18 & 0x3F)])
            emit(table[Int(value >> 12 & 0x3F)])
            if remaining == 2 {
                emit(table[Int(value >> 6 & 0x3F)])
            } else if !url {
                emit(UInt8(ascii: "="))
            }
            if !url { emit(UInt8(ascii: "=")) }
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// Decodes base64 (standard or URL-safe), skipping anything outside the
    /// alphabet and stopping at padding.
    public static func decode(_ input: some Sequence<UInt8>) -> [UInt8] {
        var output: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for byte in input {
            if byte == UInt8(ascii: "=") { break }
            let value = decodeTable[Int(byte)]
            if value < 0 { continue }
            buffer = buffer << 6 | UInt32(value)
            bits += 6
            if bits >= 8 {
                bits -= 8
                output.append(UInt8(buffer >> UInt32(bits) & 0xFF))
            }
        }
        return output
    }

    public static func decode(_ string: String) -> [UInt8] {
        decode(string.utf8)
    }
}
