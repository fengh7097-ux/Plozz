#if canImport(Darwin)
import CoreModels
import Foundation
import XCTest
@testable import CoreNetworking
@testable import TestSupportNetworking

final class HTTPRangeThroughputProbeTests: XCTestCase {
    func testReadsTheSameVerifiedRangesWithAndWithoutStaging() async throws {
        let source = try XCTUnwrap(URL(string: "https://range.invalid/video?ticket=private"))
        let sampleStarts = [12, 16, 20, 24, 28, 32]
        queue(source, from: 0, through: 0)
        for _ in 0..<2 {
            for start in sampleStarts { queue(source, from: start, through: start + 3) }
        }
        let result = try await HTTPRangeThroughputProbe.compare(
            .init(url: source), configuration: configuration(),
            rangeBytes: 4, rangeCount: 6, preferredOffset: 12
        )

        XCTAssertEqual(result.offset, 12)
        XCTAssertEqual(result.receiveOnly.bytes, 24)
        XCTAssertEqual(result.receiveAndWrite.bytes, 24)
        XCTAssertEqual(result.receiveOnly.completedRanges, 6)
        XCTAssertEqual(result.receiveAndWrite.completedRanges, 6)
        let requests = StubURLProtocol.requests(for: source)
        let actual = requests.compactMap { $0.value(forHTTPHeaderField: "Range") }.sorted()
        let expected = (["bytes=0-0"] + (sampleStarts + sampleStarts).map { "bytes=\($0)-\($0 + 3)" }).sorted()
        XCTAssertEqual(actual, expected)
        XCTAssertTrue(requests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "If-Match") == "\"v1\"" })
        XCTAssertFalse(result.report.contains("ticket") || result.report.contains("private"))
    }

    func testStopsWhenTheFileVersionChangesDuringTheComparison() async throws {
        let source = try XCTUnwrap(URL(string: "https://range.invalid/changed"))
        queue(source, from: 0, through: 0)
        for start in [12, 16, 20, 24] { queue(source, from: start, through: start + 3, tag: "\"v2\"") }
        do {
            _ = try await HTTPRangeThroughputProbe.compare(
                .init(url: source), configuration: configuration(),
                rangeBytes: 4, rangeCount: 6, preferredOffset: 12
            )
            XCTFail("A changed ETag was accepted")
        } catch let error as HTTPRangeThroughputProbe.Failure {
            XCTAssertEqual(error, .invalidRange)
        }
        XCTAssertLessThanOrEqual(StubURLProtocol.requests(for: source).count, 5)
    }

    func testStopsIfAnOriginRejectsRangesInsteadOfReceivingAFullFile() async throws {
        let source = try XCTUnwrap(URL(string: "https://range.invalid/full"))
        StubURLProtocol.queue(StubResponse(statusCode: 200), for: source)
        do {
            _ = try await HTTPRangeThroughputProbe.compare(
                .init(url: source), configuration: configuration(),
                rangeBytes: 4, rangeCount: 6, preferredOffset: 12
            )
            XCTFail("An origin that ignored the Range header was accepted")
        } catch let error as HTTPRangeThroughputProbe.Failure {
            XCTAssertEqual(error, .httpStatus(200))
        }
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    private func queue(_ source: URL, from lower: Int, through upper: Int, tag: String = "\"v1\"") {
        let length = upper - lower + 1
        StubURLProtocol.queue(StubResponse(
            statusCode: 206,
            headers: ["Content-Range": "bytes \(lower)-\(upper)/64", "Content-Length": String(length), "ETag": tag],
            body: Data(repeating: 0x41, count: length),
            matchesRequest: { $0.value(forHTTPHeaderField: "Range") == "bytes=\(lower)-\(upper)" }
        ), for: source)
    }
}
#endif
