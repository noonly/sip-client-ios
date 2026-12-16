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

@MainActor
final class MQTTChat {
    struct Event {
        let sender: String
        let id: UUID
        let payload: String
        let isReceipt: Bool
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
    private(set) var liveSince: Date?
    var onTyping: ((String, Bool) -> Void)?
    var onEvent: ((Event) -> Bool)?
    var onCursor: ((Int64) -> Void)?
    var renewTicket: (() async throws -> MQTTChatTicket)?
    private var renewAt: ContinuousClock.Instant?
    private var pendingRenewal: (deadline: ContinuousClock.Instant, expiresIn: Int)?

    init(account: SIPAccount, port: UInt16 = 8884) {
        self.account = account
        connection = NWConnection(host: NWEndpoint.Host(account.host),
                                  port: NWEndpoint.Port(rawValue: port)!, using: .tls)
    }

    func start(ticket: MQTTChatTicket, cursor: Int64? = nil) async throws {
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
            connection.start(queue: .main)
            var connect = Self.field("MQTT")
            connect.append(contentsOf: [4, 0xc2, 0, 60])
            connect.append(Self.field("ios-" + UUID().uuidString.lowercased()))
            connect.append(Self.field(ticket.username))
            connect.append(Self.field(ticket.accessToken))
            try await send(0x10, connect)
            let (header, body) = try await nextPacket()
            guard header == 0x20, body == Data([0, 0]) else { throw MQTTChatError.rejected }
            if let cursor {
                self.cursor = cursor
                let chat = "chat/\(account.user)/+/+"
                let ack = "ack/\(account.user)/+/+"
                let grants = try await subscribe([chat + "/+", ack + "/+", "$cursor",
                                                  "typing/\(account.user)/+", "$token/result"], id: 1)
                guard grants[2] == 0, grants[4] == 0 else { throw MQTTChatError.rejected }
                supportsTyping = grants[3] == 0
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

    func publishCall(to recipient: String, payload: Data) async throws {
        guard started, !closed, Self.validTopicUser(recipient), payload.count <= 15_500 else {
            throw MQTTChatError.unavailable
        }
        let id = UUID().uuidString.lowercased()
        var body = Self.field("chat/\(recipient)/\(account.user)/\(id)")
        body.append(payload)
        try await send(0x30, body)
    }

    func enqueueCall(to recipient: String, payload: Data) {
        guard started, !closed, Self.validTopicUser(recipient), payload.count <= 15_500 else { return }
        let id = UUID().uuidString.lowercased()
        var body = Self.field("chat/\(recipient)/\(account.user)/\(id)")
        body.append(payload)
        connection.send(content: Self.frame(0x30, body), completion: .contentProcessed { _ in })
    }

    func flushAndClose() {
        guard started, !closed else { close(); return }
        connection.send(content: Self.frame(0xe0, Data()), completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close() }
        })
    }

    func publishMessage(to recipient: String, id: UUID, body: String) async throws {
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
                    do { try await self.send(0xc0, Data()) } catch { self.close(); return }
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
        pendingRenewal = (.now + .seconds(8), ticket.expiresIn)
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
                guard let pendingRenewal, payload.elementsEqual("ok".utf8) else {
                    throw MQTTChatError.rejected
                }
                self.pendingRenewal = nil
                scheduleRenewal(expiresIn: pendingRenewal.expiresIn)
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
            guard parts.count == 4 || parts.count == 5, parts[0] == "chat" || parts[0] == "ack", parts[1] == account.user,
                  Self.validTopicUser(String(parts[2])), let id = UUID(uuidString: String(parts[3])),
                  let text = String(data: payload, encoding: .utf8) else {
                throw MQTTChatError.invalidPacket
            }
            var brokerTimeMilliseconds: Int64?
            if parts.count == 5 {
                let stamp = parts[4]
                guard !stamp.isEmpty, stamp.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int64(stamp), value <= 9_007_199_254_740_991 else {
                    throw MQTTChatError.invalidPacket
                }
                if value > 0 { brokerTimeMilliseconds = value }
            }
            if let onEvent, !onEvent(Event(sender: String(parts[2]), id: id, payload: text,
                                           isReceipt: parts[0] == "ack",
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
