import CoreModels
import CryptoKit
import Foundation

/// An explicitly selected catalog root on a connected cloud account. The original account and its
/// rotating credentials remain independent of this device-local selection.
public struct GuangyaLibraryMount: Codable, Equatable, Sendable {
    public enum Content: String, Codable, Equatable, Sendable {
        case movies
        case tvShows
    }

    public let folderID: String
    public let title: String
    public let content: Content
    public let parentTitle: String?

    public init(folderID: String, title: String, content: Content, parentTitle: String? = nil) {
        self.folderID = folderID
        self.title = title
        self.content = content
        self.parentTitle = parentTitle
    }

    public func catalogKey(accountID: String) -> String {
        let digest = SHA256.hash(data: Data([accountID, folderID, content.rawValue].joined(separator: "\0").utf8))
        return "guangya-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    public func library(accountID: String) -> MediaLibrary {
        MediaLibrary(
            id: "guangya-library:" + catalogKey(accountID: accountID),
            title: title,
            kind: content == .movies ? .movie : .series,
            sourceAccountID: accountID
        )
    }

    var configuration: MediaShareLibraryConfiguration {
        MediaShareLibraryConfiguration(name: title, contentType: content == .movies ? .movies : .tvShows)
    }

    var mountedSeriesRoot: String? {
        guard content == .tvShows, let parentTitle else { return nil }
        return parentTitle + "/" + title
    }

    private static let lock = NSLock()

    public static func loadAll(accountID: String) -> [Self] {
        lock.withLock { read(accountID) }
    }

    private static func read(_ accountID: String) -> [Self] {
        guard let data = UserDefaults.standard.data(forKey: key(accountID)) else { return [] }
        let decoder = JSONDecoder()
        if let mounts = try? decoder.decode([Self].self, from: data) { return mounts }
        // Previous releases persisted a single, explicitly selected folder.
        return (try? decoder.decode(Self.self, from: data)).map { [$0] } ?? []
    }

    /// Reclassifying a folder replaces its index. Other selected folders keep theirs.
    @discardableResult
    static func upsert(_ mount: Self, accountID: String) throws -> Self? {
        try upsert([mount], accountID: accountID).first
    }

    static func upsert(_ selection: [Self], accountID: String) throws -> [Self] {
        try lock.withLock {
            var mounts = read(accountID)
            var replaced: [Self] = []
            for mount in selection {
                if let index = mounts.firstIndex(where: { $0.folderID == mount.folderID }) {
                    replaced.append(mounts[index])
                    mounts[index] = mount
                } else {
                    mounts.append(mount)
                }
            }
            UserDefaults.standard.set(try JSONEncoder().encode(mounts), forKey: key(accountID))
            return replaced
        }
    }

    static func remove(_ mount: Self, accountID: String) throws {
        try lock.withLock {
            var mounts = read(accountID)
            guard let index = mounts.firstIndex(of: mount) else { throw AppError.notFound }
            mounts.remove(at: index)
            UserDefaults.standard.set(try JSONEncoder().encode(mounts), forKey: key(accountID))
        }
    }

    public static func removeAll(accountID: String) -> [Self] {
        lock.withLock {
            let previous = read(accountID)
            UserDefaults.standard.removeObject(forKey: key(accountID))
            return previous
        }
    }

    private static func key(_ accountID: String) -> String { "guangya.libraryMount." + accountID }
}
