import SwiftUI
import UIKit

#if !PHOTO_SHARE_EXTENSION
struct DiagnosticReport: Sendable {
    static let maxBytes = 1024 * 1024
    let text: String
    let truncated: Bool

    private static let date = #"\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\]"#
    private static let id = #"[A-Za-z0-9_.+~@%\-]{1,128}"#
    private static let user = #"[A-Za-z0-9_.+~\-]{1,64}"#
    private static let methods: Set<String> = ["MESSAGE", "INVITE", "ACK", "CANCEL", "BYE", "PRACK", "UPDATE", "INFO"]
    private static let events = try! NSRegularExpression(pattern: [
        "^\(date) MESSAGE Outgoing id=\(id) type=(?:text|voice|image|file) from=\(user) to=\(user)$",
        "^\(date) MESSAGE Sent id=\(id) status=[1-6][0-9]{2} from=\(user) to=\(user)$",
        "^\(date) MESSAGE Incoming id=\(id) type=(?:text|voice|image|file) from=\(user) to=\(user) state=(?:Read|Delivered)$",
        "^\(date) MESSAGE Read id=\(id) from=\(user) to=\(user)$",
        "^\(date) RECEIPT (?:Incoming|Outgoing) id=\(id) from=\(user) to=\(user) state=(?:Read|Delivered)(?: status=(?:[1-6][0-9]{2}|failed))?$",
        "^\(date) CALL state=[A-Za-z]{1,32} id=\(id) from=\(user) to=\(user) reason=[A-Za-z]{1,32}$",
        "^\(date) ATTACHMENT Download id=\(id) type=(?:text|voice|image|file) status=(?:[1-5][0-9]{2}|Network|Auth|InvalidFile|LocalFile)$",
        "^\(date) REGISTER state=[A-Za-z]{1,32} code=[0-9]{1,3} reason=[A-Za-z]{1,32}$"
    ].joined(separator: "|"))
    // Keep the extended allowlist in sync with cloudflare/diagnostics/worker.mjs.
    private static let extended = try! NSRegularExpression(pattern: [
        "^\(date) APP active=(?:true|false)$",
        "^\(date) COMPOSER focus=(?:true|false)$",
        "^\(date) COMPOSER keyboard=(?:shown|hidden)$",
        "^\(date) COMPOSER tap id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12} focused=(?:true|false) editor=(?:true|false) marked=(?:true|false) media=(?:true|false)$",
        "^\(date) COMPOSER send (?:id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12} )?focused=(?:true|false) edit=(?:noEditor|empty|changed|deleted|replaced)$",
        "^\(date) COMPOSER (?:queued|notQueued|skipped) id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$",
        "^\(date) COMPOSER next id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12} elapsedMs=[0-9]{1,5} focused=(?:true|false)$",
        "^\(date) MESSAGE Failed id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12} mqtt=(?:true|false)$",
        "^\(date) MQTT (?:connecting|caughtUp|connected|disconnected; reconnecting)$",
        "^\(date) MQTT connectMs=[0-9]{1,9}$",
        "^\(date) EDGE (?:wifi|cell|other) (?:auth|attach|logs) (?:dns=[0-9]{1,6} best=[0-9]{1,6} count=[0-3]|(?:edge|dns) tcp=[0-9]{1,6} tls=[0-9]{1,6} first=[0-9]{1,6}|fail=-?[0-9]{1,6})$",
        "^\(date) MQTT connected typing=(?:true|false) calls=(?:true|false)$",
        "^\(date) MQTT disconnected retrySeconds=[0-9]{1,2}$",
        "^\(date) PUSH message device=(?:registered|removed)$",
        "^\(date) PUSH permissions alert=(?:enabled|disabled|notSupported|unknown) sound=(?:enabled|disabled|notSupported|unknown) lockScreen=(?:enabled|disabled|notSupported|unknown)$",
        "^\(date) PUSH removed count=[0-9]{1,9} synced=(?:true|false)$",
        "^\(date) BADGE local count=[0-9]{1,9} active=(?:true|false)$",
        "^\(date) BADGE local failed count=[0-9]{1,9} attempt=[1-3] code=-?[0-9]{1,19}$",
        "^\(date) BADGE sync skipped (?:missing account, token or environment|cache count=[0-9]{1,9})$",
        "^\(date) BADGE synced count=[0-9]{1,9} forced=(?:true|false) remove=(?:true|false)$",
        "^\(date) BADGE sync failed count=[0-9]{1,9} attempt=[1-4] remove=(?:true|false)$",
        "^\(date) WEBRTC call=[0-9A-Fa-f]{8} timing=(?:dial|push|mqtt-ready|invite-in|invite-out|reported|report-failed|ringing-in|answer-action|waiting-invite|accept-start|mic-check|turn-start|turn-ready|peer-ready|accept-out|accept-in|offer-in|offer-out|answer-in|answer-out|remote-sdp|local-sdp|local-candidate|remote-candidate|ice-checking|ice-connected|ice-failed|audio-activated|audio-deactivated|audio-packet|answer-timeout|failed-(?:accept|offer|remote-sdp)|end-(?:cancel|reject|busy|failed|hangup|timeout)) elapsedMs=[0-9]{1,12}(?: sinceAnswerMs=[0-9]{1,12})?$",
        "^\(date) WEBRTC call=[0-9A-Fa-f]{8} pair=(?:unknown network=(?:wifi|cellular|ethernet|offline|other|unknown)|[1-9][0-9]{0,8} network=(?:wifi|cellular|ethernet|offline|other|unknown) route=(?:direct|turn|unknown) protocol=(?:udp|tcp|unknown) turnProtocol=(?:udp|tcp|tls|dtls|unknown|na) iceNetwork=(?:wifi|cellular|ethernet|vpn|unknown) local=(?:host|srflx|prflx|relay|unknown)/(?:ipv4|ipv6|unknown) remote=(?:host|srflx|prflx|relay|unknown)/(?:ipv4|ipv6|unknown))$",
        "^\(date) WEBRTC background call retained$",
        "^\(date) WEBRTC call=[0-9A-Fa-f]{8} (?:ui-state=(?:connecting|connected)|direction=(?:incoming|outgoing)|turn-request|turn-ready|ice-state=[0-9]{1,2}|connected(?: answerToConnectMs=[0-9]{1,9})?)$"
    ].joined(separator: "|"))

