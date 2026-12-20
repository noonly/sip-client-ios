import Foundation
import Network

struct MQTTChatTicket: Decodable {
    let username: String
    let accessToken: String
    let expiresIn: Int
}

enum MQTTChatError: LocalizedError {
    case unavailable, rejected, invalidPacket, invalidMessage

    var errorDescription: String? {
        switch self {
        case .unavailable: AppLanguage.text("无法连接消息服务器。")
        case .rejected: AppLanguage.text("消息服务器拒绝连接。")
        case .invalidPacket: AppLanguage.text("消息服务器响应无效。")
        case .invalidMessage: AppLanguage.text("消息格式无效或内容过长。")
        }
    }
}


struct MQTTCallRecord: Codable, Equatable {
    enum Result: String, Codable {
        case connected, timeout, cancel, reject, busy, failed

        var label: String {
            switch self {
            case .connected: AppLanguage.text("已接通")
            case .timeout: AppLanguage.text("未接听")
            case .cancel: AppLanguage.text("已取消")
            case .reject: AppLanguage.text("已拒接")
            case .busy: AppLanguage.text("忙线")
            case .failed: AppLanguage.text("未打通")
            }
        }
    }

    let callId: String
    let result: Result
    let duration: Int64

    var durationText: String {
        let hours = duration / 3600
        let minutes = duration / 60 % 60
        let seconds = duration % 60
        return hours > 0 ? String(format: "%lld:%02lld:%02lld", hours, minutes, seconds)
            : String(format: "%lld:%02lld", minutes, seconds)
    }

    var summary: String {
        let status = result.label
        return result == .connected ? status + " · " + durationText : status
    }
}

/// Application messages use a single top-level JSON discriminator. The MQTT topic
/// carries the message UUID and peers, and the broker supplies the timestamp.
struct MQTTMessage: Codable {
    enum Kind: String, Codable {
        case text, link, image, video, voice, file, call
        case callLog = "call_log"
    }

    struct File: Codable {
        let id: String
        let name: String
        var duration: Double?
        var width: Int?
        var height: Int?
    }

    let type: Kind
    var content: String?
    var replyTo: String?
    var attachment: File?
    var callId: String?
    var result: String?
    var duration: Int64?

    enum CodingKeys: String, CodingKey {
        case type, content, attachment, callId, result, duration
        case replyTo = "reply_to"
    }

    static func reference(_ value: String) -> String? {
        UUID(uuidString: value)?.uuidString.lowercased()
    }

    static func chat(text: String, attachment: ChatAttachment?, replyTo: String? = nil) throws -> Self {
        let reference = replyTo.flatMap(Self.reference)
        if replyTo != nil, reference == nil { throw MQTTChatError.invalidMessage }
        guard let attachment else {
            guard !text.isEmpty else { throw MQTTChatError.invalidMessage }
            let kind: Kind = ShareInbox.webURL(text) != nil && !text.contains(where: \.isWhitespace) ? .link : .text
            return Self(type: kind, content: text, replyTo: reference)
        }
        let id = attachment.url.lastPathComponent
        guard !attachment.isLocalOnly, ChatAttachment.validID(id) else { throw AttachmentError.upload }
        let kind: Kind
        if attachment.kind == .image { kind = .image }
        else if attachment.isVideo { kind = .video }
        else if attachment.kind == .voice { kind = .voice }
        else { kind = .file }
        return Self(type: kind, content: text.isEmpty ? nil : text, replyTo: reference,
                    attachment: File(id: id, name: ChatAttachment.fileName(attachment.name), duration: attachment.duration,
                                     width: attachment.isImage && attachment.pixelSize != nil ? attachment.width : nil,
                                     height: attachment.isImage && attachment.pixelSize != nil ? attachment.height : nil))
    }

    static func callRecord(_ record: MQTTCallRecord) -> Self {
        Self(type: .callLog, callId: record.callId, result: record.result.rawValue, duration: record.duration)
    }

    var referencedMessageID: String? { replyTo.flatMap(Self.reference) }

