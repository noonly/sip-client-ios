import CryptoKit
import Darwin
import Foundation
import Security
import UniformTypeIdentifiers

enum LegalConsent {
    // Change whenever either published document requires renewed consent.
    static let version = "2026-12-21.1"
    private static var defaults: UserDefaults { UserDefaults(suiteName: ShareInbox.group) ?? .standard }
    private static func key(_ account: String) -> String {
        "legalConsent." + SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func accepted(_ account: String) -> Bool {
        defaults.string(forKey: key(account)) == version
    }
    static func accept(_ account: String) {
        defaults.set(version, forKey: key(account))
    }
}

enum ShareInbox {
    static let group = "group.win.amazonberry.sipclient"
    static let maxPhotoRecipients = 50
    static let maxBytes = 10 * 1024 * 1024
    static let maxVideoBytes = 500 * 1024 * 1024
    static let linkExtension = "weblink"
    static let textExtension = "sharetext"
    static let maxTextBytes = 1000

    static func accountKey(user: String, host: String) -> String {
        user + "@" + host.lowercased()
    }

    static func accountDirectory(_ key: String) throws -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return try container().appendingPathComponent("Accounts", isDirectory: true)
            .appendingPathComponent(digest, isDirectory: true)
    }

    static func needsTextFile(_ text: String) -> Bool {
        text.utf8.count > maxTextBytes
    }

    static func textFileName(_ id: UUID) -> String {
        "Text-\(id.uuidString.prefix(8)).txt"
    }

    static func messageText(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AttachmentError.download }
        guard value.utf8.count <= maxBytes else { throw AttachmentError.size }
        // Preserve indentation and line breaks when converting the original to a document.
        return needsTextFile(value) ? value : text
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

        var key: String { ShareInbox.accountKey(user: user, host: host) }
        var historyKey: String { key }
        fileprivate var legacyCredentialKey: String { "photo-share:" + key + ":" + String(port) }

        func recipientsByRecentShare() -> [Recipient] {
            guard let recent = try? ChatHistoryStore.shared(accountKey: key).recentlySharedRecipients(account: historyKey),
                  !recent.isEmpty else { return recipients }
            let byNumber = Dictionary(recipients.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
            let recentNumbers = Set(recent)
            return recent.map { byNumber[$0] ?? Recipient(number: $0, name: $0) }
                + recipients.filter { !recentNumbers.contains($0.number) }
        }


    }

    struct SendJob: Codable {
        let accountKey: String
        let recipients: [String]
        let photos: [String]
        let messageIDs: [UUID]
        let createdAt: Date
        var nextIndex = 0
        var uploadedImages: [UUID: ChatAttachment]? = nil
        var usesHTTPS: Bool? = nil
        var sharedPhotos: [String: ChatAttachment]? = nil
    }

    private static func queueFolder(accountKey: String) throws -> URL {
        try accountDirectory(accountKey).appendingPathComponent("ShareSendQueue", isDirectory: true)
    }

    static func stageJob(accountKey: String) throws -> URL {
        let staging = try queueFolder(accountKey: accountKey).appendingPathComponent("." + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    static func commitJob(in staging: URL, accountKey: String, recipients: [String], photos: [String]) throws -> URL {
        let ids = (0..<(recipients.count * photos.count)).map { _ in UUID() }
        try saveJob(.init(accountKey: accountKey, recipients: recipients, photos: photos,
                          messageIDs: ids, createdAt: .now, usesHTTPS: true), in: staging)
        let ready = staging.deletingLastPathComponent()
            .appendingPathComponent(String(staging.lastPathComponent.dropFirst()), isDirectory: true)
        try FileManager.default.moveItem(at: staging, to: ready)
        return ready
    }

    static func stagedThumbnail(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".preview.jpg")
    }

    static func saveJob(_ job: SendJob, in folder: URL) throws {
        try JSONEncoder().encode(job).write(to: folder.appendingPathComponent("job.json"),
                                           options: [.atomic, .completeFileProtection])
    }

    static func jobs(for accountKey: String) -> [(URL, SendJob)] {
        guard let root = try? queueFolder(accountKey: accountKey),
              let folders = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
              ) else { return [] }
        return folders.compactMap { folder -> (URL, SendJob)? in
            guard let job = loadJob(in: folder, accountKey: accountKey) else { return nil }
            return (folder, job)
        }.sorted { $0.1.createdAt < $1.1.createdAt }
    }

