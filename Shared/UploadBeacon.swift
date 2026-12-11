import Foundation
import MessagingCore
import notify
import XMPPProtocol

// The Mac's share extension only queues; the running app uploads. Each message's progress is the in-memory state of a
// Darwin notification name: the App Group, then a hash of account and message. Any process may set a state, so a
// reading only ever draws a bar.
enum UploadBeacon {
    private static let ended: UInt64 = 0xFFFF_FFFF

    static func name(account: String, messageID: String) -> String {
        SharedStorage.group + ".upload." + Data.sha256(Data((account + "\n" + messageID).utf8)).hexString.prefix(32)
    }

    // The attempt in the high half, so another slot starts a bar of its own; in the low half one more than the per
    // mille sent, or `ended`. Zero is nothing published.
    static func state(attempt: String, fraction: Double?) -> UInt64 {
        let attempt = Data.sha256(Data(attempt.utf8)).prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let low = fraction.map { UInt64((min(1, max(0, $0.isFinite ? $0 : 0)) * 1000).rounded()) + 1 } ?? ended
        return attempt << 32 | low
    }

    static func reading(_ state: UInt64, account: String, messageID: String) -> ShareUploadProgress? {
        let low = state & 0xFFFF_FFFF
        guard low != 0, low == ended || low <= 1001 else { return nil }
        return ShareUploadProgress(accountID: account, messageID: messageID, slot: String(state >> 32, radix: 16),
                                   fraction: low == ended ? nil : Double(low - 1) / 1000)
    }

    @MainActor final class Publisher {
        private var tokens: [String: Int32] = [:]

        func publish(account: String, messageID: String, attempt: String, fraction: Double?) {
            let name = UploadBeacon.name(account: account, messageID: messageID)
            var token = tokens[name] ?? NOTIFY_TOKEN_INVALID
            if token == NOTIFY_TOKEN_INVALID {
                guard fraction != nil, notify_register_check(name, &token) == NOTIFY_STATUS_OK else { return }
                tokens[name] = token
            }
            notify_set_state(token, UploadBeacon.state(attempt: attempt, fraction: fraction))
            guard fraction == nil else { return }
            notify_cancel(token)
            tokens[name] = nil
        }
    }

    @MainActor final class Reader {
        private var tokens: [String: Int32] = [:]

        func read(account: String, messageID: String) -> ShareUploadProgress? {
            let name = UploadBeacon.name(account: account, messageID: messageID)
            var token = tokens[name] ?? NOTIFY_TOKEN_INVALID
            if token == NOTIFY_TOKEN_INVALID {
                guard notify_register_check(name, &token) == NOTIFY_STATUS_OK else { return nil }
                tokens[name] = token
            }
            var state: UInt64 = 0
            guard notify_get_state(token, &state) == NOTIFY_STATUS_OK else { return nil }
            return UploadBeacon.reading(state, account: account, messageID: messageID)
        }

        func stop() {
            for token in tokens.values { notify_cancel(token) }
            tokens = [:]
        }
    }
}
