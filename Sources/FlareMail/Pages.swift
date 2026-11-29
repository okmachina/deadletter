import Elementary
import JMAP

// Server-rendered pages, built with Elementary. Mail itself is read in a
// JMAP client; these pages cover sign-in, account settings and admin.

let pageCSS = """
:root { color-scheme: light dark; --bg: #fafaf9; --fg: #1c1917; --muted: #57534e; --line: #d6d3d1;
  --card: #ffffff; --accent: #c2410c; --accent-fg: #ffffff; --bad: #b91c1c; --good: #15803d; }
@media (prefers-color-scheme: dark) { :root { --bg: #1c1917; --fg: #f5f5f4; --muted: #a8a29e; --line: #44403c;
  --card: #292524; --accent: #fb923c; --accent-fg: #1c1917; --bad: #f87171; --good: #4ade80; } }
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 16px/1.5 system-ui, -apple-system, sans-serif; }
header { border-bottom: 1px solid var(--line); padding: 12px 16px; display: flex; gap: 16px; align-items: center; }
header strong { font-size: 18px; } header nav { margin-left: auto; display: flex; gap: 12px; align-items: center; }
main { max-width: 760px; margin: 0 auto; padding: 24px 16px 64px; }
section { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 16px 20px; margin: 0 0 20px; }
h1 { font-size: 24px; margin: 0 0 16px; } h2 { font-size: 18px; margin: 0 0 12px; }
p.muted, .muted { color: var(--muted); font-size: 14px; }
label { display: block; font-size: 14px; margin: 10px 0 4px; color: var(--muted); }
input { width: 100%; padding: 8px 10px; border: 1px solid var(--line); border-radius: 6px; background: var(--bg); color: var(--fg); font: inherit; }
button { margin-top: 12px; padding: 8px 14px; border: 0; border-radius: 6px; background: var(--accent); color: var(--accent-fg); font: inherit; cursor: pointer; }
button.link { background: none; color: var(--accent); padding: 0; margin: 0; }
form.inline { display: inline; }
table { width: 100%; border-collapse: collapse; font-size: 14px; }
th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid var(--line); vertical-align: top; word-break: break-word; }
code { font: 13px ui-monospace, monospace; background: var(--bg); padding: 2px 4px; border-radius: 4px; word-break: break-all; }
.notice { border-radius: 8px; padding: 10px 14px; margin: 0 0 20px; border: 1px solid var(--line); }
.notice.error { border-color: var(--bad); color: var(--bad); } .notice.ok { border-color: var(--good); }
.row { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; } @media (max-width: 560px) { .row { grid-template-columns: 1fr; } }
"""

/// A notice shown at the top of a page after a form post.
struct Notice: Sendable {
    var text: String
    var isError: Bool

    static func ok(_ text: String) -> Notice { Notice(text: text, isError: false) }
    static func error(_ text: String) -> Notice { Notice(text: text, isError: true) }
}

struct Page<Content: HTML>: HTMLDocument {
    var title: String
    var lang = "en"
    var signedInAs: String?
    var signOutAction: String?
    var notice: Notice?
    @HTMLBuilder var content: Content

    var head: some HTML {
        meta(.name(.viewport), .content("width=device-width, initial-scale=1"))
        style { HTMLRaw(pageCSS) }
    }

    var body: some HTML {
        header {
            strong { "flaremail" }
            nav {
                if let signedInAs {
                    span(.class("muted")) { signedInAs }
                }
                if let signOutAction {
                    form(.method(.post), .action(signOutAction), .class("inline")) {
                        button(.type(.submit), .class("link")) { "Sign out" }
                    }
                }
            }
        }
        main {
            if let notice {
                div(.class(notice.isError ? "notice error" : "notice ok")) { notice.text }
            }
            content
        }
    }
}

struct SignInForm: HTML {
    var action: String
    var heading: String
    var adminMode = false

    var body: some HTML {
        section {
            h1 { heading }
            form(.method(.post), .action(action)) {
                if adminMode {
                    label(.for("token")) { "Admin token" }
                    input(.type(.password), .name("token"), .id("token"), .required, .autocomplete(.off))
                } else {
                    label(.for("address")) { "Email address" }
                    input(.type(.email), .name("address"), .id("address"), .required, .autocomplete("username"))
                    label(.for("password")) { "Password" }
                    input(.type(.password), .name("password"), .id("password"), .required, .autocomplete("current-password"))
                }
                button(.type(.submit)) { "Sign in" }
            }
        }
        if !adminMode {
            p(.class("muted")) { "Read your mail in any JMAP client, using your email address and password, or an app token." }
        }
    }
}

struct AccountView: HTML {
    var address: String
    var name: String
    var sessionURL: String
    var tokens: [JSON]
    var newToken: String?

