import CoreModels
import Foundation

public struct ExternalTitleMetadata: Sendable, Equatable {
    public var enrichment: MetadataEnrichment
    public var availability: ExternalTitleAvailability

    public init(
        enrichment: MetadataEnrichment,
        availability: ExternalTitleAvailability
    ) {
        self.enrichment = enrichment
        self.availability = availability
    }
}

/// Provider-independent rich metadata for a synthetic TMDb/Seerr/person-credit
/// item. It never resolves a playable source and never calls a media server.
public actor ExternalTitleMetadataResolver {
    public static let shared = ExternalTitleMetadataResolver()

    typealias AvailabilityLoader = @Sendable (TMDbAccess, MetadataQuery, String) async -> ExternalTitleAvailability

    private let pipeline: MetadataEnrichmentPipeline
    private let tmdbAccess: TMDbAccess
    private let fetchAvailability: AvailabilityLoader
    private static let loadTMDbAvailability: AvailabilityLoader = { access, query, region in
        await TMDbMetadataProvider(access: access).externalAvailability(for: query, regionCode: region)
    }
    private struct CachedAvailability {
        var value: ExternalTitleAvailability
        var expiresAt: Date
    }
    private var availabilityCache: [String: CachedAvailability] = [:]
    private var availabilityCacheOrder: [String] = []
    private var availabilityTasks:
        [String: Task<ExternalTitleAvailability, Never>] = [:]
    private static let availabilityCacheCapacity = 256

    public init(
        providerConfig: MetadataProviderConfig = .resolved(),
        tvdbConfig: TVDBConfig = .resolved(),
        enrichmentConfig: MetadataEnrichmentConfig = .resolved(),
        cache: ProviderResultCache = ProviderResultCache()
    ) {
        pipeline = ProductionMetadataProviders.makePipeline(
            providerConfig: providerConfig,
            tvdbConfig: tvdbConfig,
            enrichmentConfig: enrichmentConfig,
            cache: cache
        )
        tmdbAccess = providerConfig.tmdb
        fetchAvailability = Self.loadTMDbAvailability
    }

    init(
        pipeline: MetadataEnrichmentPipeline,
        tmdbAccess: TMDbAccess = .disabled,
        fetchAvailability: AvailabilityLoader? = nil
    ) {
        self.pipeline = pipeline
        self.tmdbAccess = tmdbAccess
        self.fetchAvailability = fetchAvailability ?? Self.loadTMDbAvailability
    }

    /// Home needs the same request identity as detail, not a second artwork or
    /// regional-availability load just to decide its primary action.
    public func tmdbID(for item: MediaItem) async -> String? {
        guard !Task.isCancelled,
              item.kind == .movie || item.kind == .series else { return nil }
        if let existing = item.providerID(.tmdb) {
            return Int(existing).map { $0 > 0 } == true ? existing : nil
        }
        guard item.allowsTitleBasedMetadataMatching else { return nil }
        let result = await pipeline.enrich(
            MetadataQuery(item).seriesScoped,
            present: Self.presentFields(in: item),
            requesting: [.providerID(ProviderIDNamespace.tmdb.canonicalKey)],
            tier: .foregroundFill
        )
        guard !Task.isCancelled,
              let value = result.externalIDs[ProviderIDNamespace.tmdb.canonicalKey]?.value,
              let numericID = Int(value), numericID > 0 else { return nil }
        return value
    }

    public func resolve(
        item: MediaItem,
        regionCode: String,
        language: String = "en"
    ) async -> ExternalTitleMetadata {
        let query = MetadataQuery(item).seriesScoped.forMetadataLanguage(language)
        var requested: Set<MetadataField> = [
            .overview,
            .genres,
            .taglines,
            .posterURL,
            .logoURL,
            .detailBackdrop,
            .cast,
            .directors,
            .writers,
            .producers,
            .composers,
            .studios,
            .providerID(ProviderIDNamespace.tmdb.canonicalKey),
            .providerID(ProviderIDNamespace.tvdb.canonicalKey),
            .providerID(ProviderIDNamespace.imdb.canonicalKey),
        ]
        requested.formUnion(DetailMetadataResolver.missingFields(in: item))
        let refreshable = DetailMetadataResolver.refreshableTextFields(in: item, isDiscoverySeed: true)
        requested.formUnion(refreshable)
        let present = Self.presentFields(in: item).subtracting(refreshable)
        async let enrichment = pipeline.enrich(
            query,
            present: present,
            requesting: requested,
            tier: .foregroundFill
        )
        async let availability = availability(
            for: item,
            regionCode: regionCode
        )
        return await ExternalTitleMetadata(
            enrichment: enrichment,
            availability: availability
        )
    }

    /// Availability-only fast path for the Home hero. The fronted slide does not
    /// need full detail enrichment, and the same region/title answer is shared
    /// with the detail page for the rest of the process lifetime.
    public func availability(
        for item: MediaItem,
        regionCode: String
    ) async -> ExternalTitleAvailability {
        await availability(for: item, regionCode: regionCode, tmdbAccess: tmdbAccess)
    }

    package func availability(
        for item: MediaItem,
        regionCode: String,
        tmdbAccess: TMDbAccess
    ) async -> ExternalTitleAvailability {
        let query = MetadataQuery(item).seriesScoped
        let region = regionCode.uppercased()
        let key = "\(tmdbAccess.availabilityCacheIdentity)|\(query.enrichmentCacheKey)|region:\(region)"
        if let cached = availabilityCache[key], cached.expiresAt > Date() {
            return cached.value
        }
        availabilityCache[key] = nil
        if let inFlight = availabilityTasks[key] {
            return await inFlight.value
        }
        let task = Task { [fetchAvailability] in
            await fetchAvailability(tmdbAccess, query, region)
        }
        availabilityTasks[key] = task
        let resolved = await task.value
        availabilityTasks[key] = nil
        guard resolved.releaseDatesAvailable != false else { return resolved }
        availabilityCache[key] = CachedAvailability(
            value: resolved,
            expiresAt: Date().addingTimeInterval(
                resolved.isEmpty ? 10 * 60 : 6 * 60 * 60
            )
        )
        availabilityCacheOrder.removeAll { $0 == key }
        availabilityCacheOrder.append(key)
        while availabilityCacheOrder.count > Self.availabilityCacheCapacity {
            availabilityCache.removeValue(
                forKey: availabilityCacheOrder.removeFirst()
            )
        }
        return resolved
    }

    private static func presentFields(in item: MediaItem) -> Set<MetadataField> {
        var fields = Set<MetadataField>()
        if item.overview?.isEmpty == false { fields.insert(.overview) }
        if !item.genres.isEmpty { fields.insert(.genres) }
        if !item.taglines.isEmpty { fields.insert(.taglines) }
        if item.posterURL != nil { fields.insert(.posterURL) }
        if item.logoURL != nil { fields.insert(.logoURL) }
        if item.backdropURL != nil || item.heroBackdropURL != nil {
            fields.insert(.detailBackdrop)
        }
        if !item.cast.isEmpty { fields.insert(.cast) }
        let roles = Set(item.people.compactMap { MediaCrewRole(kind: $0.kind) })
        if roles.contains(.director) { fields.insert(.directors) }
        if roles.contains(.writer) { fields.insert(.writers) }
        if !roles.isDisjoint(with: [.producer, .executiveProducer]) { fields.insert(.producers) }
        if !roles.isDisjoint(with: [.composer, .music]) { fields.insert(.composers) }
        if !item.studios.isEmpty { fields.insert(.studios) }
        if item.originalLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            fields.insert(.originalLanguage)
        }
        if item.seriesStatus != nil { fields.insert(.seriesStatus) }
        if (item.catalogSeasonCount ?? 0) > 0 { fields.insert(.catalogSeasonCount) }
        if (item.catalogEpisodeCount ?? 0) > 0 { fields.insert(.catalogEpisodeCount) }
        for key in item.providerIDs.keys {
            fields.insert(.providerID(key))
        }
        return fields
    }
}
