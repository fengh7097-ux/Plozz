import CoreModels
import Foundation
import MetadataKit
import ProviderShare
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// File IDs stay opaque. A download ticket is resolved at load time from the
/// active account, just like other provider-owned HTTP locators.
public final class GuangyaProvider: MediaProvider, MediaFileBrowsing, MediaSortFieldProviding, ProviderHTTPResourceResolving {
    public static let rootID = "guangya-root"
    public let kind: ProviderKind = .guangya
    public let session: UserSession

    private let accountID: String
    private let revision: CredentialRevision
    private let client: GuangyaClient
    private let catalogCoordinator: ShareCatalogCoordinator?
    private let metadataContext: @MainActor @Sendable () -> (access: TMDbAccess, language: String)
    private let manualMetadata = GuangyaManualMetadataStore()
    private let lock = NSLock()
    private var listedItems: [String: MediaItem] = [:]
    private static let resource = "/userres/v1/get_res_download_url"
    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "mov", "m4v", "ts", "m2ts", "mts", "webm", "avi", "mpeg", "mpg", "flv", "wmv", "vob", "3gp",
    ]

    public convenience init(
        context: ProviderResolutionContext,
        credentials: any RotatingCredentialStoring,
        catalogCoordinator: ShareCatalogCoordinator? = nil,
        metadataContext: @escaping @MainActor @Sendable () -> (access: TMDbAccess, language: String) = {
            (.disabled, Locale.current.identifier)
        }
    ) {
        self.init(context: context, credentials: credentials, catalogCoordinator: catalogCoordinator,
                  transport: GuangyaAPITransport.shared, metadataContext: metadataContext)
    }

    init(
        context: ProviderResolutionContext,
        credentials: any RotatingCredentialStoring,
        catalogCoordinator: ShareCatalogCoordinator?,
        transport: any HTTPTransport,
        metadataContext: @escaping @MainActor @Sendable () -> (access: TMDbAccess, language: String) = {
            (.disabled, Locale.current.identifier)
        }
    ) {
        var session = context.session
        session.accessToken = ""
        self.session = session
        accountID = context.accountID
        revision = context.credentialRevision
        self.catalogCoordinator = catalogCoordinator
        self.metadataContext = metadataContext
        client = GuangyaClient(
            deviceID: session.deviceID,
            storage: StoredGrant(accountID: context.accountID, revision: context.credentialRevision, credentials: credentials),
            transport: transport
        )
    }

    public var rootLibrary: MediaLibrary {
        MediaLibrary(id: Self.rootID, title: kind.displayName, kind: .folder, sourceAccountID: accountID)
    }

    public var fileBrowserLibrary: MediaLibrary { rootLibrary }

    public var libraryMounts: [GuangyaLibraryMount] { GuangyaLibraryMount.loadAll(accountID: accountID) }

    // The local selection is authoritative, including immediately after an upgrade.
    public var sharesLibraryInventoryAcrossProfiles: Bool { false }

    private func mount(forLibraryID id: String) -> GuangyaLibraryMount? {
        libraryMounts.first { $0.library(accountID: accountID).id == id }
    }

    public func catalogStatusID(for containerID: String) -> String? {
        mount(forLibraryID: containerID)?.catalogKey(accountID: accountID)
    }

    public static func isIndexedLibrary(_ id: String) -> Bool { id.hasPrefix("guangya-library:") }

    public func supportedSortFields(in containerID: String, kind: MediaItemKind) -> [SortField] {
        [.name, .dateAdded]
    }

    public func configureLibrary(_ mount: GuangyaLibraryMount) throws -> String? {
        try configureLibraries([mount]).first
    }

    public func configureLibraries(_ selection: [GuangyaLibraryMount]) throws -> [String] {
        guard !selection.isEmpty else { return [] }
        guard Set(selection.map(\.folderID)).count == selection.count else { throw AppError.invalidResponse }
        let knownFolders = lock.withLock {
            selection.allSatisfy { $0.folderID == Self.rootID || listedItems[$0.folderID]?.kind == .folder }
        }
        guard catalogCoordinator != nil, knownFolders else {
            throw AppError.notFound
        }
        let currentKeys = Set(selection.map { $0.catalogKey(accountID: accountID) })
        return try GuangyaLibraryMount.upsert(selection, accountID: accountID)
            .map { $0.catalogKey(accountID: accountID) }
            .filter { !currentKeys.contains($0) }
    }

    public func removeLibrary(_ mount: GuangyaLibraryMount) throws {
        try GuangyaLibraryMount.remove(mount, accountID: accountID)
    }

    public func completedScanCounts(
        _ mount: GuangyaLibraryMount
    ) async throws -> (discovered: Int, indexed: Int, unindexed: Int)? {
        let reader = try await catalog(for: mount, scheduleScan: false)
        let counts = await reader.completedPlayableInventoryCounts()
        try checkCurrent(mount)
        return counts
    }

    public func rescanLibrary(_ mount: GuangyaLibraryMount) async throws {
        guard let catalogCoordinator else { throw AppError.notFound }
        _ = try await catalog(for: mount, scheduleScan: false)
        try checkCurrent(mount)
        await catalogCoordinator.rescan(accountKey: mount.catalogKey(accountID: accountID))
    }

    public func libraries() async throws -> [MediaLibrary] {
        guard catalogCoordinator != nil else { return [] }
        let mounts = libraryMounts
        for mount in mounts { _ = try await catalog(for: mount) }
        guard mounts == libraryMounts else { throw CancellationError() }
        return mounts.map { $0.library(accountID: accountID) }
    }

    public func continueWatching(limit: Int) async throws -> [MediaItem] { [] }

    public func latest(limit: Int) async throws -> [MediaItem] {
        try await latest(limit: limit, inLibraries: nil)
    }

    public func latest(limit: Int, inLibraries libraryIDs: [String]?) async throws -> [MediaItem] {
        guard limit > 0 else { return [] }
        let mounts = libraryMounts
        var items: [MediaItem] = []
        for mount in mounts {
            guard libraryIDs?.contains(mount.library(accountID: accountID).id) != false else { continue }
            let reader = try await catalog(for: mount)
            let trusted = await trustsTitleMetadata(mount)
            let rows = await reader.latest(limit: limit)
            try checkCurrent(mount)
            items += rows.map { project($0, mount: mount, trusted: trusted) }
        }
        items.sort {
            let lhs = $0.librarySortValues?.dateAdded ?? .distantPast
            let rhs = $1.librarySortValues?.dateAdded ?? .distantPast
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
        guard mounts == libraryMounts else { throw CancellationError() }
        return Array(items.prefix(limit))
    }

    public func search(query: String, limit: Int) async throws -> [MediaItem] {
        guard limit > 0 else { return [] }
        let mounts = libraryMounts
        let titleQuery = LibrarySearchQuery(query)
        var items: [MediaItem] = []
        for mount in mounts {
            let reader = try await catalog(for: mount)
            let trusted = await trustsTitleMetadata(mount)
            let remaining = limit - items.count
            var matches: [MediaItem] = []
            if trusted {
                let catalogKey = mount.catalogKey(accountID: accountID)
                for key in manualMetadata.itemIDs(matching: titleQuery, catalogKey: catalogKey) {
                    if let row = await reader.item(id: key) { matches.append(row) }
                    if matches.count == remaining { break }
                }
            }
            if matches.count < remaining {
                matches += await reader.search(query: query, limit: remaining)
            }
            try checkCurrent(mount)
            var seen = Set<String>()
            items += matches.filter { seen.insert($0.id).inserted }.prefix(remaining)
                .map { project($0, mount: mount, trusted: trusted) }
            if items.count >= limit { break }
        }
        guard mounts == libraryMounts else { throw CancellationError() }
        return Array(items.prefix(limit))
    }

    public func imageURL(itemID: String, kind: ImageKind, maxWidth: Int?) -> URL? { nil }
    public func reportPlayback(_ progress: PlaybackProgress, event: PlaybackEvent) async throws {}

    public func folder(_ id: String, page: Int) async throws -> (items: [MediaItem], hasMore: Bool) {
        let parentID = id == Self.rootID ? "" : id
        let response = try await request { try await client.list(parent: parentID, page: page) }
        let rows = response.files.map { file in
            let ext = (file.name as NSString).pathExtension.lowercased()
            let kind: MediaItemKind = file.isDirectory ? .folder : (Self.videoExtensions.contains(ext) ? .movie : .unknown)
            return MediaItem(
                id: file.id, title: file.name, kind: kind, isPersonalVideo: kind == .movie,
                allowsTitleBasedMetadataMatching: false, sourceAccountID: accountID
            )
        }
        lock.withLock { for item in rows { listedItems[item.id] = item } }
        return (rows, response.hasMore)
    }

    public func item(id: String) async throws -> MediaItem {
        try await item(id: id, enrichEpisode: true)
    }

    private func item(id: String, enrichEpisode: Bool) async throws -> MediaItem {
        if id.hasPrefix(Self.indexItemPrefix) {
            guard let (mount, key) = indexedItem(id) else { throw AppError.notFound }
            let reader = try await catalog(for: mount)
            guard let item = await reader.item(id: key) else { throw AppError.notFound }
            try checkCurrent(mount)
            let trusted = await trustsTitleMetadata(mount)
            if trusted, correctedTitle(item, mount: mount) == nil {
                await catalogCoordinator?.enrichItem(accountKey: mount.catalogKey(accountID: accountID), itemID: key)
            }
            if trusted, let seriesID = item.seriesID, item.kind == .episode || item.kind == .season,
               let series = await reader.item(id: seriesID) {
                let parent = correctedTitle(series, mount: mount)
                let context = await metadataContext()
                var row = GuangyaMetadataPresentation.applyingParent(parent ?? series, to: item, corrected: parent != nil)
                if let season = row.seasonNumber {
                    if row.kind == .season {
                        row.title = GuangyaMetadataPresentation.seasonTitle(season, language: context.language)
                    } else if enrichEpisode, let seriesKey = ShareCatalogID.seriesKey(forSeriesID: seriesID) {
                        let local = await reader.episodes(seriesKey: seriesKey, season: season)
                        row = GuangyaMetadataPresentation.withEpisodeVersions(row, candidates: local)
                        row = try await episodesWithMetadata(
                            [row], series: parent ?? series, season: season, context: context
                        ).first ?? row
                    }
                }
                try checkCurrent(mount)
                return project(row, mount: mount)
            }
            try checkCurrent(mount)
            return project(item, mount: mount, trusted: trusted)
        }
        guard let item = lock.withLock({ listedItems[id] }) else { throw AppError.notFound }
        return item
    }

    public func children(of itemID: String) async throws -> [MediaItem] {
        if itemID.hasPrefix(Self.indexItemPrefix) {
            guard let (mount, key) = indexedItem(itemID) else { throw AppError.notFound }
            let reader = try await catalog(for: mount)
            let trusted = await trustsTitleMetadata(mount)
            let season = ShareCatalogID.seasonComponents(forSeasonID: key)
            guard let seriesKey = season?.seriesKey ?? ShareCatalogID.seriesKey(forSeriesID: key),
                  let series = await reader.item(id: ShareCatalogID.series(seriesKey)) else { return [] }
            let corrected = trusted ? correctedTitle(series, mount: mount) : nil
            let parent = corrected ?? series
            let context = await metadataContext()
            let rows: [MediaItem]
            if let season {
                let local = await reader.episodes(seriesKey: seriesKey, season: season.season)
                if trusted {
                    let episodes = GuangyaMetadataPresentation.episodeCards(local).map {
                        GuangyaMetadataPresentation.applyingParent(parent, to: $0, corrected: corrected != nil)
                    }
                    rows = try await episodesWithMetadata(episodes, series: parent, season: season.season, context: context)
                } else {
                    rows = local
                }
            } else {
                rows = await reader.seasons(seriesKey: seriesKey).map {
                    var copy = GuangyaMetadataPresentation.applyingParent(parent, to: $0, corrected: corrected != nil)
                    if let season = copy.seasonNumber {
                        copy.title = GuangyaMetadataPresentation.seasonTitle(season, language: context.language)
                    }
                    return copy
                }
            }
            try checkCurrent(mount)
            return rows.map { project($0, mount: mount, trusted: trusted) }
        }
        return try await folder(itemID, page: 0).items
    }

    public func items(in containerID: String, kind: MediaItemKind, page request: PageRequest) async throws -> MediaPage {
        guard request.startIndex >= 0, request.limit > 0 else { throw AppError.invalidResponse }
        guard let mount = mount(forLibraryID: containerID) else {
            // Old Home layouts may still ask for the former root library.
            return MediaPage(items: [], startIndex: request.startIndex, totalCount: 0)
        }
        let reader = try await catalog(for: mount)
        let trusted = await trustsTitleMetadata(mount)
        let rows: [MediaItem]
        let count: Int
        switch mount.content {
        case .movies:
            rows = await reader.movies(offset: request.startIndex, limit: request.limit, sort: request.sort)
            count = await reader.movieCount()
        case .tvShows:
            rows = await reader.series(in: .tv, offset: request.startIndex, limit: request.limit, sort: request.sort)
            count = await reader.seriesCount(in: .tv)
        }
        try checkCurrent(mount)
        let total = rows.isEmpty ? count : max(count, request.startIndex + rows.count)
        return MediaPage(
            items: rows.map { project($0, mount: mount, trusted: trusted) },
            startIndex: request.startIndex, totalCount: total
        )
    }

    public func playbackInfo(for itemID: String) async throws -> PlaybackRequest {
        try await playbackInfo(for: itemID, mediaSourceID: nil, forceTranscode: false)
    }

    public func playbackInfo(for itemID: String, mediaSourceID: String?, forceTranscode: Bool) async throws -> PlaybackRequest {
        guard !forceTranscode else { throw AppError.notFound }
        let item = try await item(id: itemID, enrichEpisode: false)
        guard item.kind == .movie || item.kind == .episode else { throw AppError.notFound }
        let ticketItemID: String
        let pinnedFileID: String?
        let fileName: String
        if itemID.hasPrefix(Self.indexItemPrefix) {
            guard let (mount, key) = indexedItem(itemID) else { throw AppError.notFound }
            let reader = try await catalog(for: mount, scheduleScan: false)
            let path: String?
            if let mediaSourceID, !mediaSourceID.isEmpty {
                if item.kind == .episode, ShareCatalogID.relPath(forFileID: key) != mediaSourceID {
                    guard await classificationIsCurrent(mount),
                          let alternate = await reader.item(id: ShareCatalogID.file(mediaSourceID)),
                          GuangyaMetadataPresentation.isSameEpisode(project(alternate, mount: mount), as: item) else {
                        throw AppError.notFound
                    }
                } else if item.kind != .episode {
                    guard item.versions.contains(where: { $0.playbackMediaSourceID == mediaSourceID }) else {
                        throw AppError.notFound
                    }
                }
                path = mediaSourceID
            } else if let movie = ShareCatalogID.movieKey(forMovieID: key) {
                path = await reader.defaultMovieRelPath(forKey: movie)
            } else {
                path = ShareCatalogID.relPath(forFileID: key)
            }
            guard let path, let catalogCoordinator,
                  let indexedID = await catalogCoordinator.sourceFileID(
                    accountKey: mount.catalogKey(accountID: accountID), relativePath: path
                  ) else { throw AppError.notFound }
            try checkCurrent(mount)
            let pathToken = Data(path.utf8).base64EncodedString()
            ticketItemID = projectedID(pathToken, mount: mount)
            pinnedFileID = indexedID
            fileName = (path as NSString).lastPathComponent
        } else {
            ticketItemID = item.id
            pinnedFileID = nil
            fileName = item.title
        }
        let resource = try AuthenticatedHTTPResource(pathBase: .serverRoot, path: Self.resource)
        let locator = try AuthenticatedHTTPPlaybackLocator(
            provider: kind, accountID: accountID, credentialRevision: revision,
            itemID: ticketItemID, mediaSourceID: pinnedFileID, deliveryMode: .directFile,
            formatHint: MediaFormatHint(container: (fileName as NSString).pathExtension.lowercased()),
            resource: resource
        )
        var playback = PlaybackRequest(item: item, playbackSource: .authenticatedHTTP(locator),
                                       sourceProvider: kind, serverName: session.server.name, sourceFileName: fileName)
        playback.suppressOrdinaryWatchReporting = true
        return playback
    }

    public func resolveHTTPResource(_ locator: AuthenticatedHTTPPlaybackLocator) async throws -> URL {
        // URL-only consumers do not have a place to forward ticket headers.
        throw AppError.invalidResponse
    }

    public func resolveHTTPPlayback(_ locator: AuthenticatedHTTPPlaybackLocator) async throws -> ResolvedHTTPPlayback {
        guard locator.provider == kind, locator.accountID == accountID, locator.credentialRevision == revision,
              locator.purpose == .mediaStream, locator.resource.path == Self.resource else {
            throw AppError.unauthorized
        }
        if locator.itemID.hasPrefix(Self.indexItemPrefix) {
            guard let (mount, pathToken) = indexedItem(locator.itemID),
                  let pathBytes = Data(base64Encoded: pathToken),
                  let path = String(data: pathBytes, encoding: .utf8),
                  let pinnedFileID = locator.mediaSourceID else { throw AppError.unauthorized }
            _ = try await catalog(for: mount, scheduleScan: false)
            try await checkIndexedFile(pinnedFileID, at: path, mount: mount)
            let ticket = try await request { try await client.download(fileID: pinnedFileID) }
            try await checkIndexedFile(pinnedFileID, at: path, mount: mount)
            return ResolvedHTTPPlayback(url: ticket.url, headers: ticket.headers)
        }
        guard lock.withLock({ listedItems[locator.itemID]?.kind == .movie }) else { throw AppError.unauthorized }
        let ticket = try await request { try await client.download(fileID: locator.itemID) }
        try Task.checkCancellation()
        return ResolvedHTTPPlayback(url: ticket.url, headers: ticket.headers)
    }

    private func checkIndexedFile(_ fileID: String, at path: String, mount: GuangyaLibraryMount) async throws {
        let currentID = await catalogCoordinator?.sourceFileID(
            accountKey: mount.catalogKey(accountID: accountID), relativePath: path
        )
        try checkCurrent(mount)
        guard currentID?.utf8.elementsEqual(fileID.utf8) == true else { throw AppError.notFound }
    }

    private static let indexItemPrefix = "guangya-item:"

    private func projectedID(_ key: String, mount: GuangyaLibraryMount) -> String {
        Self.indexItemPrefix + mount.catalogKey(accountID: accountID) + ":" + key
    }

    private func indexedItem(_ id: String) -> (GuangyaLibraryMount, String)? {
        for mount in libraryMounts {
            let prefix = projectedID("", mount: mount)
            if id.hasPrefix(prefix) { return (mount, String(id.dropFirst(prefix.count))) }
        }
        return nil
    }

    private func project(_ item: MediaItem, mount: GuangyaLibraryMount, trusted: Bool = true) -> MediaItem {
        let display = trusted ? correctedTitle(item, mount: mount) ?? item
            : GuangyaMetadataPresentation.withholdingUnverifiedDetails(item)
        var copy = display.taggingSource(accountID)
        copy.id = projectedID(item.id, mount: mount)
        copy.libraryID = mount.library(accountID: accountID).id
        copy.seriesID = item.seriesID.map { projectedID($0, mount: mount) }
        copy.seasonID = item.seasonID.map { projectedID($0, mount: mount) }
        return copy
    }

    private func classificationIsCurrent(_ mount: GuangyaLibraryMount) async -> Bool {
        await catalogCoordinator?.hasCurrentClassification(accountKey: mount.catalogKey(accountID: accountID)) == true
    }

    private func trustsTitleMetadata(_ mount: GuangyaLibraryMount) async -> Bool {
        guard mount.content == .tvShows else { return true }
        return await classificationIsCurrent(mount)
    }

    private func correctedTitle(_ item: MediaItem, mount: GuangyaLibraryMount) -> MediaItem? {
        guard item.kind == .series || item.kind == .movie,
              let match = manualMetadata.match(catalogKey: mount.catalogKey(accountID: accountID), itemID: item.id) else {
            return nil
        }
        return GuangyaMetadataPresentation.applying(match, to: item)
    }

    private func episodesWithMetadata(
        _ episodes: [MediaItem], series: MediaItem, season: Int, context: (access: TMDbAccess, language: String)
    ) async throws -> [MediaItem] {
        let tmdb = TMDbMetadataProvider(access: context.access)
        let numbers = Set(episodes.compactMap(\.episodeNumber))
        guard tmdb.isEnabled, !numbers.isEmpty else { return episodes }
        do {
            guard let id = try await tmdb.exactSeriesID(for: series, language: context.language) else { return episodes }
            let metadata = try await tmdb.seasonEpisodes(
                seriesID: id, season: season, episodeNumbers: numbers,
                language: context.language, originalLanguage: series.originalLanguage
            )
            let current = await metadataContext()
            try Task.checkCancellation()
            guard current.access == context.access, current.language == context.language else { return episodes }
            return episodes.map { episode in
                guard let number = episode.episodeNumber, let row = metadata[number] else { return episode }
                return GuangyaMetadataPresentation.applying(row, seriesID: id, to: episode)
            }
        } catch {
            try Task.checkCancellation()
            return episodes
        }
    }

    package func supportsManualMetadataMatch(for item: MediaItem) -> Bool {
        item.sourceAccountID == accountID && (item.kind == .movie || item.kind == .series)
            && indexedItem(item.id) != nil
    }

    package func searchTMDbMatches(_ input: String, byID: Bool, for item: MediaItem) async throws -> [MediaItem] {
        guard supportsManualMetadataMatch(for: item), let (mount, _) = indexedItem(item.id) else {
            throw AppError.notFound
        }
        _ = try await catalog(for: mount)
        guard await classificationIsCurrent(mount) else { throw AppError.conflict }
        let context = await metadataContext()
        let tmdb = TMDbDiscoveryProvider(access: context.access)
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let result: [MediaItem]
        if byID {
            guard let id = Int(query), id > 0 else { throw AppError.invalidResponse }
            result = [try await tmdb.title(tmdbID: id, kind: item.kind, language: context.language)]
        } else {
            result = try await tmdb.searchTitles(query, kind: item.kind, language: context.language)
        }
        try checkCurrent(mount)
        return result
    }

    package func applyTMDbMatch(
        _ candidate: MediaItem,
        to item: MediaItem,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        guard supportsManualMetadataMatch(for: item), let (mount, key) = indexedItem(item.id),
              let id = candidate.providerID(.tmdb).flatMap(Int.init), candidate.kind == item.kind else {
            throw AppError.notFound
        }
        let context = await metadataContext()
        let match = try await TMDbDiscoveryProvider(access: context.access).title(
            tmdbID: id, kind: item.kind, language: context.language, includesExternalIDs: true
        )
        let reader = try await catalog(for: mount)
        guard await classificationIsCurrent(mount), let live = await reader.item(id: key), live.kind == item.kind else {
            throw AppError.conflict
        }
        try await MainActor.run {
            let current = metadataContext()
            guard isCurrent(), current.access == context.access, current.language == context.language else {
                throw CancellationError()
            }
            try checkCurrent(mount)
            try manualMetadata.save(match, catalogKey: mount.catalogKey(accountID: accountID), itemID: live.id)
        }
    }

    private func checkCurrent(_ mount: GuangyaLibraryMount) throws {
        try Task.checkCancellation()
        guard libraryMounts.contains(mount) else { throw AppError.notFound }
    }

    private func catalog(for mount: GuangyaLibraryMount, scheduleScan: Bool = true) async throws -> any ShareCatalogReading {
        try checkCurrent(mount)
        guard let catalogCoordinator else { throw AppError.notFound }
        let parent = mount.folderID == Self.rootID ? "" : mount.folderID
        let directory = GuangyaIndexDirectory(rootID: parent) { [client, accountID] parent, page in
            guard GuangyaLibraryMount.loadAll(accountID: accountID).contains(mount) else { throw CancellationError() }
            return try await client.list(parent: parent, page: page)
        }
        let reader = await catalogCoordinator.catalogReader(
            accountKey: mount.catalogKey(accountID: accountID),
            displayName: mount.title,
            credentialRevision: revision,
            libraryConfiguration: mount.configuration,
            scheduleScan: scheduleScan,
            listDirectory: { try await directory.list($0) },
            mountedSeriesContext: mount.mountedSeriesRoot
        )
        try checkCurrent(mount)
        return reader
    }

    private func request<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch let error as ProbeError { throw AppError.unknown(error.localizedDescription) }
    }
}

