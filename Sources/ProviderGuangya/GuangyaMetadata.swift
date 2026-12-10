import CoreModels
import CryptoKit
import Foundation
import MetadataKit
import ProviderShare

/// A confirmed match belongs to one device-local mounted title. Its key stays
/// constant when a scan refreshes inventory or automatic enrichment results.
struct GuangyaManualMetadataStore {
    var defaults: UserDefaults = .standard
    private static let lock = NSLock()

    func match(catalogKey: String, itemID: String) -> MediaItem? {
        guard let data = matches(catalogKey)[itemID] ?? defaults.data(forKey: legacyKey(catalogKey, itemID)) else {
            return nil
        }
        return try? JSONDecoder().decode(MediaItem.self, from: data)
    }

    func itemIDs(matching query: LibrarySearchQuery, catalogKey: String) -> [String] {
        matches(catalogKey).compactMap { id, data in
            guard let item = try? JSONDecoder().decode(MediaItem.self, from: data),
                  query.matchesWholeDisplayTitle(item) else { return nil }
            return id
        }.sorted()
    }

    func save(_ match: MediaItem, catalogKey: String, itemID: String) throws {
        let data = try JSONEncoder().encode(match)
        Self.lock.withLock {
            var records = matches(catalogKey)
            records[itemID] = data
            defaults.set(records, forKey: scopedKey(catalogKey))
        }
    }

    private func matches(_ catalogKey: String) -> [String: Data] {
        defaults.dictionary(forKey: scopedKey(catalogKey)) as? [String: Data] ?? [:]
    }

    private func scopedKey(_ catalogKey: String) -> String {
        "guangya.manualTMDbByCatalog." + catalogKey
    }

    private func legacyKey(_ catalogKey: String, _ itemID: String) -> String {
        let digest = SHA256.hash(data: Data([catalogKey, itemID].joined(separator: "\0").utf8))
        return "guangya.manualTMDb." + digest.map { String(format: "%02x", $0) }.joined()
    }
}

enum GuangyaMetadataPresentation {
    static func applying(_ match: MediaItem, to item: MediaItem) -> MediaItem {
        guard match.kind == item.kind, match.providerID(.tmdb) != nil else { return item }
        var copy = replacingDetails(of: item, from: match)
        let attribution = match.metadataProvenance[.title] ?? MetadataAttribution(source: .tmdb)
        if match.overview != nil { copy.metadataProvenance[.overview] = attribution }
        if match.posterURL != nil { copy.metadataProvenance[.posterURL] = attribution }
        if match.backdropURL != nil { copy.metadataProvenance[.backdropURL] = attribution }
        for key in match.providerIDs.keys {
            copy.metadataProvenance[.providerID(key)] = attribution
        }
        return copy
    }

    static func withholdingUnverifiedDetails(_ item: MediaItem) -> MediaItem {
        let local = MediaItem(id: item.id, title: item.title, kind: item.kind, productionYear: item.productionYear)
        var copy = replacingDetails(of: item, from: local)
        copy.allowsTitleBasedMetadataMatching = false
        return copy
    }

    private static func replacingDetails(of item: MediaItem, from match: MediaItem) -> MediaItem {
        var copy = item
        copy.title = match.title
        copy.originalTitle = match.originalTitle
        copy.originalLanguage = match.originalLanguage
        copy.overview = match.overview
        copy.productionYear = match.productionYear
        copy.releaseDate = match.releaseDate
        copy.posterURL = match.posterURL
        copy.seriesPosterURL = match.seriesPosterURL
        copy.seriesSynopsis = match.seriesSynopsis
        copy.backdropURL = match.backdropURL
        copy.heroBackdropURL = match.heroBackdropURL
        copy.logoURL = match.logoURL
        copy.fallbackArtworkURL = match.fallbackArtworkURL
        copy.artworkSelections = match.artworkSelections
        copy.genres = match.genres
        copy.people = match.people
        copy.studios = match.studios
        copy.tags = match.tags
        copy.taglines = match.taglines
        copy.ratings = match.ratings
        copy.runtime = match.runtime
        copy.officialRating = match.officialRating
        copy.familyGuidance = match.familyGuidance
        copy.seriesStatus = match.seriesStatus
        copy.catalogSeasonCount = match.catalogSeasonCount
        copy.catalogEpisodeCount = match.catalogEpisodeCount
        copy.providerIDs = match.providerIDs
        copy.metadataProvenance = match.metadataProvenance
        return copy
    }

