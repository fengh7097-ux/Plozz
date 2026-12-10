import CoreModels
import CoreSecureStore
import MetadataKit

package enum HouseholdMetadataRuntime {
    private static let keys = TMDBUserKeyStore(
        secureStore: KeychainStore(service: "com.plozz.app.household")
    )

    package static func providerConfig() -> MetadataProviderConfig {
        MetadataProviderConfig.resolved().withUserToken(keys.load())
    }
}

public extension DetailMetadataResolver {
    /// Read the same household settings and credential as the share pipeline on each open.
    static let household = DetailMetadataResolver(providerConfig: { HouseholdMetadataRuntime.providerConfig() })
}
