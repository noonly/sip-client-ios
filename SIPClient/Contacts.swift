import ImageIO
import PhotosUI
import SwiftUI
import UIKit

struct SIPContact: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var address = ""
    var company = ""
    var title = ""
    var email: String?
    var telephone: String?
    var homeAddress: String?
    var notes = ""
    var avatar: Data?

    var accountID: String { ContactAddress(address)?.user ?? "" }
    var displayName: String { name.isEmpty ? accountID : name }

    func displayName(fallback: String) -> String { name.isEmpty ? fallback : name }

    @MainActor
    static func loadOrInitialize(accountKey: String) throws -> Data {
        let file = try fileURL(accountKey: accountKey)
        do {
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let support = Self(name: "Support", address: "1006", email: "support@amazonberry.win",
                               avatar: UIImage(named: "LoginIcon")?.pngData())
            let data = try JSONEncoder().encode([support])
            try store(data, accountKey: accountKey)
            return data
        }
    }

    static func store(_ data: Data, accountKey: String) throws {
        let file = try fileURL(accountKey: accountKey)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func fileURL(accountKey: String) throws -> URL {
        try ShareInbox.accountDirectory(accountKey).appendingPathComponent("Contacts", isDirectory: true)
            .appendingPathComponent("contacts.json")
    }

    static func load(_ data: Data) -> [Self] {
        (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    static func saving(_ contact: Self, in data: Data) -> Data? {
        var updated = load(data)
        if let index = updated.firstIndex(where: { $0.id == contact.id }) {
            updated[index] = contact
        } else {
            updated.append(contact)
        }
        return try? JSONEncoder().encode(updated)
    }

    static func deleting(_ id: UUID, in data: Data) -> Data? {
        try? JSONEncoder().encode(load(data).filter { $0.id != id })
    }

    static func byRecipient(_ data: Data, account: SIPAccount?) -> [String: Self] {
        load(data).reversed().reduce(into: [:]) { contacts, contact in
            guard let recipient = ContactAddress(contact.address)?.recipient(for: account) else { return }
            if let current = contacts[recipient], !current.name.isEmpty || contact.name.isEmpty { return }
            contacts[recipient] = contact
        }
    }
}

private struct ContactAddress {
    let user: String
    let host: String?
    let port: Int?
    let secure: Bool
    let transport: String?

    init?(_ value: String) {
        let uri = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if SIPAccount.validUser(uri) {
            user = uri
            host = nil
            port = nil
            secure = false
            transport = nil
            return
        }

        secure = uri.lowercased().hasPrefix("sips:")
        let schemeLength = secure ? 5 : uri.lowercased().hasPrefix("sip:") ? 4 : 0
        let parts = uri.dropFirst(schemeLength).split(separator: ";", omittingEmptySubsequences: false)
        guard let address = parts.first,
              let components = URLComponents(string: "sip://\(address)"),
              let user = components.user, SIPAccount.validUser(user),
              let host = components.host, !host.isEmpty,
              components.password == nil, components.path.isEmpty,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        self.user = user
        self.host = host.lowercased()
        port = components.port
        transport = parts.dropFirst().first { $0.lowercased().hasPrefix("transport=") }
            .map { String($0.dropFirst("transport=".count)).lowercased() }
    }

    func recipient(for account: SIPAccount?) -> String? {
        guard let account, !secure, transport == nil || transport == "udp",
              host == nil || host == account.host.lowercased(),
              port == nil || port == Int(account.port) else { return nil }
        return user
    }
}

struct ContactsPage: View {
    @ObservedObject var model: PhoneModel
    private var account: SIPAccount? { model.account }
    let dial: (String) -> Void
    let openMessages: (String) -> Void
    @State private var editing: SIPContact?
    @State private var selectedContact: UUID?
    @State private var contactToDelete: SIPContact?

    private var contacts: [SIPContact] {
        SIPContact.load(model.contactsData)
    }

    var body: some View {
        List(contacts.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }) { contact in
            Button {
                selectedContact = contact.id
            } label: {
                HStack(spacing: 12) {
                    ContactAvatar(data: contact.avatar, size: 40)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(contact.displayName).font(.headline).lineLimit(1)
                        if !contact.name.isEmpty {
                            Text(contact.accountID).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if !contact.company.isEmpty {
                            Text(contact.company).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(role: .destructive) {
                    contactToDelete = contact
                } label: {
                    Label(AppLanguage.text("删除好友"), systemImage: "trash")
                }
            }
            .swipeActions(allowsFullSwipe: false) {
                Button(AppLanguage.text("编辑"), systemImage: "pencil") { editing = contact }.tint(.blue)
            }
        }
        .overlay {
            if contacts.isEmpty { ContentUnavailableView(AppLanguage.text("暂无好友"), systemImage: "person.crop.rectangle") }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Spacer()
                Button {
                    editing = SIPContact()
                } label: {
                    Image(systemName: "person.badge.plus")
                        .font(.title2.weight(.semibold))
                        .frame(width: 54, height: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .accessibilityLabel(AppLanguage.text("添加好友"))
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        }
        .navigationTitle(AppLanguage.text("通讯录"))
        .alert(AppLanguage.text("删除好友"), isPresented: Binding(
            get: { contactToDelete != nil },
            set: { if !$0 { contactToDelete = nil } }
        ), presenting: contactToDelete) { contact in
            Button(AppLanguage.text("删除好友"), role: .destructive) {
                if let data = SIPContact.deleting(contact.id, in: model.contactsData) { _ = model.saveContacts(data) }
            }
            Button(AppLanguage.text("取消"), role: .cancel) {}
        } message: { contact in
            Text(contact.displayName)
        }
        .navigationDestination(item: $selectedContact) { id in
            ContactDetails(id: id, model: model, dial: dial, openMessages: openMessages)
        }
        .navigationDestination(item: $editing) { contact in
            let existing = contacts.contains { $0.id == contact.id }
            ContactEditor(draft: contact, existing: existing, save: save)
        }
    }

    private func save(_ contact: SIPContact) -> Bool {
        guard let data = SIPContact.saving(contact, in: model.contactsData) else { return false }
        return model.saveContacts(data)
    }
}

struct ContactAvatar: View {
    let data: Data?
    let size: CGFloat

    var body: some View {
        Group {
            if let data, let avatar = UIImage(data: data) {
                Image(uiImage: avatar)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.tint)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

struct ContactDetails: View {
    let id: UUID?
    var fallbackRecipient: String? = nil
    @ObservedObject var model: PhoneModel
    private var account: SIPAccount? { model.account }
    let dial: (String) -> Void
    let openMessages: (String) -> Void

    @State private var editing = false

    private var contact: SIPContact? {
        guard let id else { return nil }
        return SIPContact.load(model.contactsData).first { $0.id == id }
    }

    var body: some View {
        Group {
            if let contact = contact ?? fallbackRecipient.map({ SIPContact(address: $0) }) {
                let recipient = ContactAddress(contact.address)?.recipient(for: account)
                List {
                    Section {
                        VStack(spacing: 10) {
                            ContactAvatar(data: contact.avatar, size: 76)
                            Text(contact.displayName).font(.title2.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)

                        HStack(spacing: 12) {
                            Button {
                                if let recipient { dial(recipient) }
                            } label: {
                                Label(AppLanguage.text("通话"), systemImage: "phone")
                                    .frame(maxWidth: .infinity, minHeight: 32)
                            }
                            Button {
                                if let recipient { openMessages(recipient) }
                            } label: {
                                Label(AppLanguage.text("信息"), systemImage: "message")
                                    .frame(maxWidth: .infinity, minHeight: 32)
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(recipient == nil)
                    } footer: {
                        if recipient == nil { Text(AppLanguage.text("当前账号无法与此好友通话或发送消息。")) }
                    }

                    Section(AppLanguage.text("详细信息")) {
                        detail(AppLanguage.text("账号 ID"), contact.accountID)
                        detail(AppLanguage.text("公司"), contact.company)
                        detail(AppLanguage.text("职位"), contact.title)
                        detail(AppLanguage.text("邮件"), contact.email)
                        detail(AppLanguage.text("电话"), contact.telephone)
                        detail(AppLanguage.text("住宅地址"), contact.homeAddress)
                        if !contact.notes.isEmpty { detail(AppLanguage.text("备注"), contact.notes) }
                    }
                }
            } else {
                ContentUnavailableView(AppLanguage.text("找不到好友"), systemImage: "person.crop.circle.badge.questionmark")
            }
        }
        .navigationTitle(AppLanguage.text("好友详情"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if contact != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLanguage.text("编辑")) { editing = true }
                }
            }
        }
        .navigationDestination(isPresented: $editing) {
            if let contact {
                ContactEditor(draft: contact, existing: true) { updated in
                    guard let data = SIPContact.saving(updated, in: model.contactsData) else { return false }
                    return model.saveContacts(data)
                }
            }
        }
    }

    private func detail(_ title: String, _ value: String?) -> some View {
        let isEmpty = value?.isEmpty ?? true
        return LabeledContent(title) {
            Text(isEmpty ? AppLanguage.text("未填写") : (value ?? ""))
                .foregroundStyle(isEmpty ? .tertiary : .secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

struct ContactEditor: View {
    @State private var draft: SIPContact
    @State private var accountInput: String

    init(draft: SIPContact, existing: Bool, save: @escaping (SIPContact) -> Bool) {
        _draft = State(initialValue: draft)
        _accountInput = State(initialValue: draft.accountID)
        self.existing = existing
        self.save = save
    }

    private var accountID: String { accountInput.trimmingCharacters(in: .whitespacesAndNewlines) }

    let existing: Bool
    let save: (SIPContact) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var loadingPhoto = false
    @State private var failure: String?

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    ContactAvatar(data: draft.avatar, size: 76)
                    PhotosPicker(selection: $selectedPhoto, matching: .images) {
                        if loadingPhoto { ProgressView() }
                        else { Text(draft.avatar == nil ? AppLanguage.text("设置头像") : AppLanguage.text("更换头像")) }
                    }
                    .disabled(loadingPhoto)
                    if draft.avatar != nil {
                        Button(AppLanguage.text("移除头像"), role: .destructive) { draft.avatar = nil }
                            .font(.footnote)
                            .disabled(loadingPhoto)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            Section {
                TextField(AppLanguage.text("姓名"), text: $draft.name).textContentType(.name)
                TextField(AppLanguage.text("账号 ID"), text: $accountInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(AppLanguage.text("公司名称"), text: $draft.company).textContentType(.organizationName)
                TextField(AppLanguage.text("职位"), text: $draft.title).textContentType(.jobTitle)
                TextField(AppLanguage.text("邮件"), text: optionalField(\.email))
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(AppLanguage.text("电话"), text: optionalField(\.telephone))
                    .textContentType(.telephoneNumber)
                    .keyboardType(.phonePad)
                TextField(AppLanguage.text("住宅地址"), text: optionalField(\.homeAddress), axis: .vertical)
                    .textContentType(.fullStreetAddress)
                    .lineLimit(1...4)
            } header: {
                Text(AppLanguage.text("好友资料"))
            } footer: {
                if !accountInput.isEmpty, !SIPAccount.validUser(accountID) {
                    Text(AppLanguage.text("请输入有效的账号，例如 1001。"))
                }
            }
            Section(AppLanguage.text("备注")) {
                TextField(AppLanguage.text("添加备注"), text: $draft.notes, axis: .vertical)
                    .lineLimit(2...5)
            }
        }
        .navigationTitle(existing ? AppLanguage.text("编辑好友") : AppLanguage.text("添加好友"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(AppLanguage.text("保存")) { saveDraft() }
                    .disabled(!SIPAccount.validUser(accountID) || loadingPhoto)
            }
        }
        .task(id: selectedPhoto) { if let selectedPhoto { await loadAvatar(selectedPhoto) } }
        .alert(AppLanguage.text("通讯录"), isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private func optionalField(_ field: WritableKeyPath<SIPContact, String?>) -> Binding<String> {
        Binding(get: { draft[keyPath: field] ?? "" },
                set: { draft[keyPath: field] = $0.isEmpty ? nil : $0 })
    }

    private func saveDraft() {
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep the original routing scope when only editing a legacy contact’s profile.
        if accountID != draft.accountID { draft.address = accountID }
        draft.company = draft.company.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        for field in [\SIPContact.email, \SIPContact.telephone, \SIPContact.homeAddress] {
            let value = draft[keyPath: field]?.trimmingCharacters(in: .whitespacesAndNewlines)
            draft[keyPath: field] = value?.isEmpty == false ? value : nil
        }
        if save(draft) { dismiss() }
        else { failure = AppLanguage.text("无法保存好友资料，请重试。") }
    }

    private func loadAvatar(_ photo: PhotosPickerItem) async {
        loadingPhoto = true
        defer {
            loadingPhoto = false
            if selectedPhoto == photo { selectedPhoto = nil }
        }
        do {
            guard let data = try await photo.loadTransferable(type: Data.self), !Task.isCancelled else { return }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 256
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let avatar = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.82) else {
                failure = AppLanguage.text("无法读取这张图片。")
                return
            }
            draft.avatar = avatar
        } catch {
            if !Task.isCancelled { failure = AppLanguage.text("无法读取这张图片。") }
        }
    }
}
