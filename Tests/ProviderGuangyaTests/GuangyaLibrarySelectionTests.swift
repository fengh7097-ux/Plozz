import CoreModels
import Foundation
import MediaTransportCore
@testable import ProviderGuangya
@testable import ProviderShare
import XCTest

final class GuangyaLibrarySelectionTests: XCTestCase {
    func testHomeListsOnlyChosenCatalogsWhileTheSourceCanBrowseItsRoot() async throws {
        let accountID = UUID().uuidString
        defer { _ = GuangyaLibraryMount.removeAll(accountID: accountID) }
        let session = UserSession(
            server: MediaServer(id: "test", name: "Test", baseURL: URL(string: "https://example.invalid")!, provider: .guangya),
            userID: "user", userName: "Test", deviceID: "device", accessToken: ""
        )
        let context = ProviderResolutionContext(session: session, accountID: accountID, credentialRevision: .init())
        let coordinator = ShareCatalogCoordinator(initialWorkScope: .paused)
        let transport = FixtureTransport()
        let provider = GuangyaProvider(context: context, credentials: FixtureGrant(), catalogCoordinator: coordinator,
                                      transport: transport)
        let rootID = provider.fileBrowserLibrary.id
        let initial = try await provider.libraries()
        let recent = try await provider.latest(limit: 10)
        let oldRoot = try await provider.libraryRecentlyAddedPage(in: rootID, kind: .folder, startIndex: 0, limit: 5)
        XCTAssertTrue(initial.isEmpty)
        XCTAssertTrue(recent.isEmpty)
        XCTAssertTrue(oldRoot.items.isEmpty)
        let requestedBeforeBrowsing = await transport.parents
        XCTAssertTrue(requestedBeforeBrowsing.isEmpty)

        let root = try await provider.folder(rootID, page: 0)
        XCTAssertEqual(root.items.map(\.title), ["来自分享", "电影", "电视剧", "Loose.mkv"])
        let loosePlayback = try await provider.playbackInfo(for: "loose")
        XCTAssertEqual(loosePlayback.item.title, "Loose.mkv")
        let afterBrowsing = try await provider.latest(limit: 10)
        XCTAssertTrue(afterBrowsing.isEmpty)
        let movies = GuangyaLibraryMount(folderID: "films", title: "电影", content: .movies)
        let shows = GuangyaLibraryMount(folderID: "shows", title: "电视剧", content: .tvShows)
        XCTAssertNil(try provider.configureLibrary(movies))
        XCTAssertNil(try provider.configureLibrary(shows))
        let libraries = try await provider.libraries()
        XCTAssertEqual(libraries, [movies.library(accountID: accountID), shows.library(accountID: accountID)])

        // Seed the same SQLite index used by the provider. Keep background scanning
        // paused so the fixture never contacts external metadata providers.
        func seed(_ path: String, in mount: GuangyaLibraryMount) async throws {
            let store = await coordinator.store(
                accountKey: mount.catalogKey(accountID: accountID), displayName: mount.title,
                credentialRevision: context.credentialRevision, libraryConfiguration: mount.configuration,
                scheduleScan: false, sessionFactory: nil, listDirectory: { _ in
                    XCTFail("Background scanning must stay paused in this fixture")
                    return []
                }
            )
            let entry = try RemoteFileEntry(relativePath: path, kind: .file, size: 1_000, stableFileID: "file")
            let asset = try XCTUnwrap(ShareScanner.asset(relPath: path, entry: entry, libraryConfiguration: mount.configuration))
            await store.upsert([asset], scanID: 1)
        }
        try await seed("Arrival (2016).mkv", in: movies)
        try await seed("Severance/Season 01/Severance S01E01.mkv", in: shows)

        let store = await coordinator.store(
            accountKey: shows.catalogKey(accountID: accountID), displayName: shows.title,
            credentialRevision: context.credentialRevision, libraryConfiguration: shows.configuration,
            scheduleScan: false, sessionFactory: nil, listDirectory: { _ in [] }
        )
        let recorded = await store.upsertPlayablePaths(["Still unclassified.mkv"], scanID: 1)
        XCTAssertTrue(recorded)
        let partial = try await provider.completedScanCounts(shows)
        XCTAssertNil(partial)
        let finished = await store.finalizePlayableInventory(inScan: 1)
        XCTAssertTrue(finished)
        let summary = try await provider.completedScanCounts(shows)
        XCTAssertEqual(summary?.discovered, 2)
        XCTAssertEqual(summary?.indexed, 1)
        XCTAssertEqual(summary?.unindexed, 1)

        let beforeMigration = try await provider.latest(limit: 10, inLibraries: [libraries[1].id])
        XCTAssertEqual(beforeMigration.map(\.title), ["Severance"],
                       "An incomplete migration must leave the existing library browseable")

        let libraryRecent = try await provider.libraryRecentlyAddedPage(in: libraries[0].id, kind: .movie,
                                                                        startIndex: 0, limit: 10)
        let allRecent = try await provider.latest(limit: 10)
        let tvOnly = try await provider.latest(limit: 10, inLibraries: [libraries[1].id])
        XCTAssertEqual(libraryRecent.items.map(\.title), ["Arrival"])
        XCTAssertEqual(Set(allRecent.compactMap(\.libraryID)), Set(libraries.map(\.id)))
        XCTAssertEqual(allRecent.count, 2)
        XCTAssertTrue(allRecent.contains { $0.id == libraryRecent.items.first?.id })
        XCTAssertEqual(tvOnly.map(\.libraryID), [libraries[1].id])
        XCTAssertFalse(allRecent.contains { $0.kind == .folder || $0.id == "loose" })
        let requestedAfterHome = await transport.parents
        XCTAssertEqual(requestedAfterHome, [""])
        for mount in [movies, shows] {
            await coordinator.invalidate(accountKey: mount.catalogKey(accountID: accountID))
        }
    }

