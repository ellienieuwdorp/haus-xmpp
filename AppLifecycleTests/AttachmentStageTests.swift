import Foundation
import MessagingCore
import Synchronization
import XCTest
@testable import HausXMPP

// What a preparing file reports: Checking, then one Converting bar across every re-encode that never goes back.
final class AttachmentStageTests: XCTestCase {
    func testAWebMIsCheckedThenConvertedOnOneBarAcrossBothPasses() async throws {
        let source = try MediaSourceStore.shared.keep(copyOf: try fixture("vp8-opus", "webm"), kind: .file, name: "clip.webm")
        defer { source.discard() }
        let reports = Reports()
        _ = try await AttachmentStage.$reporter.withValue(reports.reporter) {
            try await AttachmentPreparer.prepare(source, edit: nil, limit: 100 << 20)
        }
        let stages = reports.stages
        XCTAssertEqual(stages.first?.kind, .checking)
        XCTAssertEqual(Set(stages.dropFirst().map(\.kind)), [.converting], "every re-encode is Converting")
        let bar = stages.compactMap(\.fraction)
        XCTAssertEqual(bar, bar.sorted(), "the bar never goes back")
        XCTAssertTrue(bar.contains { $0 < 0.5 } && bar.contains { $0 > 0.5 }, "the conversion and the encode each fill part of it")
        XCTAssertEqual(bar.last, 1)
    }

    func testAnMP4IsCheckedThenConverted() async throws {
        let webm = try MediaSourceStore.shared.keep(copyOf: try fixture("vp8-opus", "webm"), kind: .file, name: "clip.webm")
        let mp4 = try await AttachmentPreparer.prepare(webm, edit: nil, limit: 100 << 20)
        webm.discard()
        let source = try MediaSourceStore.shared.keep(mp4.data, kind: .video, name: "clip", fileExtension: "mp4")
        defer { source.discard() }
        let reports = Reports()
        _ = try await AttachmentStage.$reporter.withValue(reports.reporter) {
            try await AttachmentPreparer.prepare(source, edit: nil, limit: 100 << 20)
        }
        let stages = reports.stages
        XCTAssertEqual(stages.map(\.kind).first, .checking)
        let bar = stages.compactMap(\.fraction)
        XCTAssertFalse(bar.isEmpty)
        XCTAssertEqual(bar, bar.sorted())
        XCTAssertLessThanOrEqual(bar.dropLast().max() ?? 1, AttachmentPreparer.firstAttemptShare, "a first attempt leaves room for a retry")
        XCTAssertEqual(bar.last, 1, "a first attempt that fits fills the bar")
    }

    // As `prepareVideo` nests them: a WebM's encode in the second half, and a retry after an overshoot after the first try.
    func testARetryAfterAnOvershootContinuesTheBar() async {
        let reports = Reports()
        await AttachmentStage.$reporter.withValue(reports.reporter) {
            await AttachmentStage.within(0.5...1) {
                for attempt in [0...AttachmentPreparer.firstAttemptShare, AttachmentPreparer.firstAttemptShare...1] {
                    await AttachmentStage.within(attempt) {
                        for step in stride(from: 0.0, through: 1, by: 0.25) { AttachmentStage.converting(step) }
                    }
                }
            }
        }
        let bar = reports.stages.compactMap(\.fraction)
        XCTAssertEqual(bar, bar.sorted(), "the retry starts where the first try's share ends")
        XCTAssertEqual(bar.first ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(bar.last ?? 0, 1, accuracy: 0.001)
        XCTAssertTrue(bar.contains { $0 > 0.9 && $0 < 1 }, "the retry fills what the first try left")
    }

    func testAStageNeverGoesBackForItsItemAndPassesOnlyWholePercents() {
        let reports = Reports()
        let first = UUID(), second = UUID()
        for stage in [AttachmentStage(.converting, fraction: 0.42, item: first), AttachmentStage(.converting, fraction: 0.425, item: first),
                      AttachmentStage(.converting, fraction: 0.30, item: first), AttachmentStage(.checking, item: first),
                      AttachmentStage(.checking, item: second), AttachmentStage(.converting, fraction: 0.1, item: second)] {
            reports.reporter.report(stage)
        }
        XCTAssertEqual(reports.stages.map(\.text), ["Converting · 42%", "Checking…", "Converting · 10%"])
    }

    func testOnlyAStageThatLastsShows() {
        var display = AttachmentStageDisplay()
        display.receive(AttachmentStage(.checking), at: .zero)
        XCTAssertEqual(display.shown?.kind, .checking, "the first stage shows at once")
        display.receive(AttachmentStage(.converting, fraction: 0.01), at: .milliseconds(100))
        display.receive(AttachmentStage(.converting, fraction: 0.2), at: .milliseconds(250))
        XCTAssertEqual(display.shown?.kind, .checking)
        XCTAssertEqual(display.due, .milliseconds(400))
        display.promote(at: .milliseconds(400))
        XCTAssertEqual(display.shown, AttachmentStage(.converting, fraction: 0.2), "the latest of it, once it lasted")

        var quick = AttachmentStageDisplay()
        quick.receive(AttachmentStage(.checking), at: .zero)
        quick.receive(AttachmentStage(.converting, fraction: 0.5), at: .milliseconds(10))
        quick.promote(at: .milliseconds(200))
        XCTAssertEqual(quick.shown?.kind, .checking, "a stage ending sooner never flashes past")
    }

    func testVoiceOverHearsTheStageAndItsPercent() {
        let stage = AttachmentStage(.converting, fraction: 0.999)
        XCTAssertEqual([stage.accessibilityLabel, stage.accessibilityValue], ["Converting video", "99%"])
        XCTAssertEqual(AttachmentStage(.checking).accessibilityValue, "")
    }

    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext))
    }
}

private final class Reports: Sendable {
    private final class Log: Sendable { let stages = Mutex<[AttachmentStage]>([]) }
    private let log: Log
    let reporter: AttachmentStageReporter
    var stages: [AttachmentStage] { log.stages.withLock { $0 } }

    init() {
        let log = Log()
        self.log = log
        reporter = AttachmentStageReporter { stage in log.stages.withLock { $0.append(stage) } }
    }
}