    func chatContent() -> (text: String, attachment: ChatAttachment?)? {
        guard replyTo == nil || referencedMessageID != nil else { return nil }
        switch type {
        case .text, .link:
            guard attachment == nil, let content, !content.isEmpty else { return nil }
            return (content, nil)
        case .image, .video, .voice, .file:
            guard let file = attachment, ChatAttachment.validID(file.id), !file.name.isEmpty else { return nil }
            let kind: MediaKind = type == .image ? .image : type == .voice ? .voice : .file
            let name = ChatAttachment.fileName(file.name)
            var attachment = ChatAttachment(kind: kind, name: name,
                url: AttachmentService.base(for: kind).appendingPathComponent("files").appendingPathComponent(file.id),
                duration: file.duration.flatMap { $0.isFinite && $0 > 0 && $0 <= 86400 ? $0 : nil })
            if attachment.isImage {
                attachment.width = file.width
                attachment.height = file.height
                if attachment.pixelSize == nil { attachment.width = nil; attachment.height = nil }
            }
            guard type != .video || attachment.isVideo else { return nil }
            return (content ?? "", attachment)
        case .call, .callLog:
            return nil
        }
    }

    func callRecord(messageID: UUID) -> MQTTCallRecord? {
        guard type == .callLog, let callId, callId == messageID.uuidString.lowercased(),
              let result, let duration, (0...86400).contains(duration) else { return nil }
        // Historical records used the final signaling action as the result.
        // New records use an explicit connected state, even for a zero-second call.
        guard let status = MQTTCallRecord.Result(rawValue: result) ?? (result == "hangup" ? .cancel : nil) else { return nil }
        return MQTTCallRecord(callId: callId, result: duration > 0 ? .connected : status, duration: duration)
    }
}

@MainActor
final class MQTTChat {
    struct Event {
        let sender: String
        let id: UUID
        let payload: String
        let isReceipt: Bool
        let callAction: String?
        let brokerTimeMilliseconds: Int64?
    }

    private struct Page: Decodable {
        let cursor: Int64
        let more: Bool
    }

    private let connection: NWConnection
    private let account: SIPAccount
    private var buffer = Data()
    private var reader: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var pending: [UInt16: CheckedContinuation<Void, Error>] = [:]
    private var sequence: UInt16 = 1
    private var lastPacket = ContinuousClock.now
    private var pullingSince: ContinuousClock.Instant?
    private var cursor: Int64 = 0
    private var closed = false
    private var started = false
    private(set) var supportsTyping = false
    private(set) var supportsCalls = false
    private(set) var liveSince: Date?
    var onTyping: ((String, Bool) -> Void)?
    var onEvent: ((Event) -> Bool)?
    var onCursor: ((Int64) -> Void)?
    var renewTicket: (() async throws -> MQTTChatTicket)?
    private var renewAt: ContinuousClock.Instant?
    private weak var ticketSession: AccountSession?
    private var pendingRenewal: (deadline: ContinuousClock.Instant, ticket: MQTTChatTicket)?

    init(account: SIPAccount, port: UInt16 = 8884) {
        self.account = account
        connection = NWConnection(host: NWEndpoint.Host(account.host),
                                  port: NWEndpoint.Port(rawValue: port)!, using: .tls)
    }