    func testSingleFolderSelectionSurvivesMigrationAndReclassification() throws {
        let accountID = UUID().uuidString
        defer { _ = GuangyaLibraryMount.removeAll(accountID: accountID) }
        let old = GuangyaLibraryMount(folderID: "first", title: "Movies", content: .movies)
        let shows = GuangyaLibraryMount(folderID: "second", title: "TV", content: .tvShows)
        UserDefaults.standard.set(try JSONEncoder().encode(old), forKey: "guangya.libraryMount." + accountID)
        XCTAssertEqual(GuangyaLibraryMount.loadAll(accountID: accountID), [old])
        try GuangyaLibraryMount.upsert(shows, accountID: accountID)
        try GuangyaLibraryMount.upsert(shows, accountID: accountID)
        XCTAssertEqual(GuangyaLibraryMount.loadAll(accountID: accountID), [old, shows])
        let updated = GuangyaLibraryMount(folderID: "first", title: "Series", content: .tvShows)
        XCTAssertEqual(try GuangyaLibraryMount.upsert(updated, accountID: accountID), old)
        XCTAssertEqual(GuangyaLibraryMount.loadAll(accountID: accountID), [updated, shows])

        let season = GuangyaLibraryMount(folderID: "season", title: "第二季", content: .tvShows, parentTitle: "剧集甲")
        try GuangyaLibraryMount.upsert(season, accountID: accountID)
        XCTAssertEqual(GuangyaLibraryMount.loadAll(accountID: accountID).last?.mountedSeriesRoot, "剧集甲/第二季")
    }

    func testNestedFolderSelectionsAreSavedTogetherOnlyAfterEveryFolderIsValidated() async throws {
        let accountID = UUID().uuidString
        defer { _ = GuangyaLibraryMount.removeAll(accountID: accountID) }
        let session = UserSession(
            server: MediaServer(id: "test", name: "Test", baseURL: URL(string: "https://example.invalid")!, provider: .guangya),
            userID: "user", userName: "Test", deviceID: "device", accessToken: ""
        )
        let provider = GuangyaProvider(
            context: .init(session: session, accountID: accountID, credentialRevision: .init()),
            credentials: FixtureGrant(), catalogCoordinator: ShareCatalogCoordinator(initialWorkScope: .paused),
            transport: FixtureTransport()
        )
        let root = try await provider.folder(GuangyaProvider.rootID, page: 0)
        let shows = try XCTUnwrap(root.items.first { $0.title == "电视剧" })
        let children = try await provider.folder(shows.id, page: 0)
        XCTAssertEqual(children.items.map(\.title), ["剧集甲", "剧集乙"])
        let mounts = children.items.map { GuangyaLibraryMount(folderID: $0.id, title: $0.title, content: .tvShows) }
        let stale = GuangyaLibraryMount(folderID: "stale", title: "未知", content: .tvShows)

        XCTAssertThrowsError(try provider.configureLibraries(mounts + [stale]))
        XCTAssertEqual(provider.libraryMounts, [])
        XCTAssertEqual(try provider.configureLibraries(mounts), [])
        XCTAssertEqual(provider.libraryMounts, mounts)
        XCTAssertEqual(try provider.configureLibraries(mounts), [])
        XCTAssertEqual(provider.libraryMounts, mounts)
        try provider.removeLibrary(mounts[0])
        XCTAssertEqual(provider.libraryMounts, [mounts[1]])
    }
}

private struct FixtureGrant: RotatingCredentialStoring {
    func credential(accountID: String, revision: CredentialRevision) throws -> String {
        #"{"subject":"fixture","accessToken":"example","refreshToken":"example"}"#
    }

    func rotateCredential(accountID: String, revision: CredentialRevision, expected: String, replacement: String) throws {
        throw AppError.invalidResponse
    }
}

private actor FixtureTransport: HTTPTransport {
    private(set) var parents: [String] = []

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
        let parent = try XCTUnwrap(body?["parentId"] as? String)
        parents.append(parent)
        let folders: [(String, String)]
        switch parent {
        case "": folders = [("shared", "来自分享"), ("films", "电影"), ("shows", "电视剧")]
        case "shows": folders = [("show-a", "剧集甲"), ("show-b", "剧集乙")]
        default: throw AppError.invalidResponse
        }
        var rows = folders.map { id, name in
            ["fileId": id, "fileName": name, "resType": "2"]
        }
        if parent.isEmpty { rows.append(["fileId": "loose", "fileName": "Loose.mkv", "resType": "1"]) }
        return (try JSONSerialization.data(withJSONObject: ["data": ["list": rows, "hasMore": false]]), 200)
    }
}
