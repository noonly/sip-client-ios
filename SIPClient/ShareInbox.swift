import Foundation

enum ShareInbox {
    static let group = "group.win.amazonberry.sipclient"
    static let maxBytes = 10 * 1024 * 1024

    static func folder() throws -> URL {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return container.appendingPathComponent("SharedPhotos", isDirectory: true)
    }

    static func pending() throws -> [URL] {
        let root = try folder()
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let batches = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try batches.flatMap { batch in
            guard try batch.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return [URL]() }
            return try FileManager.default.contentsOfDirectory(
                at: batch, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles
            ).filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }

    static func remove(_ photo: URL) throws {
        let manager = FileManager.default
        try manager.removeItem(at: photo)
        let batch = photo.deletingLastPathComponent()
        if try manager.contentsOfDirectory(atPath: batch.path).isEmpty { try manager.removeItem(at: batch) }
    }
}
