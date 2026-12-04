import MessagingCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Decided from the types alone, which takes no permission to read.
enum PasteContents {
    // The items that are attached; nil pastes text. Files win, since a copied text file also offers its text; text wins
    // over an image of itself, as a copy from a web page offers both.
    static func attached(_ items: [[String]]) -> [Int]? {
        let files = items.indices.filter { isFile(items[$0]) && type(items[$0]) != nil }
        if !files.isEmpty { return files }
        if items.contains(where: hasText) { return nil }
        let media = items.indices.filter { type(items[$0]) != nil }
        return media.isEmpty ? nil : media
    }

    static func type(_ types: [String]) -> UTType? {
        // A folder has no contents to send.
        if isFile(types) { return types.lazy.filter { !$0.hasPrefix(filesPrefix) }.compactMap { UTType($0) }.first { $0.conforms(to: .data) } }
        guard let kind = SharedItemIntake.kind(of: types), [.image, .video, .file].contains(kind) else { return nil }
        return SharedItemIntake.preferredType(for: kind, registeredTypes: types)
    }

    // The Files app puts a type of its own beside the file's.
    static func isFile(_ types: [String]) -> Bool { types.contains { $0.hasPrefix(filesPrefix) } }

    private static let filesPrefix = "com.apple.DocumentManager."

    private static func hasText(_ types: [String]) -> Bool {
        types.compactMap { UTType($0) }.contains { $0.conforms(to: .text) || $0.conforms(to: .rtfd) }
    }
}

// SwiftUI's field refuses a paste without text. UIKit then asks the responders around it, of which this is the nearest one
// of the app's own.
final class ComposerHostingController: UIHostingController<AnyView> {
    fileprivate weak var pasteTarget: ComposerPasteView?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard action == #selector(paste(_:)) else { return super.canPerformAction(action, withSender: sender) }
        guard let pasteTarget, pasteTarget.takesFiles, let types = UIPasteboard.general.types(forItemSet: nil) else { return false }
        return PasteContents.attached(types) != nil
    }

    override func paste(_ sender: Any?) { pasteTarget?.take(UIPasteboard.general.itemProviders) }
}

private final class ComposerPasteView: UIView, UITextPasteDelegate {
    var takesFiles = false { didSet { if takesFiles != oldValue { configureField() } } }
    var attach: ([MediaApprovalItem]) -> Void = { _ in }
    private weak var field: UITextView?
    private var pasted: [NSItemProvider] = []

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        let host = sequence(first: self as UIResponder) { $0.next }.lazy.compactMap { $0 as? ComposerHostingController }.first
        host?.pasteTarget = self
    }

    // SwiftUI can replace the field, so it is looked for each time one takes the keyboard.
    @objc func editingBegan(_ notification: Notification) {
        guard let text = notification.object as? UITextView, ComposerState.textView(behind: self) === text else { return }
        field = text
        configureField()
    }

    // With no configuration of its own the field is given only items with text, which leaves out a file copied beside a
    // text file.
    private func configureField() {
        field?.pasteDelegate = takesFiles ? self : nil
        field?.pasteConfiguration = takesFiles ? Self.configuration : nil
    }

    private static let configuration: UIPasteConfiguration = {
        let configuration = UIPasteConfiguration(forAccepting: NSString.self)
        configuration.addAcceptableTypeIdentifiers([UTType.data.identifier])
        return configuration
    }()

    func take(_ providers: [NSItemProvider]) {
        let types = providers.map(\.registeredTypeIdentifiers)
        guard takesFiles, let attached = PasteContents.attached(types) else { return }
        // One more than fits still tells the user that some were left out.
        attach(attached.prefix(ComposerPlan.trayLimit + 1).map { Self.item(providers[$0], types: types[$0]) })
    }

    // The field pastes when any of the copy is text, calling this for each item in one turn.
    func textPasteConfigurationSupporting(_ field: any UITextPasteConfigurationSupporting, transform item: any UITextPasteItem) {
        if PasteContents.attached([item.itemProvider.registeredTypeIdentifiers]) == nil { item.setDefaultResult() } else { item.setNoResult() }
        pasted.append(item.itemProvider)
        guard pasted.count == 1 else { return }
        Task {
            let providers = pasted
            pasted = []
            take(providers)
        }
    }

    // Loading starts here, while the paste still lets the app read the clipboard.
    private static func item(_ provider: NSItemProvider, types: [String]) -> MediaApprovalItem {
        let type = PasteContents.type(types) ?? .data, kind = MediaSource.kind(of: type) ?? .file
        let name = PasteContents.isFile(types) || kind == .file ? provider.suggestedName : kind == .video ? "video" : "photo"
        let (sources, loaded) = AsyncThrowingStream.makeStream(of: MediaSource.self)
        _ = provider.loadFileRepresentation(for: type) { url, _, error in
            do {
                guard let url else { throw error ?? AttachmentPreparer.Failure.unreadable }
                let name = name.map(SharedItemIntake.safeName) ?? url.lastPathComponent
                loaded.yield(try MediaSourceStore.shared.keep(copyOf: url, kind: kind, name: name))
                loaded.finish()
            } catch {
                loaded.finish(throwing: error)
            }
        }
        return MediaApprovalItem(.picked(PickedOriginal {
            for try await source in sources { return source }
            throw AttachmentPreparer.Failure.unreadable
        }))
    }
}

private struct ComposerPasteHook: UIViewRepresentable {
    let takesFiles: Bool
    let attach: ([MediaApprovalItem]) -> Void

    func makeUIView(context: Context) -> ComposerPasteView {
        let view = ComposerPasteView()
        view.isUserInteractionEnabled = false
        NotificationCenter.default.addObserver(view, selector: #selector(ComposerPasteView.editingBegan),
                                               name: UITextView.textDidBeginEditingNotification, object: nil)
        return view
    }

    func updateUIView(_ view: ComposerPasteView, context: Context) {
        view.attach = attach
        view.takesFiles = takesFiles
    }
}

extension MediaApprovalRequest {
    mutating func add(pasted: [MediaApprovalItem], limit: Int) {
        let room = max(0, limit - items.count)
        if pasted.count > room { notice = "You can attach up to \(limit) files at a time." }
        items += pasted.prefix(room)
        focus = pasted.first?.id
    }
}

extension View {
    // Files can be pasted whenever the attach button works.
    func composerField(_ state: ComposerState, model: AppModel, editing: Bool, onPaste: @escaping ([MediaApprovalItem]) -> Void) -> some View {
        let takesFiles = model.canSendAttachments && !editing && !state.dispatching && !model.isSending
        return background(FieldAnchor { state.fieldAnchor = $0 })
            .background(ComposerPasteHook(takesFiles: takesFiles, attach: onPaste))
    }
}
