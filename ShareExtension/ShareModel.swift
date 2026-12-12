import Foundation
import MessageStore
import MessagingCore
import Observation
import OMEMO
import os
import UniformTypeIdentifiers
import XMPPProtocol
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// Writes go through `OutgoingEnqueue` into the shared store, which needs no transport lease, so a share is queued
// before anything sends. The iPhone then sends under the lease while the sheet is up; the Mac rings the running app,
// which owns the lease. Nothing here migrates the store, accepts trust or sends plaintext.
@MainActor @Observable final class ShareModel {
    typealias Delivery = ShareRules.Delivery

    var phase = Phase.loading
    private(set) var chats: [ShareRules.Chat] = []
    private(set) var items: [SharedItem] = []
    // The chats show before everything shared was copied here.
    private(set) var hasItems = false
    private(set) var leftOut: (skipped: Int, unreadable: Int) = (0, 0)
    // A chat picked in the system's share sheet: the share opens on its approval, without the picker.
    private(set) var opensSuggestion = false
    var selection: [String] = []
    var text = ""
    var search = ""
    // Why the last Send queued nothing.
    var notice: String?
    var offer: AttachmentPreparer.Shortening?
    private(set) var avatars: [String: PlatformImage] = [:]

    var isPreparing = false
    // What preparing the files is doing, while it does, and their order to count them by.
    private(set) var preparing: AttachmentStageFeed?
    @ObservationIgnored private var preparingOrder: [UUID] = []
    var progress = 0.0
    // The file being uploaded while one is, and which of the share's files it is.
    var uploading: AttachmentStage?
    var uploadPosition: String?
    @ObservationIgnored var uploadingID: String?
    var deliveries: [String: Delivery] = [:]
    var outcomeNote: String?
    var failureReasons: [String: String] = [:]

    private var incoming: [SharedItem.Kind] = []
    @ObservationIgnored var root: URL?
    @ObservationIgnored var store: MessageStore?
    @ObservationIgnored var encryption: OMEMOService?
    @ObservationIgnored var account: NotificationAccount?
    @ObservationIgnored var accountID = ""
    @ObservationIgnored var blocklist = XMPPBlocklist()
    @ObservationIgnored var uploadService: XMPPUploadService?
    @ObservationIgnored var roomMembers: [String: [String]] = [:]
    @ObservationIgnored var contactLinks: [String: ContactLink] = [:]
    @ObservationIgnored var names = PeerNames()
    private var filesAccepted: Bool?

    @ObservationIgnored var offered: UUID?
    @ObservationIgnored var shortened: [UUID: Int] = [:]
    @ObservationIgnored var preparation: Task<[PreparedAttachment], any Error>?
    @ObservationIgnored var sendTask: Task<Refusal?, Never>?
    @ObservationIgnored var session: ShareSession?
    @ObservationIgnored var sessionTask: Task<[String: ShareItemState], Never>?
    @ObservationIgnored var donation: Task<Void, Never>?
    // While nothing may connect; for good once the sheet closes.
    @ObservationIgnored var closing = false
    @ObservationIgnored var closed = false
    // Between `suspend` and `resume`.
    @ObservationIgnored var away = false
    @ObservationIgnored let sources: Sources
    static let log = Logger(subsystem: "haus.xmpp.ios", category: "share")

    #if DEBUG
    static let queueOnlyKey = "debug.shareQueueOnly"
    #endif

    init(sources: Sources = Sources()) { self.sources = sources }

    private var kinds: [SharedItem.Kind] { hasItems ? items.map(\.kind) : incoming }
    var hasFiles: Bool { kinds.contains { $0 != .link && $0 != .text } }
    var hasMedia: Bool { kinds.contains { $0 == .image || $0 == .video } }
    var files: [SharedItem] { items.filter(\.isFile) }
    var attachmentLimit: Int { AttachmentTransfer.plaintextLimit(serverMaximum: uploadService?.maximumFileSize) }
    var selectedChats: [ShareRules.Chat] { selection.compactMap { id in chats.first { $0.id == id } } }
    var atRecipientLimit: Bool { selection.count >= ShareRules.maximumRecipients }
    var canSend: Bool { phase == .ready && hasItems && ShareRules.canSend(files: files.count, text: text, recipients: selection.count) }