    private static func loadJob(in folder: URL, accountKey: String) -> SendJob? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("job.json")),
              let job = try? JSONDecoder().decode(SendJob.self, from: data),
              job.accountKey == accountKey,
              (1...10).contains(job.photos.count), !job.recipients.isEmpty,
              job.messageIDs.count == job.photos.count * job.recipients.count,
              (0...job.messageIDs.count).contains(job.nextIndex) else { return nil }
        return job
    }

    static func sharedThumbnail(for id: String, accountKey: String) throws -> URL {
        try accountDirectory(accountKey).appendingPathComponent("ChatThumbnails", isDirectory: true)
            .appendingPathComponent(id).appendingPathExtension("jpg")
    }

    // Upload a bounded run of photos, then publish their MQTT messages in job order.
    // Persist successful uploads even when a sibling fails, so retry can reuse them.
    @MainActor
    private static func uploadPhotoBatch(_ job: inout SendJob, folder: URL, service: AttachmentService) async throws {
        let start = job.nextIndex
        let offset = start % job.photos.count
        let recipients = job.recipients
        let recipient = recipients[start / job.photos.count]
        let accountKey = job.accountKey
        try await withThrowingTaskGroup(of: (UUID, String, Bool, Result<ChatAttachment, Error>).self) { group in
            var pendingBytes = 0
            for index in start..<min(start + AccountSession.imageUploadLimit, start + job.photos.count - offset) {
                let name = job.photos[index % job.photos.count]
                let id = job.messageIDs[index]
                let url = folder.appendingPathComponent(name)
                guard name == (name as NSString).lastPathComponent,
                      UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { break }
                if job.sharedPhotos?[name] != nil || job.uploadedImages?[id] != nil { continue }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard (1...maxBytes).contains(size) else { throw AttachmentError.size }
                // Bound peak memory in the share extension even for original photos.
                if pendingBytes + size > maxBytes { break }
                pendingBytes += size
                let shared = recipients.count > 1 && !stride(from: index % job.photos.count,
                    to: job.messageIDs.count, by: job.photos.count).contains { job.uploadedImages?[job.messageIDs[$0]] != nil }
                group.addTask { @MainActor in
                    do {
                        try Task.checkCancellation()
                        guard currentSession()?.key == accountKey else { throw CancellationError() }
                        let data = try Data(contentsOf: url, options: .mappedIfSafe)
                        let photo: ChatAttachment
                        if shared {
                            photo = try await service.uploadSharedPhoto(data, name: name, recipients: recipients)
                        } else {
                            photo = try await service.upload(data, name: name, kind: .image,
                                                             recipient: recipient, retainLocalCopy: false)
                        }
                        return (id, name, shared, .success(photo))
                    } catch { return (id, name, shared, .failure(error)) }
                }
            }
            var failure: Error?
            for try await (id, name, shared, result) in group {
                switch result {
                case .success(let photo):
                    if shared {
                        if job.sharedPhotos == nil { job.sharedPhotos = [:] }
                        job.sharedPhotos?[name] = photo
                    } else {
                        if job.uploadedImages == nil { job.uploadedImages = [:] }
                        job.uploadedImages?[id] = photo
                    }
                    try saveJob(job, in: folder)
                case .failure(let error): failure = failure ?? error
                }
            }
            if let failure { throw failure }
        }
    }

    @MainActor
    static func sendHTTPSJob(in folder: URL, snapshot: Session, session: AccountSession,
                             skipIfBusy: Bool = false) async throws {
        let fd = open(folder.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            if !FileManager.default.fileExists(atPath: folder.path) { return }
            throw CocoaError(.fileWriteUnknown)
        }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if skipIfBusy, errno == EWOULDBLOCK { return }
            throw CocoaError(.fileLocking)
        }
        defer { flock(fd, LOCK_UN) }

        guard let queued = loadJob(in: folder, accountKey: snapshot.key),
              queued.usesHTTPS == true else {
            if !FileManager.default.fileExists(atPath: folder.path) { return }
            throw AttachmentError.configuration
        }
        var job = queued
        let account = SIPAccount(host: snapshot.host, port: snapshot.port, user: snapshot.user, password: "")
        let service = AttachmentService(account: account, session: session)
        let history = try ChatHistoryStore.shared(accountKey: snapshot.key)
        let historyKey = snapshot.historyKey
        let manager = FileManager.default
        let mqtt = MQTTChat(account: account)
        defer { mqtt.close() }
        if job.nextIndex < job.messageIDs.count {
            try await mqtt.start(session: session)
        }

        while job.nextIndex < job.messageIDs.count {
            try Task.checkCancellation()
            guard currentSession()?.key == snapshot.key else { throw CancellationError() }
            let index = job.nextIndex
            let id = job.messageIDs[index]
            let recipient = job.recipients[index / job.photos.count]
            let name = job.photos[index % job.photos.count]
            guard !name.isEmpty, name != ".", name != "..", name == (name as NSString).lastPathComponent else {
                throw AttachmentError.download
            }
            let file = folder.appendingPathComponent(name)
            let text: String
            var attachment = job.sharedPhotos?[name] ?? job.uploadedImages?[id]
            let sharedText = [textExtension, linkExtension].contains(file.pathExtension)
                ? try messageText(String(contentsOf: file, encoding: .utf8)) : nil
            if let sharedText, !needsTextFile(sharedText) {
                text = sharedText
            } else {
                text = ""
                if attachment == nil {
                    let isImage = UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true
                    if isImage {
                        try await uploadPhotoBatch(&job, folder: folder, service: service)
                        guard let uploaded = job.sharedPhotos?[name] ?? job.uploadedImages?[id] else {
                            throw AttachmentError.upload
                        }
                        attachment = uploaded
                    } else {
                        if isVideo(named: name) {
                            attachment = try await service.uploadVideo(file, name: name, recipient: recipient, retainLocalCopy: false)
                        } else {
                            let uploadName = sharedText == nil ? name : textFileName(id)
                            attachment = try await service.upload(Data(contentsOf: file), name: uploadName,
                                                                 kind: .file, recipient: recipient, retainLocalCopy: false)
                        }
                        if job.uploadedImages == nil { job.uploadedImages = [:] }
                        job.uploadedImages?[id] = attachment
                        try saveJob(job, in: folder)
                    }
                }
                if var attachment, attachment.isImage, attachment.pixelSize == nil {
                    attachment.readImageDimensions(file: file)
                    if job.sharedPhotos?[name] != nil { job.sharedPhotos?[name] = attachment }
                    else { job.uploadedImages?[id] = attachment }
                    try saveJob(job, in: folder)
                    // The saved dimensions also apply when this upload is retried.
                }
                attachment = job.sharedPhotos?[name] ?? job.uploadedImages?[id] ?? attachment
                if let attachment {
                    let original = try service.localFile(attachment, outgoing: true)
                    if !manager.fileExists(atPath: original.path) {
                        try manager.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
                        do { try manager.linkItem(at: file, to: original) }
                        catch { try manager.copyItem(at: file, to: original) }
                    }
                    let thumbnail = stagedThumbnail(for: file)
                    if attachment.kind == .image, manager.fileExists(atPath: thumbnail.path) {
                        let target = try sharedThumbnail(for: attachment.url.lastPathComponent, accountKey: snapshot.key)
                        if !manager.fileExists(atPath: target.path) {
                            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                            do { try manager.linkItem(at: thumbnail, to: target) }
                            catch { try manager.copyItem(at: thumbnail, to: target) }
                        }
                    }
                }
            }
            let message = try MQTTMessage.chat(text: text, attachment: attachment)
            guard currentSession()?.key == snapshot.key else { throw CancellationError() }
            try history.insertSharedMessage(.init(id: id, recipient: recipient, text: text,
                                                  sentAt: job.createdAt.addingTimeInterval(Double(index % job.photos.count) / 1_000_000),
                                                  status: 0, attachment: attachment,
                                                  cpimID: id.uuidString.lowercased(), mqtt: true),
                                            account: historyKey)
            try await mqtt.publishMessage(to: recipient, id: id, message: message)
            try history.markSharedMessageAccepted(id: id, account: historyKey)
            job.nextIndex += 1
            try saveJob(job, in: folder)
        }
        try manager.removeItem(at: folder)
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
        try container().appendingPathComponent("PhotoShareSession.json")
    }

    static func currentSession() -> Session? {
        guard let session = storedSession(), LegalConsent.accepted(session.key) else { return nil }
        return session
    }

    private static func storedSession() -> Session? {
        guard let url = try? sessionURL(), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    static func publish(_ account: SIPAccount, recipients: [Recipient]) {
        guard let url = try? sessionURL() else { return }
        let snapshot = Session(host: account.host, port: account.port, user: account.user, recipients: recipients)
        if let previous = storedSession(), previous.key != snapshot.key { clearSession() }
        if let group = keychainGroup { SavedSIPPassword.remove(for: snapshot.legacyCredentialKey, accessGroup: group) }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }

    static func removeLegacyPassword(for credentialKey: String) throws {
        guard let keychainGroup else { return }
        let status = SavedSIPPassword.remove(for: "photo-share:" + credentialKey, accessGroup: keychainGroup)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func clearSession(removeCredentials: Bool = true) {
        if removeCredentials, let previous = storedSession(), let group = keychainGroup {
            SavedSIPPassword.remove(for: previous.legacyCredentialKey, accessGroup: group)
            SavedSIPPassword.remove(for: "share-attachment-session:" + previous.user + "@" + previous.host.lowercased(),
                                    accessGroup: group)
        }
        if let url = try? sessionURL() { try? FileManager.default.removeItem(at: url) }
    }

    static func sentFolder(_ account: SIPAccount) throws -> URL {
        try accountDirectory(account.storageKey).appendingPathComponent("ShareOutbox", isDirectory: true)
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

    static func container() throws -> URL {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return container
    }

    static func pending(accountKey: String) throws -> [URL] {
        let root = try accountDirectory(accountKey).appendingPathComponent("SharedPhotos", isDirectory: true)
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

struct ServerConfiguration: Codable {
    static let defaultSIPHost = "tt.amazonberry.win"
    static let defaultSIPPort: UInt16 = 5060
    static let defaultMediaURL = URL(string: "https://attach.amazonberry.win/")!
    static let defaultLogsURL = URL(string: "https://logs.amazonberry.win/diagnostics")!

    var sipHost = Self.defaultSIPHost
    var sipPort = Self.defaultSIPPort
    var imageURL = Self.defaultMediaURL
    var attachmentURL = Self.defaultMediaURL
    var logsURL = Self.defaultLogsURL

    private static var defaults: UserDefaults { UserDefaults(suiteName: ShareInbox.group) ?? .standard }
    private static let storageKey = "serverConfiguration"

    static func load() -> Self? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        Self.defaults.set(data, forKey: Self.storageKey)
    }

    static func validSIPHost(_ host: String) -> Bool {
        host.range(of: #"^[A-Za-z0-9.-]{1,253}$"#, options: .regularExpression) != nil
    }

    static func httpsURL(_ input: String, logs: Bool = false) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: text),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        components.scheme = "https"
        components.host = host.lowercased()
        if components.path.isEmpty || components.path == "/" {
            components.path = logs ? "/diagnostics" : "/"
        }
        return components.url
    }
}
