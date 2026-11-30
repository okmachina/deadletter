import Foundation
import Observation
import SkipFuse
import FlareMailKit

/// The app's state: the signed-in account, its mailboxes, and the list and
/// message being shown. Views observe it; every server call goes through
/// FlareMailKit's `JMAPClient`.
@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        case signedOut
        case signingIn
        case signedIn(username: String)
    }

    private(set) var phase: Phase = .signedOut
    private(set) var mailboxes: [Mailbox] = []
    private(set) var emails: [EmailSummary] = []
    private(set) var total = 0
    private(set) var isLoading = false
    var errorMessage: String?

    /// The mailbox whose emails are listed; nil while searching all mail.
    var selectedMailbox: Mailbox?
    var search = ""

    private var client: JMAPClient?
    private let pageSize = 50

    /// The last server and username, so sign-in starts filled in. The
    /// password is kept only in memory for now.
    var savedServer: String {
        get { UserDefaults.standard.string(forKey: "server") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "server") }
    }

    var savedUsername: String {
        get { UserDefaults.standard.string(forKey: "username") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "username") }
    }

    // MARK: Signing in

    func signIn(server: String, username: String, password: String) async {
        var address = server.trimmingCharacters(in: .whitespaces)
        if !address.contains("://") { address = "https://" + address }
        guard let url = URL(string: address) else {
            errorMessage = "That server address isn't valid."
            return
        }
        phase = .signingIn
        let client = JMAPClient(server: url, credentials: .password(username: username, password: password))
        do {
            let session = try await client.connect()
            self.client = client
            savedServer = server
            savedUsername = username
            phase = .signedIn(username: session.username)
            await refreshMailboxes()
            selectedMailbox = mailboxes.first { $0.role == "inbox" } ?? mailboxes.first
            await reloadEmails()
        } catch {
            phase = .signedOut
            errorMessage = error.localizedDescription
        }
    }

    func signOut() {
        client = nil
        mailboxes = []
        emails = []
        total = 0
        selectedMailbox = nil
        phase = .signedOut
    }

    // MARK: Loading

    private func run<T>(_ operation: (JMAPClient) async throws -> T) async -> T? {
        guard let client else { return nil }
        do {
            return try await operation(client)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func refreshMailboxes() async {
        if let boxes = await run({ try await $0.mailboxes() }) {
            mailboxes = boxes
            if let selected = selectedMailbox {
                selectedMailbox = boxes.first { $0.id == selected.id }
            }
        }
    }

    func select(_ mailbox: Mailbox) async {
        selectedMailbox = mailbox
        search = ""
        await reloadEmails()
    }

    func reloadEmails() async {
        isLoading = true
        defer { isLoading = false }
        let mailbox = search.isEmpty ? selectedMailbox?.id : nil
        if let page = await run({ try await $0.emails(in: mailbox, search: self.search, position: 0, limit: self.pageSize) }) {
            emails = page.emails
            total = page.total
        }
    }

    var hasMore: Bool { emails.count < total }

    func loadMore() async {
        guard hasMore, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let mailbox = search.isEmpty ? selectedMailbox?.id : nil
        if let page = await run({ try await $0.emails(in: mailbox, search: self.search, position: self.emails.count, limit: self.pageSize) }) {
            let known = Set(emails.map(\.id))
            emails += page.emails.filter { !known.contains($0.id) }
            total = page.total
        }
    }

    // MARK: Reading and changing mail

    /// Loads a message and marks it read.
    func open(_ email: EmailSummary) async -> EmailDetail? {
        guard let detail = await run({ try await $0.email(email.id) }) else { return nil }
        if !email.isSeen {
            await setSeen(email, true)
        }
        return detail
    }

    func setSeen(_ email: EmailSummary, _ seen: Bool) async {
        guard await run({ try await $0.setSeen([email.id], seen) }) != nil else { return }
        update(email.id) { $0.keywords["$seen"] = seen ? true : nil }
        await refreshMailboxes()
    }

    func toggleFlag(_ email: EmailSummary) async {
        let flagged = !email.isFlagged
        guard await run({ try await $0.setFlagged([email.id], flagged) }) != nil else { return }
        update(email.id) { $0.keywords["$flagged"] = flagged ? true : nil }
    }

    func archive(_ email: EmailSummary) async {
        guard let archive = mailboxes.first(where: { $0.role == "archive" }) else { return }
        guard await run({ try await $0.move([email.id], to: archive.id) }) != nil else { return }
        removeFromList(email.id)
        await refreshMailboxes()
    }

    func delete(_ email: EmailSummary) async {
        guard await run({ try await $0.delete([email]) }) != nil else { return }
        removeFromList(email.id)
        await refreshMailboxes()
    }

    func download(_ attachment: Attachment) async -> Data? {
        await run { try await $0.download(attachment) }
    }

    /// Sends `draft`; returns whether it was sent.
    func send(_ draft: Draft) async -> Bool {
        guard await run({ try await $0.send(draft) }) != nil else { return false }
        await refreshMailboxes()
        if selectedMailbox?.role == "sent" { await reloadEmails() }
        return true
    }

    private func update(_ id: String, _ change: (inout EmailSummary) -> Void) {
        if let index = emails.firstIndex(where: { $0.id == id }) {
            change(&emails[index])
        }
    }

    private func removeFromList(_ id: String) {
        emails.removeAll { $0.id == id }
        total = max(0, total - 1)
    }
}