    var basicText: String {
        let lines = text.split(separator: "\n").filter { !Self.isExtended(String($0)) }
        guard lines.contains(where: { !$0.hasPrefix("DAY ") }) else { return "" }
        return lines.joined(separator: "\n")
    }

    private static func isExtended(_ line: String) -> Bool {
        extended.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    private static let packetID = try! NSRegularExpression(pattern: "^" + id + "$")

    init(days: [SIPActivityLog.DayLog]) {
        let sections = days.sorted { $0.day < $1.day }.map { day in
            (header: "DAY " + day.day, entries: Self.project(day.text))
        }
        let totalBytes = sections.reduce(0) { count, section in
            count + section.header.utf8.count + 1 + section.entries.reduce(0) { $0 + $1.utf8.count + 1 }
        }
        truncated = totalBytes > Self.maxBytes
        let perDay = truncated ? Self.maxBytes / max(1, sections.count) : Self.maxBytes
        guard sections.contains(where: { !$0.entries.isEmpty }) else { text = ""; return }
        text = sections.map { section in
            var size = section.header.utf8.count + 1
            let recent = section.entries.reversed().prefix { line in
                size += line.utf8.count + 1
                return size <= perDay
            }
            return ([section.header] + recent.reversed()).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    private static func project(_ raw: String) -> [String] {
        var entries: [String] = []
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            if line.hasPrefix("channel ["),
               line.contains("message sent to ") || line.contains("new bytes from "),
               index < lines.count {
                let start = lines[index]
                index += 1
                let headerStart = index
                while index < lines.count && !lines[index].isEmpty && !lines[index].hasPrefix("channel [") {
                    index += 1
                }
                let headers = lines[headerStart..<index]
                if let event = Self.packetSummary(start: start, headers: headers) { entries.append(event) }
                if index < lines.count, lines[index].isEmpty {
                    index += 1
                    let length = headers.lazy
                        .first { $0.lowercased().hasPrefix("content-length:") || $0.lowercased().hasPrefix("l:") }
                        .flatMap { $0.split(separator: ":", maxSplits: 1).last }
                        .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                    // Skip the body by byte count, even if it looks like a log entry.
                    var remaining = max(0, length ?? 0)
                    while index < lines.count && remaining > 0 {
                        remaining -= lines[index].utf8.count + 1
                        index += 1
                    }
                }
            } else {
                let event = Self.normalized(line)
                if Self.isEvent(event) || Self.isExtended(event) { entries.append(event) }
            }
        }
        return entries
    }

    private static func normalized(_ line: String) -> String {
        // Keep extension numbers from CALL address fields and the SDK's short registration reason.
        let withoutDomains = line.replacingOccurrences(
            of: #"(?<=from=)sip:([A-Za-z0-9_.+~\-]{1,64})@[^\s]+|(?<=to=)sip:([A-Za-z0-9_.+~\-]{1,64})@[^\s]+"#,
            with: "$1$2", options: .regularExpression
        )
        return withoutDomains.replacingOccurrences(
            of: #"reason=Optional\(linphonesw\.Reason\.([A-Za-z]{1,32})\)$"#,
            with: "reason=$1", options: .regularExpression
        )
    }

    private static func isEvent(_ line: String) -> Bool {
        line.hasPrefix("[") && events.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    private static func packetSummary(start: String, headers: ArraySlice<String>) -> String? {
        let fields = start.split(separator: " ")
        guard fields.count >= 3 else { return nil }
        var method = String(fields[0])
        var status = "Request"
        var callID: String?
        var messageID: String?
        if method == "SIP/2.0" {
            status = String(fields[1])
            guard status.range(of: #"^[1-6][0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
            method = ""
        } else if fields.last != "SIP/2.0" {
            return nil
        }
        for header in headers {
            let pair = header.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            switch pair[0].lowercased() {
            case "cseq" where status != "Request":
                method = value.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
            case "call-id", "i": callID = value
            case "x-sipclient-message-id": messageID = value
            default: break
            }
        }
        guard methods.contains(method), let callID, validID(callID) else { return nil }
        let summary = "SIP method=\(method) status=\(status) call-id=\(callID)"
        if let messageID, validID(messageID) { return summary + " message-id=\(messageID)" }
        return summary
    }

    private static func validID(_ value: String) -> Bool {
        packetID.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }
}

#endif

enum DiagnosticSubmissionError: Error {
    case unsupportedAccount, credentialsRejected, invalidTokenResponse, invalidReportID
    case http(String, Int)
    case uploadAuthorization(String)
    case network(String, Int)

    var diagnosticCode: String {
        switch self {
        case .unsupportedAccount: return "UNSUPPORTED_ACCOUNT"
        case .credentialsRejected: return "AUTH_LOGIN · HTTP 401"
        case .invalidTokenResponse: return "AUTH_RESPONSE"
        case .invalidReportID: return "REPORT_ID"
        case let .uploadAuthorization(code): return "UPLOAD · HTTP 401 · " + code
        case let .http(stage, status): return "\(stage) · HTTP \(status)"
        case let .network(stage, code): return "\(stage) · URL \(code)"
        }
    }
}

@MainActor
final class AccountSession {
    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String
        let expiresIn: Int
    }

    private static let auth = URL(string: "https://auth.amazonberry.win/auth/token/")!
    private var access: (key: String, token: String, expiry: Date)?
    private var mqttCache: (key: String, ticket: MQTTChatTicket, expiry: ContinuousClock.Instant)?
    private var generation = UUID()
    private var pendingToken: Task<String, Error>?
    static let imageUploadLimit = 3
    private var activeImageUploads = 0
    private var imageWaiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    // Acquire before requesting a token so time in the queue cannot age it.
    // Other requests, including text messages and calls, do not use this gate.
    func beginImageUpload() async throws {
        try Task.checkCancellation()
        if activeImageUploads < Self.imageUploadLimit {
            activeImageUploads += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                imageWaiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor in
                guard let index = self.imageWaiters.firstIndex(where: { $0.0 == id }) else { return }
                self.imageWaiters.remove(at: index).1.resume(throwing: CancellationError())
            }
        }
    }

    func finishImageUpload() {
        // Transfer the slot directly to the oldest queued image.
        if imageWaiters.isEmpty { activeImageUploads -= 1 }
        else { imageWaiters.removeFirst().1.resume() }
    }

    private let keychainGroup: String?
    private let keyPrefix: String

    init(keychainGroup: String? = nil, keyPrefix: String = "diagnostics-session:") {
        self.keychainGroup = keychainGroup
        self.keyPrefix = keyPrefix
    }

    func provision(_ account: SIPAccount) async throws {
        guard SavedSIPPassword.load(for: storageKey(account), accessGroup: keychainGroup) == nil else { return }
        _ = try await accessToken(for: account, generation: generation)
    }

    static func supports(_ account: SIPAccount) -> Bool {
        account.host.caseInsensitiveCompare("tt.amazonberry.win") == .orderedSame
    }

    private func storageKey(_ account: SIPAccount) -> String {
        keyPrefix + account.user + "@" + account.host.lowercased()
    }

    #if !PHOTO_SHARE_EXTENSION
    func submit(_ report: DiagnosticReport, account: SIPAccount, basic: Bool = false) async throws -> String {
        guard Self.supports(account) else { throw DiagnosticSubmissionError.unsupportedAccount }
        let (data, status) = try await authorized(account) { token in
            try await self.upload(basic ? report.basicText : report.text, token: token)
        }
        if status == 401, let body = try? JSONDecoder().decode([String: String].self, from: data),
           let code = body["error"],
           code.range(of: #"^JWT_[A-Z_]{1,24}$"#, options: .regularExpression) != nil {
            throw DiagnosticSubmissionError.uploadAuthorization(code)
        }
        guard status == 201 else { throw DiagnosticSubmissionError.http("UPLOAD", status) }
        guard let id = String(data: data, encoding: .utf8),
              id.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil else {
            throw DiagnosticSubmissionError.invalidReportID
        }
        return id
    }

    #endif

    func updateVoIPDevice(_ account: SIPAccount, token: String, environment: String, remove: Bool,
                          mutedSenders: String? = nil, sound: String? = nil, badge: Int? = nil) async throws {
        var fields = ["token": token, "environment": environment, "operation": remove ? "remove" : "register"]
        if let mutedSenders {
            fields["muted"] = mutedSenders
            fields["sound"] = sound
            fields["badge"] = badge.map { String($0) }
        }
        let stage = mutedSenders == nil ? "VOIP_DEVICE" : "MESSAGE_DEVICE"
        let path = mutedSenders == nil ? "voip-device" : "message-device"
        let payload = try JSONEncoder().encode(fields)
        let (_, status) = try await authorized(account) { bearer in
            var request = URLRequest(url: Self.auth.appendingPathComponent(path), timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
            return try await send(request, body: payload, stage: stage)
        }
        guard status == 200 else { throw DiagnosticSubmissionError.http(stage, status) }
    }

    func turnCredentials(for account: SIPAccount) async throws -> TURNResponse {
        let (data, status) = try await authorized(account) { token in
            var request = URLRequest(url: Self.auth.appendingPathComponent("turn"), timeoutInterval: 12)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            return try await send(request, body: Data("{}".utf8), stage: "TURN")
        }
        guard status == 200 else { throw DiagnosticSubmissionError.http("TURN", status) }
        let result = try JSONDecoder().decode(TURNResponse.self, from: data)
        guard result.expires > Int64(Date.now.timeIntervalSince1970) + 35,
              !result.iceServers.isEmpty else { throw DiagnosticSubmissionError.invalidTokenResponse }
        return result
    }

    func discardMQTTTicket(_ ticket: MQTTChatTicket) {
        if mqttCache?.ticket.accessToken == ticket.accessToken { mqttCache = nil }
    }

    func mqttTicket(for account: SIPAccount, forceRefresh: Bool = false) async throws -> MQTTChatTicket {
        let key = storageKey(account)
        let now = ContinuousClock.now
        if !forceRefresh, let cached = mqttCache, cached.key == key,
           cached.expiry > now + .seconds(30) {
            // The watchdog must use the remaining lifetime, not the original TTL.
            return MQTTChatTicket(username: cached.ticket.username, accessToken: cached.ticket.accessToken,
                                  expiresIn: Int(now.duration(to: cached.expiry).components.seconds))
        }
        let submission = generation
        let payload = Data(#"{"service":"emqx"}"#.utf8)
        let (data, status) = try await authorized(account) { token in
            var request = URLRequest(url: Self.auth.appendingPathComponent("exchange"), timeoutInterval: 15)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            return try await send(request, body: payload, stage: "MQTT_TOKEN")
        }
        guard status == 200 else { throw DiagnosticSubmissionError.http("MQTT_TOKEN", status) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let ticket = try decoder.decode(MQTTChatTicket.self, from: data)
        try check(submission)
        guard ticket.username == "\(account.user)@\(account.host.lowercased())",
              ticket.expiresIn > 0, (1...4095).contains(ticket.accessToken.utf8.count) else {
            throw DiagnosticSubmissionError.invalidTokenResponse
        }
        mqttCache = (key, ticket, now + .seconds(ticket.expiresIn))
        return ticket
    }

    func authorized<Value>(_ account: SIPAccount,
                           request: (String) async throws -> (Value, Int)) async throws -> (Value, Int) {
        guard Self.supports(account) else { throw DiagnosticSubmissionError.unsupportedAccount }
        let submission = generation
        let token = try await accessToken(for: account, generation: submission)
        let result = try await request(token)
        try check(submission)
        guard result.1 == 401 else { return result }
        if access?.token == token { access = nil }
        let replacement = try await accessToken(for: account, generation: submission)
        let retry = try await request(replacement)
        try check(submission)
        return retry
    }

    func end(_ account: SIPAccount?) async {
        generation = UUID()
        for (_, waiter) in imageWaiters { waiter.resume(throwing: CancellationError()) }
        imageWaiters.removeAll()
        mqttCache = nil
        access = nil
        pendingToken = nil
        guard let account, Self.supports(account) else { return }
        let key = storageKey(account)
        let refresh = SavedSIPPassword.load(for: key, accessGroup: keychainGroup)
        SavedSIPPassword.remove(for: key, accessGroup: keychainGroup)
        if let refresh {
            _ = try? await authorize("revoke", fields: ["refresh_token": refresh])
        }
    }

    private func check(_ submission: UUID) throws {
        guard submission == generation else { throw CancellationError() }
    }

    private func accessToken(for account: SIPAccount, generation submission: UUID) async throws -> String {
        let key = storageKey(account)
        if let access, access.key == key, access.expiry.timeIntervalSinceNow > 30 {
            return access.token
        }
        if let pendingToken { return try await pendingToken.value }
        let request = Task { try await self.renew(account, key: key, generation: submission) }
        pendingToken = request
        defer { if generation == submission { pendingToken = nil } }
        return try await request.value
    }

    private func renew(_ account: SIPAccount, key: String, generation submission: UUID) async throws -> String {
        let result: TokenResponse
        if let refresh = SavedSIPPassword.load(for: key, accessGroup: keychainGroup) {
            let (data, status) = try await authorize("refresh", fields: ["refresh_token": refresh])
            try check(submission)
            if status == 401 {
                SavedSIPPassword.remove(for: key, accessGroup: keychainGroup)
                result = try await login(account)
            } else {
                result = try decode(data, status: status, stage: "AUTH_REFRESH")
            }
        } else {
            result = try await login(account)
        }
        do {
            try check(submission)
        } catch {
            _ = try? await authorize("revoke", fields: ["refresh_token": result.refreshToken])
            throw error
        }
        guard SavedSIPPassword.save(result.refreshToken, for: key, accessGroup: keychainGroup) else {
            _ = try? await authorize("revoke", fields: ["refresh_token": result.refreshToken])
            throw DiagnosticSubmissionError.invalidTokenResponse
        }
        access = (key, result.accessToken, Date().addingTimeInterval(Double(result.expiresIn)))
        return result.accessToken
    }

    private func login(_ account: SIPAccount) async throws -> TokenResponse {
        guard !account.password.isEmpty else { throw DiagnosticSubmissionError.credentialsRejected }
        let (data, status) = try await authorize("login", fields: [
            "username": account.user, "password": account.password
        ])
        return try decode(data, status: status, stage: "AUTH_LOGIN")
    }

    private func decode(_ data: Data, status: Int, stage: String) throws -> TokenResponse {
        if status == 401 { throw DiagnosticSubmissionError.credentialsRejected }
        guard status == 200 else { throw DiagnosticSubmissionError.http(stage, status) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let result = try? decoder.decode(TokenResponse.self, from: data),
              result.expiresIn > 0, result.expiresIn <= 900,
              result.accessToken.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              result.refreshToken.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else {
            throw DiagnosticSubmissionError.invalidTokenResponse
        }
        return result
    }

    private func authorize(_ action: String, fields: [String: String]) async throws -> (Data, Int) {
        var request = URLRequest(url: Self.auth.appendingPathComponent(action), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, body: JSONEncoder().encode(fields), stage: "AUTH_" + action.uppercased())
    }

    #if !PHOTO_SHARE_EXTENSION
    private func upload(_ report: String, token: String) async throws -> (Data, Int) {
        let url = ServerConfiguration.load()?.logsURL ?? ServerConfiguration.defaultLogsURL
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        return try await send(request, body: Data(report.utf8), stage: "UPLOAD")
    }

    #endif

    private func send(_ request: URLRequest, body: Data, stage: String) async throws -> (Data, Int) {
        do {
            let (data, response) = try await EdgeRouting.shared.upload(
                for: request, from: body
            )
            guard let response = response as? HTTPURLResponse else {
                throw DiagnosticSubmissionError.network(stage, URLError.badServerResponse.rawValue)
            }
            return (data, response.statusCode)
        } catch let error as URLError {
            throw DiagnosticSubmissionError.network(stage, error.code.rawValue)
        }
    }
}

#if !PHOTO_SHARE_EXTENSION
struct DiagnosticUploadView: View {
    let report: DiagnosticReport
    @ObservedObject var model: PhoneModel
    @State private var sending = false
    @State private var reportID: String?
    @State private var offerBasic = false
    @State private var copied = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let reportID {
                    Section(AppLanguage.text("诊断编号")) {
                        Text(reportID).monospaced().textSelection(.enabled)
                        Button(AppLanguage.text(copied ? "已复制" : "复制编号"), systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = reportID
                            copied = true
                        }
                        ShareLink(item: reportID)
                    }
                } else {
                    Section {
                        if report.text.isEmpty {
                            Text(AppLanguage.text("没有可提交的诊断记录")).foregroundStyle(.secondary)
                        } else {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    let lines = report.text.split(separator: "\n")
                                    ForEach(lines.indices, id: \.self) { index in
                                        Text(verbatim: String(lines[index]))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                            }
                            .frame(height: 340)
                        }
                    } header: {
                        Text(AppLanguage.text("上传预览"))
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(AppLanguage.text("上传内容仅限诊断字段，不包含聊天正文、附件链接或认证信息。"))
                            if report.truncated {
                                Text(AppLanguage.text("报告超过大小限制，已保留每个所选日期的最新记录。"))
                            }
                        }
                    }

                    if let account = model.account, !AccountSession.supports(account) {
                        Text(AppLanguage.text("当前账号不支持诊断上传。")).foregroundStyle(.secondary)
                    } else if model.account == nil {
                        Text(AppLanguage.text("请先登录账号。")).foregroundStyle(.secondary)
                    }
                    Button(AppLanguage.text("确认提交")) { Task { await submit() } }
                        .disabled(sending || report.text.isEmpty || model.account.map { !AccountSession.supports($0) } != false)
                    if !report.text.isEmpty {
                        Button(AppLanguage.text("复制全部"), systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = report.text
                        }
                    }
                    if offerBasic {
                        Text(AppLanguage.text("服务器拒绝了完整报告。可以复制全部记录，或仅提交基础日志（不含输入框等扩展记录）。"))
                        if !report.basicText.isEmpty {
                            Button(AppLanguage.text("仅提交基础日志")) { Task { await submit(basic: true) } }
                                .disabled(sending)
                        }
                    }
                    if sending { ProgressView() }
                    if let error { Text(error).foregroundStyle(.red).font(.footnote).textSelection(.enabled) }
                }
            }
            .navigationTitle(AppLanguage.text("提交诊断日志"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }.disabled(sending)
                }
            }
            .interactiveDismissDisabled(sending)
        }
    }

    private func submit(basic: Bool = false) async {
        guard !sending, !report.text.isEmpty, let account = model.account else { return }
        sending = true
        error = nil
        defer { sending = false }
        do {
            reportID = try await model.accountSession.submit(report, account: account, basic: basic)
        } catch DiagnosticSubmissionError.http("UPLOAD", 400) where !basic && report.basicText != report.text {
            offerBasic = true
        } catch DiagnosticSubmissionError.credentialsRejected {
            error = AppLanguage.text("账号服务拒绝了当前登录凭据。")
        } catch let failure as DiagnosticSubmissionError {
            error = AppLanguage.text("提交诊断日志失败，请稍后重试。") + "\n" + failure.diagnosticCode
        } catch {
            self.error = AppLanguage.text("提交诊断日志失败，请稍后重试。")
        }
    }
}

#endif


struct TURNResponse: Decodable {
    struct Server: Decodable {
        let urls: [String]
        let username: String?
        let credential: String?
    }

    let iceServers: [Server]
    let expires: Int64
}
