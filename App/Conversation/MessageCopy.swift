import MessageStore

// Trying a returned edit or unsend again, beside sending a failed message again.
extension ReturnedRevision {
    var notice: String { body == nil ? "Not unsent" : "Edit not sent" }
    var retryTitle: String { body == nil ? "Retry unsend" : "Retry edit" }
}

extension RejectedOutgoing {
    func alert(name: String, isGroup: Bool) -> String {
        if isWithdrawnReaction { return "Your reaction in the chat with \(name) wasn't sent. \(RejectionCopy.reason(rejection, isGroup: isGroup))" }
        let failure = revision.map { $0.body == nil ? "unsent" : "edited" } ?? "delivered"
        return "A message to \(name) wasn't \(failure). \(RejectionCopy.reason(rejection, isGroup: isGroup)) You can retry it from the message."
    }
}

struct RetryCopy {
    let title: String
    let button: String
    let explanation: String
    // Setting encryption up again took the keys it needs, so the store refuses a retry. An unsend needs none.
    let isPossible: Bool

    init(_ message: ChatMessage?, isGroup: Bool) {
        let returned = message?.returnedRevision
        let rejection = returned?.rejection ?? message?.rejection
        isPossible = rejection != MessageStore.encryptionResetRejection || returned.map { $0.body == nil } == true
        let reason = rejection.map { RejectionCopy.reason($0, isGroup: isGroup) }
        switch returned {
        case let returned? where returned.body == nil:
            (title, button) = ("Unsend this message again?", "Unsend again")
        case .some: (title, button) = ("Send this edit again?", "Send again")
        case nil: (title, button) = (isPossible ? "Send this message again?" : "This message can’t be sent", "Send again")
        }
        if !isPossible, let reason {
            explanation = reason
        } else if let returned, rejection == MessageStore.olderEncryptionRejection {
            explanation = "\(returned.notice). This chat now uses older encryption, so servers can see which message you take back."
        } else if let returned, rejection == MessageStore.encryptionResetRejection {
            explanation = "\(returned.notice). Encryption was set up again before it was sent."
        } else if let returned, let reason {
            explanation = "\(returned.notice). \(reason) Trying again only helps once that has changed."
        } else if let reason {
            explanation = "It wasn't delivered. \(reason) Sending again only helps once that has changed."
        } else {
            explanation = "The recipient may already have it. Sending again could create a duplicate."
        }
    }
}

enum UnreadableCopy {
    static func bubble(_ reason: UnreadableReason, isOutgoing: Bool) -> String {
        switch reason {
        case .notForThisDevice: isOutgoing ? "Sent from another device and not encrypted for this \(ThisDevice.noun)" : "Not encrypted for this \(ThisDevice.noun)"
        case .unsupportedEncryption, .malformedContent, .decryptFailed: "Couldn't read this message"
        case .rejectedDevice: isOutgoing ? "Sent from a device you blocked" : "From a device you blocked"
        case .retentionLimit: "Not kept: too many messages waiting for review"
        case .encryptionReset: "Encrypted for this \(ThisDevice.noun) before encryption was set up again"
        }
    }
    static func preview(_ reason: UnreadableReason) -> String {
        switch reason {
        case .notForThisDevice: "Not encrypted for this \(ThisDevice.noun)"
        case .unsupportedEncryption, .malformedContent, .decryptFailed: "Couldn't read this message"
        case .rejectedDevice: "From a device you blocked"
        case .retentionLimit: "Not kept: too many messages waiting"
        case .encryptionReset: "Encrypted before encryption was set up again"
        }
    }
}
