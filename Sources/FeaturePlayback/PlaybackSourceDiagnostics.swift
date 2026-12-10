#if os(iOS)
import CoreModels
import Foundation

@MainActor
public enum PlaybackSourceDiagnostics {
    private static var last: (startedAt: TimeInterval, report: String)?

    /// The latest playback attempt captured before its engine was torn down.
    public static func lastReport() -> String? { last?.report }

    static func preserve(_ report: String, startedAt: TimeInterval) {
        guard startedAt >= (last?.startedAt ?? 0) else { return }
        last = (startedAt, report)
    }

    static func report(
        provider: ProviderKind, engineKind: PlaybackEngineKind, phase: String,
        engine: any VideoEngine
    ) -> String {
        let telemetry = engine.liveTelemetry
        let statistics = telemetry?.statistics
        let disk = engine.diskReadAhead
        func integer<T: BinaryInteger>(_ value: T?) -> String { value.map { String($0) } ?? "unknown" }
        func decimal(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "unknown" }
            return String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        var lines = [
            "format=plozz-playback-source-1",
            "provider=\(provider.rawValue) engine=\(engineKind.rawValue) route=\(engine.diagnosticRoute?.rawValue ?? "unknown") phase=\(phase)",
            "pipeline position_s=\(decimal(engine.currentTime)) buffered_position_s=\(decimal(engine.bufferedPosition))"
                + " engine_ahead_s=\(decimal(telemetry?.bufferedSecondsAhead))"
                + " fps=\(decimal(telemetry?.observedFps)) dropped_frames=\(integer(telemetry?.droppedFrameCount))"
                + " bitrate_bps=\(decimal(telemetry?.observedBitrate))",
            "pipeline source_bytes=\(integer(engine.sourceDownloadByteCount ?? statistics?.sourceBytes))"
                + " muxed_bytes=\(integer(statistics?.muxedBytes)) served_bytes=\(integer(statistics?.servedBytes))"
                + " bridge_bytes=\(integer(statistics?.audioBridgeBytes)) producer_restarts=\(integer(statistics?.producerRestarts))"
                + " rss_bytes=\(integer(statistics?.residentMemoryBytes))",
        ]
        if let disk {
            lines.append("range_window contiguous_ahead_bytes=\(disk.aheadBytes) resident_bytes=\(disk.residentBytes)"
                + " effective_budget_bytes=\(disk.effectiveBudgetBytes) staged_bytes=\(integer(disk.stagedBytes))"
                + " in_flight=\(disk.activeRequests) receiving_last_second=\(integer(disk.receivingRequests))"
                + " request_limit=\(integer(disk.requestLimit)) wire_bytes=\(integer(disk.receivedBytes))"
                + " recovering=\(disk.isRecovering)")
        } else {
            lines.append("range_window=unavailable")
        }
        if let history = engine.sourceRangeDiagnosticReport { lines.append(history) }
        return lines.joined(separator: "\n")
    }
}
#endif
