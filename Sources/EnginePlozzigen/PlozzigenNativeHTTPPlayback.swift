#if os(iOS)
import AetherEngine
import CoreModels
import FeaturePlayback
import Foundation

public enum PlozzigenNativeHTTPPlayback {
    @MainActor
    public static func open(
        _ source: ResolvedHTTPPlayback, hint: MediaFormatHint, retentionID: String?
    ) async -> NativeProgressivePlaybackAsset? {
        let diagnostics = SourceDiskReadAheadDiagnostics()
        guard let loader = await NativeHTTPPlaybackAsset.open(
            url: source.url, headers: source.headers, diskReadAheadBytes: DiskReadAheadLimit.load().byteCount,
            sourceDiskReadAheadRetentionID: retentionID,
            filenameExtensionHint: hint.container?.split(separator: ",").first.map(String.init),
            mimeTypeHint: hint.mimeType,
            sourceDiagnosticsContext: .init(playbackID: UUID(), attemptID: UUID(), diskReadAheadDiagnostics: diagnostics)
        ) else { return nil }
        return NativeProgressivePlaybackAsset(
            asset: loader.asset,
            diskReadAhead: {
                guard let status = loader.diskReadAheadStatus else { return nil }
                // AVFoundation has no source-byte to presentation-time mapping for this asset.
                return EngineDiskReadAhead(
                    residentBytes: status.residentBytes, effectiveBudgetBytes: status.effectiveBudgetBytes,
                    aheadBytes: status.aheadBytes, activeRequests: status.activeRequests,
                    receivedBytes: status.receivedBytes, isRecovering: status.isRecovering,
                    requestLimit: status.requestLimit, receivingRequests: status.receivingRequests,
                    stagedBytes: status.stagedBytes
                )
            },
            bytesReceived: { loader.sourceBytesReceived },
            sourceRangeDiagnosticReport: { diagnostics.report() },
            close: { loader.close() }
        )
    }
}
#endif
