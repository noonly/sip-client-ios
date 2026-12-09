import SwiftUI
import UniformTypeIdentifiers

private enum StorageCategory: CaseIterable, Identifiable, Sendable {
    case videos, images, files, messages

    var id: Self { self }

    var title: String {
        switch self {
        case .videos: AppLanguage.text("视频缓存")
        case .images: AppLanguage.text("图片缓存")
        case .files: AppLanguage.text("文件和其他附件")
        case .messages: AppLanguage.text("聊天记录")
        }
    }
}

private struct StorageSnapshot: Sendable {
    let capacity: Int64
    let available: Int64
    let app: Int64
    let videos: Int64
    let images: Int64
    let files: Int64

    var used: Int64 { max(0, capacity - available) }
    var usedFraction: Double { capacity > 0 ? min(1, Double(used) / Double(capacity)) : 0 }
}

private enum AppStorageFiles {
    private static let keys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey
    ]

    private static var attachmentRoots: [URL] {
        [
            URL.applicationSupportDirectory.appendingPathComponent("SIPAttachments", isDirectory: true),
            URL.applicationSupportDirectory.appendingPathComponent("SIPReceivedAttachments", isDirectory: true),
            URL.cachesDirectory.appendingPathComponent("SIPAttachments", isDirectory: true)
        ]
    }

    static func snapshot(home: URL, bundle: URL, group: URL?) -> StorageSnapshot {
        let disk = try? FileManager.default.attributesOfFileSystem(forPath: home.path)
        let capacity = (disk?[.systemSize] as? NSNumber)?.int64Value ?? 0
        let free = (disk?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        let appSize = [home, bundle, group].compactMap { $0 }.reduce(Int64(0)) { total, root in
            total + regularFiles(in: root, includeHidden: true).reduce(Int64(0)) { $0 + $1.size }
        }
        var videos: Int64 = 0
        var images: Int64 = 0
        var files: Int64 = 0
        for item in attachments() {
            switch category(of: item.url) {
            case .videos: videos += item.size
            case .images: images += item.size
            default: files += item.size
            }
        }
        return StorageSnapshot(capacity: capacity, available: free, app: appSize, videos: videos, images: images, files: files)
    }

    static func clear(_ category: StorageCategory) throws {
        guard category != .messages else { return }
        let manager = FileManager.default
        var firstError: Error?
        for item in attachments() where Self.category(of: item.url) == category {
            do {
                if category == .images {
                    try ChatImageThumbnails.preserve(from: item.url)
                }
                try manager.removeItem(at: item.url)
                let folder = item.url.deletingLastPathComponent()
                if (try? manager.contentsOfDirectory(atPath: folder.path).isEmpty) == true {
                    try? manager.removeItem(at: folder)
                }
            } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
                continue
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    private static func category(of file: URL) -> StorageCategory {
        let suffix = file.pathExtension.lowercased()
        if ShareInbox.isVideo(named: file.lastPathComponent) { return .videos }
        if ["heic", "heif", "jpg", "jpeg", "png", "gif", "webp", "tiff", "bmp", "avif"].contains(suffix)
            || UTType(filenameExtension: suffix)?.conforms(to: .image) == true { return .images }
        return .files
    }

    private static func attachments() -> [(url: URL, size: Int64)] {
        // The attachment layout is account hash / attachment ID / filename.
        attachmentRoots.flatMap { regularFiles(in: $0, includeHidden: false, depth: 3) }
    }

    private static func regularFiles(in root: URL, includeHidden: Bool,
                                     depth: Int? = nil) -> [(url: URL, size: Int64)] {
        guard let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: includeHidden ? [] : .skipsHiddenFiles
        ) else { return [] }
        var result: [(URL, Int64)] = []
        while let url = files.nextObject() as? URL {
            if let depth, files.level != depth { continue }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            result.append((url, Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)))
        }
        return result
    }
}

struct StorageManagementPage: View {
    @ObservedObject var model: PhoneModel
    @State private var snapshot: StorageSnapshot?
    @State private var pending: StorageCategory?
    @State private var cleaning = false
    @State private var failure: String?

