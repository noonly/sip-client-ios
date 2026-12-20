import Foundation
import Network
import CFNetwork

private enum EdgeUpstream: Equatable, Sendable {
    case direct, connect(NWEndpoint), socks(NWEndpoint), unsupported

    static func current(_ host: String) -> Self {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let url = URL(string: "https://\(host)/"),
              let entries = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]],
              let entry = entries.first, let kind = entry[kCFProxyTypeKey as String] as? String else { return .unsupported }
        if kind == kCFProxyTypeNone as String { return .direct }
        guard let name = entry[kCFProxyHostNameKey as String] as? String, !name.isEmpty,
              let number = entry[kCFProxyPortNumberKey as String] as? Int, (1...65535).contains(number),
              let port = NWEndpoint.Port(rawValue: UInt16(number)) else { return .unsupported }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(name), port: port)
        if kind == kCFProxyTypeHTTP as String || kind == kCFProxyTypeHTTPS as String { return .connect(endpoint) }
        if kind == kCFProxyTypeSOCKS as String { return .socks(endpoint) }
        return .unsupported
    }

    func parameters() -> NWParameters? {
        let parameters = NWParameters.tcp
        var proxy: ProxyConfiguration
        switch self {
        case .direct: return parameters
        case .unsupported: return nil
        case .connect(let endpoint): proxy = ProxyConfiguration(httpCONNECTProxy: endpoint)
        case .socks(let endpoint): proxy = ProxyConfiguration(socksv5Proxy: endpoint)
        }
        proxy.allowFailover = false
        let context = NWParameters.PrivacyContext(description: "Cloudflare via system proxy")
        context.proxyConfigurations = [proxy]
        parameters.setPrivacyContext(context)
        return parameters
    }
}
// URLSession owns TLS, certificate validation, hostname, redirects and streaming.
// This loopback-only CONNECT adapter changes just the TCP destination. It never
// accepts a destination from the client other than the configured service.
private final class EdgeTunnel: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "sip.edge.tunnel")
    private var established = false
    var neverConnected: Bool { queue.sync { !established } }
    private var streams: [ObjectIdentifier: NWConnection] = [:]
    private let host: String
    private let address: String
    private let upstream: EdgeUpstream
    private var opening: CheckedContinuation<NWEndpoint.Port, Error>?

    init(host: String, address: String, upstream: EdgeUpstream) throws {
        self.upstream = upstream
        self.host = host
        self.address = address
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func open() async throws -> NWEndpoint.Port {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                self.opening = continuation
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self, let pending = self.opening else { return }
                    switch state {
                    case .ready:
                        guard let port = self.listener.port else { self.stop(); return }
                        self.opening = nil
                        pending.resume(returning: port)
                    case .failed, .cancelled: self.stop()
                    default: break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] client in
                    guard let self, self.streams.count < 16 else { client.cancel(); return }
                    self.streams[ObjectIdentifier(client)] = client
                    client.start(queue: self.queue)
                    self.readHeader(client, Data())
                    self.queue.asyncAfter(deadline: .now() + (self.upstream == .direct ? 2 : 8)) { [weak self, weak client] in
                        if let client, self?.streams[ObjectIdentifier(client)] != nil {
                            self?.close(client)
                        }
                    }
                }
                self.listener.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                    if self?.opening != nil { self?.stop() }
                }
            }
        }
    }

    func stop() {
        queue.async {
            self.opening?.resume(throwing: URLError(.cannotConnectToHost))
            self.opening = nil
            self.listener.cancel()
            self.streams.values.forEach { $0.cancel() }
            self.streams.removeAll()
        }
    }

    private func close(_ a: NWConnection, _ b: NWConnection? = nil) {
        for stream in [a, b].compactMap({ $0 }) {
            streams.removeValue(forKey: ObjectIdentifier(stream))
            stream.cancel()
        }
    }

    private func readHeader(_ client: NWConnection, _ buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, eof, error in
            guard let self else { return }
            guard let data, !eof, error == nil, buffer.count + data.count <= 8192 else {
                self.close(client); return
            }
            let header = buffer + data
            guard let end = header.range(of: Data("\r\n\r\n".utf8)) else {
                self.readHeader(client, header); return
            }
            guard end.upperBound == header.endIndex,
                  header.starts(with: Data("CONNECT \(self.host):443 HTTP/1.".utf8)) else {
                self.close(client); return
            }
            guard self.upstream == EdgeUpstream.current(self.host), let parameters = self.upstream.parameters() else {
                self.close(client)
                return
            }
            let remote = NWConnection(host: NWEndpoint.Host(self.address), port: 443, using: parameters)
            self.streams[ObjectIdentifier(remote)] = remote
            self.queue.asyncAfter(deadline: .now() + (self.upstream == .direct ? 2 : 8)) { [weak self, weak remote] in
                if let remote, remote.state != .ready { self?.close(client, remote) }
            }
            remote.stateUpdateHandler = { [weak self, weak remote] state in
                guard let self, let remote else { return }
                switch state {
                case .ready:
                    self.established = true
                    remote.stateUpdateHandler = nil
                    self.streams.removeValue(forKey: ObjectIdentifier(client))
                    client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8),
                                completion: .contentProcessed { error in
                        guard error == nil else { self.close(client, remote); return }
                        self.pipe(client, remote)
                        self.pipe(remote, client)
                    })
                case .failed, .waiting, .cancelled: self.close(client, remote)
                default: break
                }
            }
            remote.start(queue: self.queue)
        }
    }

    private func pipe(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, eof, error in
            guard let self else { return }
            guard let data, !data.isEmpty, error == nil else { self.close(from, to); return }
            to.send(content: data, completion: .contentProcessed { error in
                if error != nil || eof { self.close(from, to) }
                else { self.pipe(from, to) }
            })
        }
    }
}

