import Foundation
import Testing
import XMPPProtocol
@testable import MessagingCore

// When a changed network path makes the engine ask the stream for an answer, on a test clock.
@MainActor struct PathProbeTests {
    // Records each probe and leaves it unanswered until the engine cancels it.
    private actor Probe {
        private(set) var started = 0
        private(set) var cancelled = 0
        func run() async -> Bool {
            started += 1
            await untilCancelled()
            cancelled += 1
            return false
        }
    }

    private func engine(_ clock: TestClock, _ probe: Probe) throws -> SessionEngine {
        let suite = "PathProbeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let engine = SessionEngine(profiles: ServerProfileMemory(defaults: defaults))
        engine.clock = EngineClock(clock)
        engine.probeStream = { _ in await probe.run() }
        engine.attach(XMPPClient())
        engine.streamOnline = true
        engine.hasTransportOwnership = true
        return engine
    }

    @Test func aBurstSendsOneProbeAndALaterChangeStartsItOver() async throws {
        let clock = TestClock(), probe = Probe()
        let engine = try engine(clock, probe)
        for _ in 0..<5 { engine.networkPathChanged(usable: true) }
        try await clock.sleeper(until: .seconds(1))
        clock.advance(by: .seconds(1))
        try await eventually("the probe") { await probe.started == 1 }
        engine.networkPathChanged(usable: false)
        try await eventually("the end of a probe nothing can answer") { await probe.cancelled == 1 }
        #expect(engine.pathProbe == nil)
        engine.networkPathChanged(usable: true)
        try await clock.sleeper(until: .seconds(2))
        clock.advance(by: .seconds(1))
        try await eventually("the next probe") { await probe.started == 2 }
        engine.resetConnection()
    }

    // An account switch begins with the reset.
    @Test func aResetEndsARunningProbe() async throws {
        let clock = TestClock(), probe = Probe()
        let engine = try engine(clock, probe)
        engine.networkPathChanged(usable: true)
        try await clock.sleeper(until: .seconds(1))
        clock.advance(by: .seconds(1))
        try await eventually("the probe") { await probe.started == 1 }
        engine.resetConnection()
        try await eventually("its end") { await probe.cancelled == 1 }
        engine.networkPathChanged(usable: true)
        #expect(engine.pathProbe == nil, "no stream to ask")
    }

    // Nothing reconnects in a grace, so a stream ended there would take the unsent messages with it.
    @Test func aGraceIsNotProbedAndAStreamKeptThroughItIs() async throws {
        let clock = TestClock(), probe = Probe()
        let engine = try engine(clock, probe)
        engine.networkPathChanged(usable: true)
        try await clock.sleeper(until: .seconds(1))
        clock.advance(by: .seconds(1))
        try await eventually("the probe") { await probe.started == 1 }
        engine.backgroundRequested(grace: true)
        try await eventually("its end") { await probe.cancelled == 1 }
        engine.networkPathChanged(usable: true)
        #expect(engine.pathProbe == nil)
        engine.foregroundRequested()
        #expect(engine.resumeForeground())
        try await clock.sleeper(until: .seconds(2))
        clock.advance(by: .seconds(1))
        try await eventually("the kept stream's probe") { await probe.started == 2 }
        engine.resetConnection()
    }
}
