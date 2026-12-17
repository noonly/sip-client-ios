import AVFoundation
import CryptoKit
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum MediaKind: String, Codable {
    case voice, image, file

    var label: String {
        switch self {
        case .voice: AppLanguage.text("语音")
        case .image: AppLanguage.text("图片")
        case .file: AppLanguage.text("文件")
        }
    }

    var icon: String {
        switch self {
        case .voice: "waveform"
        case .image: "photo"
        case .file: "doc"
        }
    }
}

struct ChatAttachment: Codable, Equatable {
    let kind: MediaKind
    let name: String
    let url: URL
    var duration: Double? = nil
    var sentAtUnix: Double? = nil
    var localStorageID: String? = nil
    var width: Int? = nil
    var height: Int? = nil

    var pixelSize: CGSize? {
        guard let width, let height, (1...100_000).contains(width), (1...100_000).contains(height) else { return nil }
        return CGSize(width: width, height: height)
    }

    mutating func readImageDimensions(data: Data = Data(), file: URL? = nil) {
        guard isImage, pixelSize == nil else { return }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let source = file.map { CGImageSourceCreateWithURL($0 as CFURL, options) } ?? CGImageSourceCreateWithData(data as CFData, options)
        guard let source, let size = Self.imageDimensions(source) else { return }
        width = Int(size.width)
        height = Int(size.height)
    }