private final class EdgeSession: @unchecked Sendable {
    let session: URLSession
    private let tunnel: EdgeTunnel
    var neverConnected: Bool { tunnel.neverConnected }
    init(host: String, address: String, upstream: EdgeUpstream, probe: Bool = false) async throws {
        let adapter = try EdgeTunnel(host: host, address: address, upstream: upstream)
        let port = try await adapter.open()
        let config = URLSessionConfiguration.ephemeral
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.allowFailover = false
        config.proxyConfigurations = [proxy]
        if probe { config.timeoutIntervalForResource = upstream == .direct ? 2 : 12 }
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        tunnel = adapter
        session = URLSession(configuration: config)
    }
    deinit { session.invalidateAndCancel(); tunnel.stop() }
}

private final class EdgeMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var transactions: [URLSessionTaskTransactionMetrics] = []
    var metrics: [URLSessionTaskTransactionMetrics] { lock.withLock { transactions } }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { transactions = metrics.transactionMetrics }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor EdgeRouting {
    static let shared = EdgeRouting()
    private static let hosts = ["auth.amazonberry.win", "attach.amazonberry.win", "logs.amazonberry.win"]
    // DNS answers independently verified for these three zones. Never sweep arbitrary IP ranges.
    private static let seeds = ["104.21.72.112", "172.67.182.246", "2606:4700:3035::6815:4870", "2606:4700:3033::ac43:b6f6"]
    private let monitor = NWPathMonitor()
    private var started = false
    private var network = ""
    private var upstreams = [String: EdgeUpstream]()
    private var proxied: Bool { upstreams.values.contains { $0 != .direct } }
    private var generation = UUID()
    private var measurement: Task<Void, Never>?
    private var observedPath = false
    private var mainlandHosts = Set<String>()
    private var refreshAfter = Date.distantPast
    private var routes = [String: [String]]()
    private var sessions = [String: EdgeSession]()
    private var report: (@Sendable (String) -> Void)?
    private var cache: UserDefaults { UserDefaults(suiteName: ShareInbox.group) ?? .standard }
    private var key: String { "https.edge.cn.v2." + network }
    private struct Snapshot: Codable {
        let date: Date
        let routes: [String: [String]]
    }

    func start(log: (@Sendable (String) -> Void)? = nil) {
        if let log { report = log }
        if started { refresh(); return }
        started = true
        monitor.pathUpdateHandler = { path in Task { await self.changed(path) } }
        monitor.start(queue: DispatchQueue(label: "sip.edge.path"))
    }

    private static func currentUpstreams() -> [String: EdgeUpstream] {
        Dictionary(uniqueKeysWithValues: hosts.map { ($0, EdgeUpstream.current($0)) })
    }

    func foreground() {
        guard started else { start(); return }
        // VPN apps may switch exits without changing the Wi-Fi interface or proxy port.
        if proxied || !mainlandHosts.isEmpty || upstreams != Self.currentUpstreams() { changed(monitor.currentPath) }
        else { refresh() }
    }

    private func changed(_ path: NWPath) {
        observedPath = true
        generation = UUID()
        measurement?.cancel()
        measurement = nil
        sessions.removeAll()
        routes.removeAll()
        mainlandHosts.removeAll()
        refreshAfter = .distantPast
        network = ""
        upstreams = Self.currentUpstreams()
        guard path.status == .satisfied, !path.isConstrained else { return }
        network = path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cell" : "other"
        refresh()
    }

    // A stalled resolver must not prevent probing the last known service addresses.
    private static func candidatesForHost(_ host: String) async -> [String] {
        let replies = AsyncStream<[String]> { stream in
            DispatchQueue.global(qos: .utility).async {
                stream.yield(resolve(host))
                stream.finish()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { stream.finish() }
        }
        for await result in replies { return result }
        return []
    }

    private static func resolve(_ host: String) -> [String] {
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", nil, &result) == 0 else { return [] }
        let head = result
        defer { freeaddrinfo(head) }
        var addresses = [String]()
        while let item = result?.pointee {
            result = item.ai_next
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(item.ai_addr, item.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: name)
                if eligible(ip), !addresses.contains(ip) { addresses.append(ip) }
            }
        }
        return addresses
    }

    // Restrict DNS additions to Cloudflare's current service prefixes for these hosts.
    private static func eligible(_ ip: String) -> Bool {
        if let v4 = IPv4Address(ip) {
            let b = v4.rawValue
            return (b[0] == 104 && (16...27).contains(b[1])) || (b[0] == 172 && (64...71).contains(b[1]))
        }
        return IPv6Address(ip) != nil && ip.hasPrefix("2606:4700:") && !ip.contains("%")
    }

    private func refresh() {
        guard !network.isEmpty, measurement == nil, Date.now >= refreshAfter else { return }
        let epoch = generation
        let paths = upstreams
        // Never use a previous network's decision while the system route is checked.
        mainlandHosts.removeAll()
        routes.removeAll()
        sessions.removeAll()
        measurement = Task.detached(priority: .utility) {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            let first = "attach.amazonberry.win"
            for host in [first] + Self.hosts.filter({ $0 != first }) {
                guard !Task.isCancelled, await self.generation == epoch else { return }
                let path = paths[host] ?? .unsupported
                let region = path == .unsupported ? nil : await Self.systemRegion(host)
                guard !Task.isCancelled, await self.generation == epoch else { return }
                guard region == "CN" else {
                    // Outside mainland China a single system request suffices. Do not
                    // resolve candidates, open local tunnels, or read cached rankings.
                    if host == first {
                        await self.useSystem(epoch, known: region != nil)
                        return
                    }
                    continue
                }
                if await self.restoreMainlandRoute(host, epoch: epoch) { continue }
                let start = Date()
                // Resolve through the system only for direct routes. For explicit proxies
                // use known service IPs, avoiding local DNS leaks and synthetic VPN answers.
                let dns = path == .direct ? await Self.candidatesForHost(host) : []
                guard await self.generation == epoch else { return }
                let ms = Self.ms(start, Date())
                var candidates = dns + Self.seeds.filter { !dns.contains($0) }
                var scores = [(String, Int)]()
                candidates = Array(candidates.prefix(20))
                await withTaskGroup(of: (String, Int)?.self) { group in
                    var next = candidates.makeIterator()
                    func add() {
                        if !Task.isCancelled, let address = next.next() {
                            group.addTask { await Self.probe(host, address, path) }
                        }
                    }
                    for _ in 0..<4 { add() }
                    for await result in group {
                        if let result { scores.append(result) }
                        add()
                    }
                }
                guard await self.generation == epoch else { return }
                await self.rank(host, scores: scores, dns: ms, epoch: epoch, region: region)
            }
            await self.save(epoch)
        }
    }

    private func useSystem(_ epoch: UUID, known: Bool) {
        guard generation == epoch else { return }
        measurement = nil
        refreshAfter = Date.now.addingTimeInterval(known ? 21600 : 120)
    }

    private func restoreMainlandRoute(_ host: String, epoch: UUID) -> Bool {
        guard generation == epoch, EdgeUpstream.current(host) == upstreams[host] else { return true }
        mainlandHosts.insert(host)
        guard !proxied, let data = cache.data(forKey: key),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              (0..<21600).contains(Date.now.timeIntervalSince(snapshot.date)),
              let saved = snapshot.routes[host], !saved.isEmpty, saved.count <= 3,
              saved.allSatisfy(Self.eligible) else { return false }
        routes[host] = saved
        refreshAfter = snapshot.date.addingTimeInterval(21600)
        return true
    }

    private static func ms(_ start: Date?, _ end: Date?) -> Int {
        guard let start, let end else { return 0 }
        return max(0, min(999999, Int(end.timeIntervalSince(start) * 1000)))
    }

    // Never store the trace body, which also contains the client IP.
    private static func trace(_ host: String, session: URLSession, requireTunnel: Bool) async throws -> String? {
        var request = URLRequest(url: URL(string: "https://\(host)/cdn-cgi/trace")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        let delegate = EdgeMetrics()
        let (data, result) = try await session.data(for: request, delegate: delegate)
        guard let response = result as? HTTPURLResponse, response.statusCode == 200,
              response.value(forHTTPHeaderField: "CF-Ray") != nil, data.count < 4096,
              !requireTunnel || delegate.metrics.last?.isProxyConnection == true,
              let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first(where: { $0.hasPrefix("loc=") }),
              line.count == 6, line.suffix(2).utf8.allSatisfy({ (65...90).contains($0) }) else { return nil }
        return String(line.suffix(2))
    }

    private static func systemRegion(_ host: String) async -> String? {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try? await trace(host, session: session, requireTunnel: false)
    }

    private static func probe(_ host: String, _ address: String, _ path: EdgeUpstream) async -> (String, Int)? {
        do {
            let edge = try await EdgeSession(host: host, address: address, upstream: path, probe: true)
            defer { withExtendedLifetime(edge) {} }
            let start = Date()
            // The IP is only the TCP destination. URLSession negotiates TLS using
            // the original URL hostname for both SNI and default trust evaluation.
            guard try await trace(host, session: edge.session, requireTunnel: true) == "CN" else { return nil }
            return (address, ms(start, Date()))
        } catch { return nil }
    }

    private func rank(_ host: String, scores: [(String, Int)], dns: Int, epoch: UUID, region: String?) {
        guard generation == epoch, mainlandHosts.contains(host), region == "CN",
              EdgeUpstream.current(host) == upstreams[host] else { return }
        if upstreams[host] != .direct {
            // Local diagnostic only. Do not persist IPs, proxy settings or the trace body.
            report?("EDGE proxy \(host.prefix(while: { $0 != "." })) region=\(region ?? "unknown") matched=\(scores.count)")
        }
        let best = scores.sorted { $0.1 < $1.1 }.prefix(3)
        routes[host] = best.map(\.0)
        sessions = sessions.filter { id, _ in
            !id.hasPrefix(host + "/") || best.contains { id == host + "/" + $0.0 }
        }
        report?("EDGE \(network) \(host.prefix(while: { $0 != "." })) dns=\(dns) best=\(best.first?.1 ?? 0) count=\(best.count)")
    }

    private func save(_ epoch: UUID) {
        guard generation == epoch else { return }
        measurement = nil
        let ready = Self.hosts.allSatisfy { routes[$0]?.isEmpty == false }
        if ready && refreshAfter > Date.now { return } // A cache hit must not extend the original TTL.
        refreshAfter = Date.now.addingTimeInterval(ready ? 21600 : 120)
        if proxied {
            refreshAfter = Date.now.addingTimeInterval(ready ? 300 : 30)
            return
        }
        if ready {
            cache.set(try? JSONEncoder().encode(Snapshot(date: Date(), routes: routes)), forKey: key)
        } else { cache.removeObject(forKey: key) }
    }

    func upload(for request: URLRequest, from body: Data) async throws -> (Data, URLResponse) {
        try await perform(request) { try await $0.upload(for: request, from: body, delegate: $1) }
    }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await perform(request) { try await $0.data(for: request, delegate: $1) }
    }
    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        try await perform(request) { try await $0.download(for: request, delegate: $1) }
    }

    private func perform<T: Sendable>(_ request: URLRequest,
        send: @Sendable (URLSession, EdgeMetrics) async throws -> (T, URLResponse)) async throws -> (T, URLResponse) {
        guard let url = request.url, url.scheme == "https", (url.port ?? 443) == 443,
              let host = url.host, Self.hosts.contains(host) else { return try await send(.shared, EdgeMetrics()) }
        start()
        let path = EdgeUpstream.current(host)
        if observedPath, upstreams[host] != path { changed(monitor.currentPath) }
        let epoch = generation
        let service = host.prefix(while: { $0 != "." })
        let candidates = mainlandHosts.contains(host) && upstreams[host] == path && path != .unsupported ? (routes[host] ?? []).filter(Self.eligible) : []
        for address in candidates.prefix(3) {
            try Task.checkCancellation()
            guard epoch == generation, EdgeUpstream.current(host) == path else { break }
            let id = host + "/" + address
            let delegate = EdgeMetrics()
            let edge: EdgeSession
            do {
                if let cached = sessions[id] { edge = cached }
                else {
                    edge = try await EdgeSession(host: host, address: address, upstream: path)
                    guard epoch == generation, EdgeUpstream.current(host) == path else { break }
                    sessions[id] = edge
                }
            } catch {
                try Task.checkCancellation()
                guard generation == epoch else { break }
                discard(host, address, code: (error as NSError).code)
                continue
            }
            defer { withExtendedLifetime(edge) {} }
            do {
                let result = try await send(edge.session, delegate)
                if let http = result.1 as? HTTPURLResponse, [502, 503, 504, 520, 521, 522, 523, 524].contains(http.statusCode),
                   generation == epoch {
                    discard(host, address, code: http.statusCode)
                    if request.httpMethod == "GET" {
                        if let file = result.0 as? URL { try? FileManager.default.removeItem(at: file) }
                        continue
                    }
                }
                record(delegate, service: service, route: "edge")
                return result
            } catch {
                try Task.checkCancellation()
                guard let failure = error as? URLError, failure.code != .cancelled, epoch == generation else { throw error }
                discard(host, address, code: failure.errorCode)
                // Never replay a write if the first endpoint might have received it.
                let metrics = delegate.metrics
                let beforeSend = !metrics.isEmpty && metrics.allSatisfy { $0.requestStartDate == nil && $0.countOfRequestBodyBytesSent == 0 }
                guard request.httpMethod == "GET" || beforeSend || edge.neverConnected else { throw error }
            }
        }
        let delegate = EdgeMetrics()
        do {
            let result = try await send(.shared, delegate)
            record(delegate, service: service, route: "dns")
            return result
        } catch {
            if let failure = error as? URLError, failure.code != .cancelled {
                report?("EDGE \(network.isEmpty ? "other" : network) \(service) fail=\(failure.errorCode)")
            }
            throw error
        }
    }

    private func discard(_ host: String, _ address: String, code: Int) {
        routes[host]?.removeAll { $0 == address }
        sessions[host + "/" + address] = nil
        if !proxied { cache.removeObject(forKey: key) }
        refreshAfter = min(refreshAfter, Date.now.addingTimeInterval(60))
        let service = host.prefix(while: { $0 != "." })
        report?("EDGE \(network) \(service) fail=\(code)")
    }

    private func record(_ delegate: EdgeMetrics, service: Substring, route: String) {
        guard let m = delegate.metrics.last else { return }
        if let http = m.response as? HTTPURLResponse, http.statusCode >= 400 {
            report?("EDGE \(network.isEmpty ? "other" : network) \(service) fail=\(http.statusCode)")
        }
        let tcp = Self.ms(m.connectStartDate, m.secureConnectionStartDate ?? m.connectEndDate)
        let tls = Self.ms(m.secureConnectionStartDate, m.secureConnectionEndDate)
        let first = Self.ms(m.requestEndDate, m.responseStartDate)
        report?("EDGE \(network.isEmpty ? "other" : network) \(service) \(route) tcp=\(tcp) tls=\(tls) first=\(first)")
    }
}
