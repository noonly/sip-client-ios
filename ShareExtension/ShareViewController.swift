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
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter {
                $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
                $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ||
                $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
            }
        let snapshot = ShareInbox.currentSession()
        let content = MediaShareForm(providers: providers, snapshot: snapshot) { [weak self] in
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
    let snapshot: ShareInbox.Session?
    let close: () -> Void

    @State private var number = ""
    @State private var selected: [String] = []
    @State private var sending = false
    @State private var queued = false
    @State private var error: String?

    private var typedNumber: String { number.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                if queued {
                    Text("Ready to send. Open Crocodile Call to finish sending.")
                } else if let snapshot {
                    Section {
                        HStack {
                            TextField("Extension Number", text: $number)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button {
                                selected.append(typedNumber)
                                number = ""
                            } label: {
                                Image(systemName: "plus.circle")
                                    .accessibilityLabel(Text("Add Recipient"))
                            }
                            .buttonStyle(.borderless)
                            .disabled(!SIPAccount.validUser(typedNumber) || typedNumber == snapshot.user ||
                                      selected.contains(typedNumber))
                        }
                        if sending { ProgressView() }
                        if let error { Text(error).foregroundStyle(.red) }
                    }
                    Section("Contacts") {
                        ForEach(snapshot.recipients) { user in
                            recipientRow(user)
                        }
                        ForEach(selected.filter { number in !snapshot.recipients.contains { $0.number == number } },
                                id: \.self) { number in
                            recipientRow(.init(number: number, name: number))
                        }
                    }
                } else {
                    Text("Open Crocodile Call and sign in before sharing.")
                }
            }
            .disabled(sending)
            .navigationTitle("Share Media and Links")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if queued {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: close)
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: close).disabled(sending)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send") {
                            sending = true
                            error = nil
                            let recipients = selected
                            Task { await queueMedia(for: recipients) }
                        }
                        .disabled(sending || snapshot == nil || selected.isEmpty ||
                                  !(1...10).contains(providers.count))
                    }
                }
            }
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
            let staging = try ShareInbox.stageJob()
            defer { try? FileManager.default.removeItem(at: staging) }
            var names: [String] = []
            for (index, provider) in providers.enumerated() {
                let file: URL
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
                    provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    file = try await stageMedia(provider, index: index, in: staging)
                } else {
                    let link = try await webLink(from: provider)
                    file = staging.appendingPathComponent("Link-\(index + 1)")
                        .appendingPathExtension(ShareInbox.linkExtension)
                    try Data(link.utf8).write(to: file, options: [.atomic, .completeFileProtection])
                }
                if ShareInbox.isVideo(named: file.lastPathComponent) {
                    let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)
                    guard !tracks.isEmpty else { throw AttachmentError.download }
                }
                names.append(file.lastPathComponent)
            }
            guard ShareInbox.currentSession()?.key == snapshot.key else { throw CancellationError() }
            try ShareInbox.commitJob(in: staging, accountKey: snapshot.key, recipients: recipients, photos: names)
            queued = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func webLink(from provider: NSItemProvider) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: NSURL.self) { item, error in
                guard let url = item as? URL,
                      let link = ShareInbox.webURL(url.absoluteString)?.absoluteString else {
                    continuation.resume(throwing: error ?? AttachmentError.download)
                    return
                }
                guard link.utf8.count <= 1000 else {
                    continuation.resume(throwing: SIPError.tooLong)
                    return
                }
                continuation.resume(returning: link)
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
                    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                          ofItemAtPath: destination.path)
                    continuation.resume(returning: destination)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
