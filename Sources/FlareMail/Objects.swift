import JMAP
import JavaScriptKit
import MailCore
import WorkerKit

/// Who an account Durable Object is serving: passed with every call, since
/// the object itself only knows its name (the account id).
struct AccountContext {
    var accountID: String
    var address: String
    var senderAddresses: [String]

    init(accountID: String, address: String, senderAddresses: [String]) {
        self.accountID = accountID
        self.address = address
        self.senderAddresses = senderAddresses
    }

    init(_ text: String) {
        let json = JSON(text: text)
        accountID = json["accountId"]?.string ?? ""
        address = json["address"]?.string ?? ""
        senderAddresses = json["senders"]?.strings ?? []
    }

    var serialized: String {
        JSON.object(["accountId": .string(accountID), "address": .string(address), "senders": JSON(senderAddresses)]).serialized()
    }
}

/// One user's mailbox: a JMAP account in this object's own SQLite storage,
/// with message sources in the MAIL R2 bucket under `<accountId>/`.
@DurableObject
final class MailboxObject {
    let state: DurableObjectState
    let env: Env
    private var account: MailAccount?

    init(state: DurableObjectState, env: Env) {
        self.state = state
        self.env = env
    }

    private func account(_ contextText: String) throws -> MailAccount {
        let context = AccountContext(contextText)
        if let account, account.accountID == context.accountID {
            account.senderAddresses = ([context.address] + context.senderAddresses).map(\.asciiLowercased)
            return account
        }
        let account = try MailAccount(
            db: DurableObjectSQL(state),
            blobs: R2BlobStore(env.r2("MAIL")),
            transport: SendEmailTransport(env),
            accountID: context.accountID,
            address: context.address,
            senderAddresses: context.senderAddresses,
            environment: Environment(now: JS.now)
        )
        self.account = account
        return account
    }

    /// A JMAP API request: returns `{"status": n, "body": {...}}`.
    @RPC func jmap(_ context: String, _ body: String) async throws -> String {
        let account = try account(context)
        let (status, response) = await account.handle(requestBody: Array(body.utf8))
        return JSON.object(["status": .int(Int64(status)), "body": response]).serialized()
    }

    /// Delivers an inbound message. Returns `{"id": …}`, or `{"error": …}`
    /// with an SMTP-style reason when the mailbox is over quota.
    @RPC func deliver(_ context: String, _ raw: ByteArray, _ quotaBytes: Int) async throws -> String {
        let account = try account(context)
        if quotaBytes > 0, try account.usedBytes() + Int64(raw.bytes.count) > Int64(quotaBytes) {
            return JSON.object(["error": "552 5.2.2 Mailbox full"]).serialized()
        }
        let id = try await account.deliver(raw.bytes)
        return JSON.object(["id": .string(id)]).serialized()
    }

    /// Stores an upload; returns the JMAP upload response object.
    @RPC func upload(_ context: String, _ raw: ByteArray, _ type: String) async throws -> String {
        let account = try account(context)
        // Uploads not used by a message within a week are dropped.
        try await account.expireUploads()
        return try await account.upload(raw.bytes, type: type).serialized()
    }

    /// The type of a blob (`""` when absent); the bytes follow in `blobBytes`.
    @RPC func blobType(_ context: String, _ blobID: String) async throws -> String {
        try await account(context).blob(blobID)?.type ?? ""
    }

    @RPC func blobBytes(_ context: String, _ blobID: String) async throws -> ByteArray {
        ByteArray(try await account(context).blob(blobID)?.bytes ?? [])
    }

    /// The account's current state string, for the event source.
    @RPC func currentState(_ context: String) async throws -> String {
        try account(context).state
    }

    /// Deletes all mail, then all of this object's storage.
    @RPC func destroy(_ context: String) async throws -> Bool {
        try await account(context).destroyAll()
        _ = try await JS.await(state.storage.jsObject.deleteAll!())
        account = nil
        return true
    }
}

/// The provider's directory (domains, accounts, aliases, tokens): one
/// instance, named "directory".
@DurableObject
final class DirectoryObject {
    let state: DurableObjectState
    private var directory: Directory?

    init(state: DurableObjectState, env: Env) {
        self.state = state
    }

    private func load() throws -> Directory {
        if let directory { return directory }
        let directory = try Directory(db: DurableObjectSQL(state), environment: Environment(now: JS.now))
        self.directory = directory
        return directory
    }

