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
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        let snapshot = ShareInbox.currentSession().flatMap { $0.account() == nil ? nil : $0 }
        let content = PhotoShareForm(providers: providers, snapshot: snapshot) { [weak self] in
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

private struct PhotoShareForm: View {
    let providers: [NSItemProvider]
    let snapshot: ShareInbox.Session?
    let close: () -> Void

    @State private var number = ""
    @State private var files: [URL] = []
    @State private var sentCount = 0
    @State private var lockedRecipient: String?
    @State private var sending = false
    @State private var error: String?

    private var recipient: String { number.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                if let snapshot {
                    Section {
                        TextField("Extension Number", text: $number)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(lockedRecipient != nil)
                        if sending { ProgressView(value: Double(sentCount), total: Double(max(1, providers.count))) }
                        if let error { Text(error).foregroundStyle(.red) }
                    }
                    if !snapshot.recipients.isEmpty {
                        Section("Contacts") {
                            ForEach(snapshot.recipients) { user in
                                Button { number = user.number } label: {
                                    HStack {
                                        Text(user.name).foregroundStyle(.primary)
                                        if user.name != user.number {
                                            Text(user.number).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if recipient == user.number {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                                .disabled(lockedRecipient != nil)
                            }
                        }
                    }
                } else {
                    Text("Open Crocodile Call and sign in before sharing photos.")
                }
            }
            .disabled(sending)
            .navigationTitle("Share Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: close).disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        let destination = recipient
                        sending = true
                        error = nil
                        Task { await sendPhotos(to: destination) }
                    }
                    .disabled(sending || snapshot == nil ||
                              !SIPAccount.validUser(recipient) || recipient == snapshot?.user ||
                              !(1...10).contains(providers.count))
                }
            }
        }
    }

    @MainActor
    private func sendPhotos(to destination: String) async {
        defer { sending = false }
        guard let snapshot, let account = snapshot.account(), AccountSession.supports(account),
              ShareInbox.currentSession()?.key == snapshot.key else {
            error = String(localized: "Open Crocodile Call and sign in before sharing photos.")
            return
        }

        do {
            if files.isEmpty { files = try await preparePhotos() }
            let folder = try ShareInbox.sentFolder(account)
            let session = AccountSession()
            let attachments = AttachmentService(account: account, session: session, outgoingRoot: folder)
            let sip = SIPClient(account: account)
            defer { sip.close() }
            _ = try await sip.start(registering: false)
            for file in files.dropFirst(sentCount) {
                guard ShareInbox.currentSession()?.key == snapshot.key else { throw CancellationError() }
                let data = try Data(contentsOf: file)
                let attachment = try await attachments.upload(data, name: file.lastPathComponent,
                                                              kind: .image, recipient: destination)
                let id = UUID()
                let date = Date.now
                let body = TrackedMessage(id: id, text: try attachment.wireText(sentAt: date))
                let status = try await sip.message(to: destination, body: body.body, messageID: id)
                lockedRecipient = destination
                sentCount += 1
                try ShareInbox.record(.init(id: id, recipient: destination, sentAt: date,
                                            status: status, attachment: attachment), in: folder)
            }
            if let directory = files.first?.deletingLastPathComponent() {
                try? FileManager.default.removeItem(at: directory)
            }
            close()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func preparePhotos() async throws -> [URL] {
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        var files: [URL] = []
        do {
            for (index, provider) in providers.enumerated() {
                files.append(try await stagePhoto(provider, index: index, in: staging))
            }
            return files
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }

    private func stagePhoto(_ provider: NSItemProvider, index: Int, in staging: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let type = provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .image) == true
            } ?? UTType.image.identifier
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    guard let url else { throw error ?? AttachmentError.download }
                    let resource = try url.resourceValues(forKeys: [.fileSizeKey])
                    guard (1...ShareInbox.maxBytes).contains(resource.fileSize ?? 0) else {
                        throw AttachmentError.size
                    }
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                          let imageType = CGImageSourceGetType(source),
                          let suffix = UTType(imageType as String)?.preferredFilenameExtension else {
                        throw AttachmentError.download
                    }
                    let destination = staging.appendingPathComponent(String(format: "Photo-%02d", index + 1))
                        .appendingPathExtension(suffix)
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: destination)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
