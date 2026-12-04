import MessageStore

// The error's own text is written by whoever bounced the message and is never shown.
enum RejectionCopy {
    static func reason(_ rejection: String, isGroup: Bool) -> String {
        switch rejection {
        case "blocked": "You blocked this contact."
        // Not a server's answer: `MessageStore.resetEncryption` failed a queued file whose key went with the old encryption.
        case MessageStore.encryptionResetRejection: "Encryption was set up again before it was sent. Attach the file again to send it."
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
