import Darwin
import Foundation

enum AppBuildInfo {
    static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    static let buildRevision: String? = {
        guard let url = Bundle.main.url(forResource: "GitRevision", withExtension: "txt"),
              let revision = try? String(contentsOf: url, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !revision.isEmpty else { return nil }
        return revision
    }()
}

enum SIPUserAgent {
    static let value: String = {
        let model: String
        if let simulatedModel = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"],
           !simulatedModel.isEmpty {
            model = simulatedModel
        } else {
            var system = utsname()
            if uname(&system) == 0 {
                model = withUnsafeBytes(of: system.machine) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
            } else {
                model = "Unknown"
            }
        }
        let version = AppBuildInfo.appVersion ?? "Unknown"
        let revision = AppBuildInfo.buildRevision ?? "Unknown"
        return "AamzonBerry/\(version)(\(revision)) \(model)"
    }()
}

struct SIPAccount {
    var host: String
    var port: UInt16
    var user: String
    var password: String

    var storageKey: String { ShareInbox.accountKey(user: user, host: host) }
    var identity: String { "sip:\(user)@\(host)" }
    var registrar: String { "sip:\(host):\(port)" }

    static func validUser(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9_.+~-]{1,64}$"#, options: .regularExpression) != nil
    }
}

enum SIPError: LocalizedError {
    case connection, timeout, authentication, response(Int), tooLong, originalMessageUnavailable

    var errorDescription: String? {
        switch self {
        case .connection: AppLanguage.text("无法连接 SIP 服务器。")
        case .timeout: AppLanguage.text("SIP 服务器未及时响应。")
        case .authentication: AppLanguage.text("无法完成 SIP Digest 认证。")
        case .response(let status) where [401, 403, 407].contains(status):
            AppLanguage.text("SIP 服务器拒绝授权（\(status)）。请确认分机号和 SIP 密码。")
        case .response(404): AppLanguage.text("SIP 服务器找不到该分机（404）。请确认分机号。")
        case .response(let status): AppLanguage.text("服务器返回 SIP \(status)。")
        case .tooLong: AppLanguage.text("消息过长。请缩短后重试。")
        case .originalMessageUnavailable: AppLanguage.text("找不到原消息")
        }
    }
}
