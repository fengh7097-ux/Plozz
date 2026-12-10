#if os(iOS)
import AetherEngine
import CoreModels
import FeaturePlayback

public enum PlozzigenNativeHTTPPlayback {
    @MainActor
    public static func open(_ source: ResolvedHTTPPlayback, hint: MediaFormatHint) async -> NativeProgressivePlaybackAsset? {
        guard let loader = await NativeHTTPPlaybackAsset.open(
            url: source.url, headers: source.headers, diskReadAheadBytes: DiskReadAheadLimit.load().byteCount,
            filenameExtensionHint: hint.container?.split(separator: ",").first.map(String.init),
            mimeTypeHint: hint.mimeType
        ) else { return nil }
        return NativeProgressivePlaybackAsset(
            asset: loader.asset,
            diskReadAhead: {
                guard let status = loader.diskReadAheadStatus else { return nil }
                // AVFoundation has no source-byte to presentation-time mapping for this asset.
                return EngineDiskReadAhead(
                    residentBytes: status.residentBytes, effectiveBudgetBytes: status.effectiveBudgetBytes,
                    aheadBytes: status.aheadBytes, activeRequests: status.activeRequests,
                    receivedBytes: status.receivedBytes, isRecovering: status.isRecovering
                )
            },
            close: { loader.close() }
        )
    }
}
#endif
