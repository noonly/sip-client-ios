import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {
    private let message = UILabel()
    private let save = UIButton(type: .system)
    private let cancel = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        preferredContentSize = CGSize(width: 320, height: 200)
        message.text = String(localized: "Add these photos to Crocodile Call.")
        message.numberOfLines = 0
        message.textAlignment = .center
        save.setTitle(String(localized: "Add Photos"), for: .normal)
        save.addTarget(self, action: #selector(importPhotos), for: .touchUpInside)
        cancel.setTitle(String(localized: "Cancel"), for: .normal)
        cancel.addTarget(self, action: #selector(close), for: .touchUpInside)
        let controls = UIStackView(arrangedSubviews: [cancel, save])
        controls.distribution = .fillEqually
        let stack = UIStackView(arrangedSubviews: [message, controls])
        stack.axis = .vertical
        stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20)
        ])
    }

    @objc private func close() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    @objc private func importPhotos() {
        save.isEnabled = false
        cancel.isEnabled = false
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        Task {
            do {
                guard !providers.isEmpty, providers.count <= 10 else { throw CocoaError(.fileReadUnsupportedScheme) }
                try await store(providers)
                message.text = String(localized: "Photos added. Open Crocodile Call to choose a recipient.")
                save.isHidden = true
                cancel.setTitle(String(localized: "Done"), for: .normal)
            } catch {
                message.text = String(localized: "Could not add photos. Select up to 10 photos, no larger than 10 MB each.")
                save.isEnabled = true
            }
            cancel.isEnabled = true
        }
    }

    private func store(_ providers: [NSItemProvider]) async throws {
        let manager = FileManager.default
        let root = try ShareInbox.folder()
        let batch = String(Int(Date.now.timeIntervalSince1970 * 1000)) + "-" + UUID().uuidString
        let staging = root.appendingPathComponent("." + batch, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        for (index, provider) in providers.enumerated() {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let type = provider.registeredTypeIdentifiers.first {
                    UTType($0)?.conforms(to: .image) == true
                } ?? UTType.image.identifier
                provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                    do {
                        let manager = FileManager.default
                        guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                        guard (1...ShareInbox.maxBytes).contains(size),
                              let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                              let type = CGImageSourceGetType(image),
                              let suffix = UTType(type as String)?.preferredFilenameExtension else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let file = staging.appendingPathComponent(String(format: "%02d", index + 1))
                            .appendingPathExtension(suffix)
                        try manager.copyItem(at: url, to: file)
                        try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
                        continuation.resume()
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        try manager.moveItem(at: staging, to: root.appendingPathComponent(batch, isDirectory: true))
    }
}
