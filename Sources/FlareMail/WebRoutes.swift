import Elementary
import JMAP
import JavaScriptKit
import MailCore
import WorkerKit

/// The web pages: user sign-in and settings at `/`, admin at `/admin`.
/// Every POST must come from this site (Origin check) and cookies are
/// SameSite=Strict.
enum WebRoutes {
    static let sessionDays = 30

    static func handle(_ req: Request, url: HTTP.URLParts, env: Env, ctx: Context) async throws -> Response {
        if req.method == "POST" && !HTTP.isSameOrigin(req, url) {
            return HTTP.problem(403, "Cross-site form posts are not allowed")
        }
        switch (req.method, url.path) {
        case ("GET", "/"): return try await accountPage(req, url: url, env: env)
        case ("POST", "/login"): return try await login(req, env: env)
        case ("POST", "/logout"): return try await logout(req, env: env)
        case ("POST", "/account/password"): return try await changePassword(req, url: url, env: env)
        case ("POST", "/account/tokens"): return try await createToken(req, url: url, env: env)
        case ("POST", "/account/tokens/revoke"): return try await revokeToken(req, env: env)
        case ("GET", "/admin"): return try await adminPage(req, env: env)
        case ("POST", "/admin/login"): return try await adminLogin(req, env: env)
        case ("POST", "/admin/logout"):
            return HTTP.redirect("/admin", cookies: [Auth.setCookie(Auth.adminCookie, "", maxAge: 0)])
        case ("POST", let path) where path.hasPrefix("/admin/"):
            return try await adminAction(req, path: path, env: env)
        default:
            return HTTP.html(Page(title: "Not found") { p { "There's nothing here." } }.render(), status: 404)
        }
    }

    // MARK: User pages

