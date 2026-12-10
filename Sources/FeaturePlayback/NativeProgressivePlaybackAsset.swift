#if canImport(AVFoundation)
import AVFoundation
import CoreModels

/// A host-provided resource loader for one seekable HTTP file. Keeps the native
/// player independent of the transport and retains the delegate until teardown.
@MainActor
public final class NativeProgressivePlaybackAsset {
    public let asset: AVURLAsset
    public var diskReadAhead: EngineDiskReadAhead? { readAheadStatus() }
    public var sourceDownloadByteCount: Int64? { bytesReceived() }

    private let readAheadStatus: @MainActor () -> EngineDiskReadAhead?
    private let bytesReceived: @MainActor () -> Int64?
    private let closeLoader: @MainActor () -> Void

    public init(
        asset: AVURLAsset, diskReadAhead: @escaping @MainActor () -> EngineDiskReadAhead?,
        bytesReceived: @escaping @MainActor () -> Int64?,
        close: @escaping @MainActor () -> Void
    ) {
        self.asset = asset
        readAheadStatus = diskReadAhead
        self.bytesReceived = bytesReceived
        closeLoader = close
    }

    public func close() { closeLoader() }
}

public typealias NativeProgressivePlaybackAssetLoader = @MainActor (
    ResolvedHTTPPlayback, MediaFormatHint, String?
) async -> NativeProgressivePlaybackAsset?
#endif
