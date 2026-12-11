import AVFoundation
import Foundation

// The async receivers stop resuming once appends outpace a non-real-time encoder, so a pump waits for its input's
// readiness through key-value observation instead. Unchecked: the lock guards the one waiter.
final class WriterInput: @unchecked Sendable {
    let input: AVAssetWriterInput
    private let writer: AVAssetWriter
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var observation: NSKeyValueObservation?

    init(_ input: AVAssetWriterInput, writer: AVAssetWriter) {
        self.input = input
        self.writer = writer
        observation = input.observe(\.isReadyForMoreMediaData) { [weak self] input, _ in
            if input.isReadyForMoreMediaData { self?.wake() }
        }
    }

    func ready() async throws {
        while !input.isReadyForMoreMediaData {
            try Task.checkCancellation()
            if writer.status == .failed { throw writer.error ?? MediaImportError.undecodable }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.withLock { waiter = continuation }
                    // Readiness or cancellation that came before the waiter was stored would otherwise be missed.
                    if input.isReadyForMoreMediaData || Task.isCancelled { wake() }
                }
            } onCancel: {
                wake()
            }
        }
    }

    func appended(_ done: Bool) throws {
        guard done else { throw writer.error ?? MediaImportError.undecodable }
    }

    private func wake() {
        let waiting = lock.withLock {
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume()
    }
}
