import Foundation
import Security

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case japanese = "ja"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case vietnamese = "vi"
    case burmese = "my"
    case nepali = "ne"

    static let storageKey = "appLanguage"

    var id: Self { self }

    var title: String {
        switch self {
        case .system: Self.text("跟随系统")
        case .english: "English"
        case .japanese: "日本語"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .vietnamese: "Tiếng Việt"
        case .burmese: "မြန်မာ"
        case .nepali: "नेपाली"
        }
    }

    private static var current: Self {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .system
    }

    var locale: Locale {
        self == .system ? .autoupdatingCurrent : Locale(identifier: rawValue)
    }

    static var formattingLocale: Locale { current.locale }

    static func text(_ key: String.LocalizationValue, table: String? = nil) -> String {
        let language = current
        let bundle: Bundle
        if language != .system,
           let url = Bundle.main.url(forResource: language.rawValue, withExtension: "lproj"),
           let localized = Bundle(url: url) {
            bundle = localized
        } else {
            bundle = .main
        }
        return String(localized: key, table: table, bundle: bundle, locale: language.locale)
    }
}

struct TrackedMessage {
    static let prefix = "SIPCLIENT-MESSAGE:"
    let id: UUID
    let text: String

    var body: String { Self.prefix + id.uuidString + ":" + text }

    init(id: UUID, text: String) {
        self.id = id
        self.text = text
    }

    init?(_ body: String) {
        guard body.hasPrefix(Self.prefix) else { return nil }
        let payload = body.dropFirst(Self.prefix.count)
        let idLength = 36
        guard payload.count > idLength, let id = UUID(uuidString: String(payload.prefix(idLength))),
              payload.dropFirst(idLength).first == ":" else { return nil }
        self.init(id: id, text: String(payload.dropFirst(idLength + 1)))
    }
}

enum SavedSIPPassword {
    private static let service = "local.sip.extensionclient.credentials"

    static func load(for account: String, accessGroup: String? = nil) -> String? {
        var query = attributes(for: account, accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ password: String, for account: String, accessGroup: String? = nil) -> Bool {
        guard !password.isEmpty else { return false }
        let query = attributes(for: account, accessGroup: accessGroup)
        let value = [kSecValueData as String: Data(password.utf8)]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query.merging(value) { original, _ in original }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove(for account: String, accessGroup: String? = nil) {
        SecItemDelete(attributes(for: account, accessGroup: accessGroup) as CFDictionary)
    }

    private static func attributes(for account: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }
}
