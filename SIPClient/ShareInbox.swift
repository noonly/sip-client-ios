import CryptoKit
import Foundation
import UniformTypeIdentifiers

enum ShareInbox {
    static let group = "group.win.amazonberry.sipclient"
    static let maxBytes = 10 * 1024 * 1024
    static let maxVideoBytes = 500 * 1024 * 1024
    static let linkExtension = "weblink"
    static let textExtension = "sharetext"
    static let maxTextBytes = 1000

    static func messageText(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AttachmentError.download }
        guard text.utf8.count <= maxTextBytes else { throw SIPError.tooLong }
        return text
    }

    static func webURL(_ value: String) -> URL? {
        guard let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    static func isVideo(named name: String) -> Bool {
        let suffix = (name as NSString).pathExtension.lowercased()
        if ["mov", "mp4", "m4v"].contains(suffix) { return true }
        return UTType(filenameExtension: suffix)?.conforms(to: .movie) == true
    }

    struct Recipient: Codable, Identifiable {
        var id: String { number }
        let number: String
        let name: String
        var avatar: Data? = nil
    }

    struct Session: Codable {
        let host: String
        let port: UInt16
        let user: String
        let recipients: [Recipient]

        var key: String { "photo-share:" + user + "@" + host.lowercased() + ":" + String(port) }

    }

    struct SendJob: Codable {
        let accountKey: String
        let recipients: [String]
        let photos: [String]
        let messageIDs: [UUID]
        let createdAt: Date
        var nextIndex = 0
        var uploadedImages: [UUID: ChatAttachment]? = nil
    }

    private static func queueFolder() throws -> URL {
        try folder().deletingLastPathComponent().appendingPathComponent("ShareSendQueue", isDirectory: true)
    }

    static func stageJob() throws -> URL {
        let staging = try queueFolder().appendingPathComponent("." + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    static func commitJob(in staging: URL, accountKey: String, recipients: [String], photos: [String],
                          messageIDs: [UUID]? = nil, uploadedImages: [UUID: ChatAttachment]? = nil) throws {
        let ids = messageIDs ?? (0..<(recipients.count * photos.count)).map { _ in UUID() }
        try saveJob(.init(accountKey: accountKey, recipients: recipients, photos: photos,
                          messageIDs: ids, createdAt: .now, uploadedImages: uploadedImages), in: staging)
        let ready = staging.deletingLastPathComponent()
            .appendingPathComponent(String(staging.lastPathComponent.dropFirst()), isDirectory: true)
        try FileManager.default.moveItem(at: staging, to: ready)
    }

    static func stagedThumbnail(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".preview.jpg")
    }

    static func saveJob(_ job: SendJob, in folder: URL) throws {
        try JSONEncoder().encode(job).write(to: folder.appendingPathComponent("job.json"),
                                           options: [.atomic, .completeFileProtection])
    }

    static func jobs(for accountKey: String) -> [(URL, SendJob)] {
        guard let root = try? queueFolder(),
              let folders = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
              ) else { return [] }
        return folders.compactMap { folder -> (URL, SendJob)? in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("job.json")),
                  let job = try? JSONDecoder().decode(SendJob.self, from: data),
                  job.accountKey == accountKey,
                  (1...10).contains(job.photos.count), !job.recipients.isEmpty,
                  job.messageIDs.count == job.photos.count * job.recipients.count,
                  (0...job.messageIDs.count).contains(job.nextIndex) else { return nil }
            return (folder, job)
        }.sorted { $0.1.createdAt < $1.1.createdAt }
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

    @MainActor
    static func attachmentSession() -> AccountSession? {
        guard let keychainGroup else { return nil }
        return AccountSession(keychainGroup: keychainGroup, keyPrefix: "share-attachment-session:")
    }

    private static func sessionURL() throws -> URL {
        try folder().deletingLastPathComponent().appendingPathComponent("PhotoShareSession.json")
    }

    static func currentSession() -> Session? {
        guard let url = try? sessionURL(), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    static func publish(_ account: SIPAccount, recipients: [Recipient]) {
        guard let url = try? sessionURL() else { return }
        let snapshot = Session(host: account.host, port: account.port, user: account.user, recipients: recipients)
        if let previous = currentSession(), previous.key != snapshot.key { clearSession() }
        if let group = keychainGroup { SavedSIPPassword.remove(for: snapshot.key, accessGroup: group) }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }

    static func clearSession() {
        if let previous = currentSession(), let group = keychainGroup {
            SavedSIPPassword.remove(for: previous.key, accessGroup: group)
            SavedSIPPassword.remove(for: "share-attachment-session:" + previous.user + "@" + previous.host.lowercased(),
                                    accessGroup: group)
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
