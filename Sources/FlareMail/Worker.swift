import JMAP
import JavaScriptKit
import MailCore
import WorkerKit

/// The worker's HTTP entry point. Routes:
///
/// - JMAP (RFC 8620): `/.well-known/jmap`, `/jmap/session`, `/jmap/api`,
///   `/jmap/upload/{accountId}/`, `/jmap/download/{accountId}/{blobId}/{name}`,
///   `/jmap/eventsource`.
/// - `/auth/token`: exchange Basic credentials for an API token.
/// - `/api/admin/…`: the admin JSON API (bearer ADMIN_TOKEN).
/// - `/`, `/login`, `/account/…`, `/admin/…`: the web pages.
/// - `/__flaremail/inbound`: inbound mail, reachable only from the `email`
///   handler in `JavaScript/index.mjs`.
@Event(.fetch)
func fetch(req: Request, env: Env, ctx: Context) async throws -> Response {
    let url = HTTP.URLParts(req)
    let path = url.path
    let method = req.method

    if path == "/__flaremail/inbound" {
        // The email handler passes the message on an env that inherits the
        // real one; an HTTP request can never set this property.
        guard method == "POST", let email = env.jsObject.__flaremailEmail.object else {
            return .error("Not Found", 404)
        }
        return try await Inbound.handle(req, email: email, env: env)
    }

    if path == "/.well-known/jmap" || path.hasPrefix("/jmap/") {
        if method == "OPTIONS" { return HTTP.withCORS(.empty(status: 204)) }
        return HTTP.withCORS(try await JMAPRoutes.handle(req, url: url, env: env))
    }
    if path == "/auth/token" {
        return try await tokenRoute(req, env: env)
    }
    if path.hasPrefix("/api/admin/") {
        guard try await Auth.isAdmin(req, env: env) else { return HTTP.problem(401, "Admin token required") }
        return try await AdminAPI.handle(req, path: String(path.dropFirst("/api/admin".count)), env: env, ctx: ctx)
    }
    if path == "/health" {
        return .ok("ok")
    }
    return try await WebRoutes.handle(req, url: url, env: env, ctx: ctx)
}

/// `POST /auth/token` with Basic credentials returns a new API token;
/// `DELETE /auth/token` with a bearer token revokes it.
private func tokenRoute(_ req: Request, env: Env) async throws -> Response {
    switch req.method {
    case "POST":
        guard let user = try await Auth.user(req, env: env, allowCookie: false),
              req.headers.get("authorization")?.asciiLowercased.hasPrefix("basic ") == true else {
            return HTTP.unauthorized()
        }
        let body = JSON(text: (try? await req.text()) ?? "")
        let (token, hash) = try await Auth.newToken()
        let expiresIn = body["expiresInDays"]?.int.map { $0 * 86400 }
        try await DirectoryClient(env).call("addToken", [
            "hash": .string(hash), "address": .string(user.context.address),
            "label": .string(body["label"]?.string ?? "api"),
            "expiresAt": expiresIn.map { .int(JS.now() + $0) } ?? .null,
        ])
        return HTTP.json(["token": .string(token), "address": .string(user.context.address)], status: 201)
    case "DELETE":
        guard let header = req.headers.get("authorization"), header.asciiLowercased.hasPrefix("bearer ") else {
            return HTTP.unauthorized()
        }
        let hash = try await JS.sha256Hex(String(header.dropFirst(7)).trimmed)
        try await DirectoryClient(env).call("revokeToken", ["hash": .string(hash)])
        Auth.flushCache()
        return .empty()
    default:
        return .error("Method Not Allowed", 405)
    }
}