    /// Runs operation `op` with JSON arguments. Returns `{"result": …}` or
    /// `{"error": "…", "status": n}`.
    @RPC func call(_ op: String, _ argumentsText: String) async throws -> String {
        let arguments = JSON(text: argumentsText)
        do {
            let result = try perform(op, arguments, try load())
            return JSON.object(["result": result]).serialized()
        } catch let error as Directory.DirectoryError {
            return JSON.object(["error": .string(error.description), "status": .int(Int64(error.status))]).serialized()
        }
    }

    private func perform(_ op: String, _ arguments: JSON, _ directory: Directory) throws -> JSON {
        func string(_ key: String) throws -> String {
            guard let value = arguments[key]?.string else { throw Directory.DirectoryError(400, "\(key) is required") }
            return value
        }
        func password() throws -> Directory.PasswordHash {
            guard let hash = arguments["password"]?["hash"]?.string, let salt = arguments["password"]?["salt"]?.string,
                  let iterations = arguments["password"]?["iterations"]?.int else {
                throw Directory.DirectoryError(400, "password is required")
            }
            return Directory.PasswordHash(hash: hash, salt: salt, iterations: iterations)
        }
        switch op {
        case "domains": return JSON(try directory.domains())
        case "addDomain": return .string(try directory.addDomain(try string("name")))
        case "removeDomain": try directory.removeDomain(try string("name")); return .null
        case "accounts": return .array(try directory.accounts().map(\.json))
        case "account":
            guard let account = try directory.account(try string("address")) else { return .null }
            var json = account.json.object ?? [:]
            json["senders"] = JSON(try directory.senderAddresses(account.address))
            return .object(json)
        case "createAccount":
            return try directory.createAccount(
                address: try string("address"), name: arguments["name"]?.string ?? "",
                password: try password(), quotaBytes: arguments["quotaBytes"]?.int ?? 0
            ).json
        case "updateAccount":
            return try directory.updateAccount(try string("address"), arguments["patch"] ?? [:]).json
        case "deleteAccount": return .string(try directory.deleteAccount(try string("address")))
        case "passwordHash":
            guard let hash = try directory.passwordHash(try string("address")) else { return .null }
            return ["hash": .string(hash.hash), "salt": .string(hash.salt), "iterations": .int(hash.iterations)]
        case "setPassword": try directory.setPassword(try string("address"), try password()); return .null
        case "aliases": return .array(try directory.aliases().map { ["address": .string($0.address), "target": .string($0.target)] })
        case "addAlias": try directory.addAlias(try string("address"), target: try string("target")); return .null
        case "removeAlias": try directory.removeAlias(try string("address")); return .null
        case "resolve":
            guard let route = try directory.resolve(try string("recipient")) else { return .null }
            var json = route.account.json.object ?? [:]
            json["senders"] = JSON(try directory.senderAddresses(route.account.address))
            return .object(json)
        case "addToken":
            try directory.addToken(hash: try string("hash"), address: try string("address"),
                                   label: arguments["label"]?.string ?? "", expiresAt: arguments["expiresAt"]?.int)
            return .null
        case "tokenOwner": return JSON(try directory.tokenOwner(hash: try string("hash")))
        case "revokeToken": try directory.revokeToken(hash: try string("hash")); return .null
        case "revokeTokenID": try directory.revokeToken(id: try string("id"), address: try string("address")); return .null
        case "tokens": return .array(try directory.tokens(try string("address")))
        default: throw Directory.DirectoryError(400, "Unknown directory operation \(op)")
        }
    }
}

/// A typed client for `DirectoryObject`.
struct DirectoryClient {
    let stub: DurableObjectStub

    init(_ env: Env) {
        stub = env.durableObject("DIRECTORY").get(named: "directory")
    }

    struct Failure: Error, CustomStringConvertible {
        var status: Int
        var description: String
    }

    @discardableResult
    func call(_ op: String, _ arguments: JSON = [:]) async throws -> JSON {
        let response = JSON(text: try await stub.call("call", op, arguments.serialized(), as: String.self))
        if let error = response["error"]?.string {
            throw Failure(status: Int(response["status"]?.int ?? 400), description: error)
        }
        return response["result"] ?? .null
    }
}

extension AccountContext {
    /// The context for a directory account object (from `account`/`resolve`).
    init?(directoryAccount json: JSON) {
        guard let accountID = json["accountId"]?.string, let address = json["address"]?.string else { return nil }
        self.init(accountID: accountID, address: address, senderAddresses: json["senders"]?.strings ?? [])
    }

    func stub(_ env: Env) -> DurableObjectStub {
        env.durableObject("MAILBOXES").get(named: accountID)
    }
}
