#if canImport(AVFoundation)
import XCTest
@testable import FeaturePlayback

final class SourceDownloadRateTests: XCTestCase {
    func testUsesElapsedWallTimeAndShowsIdleAtZero() {
        var meter = SourceDownloadRate()
        XCTAssertNil(meter.sample(bytes: 200, at: 1))
        XCTAssertNil(meter.sample(bytes: 100_000, at: 1.5))
        XCTAssertEqual(meter.sample(bytes: 13_000_200, at: 2.3) ?? -1, 10_000_000, accuracy: 0.01)
        XCTAssertEqual(meter.sample(bytes: 13_000_200, at: 3.4), 0)
    }

    func testSourceResetAndSuspensionDiscardThePreviousSample() {
        var meter = SourceDownloadRate()
        XCTAssertNil(meter.sample(bytes: 100, at: 1))
        XCTAssertEqual(meter.sample(bytes: 300, at: 2), 200)
        XCTAssertNil(meter.sample(bytes: 10, at: 3))
        XCTAssertNil(meter.sample(bytes: 100, at: 50))
        XCTAssertEqual(meter.sample(bytes: 200, at: 51), 100)
        XCTAssertNil(meter.sample(bytes: nil, at: 52))
    }
}
#endif