    func start(session: AccountSession, cursor: Int64? = nil) async throws {
        let ticket = try await session.mqttTicket(for: account)
        try Task.checkCancellation()
        ticketSession = session
        guard !closed, !started, Self.validTopicUser(account.user),
              ticket.username == "\(account.user)@\(account.host.lowercased())",
              (1...4095).contains(ticket.accessToken.utf8.count), ticket.expiresIn > 0 else {
            throw MQTTChatError.rejected
        }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            close()
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            connection.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, !self.closed else { return }
                    switch state {
                    case .failed, .cancelled: self.close()
                    case .waiting where self.started: self.close()
                    default: break
                    }
                }
            }
            connection.start(queue: .main)
            var connect = Self.field("MQTT")
            connect.append(contentsOf: [4, 0xc2, 0, 60])
            connect.append(Self.field("ios-" + UUID().uuidString.lowercased()))
            connect.append(Self.field(ticket.username))
            connect.append(Self.field(ticket.accessToken))
            try await send(0x10, connect)
            let (header, body) = try await nextPacket()
            guard header == 0x20, body == Data([0, 0]) else {
                // Only CONNACK authentication failures invalidate the credential.
                if header == 0x20, body == Data([0, 4]) || body == Data([0, 5]) {
                    session.discardMQTTTicket(ticket)
                }
                throw MQTTChatError.rejected
            }
            if let cursor {
                self.cursor = cursor
                let chat = "chat/\(account.user)/+/+"
                let call = "call/\(account.user)/+/+/+"
                let ack = "ack/\(account.user)/+/+"
                let grants = try await subscribe([chat + "/+", ack + "/+", "$cursor",
                                                  "typing/\(account.user)/+", "$token/result",
                                                  call], id: 1)
                guard grants[2] == 0, grants[4] == 0 else { throw MQTTChatError.rejected }
                supportsTyping = grants[3] == 0
                supportsCalls = grants[5] == 0
                let legacy = zip([chat, ack], grants.prefix(2)).compactMap { topic, grant in
                    grant == 0x80 ? topic : nil
                }
                if !legacy.isEmpty, try await subscribe(legacy, id: 2).contains(0x80) {
                    throw MQTTChatError.rejected
                }
                sequence = 2
                try await pull()
            }
            started = true
        } onCancel: {
            Task { @MainActor in self.close() }
        }
        startReading()
        startWatchdog(expiresIn: ticket.expiresIn)
    }

    private func subscribe(_ filters: [String], id: UInt8) async throws -> [UInt8] {
        var body = Data([0, id])
        for filter in filters {
            body.append(Self.field(filter))
            body.append(0)
        }
        try await send(0x82, body)
        while true {
            let (header, response) = try await nextPacket()
            if header == 0x90 {
                let grants = Array(response.dropFirst(2))
                guard response.prefix(2) == Data([0, id]), grants.count == filters.count,
                      grants.allSatisfy({ $0 == 0 || $0 == 0x80 }) else {
                    throw MQTTChatError.rejected
                }
                return grants
            }
            try await handle(header, body: response)
        }
    }

    private static let callActions: Set<String> = [
        "invite", "ringing", "accept", "reject", "busy", "cancel", "offer", "answer", "candidate", "hangup"
    ]

    private func callFrame(to recipient: String, callID: String, action: String, payload: Data) throws -> Data {
        guard started, !closed, supportsCalls, Self.validTopicUser(recipient),
              UUID(uuidString: callID)?.uuidString.lowercased() == callID,
              Self.callActions.contains(action), (1...15_500).contains(payload.count) else {
            throw MQTTChatError.unavailable
        }
        var body = Self.field("call/\(recipient)/\(account.user)/\(callID)/\(action)")
        body.append(payload)
        return body
    }

    func publishCall(to recipient: String, callID: String, action: String, payload: Data) async throws {
        let body = try callFrame(to: recipient, callID: callID, action: action, payload: payload)
        try await send(0x30, body)
    }

    func enqueueCall(to recipient: String, callID: String, action: String, payload: Data) {
        guard let body = try? callFrame(to: recipient, callID: callID, action: action, payload: payload) else { return }
        connection.send(content: Self.frame(0x30, body), completion: .contentProcessed { _ in })
    }

    func flushAndClose() {
        guard started, !closed else { close(); return }
        connection.send(content: Self.frame(0xe0, Data()), completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close() }
        })
    }

    func publishMessage(to recipient: String, id: UUID, message: MQTTMessage) async throws {
        let body = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
        try await publish("chat", to: recipient, id: id, body: body)
    }

    func publishReceipt(to recipient: String, id: UUID, read: Bool) async throws {
        try await publish("ack", to: recipient, id: id, body: read ? "read" : "delivered")
    }

    func publishTyping(to recipient: String, active: Bool, closing: Bool = false) {
        guard started, !closed, supportsTyping, Self.validTopicUser(recipient) else {
            if closing { close() }
            return
        }
        var body = Self.field("typing/\(recipient)/\(account.user)")
        body.append(active ? 0x31 : 0x30)
        connection.send(content: Self.frame(0x30, body), completion: .contentProcessed { [weak self] _ in
            if closing { Task { @MainActor in self?.close() } }
        })
    }

    func waitUntilClosed() async {
        await reader?.value
    }

    func close() {
        guard !closed else { return }
        closed = true
        started = false
        connection.stateUpdateHandler = nil
        connection.cancel()
        reader?.cancel()
        watchdog?.cancel()
        let outstanding = pending.values
        pending.removeAll()
        for waiter in outstanding { waiter.resume(throwing: MQTTChatError.unavailable) }
    }

    private static func validTopicUser(_ user: String) -> Bool {
        SIPAccount.validUser(user) && user != "+"
    }

    private func publish(_ kind: String, to recipient: String, id: UUID, body: String) async throws {
        guard started, !closed else { throw MQTTChatError.unavailable }
        guard Self.validTopicUser(recipient), !body.isEmpty, !body.utf8.contains(0) else {
            throw MQTTChatError.invalidMessage
        }
        let topic = "\(kind)/\(recipient)/\(account.user)/\(id.uuidString.lowercased())"
        var frame = Self.field(topic)
        repeat { sequence = sequence == .max ? 1 : sequence + 1 } while pending[sequence] != nil
        let packetID = sequence
        frame.append(contentsOf: [UInt8(packetID >> 8), UInt8(truncatingIfNeeded: packetID)])
        frame.append(contentsOf: body.utf8)
        guard frame.count <= 16381 else { throw MQTTChatError.invalidMessage }
        try await withCheckedThrowingContinuation { waiter in
            pending[packetID] = waiter
            Task {
                do { try await send(0x32, frame) } catch { close() }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard let self, self.pending[packetID] != nil else { return }
                self.close()
            }
        }
    }

    private func startReading() {
        reader = Task { [weak self] in
            guard let self else { return }
            defer { self.close() }
            do {
                while !Task.isCancelled {
                    let (header, body) = try await self.nextPacket()
                    self.lastPacket = .now
                    try await self.handle(header, body: body)
                }
            } catch {}
        }
    }

    private func startWatchdog(expiresIn: Int) {
        scheduleRenewal(expiresIn: expiresIn)
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, !self.closed else { return }
                let now = ContinuousClock.now
                if self.pendingRenewal.map({ now >= $0.deadline }) == true ||
                    self.lastPacket.duration(to: now) > .seconds(45) ||
                    self.pullingSince.map({ $0.duration(to: now) > .seconds(15) }) == true {
                    self.close()
                    return
                }
                if let renewAt = self.renewAt, now >= renewAt, self.pendingRenewal == nil {
                    do { try await self.refreshTicket() } catch { self.close(); return }
                }
                if self.lastPacket.duration(to: now) > .seconds(25) {
                    self.connection.send(content: Self.frame(0xc0, Data()), completion: .contentProcessed { [weak self] error in
                        if error != nil { Task { @MainActor in self?.close() } }
                    })
                }
            }
        }
    }

    private func scheduleRenewal(expiresIn: Int) {
        renewAt = ContinuousClock.now + .seconds(max(1, expiresIn - min(15, expiresIn / 2)))
    }

    private func refreshTicket() async throws {
        guard let renewTicket else { throw MQTTChatError.unavailable }
        let ticket = try await renewTicket()
        guard !closed, ticket.username == "\(account.user)@\(account.host.lowercased())",
              ticket.expiresIn > 0, (1...4095).contains(ticket.accessToken.utf8.count) else {
            throw MQTTChatError.rejected
        }
        pendingRenewal = (.now + .seconds(8), ticket)
        var body = Self.field("$token")
        body.append(contentsOf: ticket.accessToken.utf8)
        try await send(0x30, body)
    }

    private func handle(_ header: UInt8, body: Data) async throws {
        switch header {
        case 0x40 where body.count == 2:
            let packetID = (UInt16(body[body.startIndex]) << 8) | UInt16(body[body.startIndex + 1])
            pending.removeValue(forKey: packetID)?.resume()
        case 0xd0 where body.isEmpty:
            return
        case 0x30:
            guard body.count >= 2 else { throw MQTTChatError.invalidPacket }
            let size = Int(body[body.startIndex]) * 256 + Int(body[body.startIndex + 1])
            guard size > 0, size <= body.count - 2,
                  let topic = String(data: body.dropFirst(2).prefix(size), encoding: .utf8) else {
                throw MQTTChatError.invalidPacket
            }
            let payload = body.dropFirst(size + 2)
            if topic == "$token/result" {
                guard let pendingRenewal else { throw MQTTChatError.rejected }
                guard payload.elementsEqual("ok".utf8) else {
                    ticketSession?.discardMQTTTicket(pendingRenewal.ticket)
                    throw MQTTChatError.rejected
                }
                self.pendingRenewal = nil
                scheduleRenewal(expiresIn: pendingRenewal.ticket.expiresIn)
                return
            }
            if topic == "$cursor" {
                let page = try JSONDecoder().decode(Page.self, from: payload)
                guard pullingSince != nil, page.cursor >= cursor, !page.more || page.cursor > cursor else {
                    throw MQTTChatError.invalidPacket
                }
                pullingSince = nil
                if !page.more { liveSince = .now }
                cursor = page.cursor
                onCursor?(cursor)
                if page.more { try await pull() }
                return
            }
            let parts = topic.split(separator: "/", omittingEmptySubsequences: false)
            if parts.first == "typing" {
                guard supportsTyping, parts.count == 3, parts[1] == account.user,
                      Self.validTopicUser(String(parts[2])), payload.count == 1,
                      let value = payload.first, value == 0x31 || value == 0x30 else { return }
                onTyping?(String(parts[2]), value == 0x31)
                return
            }
            guard parts.count == 4 || parts.count == 5, parts[0] == "chat" || parts[0] == "ack" || parts[0] == "call",
                  parts[1] == account.user,
                  Self.validTopicUser(String(parts[2])), let id = UUID(uuidString: String(parts[3])),
                  let text = String(data: payload, encoding: .utf8) else {
                throw MQTTChatError.invalidPacket
            }
            var callAction: String?
            var brokerTimeMilliseconds: Int64?
            if parts[0] == "call" {
                guard parts.count == 5, parts[3] == id.uuidString.lowercased(),
                      Self.callActions.contains(String(parts[4])) else { return }
                callAction = String(parts[4])
            } else if parts.count == 5 {
                let stamp = parts[4]
                guard !stamp.isEmpty, stamp.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int64(stamp), value <= 9_007_199_254_740_991 else {
                    throw MQTTChatError.invalidPacket
                }
                if value > 0 { brokerTimeMilliseconds = value }
            }
            if let onEvent, !onEvent(Event(sender: String(parts[2]), id: id, payload: text,
                                           isReceipt: parts[0] == "ack", callAction: callAction,
                                           brokerTimeMilliseconds: brokerTimeMilliseconds)) {
                throw MQTTChatError.unavailable
            }
        default:
            throw MQTTChatError.invalidPacket
        }
    }

    private func pull() async throws {
        liveSince = nil
        pullingSince = .now
        var frame = Self.field("$pull")
        frame.append(contentsOf: String(cursor).utf8)
        try await send(0x30, frame)
    }

    private static func field(_ text: String) -> Data {
        let count = text.utf8.count
        return Data([UInt8(count >> 8), UInt8(truncatingIfNeeded: count)] + text.utf8)
    }

    private static func frame(_ header: UInt8, _ body: Data) -> Data {
        var frame = Data([header])
        var remaining = body.count
        repeat {
            let digit = UInt8(remaining & 127)
            remaining >>= 7
            frame.append(digit | (remaining == 0 ? 0 : 128))
        } while remaining != 0
        frame.append(body)
        return frame
    }

    private func send(_ header: UInt8, _ body: Data) async throws {
        let frame = Self.frame(header, body)
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { waiter.resume(throwing: error) } else { waiter.resume() }
            })
        }
    }

    private func nextPacket() async throws -> (UInt8, Data) {
        while !closed {
            if buffer.count >= 2 {
                var length = 0
                for index in 1..<min(buffer.count, 5) {
                    let byte = buffer[buffer.startIndex + index]
                    length |= Int(byte & 127) << ((index - 1) * 7)
                    guard length <= 16381 else { throw MQTTChatError.invalidPacket }
                    if byte & 128 == 0 {
                        let start = index + 1
                        if buffer.count >= start + length {
                            let header = buffer[buffer.startIndex]
                            let body = Data(buffer.dropFirst(start).prefix(length))
                            buffer.removeFirst(start + length)
                            return (header, body)
                        }
                        break
                    }
                    if index == 4 { throw MQTTChatError.invalidPacket }
                }
            }
            let bytes = try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, error in
                    if let data, !data.isEmpty { waiter.resume(returning: data) }
                    else { waiter.resume(throwing: error ?? MQTTChatError.unavailable) }
                }
            }
            buffer.append(bytes)
        }
        throw MQTTChatError.unavailable
    }
}
