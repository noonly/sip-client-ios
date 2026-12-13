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

struct CPIMMessage {
    static let type = "message/cpim"
    static let notificationType = "message/imdn+xml"
    private static let namespace = "<urn:ietf:params:imdn>"
    private static let separator = "\r\n\r\n"

    private struct Headers {
        let lines: [String]
        func header(_ name: String) -> String? {
            let prefix = name.lowercased() + ":"
            return lines.first { $0.lowercased().hasPrefix(prefix) }
                .map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
        }
    }

    let id: String?
    let sentAt: Date?
    let replyReference: String?
    let dispositions: Set<String>
    let contentType: String
    let body: String

    init?(_ packet: String) {
        guard let outer = packet.range(of: Self.separator),
              let inner = packet[outer.upperBound...].range(of: Self.separator) else { return nil }
        let headers = Headers(lines: packet[..<outer.lowerBound].components(separatedBy: "\r\n"))
        let mime = Headers(lines: packet[outer.upperBound..<inner.lowerBound].components(separatedBy: "\r\n"))
        guard let type = mime.header("Content-Type")?.split(separator: ";").first else { return nil }
        contentType = type.trimmingCharacters(in: .whitespaces).lowercased()
        body = String(packet[inner.upperBound...])
        if let length = mime.header("Content-Length"),
           Int(length) != body.utf8.count { return nil }

        let prefix = headers.lines.lazy.compactMap { line -> String? in
            guard line.lowercased().hasPrefix("ns:") else { return nil }
            let parts = line.dropFirst(3).split(whereSeparator: \.isWhitespace)
            return parts.count == 2 && parts[1] == Self.namespace ? String(parts[0]) + "." : nil
        }.first ?? "imdn."
        sentAt = headers.header("DateTime").flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        }
        id = headers.header(prefix + "Message-ID")
        let rcsPrefix = headers.lines.lazy.compactMap { line -> String? in
            guard line.lowercased().hasPrefix("ns:") else { return nil }
            let parts = line.dropFirst(3).split(whereSeparator: \.isWhitespace)
            return parts.count == 2 && parts[1] == "<http://www.gsma.com>" ? String(parts[0]) + "." : nil
        }.first
        if let rcsPrefix, headers.header(rcsPrefix + "Reference-Type")?.lowercased() == "reply" {
            replyReference = headers.header(rcsPrefix + "Reference-ID").flatMap { reference in
                (1...128).contains(reference.utf8.count) && reference.utf8.allSatisfy { (33...126).contains($0) } ? reference : nil
            }
        } else {
            replyReference = nil
        }

        dispositions = Set((headers.header(prefix + "Disposition-Notification") ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
    }

    static func text(_ body: String, id: UUID, from: String, to: String,
                     sentAt: Date, reference: String?) -> String {
        let replyHeaders = reference.map {
            ["NS: rcs <http://www.gsma.com>", "rcs.Reference-ID: \($0)", "rcs.Reference-Type: Reply"]
        } ?? []
        return encode(body, from: from, to: to, id: id, sentAt: sentAt, disposition: "positive-delivery, display",
                      mime: "text/plain; charset=UTF-8", additionalHeaders: replyHeaders)
    }

    static func receipt(for id: String, displayed: Bool, from: String, to: String) -> String {
        let display = displayed ? "display" : "delivery"
        let state = displayed ? "displayed" : "delivered"
        let safeID = id.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let date = Date.now.formatted(.iso8601)
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <imdn xmlns="urn:ietf:params:xml:ns:imdn"><message-id>\(safeID)</message-id><datetime>\(date)</datetime><\(display)-notification><status><\(state)/></status></\(display)-notification></imdn>
        """
        return encode(xml, from: from, to: to, id: UUID(), sentAt: .now, disposition: nil, mime: notificationType)
    }

    private static func encode(_ body: String, from: String, to: String, id: UUID,
                               sentAt: Date, disposition: String?, mime: String, additionalHeaders: [String] = []) -> String {
        var headers = [
            "From: <\(from)>", "To: <\(to)>", "DateTime: \(sentAt.formatted(.iso8601))",
            "NS: imdn \(namespace)", "imdn.Message-ID: \(id.uuidString)"
        ]
        if let disposition { headers.append("imdn.Disposition-Notification: \(disposition)") }
        headers += additionalHeaders
        headers += ["", "Content-Type: \(mime)"]
        if disposition == nil { headers.append("Content-Disposition: notification") }
        headers += ["Content-Length: \(body.utf8.count)", "", body]
        return headers.joined(separator: "\r\n")
    }
}