    var body: some HTML {
        h1 { name.isEmpty ? address : "\(name) · \(address)" }
        section {
            h2 { "Connect a mail client" }
            p { "flaremail speaks JMAP. Point your client at the session URL and sign in with your address and password, or with an app token." }
            table {
                tr { th { "Session URL" }; td { code { sessionURL } } }
                tr { th { "Username" }; td { code { address } } }
            }
        }
        section {
            h2 { "App tokens" }
            if let newToken {
                div(.class("notice ok")) {
                    p { "Your new token. Copy it now; it won't be shown again." }
                    code { newToken }
                }
            }
            if tokens.isEmpty {
                p(.class("muted")) { "No tokens yet." }
            } else {
                table {
                    tr { th { "Label" }; th { "Created" }; th { "Expires" }; th { "" } }
                    for token in tokens {
                        tr {
                            td { token["label"]?.string ?? "" }
                            td { token["createdAt"]?.string ?? "" }
                            td { token["expiresAt"]?.string ?? "never" }
                            td {
                                form(.method(.post), .action("/account/tokens/revoke"), .class("inline")) {
                                    input(.type(.hidden), .name("id"), .value(token["id"]?.string ?? ""))
                                    button(.type(.submit), .class("link")) { "Revoke" }
                                }
                            }
                        }
                    }
                }
            }
            form(.method(.post), .action("/account/tokens")) {
                label(.for("label")) { "Label" }
                input(.type(.text), .name("label"), .id("label"), .required, .placeholder("Phone"))
                button(.type(.submit)) { "Create token" }
            }
        }
        section {
            h2 { "Change password" }
            form(.method(.post), .action("/account/password")) {
                label(.for("current")) { "Current password" }
                input(.type(.password), .name("current"), .id("current"), .required, .autocomplete("current-password"))
                label(.for("new")) { "New password (at least 10 characters)" }
                input(.type(.password), .name("new"), .id("new"), .required, .autocomplete("new-password"))
                button(.type(.submit)) { "Change password" }
            }
            p(.class("muted")) { "Changing your password signs out every app token and session." }
        }
    }
}

/// A one-button form that posts `field=value` to `action`.
struct DeleteButton: HTML {
    var action: String
    var field: String
    var value: String

    var body: some HTML {
        form(.method(.post), .action(action), .class("inline")) {
            input(.type(.hidden), .name(field), .value(value))
            button(.type(.submit), .class("link")) { "Delete" }
        }
    }
}

struct AdminView: HTML {
    var domains: [String]
    var accounts: [JSON]
    var aliases: [JSON]

    var body: some HTML {
        h1 { "Administration" }
        section {
            h2 { "Domains" }
            p(.class("muted")) {
                "Add a domain here, then enable Cloudflare Email Routing for it with a catch-all rule that sends to this worker."
            }
            if !domains.isEmpty {
                table {
                    for domain in domains {
                        tr {
                            td { domain }
                            td { deleteButton("/admin/domains/delete", "name", domain) }
                        }
                    }
                }
            }
            form(.method(.post), .action("/admin/domains")) {
                label(.for("domain")) { "Domain" }
                input(.type(.text), .name("name"), .id("domain"), .required, .placeholder("example.com"))
                button(.type(.submit)) { "Add domain" }
            }
        }
        section {
            h2 { "Accounts" }
            if !accounts.isEmpty {
                table {
                    tr { th { "Address" }; th { "Name" }; th { "Quota" }; th { "" } }
                    for account in accounts {
                        tr {
                            td { account["address"]?.string ?? "" }
                            td { account["name"]?.string ?? "" }
                            td { Self.quota(account["quotaBytes"]?.int ?? 0) }
                            td { deleteButton("/admin/accounts/delete", "address", account["address"]?.string ?? "") }
                        }
                    }
                }
            }
            form(.method(.post), .action("/admin/accounts")) {
                div(.class("row")) {
                    div {
                        label(.for("address")) { "Address" }
                        input(.type(.email), .name("address"), .id("address"), .required)
                    }
                    div {
                        label(.for("name")) { "Name" }
                        input(.type(.text), .name("name"), .id("name"))
                    }
                    div {
                        label(.for("password")) { "Password (at least 10 characters)" }
                        input(.type(.password), .name("password"), .id("password"), .required, .autocomplete("new-password"))
                    }
                    div {
                        label(.for("quota")) { "Quota in MB (0 for none)" }
                        input(.type(.number), .name("quotaMB"), .id("quota"), .value("0"))
                    }
                }
                button(.type(.submit)) { "Create account" }
            }
        }
        section {
            h2 { "Aliases" }
            p(.class("muted")) { "Deliver another address to an account. Use *@domain for a catch-all. The account may also send as its aliases." }
            if !aliases.isEmpty {
                table {
                    tr { th { "Alias" }; th { "Delivers to" }; th { "" } }
                    for alias in aliases {
                        tr {
                            td { alias["address"]?.string ?? "" }
                            td { alias["target"]?.string ?? "" }
                            td { deleteButton("/admin/aliases/delete", "address", alias["address"]?.string ?? "") }
                        }
                    }
                }
            }
            form(.method(.post), .action("/admin/aliases")) {
                div(.class("row")) {
                    div {
                        label(.for("alias")) { "Alias" }
                        input(.type(.text), .name("address"), .id("alias"), .required, .placeholder("hello@example.com"))
                    }
                    div {
                        label(.for("target")) { "Account" }
                        input(.type(.email), .name("target"), .id("target"), .required)
                    }
                }
                button(.type(.submit)) { "Add alias" }
            }
        }
    }

    func deleteButton(_ action: String, _ field: String, _ value: String) -> DeleteButton {
        DeleteButton(action: action, field: field, value: value)
    }

    static func quota(_ bytes: Int64) -> String {
        bytes == 0 ? "none" : "\(bytes / 1_048_576) MB"
    }
}