    var body: some View {
        List {
            Section(AppLanguage.text("设备存储空间")) {
                if let snapshot {
                    ProgressView(value: snapshot.usedFraction)
                        .accessibilityLabel(AppLanguage.text("磁盘占用率"))
                    LabeledContent(AppLanguage.text("磁盘占用率"),
                                   value: snapshot.capacity > 0 ? snapshot.usedFraction.formatted(.percent.precision(.fractionLength(0))) : "—")
                    LabeledContent(AppLanguage.text("设备已用容量"), value: snapshot.capacity > 0
                        ? bytes(snapshot.used) + " / " + bytes(snapshot.capacity) : "—")
                    LabeledContent(AppLanguage.text("App 占用空间"), value: bytes(snapshot.app))
                } else {
                    ProgressView()
                }
            }

            Section {
                ForEach(StorageCategory.allCases.filter { $0 != .messages }) { category in
                    let size = size(for: category)
                    HStack {
                        Text(category.title)
                        Spacer()
                        Text(size.map(bytes) ?? "—")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button(AppLanguage.text("清理"), role: .destructive) { pending = category }
                            .buttonStyle(.borderless)
                            .disabled(cleaning || model.sending || size == nil || size == 0)
                    }
                }
                NavigationLink {
                    ChatHistoryStoragePage(model: model)
                } label: {
                    HStack {
                        Text(StorageCategory.messages.title)
                        Spacer()
                        Text(bytes(model.localChatHistoryBytes))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            } footer: {
                Text(AppLanguage.text("附件统计包含这台设备上各账号的本机副本。聊天记录统计当前账号。"))
            }
            if cleaning { ProgressView() }
        }
        .navigationTitle(AppLanguage.text("存储空间"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.history.count) { await refresh() }
        .refreshable { await refresh() }
        .alert(AppLanguage.text("清理存储空间"), isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { category in
            Button(AppLanguage.text("清理"), role: .destructive) {
                cleaning = true
                Task { await clean(category) }
            }
            Button(AppLanguage.text("取消"), role: .cancel) {}
        } message: { _ in
            Text(AppLanguage.text("附件的本机副本将被删除，清理后可能无法再次打开。"))
        }
        .alert(AppLanguage.text("清理失败"), isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private func size(for category: StorageCategory) -> Int64? {
        switch category {
        case .videos: snapshot?.videos
        case .images: snapshot?.images
        case .files: snapshot?.files
        case .messages: model.localChatHistoryBytes
        }
    }

    private func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file, spellsOutZero: false))
    }

    private func refresh() async {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let bundle = Bundle.main.bundleURL
        let group = try? ShareInbox.folder().deletingLastPathComponent()
        let value = await Task.detached(priority: .utility) {
            AppStorageFiles.snapshot(home: home, bundle: bundle, group: group)
        }.value
        if !Task.isCancelled { snapshot = value }
    }

    private func clean(_ category: StorageCategory) async {
        defer { cleaning = false }
        guard !model.sending else { return }
        do {
            try await Task.detached(priority: .utility) { try AppStorageFiles.clear(category) }.value
        } catch {
            failure = error.localizedDescription
        }
        model.attachmentCacheDidClear()
        await refresh()
    }
}

private struct ChatHistoryStoragePage: View {
    @ObservedObject var model: PhoneModel
    @AppStorage(SIPContact.storageKey) private var savedContacts = Data()
    @State private var selected: Set<String> = []
    @State private var pending: Set<String> = []

    private struct Row: Identifiable {
        let id: String
        let title: String
        let avatar: Data?
        let bytes: Int64
    }

    private var rows: [Row] {
        let contacts = SIPContact.byRecipient(savedContacts, account: model.account)
        return Dictionary(grouping: model.history, by: \.recipient).map { entry in
            let (recipient, messages) = entry
            let contact = contacts[recipient]
            let messageBytes = Int64((try? JSONEncoder().encode(messages))?.count ?? 0)
            let imageIDs = Set(messages.compactMap { message -> String? in
                guard let attachment = message.attachment, attachment.kind == .image else { return nil }
                return attachment.url.lastPathComponent
            })
            let bytes = imageIDs.reduce(messageBytes) { $0 + ChatImageThumbnails.size(for: $1) }
            return Row(id: recipient, title: contact?.displayName(fallback: recipient) ?? recipient,
                       avatar: contact?.avatar, bytes: bytes)
        }.sorted {
            $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
        }
    }

    var body: some View {
        let rows = self.rows
        let all = Set(rows.map(\.id))
        let effectiveSelection = selected.intersection(all)
        List(rows) { row in
            Button {
                if selected.contains(row.id) { selected.remove(row.id) }
                else { selected.insert(row.id) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: selected.contains(row.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    ContactAvatar(data: row.avatar, size: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title).foregroundStyle(.primary)
                        if row.title != row.id {
                            Text(row.id).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Text(row.bytes.formatted(.byteCount(style: .file, spellsOutZero: false)))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected.contains(row.id) ? .isSelected : [])
            .swipeActions(allowsFullSwipe: false) {
                Button(role: .destructive) { pending = [row.id] } label: {
                    Label(AppLanguage.text("删除聊天"), systemImage: "trash")
                }
                .disabled(model.sending || model.account == nil)
            }
        }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView(AppLanguage.text("暂无聊天记录"), systemImage: "bubble.left.and.bubble.right")
            }
        }
        .navigationTitle(AppLanguage.text("聊天记录"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(AppLanguage.text(effectiveSelection == all ? "取消全选" : "全选")) {
                    selected = effectiveSelection == all ? [] : all
                }
                .disabled(all.isEmpty)
            }
            ToolbarItem(placement: .bottomBar) {
                Button(role: .destructive) { pending = effectiveSelection } label: {
                    Label(AppLanguage.text("删除聊天"), systemImage: "trash")
                }
                .disabled(effectiveSelection.isEmpty || model.sending || model.account == nil)
            }
        }
        .alert(AppLanguage.text("删除聊天"), isPresented: Binding(
            get: { !pending.isEmpty }, set: { if !$0 { pending = [] } }
        ), presenting: pending) { recipients in
            Button(AppLanguage.text("删除聊天"), role: .destructive) {
                guard !model.sending, model.account != nil else { return }
                model.deleteConversations(recipients)
                selected.subtract(recipients)
            }
            Button(AppLanguage.text("取消"), role: .cancel) {}
        } message: { _ in
            Text(AppLanguage.text("将删除当前 SIP 账号在这台设备上的对应记录，删除后无法恢复。"))
        }
    }
}
