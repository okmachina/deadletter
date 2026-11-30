import JMAP
import JavaScriptKit
import MailCore
import WorkerKit

/// The admin JSON API, for scripts and provisioning (bearer ADMIN_TOKEN):
///
///     GET    /api/admin/domains              POST /api/admin/domains {"name"}
///     DELETE /api/admin/domains/{name}
///     GET    /api/admin/accounts             POST /api/admin/accounts {"address","password","name","quotaBytes"}
///     PATCH  /api/admin/accounts/{address}   {"name","quotaBytes","disabled","forwardTo","password"}
///     DELETE /api/admin/accounts/{address}
///     GET    /api/admin/aliases              POST /api/admin/aliases {"address","target"}
///     DELETE /api/admin/aliases/{address}
enum AdminAPI {
    static func handle(_ req: Request, path: String, env: Env, ctx: Context) async throws -> Response {
        let segments = path.split(separator: "/").map { HTTP.percentDecode(String($0)) }
        let directory = DirectoryClient(env)
        let body = req.method == "POST" || req.method == "PATCH" ? JSON(text: try await req.text()) : JSON.null
        do {
            switch (req.method, segments.first ?? "", segments.count) {
            case ("GET", "domains", 1):
                return HTTP.json(try await directory.call("domains"))
            case ("POST", "domains", 1):
                return HTTP.json(try await directory.call("addDomain", ["name": body["name"] ?? .null]), status: 201)
            case ("DELETE", "domains", 2):
                _ = try await directory.call("removeDomain", ["name": .string(segments[1])])
                return .empty()

            case ("GET", "accounts", 1):
                return HTTP.json(try await directory.call("accounts"))
            case ("POST", "accounts", 1):
                let account = try await Provisioning.createAccount(
                    address: body["address"]?.string ?? "", password: body["password"]?.string ?? "",
                    name: body["name"]?.string ?? "", quotaBytes: body["quotaBytes"]?.int ?? 0, env: env
                )
                return HTTP.json(account, status: 201)
            case ("PATCH", "accounts", 2):
                var patch = body.object ?? [:]
                if let password = patch.removeValue(forKey: "password")?.string {
                    try await Provisioning.setPassword(address: segments[1], password: password, env: env)
                }
                let account = patch.isEmpty
                    ? try await directory.call("account", ["address": .string(segments[1])])
                    : try await directory.call("updateAccount", ["address": .string(segments[1]), "patch": .object(patch)])
                Auth.flushCache()
                return HTTP.json(account)
            case ("DELETE", "accounts", 2):
                try await Provisioning.deleteAccount(address: segments[1], env: env)
                return .empty()

            case ("GET", "aliases", 1):
                return HTTP.json(try await directory.call("aliases"))
            case ("POST", "aliases", 1):
                _ = try await directory.call("addAlias", ["address": body["address"] ?? .null, "target": body["target"] ?? .null])
                Auth.flushCache()
                return .empty(status: 201)
            case ("DELETE", "aliases", 2):
                _ = try await directory.call("removeAlias", ["address": .string(segments[1])])
                Auth.flushCache()
                return .empty()
            default:
                return HTTP.problem(404, "Not Found")
            }
        } catch let failure as DirectoryClient.Failure {
            return HTTP.problem(failure.status, failure.description)
        } catch let failure as Provisioning.Failure {
            return HTTP.problem(400, failure.description)
        }
    }
}

/// Account lifecycle shared by the admin API and the admin pages.
enum Provisioning {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static func createAccount(address: String, password: String, name: String, quotaBytes: Int64, env: Env) async throws -> JSON {
        if let problem = Auth.validatePassword(password) { throw Failure(description: problem) }
        let hash = try await Auth.hash(password: password)
        return try await DirectoryClient(env).call("createAccount", [
            "address": .string(address), "name": .string(name), "password": hash.json, "quotaBytes": .int(quotaBytes),
        ])
    }

    static func setPassword(address: String, password: String, env: Env) async throws {
        if let problem = Auth.validatePassword(password) { throw Failure(description: problem) }
        let hash = try await Auth.hash(password: password)
        _ = try await DirectoryClient(env).call("setPassword", ["address": .string(address), "password": hash.json])
        Auth.flushCache()
    }

    /// Removes the account from the directory, then destroys its mail.
    static func deleteAccount(address: String, env: Env) async throws {
        let directory = DirectoryClient(env)
        guard let account = try await directory.call("account", ["address": .string(address)]).object,
              let context = AccountContext(directoryAccount: .object(account)) else {
            throw DirectoryClient.Failure(status: 404, description: "No such account")
        }
        _ = try await directory.call("deleteAccount", ["address": .string(address)])
        Auth.flushCache()
        _ = try await context.stub(env).call("destroy", context.serialized, as: Bool.self)
    }
}
