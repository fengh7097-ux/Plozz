#if canImport(AVFoundation)
import AVFoundation
import CoreModels

/// A host-provided resource loader for one seekable HTTP file. Keeps the native
/// player independent of the transport and retains the delegate until teardown.
@MainActor
public final class NativeProgressivePlaybackAsset {
    public let asset: AVURLAsset
    public var diskReadAhead: EngineDiskReadAhead? { readAheadStatus() }

    private let readAheadStatus: @MainActor () -> EngineDiskReadAhead?
    private let closeLoader: @MainActor () -> Void

    public init(
        asset: AVURLAsset, diskReadAhead: @escaping @MainActor () -> EngineDiskReadAhead?,
        close: @escaping @MainActor () -> Void
    ) {
        self.asset = asset
        readAheadStatus = diskReadAhead
        closeLoader = close
    }

    public func close() { closeLoader() }
}

public typealias NativeProgressivePlaybackAssetLoader = @MainActor (
    ResolvedHTTPPlayback, MediaFormatHint
) async -> NativeProgressivePlaybackAsset?
#endif
