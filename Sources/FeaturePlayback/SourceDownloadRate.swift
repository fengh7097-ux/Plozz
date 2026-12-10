import Foundation

/// Origin bytes per wall-clock second, including idle time and paused video.
struct SourceDownloadRate {
    private var previous: (bytes: Int64, time: TimeInterval)?
    private(set) var bytesPerSecond: Double?

    mutating func sample(bytes: Int64?, at time: TimeInterval) -> Double? {
        guard let bytes, bytes >= 0 else {
            previous = nil
            bytesPerSecond = nil
            return nil
        }
        if let previous, bytes >= previous.bytes {
            let interval = time - previous.time
            if (0..<1).contains(interval) { return bytesPerSecond }
            bytesPerSecond = (1...3).contains(interval)
                ? Double(bytes - previous.bytes) / interval
                : nil
        } else {
            bytesPerSecond = nil
        }
        previous = (bytes, time)
        return bytesPerSecond
    }
}
