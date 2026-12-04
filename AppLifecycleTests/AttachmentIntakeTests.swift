import MessagingCore
import XCTest
@testable import HausXMPP

@MainActor final class AttachmentQueueTests: XCTestCase {
    // A queue whose items run on gates and record each result they report.
    @MainActor private final class Run {
        let queue = AttachmentQueue()
        let gates = WorkGates()
        var finished: [String] = []

        @discardableResult func enqueue(_ name: String, id: UUID = UUID()) -> UUID {
            let gates = gates
            queue.enqueue(id, { try await gates.run(name) }, done: { [weak self] result in
                self?.finished.append((try? result.get())?.name ?? "\(name) failed")
            })
            return id
        }
    }

    func testItemsPrepareOneAtATimeInTheOrderTheyCame() async {
        let run = Run(), queue = run.queue, gates = run.gates
        run.enqueue("a"); run.enqueue("b"); run.enqueue("c")
        await gates.waitForStarted(1)
        var started = await gates.started
        XCTAssertEqual(started, ["a"])
        await gates.finish("a")
        await gates.waitForStarted(2)
        started = await gates.started
        XCTAssertEqual(started, ["a", "b"], "b starts only after a is done")
        await gates.finish("b")
        await gates.waitForStarted(3)
        await gates.finish("c")
        await queue.drained()
        started = await gates.started
        XCTAssertEqual(started, ["a", "b", "c"])
        XCTAssertEqual(run.finished, ["a", "b", "c"])
    }

    func testCancellingAnItemStopsItsWorkOrSkipsItAndTheRestStillRun() async {
        let run = Run(), queue = run.queue, gates = run.gates
        let a = run.enqueue("a"), b = run.enqueue("b")
        run.enqueue("c")
        await gates.waitForStarted(1)
        queue.cancel(b)
        queue.cancel(a)
        await gates.waitForStarted(2)
        await gates.finish("c")
        await queue.drained()
        let started = await gates.started, stopped = await gates.stopped
        XCTAssertEqual(started, ["a", "c"], "a cancelled item that had not started never starts")
        XCTAssertEqual(stopped, ["a"], "the running item's work sees the cancellation")
        XCTAssertEqual(run.finished, ["c"], "no result for a cancelled item")
    }

    func testCancellingEverythingStopsTheRunningItemAndAnyLater() async {
        let run = Run(), queue = run.queue, gates = run.gates
        run.enqueue("a"); run.enqueue("b")
        await gates.waitForStarted(1)
        queue.cancelAll()
        run.enqueue("c")
        await queue.drained()
        let started = await gates.started, stopped = await gates.stopped
        XCTAssertEqual(started, ["a"])
        XCTAssertEqual(stopped, ["a"])
        XCTAssertEqual(run.finished, [], "the stopped item's cancellation is not reported as a failure")
    }

    // An offer to shorten prepares the same tray item again under its id.
    func testACancelThatLandsAsTheWorkReturnsDropsTheResultAndTheIdCanBeQueuedAgain() async {
        let run = Run(), queue = run.queue, gates = run.gates, id = UUID()
        queue.enqueue(id, {
            await MainActor.run { queue.cancel(id) }
            return PreparedAttachment(data: Data(), name: "late", mediaType: "application/octet-stream", width: nil, height: nil)
        }, done: { _ in run.finished.append("late") })
        await queue.drained()
        XCTAssertEqual(run.finished, [])

        run.enqueue("again", id: id)
        await gates.waitForStarted(1)
        await gates.finish("again")
        await queue.drained()
        XCTAssertEqual(run.finished, ["again"])
        queue.cancel(id)
        await queue.drained()
        XCTAssertEqual(run.finished, ["again"], "a cancel after the result changes nothing")
    }
}

@MainActor final class ComposerIntakeTests: XCTestCase {
    private final class Host: ComposerIntakeHost {
        var accountID = "alice@example.org"
        var attachmentLimit = 10 << 20
    }

