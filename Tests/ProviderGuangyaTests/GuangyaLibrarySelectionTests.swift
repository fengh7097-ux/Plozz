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
        guard parent == "" else { throw AppError.invalidResponse }
        var rows = [("shared", "来自分享"), ("films", "电影"), ("shows", "电视剧")].map { id, name in
            ["fileId": id, "fileName": name, "resType": "2"]
        }
        rows.append(["fileId": "loose", "fileName": "Loose.mkv", "resType": "1"])
        return (try JSONSerialization.data(withJSONObject: ["data": ["list": rows, "hasMore": false]]), 200)
    }
}
