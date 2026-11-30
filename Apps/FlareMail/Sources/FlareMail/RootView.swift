import SkipFuseUI
import FlareMailKit

/// The app's top-level view: sign-in, or the mailbox browser.
/// The generated `ContentView` shows this.
struct RootView: View {
    @State private var model = AppModel()

    var body: some View {
        Group {
            switch model.phase {
            case .signedOut, .signingIn:
                SignInView(model: model)
            case .signedIn:
                MailView(model: model)
            }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

struct SignInView: View {
    let model: AppModel
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server", text: $server, prompt: Text("mail.example.com"))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Email address", text: $username)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("Password or app token", text: $password)
                        .textContentType(.password)
                } footer: {
                    Text("Sign in with your flaremail address, or any JMAP account.")
                }
                Section {
                    Button {
                        Task { await model.signIn(server: server, username: username, password: password) }
                    } label: {
                        if model.phase == .signingIn {
                            ProgressView()
                        } else {
                            Text("Sign in")
                        }
                    }
                    .disabled(server.isEmpty || username.isEmpty || password.isEmpty || model.phase == .signingIn)
                }
            }
            .navigationTitle("flaremail")
            .onAppear {
                if server.isEmpty { server = model.savedServer }
                if username.isEmpty { username = model.savedUsername }
            }
        }
    }
}

/// Mailboxes, then the selected mailbox's messages, then a message.
struct MailView: View {
    let model: AppModel
    @State private var path: [Route] = []
    @State private var composing: Draft?

    enum Route: Hashable {
        case mailbox(Mailbox)
        case email(EmailSummary)
    }

    var body: some View {
        NavigationStack(path: $path) {
            List(model.mailboxes) { mailbox in
                NavigationLink(value: Route.mailbox(mailbox)) {
                    HStack {
                        Label(mailbox.name, systemImage: MailboxIcon.name(for: mailbox.role))
                        Spacer()
                        if mailbox.unreadEmails > 0 {
                            Text("\(mailbox.unreadEmails)").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Mailboxes")
            .refreshable { await model.refreshMailboxes() }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Compose", systemImage: "square.and.pencil") { composing = Draft() }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Sign out") { model.signOut() }
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .mailbox(let mailbox):
                    EmailListView(model: model, mailbox: mailbox, compose: { composing = $0 })
                case .email(let email):
                    EmailView(model: model, summary: email, compose: { composing = $0 })
                }
            }
        }
        .sheet(item: $composing) { draft in
            ComposeView(model: model, draft: draft)
        }
    }
}

enum MailboxIcon {
    static func name(for role: String?) -> String {
        switch role {
        case "inbox": return "tray"
        case "drafts": return "doc"
        case "sent": return "paperplane"
        case "archive": return "archivebox"
        case "junk": return "xmark.bin"
        case "trash": return "trash"
        default: return "folder"
        }
    }
}

extension Draft: @retroactive Identifiable {
    public var id: String { "\(subject)|\(to.map(\.email).joined(separator: ","))|\(inReplyTo.joined())" }
}
