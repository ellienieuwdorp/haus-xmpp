import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Picking, then looking over what was picked. Clear until there is something to show, so a picker comes up over the chat
// and goes down to show the approval screen already in place. Over the full screen, so the chat beneath stays open.
@MainActor final class MediaFlowController: UIViewController {
    enum Start {
        // Nothing to pick: what is in the request, such as a recent photo or the composer's tray.
        case items
        case photos, camera, files
    }

    private let start: Start
    private var request: MediaApprovalRequest
    private let limit: Int
    private let actions: MediaApprovalActions
    private let abandoned: () -> Void
    private var approval: UIHostingController<MediaApprovalView>?
    private var picking: ((_ picked: [MediaApprovalItem]?) -> Void)?
    private var started = false

    // `abandoned` is called when the first picker closes with nothing picked.
    init(_ start: Start, request: MediaApprovalRequest, limit: Int, actions: MediaApprovalActions, abandoned: @escaping () -> Void) {
        self.start = start
        self.request = request
        self.limit = limit
        self.actions = actions
        self.abandoned = abandoned
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        // Over the full screen the approval's hidden status bar holds only while this captures it from the chat.
        modalPresentationCapturesStatusBarAppearance = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var childForStatusBarHidden: UIViewController? { approval }
    override var childForStatusBarStyle: UIViewController? { approval }

    func present(over controller: UIViewController) {
        if case .items = start {
            showApproval()
            controller.present(self, animated: true)
        } else {
            controller.present(self, animated: false)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        guard approval == nil else { return }
        picking = { [weak self] picked in
            guard let self else { return }
            guard let picked else { return abandoned() }
            request.items = Self.merged(request.items, with: picked, replacing: false)
            request.focus = picked.first?.id
            showApproval()
        }
        switch start {
        case .items: break
        case .photos: presentPhotos(selected: [], room: limit - request.items.count)
        case .camera: presentCamera()
        case .files: presentFiles()
        }
    }

    private func showApproval() {
        var actions = actions
        actions.addMore = { [weak self] items in await self?.addMore(to: items) }
        let host = UIHostingController(rootView: MediaApprovalView(request, actions: actions))
        // A black stage in either appearance, as in the photo viewer.
        host.overrideUserInterfaceStyle = .dark
        host.view.backgroundColor = .black
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)
        approval = host
        setNeedsStatusBarAppearanceUpdate()
    }

    // The library opens with what came from it selected, so it also takes items out and changes their order.
    private func addMore(to items: [MediaApprovalItem]) async -> [MediaApprovalItem]? {
        guard presentedViewController == nil else { return nil }
        let picked = await withCheckedContinuation { continuation in
            picking = { continuation.resume(returning: $0) }
            presentPhotos(selected: items.compactMap(\.assetIdentifier), room: limit - items.filter { $0.assetIdentifier == nil }.count)
        }
        return picked.map { Self.merged(items, with: $0, replacing: true) }
    }

    // Library items follow the picker's order and keep their edits; anything else keeps its place before them.
    static func merged(_ items: [MediaApprovalItem], with picked: [MediaApprovalItem], replacing: Bool) -> [MediaApprovalItem] {
        guard replacing else { return items + picked }
        let known = Dictionary(items.compactMap { item in item.assetIdentifier.map { ($0, item) } }, uniquingKeysWith: { first, _ in first })
        return items.filter { $0.assetIdentifier == nil } + picked.map { pick in pick.assetIdentifier.flatMap { known[$0] } ?? pick }
    }

    private func finishPicking(_ picked: [MediaApprovalItem]?) {
        let finish = picking
        picking = nil
        finish?(picked)
    }

    private func presentPhotos(selected: [String], room: Int) {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .any(of: [.images, .videos])
        configuration.selection = .ordered
        configuration.selectionLimit = max(1, room)
        configuration.preselectedAssetIdentifiers = selected
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        picker.presentationController?.delegate = self
        present(picker, animated: true)
    }

    private func presentCamera() {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.videoQuality = .typeHigh
        picker.delegate = self
        present(picker, animated: true)
    }

    private func presentFiles() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        picker.presentationController?.delegate = self
        present(picker, animated: true)
    }
}

extension MediaFlowController: PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let items = results.map { result in
            let provider = PickedProvider(provider: result.itemProvider)
            var item = MediaApprovalItem(.picked(PickedOriginal { try await MediaSourceStore.shared.keep(photo: provider.provider) }))
            item.assetIdentifier = result.assetIdentifier
            return item
        }
        finishPicking(items.isEmpty ? nil : items)
        picker.dismiss(animated: true)
    }

    // A picker swiped away reports nothing else.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finishPicking(nil) }
}

extension MediaFlowController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let room = max(0, limit - request.items.count)
        if urls.count > room { request.notice = "You can attach up to \(limit) files at a time." }
        let items = urls.prefix(room).compactMap { url -> MediaApprovalItem? in
            let kind = MediaSource.kind(of: UTType(filenameExtension: url.pathExtension)) ?? .file
            guard let source = try? MediaSourceStore.shared.adopt(url, kind: kind, name: url.lastPathComponent) else { return nil }
            return MediaApprovalItem(.picked(PickedOriginal(source)))
        }
        finishPicking(items.isEmpty ? nil : items)
    }

    // The picker puts itself away.
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finishPicking(nil) }
}

extension MediaFlowController: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let store = MediaSourceStore.shared
        var source: MediaSource?
        if let url = info[.mediaURL] as? URL {
            source = try? store.adopt(url, kind: .video, name: "video")
        } else if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.9) {
            source = try? store.keep(data, kind: .image, name: "photo", fileExtension: "jpg")
        }
        finishPicking(source.map { [MediaApprovalItem(.picked(PickedOriginal($0)))] })
        picker.dismiss(animated: true)
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        finishPicking(nil)
        picker.dismiss(animated: true)
    }
}

// Read only by the one task that loads it.
private struct PickedProvider: @unchecked Sendable { let provider: NSItemProvider }