    static func accountPage(_ req: Request, url: HTTP.URLParts, env: Env, notice: Notice? = nil, newToken: String? = nil, status: Int = 200) async throws -> Response {
        guard let user = try await Auth.user(req, env: env, allowCookie: true) else {
            return HTTP.html(Page(title: "Sign in · flaremail", notice: notice) {
                SignInForm(action: "/login", heading: "Sign in")
            }.render(), status: status)
        }
        let address = user.context.address
        let directory = DirectoryClient(env)
        let account = try await directory.call("account", ["address": .string(address)])
        let tokens = try await directory.call("tokens", ["address": .string(address)]).array ?? []
        let base = env.variable("PUBLIC_URL").map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 } ?? url.origin
        return HTTP.html(Page(title: "flaremail", signedInAs: address, signOutAction: "/logout", notice: notice) {
            AccountView(
                address: address, name: account["name"]?.string ?? "", sessionURL: "\(base)/.well-known/jmap",
                tokens: tokens.filter { $0["label"]?.string != "web session" }, newToken: newToken
            )
        }.render(), status: status)
    }

    static func login(_ req: Request, env: Env) async throws -> Response {
        let form = try await HTTP.form(req)
        let address = (form["address"] ?? "").trimmed.asciiLowercased
        let password = form["password"] ?? ""
        let directory = DirectoryClient(env)
        guard let stored = try await directory.call("passwordHash", ["address": .string(address)]).passwordHash,
              try await Auth.verify(password: password, against: stored) else {
            return HTTP.html(Page(title: "Sign in · flaremail", notice: .error("That address and password don't match an account.")) {
                SignInForm(action: "/login", heading: "Sign in")
            }.render(), status: 401)
        }
        let (token, hash) = try await Auth.newToken()
        try await directory.call("addToken", [
            "hash": .string(hash), "address": .string(address), "label": "web session",
            "expiresAt": .int(JS.now() + Int64(sessionDays * 86400)),
        ])
        return HTTP.redirect("/", cookies: [Auth.setCookie(Auth.sessionCookie, token, maxAge: sessionDays * 86400)])
    }

    static func logout(_ req: Request, env: Env) async throws -> Response {
        if let token = Auth.cookie(req, Auth.sessionCookie) {
            try await DirectoryClient(env).call("revokeToken", ["hash": .string(try await JS.sha256Hex(token))])
            Auth.flushCache()
        }
        return HTTP.redirect("/", cookies: [Auth.setCookie(Auth.sessionCookie, "", maxAge: 0)])
    }

    static func changePassword(_ req: Request, url: HTTP.URLParts, env: Env) async throws -> Response {
        guard let user = try await Auth.user(req, env: env, allowCookie: true) else { return HTTP.redirect("/") }
        let form = try await HTTP.form(req)
        let directory = DirectoryClient(env)
        guard let stored = try await directory.call("passwordHash", ["address": .string(user.context.address)]).passwordHash,
              try await Auth.verify(password: form["current"] ?? "", against: stored) else {
            return try await accountPage(req, url: url, env: env, notice: .error("Your current password is incorrect."), status: 400)
        }
        do {
            try await Provisioning.setPassword(address: user.context.address, password: form["new"] ?? "", env: env)
        } catch let failure as Provisioning.Failure {
            return try await accountPage(req, url: url, env: env, notice: .error(failure.description), status: 400)
        }
        // Setting a password revoked every token, this session's included.
        return HTTP.html(Page(title: "Sign in · flaremail", notice: .ok("Password changed. Sign in with your new password.")) {
            SignInForm(action: "/login", heading: "Sign in")
        }.render())
    }

    static func createToken(_ req: Request, url: HTTP.URLParts, env: Env) async throws -> Response {
        guard let user = try await Auth.user(req, env: env, allowCookie: true) else { return HTTP.redirect("/") }
        let form = try await HTTP.form(req)
        let label = String((form["label"] ?? "app").trimmed.prefix(64))
        let (token, hash) = try await Auth.newToken()
        try await DirectoryClient(env).call("addToken", [
            "hash": .string(hash), "address": .string(user.context.address), "label": .string(label.isEmpty ? "app" : label),
        ])
        return try await accountPage(req, url: url, env: env, newToken: token)
    }

    static func revokeToken(_ req: Request, env: Env) async throws -> Response {
        guard let user = try await Auth.user(req, env: env, allowCookie: true) else { return HTTP.redirect("/") }
        let form = try await HTTP.form(req)
        try await DirectoryClient(env).call("revokeTokenID", ["id": .string(form["id"] ?? ""), "address": .string(user.context.address)])
        Auth.flushCache()
        return HTTP.redirect("/")
    }

    // MARK: Admin pages

    static func adminPage(_ req: Request, env: Env, notice: Notice? = nil, status: Int = 200) async throws -> Response {
        guard env.secret("ADMIN_TOKEN") != nil else {
            return HTTP.html(Page(title: "Admin · flaremail", notice: .error("Set the ADMIN_TOKEN secret (at least 16 characters) to enable administration.")) {
                p { "wrangler secret put ADMIN_TOKEN" }
            }.render(), status: 503)
        }
        guard try await Auth.isAdmin(req, env: env) else {
            return HTTP.html(Page(title: "Admin · flaremail", notice: notice) {
                SignInForm(action: "/admin/login", heading: "Administration", adminMode: true)
            }.render(), status: status)
        }
        let directory = DirectoryClient(env)
        let domains = try await directory.call("domains").strings ?? []
        let accounts = try await directory.call("accounts").array ?? []
        let aliases = try await directory.call("aliases").array ?? []
        return HTTP.html(Page(title: "Admin · flaremail", signedInAs: "admin", signOutAction: "/admin/logout", notice: notice) {
            AdminView(domains: domains, accounts: accounts, aliases: aliases)
        }.render(), status: status)
    }

    static func adminLogin(_ req: Request, env: Env) async throws -> Response {
        let form = try await HTTP.form(req)
        guard let secret = env.secret("ADMIN_TOKEN"), secret.count >= 16,
              JS.constantTimeEqual(try await JS.sha256(Array((form["token"] ?? "").utf8)), try await JS.sha256(Array(secret.utf8))) else {
            return try await adminPage(req, env: env, notice: .error("That token is not the admin token."), status: 401)
        }
        return HTTP.redirect("/admin", cookies: [
            Auth.setCookie(Auth.adminCookie, try await Auth.adminCookieValue(secret), maxAge: 8 * 3600, path: "/admin"),
        ])
    }

    static func adminAction(_ req: Request, path: String, env: Env) async throws -> Response {
        guard try await Auth.isAdmin(req, env: env) else { return HTTP.redirect("/admin") }
        let form = try await HTTP.form(req)
        let directory = DirectoryClient(env)
        let notice: Notice
        do {
            switch path {
            case "/admin/domains":
                let name = try await directory.call("addDomain", ["name": .string(form["name"] ?? "")]).string ?? ""
                notice = .ok("Added \(name). Route its mail to this worker with Email Routing.")
            case "/admin/domains/delete":
                _ = try await directory.call("removeDomain", ["name": .string(form["name"] ?? "")])
                notice = .ok("Removed \(form["name"] ?? "").")
            case "/admin/accounts":
                let quota = Int64(form["quotaMB"] ?? "0").map { max(0, $0) * 1_048_576 } ?? 0
                let account = try await Provisioning.createAccount(
                    address: form["address"] ?? "", password: form["password"] ?? "",
                    name: form["name"] ?? "", quotaBytes: quota, env: env
                )
                notice = .ok("Created \(account["address"]?.string ?? "").")
            case "/admin/accounts/delete":
                try await Provisioning.deleteAccount(address: form["address"] ?? "", env: env)
                notice = .ok("Deleted \(form["address"] ?? "") and its mail.")
            case "/admin/aliases":
                _ = try await directory.call("addAlias", ["address": .string(form["address"] ?? ""), "target": .string(form["target"] ?? "")])
                Auth.flushCache()
                notice = .ok("\(form["address"] ?? "") now delivers to \(form["target"] ?? "").")
            case "/admin/aliases/delete":
                _ = try await directory.call("removeAlias", ["address": .string(form["address"] ?? "")])
                Auth.flushCache()
                notice = .ok("Removed \(form["address"] ?? "").")
            default:
                return HTTP.problem(404, "Not Found")
            }
        } catch let failure as DirectoryClient.Failure {
            return try await adminPage(req, env: env, notice: .error(failure.description), status: failure.status)
        } catch let failure as Provisioning.Failure {
            return try await adminPage(req, env: env, notice: .error(failure.description), status: 400)
        }
        return try await adminPage(req, env: env, notice: notice)
    }
}
