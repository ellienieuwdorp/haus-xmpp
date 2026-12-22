import Foundation
import MessageStore
import MessagingCore
import OMEMO
import XMPPProtocol
import os

extension AppModel {
    // A chat is read while it is open, on screen and in front (`LifecycleSignals.readsOpenChat`).
    func syncReading() {
        guard openChatID != nil else { return }
        let restarted = openUnread.setReading(lifecycle.readingChat(openChatID: shownChatID) != nil,
                                              newestReceived: timelineWindow.newestReceivedID)
        if restarted {
            readingStarts += 1
            // A return to the foreground loads by itself once its transition lets work in again.
            if !quiescing { refreshSoon(.openChat) }
        } else if !openUnread.isBeingRead {
            readMarks.flush()
        }
    }

    // Everything up to a received message on screen is read: here at once, then published with XEP-0490; the peer gets
    // a read marker only when the read-receipts switch allows.
    func messageSeen(_ messageID: String) {
        guard !quiescing, store != nil, let index = messages.lastIndex(where: { $0.id == messageID }), !messages[index].isOutgoing,
              lifecycle.reading(messages[index].chatID, openChatID: shownChatID),
              openUnread.sees(messages[index]) else { return }
        readMarks.saw(ReadMarks.Seen(messages[index], in: messages[...index]))
    }

    // Local-first and independent of the read-receipts switch, which governs only what the peer is told.
    func recordRead(_ seen: ReadMarks.Seen) async -> Bool {
        guard accountID == seen.accountID, let store else { return false }
        engine.activeOperations += 1
        defer { engine.activeOperations -= 1 }
        do {
            let moved = try await store.markRead(accountID: seen.accountID, chatID: seen.chatID, throughMessageID: seen.messageID)
            let unread = try await store.unreadMessages(accountID: seen.accountID, chatID: seen.chatID)
            if accountID == seen.accountID, openChatID == seen.chatID { openUnread.counted(unread?.count ?? 0, from: unread?.firstMessageID) }
            return moved
        } catch {
            // Reported again as the chat is read again.
            if accountID == seen.accountID, openChatID == seen.chatID { openUnread.forgetSeen() }
            return false
        }
    }

    func announceRead(_ read: ReadMarks.Recorded) {
        let seen = read.seen
        guard accountID == seen.accountID else { return }
        if read.moved {
            refreshSoon(.chats)
            publishReadState()
        }
        guard let markerID = seen.markerID, hasTransportOwnership, !quiescing, !isDemo, let encryption = engine.encryption else { return }
        let token = engine.generation
        engine.activeOperations += 1
        Task {
            defer { engine.activeOperations -= 1 }
            let queued: String?
            do {
                // An older message shown again: the peer has been told about a later one, or is not to be.
                guard let store, try await !store.isReadPast(accountID: seen.accountID, chatID: seen.chatID, messageID: seen.messageID),
                      engine.generation == token else { return }
                queued = try await encryption.queueReceipt(account: seen.accountID, chatID: seen.chatID, messageID: markerID, kind: .marker)
            } catch {
                Self.syncLog.notice("read marker not queued: \(ConnectionSetup.detail(error), privacy: .public)")
                return
            }
            if queued != nil, engine.generation == token { startOutbox() }
        }
    }

    // A read marker is queued only under the lease, so what was seen before it was taken is reported again.
    func ownershipReady(store: MessageStore, account: String) async {
        if openChatID != nil {
            openUnread.forgetSeen()
            readingStarts += 1
        }
        await dismissOpenChatNotifications(store: store, account: account)
    }

    // The peer gets no read marker: nothing was shown.
    func markChatsRead(_ chatIDs: [String]) async {
        guard let store else { return }
        let account = accountID
        guard let moved = try? await store.markChatsRead(accountID: account, chatIDs: chatIDs), !moved.isEmpty, accountID == account else { return }
        await refresh(.chats)
        publishReadState()
    }

    // Counted as an operation so a background transition joins it, one asked for right before that transition too; what
    // fails stays pending for the next connection.
    func publishReadState() {
        guard !isDemo, session.receives, !quiescing, let client, let store else { return }
        guard !readPublication.running else { readPublication.again = true; return }
        readPublication.running = true
        let account = accountID, token = engine.generation
        engine.activeOperations += 1
        Task {
            defer { readPublication.running = false; engine.activeOperations -= 1 }
            repeat {
                readPublication.again = false
                guard engine.generation == token else { return }
                do {
                    guard await fetchReadState(account: account, client: client, token: token) else { continue }
                    try await ReadSync(store: store).push(account: account, client: client)
                }
                catch { Self.syncLog.notice("read state not published: \(ConnectionSetup.detail(error), privacy: .public)"); return }
            } while readPublication.again && !quiescing
        }
    }

    // Publishing before the catch-up and this fetch could replace a newer position. False while it is not known.
    func fetchReadState(account: String, client: XMPPClient, token: UUID) async -> Bool {
        if readPublication.fetched == token { return true }
        guard caughtUp, let store, let encryption = engine.encryption else { return false }
        do {
            guard let moved = try await ReadSync(store: store).pull(account: account, client: client, encryption: encryption),
                  engine.generation == token else { return false }
            readPublication.fetched = token
            if moved { refreshSoon(.chats) }
            return true
        } catch {
            Self.syncLog.notice("read state not fetched: \(ConnectionSetup.detail(error), privacy: .public)")
            return false
        }
    }

    // What the connection still has to bring in. Offline nothing arrives, so nothing is waited for either.
    var unreadCatchUp: OpenChatUnread.CatchUp {
        isDemo || caughtUp ? .finished : session.isConnected ? .running : .offline
    }

    // The last load of a catch-up starts after it finished, and only then does the open chat follow its newest freely.
    func catchUpEnded() {
        guard !caughtUp else { return }
        caughtUp = true
        refreshSoon(.openChat)
    }
}
