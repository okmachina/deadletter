import JMAP
import JavaScriptEventLoop
import JavaScriptKit
import MailCore
import WorkerKit

// Adapters from the runtime's JavaScript APIs to the JMAP module's storage
// protocols, and small helpers for bytes, time and WebCrypto.

/// Bytes passed over Workers RPC as a `Uint8Array`, converting to and from
/// `[UInt8]` in one copy rather than element by element.
struct ByteArray: ConstructibleFromJSValue, ConvertibleToJSValue, @unchecked Sendable {
    var bytes: [UInt8]

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    static func construct(from value: JSValue) -> ByteArray? {
        guard let object = value.object else { return nil }
        return ByteArray(JS.bytes(object))
    }

    var jsValue: JSValue {
        JSTypedArray<UInt8>(bytes).jsValue
    }
}

enum JS {
    /// Unix time in seconds.
    static func now() -> Int64 {
        Int64((JSObject.global.Date.object!.now!().number ?? 0) / 1000)
    }

    /// The bytes of a `Uint8Array`, `ArrayBuffer` or other buffer source.
    static func bytes(_ object: JSObject) -> [UInt8] {
        let array = JSObject.global.Uint8Array.object!.new(object)
        return JSTypedArray<UInt8>(unsafelyWrapping: array).withUnsafeBytes { Array($0) }
    }

    /// Awaits a promise or RPC thenable.
    static func await(_ value: JSValue) async throws -> JSValue {
        let promise = JSObject.global.Promise.object!.resolve!(value).object!
        return try await JSPromise(promise)!.value
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        let array = JSTypedArray<UInt8>(length: count)
        _ = JSObject.global.crypto.object!.getRandomValues!(array.jsValue)
        return array.withUnsafeBytes { Array($0) }
    }

    static func sha256(_ bytes: [UInt8]) async throws -> [UInt8] {
        let subtle = JSObject.global.crypto.object!.subtle.object!
        let digest = try await self.await(subtle.digest!("SHA-256", JSTypedArray<UInt8>(bytes).jsValue))
        return self.bytes(digest.object!)
    }

    static func sha256Hex(_ text: String) async throws -> String {
        hexString(try await sha256(Array(text.utf8)))
    }

    /// PBKDF2-HMAC-SHA256, 32 bytes. Workers cap iterations at 100,000.
    static func pbkdf2(password: String, salt: [UInt8], iterations: Int) async throws -> [UInt8] {
        let subtle = JSObject.global.crypto.object!.subtle.object!
        let key = try await self.await(subtle.importKey!(
            "raw", JSTypedArray<UInt8>(Array(password.utf8)).jsValue, "PBKDF2", false, ["deriveBits"]
        ))
        let parameters = JSObject()
        parameters["name"] = "PBKDF2"
        parameters["hash"] = "SHA-256"
        parameters["salt"] = JSTypedArray<UInt8>(salt).jsValue
        parameters["iterations"] = .number(Double(iterations))
        let bits = try await self.await(subtle.deriveBits!(parameters, key, 256))
        return self.bytes(bits.object!)
    }

    /// Compares without an early exit, so timing reveals nothing about where
    /// two secrets differ.
    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }

    static func log(_ message: String) {
        _ = JSObject.global.console.object!.log!(message)
    }

    static func error(_ message: String) {
        _ = JSObject.global.console.object!.error!(message)
    }
}

/// A Durable Object's `ctx.storage.sql` as a `SQLDatabase`.
final class DurableObjectSQL: SQLDatabase, @unchecked Sendable {
    let sql: JSObject

    init(_ state: DurableObjectState) {
        sql = state.storage.jsObject.sql.object!
    }

    @discardableResult
    func execute(_ query: String, _ arguments: [SQLValue]) throws -> [JMAP.SQLRow] {
        guard let exec = sql["exec"].function else {
            throw JSException(message: "ctx.storage.sql.exec is not a function")
        }
        var jsArguments: [any ConvertibleToJSValue] = [query]
        for argument in arguments {
            switch argument {
            case .null: jsArguments.append(JSValue.null)
            case .int(let value): jsArguments.append(Double(value))
            case .double(let value): jsArguments.append(value)
            case .text(let value): jsArguments.append(value)
            case .blob(let value): jsArguments.append(JSTypedArray<UInt8>(value).jsObject.buffer)
            }
        }
        let cursor = try exec.throws(this: sql, arguments: jsArguments)
        guard let rows = cursor.object?.toArray?().object.flatMap(JSArray.init) else { return [] }
        let keys = JSObject.global.Object.object!
        return rows.compactMap { value -> JMAP.SQLRow? in
            guard let object = value.object, let names = keys.keys!(object).object.flatMap(JSArray.init) else { return nil }
            var row: JMAP.SQLRow = [:]
            for name in names.compactMap(\.string) {
                let column = object[name]
                if let number = column.number {
                    row[name] = number == number.rounded() && abs(number) < 9.007199254740992e15 ? .int(Int64(number)) : .double(number)
                } else if let text = column.string {
                    row[name] = .text(text)
                } else if let buffer = column.object {
                    row[name] = .blob(JS.bytes(buffer))
                } else {
                    row[name] = .null
                }
            }
            return row
        }
    }
}

/// An R2 bucket as a `BlobStore`.
final class R2BlobStore: BlobStore, @unchecked Sendable {
    let bucket: R2Bucket

    init(_ bucket: R2Bucket) {
        self.bucket = bucket
    }

    func get(_ key: String) async throws -> [UInt8]? {
        try await bucket.get(key)?.bytes()
    }

    func put(_ key: String, _ bytes: [UInt8], contentType: String) async throws {
        try await bucket.put(key, bytes, httpMetadata: R2HTTPMetadata(contentType: contentType))
    }

    func delete(_ keys: [String]) async throws {
        guard !keys.isEmpty else { return }
        try await bucket.delete(keys)
    }
}

/// The `send_email` binding as a `MailTransport`. It sends one message per
/// recipient, because the binding's `EmailMessage` takes a single envelope
/// recipient. `JavaScript/index.mjs` defines `__flaremailSend`, which needs
/// `EmailMessage` from the `cloudflare:email` module.
final class SendEmailTransport: MailTransport, @unchecked Sendable {
    let binding: JSObject

    init?(_ env: Env, name: String = "SEND_EMAIL") {
        guard let binding = env.jsObject[name].object else { return nil }
        self.binding = binding
    }

    func send(from: String, recipients: [String], raw: [UInt8]) async throws {
        guard let send = JSObject.global.__flaremailSend.function else {
            throw JSException(message: "globalThis.__flaremailSend is missing; deploy with JavaScript/index.mjs as the entry point")
        }
        for recipient in recipients {
            _ = try await JS.await(send(binding, from, recipient, JSTypedArray<UInt8>(raw).jsValue))
        }
    }
}

extension JSON {
    /// Parses JSON text received over RPC; malformed input becomes null.
    init(text: String) {
        self = (try? JSON.parse(text)) ?? .null
    }
}
