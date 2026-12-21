import Foundation
import Security

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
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
        case .korean: "한국어"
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

enum SavedSIPPassword {
    private static let service = "local.sip.extensionclient.credentials"

    static func accountKeys() throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        let items = result as? [[String: Any]] ?? []
        return items.sorted {
            let lhs = $0[kSecAttrModificationDate as String] as? Date ?? .distantPast
            let rhs = $1[kSecAttrModificationDate as String] as? Date ?? .distantPast
            return lhs > rhs
        }.compactMap { $0[kSecAttrAccount as String] as? String }
    }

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
        // PushKit can wake the app with the screen locked after the first unlock.
        let value: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        let item = query.merging(value) { original, _ in original }
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func remove(for account: String, accessGroup: String? = nil) -> OSStatus {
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
