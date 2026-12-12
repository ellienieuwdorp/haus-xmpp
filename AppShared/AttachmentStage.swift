import Foundation
import Synchronization

// What getting a file ready is doing, for a progress line. Checking reads the file and decides what to do. Every
// re-encode of a video (a WebM's conversion, the encode that fits the upload limit, its retry after an overshoot) is
// Converting, on one bar that never goes back. Uploading follows Send.
struct AttachmentStage: Equatable, Sendable {
    enum Kind: Int, Comparable, Sendable {
        case checking, converting, uploading
        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    var kind: Kind
    // 0...1, nil while it cannot be measured.
    var fraction: Double?
    var item: UUID?

    init(_ kind: Kind, fraction: Double? = nil, item: UUID? = nil) {
        self.kind = kind; self.fraction = fraction.map { min(1, max(0, $0.isFinite ? $0 : 0)) }; self.item = item
    }

    // Rounded down, so 100% means done.
    var percent: Int? { fraction.map { Int(($0 * 100).rounded(.down)) } }

    var title: String {
        switch kind {
        case .checking: "Checking"
        case .converting: "Converting"
        case .uploading: "Uploading"
        }
    }

    var formattedPercent: String? { percent.map { (Double($0) / 100).formatted(.percent.precision(.fractionLength(0))) } }

    var text: String { formattedPercent.map { "\(title) · \($0)" } ?? title + "…" }

    var accessibilityLabel: String { kind == .converting ? "Converting video" : title }
    var accessibilityValue: String { formattedPercent ?? "" }
}

// Hands stages to whoever shows them, from any thread. For one item a stage never goes back: not to Checking once
// Converting began, and never to a lower percent; only whole-percent steps pass. `last` serialises delivery too, so
// what is shown arrives in order.
final class AttachmentStageReporter: Sendable {
    private let deliver: @Sendable (AttachmentStage) -> Void
    private let last = Mutex<AttachmentStage?>(nil)

    init(_ deliver: @escaping @Sendable (AttachmentStage) -> Void) { self.deliver = deliver }

    func report(_ stage: AttachmentStage) {
        last.withLock { last in
            if let previous = last, previous.item == stage.item {
                guard stage.kind >= previous.kind else { return }
                if stage.kind == previous.kind {
                    guard let percent = stage.percent, percent > previous.percent ?? -1 else { return }
                }
            }
            last = stage
            deliver(stage)
        }
    }
}

// Preparation reports through task-locals, so the reporter reaches the encoder through every path that prepares a file
// without each one passing it along. `span` is the part of the Converting bar the current pass fills.
extension AttachmentStage {
    @TaskLocal static var reporter: AttachmentStageReporter?
    @TaskLocal static var item: UUID?
    @TaskLocal private static var span: ClosedRange<Double> = 0...1

    static func checking() { reporter?.report(AttachmentStage(.checking, item: item)) }

    static func converting(_ fraction: Double) {
        guard let reporter else { return }
        let span = self.span, done = min(1, max(0, fraction.isFinite ? fraction : 0))
        reporter.report(AttachmentStage(.converting, fraction: span.lowerBound + (span.upperBound - span.lowerBound) * done, item: item))
    }

    // `part` is relative to the span around it, so a WebM's encode takes its half and each attempt a share of that.
    nonisolated(nonsending) static func within<T>(_ part: ClosedRange<Double>,
                                                  _ work: nonisolated(nonsending) () async throws -> T) async rethrows -> T {
        let outer = span, width = outer.upperBound - outer.lowerBound
        return try await $span.withValue(outer.lowerBound + width * part.lowerBound...outer.lowerBound + width * part.upperBound,
                                         operation: work)
    }
}

// What a progress line shows. The first stage shows at once; a later one only once it has lasted `settle`, so a step
// that ends sooner never flashes past. Times are offsets from any fixed origin.
struct AttachmentStageDisplay {
    static let settle: Duration = .milliseconds(300)

    private(set) var shown: AttachmentStage?
    private var held: (stage: AttachmentStage, since: Duration)?

    var due: Duration? { held.map { $0.since + Self.settle } }

    mutating func receive(_ stage: AttachmentStage, at now: Duration) {
        guard let current = shown else { shown = stage; return }
        if stage.kind == current.kind, stage.item == current.item {
            if held == nil { shown = stage }
            return
        }
        if let held, held.stage.kind == stage.kind, held.stage.item == stage.item {
            self.held = (stage, held.since)
        } else {
            held = (stage, now)
        }
        promote(at: now)
    }

    mutating func promote(at now: Duration) {
        guard let held, now >= held.since + Self.settle else { return }
        shown = held.stage
        self.held = nil
    }
}

// The main actor's view of one preparation: hand `reporter` to the work and observe `shown`.
@MainActor @Observable final class AttachmentStageFeed {
    private(set) var shown: AttachmentStage?
    @ObservationIgnored let reporter: AttachmentStageReporter
    @ObservationIgnored private var display = AttachmentStageDisplay()
    @ObservationIgnored private let now: @Sendable () -> Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var consuming: Task<Void, Never>?
    @ObservationIgnored private var promoting: Task<Void, Never>?

    convenience init() { self.init(clock: ContinuousClock()) }

    init<C: Clock>(clock: C) where C.Duration == Duration {
        let origin = clock.now
        now = { origin.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
        let (stream, continuation) = AsyncStream.makeStream(of: AttachmentStage.self)
        reporter = AttachmentStageReporter { continuation.yield($0) }
        consuming = Task { [weak self] in
            for await stage in stream { self?.receive(stage) }
        }
    }

    func stop() {
        consuming?.cancel()
        promoting?.cancel()
    }

    isolated deinit {
        consuming?.cancel()
        promoting?.cancel()
    }

    private func receive(_ stage: AttachmentStage) {
        display.receive(stage, at: now())
        update()
    }

    private func update() {
        if shown != display.shown { shown = display.shown }
        guard let due = display.due, promoting == nil else { return }
        let wait = due - now()
        promoting = Task { [weak self, sleep] in
            guard (try? await sleep(wait)) != nil, let self else { return }
            promoting = nil
            display.promote(at: now())
            update()
        }
    }
}
