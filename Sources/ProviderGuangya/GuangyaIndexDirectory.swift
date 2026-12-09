import Foundation
import MediaTransportCore

/// Translates the cloud API's parent IDs to the relative paths used to classify
/// titles. Directory IDs cached here are only a shortcut for the current walk.
actor GuangyaIndexDirectory {
    private let rootID: String
    private let fetchPage: @Sendable (String, Int) async throws -> DrivePage
    private var directoryIDs: [String: String] = [:]

    init(rootID: String, fetchPage: @escaping @Sendable (String, Int) async throws -> DrivePage) {
        self.rootID = rootID
        self.fetchPage = fetchPage
    }

    func list(_ path: String) async throws -> [RemoteFileEntry] {
        let parentID = try await resolveDirectory(path)
        let children = try await fetchChildren(parentID)
        if path.isEmpty {
            directoryIDs.removeAll(keepingCapacity: true)
        }
        return try children.map { file in
            let relativePath = path.isEmpty ? file.name : path + "/" + file.name
            if file.isDirectory {
                directoryIDs[relativePath] = file.id
            }
            return try RemoteFileEntry(
                relativePath: relativePath,
                kind: file.isDirectory ? .directory : .file,
                size: file.isDirectory ? nil : file.size,
                stableFileID: file.id
            )
        }
    }

    private func resolveDirectory(_ path: String) async throws -> String {
        if path.isEmpty { return rootID }
        if let id = directoryIDs[path] { return id }
        // A resumed walk can start at a persisted descendant before it lists root.
        var id = rootID
        var relativePath = ""
        for component in path.split(separator: "/") {
            relativePath += (relativePath.isEmpty ? "" : "/") + String(component)
            let parent = try await fetchChildren(id)
            guard let child = parent.first(where: { $0.name == String(component) && $0.isDirectory }) else {
                throw MediaTransportError.sourceChanged(reason: "indexed cloud directory is missing")
            }
            id = child.id
            directoryIDs[relativePath] = id
        }
        return id
    }

    private func fetchChildren(_ parentID: String) async throws -> [DriveFile] {
        var files: [DriveFile] = []
        var seenIDs = Set<String>()
        var seenNames = Set<String>()
        for index in 0..<100_000 {
            try Task.checkCancellation()
            let page = try await fetchPage(parentID, index)
            try Task.checkCancellation()
            if page.hasMore && page.files.isEmpty {
                throw MediaTransportError.protocolViolation(reason: "cloud directory pagination did not advance")
            }
            for file in page.files {
                guard !file.name.isEmpty, file.name != ".", file.name != "..",
                      !file.id.isEmpty, file.id == file.id.trimmingCharacters(in: .whitespacesAndNewlines),
                      !file.name.contains("/"), !file.name.contains("\\"), !file.name.contains("\0"),
                      seenIDs.insert(file.id).inserted,
                      seenNames.insert(file.name).inserted else {
                    throw MediaTransportError.protocolViolation(reason: "ambiguous cloud directory entry")
                }
                files.append(file)
            }
            if !page.hasMore { return files }
        }
        throw MediaTransportError.protocolViolation(reason: "cloud directory pagination exceeded its limit")
    }
}
