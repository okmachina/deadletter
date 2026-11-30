import Foundation
import SkipFuseUI
import FlareMailKit

/// Writes and sends a message (new, or a reply prepared by `Draft.reply`).
struct ComposeView: View {
    let model: AppModel
    // Not private: Skip Fuse bridges view state to Compose.
    @Environment(\.dismiss) var dismiss
    @State var to: String
    @State var cc: String
    @State var subject: String
    @State var bodyText: String
    @State var isSending = false
    private let original: Draft

    init(model: AppModel, draft: Draft) {
        self.model = model
        original = draft
        _to = State(initialValue: Self.format(draft.to))
        _cc = State(initialValue: Self.format(draft.cc))
        _subject = State(initialValue: draft.subject)
        _bodyText = State(initialValue: draft.body)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("To", text: $to)
                        .keyboardType(.emailAddress)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Cc", text: $cc)
                        .keyboardType(.emailAddress)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Subject", text: $subject)
                }
                Section {
                    TextEditor(text: $bodyText).frame(minHeight: 240)
                }
            }
            .navigationTitle(original.inReplyTo.isEmpty ? "New Message" : "Reply")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        Task { await send() }
                    }
                    .disabled(recipients(to).isEmpty || isSending)
                }
            }
        }
    }

    private func send() async {
        isSending = true
        defer { isSending = false }
        var draft = original
        draft.to = recipients(to)
        draft.cc = recipients(cc)
        draft.subject = subject
        draft.body = bodyText
        if await model.send(draft) {
            dismiss()
        }
    }

    /// Comma- or semicolon-separated addresses, each `name <a@b>` or `a@b`.
    private func recipients(_ text: String) -> [EmailAddress] {
        text.split(whereSeparator: { $0 == "," || $0 == ";" }).compactMap { item in
            let entry = item.trimmingCharacters(in: .whitespaces)
            if let open = entry.firstIndex(of: "<"), let close = entry.lastIndex(of: ">"), open < close {
                let email = String(entry[entry.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
                let name = entry[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                return email.contains("@") ? EmailAddress(name: name.isEmpty ? nil : name, email: email) : nil
            }
            return entry.contains("@") ? EmailAddress(email: entry) : nil
        }
    }

    private static func format(_ addresses: [EmailAddress]) -> String {
        addresses.map { address in
            address.name.map { "\($0) <\(address.email)>" } ?? address.email
        }.joined(separator: ", ")
    }
}