// Immutable provider identity. Only the file-ID cache is mutable, under its lock.
extension GuangyaProvider: @unchecked Sendable {}

/// DVProbe's device-code flow with an in-memory grant until the normal Plozz
/// AccountStore registration commits the approved sign-in.
public final class GuangyaDeviceSignIn: Sendable {
    public let client: GuangyaClient
    private let staged: StagedGrant
    private let deviceID: String

    public init(deviceID: String) {
        self.deviceID = deviceID
        let staged = StagedGrant()
        self.staged = staged
        client = GuangyaClient(deviceID: deviceID, storage: staged, transport: GuangyaAPITransport.shared)
    }

    public func approvedSession() throws -> UserSession {
        guard let grant = try staged.load() else { throw AppError.unauthorized }
        let server = MediaServer(
            id: "guangyapan", name: ProviderKind.guangya.displayName,
            baseURL: URL(string: "https://api.guangyapan.com")!, provider: .guangya
        )
        return UserSession(server: server, userID: grant.subject, userName: server.name,
                           deviceID: deviceID, accessToken: try encodeGrant(grant))
    }
}

private func encodeGrant(_ grant: TokenGrant) throws -> String {
    String(decoding: try JSONEncoder().encode(grant), as: UTF8.self)
}

private final class StagedGrant: SessionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var grant: TokenGrant?
    func load() throws -> TokenGrant? { lock.withLock { grant } }
    func save(_ grant: TokenGrant) throws { lock.withLock { self.grant = grant } }
    func clear() throws { lock.withLock { grant = nil } }
}

