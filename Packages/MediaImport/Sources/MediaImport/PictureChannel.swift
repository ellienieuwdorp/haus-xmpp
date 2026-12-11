import Foundation

// Hands decoded pictures to the writing task, holding at most `capacity`, so decoding runs that far ahead and no
// further. `finish` after the last picture and `close` when the writing side stops each wake the other side.
// Unchecked: the lock guards every field, and continuations resume outside it.
final class PictureChannel: @unchecked Sendable {
    private let capacity: Int
    private let lock = NSLock()
    private var pictures: [DecodedVideoFrame] = []
    private var isFinished = false
    private var isClosed = false
    private var receiver: CheckedContinuation<DecodedVideoFrame?, Never>?
    private var sender: (picture: DecodedVideoFrame, continuation: CheckedContinuation<Bool, Never>)?

    init(capacity: Int) { self.capacity = max(capacity, 1) }

    // Waits while the channel is full. False once the writing side has closed it; the picture is then dropped.
    func send(_ picture: DecodedVideoFrame) async -> Bool {
        enum Step { case closed, handed(CheckedContinuation<DecodedVideoFrame?, Never>), queued, waiting }
        return await withCheckedContinuation { continuation in
            let step: Step = lock.withLock {
                if isClosed { return .closed }
                if let receiver {
                    self.receiver = nil
                    return .handed(receiver)
                }
                if pictures.count < capacity {
                    pictures.append(picture)
                    return .queued
                }
                sender = (picture, continuation)
                return .waiting
            }
            switch step {
            case .closed: continuation.resume(returning: false)
            case .handed(let receiver):
                receiver.resume(returning: picture)
                continuation.resume(returning: true)
            case .queued: continuation.resume(returning: true)
            case .waiting: break
            }
        }
    }

    // The next picture in order; nil once the channel is finished and empty, or closed.
    func next() async -> DecodedVideoFrame? {
        await withCheckedContinuation { continuation in
            let taken: (picture: DecodedVideoFrame?, sender: CheckedContinuation<Bool, Never>?)? = lock.withLock {
                guard pictures.isEmpty else {
                    let first = pictures.removeFirst()
                    // A waiting sender's picture takes the freed place.
                    let waiting = sender
                    if let waiting { pictures.append(waiting.picture) }
                    sender = nil
                    return (first, waiting?.continuation)
                }
                if isFinished || isClosed { return (nil, nil) }
                receiver = continuation
                return nil
            }
            guard let taken else { return }
            taken.sender?.resume(returning: true)
            continuation.resume(returning: taken.picture)
        }
    }

    // After the last picture: the receiver gets what is queued, then nil.
    func finish() {
        let waiting = lock.withLock {
            isFinished = true
            defer { receiver = nil }
            return pictures.isEmpty ? receiver : nil
        }
        waiting?.resume(returning: nil)
    }

    // The writing side stops: queued pictures go, and a waiting sender learns its picture was not taken.
    func close() {
        let (waitingSender, waitingReceiver) = lock.withLock {
            isClosed = true
            pictures.removeAll()
            defer { sender = nil; receiver = nil }
            return (sender?.continuation, receiver)
        }
        waitingSender?.resume(returning: false)
        waitingReceiver?.resume(returning: nil)
    }
}
