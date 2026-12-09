import CoreModels
import CryptoKit
import Foundation

/// One catalog root per connected cloud account. The original account and its
/// rotating credentials remain independent of this device-local selection.
public struct GuangyaLibraryMount: Codable, Equatable, Sendable {
    public enum Content: String, Codable, Equatable, Sendable {
        case movies
        case tvShows
    }

    public let folderID: String
    public let title: String
    public let content: Content

    public init(folderID: String, title: String, content: Content) {
        self.folderID = folderID
        self.title = title
        self.content = content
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

    public static func load(accountID: String) -> Self? {
        guard let data = UserDefaults.standard.data(forKey: key(accountID)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    public static func save(_ mount: Self?, accountID: String) throws {
        if let mount {
            UserDefaults.standard.set(try JSONEncoder().encode(mount), forKey: key(accountID))
        } else {
            UserDefaults.standard.removeObject(forKey: key(accountID))
        }
    }

    private static func key(_ accountID: String) -> String { "guangya.libraryMount." + accountID }
}
