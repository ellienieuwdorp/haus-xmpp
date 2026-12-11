import Foundation
import Observation

enum UploadEvent: Equatable, Sendable {
    case sent(UploadTag, fraction: Double)
    case ended(UploadTag)
}

// How far each of the selected account's files has uploaded, in memory only. Another account's reports are dropped and
// selecting an account empties it. An ended attempt reports nothing more; within one, a bar only moves forward.
@MainActor @Observable final class UploadProgress {
    private(set) var fractions: [String: Double] = [:]
    @ObservationIgnored private(set) var account = ""
    @ObservationIgnored private var attempts: [String: UploadTag] = [:]
    @ObservationIgnored private var ended: Set<UploadTag> = []
    @ObservationIgnored private var listening: Task<Void, Never>?

    // In order, so an attempt's end is never overtaken by its last bytes.
    func listen(to uploader: AttachmentUploader) {
        let (events, sink) = AsyncStream.makeStream(of: UploadEvent.self)
        uploader.onProgress { sink.yield($0) }
        listening?.cancel()
        listening = Task { [weak self] in
            for await event in events { self?.apply(event) }
        }
    }

    func select(account: String) {
        guard account != self.account else { return }
        self.account = account
        fractions = [:]
        attempts = [:]
        ended = []
    }

    func apply(_ event: UploadEvent) {
        switch event {
        case .sent(let tag, let fraction):
            guard !account.isEmpty, tag.account == account, !ended.contains(tag), fraction.isFinite else { return }
            let value = min(1, max(0, fraction))
            let id = tag.messageID
            if attempts[id] == tag {
                guard let shown = fractions[id], Int(value * 100) > Int(shown * 100) else { return }
            }
            attempts[id] = tag
            fractions[id] = value
        case .ended(let tag):
            guard tag.account == account else { return }
            ended.insert(tag)
            guard attempts[tag.messageID] == tag else { return }
            attempts[tag.messageID] = nil
            fractions[tag.messageID] = nil
        }
    }

    static func percent(_ fraction: Double) -> String {
        (Double(Int(fraction * 100)) / 100).formatted(.percent.precision(.fractionLength(0)))
    }
}

extension UploadProgress {
    // `-haus-demo-upload` in a Debug build: a demo send shows its upload as a slow server would, over twenty seconds.
    func simulate(account: String, messageID: String) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-haus-demo-upload") else { return }
        let tag = UploadTag(account: account, messageID: messageID, url: "demo")
        Task {
            for step in 0...100 {
                apply(.sent(tag, fraction: Double(step) / 100))
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            apply(.ended(tag))
        }
        #endif
    }
}
