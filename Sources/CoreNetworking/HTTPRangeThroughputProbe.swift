#if canImport(Darwin)
import CoreModels
import Foundation

/// A foreground comparison of raw receipt and the same ranges staged to disk.
public enum HTTPRangeThroughputProbe {
    public enum Failure: Error, Equatable {
        case httpStatus(Int)
        case invalidRange
        case shortRead
        case storage
    }

    public struct Measurement: Sendable {
        public let bytes: Int64
        public let seconds: Double
        public let completedRanges: Int
        public let firstByteMilliseconds: Int?
        public let bodyMilliseconds: Int?
        public let writeMilliseconds: Int
        public let transport: String

        public var megabytesPerSecond: Double { Double(bytes) / max(seconds, 0.001) / 1_000_000 }

        fileprivate var report: String {
            let throughput = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), megabytesPerSecond)
            return "mb_s=\(throughput) bytes=\(bytes) elapsed_ms=\(Int(seconds * 1000)) ranges=\(completedRanges)"
                + " first_byte_ms_p50=\(firstByteMilliseconds.map(String.init) ?? "unknown")"
                + " body_ms_p50=\(bodyMilliseconds.map(String.init) ?? "unknown")"
                + " write_ms=\(writeMilliseconds) transport=\(transport)"
        }
    }

    public struct Comparison: Sendable {
        public let offset: Int64
        public let receiveOnly: Measurement
        public let receiveAndWrite: Measurement

        /// Contains timing and transport flags only. Signed URLs and ETags stay private to the run.
        public var report: String {
            "format=plozz-range-throughput-1 offset=\(offset) lane_limit=4"
                + "\nreceive \(receiveOnly.report)\nstage \(receiveAndWrite.report)"
        }
    }

    public static func compare(_ source: ResolvedHTTPPlayback) async throws -> Comparison {
        try await compare(source, configuration: .ephemeral, rangeBytes: 8 << 20,
                          rangeCount: 24, preferredOffset: 256 << 20)
    }

    static func compare(
        _ source: ResolvedHTTPPlayback, configuration: URLSessionConfiguration,
        rangeBytes: Int64, rangeCount: Int, preferredOffset: Int64
    ) async throws -> Comparison {
        guard source.url.scheme?.lowercased() == "https", source.url.host != nil,
              source.url.user == nil, source.url.password == nil,
              (1...(8 << 20)).contains(rangeBytes), (1...24).contains(rangeCount),
              preferredOffset >= 0 else { throw Failure.invalidRange }
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let initial = try await transfer(0..<1, source: source, expected: nil, session: session, staging: nil)
        let identity = initial.identity
        let span = min(identity.size, rangeBytes * Int64(rangeCount))
        let offset = min(preferredOffset, identity.size - span)
        let end = offset + span
        let ranges = (0..<rangeCount).compactMap { index -> Range<Int64>? in
            let distance = Int64(index) * rangeBytes
            guard distance < span else { return nil }
            let lower = offset + distance
            return lower..<(lower + min(rangeBytes, end - lower))
        }
        let receiveOnly = try await measure(ranges, source: source, identity: identity, session: session, staging: nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "plozz-range-probe-\(UUID().uuidString)", isDirectory: true
        )
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        catch { throw Failure.storage }
        defer { try? FileManager.default.removeItem(at: directory) }
        let receiveAndWrite = try await measure(
            ranges, source: source, identity: identity, session: session, staging: directory
        )
        return Comparison(offset: offset, receiveOnly: receiveOnly, receiveAndWrite: receiveAndWrite)
    }

    private struct Identity: Equatable, Sendable {
        let url: URL
        let size: Int64
        let tag: String
    }

    private struct Sample: Sendable {
        let identity: Identity
        let bytes: Int64
        let firstByteMilliseconds: Int?
        let bodyMilliseconds: Int?
        let writeNanoseconds: UInt64
        let transport: String?
    }

    private static func measure(
        _ ranges: [Range<Int64>], source: ResolvedHTTPPlayback, identity: Identity,
        session: URLSession, staging: URL?
    ) async throws -> Measurement {
        let started = DispatchTime.now()
        let samples = try await withThrowingTaskGroup(of: Sample.self) { group in
            var remaining = ranges.makeIterator()
            for range in ranges.prefix(4) {
                _ = remaining.next()
                group.addTask { try await transfer(range, source: source, expected: identity, session: session, staging: staging) }
            }
            var collected: [Sample] = []
            for try await sample in group {
                try Task.checkCancellation()
                collected.append(sample)
                if let range = remaining.next() {
                    group.addTask { try await transfer(range, source: source, expected: identity, session: session, staging: staging) }
                }
            }
            return collected
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
        let transports = Set(samples.compactMap(\.transport)).sorted()
        return Measurement(
            bytes: samples.reduce(0) { $0 + $1.bytes }, seconds: seconds, completedRanges: samples.count,
            firstByteMilliseconds: median(samples.compactMap(\.firstByteMilliseconds)),
            bodyMilliseconds: median(samples.compactMap(\.bodyMilliseconds)),
            writeMilliseconds: Int(samples.reduce(UInt64(0)) { $0 + $1.writeNanoseconds } / 1_000_000),
            transport: transports.isEmpty ? "unknown" : transports.joined(separator: ",")
        )
    }

    private static func median(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    private static func transfer(
        _ range: Range<Int64>, source: ResolvedHTTPPlayback, expected: Identity?,
        session: URLSession, staging: URL?
    ) async throws -> Sample {
        try Task.checkCancellation()
        var request = URLRequest(url: expected?.url ?? source.url)
        for (name, value) in source.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        request.setValue(expected?.tag, forHTTPHeaderField: "If-Match")
        let (stream, output) = AsyncThrowingStream<Sample, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let receiver = Receiver(range: range, expected: expected, sourceURL: source.url,
                                staging: staging, output: output)
        let task = session.dataTask(with: request)
        task.delegate = receiver
        output.onTermination = { [weak task] reason in
            if case .cancelled = reason { task?.cancel() }
        }
        task.resume()
        for try await sample in stream {
            try Task.checkCancellation()
            return sample
        }
        throw CancellationError()
    }

    /// Each request's state is confined to the session's serial delegate queue.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let range: Range<Int64>
        let expected: Identity?
        let redirects: SameOriginHTTPRedirectDelegate
        let staging: URL?
        let output: AsyncThrowingStream<Sample, Error>.Continuation
        var identity: Identity?
        var failure: Failure?
        var bytes: Int64 = 0
        var file: URL?
        var handle: FileHandle?
        var writeNanoseconds: UInt64 = 0
        var firstByteMilliseconds: Int?
        var bodyMilliseconds: Int?
        var transport: String?

        init(range: Range<Int64>, expected: Identity?, sourceURL: URL, staging: URL?,
             output: AsyncThrowingStream<Sample, Error>.Continuation) {
            self.range = range
            self.expected = expected
            redirects = SameOriginHTTPRedirectDelegate(url: sourceURL)
            self.staging = staging
            self.output = output
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(redirects.allowedRequest(request))
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            do {
                identity = try validated(response)
                if let staging {
                    let url = staging.appendingPathComponent(UUID().uuidString)
                    file = url
                    guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Failure.storage }
                    do { handle = try FileHandle(forWritingTo: url) }
                    catch { throw Failure.storage }
                }
                completionHandler(.allow)
            } catch {
                failure = (error as? Failure) ?? .invalidRange
                completionHandler(.cancel)
            }
        }

        private func validated(_ response: URLResponse) throws -> Identity {
            guard let http = response as? HTTPURLResponse, let url = http.url else { throw Failure.invalidRange }
            guard http.statusCode == 206 else { throw Failure.httpStatus(http.statusCode) }
            let length = Int64(range.count)
            let prefix = "bytes \(range.lowerBound)-\(range.upperBound - 1)/"
            guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                  contentRange.lowercased().hasPrefix(prefix),
                  let size = Int64(contentRange.dropFirst(prefix.count)), size >= range.upperBound,
                  let tag = http.value(forHTTPHeaderField: "ETag"), !tag.hasPrefix("W/"),
                  HTTPURLResponse.validRevalidationTag(tag),
                  response.expectedContentLength < 0 || response.expectedContentLength == length,
                  (http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity") == "identity"
            else { throw Failure.invalidRange }
            let received = Identity(url: url, size: size, tag: tag)
            guard expected == nil || received == expected else { throw Failure.invalidRange }
            return received
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let count = Int64(data.count)
            guard failure == nil, count <= Int64(range.count) - bytes else {
                failure = failure ?? .invalidRange
                dataTask.cancel()
                return
            }
            if let handle {
                let started = DispatchTime.now().uptimeNanoseconds
                do { try handle.write(contentsOf: data) }
                catch {
                    failure = .storage
                    dataTask.cancel()
                    return
                }
                writeNanoseconds += DispatchTime.now().uptimeNanoseconds - started
            }
            bytes += count
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let transaction = metrics.transactionMetrics.last else { return }
            firstByteMilliseconds = elapsed(from: transaction.requestEndDate, to: transaction.responseStartDate)
            bodyMilliseconds = elapsed(from: transaction.responseStartDate, to: transaction.responseEndDate)
            let name = transaction.networkProtocolName ?? "unknown"
            let label = ["http/1.1", "h2", "h3"].contains(name) ? name : "unknown"
            transport = "\(label)/cellular:\(transaction.isCellular)/constrained:\(transaction.isConstrained)"
                + "/proxy:\(transaction.isProxyConnection)"
        }

        private func elapsed(from start: Date?, to end: Date?) -> Int? {
            guard let start, let end, end >= start else { return nil }
            return Int((end.timeIntervalSince(start) * 1000).rounded())
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            do { try handle?.close() }
            catch { failure = .storage }
            if let file { try? FileManager.default.removeItem(at: file) }
            if let failure {
                output.finish(throwing: failure)
            } else if let error {
                output.finish(throwing: error)
            } else if let identity, bytes == Int64(range.count) {
                output.yield(Sample(identity: identity, bytes: bytes, firstByteMilliseconds: firstByteMilliseconds,
                                    bodyMilliseconds: bodyMilliseconds, writeNanoseconds: writeNanoseconds,
                                    transport: transport))
                output.finish()
            } else {
                output.finish(throwing: Failure.shortRead)
            }
        }
    }
}
#endif
