import AVFoundation
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        preferredContentSize = CGSize(width: 360, height: 520)
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
            .filter {
                $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
                $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ||
                $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) ||
                $0.hasItemConformingToTypeIdentifier(UTType.text.identifier) ||
                $0.hasItemConformingToTypeIdentifier(UTType.pdf.identifier)
            }
        let fallbackText = items.compactMap { $0.attributedContentText?.string }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let content = MediaShareForm(providers: providers, fallbackText: fallbackText) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
        let host = UIHostingController(rootView: content)
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }
}

private struct MediaShareForm: View {
    let providers: [NSItemProvider]
    let fallbackText: [String]
    let close: () -> Void

    @State private var snapshot: ShareInbox.Session?
    @State private var recipients: [ShareInbox.Recipient] = []
    @State private var loading = true

    @State private var number = ""
    @State private var selected: [String] = []
    @State private var sending = false
    @State private var pendingFolder: URL?
    @State private var error: String?

    private var typedNumber: String { number.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                if let snapshot {
                    Section {
                        HStack {
                            TextField("Extension Number", text: $number)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .disabled(pendingFolder != nil)
                            Button {
                                selected.append(typedNumber)
                                number = ""
                            } label: {
                                Image(systemName: "plus.circle")
                                    .accessibilityLabel(Text("Add Recipient"))
                            }
                            .buttonStyle(.borderless)
                            .disabled(!SIPAccount.validUser(typedNumber) || typedNumber == snapshot.user ||
                                      selected.contains(typedNumber) || pendingFolder != nil ||
                                      selected.count >= ShareInbox.maxPhotoRecipients)
                        }
                        if sending { ProgressView() }
                        if let error { Text(error).foregroundStyle(.red) }
                    }
                    Section("Contacts") {
                        ForEach(recipients) { user in
                            recipientRow(user)
                        }
                        ForEach(selected.filter { number in !recipients.contains { $0.number == number } },
                                id: \.self) { number in
                            recipientRow(.init(number: number, name: number))
                        }
                    }
                } else if loading {
                    ProgressView()
                } else {
                    Text("Open Crocodile Call and sign in before sharing.")
                }
            }
            .disabled(sending)
            .navigationTitle("Share to Crocodile Call")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: close).disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(pendingFolder == nil ? "Send" : "Retry") {
                        sending = true
                        error = nil
                        let recipients = selected
                        Task { await queueMedia(for: recipients) }
                    }
                    .disabled(sending || snapshot == nil || selected.isEmpty ||
                              providers.count > 10 || (providers.isEmpty && fallbackText.isEmpty))
                }
            }
        }
        .task {
            guard loading else { return }
            let initial = await Task.detached(priority: .userInitiated) {
                ShareInbox.currentSession()
            }.value
            guard !Task.isCancelled else { return }
            snapshot = initial
            recipients = initial?.recipients ?? []
            loading = false

            guard let initial else { return }
            let sorted = await Task.detached(priority: .utility) {
                initial.recipientsByRecentShare()
            }.value
            guard !Task.isCancelled, selected.isEmpty, !sending else { return }
            recipients = sorted
        }
    }

    private func recipientRow(_ user: ShareInbox.Recipient) -> some View {
        let isSelected = selected.contains(user.number)
        return Button {
            if isSelected { selected.removeAll { $0 == user.number } }
            else { selected.append(user.number) }
        } label: {
            HStack(spacing: 12) {
                Group {
                    if let data = user.avatar, let avatar = UIImage(data: data) {
                        Image(uiImage: avatar).resizable().scaledToFill()
                    } else {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable().scaledToFit().foregroundStyle(.secondary)
                    }
                }
                .frame(width: 36, height: 36)
                .clipShape(Circle())
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(user.name).foregroundStyle(.primary)
                    if user.name != user.number {
                        Text(user.number).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .disabled(pendingFolder != nil || (!isSelected && selected.count >= ShareInbox.maxPhotoRecipients))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @MainActor
    private func queueMedia(for recipients: [String]) async {
        defer { sending = false }
        guard let snapshot, ShareInbox.currentSession()?.key == snapshot.key else {
            error = String(localized: "Open Crocodile Call and sign in before sharing.")
            return
        }
        do {
            guard let session = ShareInbox.attachmentSession() else { throw AttachmentError.configuration }
            if let pendingFolder {
                try await ShareInbox.sendHTTPSJob(in: pendingFolder, snapshot: snapshot, session: session)
                close()
                return
            }
            let staging = try ShareInbox.stageJob(accountKey: snapshot.key)
            defer { try? FileManager.default.removeItem(at: staging) }
            var names: [String] = []
            var sharedText: [String] = []
            for (index, provider) in providers.enumerated() {
                let file: URL
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
                    provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    file = try await stageMedia(provider, index: index, in: staging)
                } else if let type = documentType(for: provider) {
                    file = try await stageDocument(provider, type: type, index: index, in: staging)
                } else {
                    do {
                        sharedText.append(try await message(from: provider))
                    } catch {
                        guard !fallbackText.isEmpty else { throw error }
                    }
                    continue
                }
                if ShareInbox.isVideo(named: file.lastPathComponent) {
                    let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)
                    guard !tracks.isEmpty else { throw AttachmentError.download }
                }
                names.append(file.lastPathComponent)
            }
            if sharedText.isEmpty {
                sharedText = fallbackText
            } else {
                let links = sharedText.filter { ShareInbox.webURL($0) != nil }
                sharedText += fallbackText.filter { text in links.contains { text.contains($0) } }
            }
            // Some providers include the same URL both on its own and within the share text.
            let messages = try sharedText.map(ShareInbox.messageText)
            var stagedText = Set<String>()
            for text in messages where stagedText.insert(text).inserted {
                if ShareInbox.webURL(text) != nil,
                   messages.contains(where: { $0 != text && $0.contains(text) }) { continue }
                guard names.count < 10 else { throw AttachmentError.download }
                let file = staging.appendingPathComponent("Text-\(names.count + 1)")
                    .appendingPathExtension(ShareInbox.textExtension)
                try Data(text.utf8).write(to: file, options: [.atomic, .completeFileProtection])
                names.append(file.lastPathComponent)
            }
            guard !names.isEmpty else { throw AttachmentError.download }
            guard ShareInbox.currentSession()?.key == snapshot.key else { throw CancellationError() }
            let folder = try ShareInbox.commitJob(in: staging, accountKey: snapshot.key, recipients: recipients, photos: names)
            pendingFolder = folder
            try await ShareInbox.sendHTTPSJob(in: folder, snapshot: snapshot, session: session)
            close()
        } catch DiagnosticSubmissionError.credentialsRejected {
            self.error = String(localized: "Open Crocodile Call once to renew sharing access, then retry.")
        } catch let failure as DiagnosticSubmissionError {
            self.error = failure.diagnosticCode
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func message(from provider: NSItemProvider) async throws -> String {
        var text: String?
        if provider.hasItemConformingToTypeIdentifier(UTType.text.identifier) {
            text = try? await loadString(from: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let text, !text.isEmpty {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               let link = try? await loadLink(from: provider), !text.contains(link) {
                return text + "\n" + link
            }
            return text
        }
        return try await loadLink(from: provider)
    }

    private func loadLink(from provider: NSItemProvider) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: NSURL.self) { item, error in
                guard let url = item as? URL,
                      let link = ShareInbox.webURL(url.absoluteString)?.absoluteString else {
                    continuation.resume(throwing: error ?? AttachmentError.download)
                    return
                }
                continuation.resume(returning: link)
            }
        }
    }

    private func loadString(from provider: NSItemProvider) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: NSString.self) { item, error in
                if let text = item as? String {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(throwing: error ?? AttachmentError.download)
                }
            }
        }
    }

    private func documentType(for provider: NSItemProvider) -> UTType? {
        if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) { return .pdf }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           (provider.suggestedName as NSString?)?.pathExtension.lowercased() == "txt" ||
            provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return .plainText
        }
        return nil
    }

    private func stageDocument(_ provider: NSItemProvider, type: UTType, index: Int, in staging: URL) async throws -> URL {
        let suffix = type == .pdf ? "pdf" : "txt"
        let suggested = ((provider.suggestedName ?? "Document") as NSString).lastPathComponent
        let stem = (suggested as NSString).pathExtension.lowercased() == suffix
            ? (suggested as NSString).deletingPathExtension : suggested
        let safeStem = stem.isEmpty || stem == "." || stem == ".." || stem.utf8.count > 200 ? "Document" : stem
        // Queue filenames are flat, so disambiguate only when the original name is already staged.
        let original = staging.appendingPathComponent(safeStem).appendingPathExtension(suffix)
        let destination = FileManager.default.fileExists(atPath: original.path)
            ? staging.appendingPathComponent("Document-\(index + 1)-" + safeStem).appendingPathExtension(suffix)
            : original
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { source, error in
                do {
                    guard let source else { throw error ?? AttachmentError.download }
                    let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard (1...ShareInbox.maxBytes).contains(size) else { throw AttachmentError.size }
                    try FileManager.default.copyItem(at: source, to: destination)
                    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                          ofItemAtPath: destination.path)
                    continuation.resume(returning: destination)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func stageMedia(_ provider: NSItemProvider, index: Int, in staging: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let isImage = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            let expected: UTType = isImage ? .image : .movie
            let type = provider.registeredTypeIdentifiers.compactMap { UTType($0) }.first {
                $0.conforms(to: expected)
            } ?? expected
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                do {
                    guard let url else { throw error ?? AttachmentError.download }
                    let resource = try url.resourceValues(forKeys: [.fileSizeKey])
                    let limit = isImage ? ShareInbox.maxBytes : ShareInbox.maxVideoBytes
                    guard (1...limit).contains(resource.fileSize ?? 0) else {
                        throw isImage ? AttachmentError.size : AttachmentError.videoSize
                    }
                    let suffix: String
                    if isImage {
                        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                              let imageType = CGImageSourceGetType(source),
                              let extensionName = UTType(imageType as String)?.preferredFilenameExtension else {
                            throw AttachmentError.download
                        }
                        suffix = extensionName
                    } else if ShareInbox.isVideo(named: url.lastPathComponent) {
                        suffix = url.pathExtension
                    } else if let extensionName = type.preferredFilenameExtension,
                              ShareInbox.isVideo(named: "Video." + extensionName) {
                        suffix = extensionName
                    } else {
                        throw AttachmentError.download
                    }
                    let prefix = isImage ? "Photo" : "Video"
                    let destination = staging.appendingPathComponent(prefix + String(format: "-%02d", index + 1))
                        .appendingPathExtension(suffix)
                    try FileManager.default.copyItem(at: url, to: destination)
                    if isImage {
                        Self.prepareThumbnail(from: destination)
                    }
                    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                          ofItemAtPath: destination.path)
                    continuation.resume(returning: destination)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private nonisolated static func prepareThumbnail(from file: URL) {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 660
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              let output = CGImageDestinationCreateWithURL(ShareInbox.stagedThumbnail(for: file) as CFURL,
                                                           UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary)
        CGImageDestinationFinalize(output)
    }

}
