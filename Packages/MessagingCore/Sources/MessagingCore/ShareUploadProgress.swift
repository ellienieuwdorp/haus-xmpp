import Foundation

/// How far one file's PUT has gone, for the share sheet. Held in memory only. Another slot for the same message is a
/// new attempt with a bar of its own.
public struct ShareUploadProgress: Sendable, Equatable {
    public let accountID: String
    public let messageID: String
    public let slot: String
    /// Nil once the PUT has ended, whether or not it succeeded.
    public let fraction: Double?

    public init(accountID: String, messageID: String, slot: String, fraction: Double?) {
        self.accountID = accountID; self.messageID = messageID; self.slot = slot; self.fraction = fraction
    }
}

/// Passes on a report only when it moves its attempt forward by a whole percent, and an attempt's end once; nothing
/// after an end. A report for another slot of the same message starts over.
public final class ShareUploadMeter: @unchecked Sendable {
    // Guarded by `lock`.
    private var shown: [String: (slot: String, percent: Int?)] = [:]
    private let lock = NSLock()

    public init() {}

    public func pass(_ report: ShareUploadProgress) -> ShareUploadProgress? {
        lock.withLock {
            let key = report.accountID + "\n" + report.messageID
            let last = shown[key].flatMap { $0.slot == report.slot ? $0 : nil }
            guard let fraction = report.fraction else {
                shown[key] = (report.slot, nil)
                return last?.percent == nil ? nil : report
            }
            guard fraction.isFinite else { return nil }
            let clamped = min(1, max(0, fraction)), percent = Int(clamped * 100)
            if let last { guard let before = last.percent, percent > before else { return nil } }
            shown[key] = (report.slot, percent)
            return ShareUploadProgress(accountID: report.accountID, messageID: report.messageID, slot: report.slot, fraction: clamped)
        }
    }
}
