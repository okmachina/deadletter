/// A mailbox: an optional display name and an addr-spec (RFC 5322 §3.4).
public struct EmailAddress: Sendable, Equatable, Hashable, Codable {
    public var name: String?
    public var address: String

    public init(name: String? = nil, address: String) {
        self.name = name.flatMap { $0.isEmpty ? nil : $0 }
        self.address = address
    }

    /// The local part, before the last `@`.
    public var localPart: String {
        guard let at = address.lastIndex(of: "@") else { return address }
        return String(address[..<at])
    }

    /// The domain, after the last `@`, lowercased.
    public var domain: String {
        guard let at = address.lastIndex(of: "@") else { return "" }
        return String(address[address.index(after: at)...]).asciiLowercased
    }

    /// The address for routing: lowercased, without a `+tag` subaddress.
    public var canonical: String {
        EmailAddress.canonicalize(address)
    }

    /// Lowercases `address` and removes any `+tag` from its local part.
    public static func canonicalize(_ address: String) -> String {
        let lower = address.trimmed.asciiLowercased
        guard let at = lower.lastIndex(of: "@") else { return lower }
        var local = String(lower[..<at])
        let domain = String(lower[lower.index(after: at)...])
        if let plus = local.firstIndex(of: "+"), plus != local.startIndex {
            local = String(local[..<plus])
        }
        return "\(local)@\(domain)"
    }

    /// Whether `address` looks like a deliverable addr-spec: a dot-atom or
    /// quoted local part of at most 64 octets, and a domain of LDH labels
    /// with at least one dot. This is deliberately stricter than RFC 5322 —
    /// it is what outbound mail and account names accept.
    public static func isValid(_ address: String) -> Bool {
        guard address.utf8.count <= 254, let at = address.lastIndex(of: "@") else { return false }
        let local = address[..<at]
        let domain = address[address.index(after: at)...]
        guard !local.isEmpty, local.utf8.count <= 64, !local.hasPrefix("."), !local.hasSuffix("."),
              !local.contains("..") else { return false }
        let localAllowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`{|}~.".unicodeScalars)
        guard local.unicodeScalars.allSatisfy({ localAllowed.contains($0) }) else { return false }
        return isValidDomain(String(domain))
    }

    public static func isValidDomain(_ domain: String) -> Bool {
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, domain.utf8.count <= 253 else { return false }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-".unicodeScalars)
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }

    /// The mailbox formatted for a header: `"Name" <a@b>`, with the name
    /// quoted or RFC 2047-encoded as needed.
    public var headerValue: String {
        guard let name, !name.isEmpty else { return address }
        if !name.isASCII {
            return "\(EncodedWord.encodeIfNeeded(name)) <\(address)>"
        }
        let atext = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`{|}~ ".unicodeScalars)
        if name.unicodeScalars.allSatisfy({ atext.contains($0) }) {
            return "\(name) <\(address)>"
        }
        var quoted = "\""
        for character in name {
            if character == "\"" || character == "\\" { quoted.append("\\") }
            quoted.append(character)
        }
        return quoted + "\" <\(address)>"
    }

    /// A short label for display: the name, or the address.
    public var displayName: String {
        name ?? address
    }

    /// Parses an address-list header value such as `To` or `From`, including
    /// groups (their members are returned flattened), comments, quoted
    /// display names and RFC 2047 encoded-words. Entries without an `@` are
    /// dropped.
    public static func parseList(_ raw: String) -> [EmailAddress] {
        var results: [EmailAddress] = []
        var phrase = ""         // display-name words collected so far
        var angle: String?      // the text inside < >
        var bare = ""           // an addr-spec without angle brackets
        var sawQuotedPhrase = false
        var scalars = Array(raw.unicodeScalars)[...]

        func finishEntry() {
            let name = EncodedWord.decode(phrase.trimmed).trimmed
            if let angle {
                let address = angle.trimmed
                if address.contains("@") {
                    results.append(EmailAddress(name: name.isEmpty ? nil : name, address: stripRoute(address)))
                }
            } else {
                // No angle brackets: the whole phrase is the address.
                let address = (bare + (sawQuotedPhrase ? "" : "")).trimmed
                if address.contains("@") {
                    results.append(EmailAddress(name: nil, address: address.filter { $0 != " " }))
                }
            }
            phrase = ""
            angle = nil
            bare = ""
            sawQuotedPhrase = false
        }

        while let scalar = scalars.popFirst() {
            switch scalar {
            case "\"":
                var quoted = ""
                while let next = scalars.popFirst() {
                    if next == "\\", let escaped = scalars.popFirst() {
                        quoted.unicodeScalars.append(escaped)
                    } else if next == "\"" {
                        break
                    } else {
                        quoted.unicodeScalars.append(next)
                    }
                }
                phrase += quoted
                bare += "\"" + quoted + "\""
                sawQuotedPhrase = true
            case "(":
                // Comment, possibly nested. Used as a name if there is none.
                var depth = 1
                var comment = ""
                while let next = scalars.popFirst() {
                    if next == "\\", let escaped = scalars.popFirst() {
                        comment.unicodeScalars.append(escaped)
                        continue
                    }
                    if next == "(" { depth += 1 }
                    if next == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    comment.unicodeScalars.append(next)
                }
                if angle == nil && bare.contains("@") {
                    // "addr (Name)" style: remember the comment as the name.
                    let address = bare.trimmed
                    if address.contains("@") {
                        results.append(EmailAddress(name: EncodedWord.decode(comment).trimmed, address: address))
                        phrase = ""
                        bare = ""
                        angle = nil
                        sawQuotedPhrase = false
                        // Skip until the next separator.
                        while let next = scalars.first, next != "," { scalars.removeFirst() }
                    }
                }
            case "<":
                var inside = ""
                while let next = scalars.popFirst(), next != ">" {
                    inside.unicodeScalars.append(next)
                }
                angle = inside
            case ":":
                // Group display name: discard it, members follow.
                phrase = ""
                bare = ""
                sawQuotedPhrase = false
            case ";":
                finishEntry()
            case ",":
                finishEntry()
            default:
                if angle == nil {
                    phrase.unicodeScalars.append(scalar)
                    bare.unicodeScalars.append(scalar)
                }
            }
        }
        finishEntry()
        return results
    }

    /// Parses a single mailbox, such as a `From` value or user input.
    public static func parse(_ raw: String) -> EmailAddress? {
        parseList(raw).first
    }

    /// Removes an obsolete source route (`@a,@b:user@c`).
    private static func stripRoute(_ address: String) -> String {
        if address.hasPrefix("@"), let colon = address.firstIndex(of: ":") {
            return String(address[address.index(after: colon)...])
        }
        return address
    }
}

/// Message-ID lists such as `References` and `In-Reply-To`: the `<…>` tokens.
public enum MessageIDList {
    public static func parse(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        var ids: [String] = []
        var current: String?
        for character in raw {
            if character == "<" {
                current = ""
            } else if character == ">" {
                if let id = current, !id.isEmpty { ids.append("<\(id)>") }
                current = nil
            } else if current != nil, character != " ", character != "\t" {
                current!.append(character)
            }
        }
        if ids.isEmpty {
            // Some senders omit the brackets.
            let token = raw.trimmed
            if token.contains("@"), !token.contains(" ") { ids.append("<\(token)>") }
        }
        return ids
    }
}
