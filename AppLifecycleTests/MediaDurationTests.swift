import XCTest
@testable import HausXMPP

final class MediaDurationTests: XCTestCase {
    func testLengthsReadAsPlayersShowThem() {
        XCTAssertEqual(MediaDuration.label(0), "0:00")
        XCTAssertEqual(MediaDuration.label(7.6), "0:08")
        XCTAssertEqual(MediaDuration.label(62), "1:02")
        XCTAssertEqual(MediaDuration.label(59.5), "1:00")
        XCTAssertEqual(MediaDuration.label(3_723), "1:02:03")
        XCTAssertEqual(MediaDuration.label(36_000), "10:00:00")
        XCTAssertEqual(MediaDuration.label(-3), "0:00")
        XCTAssertEqual(MediaDuration.label(.nan), "0:00")
        XCTAssertEqual(MediaDuration.label(.infinity), "0:00")
    }
}
