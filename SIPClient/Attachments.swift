import AVFoundation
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

struct ChatAttachment: Codable {
    let kind: MediaKind
    let name: String
    let url: URL

    static let prefix = "SIPCLIENT-ATTACHMENT:"

    private struct Wire: Codable {
        let id: String
        let kind: MediaKind
        let name: String
    }

    func wireText() throws -> String {
        let wire = Wire(id: url.lastPathComponent, kind: kind, name: name)
        return Self.prefix + (try JSONEncoder().encode(wire)).base64EncodedString()
    }

    func fileAt(_ base: URL) -> URL? {
        let id = url.lastPathComponent
        guard Self.validID(id) else { return nil }
        let expected = base.appendingPathComponent("files").appendingPathComponent(id)
        return url.absoluteString == expected.absoluteString ? expected : nil
    }

    fileprivate static func validID(_ id: String) -> Bool {
        id.range(of: #"^[a-f0-9]{48}$"#, options: .regularExpression) != nil
    }

    static func decode(_ text: String) -> Self? {
        guard text.hasPrefix(prefix), text.utf8.count <= 2048,
              let data = Data(base64Encoded: String(text.dropFirst(prefix.count))) else { return nil }
        if let wire = try? JSONDecoder().decode(Wire.self, from: data), validID(wire.id) {
            return Self(kind: wire.kind, name: String(wire.name.prefix(55)),
                        url: AttachmentService.base.appendingPathComponent("files").appendingPathComponent(wire.id))
        }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

@MainActor
struct AttachmentService {
    nonisolated static let maxSize = 10 * 1024 * 1024
    nonisolated static let base = URL(string: "https://sip-client-attachments.joey32083.workers.dev/")!

    let account: SIPAccount
    let session: AccountSession

    func upload(_ data: Data, name: String, kind: MediaKind, recipient: String) async throws -> ChatAttachment {
        guard SIPAccount.validUser(recipient) else { throw AttachmentError.recipient }
        guard !data.isEmpty, data.count <= Self.maxSize else { throw AttachmentError.size }
        let (result, status) = try await session.authorized(account) { token in
            var request = URLRequest(url: Self.base.appendingPathComponent("upload"), timeoutInterval: 45)
            request.httpMethod = "POST"
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(recipient, forHTTPHeaderField: "X-SIP-Recipient")
            let (result, response) = try await URLSession.shared.upload(
                for: request, from: data, delegate: RejectRedirects()
            )
            return (result, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        if status == 422 { throw AttachmentError.recipient }
        if status == 413 { throw AttachmentError.size }
        guard status == 201, let id = String(data: result, encoding: .utf8),
              ChatAttachment.validID(id) else { throw AttachmentError.upload }
        let safeName = String((name as NSString).lastPathComponent.prefix(55))
        return ChatAttachment(kind: kind, name: safeName,
                              url: Self.base.appendingPathComponent("files").appendingPathComponent(id))
    }

    func download(_ attachment: ChatAttachment) async throws -> URL {
        guard let url = attachment.fileAt(Self.base) else { throw AttachmentError.download }
        let (source, status) = try await session.authorized(account) { token in
            var request = URLRequest(url: url, timeoutInterval: 30)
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
        let local = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
            .appendingPathComponent("SIPAttachments").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source) }
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= Self.maxSize else {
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

final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum AttachmentError: LocalizedError {
    case configuration, size, upload, download, permission, recording, recipient

    case downloadHTTP(Int)

    var errorDescription: String? {
        switch self {
        case .configuration: AppLanguage.text("当前 SIP 账号无法使用附件服务。")
        case .recipient: AppLanguage.text("找不到可以接收附件的账号。")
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
