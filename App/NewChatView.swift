import SwiftUI

struct NewChatView: View {
    let model: AppModel
    let open: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var recipient = ""
    @State private var starting: String?

    var body: some View {
        NavigationStack {
            form
                .navigationTitle("New Chat")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .disabled(starting != nil)
        .modelErrorAlert(model)
        .task(id: starting) {
            guard let starting, !Task.isCancelled else { return }
            defer { self.starting = nil }
            if let chat = await model.createChat(starting), !Task.isCancelled { open(chat) }
        }
    }

    @ViewBuilder private var form: some View {
        #if os(iOS)
        List { fields }.listStyle(.insetGrouped)
        #else
        Form { fields }.formStyle(.grouped)
        #endif
    }

    @ViewBuilder private var fields: some View {
        let search = ChatSearch(recipient)
        let chats = search.chats(in: model.chats)
        let listed = Set(model.chats.map(\.id)).union(model.groupChats.keys)
        let people = search.contacts(in: model.lastSeenTracker, account: model.accountID, names: model.peerNames, excluding: listed, blocked: model.blocklist)
        Section {
            HStack(spacing: 10) {
                #if os(iOS)
                Image(systemName: "at").foregroundStyle(.secondary).accessibilityHidden(true)
                #endif
                TextField("Name or address", text: $recipient)
                    #if os(iOS)
                    .textInputAutocapitalization(.never).keyboardType(.emailAddress)
                    #endif
                    .autocorrectionDisabled()
                    .onSubmit {
                        guard let id = search.address else { return }
                        if chats.contains(where: { $0.id == id }) { open(id) }
                        else if !model.isBlocked(id) { starting = id }
                    }
                    .accessibilityIdentifier("newChatAddress")
            }
            if let id = search.address, !chats.contains(where: { $0.id == id }), !people.contains(where: { $0.id == id }) {
                if model.isBlocked(id) {
                    Text("This address is blocked.").foregroundStyle(.secondary)
                } else {
                    Button("Start chat with \(id)", systemImage: "plus.message") { starting = id }
                        .accessibilityIdentifier("startChat")
                }
            }
        }
        if search.term.isEmpty || search.address != nil && people.isEmpty && chats.isEmpty {
            Section {
                NavigationLink {
                    GroupJoinView(model: model, room: search.address ?? "", joined: open)
                } label: {
                    Label("Join a Group by Address", systemImage: "person.2")
                }
                .disabled(!model.session.isReady)
                .accessibilityIdentifier("newGroup")
            }
        }
        if !people.isEmpty {
            Section("Contacts") {
                ForEach(people) { person in
                    row(person.id, name: person.name) { starting = person.id }
                        .accessibilityIdentifier(search.address == person.id ? "startChat" : "contact.\(person.id)")
                }
            }
        }
        if !chats.isEmpty {
            Section("Chats") {
                ForEach(chats) { chat in
                    row(chat.id, name: chat.displayTitle) { open(chat.id) }
                }
            }
        }
        if chats.isEmpty, people.isEmpty, !search.term.isEmpty, search.address == nil {
            Text("No matches. Enter a full address like name@example.org to start a chat.").foregroundStyle(.secondary)
        }
    }

    private func row(_ id: String, name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ChatAvatar(key: id, name: name, image: model.avatar(for: id), isGroup: model.isGroup(id), size: avatarSize)
                    .accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(name).foregroundStyle(.primary).lineLimit(1)
                    Text(id).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(id)")
    }

    #if os(iOS)
    private let avatarSize: CGFloat = 40
    #else
    private let avatarSize: CGFloat = 28
    #endif
}
