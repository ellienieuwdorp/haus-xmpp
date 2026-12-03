import Foundation
import OMEMO
import XMPPProtocol

public struct CatchUpProgress: Equatable, Sendable {
    public var archive: String?
    public var pages: Int
    public var messages: Int

    public init(archive: String?, pages: Int, messages: Int) {
        self.archive = archive; self.pages = pages; self.messages = messages
    }
}

/// The steps between a bound stream and a settled one. Upload discovery runs alongside and is joined last, so a slow
/// upload component never delays `.ready` or the walk. `.ready` follows `initialize`, so an identity mismatch fails
/// closed first. Every child is structured: joining the task running `run` joins every crypto operation it started.
public struct ConnectionSetup: Sendable {
    public struct Operations: Sendable {
        public var features: @Sendable () async throws -> Set<String>
        public var enableCarbons: @Sendable () async throws -> Void
        public var discoverUploads: @Sendable () async -> Void
        /// Throws `CancellationError` when the stream is gone, which ends setup without a report.
        public var initializeEncryption: @Sendable () async throws -> Void
        public var rejoinGroups: @Sendable () async throws -> Void
        public var catchUp: @Sendable (_ progress: @escaping @Sendable (CatchUpProgress) async -> Void) async throws -> Void
        public var retryPending: @Sendable () async -> Void
        /// The own archive again on a settled connection, without progress. False when the pass could not run or finish.
        public var catchUpAgain: @Sendable () async throws -> Bool
        /// Waits before retry `attempt`, counted from zero.
        public var pause: @Sendable (_ attempt: Int) async throws -> Void

        public init(features: @escaping @Sendable () async throws -> Set<String>,
                    enableCarbons: @escaping @Sendable () async throws -> Void,
                    discoverUploads: @escaping @Sendable () async -> Void,
                    initializeEncryption: @escaping @Sendable () async throws -> Void,
                    rejoinGroups: @escaping @Sendable () async throws -> Void,
                    catchUp: @escaping @Sendable (_ progress: @escaping @Sendable (CatchUpProgress) async -> Void) async throws -> Void,
                    retryPending: @escaping @Sendable () async -> Void,
                    catchUpAgain: @escaping @Sendable () async throws -> Bool,
                    pause: @escaping @Sendable (_ attempt: Int) async throws -> Void) {
            self.features = features; self.enableCarbons = enableCarbons; self.discoverUploads = discoverUploads
            self.initializeEncryption = initializeEncryption; self.rejoinGroups = rejoinGroups; self.catchUp = catchUp
            self.retryPending = retryPending; self.catchUpAgain = catchUpAgain; self.pause = pause
        }
    }

    public enum Event: Equatable, Sendable {
        case step(String)
        case ready
        case catchingUp(CatchUpProgress?)
        case degraded(step: String, detail: String)
        case failed(step: String, detail: String)
        case settled
    }

    public struct Memory: Equatable, Sendable {
        public var features: Set<String>?
        public var featuresFresh = false
        // XEP-0280 state belongs to the server session, so it survives a resume; a stream another process bound has a
        // different ID.
        public var carbonsOnStream = false
        public var uploadsFresh = false

        public init(features: Set<String>? = nil, featuresFresh: Bool = false, carbonsOnStream: Bool = false, uploadsFresh: Bool = false) {
            self.features = features; self.featuresFresh = featuresFresh; self.carbonsOnStream = carbonsOnStream
            self.uploadsFresh = uploadsFresh
        }
    }

    public typealias Sink = @MainActor @Sendable (Event) async -> Void

    public static let carbonsFeature = "urn:xmpp:carbons:2"
    public static let archiveFeature = "urn:xmpp:mam:2"
    public static let featuresStep = "server features"
    public static let carbonsStep = "carbons"
    public static let keysStep = "publishing this phone’s keys"
    public static let rejoinStep = "rejoining groups"
    public static let archiveStep = "archive catch-up"

    /// 5 s, doubling to five minutes.
    public static func retryDelay(attempt: Int) -> Duration { .seconds(min(300, 5 << min(attempt, 6))) }

    // A refused archive query ends only that archive, and carbons stay off rather than fail.
    static let assumedFeatures: Set<String> = [archiveFeature]

    /// Prosody advertises XEP-0280 only on the domain and XEP-0313 on the bare JID, so both are asked. Only the
    /// account query decides; a refused domain query degrades to no carbons, and such a partial answer is not
    /// remembered.
    public static func discoverFeatures(server: @escaping @Sendable () async throws -> Set<String>,
                                        account: @escaping @Sendable () async throws -> Set<String>) async throws -> (features: Set<String>, complete: Bool) {
        async let domain: Set<String>? = {
            do { return try await server() } catch { return nil }
        }()
        async let own = account()
        let found = try await own
        guard let shared = await domain else { return (found, false) }
        return (found.union(shared), true)
    }

