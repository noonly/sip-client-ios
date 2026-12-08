import CryptoKit
import Foundation

enum ShareInbox {
    static let group = "group.win.amazonberry.sipclient"
    static let maxBytes = 10 * 1024 * 1024

    struct Recipient: Codable, Identifiable {
        var id: String { number }
        let number: String
        let name: String
    }

    struct Session: Codable {
        let host: String
        let port: UInt16
        let user: String
        let recipients: [Recipient]

        var key: String { "photo-share:" + user + "@" + host.lowercased() + ":" + String(port) }

        func account() -> SIPAccount? {
            guard let group = ShareInbox.keychainGroup,
                  let password = SavedSIPPassword.load(for: key, accessGroup: group) else { return nil }
            return SIPAccount(host: host, port: port, user: user, password: password)
        }
    }

    struct SentPhoto: Codable {
        let id: UUID
        let recipient: String
        let sentAt: Date
        let status: Int
        let attachment: ChatAttachment
    }

    private static var keychainGroup: String? {
        Bundle.main.object(forInfoDictionaryKey: "SharedSIPKeychainGroup") as? String
    }

    private static func sessionURL() throws -> URL {
        try folder().deletingLastPathComponent().appendingPathComponent("PhotoShareSession.json")
    }

    static func currentSession() -> Session? {
        guard let url = try? sessionURL(), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    static func publish(_ account: SIPAccount, recipients: [Recipient]) {
        guard let group = keychainGroup, let url = try? sessionURL() else { return }
        let snapshot = Session(host: account.host, port: account.port, user: account.user, recipients: recipients)
        if let previous = currentSession(), previous.key != snapshot.key { clearSession() }
        guard SavedSIPPassword.save(account.password, for: snapshot.key, accessGroup: group) else { return }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }

    static func clearSession() {
        if let previous = currentSession(), let group = keychainGroup {
            SavedSIPPassword.remove(for: previous.key, accessGroup: group)
        }
        if let url = try? sessionURL() { try? FileManager.default.removeItem(at: url) }
    }

    static func sentFolder(_ account: SIPAccount) throws -> URL {
        let root = try folder().deletingLastPathComponent().appendingPathComponent("ShareOutbox", isDirectory: true)
        let key = "\(account.user)@\(account.host.lowercased()):\(account.port)"
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(name, isDirectory: true)
    }

    static func record(_ photo: SentPhoto, in folder: URL) throws {
        try JSONEncoder().encode(photo).write(
            to: folder.appendingPathComponent(photo.id.uuidString + ".json"),
            options: [.atomic, .completeFileProtection]
        )
    }

    static func sentPhotos(in folder: URL) -> [(URL, SentPhoto)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let photo = try? JSONDecoder().decode(SentPhoto.self, from: data) else { return nil }
            return (file, photo)
        }.sorted { $0.1.sentAt < $1.1.sentAt }
    }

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
