import MailCore

/// A value bound to or read from SQL.
public enum SQLValue: Sendable, Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob([UInt8])

    public var int: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int64(value)
        case .text(let value): return Int64(value)
        default: return nil
        }
    }

    public var text: String? {
        switch self {
        case .text(let value): return value
        case .int(let value): return String(value)
        default: return nil
        }
    }

    public var bool: Bool { (int ?? 0) != 0 }
}

extension SQLValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .text(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(nilLiteral: ()) { self = .null }
    public init(_ value: String?) { self = value.map(SQLValue.text) ?? .null }
    public init(_ value: Int64) { self = .int(value) }
    public init(_ value: Int) { self = .int(Int64(value)) }
    public init(_ value: Bool) { self = .int(value ? 1 : 0) }
}

public typealias SQLRow = [String: SQLValue]

/// A synchronous SQLite database: a Durable Object's `ctx.storage.sql`, or
/// SQLite itself in tests.
public protocol SQLDatabase: AnyObject {
    /// Runs one statement with `?` placeholders bound to `arguments`.
    @discardableResult
    func execute(_ sql: String, _ arguments: [SQLValue]) throws -> [SQLRow]
}

extension SQLDatabase {
    @discardableResult
    public func execute(_ sql: String, _ arguments: SQLValue...) throws -> [SQLRow] {
        try execute(sql, arguments)
    }
}

/// Byte storage for message sources and uploads: an R2 bucket in production.
public protocol BlobStore: AnyObject {
    func get(_ key: String) async throws -> [UInt8]?
    func put(_ key: String, _ bytes: [UInt8], contentType: String) async throws
    func delete(_ keys: [String]) async throws
}

/// Sends a message: the Workers `send_email` binding in production.
public protocol MailTransport: AnyObject {
    func send(from: String, recipients: [String], raw: [UInt8]) async throws
}

/// An in-memory blob store, for tests and local tools.
public final class MemoryBlobStore: BlobStore, @unchecked Sendable {
    public var objects: [String: [UInt8]] = [:]
    public init() {}
    public func get(_ key: String) async throws -> [UInt8]? { objects[key] }
    public func put(_ key: String, _ bytes: [UInt8], contentType: String) async throws { objects[key] = bytes }
    public func delete(_ keys: [String]) async throws { for key in keys { objects[key] = nil } }
}

/// Records what it would send, for tests.
public final class RecordingTransport: MailTransport, @unchecked Sendable {
    public struct Sent: Sendable {
        public var from: String
        public var recipients: [String]
        public var raw: [UInt8]
    }
    public var sent: [Sent] = []
    public var failure: (any Error)?
    public init() {}
    public func send(from: String, recipients: [String], raw: [UInt8]) async throws {
        if let failure { throw failure }
        sent.append(Sent(from: from, recipients: recipients, raw: raw))
    }
}

/// Generates ids and reads the clock; injectable so tests are deterministic.
public struct Environment: Sendable {
    public var now: @Sendable () -> Int64
    public var randomID: @Sendable () -> String

    public init(now: @escaping @Sendable () -> Int64, randomID: @escaping @Sendable () -> String = Environment.defaultRandomID) {
        self.now = now
        self.randomID = randomID
    }

    /// 16 random bytes in a URL-safe, case-insensitive-safe alphabet.
    @Sendable public static func defaultRandomID() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<20).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] })
    }
}

// MARK: - JSON stored in TEXT columns

extension SQLValue {
    /// Parses a TEXT column that holds JSON.
    var json: JSON {
        guard let text, let value = try? JSON.parse(text) else { return .null }
        return value
    }
}

extension JSON {
    var sql: SQLValue { .text(serialized()) }
}

extension EmailAddress {
    var json: JSON {
        ["name": JSON(name), "email": .string(address)]
    }

    init?(json: JSON) {
        guard let email = json["email"]?.string else { return nil }
        self.init(name: json["name"]?.string, address: email)
    }
}

extension Array where Element == EmailAddress {
    var json: JSON {
        isEmpty ? .null : .array(map(\.json))
    }
}