    let identityExists: Bool
    public var resumed = false
    public var memory = Memory()
    // XEP-0386: the Bind 2 request already enabled carbons on this stream.
    public var carbonsInline = false

    public init(identityExists: Bool, resumed: Bool = false, memory: Memory = Memory(), carbonsInline: Bool = false) {
        self.identityExists = identityExists; self.resumed = resumed; self.memory = memory; self.carbonsInline = carbonsInline
    }

    // Identity publication, rejoins and the walk always run: the identity check is the fail-closed guard against
    // another device using our device ID, and the walk catches what a resumed extension run acked without storing.
    public var skipsFeatures: Bool { resumed && memory.featuresFresh && memory.features != nil }
    public var skipsCarbons: Bool { carbonsInline || resumed && memory.carbonsOnStream }
    public var skipsUploads: Bool { resumed && memory.uploadsFresh }

    private struct StepFailure: Error {
        let step: String
        let error: any Error
    }

    /// Emits at most one `.failed` and nothing after it. Returns once nothing is left to retry, so a connection without
    /// published keys or carbons keeps it running. The cancellation check runs on the main actor right before the owner
    /// applies an event, so a teardown that cancels setup there always wins over an event in flight.
    public func run(operations: Operations, sink deliver: @escaping Sink) async {
        let sink: Sink = { event in
            guard !Task.isCancelled else { return }
            await deliver(event)
        }
        // Off the critical path and joined last. Leaving early cancels and joins it with the rest of this scope.
        let discoversUploads = !skipsUploads
        async let uploads: Void = { if discoversUploads { await operations.discoverUploads() } }()
        do {
            try await steps(operations, sink: sink)
        } catch {
            if let failure = error as? StepFailure { await publishFailure(failure, sink: sink) }
            return
        }
        await uploads
    }

    private struct Server: Sendable {
        var features: Set<String>
        // Listed, and not enabled: other clients' sent messages are only in the archive.
        var carbonsRefused = false
        var archives: Bool { features.contains(ConnectionSetup.archiveFeature) }
    }