    // Which of several files is being prepared, such as "2 of 3".
    func position(of stage: AttachmentStage) -> String? {
        guard preparingOrder.count > 1, let item = stage.item, let index = preparingOrder.firstIndex(of: item) else { return nil }
        return "\(index + 1) of \(preparingOrder.count)"
    }

    func watchPreparation(of files: [UUID]) -> AttachmentStageFeed {
        preparing?.stop()
        let feed = AttachmentStageFeed()
        preparing = feed
        preparingOrder = files
        return feed
    }

    func endPreparation(_ feed: AttachmentStageFeed) {
        feed.stop()
        guard preparing === feed else { return }
        preparing = nil
        preparingOrder = []
    }

    func unavailableReason(_ chat: ShareRules.Chat) -> String? {
        ShareRules.unavailableReason(chat, hasFiles: hasFiles, filesAccepted: filesAccepted, isBlocked: !chat.isGroup && blocklist.blocks(chat.id))
    }

    func toggle(_ chat: ShareRules.Chat) {
        if let index = selection.firstIndex(of: chat.id) { selection.remove(at: index); return }
        guard unavailableReason(chat) == nil, !atRecipientLimit else { return }
        selection.append(chat.id)
    }

    // The approval dropped the others, files included.
    func keep(_ kept: Set<UUID>) {
        guard files.contains(where: { !kept.contains($0.id) }) else { return }
        items.removeAll { $0.isFile && !kept.contains($0.id) }
    }

    func remove(_ item: SharedItem) {
        items.removeAll { $0.id == item.id }
        // Closing the sheet empties the folder too.
        if let file = item.file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }

    // What is shared decides the first screen, so it is known before anything loads.
    func expect(_ providers: [NSItemProvider], suggestedConversation: String?) {
        incoming = providers.compactMap { SharedItemIntake.kind(of: $0.registeredTypeIdentifiers) }
        opensSuggestion = suggestedConversation != nil
    }

    func load(providers: [NSItemProvider], suggestedConversation: String?) async {
        expect(providers, suggestedConversation: suggestedConversation)
        SharedItemIntake.discardAll()
        guard await open() else { return }
        let suggested = ShareRules.suggestedChat(conversationIdentifier: suggestedConversation, accountID: accountID, chats: chats)
        if let suggested {
            await learnEncryption(of: [suggested.id])
            if let chat = chats.first(where: { $0.id == suggested.id }), unavailableReason(chat) == nil { selection = [chat.id] }
        }
        opensSuggestion = !selection.isEmpty
        phase = .ready
        // The providers are read only by the intake from here on; their callbacks arrive on their own queues.
        nonisolated(unsafe) let providers = providers
        async let known: Void = learnEncryption(of: chats.map(\.id))
        let intake = await SharedItemIntake.load(providers)
        items = intake.items
        leftOut = (intake.skipped, intake.unreadable)
        text = ShareRules.initialText(from: items)
        hasItems = true
        if items.isEmpty { phase = .unavailable("There's nothing here Haus XMPP can send.") }
        await known
        // A chat whose state turned out unavailable cannot stay selected.
        guard phase == .ready else { return }
        selection.removeAll { id in chats.first { $0.id == id }.map { unavailableReason($0) != nil } ?? true }
        if selection.isEmpty { opensSuggestion = false }
    }

