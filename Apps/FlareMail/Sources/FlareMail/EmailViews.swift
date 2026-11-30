import Foundation
import SkipFuseUI
import FlareMailKit

/// A mailbox's messages, newest first, with search and swipe actions.
struct EmailListView: View {
    let model: AppModel
    let mailbox: Mailbox
    let compose: (Draft) -> Void
    @State var searchText = ""

    var body: some View {
        List {
            ForEach(model.emails) { email in
                NavigationLink(value: MailView.Route.email(email)) {
                    EmailRow(email: email, showRecipient: mailbox.role == "sent" || mailbox.role == "drafts")
                }
                .swipeActions(edge: .trailing) {
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        Task { await model.delete(email) }
                    }
                    if mailbox.role != "archive" {
                        Button("Archive", systemImage: "archivebox") {
                            Task { await model.archive(email) }
                        }
                    }
                }
                .swipeActions(edge: .leading) {
                    Button(email.isSeen ? "Unread" : "Read", systemImage: email.isSeen ? "envelope.badge" : "envelope.open") {
                        Task { await model.setSeen(email, !email.isSeen) }
                    }
                }
                .onAppear {
                    if email.id == model.emails.last?.id {
                        Task { await model.loadMore() }
                    }
                }
            }
            if model.isLoading {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if model.emails.isEmpty {
                Text(searchText.isEmpty ? "No messages" : "No results").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(mailbox.name)
        .searchable(text: $searchText)
        .onSubmit(of: .search) {
            model.search = searchText
            Task { await model.reloadEmails() }
        }
        .onChange(of: searchText) { _, text in
            if text.isEmpty, !model.search.isEmpty {
                model.search = ""
                Task { await model.reloadEmails() }
            }
        }
        .refreshable { await model.reloadEmails() }
        .task {
            if model.selectedMailbox?.id != mailbox.id || model.emails.isEmpty {
                await model.select(mailbox)
            }
        }
    }
}

struct EmailRow: View {
    let email: EmailSummary
    let showRecipient: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if !email.isSeen {
                    Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                }
                Text(correspondent)
                    .font(.headline)
                    .fontWeight(email.isSeen ? .regular : .semibold)
                    .lineLimit(1)
                Spacer()
                if email.isFlagged {
                    Image(systemName: "flag.fill").foregroundStyle(.orange)
                }
                if email.hasAttachment {
                    Image(systemName: "paperclip").foregroundStyle(.secondary)
                }
                Text(email.receivedAt, format: .dateTime.month(.abbreviated).day())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(email.subject ?? "(no subject)").font(.subheadline).lineLimit(1)
            Text(email.preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.vertical, 2)
    }

    private var correspondent: String {
        let people = showRecipient ? email.to : email.from
        return people?.map(\.displayName).joined(separator: ", ") ?? "Unknown"
    }
}

/// One message: headers, text body, attachments, and reply/flag/delete.
struct EmailView: View {
    let model: AppModel
    let summary: EmailSummary
    let compose: (Draft) -> Void
    @Environment(\.dismiss) var dismiss
    @State var detail: EmailDetail?
    @State var savedFile: URL?

    var body: some View {
        ScrollView {
            if let detail {
                VStack(alignment: .leading, spacing: 12) {
                    Text(detail.summary.subject ?? "(no subject)").font(.title2).bold()
                    AddressLine(label: "From", addresses: detail.summary.from ?? [])
                    AddressLine(label: "To", addresses: detail.summary.to ?? [])
                    if !detail.cc.isEmpty { AddressLine(label: "Cc", addresses: detail.cc) }
                    Text(detail.sentAt ?? detail.summary.receivedAt, format: .dateTime)
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    #if os(Android)
                    // SkipFuseUI has no textSelection; Compose text isn't selectable by default.
                    Text(detail.textBody)
                    #else
                    Text(detail.textBody).textSelection(.enabled)
                    #endif
                    if !detail.attachments.isEmpty {
                        Divider()
                        ForEach(detail.attachments) { attachment in
                            Button {
                                Task { await save(attachment) }
                            } label: {
                                Label("\(attachment.name ?? "Attachment") (\(ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file)))",
                                      systemImage: "paperclip")
                            }
                        }
                        if let savedFile {
                            ShareLink(item: savedFile) { Label("Share \(savedFile.lastPathComponent)", systemImage: "square.and.arrow.up") }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            } else {
                ProgressView().padding()
            }
        }
        .navigationTitle("")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let detail {
                    Button("Reply", systemImage: "arrowshape.turn.up.left") {
                        compose(Draft.reply(to: detail, me: currentUser))
                    }
                    Button("Reply All", systemImage: "arrowshape.turn.up.left.2") {
                        compose(Draft.reply(to: detail, all: true, me: currentUser))
                    }
                    Button(summary.isFlagged ? "Unflag" : "Flag", systemImage: "flag") {
                        Task { await model.toggleFlag(summary) }
                    }
                    Button("Delete", systemImage: "trash") {
                        Task {
                            await model.delete(summary)
                            dismiss()
                        }
                    }
                }
            }
        }
        .task { detail = await model.open(summary) }
    }

    private var currentUser: String? {
        if case .signedIn(let username) = model.phase { return username }
        return nil
    }

    /// Downloads an attachment to a temporary file the user can share or save.
    private func save(_ attachment: Attachment) async {
        guard let data = await model.download(attachment) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(attachment.name ?? attachment.blobId)
        do {
            try data.write(to: url)
            savedFile = url
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}

struct AddressLine: View {
    let label: String
    let addresses: [EmailAddress]

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.caption).foregroundStyle(.secondary).frame(width: 36, alignment: .leading)
            Text(addresses.map { address in
                address.name.map { "\($0) <\(address.email)>" } ?? address.email
            }.joined(separator: ", "))
                .font(.callout)
        }
    }
}
