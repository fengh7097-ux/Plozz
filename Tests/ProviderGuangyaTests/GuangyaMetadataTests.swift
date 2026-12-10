import CoreModels
import Foundation
import XCTest
@testable import ProviderGuangya

final class GuangyaMetadataTests: XCTestCase {
    func testUnverifiedMetadataPreservesPlayableIdentityDuringPartialMigration() {
        let item = MediaItem(
            id: "f:Season/episode.mkv", title: "S1·E01", kind: .episode,
            overview: "Unverified synopsis", seasonNumber: 1, episodeNumber: 1,
            posterURL: URL(string: "https://example.test/old-poster.jpg"),
            providerIDs: ["SeriesTmdb": "123"], sourceAccountID: "account-a"
        )
        let projected = GuangyaMetadataPresentation.withholdingUnverifiedDetails(item)
        XCTAssertEqual(projected.id, item.id)
        XCTAssertEqual(projected.sourceAccountID, item.sourceAccountID)
        XCTAssertTrue(projected.locallyValidatedPlayableSource)
        XCTAssertFalse(projected.allowsTitleBasedMetadataMatching)
        XCTAssertTrue(projected.providerIDs.isEmpty)
        XCTAssertNil(projected.posterURL)
        XCTAssertNil(projected.overview)
    }

    func testManualMatchesSurviveNewStoreAndAreScopedToCatalogItem() throws {
        let suite = "GuangyaMetadataTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = MediaItem(id: "series:show", title: "Folder", kind: .series, providerIDs: ["Tmdb": "999"])
        let match = MediaItem(id: "tmdb:series:42", title: "Correct show", kind: .series, providerIDs: ["Tmdb": "42"])
        try GuangyaManualMetadataStore(defaults: defaults).save(match, catalogKey: "source-a", itemID: old.id)

        let reopened = GuangyaManualMetadataStore(defaults: defaults)
        let stored = try XCTUnwrap(reopened.match(catalogKey: "source-a", itemID: old.id))
        let corrected = GuangyaMetadataPresentation.applying(stored, to: old)
        XCTAssertEqual(corrected.id, old.id)
        XCTAssertEqual(corrected.title, "Correct show")
        XCTAssertEqual(corrected.providerID(.tmdb), "42")
        XCTAssertEqual(reopened.itemIDs(matching: LibrarySearchQuery("Correct show"), catalogKey: "source-a"), [old.id])
        XCTAssertTrue(reopened.itemIDs(matching: LibrarySearchQuery("Correct show"), catalogKey: "source-b").isEmpty)
        XCTAssertNil(reopened.match(catalogKey: "source-b", itemID: old.id))
        XCTAssertNil(reopened.match(catalogKey: "source-a", itemID: "series:other"))
    }

    func testCloudSeasonLabelsUseChineseNumbersAndZeroAsSpecials() {
        XCTAssertEqual(GuangyaMetadataPresentation.seasonTitle(0, language: "zh-Hans"), "特别篇")
        XCTAssertEqual(GuangyaMetadataPresentation.seasonTitle(1, language: "zh-Hans"), "第一季")
        XCTAssertEqual(GuangyaMetadataPresentation.seasonTitle(2, language: "zh-Hans"), "第二季")
        XCTAssertEqual(GuangyaMetadataPresentation.seasonTitle(3, language: "zh-Hans"), "第三季")
    }

    func testSameEpisodeFilesBecomeVersionsWithoutReplacingFileIDs() {
        let rows = [
            MediaItem(id: "f:one.mkv", title: "First", kind: .episode, seasonNumber: 0, episodeNumber: 1),
            MediaItem(id: "f:two.mkv", title: "First", kind: .episode, seasonNumber: 0, episodeNumber: 1),
            MediaItem(id: "f:next.mkv", title: "Next", kind: .episode, seasonNumber: 0, episodeNumber: 2),
        ]
        let cards = GuangyaMetadataPresentation.episodeCards(rows)
        XCTAssertEqual(cards.map(\.id), ["f:one.mkv", "f:next.mkv"])
        XCTAssertEqual(cards.first?.versions.map(\.playbackMediaSourceID), ["one.mkv", "two.mkv"])
        XCTAssertEqual(cards.first?.versions.filter(\.isDefault).map(\.id), ["one.mkv"])
    }
}