    static func seasonTitle(_ season: Int, language: String) -> String {
        let locale = Locale(identifier: language)
        guard locale.language.languageCode?.identifier == "zh" else {
            return season == 0 ? String(localized: "Specials", locale: locale)
                : String(localized: "Season \(season)", locale: locale)
        }
        if season == 0 {
            let traditional = locale.language.script?.identifier == "Hant"
                || ["TW", "HK", "MO"].contains(locale.region?.identifier ?? "")
            return traditional ? "特別篇" : "特别篇"  // l10n:content — scoped Chinese season label
        }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .spellOut
        let number = formatter.string(from: NSNumber(value: season)) ?? String(season)
        return "第\(number)季"  // l10n:content — scoped Chinese season-number format
    }

    static func applyingParent(_ series: MediaItem, to item: MediaItem, corrected: Bool) -> MediaItem {
        var copy = item
        copy.parentTitle = series.title
        if corrected {
            copy.providerIDs = [:]
            copy.overview = nil
            copy.people = []
            copy.posterURL = nil
            copy.backdropURL = nil
            copy.metadataProvenance = MetadataProvenance()
            copy.artworkSelections = []
        }
        copy.seriesPosterURL = series.posterURL
        copy.fallbackArtworkURL = series.backdropURL
        copy.logoURL = series.logoURL
        for namespace in [ProviderIDNamespace.tmdb, .imdb, .tvdb] {
            if let id = series.providerID(namespace) {
                copy.providerIDs["Series" + namespace.canonicalKey] = id
            }
        }
        return copy
    }

    static func applying(
        _ metadata: TMDbMetadataProvider.SeasonEpisode, seriesID: Int, to item: MediaItem
    ) -> MediaItem {
        guard let season = item.seasonNumber, let episode = item.episodeNumber else { return item }
        var copy = item
        let attribution = MetadataAttribution(
            source: .tmdb,
            sourceURL: URL(string: "https://www.themoviedb.org/tv/\(seriesID)/season/\(season)/episode/\(episode)")
        )
        if let title = metadata.title {
            copy.title = title
            copy.metadataProvenance[.title] = attribution
        }
        if let overview = metadata.overview {
            copy.overview = overview
            copy.metadataProvenance[.overview] = attribution
        }
        if let still = metadata.stillURL {
            copy.posterURL = still
            copy.backdropURL = still
            copy.metadataProvenance[.episodeThumbnail] = attribution
        }
        copy.providerIDs["Tmdb"] = String(metadata.id)
        copy.providerIDs["SeriesTmdb"] = String(seriesID)
        copy.metadataProvenance[.providerID("tmdb")] = attribution
        return copy
    }

    private struct EpisodeCoordinate: Hashable {
        let seriesID: String?
        let season: Int?
        let episode: Int

        init?(_ item: MediaItem) {
            guard item.kind == .episode, let episode = item.episodeNumber else { return nil }
            self.seriesID = item.seriesID
            self.season = item.seasonNumber
            self.episode = episode
        }
    }

    static func episodeCards(_ rows: [MediaItem]) -> [MediaItem] {
        let episodes = Dictionary(grouping: rows) { EpisodeCoordinate($0) }
        var seen = Set<EpisodeCoordinate>()
        return rows.compactMap { row in
            guard let coordinate = EpisodeCoordinate(row) else { return row }
            guard seen.insert(coordinate).inserted else { return nil }
            return withEpisodeVersions(row, candidates: episodes[coordinate] ?? [row])
        }
    }

    static func isSameEpisode(_ item: MediaItem, as other: MediaItem) -> Bool {
        guard let coordinate = EpisodeCoordinate(item) else { return false }
        return coordinate == EpisodeCoordinate(other)
    }

    static func withEpisodeVersions(_ item: MediaItem, candidates: [MediaItem]) -> MediaItem {
        let versions = candidates.filter { isSameEpisode($0, as: item) }.compactMap { row -> MediaVersion? in
            guard let path = ShareCatalogID.relPath(forFileID: row.id) else { return nil }
            let file = (path as NSString).lastPathComponent
            return MediaVersion(
                id: path, fileName: file, sizeBytes: row.mediaInfo?.fileSizeBytes, isDefault: row.id == item.id,
                container: (file as NSString).pathExtension.lowercased()
            )
        }
        guard versions.count > 1 else { return item }
        var copy = item
        copy.versions = versions
        return copy
    }
}
