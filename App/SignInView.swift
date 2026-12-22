import SwiftUI
import XMPPProtocol

struct SignInView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var password = ""
    @State private var server = ""
    @State private var port = ""
    @State private var security = XMPPTransportSecurity.startTLS
    @State private var consent = false
    @State private var showingAdvanced = false
    @State private var showingRestore = false
    // What was tried is no longer what the fields hold.
    @State private var edited = false
    // This form's own attempt closes it when it succeeds.
    @State private var trying = false
    // What the fields held when the sheet opened (a lab UI test fills them in).
    private let untouched: [String]
    #if os(macOS)
    @FocusState private var focus: Field?

    private enum Field { case address, password }
    #endif

    init(model: AppModel) {
        self.model = model
        var address = "", password = ""
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-lab-ui-test") {
            address = ProcessInfo.processInfo.environment["HAUS_LAB_USERNAME"] ?? ""
            password = ProcessInfo.processInfo.environment["HAUS_LAB_PASSWORD"] ?? ""
        }
        #endif
        _address = State(initialValue: address)
        _password = State(initialValue: password)
        untouched = [address, password, "", ""]
    }

    private var isDirty: Bool { [address, password, server, port] != untouched }

    // A bare username has a domain only in DEBUG (the lab's); Release takes full addresses only.
    private var domain: String? {
        let parts = address.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "@", maxSplits: 1)
        return parts.count == 2 ? String(parts[1]).lowercased() : AppModel.bareUsernameDomain
    }
    private var isLab: Bool {
        #if DEBUG
        domain.map(AppModel.labDomains.contains) ?? false
        #else
        false
        #endif
    }
    private var serverHost: String { server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var serverPort: UInt16? {
        let text = port.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? security.defaultPort : UInt16(text).flatMap { $0 > 0 ? $0 : nil }
    }
    private var manualServer: XMPPEndpoint? {
        guard !serverHost.isEmpty, let serverPort else { return nil }
        return XMPPEndpoint(host: serverHost, port: serverPort, security: security)
    }
    private var route: String {
        let name = { (security: XMPPTransportSecurity) in security == .directTLS ? "Direct TLS" : "STARTTLS" }
        if !serverHost.isEmpty, serverPort == nil { return "Port must be a number from 1 to 65535." }
        guard let domain else { return address.isEmpty ? "" : "Enter your full address, such as name@example.org." }
        if let manualServer { return "\(manualServer.host):\(manualServer.port) · \(name(manualServer.security))" }
        #if DEBUG
        if isLab { return "\(domain == "localhost" ? DevelopmentEndpoint.host : domain):5223 · Direct TLS" }
        #endif
        return "\(domain) · Server found automatically"
    }
    private var canConnect: Bool {
        (!isLab || consent) && domain != nil && !address.isEmpty && !password.isEmpty && !model.session.isConnecting
            && (serverHost.isEmpty || serverPort != nil)
    }

    var body: some View {
        page
            .onChange(of: [address, password, server, port, "\(security)"]) { edited = true }
            .onChange(of: problem, initial: true) { announceProblem() }
            // The app's own retry got through, and nothing typed here is waiting to be sent.
            .onChange(of: model.signInPaused) { _, paused in if !paused, model.session.isConnected, !edited, !trying { dismiss() } }
    }

    private var page: some View {
        #if os(macOS)
        macForm
        #else
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 8) {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 72, height: 72)
                            .overlay { Image(systemName: "bubble.left.fill").font(.system(size: 34)).foregroundStyle(.white) }
                            .accessibilityHidden(true)
                        Text("Sign in").font(.title.bold()).padding(.top, 6)
                        Text("Use your XMPP address.").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                Section {
                    row("Address") {
                        TextField("name@example.org", text: $address)
                            .noAutocapitalization().autocorrectionDisabled()
                            .keyboard(.emailAddress)
                            .textContentType(.username)
                            .accessibilityIdentifier("labUsername")
                    }
                    row("Password") {
                        SecureField("Required", text: $password)
                            .textContentType(.password)
                            .accessibilityIdentifier("labPassword")
                    }
                    #if DEBUG
                    if isLab {
                        Toggle("Use a disposable lab account", isOn: $consent)
                            .accessibilityIdentifier("labConsent")
                    }
                    #endif
                } footer: {
                    footnote
                }
                Section {
                    DisclosureGroup("Advanced", isExpanded: $showingAdvanced) {
                        row("Server") {
                            TextField("Automatic", text: $server)
                                .noAutocapitalization().autocorrectionDisabled()
                                .keyboard(.URL)
                                .accessibilityIdentifier("serverHost")
                        }
                        if !serverHost.isEmpty {
                            row("Security") {
                                Picker("Security", selection: $security) {
                                    Text("STARTTLS").tag(XMPPTransportSecurity.startTLS)
                                    Text("Direct TLS").tag(XMPPTransportSecurity.directTLS)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .accessibilityIdentifier("serverSecurity")
                            }
                            row("Port") {
                                TextField(String(security.defaultPort), text: $port)
                                    .keyboard(.numberPad)
                                    .accessibilityIdentifier("serverPort")
                            }
                        }
                    }
                }
                Section { actions }
            }
            .toolbarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { DiscardingCancelButton(isDirty: isDirty) { dismiss() } } }
            .sheet(isPresented: $showingRestore) { RestoreTransferView(model: model).themedRoot() }
            // A restore signs this install in as the transferred account.
            .onChange(of: model.transferRestored) { _, restored in if restored { dismiss() } }
        }
        .interactiveDismissDisabled(isDirty || model.session.isConnecting)
        #endif
    }

    #if os(iOS)
    private var actions: some View {
        VStack(spacing: 16) {
            Button(action: connect) {
                Text(model.session.isConnecting ? "Signing in…" : "Sign In")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .prominentActionStyle()
            .buttonBorderShape(.capsule)
            .disabled(!canConnect)
            .accessibilityIdentifier("Connect")
            if let sessionNote {
                Text(sessionNote).font(.subheadline).foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                if model.canRestoreTransfer {
                    Button { showingRestore = true } label: { Text("Restore from a transfer…").textButtonTarget() }
                        .accessibilityIdentifier("signInRestoreTransfer")
                }
                if model.accountID.isEmpty {
                    Button(action: exploreSamples) { Text("Explore sample conversations").textButtonTarget() }
                        .accessibilityIdentifier("exploreSamples")
                }
            }
            // With the automatic style a tap anywhere in the row, the disabled Sign In button included, presses them all.
            .buttonStyle(.borderless)
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }
    #endif

    private func exploreSamples() {
        Task {
            await model.loadDemo()
            dismiss()
        }
    }

    private func connect() {
        model.signInProblem = nil
        edited = false
        trying = true
        Task {
            if await model.connect(username: address, password: password, server: manualServer) {
                password = ""
                dismiss()
            } else { trying = false }
        }
    }

    private var problem: SignInProblem? { edited ? nil : model.signInProblem }

    private var footnote: some View {
        Text(problem?.text ?? route)
            .foregroundStyle(problem == nil ? AnyShapeStyle(.foreground) : AnyShapeStyle(.red))
            .accessibilityIdentifier("signInNote")
    }

    // High priority, or the Sign In button's changing label cuts it off.
    private func announceProblem() {
        guard let problem else { return }
        var announcement = AttributedString(problem.text)
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
    }

    // Why it is offline is the footnote's to say.
    private var sessionNote: String? {
        if case .offline = model.session { nil } else { model.session.label }
    }

    #if os(macOS)
    private var macForm: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 6) {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 48, height: 48)
                            .overlay { Image(systemName: "bubble.left.fill").font(.system(size: 22)).foregroundStyle(.white) }
                            .accessibilityHidden(true)
                        Text("Sign In").font(.title2.bold()).padding(.top, 4)
                        Text("Use your XMPP address.").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                Section {
                    TextField("Address", text: $address, prompt: Text("name@example.org"))
                        .autocorrectionDisabled()
                        .textContentType(.username)
                        .focused($focus, equals: .address)
                        .onSubmit { focus = .password }
                        .accessibilityIdentifier("labUsername")
                    SecureField("Password", text: $password, prompt: Text("Required"))
                        .textContentType(.password)
                        .focused($focus, equals: .password)
                        .onSubmit { if canConnect { connect() } }
                        .accessibilityIdentifier("labPassword")
                    #if DEBUG
                    if isLab {
                        Toggle("Use a disposable lab account", isOn: $consent)
                            .accessibilityIdentifier("labConsent")
                    }
                    #endif
                } footer: {
                    footnote.frame(maxWidth: .infinity, alignment: .leading)
                }
                Section {
                    DisclosureGroup("Advanced", isExpanded: $showingAdvanced) {
                        TextField("Server", text: $server, prompt: Text("Automatic"))
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("serverHost")
                        if !serverHost.isEmpty {
                            Picker("Security", selection: $security) {
                                Text("STARTTLS").tag(XMPPTransportSecurity.startTLS)
                                Text("Direct TLS").tag(XMPPTransportSecurity.directTLS)
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("serverSecurity")
                            TextField("Port", text: $port, prompt: Text(String(security.defaultPort)))
                                .accessibilityIdentifier("serverPort")
                        }
                    }
                } footer: {
                    if let sessionNote { Text(sessionNote).frame(maxWidth: .infinity, alignment: .leading) }
                }
                macAlternatives
            }
            .formStyle(.grouped)
            .defaultFocus($focus, .address)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { DiscardingCancelButton(isDirty: isDirty) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.session.isConnecting ? "Signing In…" : "Sign In", action: connect)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canConnect)
                        .accessibilityIdentifier("Connect")
                }
            }
            .sheet(isPresented: $showingRestore) { RestoreTransferView(model: model).themedRoot() }
            // A restore signs this install in as the transferred account.
            .onChange(of: model.transferRestored) { _, restored in if restored { dismiss() } }
        }
        .allowsQuitWhileOpen()
    }

    @ViewBuilder private var macAlternatives: some View {
        if model.canRestoreTransfer || model.accountID.isEmpty {
            Section {
                if model.canRestoreTransfer {
                    Button("Restore from a Transfer…") { showingRestore = true }
                        .accessibilityIdentifier("signInRestoreTransfer")
                }
                if model.accountID.isEmpty {
                    Button("Explore Sample Conversations", action: exploreSamples)
                        .accessibilityIdentifier("exploreSamples")
                }
            }
        }
    }
    #endif

    #if os(iOS)
    private func row<Content: View>(_ title: String, @ViewBuilder field: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(.secondary).frame(width: 88, alignment: .leading)
            field()
        }
    }
    #endif
}

// A sheet holding typed input can't be swiped away (`interactiveDismissDisabled`), so Cancel is the way out, and it asks
// before the input is lost.
struct DiscardingCancelButton: View {
    let isDirty: Bool
    let cancel: () -> Void
    @State private var confirming = false

    var body: some View {
        Button("Cancel") { if isDirty { confirming = true } else { cancel() } }
            .confirmationDialog("Discard changes?", isPresented: $confirming, titleVisibility: .hidden) {
                Button("Discard Changes", role: .destructive, action: cancel)
                Button("Keep Editing", role: .cancel) {}
            }
    }
}