    private static func file(_ name: String) -> MediaApprovalItem {
        MediaApprovalItem(.prepared(PreparedAttachment(data: Data(), name: name, mediaType: "application/octet-stream", width: nil, height: nil)))
    }

    private static func item(_ load: @escaping @Sendable () async throws -> MediaSource) -> MediaApprovalItem {
        MediaApprovalItem(.picked(PickedOriginal(load)))
    }

    func testWhatWasApprovedFillsTheTrayInOrderOrNotAtAll() async {
        let host = Host(), state = ComposerState()
        let long = Self.item { throw AttachmentPreparer.Failure.tooLong(seconds: 30) }
        let unreadable = Self.item { throw AttachmentPreparer.Failure.unreadable }

        var outcome = await ComposerIntake().fill(state, with: [Self.file("a"), long], host: host)
        XCTAssertEqual(outcome, .tooLong(item: long.id, seconds: 30), "the screen offers its start")
        outcome = await ComposerIntake().fill(state, with: [Self.file("a"), unreadable], host: host)
        guard case .refused = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(state.tray.isEmpty, "nothing goes out until everything can")

        outcome = await ComposerIntake().fill(state, with: [Self.file("a"), Self.file("b")], host: host)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(state.tray.map(\.prepared.name), ["a", "b"])
    }

    func testAFileReadyAfterTheAccountChangedStaysOut() async {
        let host = Host(), state = ComposerState()
        let switching = Self.item {
            await MainActor.run { host.accountID = "bob@example.org" }
            throw AttachmentPreparer.Failure.unreadable
        }
        let outcome = await ComposerIntake().fill(state, with: [switching], host: host)
        XCTAssertEqual(outcome, .cancelled, "the new account hears nothing of it")
        XCTAssertTrue(state.tray.isEmpty)
    }

    func testCancellingStopsWhatIsStillPreparing() async {
        let host = Host(), state = ComposerState(), gates = WorkGates()
        let video = Self.item { _ = try await gates.run("video"); throw AttachmentPreparer.Failure.unreadable }
        let sending = Task { await ComposerIntake().fill(state, with: [video, Self.file("later")], host: host) }
        await gates.waitForStarted(1)
        sending.cancel()
        let outcome = await sending.value, stopped = await gates.stopped
        XCTAssertEqual(outcome, .cancelled, "a stop is not a failure")
        XCTAssertEqual(stopped, ["video"])
        XCTAssertTrue(state.tray.isEmpty)
    }
}

// Work that runs until finished or cancelled, so no test waits on real time.
private actor WorkGates {
    private(set) var started: [String] = []
    private(set) var stopped: [String] = []
    private var waiting: [String: CheckedContinuation<Void, any Error>] = [:]
    private var cancelled: Set<String> = []
    private var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    nonisolated func run(_ name: String) async throws -> PreparedAttachment {
        try await withTaskCancellationHandler {
            try await park(name)
        } onCancel: {
            Task { await self.cancel(name) }
        }
        return PreparedAttachment(data: Data(), name: name, mediaType: "application/octet-stream", width: nil, height: nil)
    }

    func finish(_ name: String) { waiting.removeValue(forKey: name)?.resume() }

    func waitForStarted(_ count: Int) async { await withCheckedContinuation { watchers.append((count, $0)); notify() } }

    private func park(_ name: String) async throws {
        started.append(name)
        notify()
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if cancelled.contains(name) { continuation.resume(throwing: CancellationError()) } else { waiting[name] = continuation }
            }
        } catch {
            stopped.append(name)
            throw error
        }
    }

    private func cancel(_ name: String) {
        cancelled.insert(name)
        waiting.removeValue(forKey: name)?.resume(throwing: CancellationError())
    }

    private func notify() {
        watchers.removeAll { watcher in
            guard started.count >= watcher.count else { return false }
            watcher.continuation.resume()
            return true
        }
    }
}