/// The JMAP endpoints. All need Basic or bearer authentication; cookies
/// are not accepted, so cross-origin pages can't act on a signed-in user.
enum JMAPRoutes {
    static func handle(_ req: Request, url: HTTP.URLParts, env: Env) async throws -> Response {
        guard let user = try await Auth.user(req, env: env, allowCookie: false) else {
            return HTTP.unauthorized()
        }
        let context = user.context
        let stub = context.stub(env)
        let path = url.path
        let method = req.method

        switch (method, path) {
        case ("GET", "/.well-known/jmap"), ("GET", "/jmap/session"):
            let base = env.variable("PUBLIC_URL").map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 } ?? url.origin
            return HTTP.json(Session.object(username: context.address, accountID: context.accountID, baseURL: base))

        case ("POST", "/jmap/api"):
            if let length = req.headers.get("content-length").flatMap({ Int64($0) }), length > Limits.maxSizeRequest {
                return HTTP.json(RequestError.limit("maxSizeRequest", "The request is too large").json, status: 400)
            }
            let body = try await req.text()
            guard Int64(body.utf8.count) <= Limits.maxSizeRequest else {
                return HTTP.json(RequestError.limit("maxSizeRequest", "The request is too large").json, status: 400)
            }
            let result = JSON(text: try await stub.call("jmap", context.serialized, body, as: String.self))
            return HTTP.json(result["body"] ?? .null, status: Int(result["status"]?.int ?? 500))

        case ("GET", "/jmap/eventsource"):
            // A single StateChange, then the connection closes and the client
            // reconnects after `retry` ms: push by polling, without holding a
            // connection open in the worker.
            let state = try await stub.call("currentState", context.serialized, as: String.self)
            let types: JSON = ["Email": .string(state), "Mailbox": .string(state), "Thread": .string(state),
                               "EmailDelivery": .string(state), "Identity": .string(state), "EmailSubmission": .string(state)]
            let change: JSON = ["@type": "StateChange", "changed": [context.accountID: types]]
            let ping = url.parameter("ping").flatMap { Int($0) } ?? 0
            let retry = max(15, min(ping > 0 ? ping : 30, 300)) * 1000
            let body = "retry: \(retry)\nevent: state\ndata: \(change.serialized())\n\n"
            return Response(status: 200, headers: [
                ("content-type", "text/event-stream; charset=utf-8"), ("cache-control", "no-cache"),
            ], body: Array(body.utf8))

        default:
            break
        }

        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map { HTTP.percentDecode(String($0)) }
        if method == "POST", segments.count == 3, segments[0] == "jmap", segments[1] == "upload" {
            guard segments[2] == context.accountID else { return HTTP.problem(404, "No such account") }
            if let length = req.headers.get("content-length").flatMap({ Int64($0) }), length > Limits.maxSizeUpload {
                return HTTP.problem(413, "Uploads are limited to \(Limits.maxSizeUpload) bytes")
            }
            let bytes = try await req.bytes()
            guard Int64(bytes.count) <= Limits.maxSizeUpload else {
                return HTTP.problem(413, "Uploads are limited to \(Limits.maxSizeUpload) bytes")
            }
            let type = req.headers.get("content-type") ?? "application/octet-stream"
            let result = try await stub.call("upload", context.serialized, ByteArray(bytes), type, as: String.self)
            return HTTP.json(JSON(text: result), status: 201)
        }
        if method == "GET", segments.count >= 4, segments[0] == "jmap", segments[1] == "download" {
            guard segments[2] == context.accountID else { return HTTP.problem(404, "No such account") }
            let blobID = segments[3]
            let name = segments.count > 4 ? segments[4] : blobID
            let storedType = try await stub.call("blobType", context.serialized, blobID, as: String.self)
            guard !storedType.isEmpty else { return HTTP.problem(404, "No such blob") }
            let bytes = try await stub.call("blobBytes", context.serialized, blobID, as: ByteArray.self).bytes
            let type = url.parameter("type").flatMap { $0.isEmpty ? nil : $0 } ?? storedType
            return Response(status: 200, headers: [
                ("content-type", type),
                ("content-disposition", "attachment; filename*=UTF-8''\(HTTP.percentEncode(name))"),
                ("x-content-type-options", "nosniff"),
                ("content-security-policy", "sandbox; default-src 'none'"),
                ("cache-control", "private, max-age=31536000, immutable"),
            ], body: bytes)
        }
        return HTTP.problem(404, "Not Found")
    }
}

/// Receives mail from Cloudflare Email Routing (see `JavaScript/index.mjs`).
///
/// The response tells the JavaScript handler what to do: 200 with
/// `{"forward": [...]}` accepts the message (and forwards copies); a 5xx
/// with an SMTP reply as its body rejects it permanently; anything thrown
/// is a temporary failure that the sender retries.
enum Inbound {
    static let maxSize = 25 * 1024 * 1024

    static func handle(_ req: Request, email: JSObject, env: Env) async throws -> Response {
        let recipient = email.to.string ?? ""
        let sender = email.from.string ?? ""
        if let size = email.size.number, Int(size) > maxSize {
            return .text("552 5.3.4 Message too big", status: 552)
        }
        guard let route = try await DirectoryClient(env).call("resolve", ["recipient": .string(recipient)]).object,
              let context = AccountContext(directoryAccount: .object(route)) else {
            JS.log("flaremail: rejected mail from \(sender) to unknown recipient \(recipient)")
            return .text("550 5.1.1 <\(recipient)>: Recipient address rejected: no such user", status: 550)
        }
        let raw = try await req.bytes()
        guard raw.count <= maxSize else { return .text("552 5.3.4 Message too big", status: 552) }

        let result = JSON(text: try await context.stub(env).call(
            "deliver", context.serialized, ByteArray(raw), Int(route["quotaBytes"]?.int ?? 0), as: String.self
        ))
        if let error = result["error"]?.string {
            return .text(error, status: 552)
        }
        JS.log("flaremail: delivered \(raw.count) bytes from \(sender) to \(context.address)")
        return HTTP.json(["id": result["id"] ?? .null, "forward": route["forwardTo"] ?? []])
    }
}