    // Opens the store as the notification extension does: never a migration, never another install's data.
    private func open() async -> Bool {
        do {
            let root = try await sources.directory()
            switch ShareAuthorization.check(groupRoot: root.deletingLastPathComponent(), load: sources.account) {
            case .success(let current): account = current
            case .failure(let refusal):
                phase = .unavailable(refusal.message)
                return false
            }
            accountID = account?.accountID ?? ""
            let store = try MessageStore(url: root.appending(path: "messages.sqlite"), schema: .currentOnly)
            let encryption = OMEMOService(store: store, protection: try StateProtection(key: try sources.encryptionKey()))
            self.root = root; self.store = store; self.encryption = encryption
            blocklist = BlockedAddresses.load(accountID: accountID)
            let uploads = UploadServiceMemory(defaults: sources.defaults())
            uploadService = uploads.load(account: accountID)
            filesAccepted = uploads.hasAnswer(account: accountID) ? uploadService != nil : nil
            roomMembers = (try? await encryption.knownGroupRooms(account: accountID)) ?? [:]
            chats = try await storedChats(store)
            return true
        } catch MessageStoreError.upgradeRequired {
            phase = .unavailable("Open Haus XMPP once to finish updating, then share again.")
        } catch {
            Self.log.error("share could not open storage: \(String(describing: type(of: error)), privacy: .public)")
            phase = .unavailable(ShareAuthorization.Refusal.unreadable.message)
        }
        return false
    }

    private func storedChats(_ store: MessageStore) async throws -> [ShareRules.Chat] {
        let links = (try? await store.contactLinks(accountID: accountID)) ?? []
        contactLinks = Dictionary(links.map { ($0.jid, $0) }, uniquingKeysWith: { first, _ in first })
        names = try await store.peerNames(accountID: accountID)
        return try await store.chats(accountID: accountID).filter { $0.id != accountID && $0.request == nil }.map { chat in
            let isGroup = roomMembers[chat.id] != nil
            // Rooms are never linked to a contact.
            let avatar = ContactLink.avatarHash(verified: chat.avatarHash, link: isGroup ? nil : contactLinks[chat.id])
            return ShareRules.Chat(id: chat.id, title: names.name(of: chat.id) ?? chat.title, isGroup: isGroup, isPinned: chat.isPinned,
                                   avatarHash: avatar, lastActivity: chat.lastMessage?.sentAt, encryption: .pending)
        }
    }

    // Refreshes the account's record so a connection uses the password just saved; a refusal writes nothing.
    func authorize() -> Bool {
        guard let root else { return false }
        do { account = try sources.authorization(root: root, accountID: accountID).get() } catch {
            phase = .unavailable(error.message)
            return false
        }
        return true
    }

    func learnEncryption(of ids: [String]) async {
        for id in ids {
            guard let chat = chats.first(where: { $0.id == id }) else { continue }
            let state = await encryptionState(of: chat)
            guard let index = chats.firstIndex(where: { $0.id == id }) else { continue }
            chats[index] = ShareRules.Chat(id: id, title: chat.title, isGroup: chat.isGroup, isPinned: chat.isPinned, avatarHash: chat.avatarHash,
                                           lastActivity: chat.lastActivity, encryption: state)
        }
    }

    func encryptionState(of chat: ShareRules.Chat) async -> ChatCapabilities.Encryption {
        guard let encryption else { return .pending }
        let knowledge: EncryptionKnowledge
        if chat.isGroup {
            let devices = try? await encryption.cachedGroupDevices(account: accountID, room: chat.id)
            knowledge = devices.map {
                .stored(DeviceTrustFacts(GroupChatState(members: roomMembers[chat.id] ?? [], devices: $0), account: accountID))
            } ?? .pending
        } else {
            let overview = try? await encryption.overview(account: accountID, peer: chat.id)
            knowledge = overview.map { .stored(DeviceTrustFacts($0, peer: chat.id)) } ?? .pending
        }
        return ChatCapabilities.derive(isDemo: false, isGroup: chat.isGroup, knowledge: knowledge, reviewPending: false, groupJoined: true,
                                       uploadAvailable: uploadService != nil, sessionReady: false).encryption
    }

    func loadAvatar(_ chat: ShareRules.Chat) {
        guard avatars[chat.id] == nil, let hash = chat.avatarHash, let root else { return }
        let account = accountID
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                AvatarStore.image(at: AvatarStore.url(root: root, account: account, hash: hash), pixels: 120)
            }.value
            if let image { avatars[chat.id] = PlatformImage(cgImage: image) }
        }
    }
}
