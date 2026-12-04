import MessageStore

// Trying a returned edit or unsend again, beside sending a failed message again.
extension ReturnedRevision {
    var notice: String { body == nil ? "Not unsent" : "Edit not sent" }
    var retryTitle: String { body == nil ? "Retry unsend" : "Retry edit" }
}

extension RejectedOutgoing {
    // A returned reaction only disappears.
    var showsFailure: Bool { messageID != nil || revision != nil }

    func alert(name: String, isGroup: Bool) -> String {
        let failure = revision.map { $0.body == nil ? "unsent" : "edited" } ?? "delivered"
        return "A message to \(name) wasn't \(failure). \(RejectionCopy.reason(rejection, isGroup: isGroup)) You can retry it from the message."
    }
}

struct RetryCopy {
    let title: String
    let button: String
    let explanation: String
    // Setting encryption up again took the keys it needs, so the store refuses a retry.
    let isPossible: Bool

    init(_ message: ChatMessage?, isGroup: Bool) {
        let returned = message?.returnedRevision
        let rejection = returned?.rejection ?? message?.rejection
        isPossible = rejection != MessageStore.encryptionResetRejection
        let reason = rejection.map { RejectionCopy.reason($0, isGroup: isGroup) }
        switch returned {
        case let returned? where returned.body == nil:
            (title, button) = ("Unsend this message again?", "Unsend again")
        case .some: (title, button) = ("Send this edit again?", "Send again")
        case nil: (title, button) = (isPossible ? "Send this message again?" : "This message can’t be sent", "Send again")
        }
        if !isPossible, let reason {
            explanation = reason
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

// The error's own text is written by whoever bounced the message and is never shown.
enum RejectionCopy {
    static func reason(_ rejection: String, isGroup: Bool) -> String {
        switch rejection {
        case "blocked": "You blocked this contact."
        // Not a server's answer: what it needs to be sent went with the old encryption.
        case MessageStore.encryptionResetRejection: "Encryption was set up again before delivery was confirmed. If it didn’t arrive, send it as a new message."
        case "item-not-found", "service-unavailable", "gone", "jid-malformed", "registration-required", "subscription-required":
            isGroup ? "The group isn't available." : "This address doesn't exist or isn't accepting messages."
        case "remote-server-not-found": "Their server couldn't be found."
        case "remote-server-timeout": "Their server didn't answer."
        case "not-acceptable", "not-allowed": isGroup ? "You weren't in the group when it was sent." : "Their server refused it."
        case "forbidden", "not-authorized": isGroup ? "You aren't allowed to send to this group." : "Their server refused it."
        case "policy-violation": "A server refused it under its rules."
        case "resource-constraint", "internal-server-error": "A server couldn't handle it right now."
        default: "A server returned it."
        }
    }
}