private final class StoredGrant: SessionStorage, @unchecked Sendable {
    private let accountID: String
    private let revision: CredentialRevision
    private let credentials: any RotatingCredentialStoring
    private let lock = NSLock()
    private var stored: String?

    init(accountID: String, revision: CredentialRevision, credentials: any RotatingCredentialStoring) {
        self.accountID = accountID
        self.revision = revision
        self.credentials = credentials
    }

    func load() throws -> TokenGrant? {
        try lock.withLock {
            let raw = try credentials.credential(accountID: accountID, revision: revision)
            let grant = try JSONDecoder().decode(TokenGrant.self, from: Data(raw.utf8))
            stored = raw
            return grant
        }
    }

    func save(_ grant: TokenGrant) throws {
        try lock.withLock {
            guard let stored else { throw AppError.unauthorized }
            let replacement = try encodeGrant(grant)
            try credentials.rotateCredential(accountID: accountID, revision: revision,
                                             expected: stored, replacement: replacement)
            self.stored = replacement
        }
    }

    // The AccountStore owns removal and invalidates the credential revision.
    func clear() throws { throw AppError.unauthorized }
}

private final class GuangyaAPITransport: HTTPTransport, Sendable {
    static let shared = GuangyaAPITransport()
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 45
        session = URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, data.count <= 8 * 1024 * 1024 else {
            throw URLError(.badServerResponse)
        }
        return (data, response.statusCode)
    }

    private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard request.url?.scheme == "https", request.url?.host == task.originalRequest?.url?.host,
                  request.url?.port == task.originalRequest?.url?.port else { completionHandler(nil); return }
            completionHandler(request)
        }
    }
}