    static func imageDimensions(_ source: CGImageSource) -> CGSize? {
        guard let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = values[kCGImagePropertyPixelWidth] as? Int, (1...100_000).contains(width),
              let height = values[kCGImagePropertyPixelHeight] as? Int, (1...100_000).contains(height) else { return nil }
        let orientation = values[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    var localFileID: String { localStorageID ?? url.lastPathComponent }
    var isLocalOnly: Bool { url.scheme == "sipclient-local" }
    var isImage: Bool { kind == .image || (kind == .file && Self.isImageFile(named: name)) }

    static func isImageFile(named name: String) -> Bool {
        let suffix = (name as NSString).pathExtension.lowercased()
        guard !suffix.isEmpty else { return false }
        if ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff"].contains(suffix) { return true }
        return UTType(filenameExtension: suffix)?.conforms(to: .image) == true
    }

    var isVideo: Bool { kind == .file && ShareInbox.isVideo(named: name) }

    static let prefix = "SIPCLIENT-ATTACHMENT:"

    private struct Wire: Codable {
        let id: String
        let kind: MediaKind
        let name: String
        var duration: Double? = nil
        var sentAtUnix: Double? = nil
    }

    static func fileName(_ name: String) -> String {
        let component = (name as NSString).lastPathComponent
        guard !component.isEmpty, component != ".", component != ".." else { return "attachment" }
        guard component.count > 55 else { return component }
        let ext = (component as NSString).pathExtension
        guard !ext.isEmpty, ext.count < 54 else { return String(component.prefix(55)) }
        let stem = (component as NSString).deletingPathExtension
        return String(stem.prefix(54 - ext.count)) + "." + ext
    }

    func fileAt(_ base: URL) -> URL? {
        let id = url.lastPathComponent
        guard Self.validID(id) else { return nil }
        let expected = base.appendingPathComponent("files").appendingPathComponent(id)
        let previous = AttachmentService.previousBase.appendingPathComponent("files").appendingPathComponent(id)
        return url == expected || (base == ServerConfiguration.defaultMediaURL && url == previous) ? expected : nil
    }

    static func validID(_ id: String) -> Bool {
        id.range(of: #"^[a-f0-9]{48}$"#, options: .regularExpression) != nil
    }

    static func decode(_ text: String) -> Self? {
        guard text.hasPrefix(prefix), text.utf8.count <= 2048,
              let data = Data(base64Encoded: String(text.dropFirst(prefix.count))) else { return nil }
        if let wire = try? JSONDecoder().decode(Wire.self, from: data), validID(wire.id) {
            return Self(kind: wire.kind, name: Self.fileName(wire.name),
                        url: AttachmentService.base(for: wire.kind).appendingPathComponent("files").appendingPathComponent(wire.id),
                        duration: wire.duration.flatMap { $0.isFinite && $0 > 0 && $0 <= 86400 ? $0 : nil },
                        sentAtUnix: wire.sentAtUnix.flatMap {
                            $0.isFinite && $0 > 0 && $0 <= Date.now.timeIntervalSince1970 + 300 ? $0 : nil
                        })
        }
        guard var legacy = try? JSONDecoder().decode(Self.self, from: data), !legacy.isLocalOnly else { return nil }
        legacy.localStorageID = nil
        return legacy
    }
}

/// Prepare the actual upload bytes once, before the message and local preview are created.
struct PhotoUploadImage {
    static let maximumSide = 2560
    static let jpegQuality = 0.85
    let data: Data
    let fileExtension: String

    static func prepare(_ data: Data, original: Bool) throws -> Self {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { throw AttachmentError.download }
        return try prepare(source, originalSize: data.count, original: original) { data }
    }

    static func prepare(file: URL, original: Bool) throws -> Self {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(file as CFURL, options) else { throw AttachmentError.download }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        return try prepare(source, originalSize: size, original: original) { try Data(contentsOf: file) }
    }

    private static func prepare(_ source: CGImageSource, originalSize: Int, original: Bool,
                                readOriginal: () throws -> Data) throws -> Self {
        guard originalSize > 0, let identifier = CGImageSourceGetType(source),
              let ext = UTType(identifier as String)?.preferredFilenameExtension,
              let size = ChatAttachment.imageDimensions(source) else { throw AttachmentError.download }
        let limit = ShareInbox.maxBytes
        // Preserve animated images as well as explicit original-quality sends.
        if original || CGImageSourceGetCount(source) > 1 {
            guard originalSize <= limit else { throw AttachmentError.size }
            return Self(data: try readOriginal(), fileExtension: ext)
        }
        let longest = max(size.width, size.height)
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maximumSide, Int(longest))
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { throw AttachmentError.download }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let sourceHasAlpha = properties?[kCGImagePropertyHasAlpha] as? Bool
        let hasAlpha = identifier as String != UTType.jpeg.identifier && sourceHasAlpha != false && hasTransparency(image)
        let format: UTType = hasAlpha ? .png : .jpeg
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, format.identifier as CFString, 1, nil) else {
            throw AttachmentError.download
        }
        let settings = [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary
        CGImageDestinationAddImage(destination, image, settings)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { throw AttachmentError.download }
        // The original may already be more efficiently encoded, even at a higher resolution.
        if originalSize <= limit, originalSize <= output.length {
            return Self(data: try readOriginal(), fileExtension: ext)
        }
        guard output.length <= limit else { throw AttachmentError.size }
        return Self(data: output as Data, fileExtension: hasAlpha ? "png" : "jpg")
    }

    private static func hasTransparency(_ image: CGImage) -> Bool {
        guard [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(image.alphaInfo) else {
            return false
        }
        // ImageIO can return an opaque photo in a bitmap with an alpha channel.
        // Examine the actual pixel alpha values before choosing a lossless PNG.
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return true }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        for row in 0..<image.height {
            let pixels = bytes.advanced(by: row * context.bytesPerRow)
            for column in 0..<image.width where pixels[column * 4 + 3] != 255 { return true }
        }
        return false
    }

}

@MainActor
struct AttachmentService {
    nonisolated static let maxSize = ShareInbox.maxBytes
    nonisolated static func base(for kind: MediaKind) -> URL {
        let configuration = ServerConfiguration.load() ?? ServerConfiguration()
        return kind == .image ? configuration.imageURL : configuration.attachmentURL
    }
    nonisolated fileprivate static let previousBase = URL(string: "https://sip-client-attachments.joey32083.workers.dev/")!

    let account: SIPAccount
    let session: AccountSession

    func upload(_ data: Data, name: String, kind: MediaKind, recipient: String,
                retainLocalCopy: Bool = true) async throws -> ChatAttachment {
        guard SIPAccount.validUser(recipient) else { throw AttachmentError.recipient }
        return try await upload(data, name: name, kind: kind, route: "upload",
                                header: ("X-SIP-Recipient", recipient), retainLocalCopy: retainLocalCopy)
    }

    func uploadSharedPhoto(_ data: Data, name: String, recipients: [String]) async throws -> ChatAttachment {
        guard (1...ShareInbox.maxPhotoRecipients).contains(recipients.count),
              recipients.allSatisfy(SIPAccount.validUser),
              let value = String(data: try JSONEncoder().encode(recipients), encoding: .utf8) else {
            throw AttachmentError.recipient
        }
        return try await upload(data, name: name, kind: .image, route: "upload/group",
                                header: ("X-SIP-Recipients", value), retainLocalCopy: false)
    }

    private func upload(_ data: Data, name: String, kind: MediaKind, route: String,
                        header: (name: String, value: String), retainLocalCopy: Bool) async throws -> ChatAttachment {
        guard !data.isEmpty, data.count <= Self.maxSize else { throw AttachmentError.size }
        let base = Self.base(for: kind)
        let (result, status) = try await session.authorized(account) { token in
            var request = URLRequest(url: base.appendingPathComponent(route), timeoutInterval: 45)
            request.httpMethod = "POST"
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(header.value, forHTTPHeaderField: header.name)
            let (result, response) = try await URLSession.shared.upload(
                for: request, from: data, delegate: RejectRedirects()
            )
            return (result, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        if status == 422 { throw AttachmentError.recipient }
        if status == 413 { throw AttachmentError.size }
        guard status == 201, let id = String(data: result, encoding: .utf8),
              ChatAttachment.validID(id) else { throw AttachmentError.upload }
        if !retainLocalCopy {
            var attachment = ChatAttachment(kind: kind, name: ChatAttachment.fileName(name), url: base.appendingPathComponent("files").appendingPathComponent(id))
            attachment.readImageDimensions(data: data)
            return attachment
        }
        return try saveOutgoing(id: id, name: name, kind: kind, base: base, data: data)
    }

    func uploadVideo(_ file: URL, name: String, recipient: String,
                     retainLocalCopy: Bool = true) async throws -> ChatAttachment {
        guard SIPAccount.validUser(recipient) else { throw AttachmentError.recipient }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...ShareInbox.maxVideoBytes).contains(size) else { throw AttachmentError.videoSize }
        if size <= Self.maxSize {
            return try await upload(Data(contentsOf: file), name: name, kind: .file, recipient: recipient, retainLocalCopy: retainLocalCopy)
        }

        let base = Self.base(for: .file)
        let root = base.appendingPathComponent("upload").appendingPathComponent("video")
        let fileHandle = try FileHandle(forReadingFrom: file)
        defer { try? fileHandle.close() }
        let id = try await videoRequest(root, method: "POST", headers: [
            "X-SIP-Recipient": recipient, "X-Video-Size": String(size)
        ], expecting: 201)
        guard ChatAttachment.validID(id) else { throw AttachmentError.upload }
        let upload = root.appendingPathComponent(id)
        do {
            var etags: [String] = []
            for offset in stride(from: 0, to: size, by: Self.maxSize) {
                try Task.checkCancellation()
                let length = min(Self.maxSize, size - offset)
                guard let part = try fileHandle.read(upToCount: length), part.count == length else {
                    throw AttachmentError.upload
                }
                let url = upload.appendingPathComponent(String(etags.count + 1))
                etags.append(try await videoRequest(url, method: "PUT", body: part, expecting: 200))
            }
            let completed = try await videoRequest(upload, method: "POST",
                                                   body: JSONEncoder().encode(etags), expecting: 201)
            guard completed == id else { throw AttachmentError.upload }
        } catch {
            if !Task.isCancelled { _ = try? await videoRequest(upload, method: "DELETE", expecting: 204) }
            throw error
        }
        if !retainLocalCopy {
            return ChatAttachment(kind: .file, name: ChatAttachment.fileName(name), url: base.appendingPathComponent("files").appendingPathComponent(id))
        }
        return try saveOutgoing(id: id, name: name, kind: .file, base: base, file: file)
    }

    private func videoRequest(_ url: URL, method: String, headers: [String: String] = [:],
                              body: Data? = nil, expecting expected: Int) async throws -> String {
        let (data, status) = try await session.authorized(account) { token in
            var request = URLRequest(url: url, timeoutInterval: 120)
            request.httpMethod = method
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            request.httpBody = body
            let (data, response) = try await URLSession.shared.data(for: request, delegate: RejectRedirects())
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        if status == 422 { throw AttachmentError.recipient }
        if status == 413 { throw AttachmentError.videoSize }
        guard status == expected, let text = String(data: data, encoding: .utf8) else {
            throw AttachmentError.upload
        }
        return text
    }

    func stageOutgoing(id: UUID, name: String, kind: MediaKind, data: Data, file: URL?) throws -> ChatAttachment {
        let digest = SHA256.hash(data: Data(id.uuidString.utf8))
        let identifier = digest.prefix(24).map { String(format: "%02x", $0) }.joined()
        let base = URL(string: "sipclient-local://draft")!
        return try saveOutgoing(id: identifier, name: name, kind: kind, base: base, data: data, file: file)
    }

    func removeStaged(_ attachment: ChatAttachment) {
        guard attachment.isLocalOnly || attachment.localStorageID != nil,
              let file = try? localFile(attachment, outgoing: true) else { return }
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    private func saveOutgoing(id: String, name: String, kind: MediaKind, base: URL,
                              data: Data = Data(), file: URL? = nil) throws -> ChatAttachment {
        let safeName = ChatAttachment.fileName(name)
        let duration = kind == .voice ? try? AVAudioPlayer(data: data).duration : nil
        var attachment = ChatAttachment(kind: kind, name: safeName,
                                        url: base.appendingPathComponent("files").appendingPathComponent(id),
                                        duration: duration)
        attachment.readImageDimensions(data: data, file: file)
        let destination = try localFile(attachment, outgoing: true)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        if attachment.isLocalOnly, FileManager.default.fileExists(atPath: destination.path) {
            return attachment
        }
        if let file {
            if attachment.isLocalOnly {
                do { try FileManager.default.linkItem(at: file, to: destination) }
                catch { try FileManager.default.copyItem(at: file, to: destination) }
            } else {
                try FileManager.default.copyItem(at: file, to: destination)
            }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                  ofItemAtPath: destination.path)
        } else {
            try data.write(to: destination, options: [.atomic, .completeFileProtection])
        }
        return attachment
    }

    func localFile(_ attachment: ChatAttachment, outgoing: Bool) throws -> URL {
        guard outgoing || !attachment.isLocalOnly else { throw AttachmentError.download }
        let id = outgoing ? attachment.localFileID : attachment.url.lastPathComponent
        guard ChatAttachment.validID(id) else { throw AttachmentError.download }
        let root = try outgoing ? ShareInbox.sentFolder(account) : ShareInbox.accountDirectory(account.storageKey)
        let folder = root.appendingPathComponent(outgoing ? "SIPAttachments" : "SIPReceivedAttachments", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        let name = (attachment.name as NSString).lastPathComponent
        let safeName = name.isEmpty || name == "." || name == ".." || name.utf8.count > 240 ? "attachment" : name
        let destination = folder.appendingPathComponent(safeName)
        if outgoing, attachment.localStorageID != nil, name.count > 55,
           !FileManager.default.fileExists(atPath: destination.path) {
            let stagedName = attachment.isVideo ? ChatAttachment.fileName(name) : String(name.prefix(55))
            let stagedFile = folder.appendingPathComponent(stagedName)
            if FileManager.default.fileExists(atPath: stagedFile.path) { return stagedFile }
        }
        return destination
    }

    func localCopyLocations(_ attachment: ChatAttachment, outgoing: Bool) -> [URL] {
        (try? localFile(attachment, outgoing: outgoing)).map { [$0] } ?? []
    }

    func file(_ attachment: ChatAttachment, outgoing: Bool) async throws -> URL {
        let destination = try localFile(attachment, outgoing: outgoing)
        let manager = FileManager.default
        if outgoing {
            guard manager.fileExists(atPath: destination.path) else { throw AttachmentError.download }
            return destination
        }

        if !manager.fileExists(atPath: destination.path) {
            do {
                try await download(attachment, destination: destination)
            } catch {
                // Another visible view may have saved the same attachment.
                guard manager.fileExists(atPath: destination.path) else { throw error }
            }
        }
        return destination
    }

    private func download(_ attachment: ChatAttachment, destination: URL) async throws {
        guard let url = attachment.fileAt(Self.base(for: attachment.kind)) else { throw AttachmentError.download }
        let (source, status) = try await session.authorized(account) { token in
            var request = URLRequest(url: url, timeoutInterval: attachment.isVideo ? 120 : 30)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let (source, response) = try await URLSession.shared.download(for: request, delegate: RejectRedirects())
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                try? FileManager.default.removeItem(at: source)
                return (nil as URL?, status)
            }
            return (Optional(source), status)
        }
        guard status == 200, let source else { throw AttachmentError.downloadHTTP(status) }
        defer { try? FileManager.default.removeItem(at: source) }
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= (attachment.isVideo ? ShareInbox.maxVideoBytes : Self.maxSize) else { throw AttachmentError.download }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }
}

final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum AttachmentError: LocalizedError {
    case configuration, size, videoSize, upload, download, permission, recording, recipient

    case downloadHTTP(Int)

    var errorDescription: String? {
        switch self {
        case .configuration: AppLanguage.text("当前 SIP 账号无法使用附件服务。")
        case .recipient: AppLanguage.text("找不到可以接收附件的账号。")
        case .videoSize: AppLanguage.text("视频大小不能超过 500 MB。")
        case .size: AppLanguage.text("附件不能为空，且大小不能超过 10 MB。")
        case .upload: AppLanguage.text("附件上传失败，请稍后再试。")
        case .download: AppLanguage.text("无法下载附件，链接可能已失效。")
        case .downloadHTTP(let code):
            AppLanguage.text("无法下载附件，链接可能已失效。") + " (HTTP \(code))"
        case .permission: AppLanguage.text("请允许麦克风权限后再录音。")
        case .recording: AppLanguage.text("无法录制语音。")
        }
    }
}

#if !PHOTO_SHARE_EXTENSION
@MainActor
final class VoiceRecorder: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var levels = Array(repeating: CGFloat.zero, count: 22)
    private var recorder: AVAudioRecorder?
    private var meter: Task<Void, Never>?

    func start() async throws {
        let allowed = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
        try Task.checkCancellation()
        guard allowed else { throw AttachmentError.permission }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: .defaultToSpeaker)
        try session.setActive(true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        do {
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000
            ])
            recorder.isMeteringEnabled = true
            guard recorder.record() else { throw AttachmentError.recording }
            self.recorder = recorder
            elapsed = 0
            levels = Array(repeating: 0, count: levels.count)
            recording = true
            meter = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(70))
                    guard !Task.isCancelled, let self, let recorder = self.recorder else { return }
                    guard recorder.isRecording else { return }
                    recorder.updateMeters()
                    self.elapsed = recorder.currentTime
                    let level = max(0, min(1, (recorder.averagePower(forChannel: 0) + 50) / 50))
                    self.levels = Array(self.levels.dropFirst()) + [CGFloat(level)]
                }
            }
        } catch {
            try? session.setActive(false)
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func stop(deactivate: Bool = true) -> URL? {
        guard let recorder else { return nil }
        let url = recorder.url
        meter?.cancel()
        meter = nil
        recorder.stop()
        self.recorder = nil
        recording = false
        if deactivate { try? AVAudioSession.sharedInstance().setActive(false) }
        return url
    }
}


@MainActor
final class ChatVoicePlayback: ObservableObject {
    @Published private(set) var activeID: UUID?
    @Published private(set) var remaining: Double = 0
    private var player: AVAudioPlayer?
    private var timer: Task<Void, Never>?

    func toggle(id: UUID, file: URL) throws {
        if activeID == id {
            stop()
            return
        }
        stop()
        let audio = try AVAudioPlayer(contentsOf: file)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        guard audio.play() else {
            try? session.setActive(false)
            throw AttachmentError.download
        }
        player = audio
        activeID = id
        remaining = audio.duration.rounded(.up)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, let player = self.player else { return }
                guard player.isPlaying else { self.stop(); return }
                let remaining = max(0, player.duration - player.currentTime).rounded(.up)
                if self.remaining != remaining { self.remaining = remaining }
            }
        }
    }

    func stop(deactivate: Bool = true) {
        timer?.cancel()
        timer = nil
        guard let player else { return }
        player.stop()
        self.player = nil
        activeID = nil
        remaining = 0
        if deactivate {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

#endif
