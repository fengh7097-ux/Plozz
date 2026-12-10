import XCTest
import CoreModels
@testable import MetadataKit

/// Coverage for picking the right title out of a TMDb search.
///
/// Worth pinning because the failure is silent: TMDb ranks by popularity, so a
/// modest title returns a more famous one containing the same words, and the
/// app then shows one film under another's name with nothing marking it a guess.
final class TMDbSearchMatchTests: XCTestCase {
    private func result(_ title: String, _ year: Int?) -> TMDbMetadataProvider.SearchResult {
        TMDbMetadataProvider.SearchResult(
            id: 1,
            poster_path: nil,
            title: title,
            name: nil,
            release_date: year.map { "\($0)-01-01" },
            first_air_date: nil,
            original_language: "en"
        )
    }

    private func query(_ title: String, year: Int?) -> MetadataQuery {
        MetadataQuery(
            contentType: .movie,
            kind: .movie,
            title: title,
            alternateTitle: nil,
            year: year,
            seasonNumber: nil,
            episodeNumber: nil,
            animeIDs: AnimeIDs(),
            providerIDs: [:]
        )
    }

    /// The case that shipped wrong: Emma Watson's The Circle opened Kingsman.
    func testExactTitleBeatsMorePopularSubstringMatch() {
        let results = [result("Kingsman: The Golden Circle", 2017), result("The Circle", 2017)]
        let best = TMDbMetadataProvider.bestMatch(
            for: query("The Circle", year: 2017), among: results
        )
        XCTAssertEqual(best?.displayTitle, "The Circle")
    }

    /// Two films of the same name: the year decides.
    func testYearDisambiguatesIdenticalTitles() {
        let results = [result("The Circle", 1939), result("The Circle", 2017)]
        let best = TMDbMetadataProvider.bestMatch(
            for: query("The Circle", year: 2017), among: results
        )
        XCTAssertEqual(best?.year, 2017)
    }

    /// No exact match is not a reason to return nothing — a server spelling a
    /// title differently is still usually asking for the popular one.
    func testFallsBackToProviderOrderWhenNothingMatchesExactly() {
        let results = [result("Kingsman: The Golden Circle", 2017)]
        let best = TMDbMetadataProvider.bestMatch(
            for: query("The Circle", year: 2017), among: results
        )
        XCTAssertEqual(best?.displayTitle, "Kingsman: The Golden Circle")
    }

    func testIndexedArtworkRequiresAnExactLocalizedOrOriginalTitleUnlessItHasAnID() async {
        let transport = MetadataDiscoveryHTTPClient(send: { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.path, "/3/search/tv")
            let parameters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let language = parameters?.first { $0.name == "language" }?.value
            XCTAssertEqual(parameters?.first { $0.name == "first_air_date_year" }?.value, "2017")
            XCTAssertNotEqual(parameters?.first { $0.name == "query" }?.value, "Explicit fixture")
            let recognized = language == "zh-Hans" ? "银海" : "Silver Sea"
            let json = """
                {"results":[{"id":7,"name":"The Sea","original_name":"Other","first_air_date":"2017-01-01"},
                {"id":42,"name":"\(recognized)","original_name":"Mer d’argent","first_air_date":"2017-01-01"}]}
                """
            return (Data(json.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        let provider = TMDbMetadataProvider(
            access: .directToken("test-tmdb"), detailHTTP: transport,
            imagesRequest: { url, _ in
                let id = url.deletingLastPathComponent().lastPathComponent
                return .init(backdrops: [.init(file_path: "/\(id).jpg", iso_639_1: nil, vote_average: nil)], logos: nil, posters: nil)
            }
        )
        func indexedQuery(_ title: String, ids: [String: String] = [:]) -> MetadataQuery {
            MetadataQuery(MediaItem(id: "test-show", title: title, kind: .series, providerIDs: ids))
                .forArtworkLanguage("zh-Hans").matchingLocalFiles(seriesPremiereYear: 2017)
        }
        let unrelated = await provider.backdropURLs(for: indexedQuery("Unrelated"))
        let localized = await provider.backdropURLs(for: indexedQuery("银海"))
        let original = await provider.backdropURLs(for: indexedQuery("Mer d’argent"))
        let explicit = await provider.backdropURLs(for: indexedQuery("Explicit fixture", ids: ["Tmdb": "99"]))
        XCTAssertTrue(unrelated.isEmpty)
        XCTAssertEqual(localized.first?.lastPathComponent, "42.jpg")
        XCTAssertEqual(original.first?.lastPathComponent, "42.jpg")
        XCTAssertEqual(explicit.first?.lastPathComponent, "99.jpg")
    }

    /// An exact match with a disagreeing year still beats a fuzzy one: sources
    /// disagree about years far more often than about titles.
    func testExactTitleWinsEvenWhenYearDisagrees() {
        let results = [result("Kingsman: The Golden Circle", 2017), result("The Circle", 2016)]
        let best = TMDbMetadataProvider.bestMatch(
            for: query("The Circle", year: 2017), among: results
        )
        XCTAssertEqual(best?.displayTitle, "The Circle")
    }

    func testOriginalLanguageIsNormalizedForPlayback() {
        XCTAssertEqual(
            TMDbMetadataProvider.normalizedLanguage(" EN "),
            "en"
        )
    }

    func testBlankOriginalLanguageIsUnknown() {
        XCTAssertNil(TMDbMetadataProvider.normalizedLanguage("  "))
        XCTAssertNil(TMDbMetadataProvider.normalizedLanguage(nil))
    }

    func testReleaseTypeMappingKeepsDigitalDistinctFromStreaming() {
        XCTAssertEqual(TMDbMetadataProvider.releaseKind(3), .theatrical)
        XCTAssertEqual(TMDbMetadataProvider.releaseKind(4), .digital)
        XCTAssertEqual(TMDbMetadataProvider.releaseKind(5), .physical)
        XCTAssertNil(TMDbMetadataProvider.releaseKind(99))
    }

    func testReleaseDateParsesCivilDateFromTimestamp() {
        let date = TMDbMetadataProvider.releaseDate(
            "2026-08-03T00:00:00.000Z"
        )
        let components = Calendar.current.dateComponents(
            [.year, .month, .day],
            from: try! XCTUnwrap(date)
        )
        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 8)
        XCTAssertEqual(components.day, 3)
    }
}
