/// Dates as mail and JMAP spell them, without Foundation. Times are Unix
/// seconds (UTC).
public enum MailDate {
    private static let days = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// Days since 1970-01-01 to (year, month 1-12, day 1-31). Howard Hinnant's civil_from_days.
    static func civil(fromDays z0: Int) -> (Int, Int, Int) {
        let z = z0 + 719468
        let era = (z >= 0 ? z : z - 146096) / 146097
        let doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (m <= 2 ? y + 1 : y, m, d)
    }

    /// (year, month, day) to days since 1970-01-01.
    static func days(fromCivil year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = month > 2 ? month - 3 : month + 9
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    private static func pad(_ value: Int, _ width: Int = 2) -> String {
        let string = String(value)
        return String(repeating: "0", count: max(0, width - string.count)) + string
    }

    private static func split(_ seconds: Int64) -> (days: Int, hour: Int, minute: Int, second: Int) {
        var days = Int(seconds / 86400)
        var rest = Int(seconds % 86400)
        if rest < 0 { rest += 86400; days -= 1 }
        return (days, rest / 3600, rest % 3600 / 60, rest % 60)
    }

    /// RFC 5322 date-time in UTC: `Sun, 29 Nov 2026 17:56:56 +0000`.
    public static func rfc5322(_ seconds: Int64) -> String {
        let (days, hour, minute, second) = split(seconds)
        let (y, m, d) = civil(fromDays: days)
        let weekday = Self.days[((days % 7) + 7) % 7]
        return "\(weekday), \(d) \(months[m - 1]) \(y) \(pad(hour)):\(pad(minute)):\(pad(second)) +0000"
    }

    /// JMAP UTCDate (RFC 3339 in UTC): `2026-11-29T17:56:56Z`.
    public static func utc(_ seconds: Int64) -> String {
        let (days, hour, minute, second) = split(seconds)
        let (y, m, d) = civil(fromDays: days)
        return "\(pad(y, 4))-\(pad(m))-\(pad(d))T\(pad(hour)):\(pad(minute)):\(pad(second))Z"
    }

    /// Parses an RFC 3339 date-time (`2026-11-29T17:56:56Z`, `…+01:00`,
    /// fractional seconds allowed).
    public static func parseRFC3339(_ string: String) -> Int64? {
        let s = Array(string.utf8)
        guard s.count >= 19 else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for index in range {
                guard s[index] >= 0x30, s[index] <= 0x39 else { return nil }
                value = value * 10 + Int(s[index] - 0x30)
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        var index = 19
        if index < s.count, s[index] == UInt8(ascii: ".") {
            index += 1
            while index < s.count, s[index] >= 0x30, s[index] <= 0x39 { index += 1 }
        }
        var offset = 0
        if index < s.count {
            switch s[index] {
            case UInt8(ascii: "Z"), UInt8(ascii: "z"):
                break
            case UInt8(ascii: "+"), UInt8(ascii: "-"):
                guard s.count >= index + 6, let oh = number((index + 1)..<(index + 3)), let om = number((index + 4)..<(index + 6)) else { return nil }
                offset = (oh * 3600 + om * 60) * (s[index] == UInt8(ascii: "-") ? -1 : 1)
            default:
                return nil
            }
        }
        return Int64(days(fromCivil: year, month, day)) * 86400 + Int64(hour * 3600 + minute * 60 + second - offset)
    }

    /// Parses an RFC 5322 date-time, tolerating the common deviations
    /// (missing weekday or seconds, two-digit years, named zones, comments).
    public static func parseRFC5322(_ raw: String) -> Int64? {
        var tokens = raw.replacingCommas()
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
            .filter { !$0.hasPrefix("(") }
        if let first = tokens.first, Int(first) == nil { tokens.removeFirst() } // weekday
        guard tokens.count >= 4, let day = Int(tokens[0]),
              let monthIndex = months.firstIndex(where: { $0.asciiLowercased == tokens[1].prefix(3).asciiLowercased }),
              var year = Int(tokens[2]) else { return nil }
        if year < 50 { year += 2000 } else if year < 1000 { year += 1900 }
        let timeParts = tokens[3].split(separator: ":").compactMap { Int($0) }
        guard timeParts.count >= 2 else { return nil }
        let second = timeParts.count > 2 ? timeParts[2] : 0
        var offset = 0
        if tokens.count > 4 {
            let zone = tokens[4]
            if (zone.hasPrefix("+") || zone.hasPrefix("-")), zone.count == 5, let value = Int(zone.dropFirst()) {
                offset = (value / 100 * 3600 + value % 100 * 60) * (zone.hasPrefix("-") ? -1 : 1)
            } else {
                let named: [String: Int] = ["est": -5, "edt": -4, "cst": -6, "cdt": -5, "mst": -7, "mdt": -6, "pst": -8, "pdt": -7]
                offset = (named[zone.asciiLowercased] ?? 0) * 3600
            }
        }
        guard (1...31).contains(day) else { return nil }
        return Int64(days(fromCivil: year, monthIndex + 1, day)) * 86400
            + Int64(timeParts[0] * 3600 + timeParts[1] * 60 + second - offset)
    }
}

extension String {
    fileprivate func replacingCommas() -> String {
        String(map { $0 == "," ? " " : $0 })
    }
}
