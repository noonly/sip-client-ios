import CryptoKit
import Foundation
import Network

struct SIPAccount {
    var host: String
    var port: UInt16
    var user: String
    var password: String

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

private struct SIPResponse {
    let status: Int
    let headers: [String]
    func header(_ name: String) -> String? {
        let prefix = name.lowercased() + ":"
        return headers.first { $0.lowercased().hasPrefix(prefix) }
            .map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
    }
}

@MainActor
final class SIPClient {
    private let account: SIPAccount
    private let connection: NWConnection
    private let registrationID = UUID().uuidString
    private let tag = UUID().uuidString
    private var sequence = 0
    private var localAddress = ""
    private var pending: CheckedContinuation<SIPResponse, Error>?
    private var transaction: Task<Void, Never>?
    private var expectedID = ""
    private var expectedMethod = ""
    private var receivedIDs = Set<String>()
    var onMessage: ((String, String, UUID?, String) -> Void)?

    init(account: SIPAccount) {
        self.account = account
        connection = NWConnection(host: NWEndpoint.Host(account.host),
                                  port: NWEndpoint.Port(rawValue: account.port)!, using: .udp)
    }

    func start(registering: Bool = true) async throws -> Int {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            var completion: CheckedContinuation<Void, Error>? = ready
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                guard let waiter = completion else { return }
                completion = nil
                waiter.resume(throwing: SIPError.timeout)
                close()
            }
            connection.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, let waiter = completion else { return }
                    switch state {
                    case .ready:
                        completion = nil
                        guard case let .hostPort(host, port)? = self.connection.currentPath?.localEndpoint else {
                            waiter.resume(throwing: SIPError.connection)
                            return
                        }
                        let ip = String(host.debugDescription.split(separator: "%").first ?? "")
                        self.localAddress = ip.contains(":") ? "[\(ip)]:\(port.rawValue)" : "\(ip):\(port.rawValue)"
                        self.receive()
                        waiter.resume()
                    case .failed, .cancelled:
                        completion = nil
                        waiter.resume(throwing: SIPError.connection)
                    default: break
                    }
                }
            }
            connection.start(queue: .main)
        }
        return registering ? try await register(expires: 600) : 0
    }

    func register(expires: Int) async throws -> Int {
        let response = try await request("REGISTER", uri: account.registrar, target: account.identity,
                                         id: registrationID, expires: expires)
        let contact = response.header("Contact") ?? ""
        if let match = contact.range(of: #"(?<=;expires=)\d+"#, options: .regularExpression),
           let value = Int(contact[match]) { return value }
        return response.header("Expires").flatMap(Int.init) ?? expires
    }

    func message(to user: String, body: String, contentType: String = "text/plain; charset=UTF-8", messageID: UUID? = nil) async throws -> Int {
        let uri = "sip:\(user)@\(account.host)"
        return try await request("MESSAGE", uri: uri, target: uri, id: UUID().uuidString,
                                 body: body, contentType: contentType, messageID: messageID).status
    }

    func close() {
        finish(.failure(SIPError.connection))
        connection.cancel()
    }

    private func request(_ method: String, uri: String, target: String, id: String,
                         expires: Int? = nil, body: String = "", contentType: String = "text/plain; charset=UTF-8",
                         messageID: UUID? = nil) async throws -> SIPResponse {
        var auth: String?
        for attempt in 0...2 {
            sequence += 1
            let via = "SIP/2.0/UDP \(localAddress);branch=z9hG4bK\(UUID().uuidString);rport"
            var lines = [
                "\(method) \(uri) SIP/2.0", "Via: \(via)", "Max-Forwards: 70",
                "From: <\(account.identity)>;tag=\(tag)", "To: <\(target)>",
                "Call-ID: \(id)", "CSeq: \(sequence) \(method)"
            ]
            if let expires {
                lines += ["Contact: <sip:\(account.user)@\(localAddress);transport=udp>", "Expires: \(expires)"]
            } else {
                lines.append("Content-Type: \(contentType)")
            }
            if let messageID { lines.append("X-SIPClient-Message-ID: \(messageID.uuidString)") }
            if let auth { lines.append(auth) }
            lines += ["Content-Length: \(body.utf8.count)", "", body]
            let data = Data(lines.joined(separator: "\r\n").utf8)
            if method == "MESSAGE", data.count > 1300 { throw SIPError.tooLong }
            let response = try await exchange(data, id: id, method: method)
            if (200..<300).contains(response.status) { return response }
            guard attempt < 2, (response.status == 401 || response.status == 407) else {
                throw SIPError.response(response.status)
            }
            let proxy = response.status == 407
            guard let challenge = response.header(proxy ? "Proxy-Authenticate" : "WWW-Authenticate") else {
                throw SIPError.authentication
            }
            auth = try authorization(challenge: challenge, proxy: proxy, method: method, uri: uri, body: body)
        }
        throw SIPError.authentication
    }

    private func exchange(_ data: Data, id: String, method: String) async throws -> SIPResponse {
        try await withCheckedThrowingContinuation { continuation in
            precondition(pending == nil)
            pending = continuation
            expectedID = id
            expectedMethod = method
            transaction = Task { @MainActor in
                for delay in [500, 1000, 2000, 4000, 4000] {
                    guard !Task.isCancelled else { return }
                    connection.send(content: data, completion: .contentProcessed { [weak self] error in
                        guard error != nil else { return }
                        Task { @MainActor in
                            guard let self, self.expectedID == id else { return }
                            self.finish(.failure(SIPError.connection))
                        }
                    })
                    try? await Task.sleep(for: .milliseconds(delay))
                }
                guard !Task.isCancelled else { return }
                finish(.failure(SIPError.timeout))
            }
        }
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data, let packet = String(data: data, encoding: .utf8) {
                    let headers = (packet.components(separatedBy: "\r\n\r\n").first ?? "")
                        .components(separatedBy: "\r\n")
                    let words = headers.first?.split(separator: " ") ?? []
                    if words.count > 1, words[0] == "SIP/2.0", let status = Int(words[1]), status >= 200 {
                        let response = SIPResponse(status: status, headers: headers)
                        if response.header("Call-ID") == self.expectedID,
                           response.header("CSeq")?.split(whereSeparator: \.isWhitespace) ==
                            [Substring(String(self.sequence)), Substring(self.expectedMethod)] {
                            self.finish(.success(response))
                        }
                    } else if words.first == "MESSAGE" {
                        self.receiveTextMessage(packet, headers: headers)
                    }
                }
                if error == nil { self.receive() }
                else { self.finish(.failure(SIPError.connection)) }
            }
        }
    }

    private func receiveTextMessage(_ packet: String, headers: [String]) {
        let message = SIPResponse(status: 0, headers: headers)
        let vias = headers.filter { $0.lowercased().hasPrefix("via:") || $0.lowercased().hasPrefix("v:") }
        guard !vias.isEmpty,
              let from = message.header("From") ?? message.header("f"),
              let to = message.header("To") ?? message.header("t"),
              let id = message.header("Call-ID") ?? message.header("i"),
              let sequence = message.header("CSeq"),
              let separator = packet.range(of: "\r\n\r\n"),
              let length = (message.header("Content-Length") ?? message.header("l")).flatMap(Int.init),
              length >= 0 else { return }

        let content = Data(packet[separator.upperBound...].utf8)
        let type = (message.header("Content-Type") ?? message.header("c"))?
            .split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        let status: String
        if content.count != length {
            status = "400 Bad Request"
        } else if type == nil || !["text/plain", "message/cpim", "message/imdn+xml"].contains(type ?? "") {
            status = "415 Unsupported Media Type"
        } else {
            status = "200 OK"
            if let sip = from.range(of: "sip:", options: .caseInsensitive),
               let hostStart = from[sip.upperBound...].firstIndex(of: "@") {
                let sender = String(from[sip.upperBound..<hostStart])
                let number = sequence.split(whereSeparator: \.isWhitespace).first ?? ""
                if SIPAccount.validUser(sender), receivedIDs.insert("\(id):\(number)").inserted {
                    if receivedIDs.count > 4096 { receivedIDs = ["\(id):\(number)"] }
                    let messageID = message.header("X-SIPClient-Message-ID").flatMap(UUID.init(uuidString:))
                    onMessage?(sender, String(decoding: content, as: UTF8.self), messageID, type ?? "")
                }
            }
        }
        let taggedTo = to.lowercased().contains(";tag=") ? to : "\(to);tag=\(tag)"
        let response = ["SIP/2.0 \(status)"] + vias + [
            "From: \(from)", "To: \(taggedTo)", "Call-ID: \(id)",
            "CSeq: \(sequence)", "Content-Length: 0", "", ""
        ]
        connection.send(content: Data(response.joined(separator: "\r\n").utf8),
                        completion: .contentProcessed { _ in })
    }

    private func finish(_ result: Result<SIPResponse, Error>) {
        transaction?.cancel()
        transaction = nil
        let continuation = pending
        pending = nil
        expectedID = ""
        continuation?.resume(with: result)
    }

    private func authorization(challenge: String, proxy: Bool, method: String,
                               uri: String, body: String) throws -> String {
        guard challenge.lowercased().hasPrefix("digest ") else { throw SIPError.authentication }
        let expression = try NSRegularExpression(pattern: #"(\w[\w-]*)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^,\s]+))"#)
        var fields: [String: String] = [:]
        for match in expression.matches(in: challenge, range: NSRange(challenge.startIndex..., in: challenge)) {
            guard let key = Range(match.range(at: 1), in: challenge),
                  let value = Range(match.range(at: 2), in: challenge) ?? Range(match.range(at: 3), in: challenge) else { continue }
            fields[challenge[key].lowercased()] = String(challenge[value])
        }
        guard let realm = fields["realm"], let nonce = fields["nonce"] else { throw SIPError.authentication }
        let algorithm = (fields["algorithm"] ?? "MD5").uppercased()
        let base = algorithm.replacingOccurrences(of: "-SESS", with: "")
        guard ["MD5", "SHA-256"].contains(base) else { throw SIPError.authentication }
        func hash(_ string: String) -> String {
            let data = Data(string.utf8)
            let bytes = base == "MD5" ? Array(Insecure.MD5.hash(data: data)) : Array(SHA256.hash(data: data))
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        let options = fields["qop"]?.lowercased().split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let qop = options?.contains("auth") == true ? "auth" : options?.contains("auth-int") == true ? "auth-int" : nil
        if options != nil && qop == nil { throw SIPError.authentication }
        let cnonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let initial = hash("\(account.user):\(realm):\(account.password)")
        let ha1 = algorithm.hasSuffix("-SESS") ? hash("\(initial):\(nonce):\(cnonce)") : initial
        let ha2 = hash(qop == "auth-int" ? "\(method):\(uri):\(hash(body))" : "\(method):\(uri)")
        let response = qop.map { hash("\(ha1):\(nonce):00000001:\(cnonce):\($0):\(ha2)") }
            ?? hash("\(ha1):\(nonce):\(ha2)")
        func quote(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var pieces = ["username=\(quote(account.user))", "realm=\(quote(realm))", "nonce=\(quote(nonce))",
                      "uri=\(quote(uri))", "response=\(quote(response))", "algorithm=\(algorithm)"]
        if let opaque = fields["opaque"] { pieces.append("opaque=\(quote(opaque))") }
        if let qop { pieces += ["qop=\(qop)", "nc=00000001"] }
        if qop != nil || algorithm.hasSuffix("-SESS") { pieces.append("cnonce=\(quote(cnonce))") }
        return (proxy ? "Proxy-Authorization: Digest " : "Authorization: Digest ") + pieces.joined(separator: ", ")
    }
}

struct CPIMMessage {
    static let type = "message/cpim"
    static let notificationType = "message/imdn+xml"
    private static let namespace = "<urn:ietf:params:imdn>"
    private static let separator = "\r\n\r\n"

    let id: String?
    let sentAt: Date?
    let replyReference: String?
    let dispositions: Set<String>
    let contentType: String
    let body: String

    init?(_ packet: String) {
        guard let outer = packet.range(of: Self.separator),
              let inner = packet[outer.upperBound...].range(of: Self.separator) else { return nil }
        let headers = SIPResponse(status: 0, headers: packet[..<outer.lowerBound].components(separatedBy: "\r\n"))
        let mime = SIPResponse(status: 0, headers: packet[outer.upperBound..<inner.lowerBound].components(separatedBy: "\r\n"))
        guard let type = mime.header("Content-Type")?.split(separator: ";").first else { return nil }
        contentType = type.trimmingCharacters(in: .whitespaces).lowercased()
        body = String(packet[inner.upperBound...])
        if let length = mime.header("Content-Length"),
           Int(length) != body.utf8.count { return nil }

        let prefix = headers.headers.lazy.compactMap { line -> String? in
            guard line.lowercased().hasPrefix("ns:") else { return nil }
            let parts = line.dropFirst(3).split(whereSeparator: \.isWhitespace)
            return parts.count == 2 && parts[1] == Self.namespace ? String(parts[0]) + "." : nil
        }.first ?? "imdn."
        sentAt = headers.header("DateTime").flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        }
        id = headers.header(prefix + "Message-ID")
        let rcsPrefix = headers.headers.lazy.compactMap { line -> String? in
            guard line.lowercased().hasPrefix("ns:") else { return nil }
            let parts = line.dropFirst(3).split(whereSeparator: \.isWhitespace)
            return parts.count == 2 && parts[1] == "<http://www.gsma.com>" ? String(parts[0]) + "." : nil
        }.first
        if let rcsPrefix, headers.header(rcsPrefix + "Reference-Type")?.lowercased() == "reply" {
            replyReference = headers.header(rcsPrefix + "Reference-ID").flatMap(ChatQuote.validReference)
        } else {
            replyReference = nil
        }

        dispositions = Set((headers.header(prefix + "Disposition-Notification") ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
    }

    static func text(_ body: String, id: UUID, from: String, to: String,
                     reply: (id: String, sender: String)? = nil) -> String {
        var replyHeaders: [String] = []
        if let reply, let reference = ChatQuote.validReference(reply.id) {
            replyHeaders = [
                "NS: rcs <http://www.gsma.com>",
                "rcs.Reference-ID: \(reference)", "rcs.Reference-Type: Reply",
                // Linphone exposes the reply through these CPIM fields after unwrapping the body.
                "NS: linphone <tag:linphone.org,2020:params:groupchat>",
                "linphone.Replying-To-Message-ID: \(reference)",
                "linphone.Replying-To-Sender: \(reply.sender)"
            ]
        }
        return encode(body, from: from, to: to, id: id, disposition: "positive-delivery, display",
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
        return encode(xml, from: from, to: to, id: UUID(), disposition: nil, mime: notificationType)
    }

    private static func encode(_ body: String, from: String, to: String, id: UUID,
                               disposition: String?, mime: String, additionalHeaders: [String] = []) -> String {
        var headers = [
            "From: <\(from)>", "To: <\(to)>", "DateTime: \(Date.now.formatted(.iso8601))",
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

final class IMDN: NSObject, XMLParserDelegate {
    private static let namespace = "urn:ietf:params:xml:ns:imdn"
    private var elements: [String] = []
    private var identifier = ""
    private(set) var displayed = false
    private var delivered = false

    static func decode(_ body: String) -> (id: UUID, displayed: Bool)? {
        guard !body.contains("<!DOCTYPE"), body.utf8.count <= 8192 else { return nil }
        let result = IMDN()
        let parser = XMLParser(data: Data(body.utf8))
        parser.shouldProcessNamespaces = true
        parser.delegate = result
        guard parser.parse(), result.delivered || result.displayed,
              let id = UUID(uuidString: result.identifier.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return (id, result.displayed)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        elements.append(namespaceURI == Self.namespace ? name : "")
        if elements == ["imdn", "display-notification", "status", "displayed"] { displayed = true }
        if elements == ["imdn", "delivery-notification", "status", "delivered"] { delivered = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements == ["imdn", "message-id"] { identifier += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if !elements.isEmpty { elements.removeLast() }
    }
}
