/// Converts bytes in a MIME charset to a Swift string.
///
/// UTF-8 and the single-byte Western charsets cover the overwhelming majority
/// of mail; anything else is decoded as UTF-8 when it is valid UTF-8 and as
/// Latin-1 otherwise, so text is never lost entirely.
public enum Charset {
    public static func decode(_ bytes: some Collection<UInt8>, charset: String?) -> String {
        let name = (charset ?? "utf-8").trimmed.asciiLowercased
        switch name {
        case "utf-8", "utf8", "us-ascii", "ascii", "ansi_x3.4-1968", "":
            return String(decoding: bytes, as: UTF8.self)
        case "iso-8859-1", "latin1", "iso8859-1", "iso_8859-1", "l1":
            return latin1(bytes)
        case "windows-1252", "cp1252", "x-cp1252":
            return windows1252(bytes)
        case "iso-8859-15", "latin-9", "iso8859-15":
            return latin9(bytes)
        case "utf-16", "utf-16be", "utf-16le":
            return utf16(Array(bytes), littleEndian: name == "utf-16le")
        default:
            return isValidUTF8(bytes) ? String(decoding: bytes, as: UTF8.self) : windows1252(bytes)
        }
    }

    static func isValidUTF8(_ bytes: some Collection<UInt8>) -> Bool {
        var iterator = bytes.makeIterator()
        var decoder = UTF8()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }

    static func latin1(_ bytes: some Collection<UInt8>) -> String {
        var string = ""
        string.unicodeScalars.append(contentsOf: bytes.map { Unicode.Scalar($0) })
        return string
    }

    static func latin9(_ bytes: some Collection<UInt8>) -> String {
        var string = ""
        for byte in bytes {
            let scalar: UInt32
            switch byte {
            case 0xA4: scalar = 0x20AC
            case 0xA6: scalar = 0x0160
            case 0xA8: scalar = 0x0161
            case 0xB4: scalar = 0x017D
            case 0xB8: scalar = 0x017E
            case 0xBC: scalar = 0x0152
            case 0xBD: scalar = 0x0153
            case 0xBE: scalar = 0x0178
            default: scalar = UInt32(byte)
            }
            string.unicodeScalars.append(Unicode.Scalar(scalar)!)
        }
        return string
    }

    private static let cp1252High: [UInt32] = [
        0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F,
        0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178,
    ]

    static func windows1252(_ bytes: some Collection<UInt8>) -> String {
        var string = ""
        for byte in bytes {
            let scalar = (0x80...0x9F).contains(byte) ? cp1252High[Int(byte - 0x80)] : UInt32(byte)
            string.unicodeScalars.append(Unicode.Scalar(scalar)!)
        }
        return string
    }

    static func utf16(_ bytes: [UInt8], littleEndian: Bool) -> String {
        var little = littleEndian
        var start = 0
        if bytes.count >= 2 {
            if bytes[0] == 0xFF, bytes[1] == 0xFE { little = true; start = 2 }
            else if bytes[0] == 0xFE, bytes[1] == 0xFF { little = false; start = 2 }
        }
        var units: [UInt16] = []
        var index = start
        while index + 1 < bytes.count {
            let a = UInt16(bytes[index]), b = UInt16(bytes[index + 1])
            units.append(little ? b << 8 | a : a << 8 | b)
            index += 2
        }
        return String(decoding: units, as: UTF16.self)
    }
}
