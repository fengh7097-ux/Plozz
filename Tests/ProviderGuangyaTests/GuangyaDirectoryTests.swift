import XCTest
@testable import ProviderGuangya

final class GuangyaDirectoryTests: XCTestCase {
    func testDirectoryConsumesLaterPagesAndRetainsFileIdentity() async throws {
        let directory = GuangyaIndexDirectory(rootID: "mount") { parent, page in
            XCTAssertEqual(parent, "mount")
            switch page {
            case 0:
                return DrivePage(files: [.init(id: "first", name: "First.mkv", size: 10, isDirectory: false)], hasMore: true)
            case 1:
                return DrivePage(files: [.init(id: "second", name: "Second.mkv", size: 20, isDirectory: false)], hasMore: false)
            default:
                XCTFail("Unexpected page")
                return DrivePage(files: [], hasMore: false)
            }
        }
        let entries = try await directory.list("")
        XCTAssertEqual(entries.map(\.relativePath), ["First.mkv", "Second.mkv"])
        XCTAssertEqual(entries.map(\.stableFileID), ["first", "second"])
    }

    func testResumedWalkRejectsVanishedDirectory() async {
        let directory = GuangyaIndexDirectory(rootID: "mount") { parent, page in
            switch (parent, page) {
            case ("mount", 0):
                return DrivePage(files: [], hasMore: false)
            default:
                XCTFail("Unexpected directory")
                return DrivePage(files: [], hasMore: false)
            }
        }
        do {
            _ = try await directory.list("Season 1")
            XCTFail("A vanished checkpoint directory must fail rather than be considered empty")
        } catch {}
    }

    func testDirectoryRejectsFileIDThatWouldChangeInTheIndex() async {
        let directory = GuangyaIndexDirectory(rootID: "mount") { _, _ in
            DrivePage(files: [.init(id: " opaque ID ", name: "Film.mkv", size: 10, isDirectory: false)], hasMore: false)
        }
        do {
            _ = try await directory.list("")
            XCTFail("Trimming an opaque cloud file ID would change the playback resource")
        } catch {}
    }

    func testDirectoryRejectsRepeatedPageInsteadOfReturningPartialInventory() async {
        let directory = GuangyaIndexDirectory(rootID: "mount") { _, _ in
            DrivePage(files: [.init(id: "same", name: "Film.mkv", size: 10, isDirectory: false)], hasMore: true)
        }
        do {
            _ = try await directory.list("")
            XCTFail("Repeated page must fail the directory read")
        } catch {}
    }
}
