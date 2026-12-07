import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum MediaKind: String, Codable {
    case voice, image, file

    var label: String {
        switch self {
        case .voice: String(localized: "语音")
        case .image: String(localized: "图片")
        case .file: String(localized: "文件")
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

struct ChatAttachment: Codable {
    let kind: MediaKind
    let name: String
    let url: URL

    static let prefix = "SIPCLIENT-ATTACHMENT:"

    func wireText() throws -> String {
        Self.prefix + (try JSONEncoder().encode(self)).base64EncodedString()
    }

    static func decode(_ text: String) -> Self? {
        guard text.hasPrefix(prefix), let data = Data(base64Encoded: String(text.dropFirst(prefix.count))) else {
            return nil
        }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

struct AttachmentService {
    static let maxSize = 10 * 1024 * 1024

    let base: URL
    let token: String

    init?(address: String, token: String) {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https",
              url.host != nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        self.base = url
        self.token = token
    }

    func trusted(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == base.host?.lowercased() &&
        (url.port ?? 443) == (base.port ?? 443) && url.user == nil && url.password == nil &&
        url.path.hasPrefix(base.appendingPathComponent("files").path + "/")
    }

    func upload(_ data: Data, name: String, kind: MediaKind) async throws -> ChatAttachment {
        guard !token.isEmpty else { throw AttachmentError.configuration }
        guard !data.isEmpty, data.count <= Self.maxSize else { throw AttachmentError.size }
        var request = URLRequest(url: base.appendingPathComponent("upload"), timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (result, response) = try await URLSession.shared.upload(for: request, from: data,
                                                                 delegate: RejectRedirects())
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let id = String(data: result, encoding: .utf8),
              id.range(of: #"^[a-f0-9]{48}$"#, options: .regularExpression) != nil else {
            throw AttachmentError.upload
        }
        let safeName = String(URL(fileURLWithPath: name).lastPathComponent.prefix(55))
        return ChatAttachment(kind: kind, name: safeName, url: base.appendingPathComponent("files").appendingPathComponent(id))
    }

    func download(_ attachment: ChatAttachment) async throws -> URL {
        guard trusted(attachment.url) else { throw AttachmentError.configuration }
        let request = URLRequest(url: attachment.url, timeoutInterval: 30)
        let (source, response) = try await URLSession.shared.download(for: request, delegate: RejectRedirects())
        let local = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
            .appendingPathComponent("SIPAttachments").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source) }
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (response as? HTTPURLResponse)?.statusCode == 200, size > 0, size <= Self.maxSize else {
            throw AttachmentError.download
        }
        let name = (attachment.name as NSString).lastPathComponent
        let safeName = name.isEmpty || name == "." || name == ".." ? "attachment" : name
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let destination = local.appendingPathComponent(safeName)
        try FileManager.default.moveItem(at: source, to: destination)
        return destination
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum AttachmentError: LocalizedError {
    case configuration, size, upload, download, permission, recording

    var errorDescription: String? {
        switch self {
        case .configuration: String(localized: "请在设置里配置可信的 HTTPS 附件服务；上传还需要上传令牌。")
        case .size: String(localized: "附件不能为空，且大小不能超过 10 MB。")
        case .upload: String(localized: "附件上传失败，请检查服务地址和上传令牌。")
        case .download: String(localized: "无法下载附件，链接可能已失效。")
        case .permission: String(localized: "请允许麦克风权限后再录音。")
        case .recording: String(localized: "无法录制语音。")
        }
    }
}

@MainActor
final class VoiceRecorder: ObservableObject {
    @Published private(set) var recording = false
    private var recorder: AVAudioRecorder?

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
            guard recorder.record() else { throw AttachmentError.recording }
            self.recorder = recorder
            recording = true
        } catch {
            try? session.setActive(false)
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func stop() -> URL? {
        guard let recorder else { return nil }
        let url = recorder.url
        recorder.stop()
        self.recorder = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        return url
    }
}