    // Features and carbons in one round trip. Carbons are asked for beside discovery unless the features in hand rule
    // them out. nil: cancelled.
    private func negotiate(_ operations: Operations, sink: @escaping Sink) async -> Server? {
        await sink(.step(Self.featuresStep))
        let known = skipsFeatures ? memory.features : nil
        let enables = !skipsCarbons && (known ?? memory.features)?.contains(Self.carbonsFeature) != false
        async let carbons: (any Error)? = {
            guard enables else { return nil }
            do { try await operations.enableCarbons() } catch { return error }
            return nil
        }()
        let features: Set<String>
        if let known {
            features = known
        } else {
            do { features = try await operations.features() } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return nil }
                await sink(.degraded(step: Self.featuresStep, detail: Self.detail(error)))
                features = memory.features ?? Self.assumedFeatures
            }
        }
        let refusal = await carbons
        guard features.contains(Self.carbonsFeature), !skipsCarbons else { return Server(features: features) }
        guard !Task.isCancelled else { return nil }
        await sink(.step(Self.carbonsStep))
        // Listed but never asked: the features in hand said otherwise.
        let failure: (any Error)?
        if enables { failure = refusal } else {
            do { try await operations.enableCarbons(); failure = nil } catch { failure = error }
        }
        guard !Task.isCancelled else { return nil }
        if let failure { await sink(.degraded(step: Self.carbonsStep, detail: Self.detail(failure))) }
        return Server(features: features, carbonsRefused: failure != nil)
    }

    // Hands what negotiation found to the identity step, which starts beside it. nil: setup ended there.
    private actor Negotiated {
        private var server: Server??
        private var waiting: [CheckedContinuation<Server?, Never>] = []

        func finish(_ result: Server?) {
            server = .some(result)
            waiting.forEach { $0.resume(returning: result) }
            waiting = []
        }

        func result() async -> Server? {
            if let server { return server }
            return await withCheckedContinuation { waiting.append($0) }
        }
    }

    private enum StepEnd: Sendable {
        case done
        // Ends setup once the walk has ended.
        case held(StepFailure)
        case keysUnpublished
        case retried
    }

    // A thrown failure ends setup at once; a held one waits for the walk. Negotiation always finishes `negotiated`
    // before it returns or throws, so the identity step never waits past it.
    private func steps(_ operations: Operations, sink: @escaping Sink) async throws {
        let setup = self, negotiated = Negotiated()
        try await withThrowingTaskGroup(of: StepEnd.self) { group in
            group.addTask { try await setup.identityThenRooms(operations, negotiated: negotiated, sink: sink) }
            group.addTask {
                let server = await setup.negotiate(operations, sink: sink)
                if server != nil, setup.identityExists { await sink(.step(Self.keysStep)) }
                await negotiated.finish(server)
                guard let server else { throw CancellationError() }
                if server.archives { try await Self.walk(operations, sink: sink) }
                return .done
            }
            // An error leaving this scope cancels and joins the other children first.
            var running = 2, held: StepFailure?
            while running > 0, let end = try await group.next() {
                switch end {
                case .retried: continue
                case .done: break
                case .held(let failure): held = failure
                case .keysUnpublished: group.addTask { try await Self.retryKeys(operations, sink: sink); return .retried }
                }
                running -= 1
            }
            try Task.checkCancellation()
            guard let server = await negotiated.result() else { throw CancellationError() }
            if server.archives { await sink(.catchingUp(nil)) }
            if let held { throw held }
            // After the walk, so archived timestamps have already corrected retained rows.
            await operations.retryPending()
            try Task.checkCancellation()
            await sink(.settled)
            if server.carbonsRefused {
                group.addTask { try await Self.retryCarbons(operations, archives: server.archives); return .retried }
            }
            for try await _ in group { /* An identity mismatch or a failed walk in a retry throws here. */ }
        }
    }

    // The identity check goes out beside negotiation; its outcome counts only once negotiation ended, as if it had
    // started then. Rooms are joined without published keys too: they carry what arrives.
    private func identityThenRooms(_ operations: Operations, negotiated: Negotiated, sink: @escaping Sink) async throws -> StepEnd {
        var identity: (any Error)?
        if identityExists {
            do { try await operations.initializeEncryption() } catch { identity = error }
        }
        guard await negotiated.result() != nil else { return .done }
        try Task.checkCancellation()
        try await Self.publish(identity, sink: sink)
        do {
            try await operations.rejoinGroups()
        } catch {
            let failure = StepFailure(step: Self.rejoinStep, error: error)
            if error is OMEMOError { throw failure }
            return .held(failure)
        }
        return identity == nil ? .done : .keysUnpublished
    }

    // Encryption state that does not match the server fails closed at once, walk included. Anything else (a timeout, a
    // refused publish) only keeps `.ready`, and with it every send, back until a later check passes.
    private static func publish(_ identity: (any Error)?, sink: Sink) async throws {
        guard let identity else { await sink(.ready); return }
        if identity is OMEMOError { throw StepFailure(step: keysStep, error: identity) }
        if identity is CancellationError { throw identity }
        await sink(.degraded(step: keysStep, detail: detail(identity)))
    }

    private static func retryKeys(_ operations: Operations, sink: @escaping Sink) async throws {
        for attempt in 0... {
            try await operations.pause(attempt)
            var identity: (any Error)?
            do { try await operations.initializeEncryption() } catch { identity = error }
            try Task.checkCancellation()
            try await publish(identity, sink: sink)
            if identity == nil { return }
        }
    }

    // Every round also reads the archive: without carbons it alone holds what other clients sent, and a late enable
    // brings nothing sent before it.
    private static func retryCarbons(_ operations: Operations, archives: Bool) async throws {
        var enabled = false
        for attempt in 0... {
            try await operations.pause(attempt)
            if !enabled {
                do { try await operations.enableCarbons(); enabled = true } catch { try Task.checkCancellation() }
            }
            var caughtUp = true
            if archives {
                do { caughtUp = try await operations.catchUpAgain() } catch { throw StepFailure(step: archiveStep, error: error) }
            }
            if enabled, caughtUp { return }
        }
    }

    private static func walk(_ operations: Operations, sink: @escaping Sink) async throws {
        do {
            try Task.checkCancellation()
            await sink(.catchingUp(CatchUpProgress(archive: nil, pages: 0, messages: 0)))
            try await operations.catchUp { await sink(.catchingUp($0)) }
        } catch {
            throw StepFailure(step: archiveStep, error: error)
        }
    }

    private func publishFailure(_ failure: StepFailure, sink: Sink) async {
        // The connection is being torn down; its owner drops stale state through its own fences.
        guard !Task.isCancelled, !(failure.error is CancellationError) else { return }
        await sink(.failed(step: failure.step, detail: Self.detail(failure.error)))
    }

    public static func detail(_ error: any Error) -> String {
        if case .stanza(let condition)? = error as? XMPPIQError { return condition }
        return (error as? OMEMOError)?.errorDescription ?? String(String(describing: error).prefix(120))
    }
}
