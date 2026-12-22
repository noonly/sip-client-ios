import AVFoundation
import CallKit
import Network
import SwiftUI
import UIKit
import WebRTC

struct VoiceSignal: Codable {
    struct Candidate: Codable, Equatable {
        let candidate: String
        let sdpMid: String?
        let sdpMLineIndex: Int32
    }

    var media: String? = nil
    var expires: Int64? = nil
    var sdp: String? = nil
    var candidate: Candidate? = nil
}

// Keep raw ICE identifiers in memory only. SDP, addresses and TURN URLs
// must never enter either the local log or a diagnostic submission.
private struct SelectedRoute: Sendable {
    let id: String
    let details: String

    static func read(_ stats: [String: RTCStatistics]) -> SelectedRoute? {
        for transport in stats.values where transport.type == "transport" {
            guard let id = transport.values["selectedCandidatePairId"] as? String,
                  let pair = stats[id], pair.type == "candidate-pair",
                  let localID = pair.values["localCandidateId"] as? String,
                  let remoteID = pair.values["remoteCandidateId"] as? String,
                  let local = stats[localID], local.type == "local-candidate",
                  let remote = stats[remoteID], remote.type == "remote-candidate" else { continue }
            return SelectedRoute(id: id, details: describe(local.values, remote.values))
        }
        return nil
    }

    static func describe(_ local: [String: NSObject], _ remote: [String: NSObject]) -> String {
        func field(_ values: [String: NSObject], _ name: String, _ allowed: [String]) -> String {
            guard let value = (values[name] as? String)?.lowercased(), allowed.contains(value) else { return "unknown" }
            return value
        }
        func family(_ values: [String: NSObject]) -> String {
            guard let address = (values["address"] ?? values["ip"]) as? String else { return "unknown" }
            if IPv4Address(address) != nil { return "ipv4" }
            if IPv6Address(address) != nil { return "ipv6" }
            return "unknown"
        }
        let types = ["host", "srflx", "prflx", "relay"]
        let left = field(local, "candidateType", types)
        let right = field(remote, "candidateType", types)
        let mode = [left, right].contains("relay") ? "turn" :
            [left, right].contains("unknown") ? "unknown" : "direct"
        let proto = field(local, "protocol", ["udp", "tcp"])
        let relay = left == "relay" ? field(local, "relayProtocol", ["udp", "tcp", "tls", "dtls"]) : "na"
        let network = field(local, "networkType", ["wifi", "cellular", "ethernet", "vpn"])
        return "route=\(mode) protocol=\(proto) turnProtocol=\(relay) iceNetwork=\(network)" +
            " local=\(left)/\(family(local)) remote=\(right)/\(family(remote))"
    }
}

@MainActor
final class VoiceCall: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle, incoming, dialing, connecting, ringing, connected, ending, ended, failed, connectionFailed

        var active: Bool {
            switch self {
            case .incoming, .dialing, .connecting, .ringing, .connected, .ending: true
            default: false
            }
        }

        var label: String {
            switch self {
            case .idle: ""
            case .incoming: AppLanguage.text("来电")
            case .dialing: AppLanguage.text("正在连接…")
            case .connecting: AppLanguage.text("连接中")
            case .connectionFailed: AppLanguage.text("连接失败")
            case .ringing: AppLanguage.text("对方振铃中…")
            case .connected: AppLanguage.text("通话中")
            case .ending: AppLanguage.text("正在挂断…")
            case .ended: AppLanguage.text("通话已结束")
            case .failed: AppLanguage.text("通话未能接通")
            }
        }
    }

    private enum Stage {
        case ringing, preparing, awaitingOffer, awaitingAnswer, negotiating, connected
    }

    private struct Session {
        let serial = UUID()
        let id: String
        let peer: String
        let outgoing: Bool
        let started = Date.now
        let startedClock = ContinuousClock.now
        var stage = Stage.ringing
        var accepted = false
        var connectedAt: ContinuousClock.Instant?
        var answerActionAt: ContinuousClock.Instant?
        var pendingCandidates: [VoiceSignal.Candidate] = []
        var seenCandidates: [VoiceSignal.Candidate] = []
        var localCandidates: [VoiceSignal.Candidate] = []
        var localDescriptionSent = false
    }

    private static let factory = RTCPeerConnectionFactory()
    @Published private(set) var phase = Phase.idle
    @Published private(set) var number = ""
    @Published private(set) var muted = false
    @Published private(set) var speaker = false
    @Published private(set) var recentCalls: [RecentCall] = []
    @Published private(set) var unreadMissedCalls = 0
    @Published private(set) var endedConnectedSeconds: Int64?
    @Published var error: String?
    private(set) var activityLog: SIPActivityLog?
    private var historyKey: String?
    private var account: SIPAccount?
    private weak var transport: MQTTChat?
    private var credentials: (() async throws -> TURNResponse)?
    private var turnPrefetch: Task<TURNResponse?, Never>?
    private var session: Session?
    private var peer: RTCPeerConnection?
    private var audioTrack: RTCAudioTrack?
    private var audioActive = false
    var callNames: [String: String] = [:]
    private var provider: CXProvider?
    private let controller = CXCallController()
    private var systemID: UUID?
    private var pendingAnswer: CXAnswerCallAction?
    private var awaitingInvite = false
    private var systemAudio = false
    private var deferredEnd: (user: String, peer: String, id: String, action: String, until: Date)?
    private var pushUser: String?
    var needsEndDelivery: Bool { (deferredEnd?.until ?? .distantPast) > .now }
    var needsCallTransport: Bool { session != nil || needsEndDelivery }
    var hasSystemCall: Bool { systemID != nil }
    private var pendingStart: UUID?
    private var ringback: AVAudioPlayer?
    private var endTone: AVAudioPlayer?
    private var endToneTimeout: Task<Void, Never>?
    private var releaseAfterTone: (() -> Void)?


    // Ringing and CallKit audio activation may arrive in either order.
    private func startRingbackIfReady() {
        guard phase == .ringing, session?.outgoing == true, session?.accepted == false,
              !hasSystemCall || systemAudio, ringback?.isPlaying != true,
              let url = Bundle.main.url(forResource: "CallRingback", withExtension: "wav") else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            guard player.play() else {
                logActivity("WEBRTC call=\(serialLabel) ringback=unavailable")
                return
            }
            ringback = player
            logActivity("WEBRTC call=\(serialLabel) ringback=started")
        } catch {
            logActivity("WEBRTC call=\(serialLabel) ringbackError=\((error as NSError).code)")
        }
    }

    private func stopRingback() {
        ringback?.stop()
        ringback = nil
    }

    #if targetEnvironment(simulator)
    // Simulator callservicesd ends calls with reason 55 when it cannot host the system UI.
    private var ring: AVAudioPlayer?

    private func startRing() {
        guard NotificationPreferences.rings else { return }
        let filename = NotificationPreferences.ringtone.filename ?? "AlertSoft.wav"
        guard let url = Bundle.main.url(forResource: filename, withExtension: nil) else { return }
        ring = try? AVAudioPlayer(contentsOf: url)
        ring?.numberOfLoops = -1
        ring?.play()
    }
    #endif
    private var timeout: Task<Void, Never>?
    private var negotiation: Task<Void, Never>?
    private var recovery: Task<Void, Never>?
    private var candidateDrain: Task<Void, Never>?
    var acceptingInvites = false
    var onCallRecorded: ((RecentCall, MQTTCallRecord) -> Void)?
    var onCallEnded: (() async -> Void)?
    var onUnansweredIncoming: ((String, Bool, Duration) -> Void)?
    private var finished: [String: Date] = [:]

    var connectedSeconds: Int64 {
        session?.connectedAt.map { $0.duration(to: .now).components.seconds } ?? 0
    }

    static func canDial(_ number: String) -> Bool { SIPAccount.validUser(number) && number != "+" }

    func attach(_ transport: MQTTChat, account: SIPAccount, credentials: @escaping () async throws -> TURNResponse) {
        self.transport = transport
        self.account = account
        self.credentials = credentials
        if awaitingInvite {
            mark("mqtt-ready")
            if transport.supportsCalls { prefetchPendingPush(for: account.user, credentials: credentials) }
        }
        if let end = deferredEnd, end.user == account.user, end.until > .now {
            publish(end.action, id: end.id, to: end.peer)
        }
        if session?.connectedAt != nil { logActivity("WEBRTC call=\(serialLabel) signaling=restored") }
        deferredEnd = nil
        if awaitingInvite && !transport.supportsCalls { failPendingPush() }
    }

    func disconnect(notify: Bool) {
        // MQTT carries signaling. An established WebRTC media session can outlive its socket.
        if !notify, session?.connectedAt != nil {
            logActivity("WEBRTC call=\(serialLabel) signaling=lost media=retained")
        } else if notify || !awaitingInvite {
            finish(notify: notify, outcome: "hangup")
        }
        transport = nil
        credentials = nil
    }

    func reset() {
        guard session == nil else { return }
        phase = .idle
        error = nil
        endedConnectedSeconds = nil
    }

    func stop() {
        disconnect(notify: true)
        deferredEnd = nil
        account = nil
        finished = [:]
        reset()
    }

    func receive(_ event: MQTTChat.Event, signal: VoiceSignal, on connection: MQTTChat) {
        guard transport === connection, event.sender != account?.user,
              Self.canDial(event.sender), let action = event.callAction else { return }
        let callID = event.id.uuidString.lowercased()
        let now = Date.now
        // All actions share a call ID. Stages handle retransmissions and enqueue()
        // deduplicates ICE by candidate content, not by MQTT topic.
        finished = finished.filter { $0.value > now }
        let key = event.sender + "/" + callID
        guard finished[key] == nil else { return }

        if action == "invite" {
            // Broker replay can precede the chat cursor. Respect the invitation expiry.
            let replay = awaitingInvite && session?.id == callID && session?.peer == event.sender
            guard acceptingInvites || replay, signal.media == "audio",
                  event.payload.utf8.count <= 512, let expires = signal.expires,
                  Double(expires) > now.timeIntervalSince1970,
                  Double(expires) <= now.timeIntervalSince1970 + 30 else {
                if replay { failPendingPush() }
                return
            }
            if replay, let call = session {
                mark("invite-in")
                awaitingInvite = false
                if call.answerActionAt == nil {
                    setTimeout(min(25, Double(expires) - now.timeIntervalSince1970), serial: call.serial)
                }
                publish("ringing", id: callID, to: event.sender)
                logActivity("PUSH voip confirmed id=\(callID.prefix(8))")
                if let action = pendingAnswer { answerSystem(action) }
                return
            }
            if let session {
                if session.id != callID || session.peer != event.sender {
                    publish("busy", id: callID, to: event.sender)
                }
                return
            }
            let call = Session(id: callID, peer: event.sender, outgoing: false)
            #if !targetEnvironment(simulator)
            configureProvider()
            systemID = event.id
            #endif
            begin(call, phase: .incoming, seconds: min(25, Double(expires) - now.timeIntervalSince1970))
            #if targetEnvironment(simulator)
            startRing()
            #else
            reportIncoming(event.id, caller: call.peer, adopted: true) {}
            #endif
            publish("ringing", id: call.id, to: call.peer)
            return
        }

        guard let call = session, call.id == callID, call.peer == event.sender else {
            if (action == "cancel" || action == "hangup"), finished.count < 2048 {
                finished[key] = now.addingTimeInterval(90)
            }
            return
        }
        switch action {
        case "cancel" where !call.outgoing:
            finish(notify: false, outcome: "cancel")
        case "hangup":
            finish(notify: false, outcome: "hangup")
        case "reject", "busy":
            if call.outgoing && !call.accepted { finish(notify: false, outcome: action) }
        case "ringing" where call.outgoing && call.stage == .ringing:
            mark("ringing-in")
            phase = .ringing
            startRingbackIfReady()
        case "accept" where call.outgoing && call.stage == .ringing:
            mark("accept-in")
            stopRingback()
            session?.accepted = true
            session?.stage = .awaitingAnswer
            startConnecting()
            negotiation = Task { await self.makeOffer(serial: call.serial) }
        case "offer" where !call.outgoing && call.stage == .awaitingOffer:
            mark("offer-in")
            guard let sdp = signal.sdp, Self.audioSDP(sdp) else { finish(notify: true, outcome: "failed"); return }
            session?.stage = .negotiating
            negotiation = Task { await self.negotiate(serial: call.serial, remote: RTCSessionDescription(type: .offer, sdp: sdp)) }
        case "answer" where call.outgoing && call.stage == .awaitingAnswer:
            mark("answer-in")
            guard let sdp = signal.sdp, Self.audioSDP(sdp), peer != nil else { return }
            session?.stage = .negotiating
            negotiation = Task { await self.negotiate(serial: call.serial, remote: RTCSessionDescription(type: .answer, sdp: sdp)) }
        case "candidate" where call.accepted:
            if let candidate = signal.candidate { enqueue(candidate, serial: call.serial) }
        default:
            break
        }
    }

    func dial(_ number: String) {
        guard session == nil, Self.canDial(number), number != account?.user, transport?.supportsCalls == true, transport?.liveSince != nil else {
            if session == nil { error = MQTTChatError.unavailable.localizedDescription }
            return
        }
        let uuid = UUID()
        let call = Session(id: uuid.uuidString.lowercased(), peer: number, outgoing: true)
        #if targetEnvironment(simulator)
        begin(call, phase: .dialing, seconds: 25)
        sendInvite(call)
        #else
        configureProvider()
        systemID = uuid
        pendingStart = uuid
        begin(call, phase: .dialing, seconds: 25)
        let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .generic, value: number))
        action.isVideo = false
        request(action)
        #endif
    }

    func answer() async {
        if let systemID {
            request(CXAnswerCallAction(call: systemID))
            return
        }
        await acceptInvite()
    }

    private func acceptInvite() async {
        guard let call = session, !call.outgoing, call.stage == .ringing else { return }
        #if targetEnvironment(simulator)
        ring?.stop()
        ring = nil
        #endif
        session?.stage = .preparing
        startConnecting()
        mark("accept-start")
        do {
            try await preparePeer(serial: call.serial)
            try check(call.serial)
            session?.stage = .awaitingOffer
            session?.accepted = true
            try await send("accept", call: call)
        } catch {
            fail(error, stage: "accept", serial: call.serial)
        }
    }

    func hangUp() {
        if let systemID {
            request(CXEndCallAction(call: systemID))
            return
        }
        endLocal()
    }

    private func endLocal(action: CXEndCallAction? = nil) {
        let outcome = session.map { !$0.outgoing && !$0.accepted } == true ? "reject" : "hangup"
        finish(notify: true, outcome: outcome, showFailure: false, fromProvider: action != nil, endAction: action)
    }

    func toggleMute() {
        guard let audioTrack, phase == .connected else { return }
        if let systemID {
            request(CXSetMutedCallAction(call: systemID, muted: !muted))
            return
        }
        muted.toggle()
        audioTrack.isEnabled = !muted
    }

    func toggleSpeaker() {
        guard phase == .connected else { return }
        let audio = RTCAudioSession.sharedInstance()
        audio.lockForConfiguration()
        defer { audio.unlockForConfiguration() }
        do {
            try audio.overrideOutputAudioPort(speaker ? .none : .speaker)
            speaker.toggle()
        } catch {}
    }

    func audioInterruption(_ type: AVAudioSession.InterruptionType) {
        guard let call = session else { return }
        logActivity("WEBRTC call=\(serialLabel) interruption=\(type.rawValue) systemAudio=\(systemAudio)")
        switch type {
        case .began:
            stopRingback()
            // CallKit owns activation. Do not end the call or steal the audio session.
            if hasSystemCall && audioActive { RTCAudioSession.sharedInstance().isAudioEnabled = false }
        case .ended:
            if hasSystemCall && audioActive && systemAudio {
                RTCAudioSession.sharedInstance().isAudioEnabled = true
            }
            if call.outgoing { startRingbackIfReady() }
        @unknown default: break
        }
    }

    private func begin(_ call: Session, phase: Phase, seconds: Double) {
        completeEndTone()
        error = nil
        endedConnectedSeconds = nil
        session = call
        logActivity("WEBRTC call=\(call.id.prefix(8)) direction=\(call.outgoing ? "outgoing" : "incoming")")
        timingEvents.removeAll(keepingCapacity: true)
        mark(call.outgoing ? "dial" : awaitingInvite ? "push" : "invite-in")
        number = call.peer
        self.phase = phase
        setTimeout(seconds, serial: call.serial)
        if !awaitingInvite, let credentials { prefetchTURN(credentials) }
    }

    // PushKit reports the call first. Once the account is available, TURN can
    // run alongside MQTT reconnect without waiting for the replayed invite.
    func prefetchPendingPush(for user: String, credentials: @escaping () async throws -> TURNResponse) {
        guard awaitingInvite, pushUser == user else { return }
        prefetchTURN(credentials)
    }

    private func prefetchTURN(_ fetch: @escaping () async throws -> TURNResponse) {
        guard let serial = session?.serial, turnPrefetch == nil else { return }
        turnPrefetch = Task { [weak self] in
            // A speculative failure must not end a ringing call.
            try? await self?.requestTURN(serial: serial, fetch: fetch)
        }
    }

    private func turnTicket(serial: UUID) async throws -> TURNResponse {
        try check(serial)
        if let pending = turnPrefetch {
            let ticket = await pending.value
            try check(serial)
            turnPrefetch = nil
            if let ticket, ticket.expires > Int64(Date.now.timeIntervalSince1970) + 35 {
                return ticket
            }
        }
        guard let credentials else { throw MQTTChatError.unavailable }
        return try await requestTURN(serial: serial, fetch: credentials)
    }

    private func requestTURN(serial: UUID, fetch: () async throws -> TURNResponse) async throws -> TURNResponse {
        try check(serial)
        mark("turn-start", serial: serial)
        logActivity("WEBRTC call=\(serialLabel) turn-request")
        let ticket = try await fetch()
        try check(serial)
        mark("turn-ready", serial: serial)
        logActivity("WEBRTC call=\(serialLabel) turn-ready")
        return ticket
    }

    private func check(_ serial: UUID) throws {
        guard session?.serial == serial, !Task.isCancelled else { throw CancellationError() }
    }

    // One deadline covers PushKit replay, TURN, SDP and ICE. Replaying an
    // invite or entering acceptInvite after CallKit must not restart the clock.
    private func startConnecting() {
        guard let call = session, call.answerActionAt == nil else { return }
        let started = ContinuousClock.now
        session?.answerActionAt = started
        if !call.outgoing { mark("answer-action") }
        phase = .connecting
        logActivity("WEBRTC call=\(serialLabel) ui-state=connecting")
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(until: started.advanced(by: .seconds(10)), clock: .continuous) }
            catch { return }
            guard !Task.isCancelled, let self, self.session?.serial == call.serial,
                  self.session?.connectedAt == nil else { return }
            self.mark("answer-timeout")
            self.finish(notify: true, outcome: "failed")
        }
    }

    private func setTimeout(_ seconds: Double, serial: UUID) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled, let self, self.session?.serial == serial, self.session?.answerActionAt == nil else { return }
            self.finish(notify: true, outcome: "timeout")
        }
    }

    private func preparePeer(serial: UUID) async throws {
        mark("mic-check", serial: serial)
        guard await AVAudioApplication.requestRecordPermission() else {
            if session?.serial == serial { error = AppLanguage.text("请在设置中允许使用麦克风。") }
            throw MQTTChatError.unavailable
        }
        try check(serial)
        let ticket = try await turnTicket(serial: serial)
        try check(serial)
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = ticket.iceServers.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw MQTTChatError.unavailable
        }
        self.peer = peer
        monitorRoute(peer)
        let audio = RTCAudioSession.sharedInstance()
        let settings = RTCAudioSessionConfiguration.webRTC()
        settings.category = AVAudioSession.Category.playAndRecord.rawValue
        settings.mode = AVAudioSession.Mode.voiceChat.rawValue
        settings.categoryOptions = [.allowBluetoothHFP]
        audio.lockForConfiguration()
        defer { audio.unlockForConfiguration() }
        if hasSystemCall {
            audio.useManualAudio = true
            audio.isAudioEnabled = systemAudio
            try audio.setConfiguration(settings)
        } else {
            audio.useManualAudio = false
            try audio.setConfiguration(settings, active: true)
        }
        audioActive = true
        let track = Self.factory.audioTrack(with: Self.factory.audioSource(with: constraints), trackId: "voice")
        guard peer.add(track, streamIds: ["audio"]) != nil else { throw MQTTChatError.unavailable }
        audioTrack = track
        timingReceiver = peer.receivers.first
        timingReceiver?.delegate = self
        mark("peer-ready", serial: serial)
    }

    // All markers use this call's monotonic clock. Never log SDP, addresses or credentials.
    private var routeMonitor: NWPathMonitor?
    private var routeNetwork = "unknown"
    private var routePairs = [String: Int]()
    private var lastRoute: String?
    private var routeSample: Task<Void, Never>?

    private func monitorRoute(_ peer: RTCPeerConnection) {
        let monitor = NWPathMonitor()
        routeMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak peer] path in
            let network = path.status != .satisfied ? "offline" : path.usesInterfaceType(.wifi) ? "wifi" :
                path.usesInterfaceType(.cellular) ? "cellular" : path.usesInterfaceType(.wiredEthernet) ? "ethernet" : "other"
            Task { @MainActor in
                guard let self, let peer, self.peer === peer, self.routeNetwork != network else { return }
                self.routeNetwork = network
                if self.session?.connectedAt != nil { self.sampleRoute(peer) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "win.amazonberry.sipclient.call-path"))
    }

    private func sampleRoute(_ peer: RTCPeerConnection) {
        guard self.peer === peer, let call = session else { return }
        routeSample?.cancel()
        routeSample = Task { [weak self, weak peer] in
            // getStats may briefly return the preceding pair after a network handoff.
            for delay in [0, 350, 1200] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled, let self, let peer, self.peer === peer else { return }
                let report = await peer.statistics()
                guard !Task.isCancelled, self.session?.serial == call.serial, self.peer === peer else { return }
                guard let route = SelectedRoute.read(report.statistics) else { continue }
                let number = self.routePairs[route.id] ?? (self.routePairs.count + 1)
                self.routePairs[route.id] = number
                let summary = "pair=\(number) network=\(self.routeNetwork) \(route.details)"
                guard summary != self.lastRoute else { continue }
                self.lastRoute = summary
                self.logActivity("WEBRTC call=\(self.serialLabel) \(summary)")
            }
        }
    }

    private var timingReceiver: RTCRtpReceiver?
    private var timingEvents = Set<String>()

    private func mark(_ event: String, serial: UUID? = nil) {
        guard let call = session, serial == nil || call.serial == serial,
              timingEvents.insert(event).inserted else { return }
        let now = ContinuousClock.now
        func ms(_ start: ContinuousClock.Instant) -> Int64 {
            let elapsed = start.duration(to: now).components
            return elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        }
        let answer = call.answerActionAt.map { " sinceAnswerMs=\(ms($0))" } ?? ""
        logActivity("WEBRTC call=\(serialLabel) timing=\(event) elapsedMs=\(ms(call.startedClock))\(answer)")
    }

    private var serialLabel: String { session.map { String($0.id.prefix(8)) } ?? "-" }

    private func fail(_ error: Error, stage: String, serial: UUID) {
        guard session?.serial == serial else { return }
        mark("failed-" + stage, serial: serial)
        let failure = error as NSError
        logActivity("WEBRTC call=\(serialLabel) stage=\(stage) error=\(failure.domain):\(failure.code)")
        finish(notify: true, outcome: "failed")
    }

    private func makeOffer(serial: UUID) async {
        do {
            try await preparePeer(serial: serial)
            guard let call = session, let peer else { return }
            let description = try await peer.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
            try await sendDescription(description, action: "offer", call: call, peer: peer)
        } catch {
            fail(error, stage: "offer", serial: serial)
        }
    }

    private func negotiate(serial: UUID, remote: RTCSessionDescription) async {
        guard let call = session, call.serial == serial, let peer else { return }
        do {
            try await peer.setRemoteDescription(remote)
            try check(serial)
            mark("remote-sdp", serial: serial)
            drainCandidates(serial: serial)
            if remote.type == .offer {
                let description = try await peer.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
                try await sendDescription(description, action: "answer", call: call, peer: peer)
            }
        } catch {
            fail(error, stage: "remote-sdp", serial: serial)
        }
    }

    private func sendDescription(_ description: RTCSessionDescription, action: String,
                                 call: Session, peer: RTCPeerConnection) async throws {
        try check(call.serial)
        try await peer.setLocalDescription(description)
        try check(call.serial)
        mark("local-sdp", serial: call.serial)
        guard let sdp = peer.localDescription?.sdp else { throw MQTTChatError.unavailable }
        let included = Set(sdp.components(separatedBy: .newlines)
            .filter { $0.hasPrefix("a=candidate:") }.map { String($0.dropFirst(2)) })
        try await send(action, call: call, sdp: sdp)
        try check(call.serial)
        logActivity("WEBRTC call=\(serialLabel) sent=\(action) gatheringComplete=\(peer.iceGatheringState == .complete) candidates=\(included.count)")
        let queued = session?.localCandidates ?? []
        session?.localCandidates.removeAll()
        session?.localDescriptionSent = true
        for candidate in queued where !included.contains(candidate.candidate) {
            publishCandidate(candidate, call: call)
        }
    }

    private func didGather(_ candidate: VoiceSignal.Candidate, peer: RTCPeerConnection) {
        guard self.peer === peer, let call = session, candidate.candidate.utf8.count <= 1024 else { return }
        mark("local-candidate")
        if call.localDescriptionSent {
            publishCandidate(candidate, call: call)
        } else if call.localCandidates.count < 64, !call.localCandidates.contains(candidate) {
            session?.localCandidates.append(candidate)
        }
    }

    private func publishCandidate(_ candidate: VoiceSignal.Candidate, call: Session) {
        let frame = VoiceSignal(candidate: candidate)
        if let data = try? JSONEncoder().encode(frame) {
            transport?.enqueueCall(to: call.peer, callID: call.id, action: "candidate", payload: data)
        }
    }

    private static func audioSDP(_ text: String) -> Bool {
        guard text.hasPrefix("v=0") else { return false }
        let media = text.components(separatedBy: .newlines).filter { $0.hasPrefix("m=") }
        return media.count == 1 && media[0].hasPrefix("m=audio ")
    }

    private func enqueue(_ candidate: VoiceSignal.Candidate, serial: UUID) {
        guard let call = session, call.serial == serial, call.seenCandidates.count < 64,
              candidate.candidate.hasPrefix("candidate:"), candidate.candidate.utf8.count <= 1024,
              candidate.sdpMLineIndex == 0, !call.seenCandidates.contains(candidate) else { return }
        mark("remote-candidate")
        session?.seenCandidates.append(candidate)
        session?.pendingCandidates.append(candidate)
        drainCandidates(serial: serial)
    }

    private func drainCandidates(serial: UUID) {
        guard candidateDrain == nil, let peer, peer.remoteDescription != nil else { return }
        candidateDrain = Task {
            defer { if session?.serial == serial { candidateDrain = nil } }
            while session?.serial == serial, !Task.isCancelled,
                  let candidate = session?.pendingCandidates.first {
                session?.pendingCandidates.removeFirst()
                try? await peer.add(RTCIceCandidate(sdp: candidate.candidate,
                                                   sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid))
            }
        }
    }

    private func send(_ action: String, call: Session, expires: Int64? = nil, sdp: String? = nil) async throws {
        guard let transport else { throw MQTTChatError.unavailable }
        let frame = VoiceSignal(media: action == "invite" ? "audio" : nil, expires: expires, sdp: sdp)
        try await transport.publishCall(to: call.peer, callID: call.id, action: action, payload: JSONEncoder().encode(frame))
        mark(action + "-out", serial: call.serial)
    }

    private func publish(_ action: String, id: String, to recipient: String) {
        guard let transport else { return }
        transport.enqueueCall(to: recipient, callID: id, action: action, payload: Data("{}".utf8))
    }

    private func playEndTone(onCallRoute: Bool, completion: @escaping () -> Void) {
        guard onCallRoute, let url = Bundle.main.url(forResource: "CallEnd", withExtension: "wav"),
              let player = try? AVAudioPlayer(contentsOf: url) else {
            completion()
            NotificationPreferences.playCallEnd()
            return
        }
        endTone = player
        releaseAfterTone = completion
        player.delegate = self
        guard player.play() else {
            completeEndTone(fallback: true)
            return
        }
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }
        logActivity("WEBRTC endTone route=\(route.joined(separator: ","))")
        // Audio interruptions can prevent the delegate callback. Never leave CallKit waiting.
        endToneTimeout = Task { [weak self, weak player] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard let self, let player, self.endTone === player else { return }
            self.completeEndTone()
        }
    }

    private func completeEndTone(fallback: Bool = false) {
        guard let release = releaseAfterTone else { return }
        releaseAfterTone = nil
        endToneTimeout?.cancel()
        endToneTimeout = nil
        endTone?.stop()
        endTone = nil
        release()
        if fallback { NotificationPreferences.playCallEnd() }
    }

    private func finish(notify: Bool, outcome: String, showFailure: Bool = true, fromProvider: Bool = false,
                        endAction: CXEndCallAction? = nil) {
        guard let call = session else { return }
        turnPrefetch?.cancel()
        turnPrefetch = nil
        if peer != nil, lastRoute == nil { logActivity("WEBRTC call=\(serialLabel) pair=unknown network=\(routeNetwork)") }
        mark("end-" + outcome)
        stopRingback()
        // Keep the process runnable while the final signaling and call log are sent,
        // even after the active audio session is released on the lock screen.
        var backgroundTask = UIBackgroundTaskIdentifier.invalid
        func endBackgroundTask() {
            guard backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        if UIApplication.shared.applicationState == .background {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish WebRTC call") {
                endBackgroundTask()
            }
        }
        if notify, transport == nil {
            if call.accepted, let account {
                deferredEnd = (account.user, call.peer, call.id, "hangup", Date.now.addingTimeInterval(8))
            } else if outcome == "reject" || call.answerActionAt != nil, let pushUser {
                deferredEnd = (pushUser, call.peer, call.id, "reject", Date.now.addingTimeInterval(8))
            }
        }
        pushUser = nil
        let managed = hasSystemCall
        let endedID = systemID
        let endedAt = Date()
        let reason: CXCallEndedReason = outcome == "failed" ? .failed :
            (outcome == "timeout" || (outcome == "cancel" && !call.accepted)) ? .unanswered : .remoteEnded
        let started = pendingStart == nil
        pendingStart = nil
        systemID = nil
        awaitingInvite = false
        pendingAnswer?.fail()
        pendingAnswer = nil
        session = nil
        finished[call.peer + "/" + call.id] = Date.now.addingTimeInterval(90)
        if notify && started {
            publish(call.accepted ? "hangup" : call.outgoing ? "cancel" : "reject", id: call.id, to: call.peer)
        }
        timeout?.cancel()
        negotiation?.cancel()
        recovery?.cancel()
        candidateDrain?.cancel()
        candidateDrain = nil
        #if targetEnvironment(simulator)
        ring?.stop()
        ring = nil
        #endif
        // Stop both media directions immediately. Only the local audio route stays alive for the cue.
        audioTrack?.isEnabled = false
        routeSample?.cancel()
        routeSample = nil
        routeMonitor?.cancel()
        routeMonitor = nil
        routeNetwork = "unknown"
        routePairs.removeAll()
        lastRoute = nil
        timingReceiver?.delegate = nil
        timingReceiver = nil
        peer?.close()
        peer = nil
        audioTrack = nil
        let hadAudio = audioActive
        audioActive = false
        playEndTone(onCallRoute: managed ? systemAudio : hadAudio) { [provider] in
            if hadAudio {
                let audio = RTCAudioSession.sharedInstance()
                audio.lockForConfiguration()
                try? audio.overrideOutputAudioPort(.none)
                if managed { audio.isAudioEnabled = false } else { try? audio.setActive(false) }
                audio.unlockForConfiguration()
            }
            if let id = endedID, !fromProvider {
                provider?.reportCall(with: id, endedAt: endedAt, reason: reason)
            }
            endAction?.fulfill(withDateEnded: endedAt)
        }
        muted = false
        speaker = false
        let seconds = call.connectedAt.map { $0.duration(to: .now).components.seconds }
        endedConnectedSeconds = seconds
        logActivity("WEBRTC call=\(call.id.prefix(8)) ended=\(outcome) duration=\(seconds ?? 0) provider=\(fromProvider) notify=\(notify)")
        let missed = !call.outgoing && seconds == nil && ["timeout", "cancel"].contains(outcome)
        let recent = RecentCall(id: call.id, number: call.peer, address: nil, startedAt: call.started,
                                duration: Int(seconds ?? 0), incoming: !call.outgoing,
                                status: seconds != nil ? .Success : missed ? .Missed : .Declined,
                                hungUpBeforeAnswer: seconds == nil && ["cancel", "reject", "hangup"].contains(outcome))
        recentCalls.insert(recent, at: 0)
        let result: MQTTCallRecord.Result = seconds != nil ? .connected
            : MQTTCallRecord.Result(rawValue: outcome) ?? .cancel
        let record = MQTTCallRecord(callId: call.id, result: result, duration: min(seconds ?? 0, 86400))
        onCallRecorded?(recent, record)
        if missed { unreadMissedCalls += 1 }
        saveHistory()
        if missed || (!call.outgoing && !call.accepted && outcome == "reject") {
            onUnansweredIncoming?(call.peer, outcome == "reject", call.startedClock.duration(to: .now))
        }
        if showFailure && ["failed", "busy", "reject"].contains(outcome) {
            phase = call.answerActionAt != nil && call.connectedAt == nil ? .connectionFailed : .failed
        } else {
            phase = .idle
        }
        Task {
            await self.onCallEnded?()
            endBackgroundTask()
        }
    }

    private func mediaConnected() {
        guard let call = session, call.connectedAt == nil, let started = call.answerActionAt else { return }
        let now = ContinuousClock.now
        timeout?.cancel()
        recovery?.cancel()
        session?.connectedAt = now
        session?.stage = .connected
        phase = .connected
        logActivity("WEBRTC call=\(serialLabel) ui-state=connected")
        if call.outgoing, let systemID {
            provider?.reportOutgoingCall(with: systemID, connectedAt: Date())
        }
        let elapsed = started.duration(to: now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        logActivity("WEBRTC call=\(serialLabel) connected answerToConnectMs=\(milliseconds)")
    }

    private func iceChanged(_ state: RTCIceConnectionState, peer: RTCPeerConnection) {
        guard self.peer === peer, let call = session else { return }
        if state == .checking { mark("ice-checking") }
        if state == .failed { mark("ice-failed") }
        logActivity("WEBRTC call=\(serialLabel) ice-state=\(state.rawValue)")
        switch state {
        case .connected, .completed:
            sampleRoute(peer)
            recovery?.cancel()
            mark("ice-connected")
            mediaConnected()
        case .failed:
            finish(notify: true, outcome: "failed")
        case .disconnected:
            recovery?.cancel()
            recovery = Task {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                if session?.serial == call.serial { finish(notify: true, outcome: "failed") }
            }
        default: break
        }
    }

    func prepareActivityLog(user: String, host: String, port: UInt16) {
        activityLog = try? SIPActivityLog(accountKey: ShareInbox.accountKey(user: user, host: host))
    }

    func discardActivityLog() async throws {
        try await activityLog?.clear()
        activityLog = nil
    }

    func logActivity(_ event: String) { activityLog?.append("[\(Date.now.formatted(.iso8601))] \(event)") }

    func restoreMissedCallBadge(user: String, host: String, port: UInt16) {
        let key = "webrtc.calls." + ShareInbox.accountKey(user: user, host: host)
        historyKey = key
        recentCalls = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([RecentCall].self, from: $0) } ?? []
        unreadMissedCalls = UserDefaults.standard.integer(forKey: key + ".unread")
    }

    func markMissedCallsSeen(in calls: [RecentCall]) {
        guard unreadMissedCalls > 0 else { return }
        unreadMissedCalls = 0
        saveHistory()
    }

    func deleteRecentCall(_ id: String) {
        recentCalls.removeAll { $0.id == id }
        saveHistory()
    }

    func clearRecentCalls() {
        recentCalls = []
        unreadMissedCalls = 0
        saveHistory()
    }

    private func saveHistory() {
        guard let historyKey else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(recentCalls), forKey: historyKey)
        UserDefaults.standard.set(unreadMissedCalls, forKey: historyKey + ".unread")
    }
}

extension VoiceCall: RTCRtpReceiverDelegate {
    nonisolated func rtpReceiver(_ rtpReceiver: RTCRtpReceiver, didReceiveFirstPacketFor mediaType: RTCRtpMediaType) {
        guard mediaType == .audio else { return }
        let receiverID = ObjectIdentifier(rtpReceiver)
        Task { @MainActor [weak self] in
            guard let self, let receiver = self.timingReceiver, ObjectIdentifier(receiver) == receiverID else { return }
            self.mark("audio-packet")
            self.mediaConnected()
        }
    }
}

extension VoiceCall: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChangeLocalCandidate local: RTCIceCandidate,
                                    remoteCandidate remote: RTCIceCandidate, lastReceivedMs: Int32, changeReason: String) {
        Task { @MainActor [weak self] in self?.sampleRoute(peerConnection) }
    }


    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Task { @MainActor [weak self] in self?.iceChanged(newState, peer: peerConnection) }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let signal = VoiceSignal.Candidate(candidate: candidate.sdp, sdpMid: candidate.sdpMid,
                                           sdpMLineIndex: candidate.sdpMLineIndex)
        Task { @MainActor [weak self] in self?.didGather(signal, peer: peerConnection) }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        dataChannel.close()
    }
}

extension VoiceCall: AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard endTone === player else { return }
        completeEndTone(fallback: !flag)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        guard endTone === player else { return }
        completeEndTone(fallback: true)
    }
}

extension VoiceCall: @preconcurrency CXProviderDelegate {
    func configureProvider() {
        let ringtone = NotificationPreferences.rings ? NotificationPreferences.ringtone.filename : "AlertSilent.wav"
        if let provider {
            let config = provider.configuration
            if config.ringtoneSound != ringtone {
                config.ringtoneSound = ringtone
                provider.configuration = config
            }
            return
        }
        let config = CXProviderConfiguration()
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        config.includesCallsInRecents = true
        config.supportsVideo = false
        config.ringtoneSound = ringtone
        let provider = CXProvider(configuration: config)
        provider.setDelegate(self, queue: .main)
        self.provider = provider
    }

    // Report synchronously on PushKit's queue, before any authentication or network wait.
    func reportPush(_ fields: [AnyHashable: Any], user: String?, required: Bool,
                    completion: @escaping () -> Void) -> Bool {
        configureProvider()
        let parsed = (fields["id"] as? String).flatMap(UUID.init(uuidString:))
        let uuid = parsed ?? UUID()
        let id = uuid.uuidString.lowercased()
        let caller = fields["caller"] as? String ?? ""
        let remaining = ((fields["expires"] as? NSNumber)?.doubleValue ?? 0) - Date.now.timeIntervalSince1970
        let matches = session?.id == id && session?.peer == caller && session?.outgoing == false
        let valid = parsed != nil && user != nil && fields["callee"] as? String == user &&
            caller != user && Self.canDial(caller) && remaining > 0 && remaining <= 35 &&
            (finished[caller + "/" + id] ?? .distantPast) <= Date.now
        let duplicate = systemID == uuid
        let adopt = valid && !duplicate && (session == nil || (matches && phase == .incoming))
        if !required && (!adopt || acceptingInvites) { completion(); return false }
        logActivity("PUSH voip id=\(id.prefix(8)) required=\(required) adopt=\(adopt) duplicate=\(duplicate)")
        if adopt {
            systemID = uuid
            pushUser = user
            if !matches {
                awaitingInvite = true
                begin(Session(id: id, peer: caller, outgoing: false), phase: .incoming,
                      seconds: min(remaining, 12))
            }
        }
        reportIncoming(uuid, caller: valid ? caller : AppLanguage.text("来电"), adopted: adopt, completion: completion)
        return adopt
    }

    private func callUpdate(_ peer: String) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: peer)
        update.localizedCallerName = callNames[peer] ?? peer
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    private func reportIncoming(_ uuid: UUID, caller: String, adopted: Bool, completion: @escaping () -> Void) {
        let id = uuid.uuidString.lowercased()
        provider!.reportNewIncomingCall(with: uuid, update: callUpdate(caller)) { [weak self] error in
            Task { @MainActor in
                defer { completion() }
                guard let self else { return }
                if adopted, self.session?.id == id {
                    self.mark(error == nil ? "reported" : "report-failed")
                }
                self.logActivity("CALLKIT report id=\(id.prefix(8)) status=\((error as NSError?)?.code ?? 0)")
                if error != nil {
                    if adopted && self.systemID == uuid { self.finish(notify: true, outcome: "failed") }
                } else if self.systemID != uuid {
                    self.provider?.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
                }
            }
        }
    }

    func failPendingPush() {
        if awaitingInvite { finish(notify: false, outcome: "failed") }
    }

    private func request(_ action: CXCallAction) {
        let id = action.callUUID
        let ending = action is CXEndCallAction
        controller.request(CXTransaction(action: action)) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, self.systemID == id else { return }
                self.logActivity("CALLKIT transaction failed")
                if ending { self.endLocal() }
                else if self.pendingStart == id {
                    self.finish(notify: false, outcome: "failed", fromProvider: true)
                }
            }
        }
    }

    func providerDidReset(_ provider: CXProvider) {
        systemAudio = false
        completeEndTone(fallback: true)
        if hasSystemCall { finish(notify: true, outcome: "failed", fromProvider: true) }
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        let id = action.callUUID
        guard pendingStart == id, systemID == id, let call = session, call.outgoing,
              call.peer == action.handle.value else { action.fail(); return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        } catch {
            action.fail()
            finish(notify: false, outcome: "failed", fromProvider: true)
            return
        }
        pendingStart = nil
        logActivity("CALLKIT outgoing id=\(call.id.prefix(8))")
        provider.reportCall(with: id, updated: callUpdate(call.peer))
        provider.reportOutgoingCall(with: id, startedConnectingAt: Date())
        action.fulfill()
        sendInvite(call)
    }

    private func sendInvite(_ call: Session) {
        Task {
            guard self.session?.serial == call.serial else { return }
            do {
                try await send("invite", call: call, expires: Int64(Date.now.timeIntervalSince1970) + 25)
            } catch {
                if self.session?.serial == call.serial { finish(notify: false, outcome: "failed") }
            }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard action.callUUID == systemID, phase == .incoming, pendingAnswer == nil else {
            action.fail()
            return
        }
        pendingAnswer = action
        startConnecting()
        if awaitingInvite { mark("waiting-invite") }
        if !awaitingInvite { answerSystem(action) }
    }

    private func answerSystem(_ action: CXAnswerCallAction) {
        Task {
            guard pendingAnswer === action else { return }
            await acceptInvite()
            guard pendingAnswer === action else { return }
            pendingAnswer = nil
            if session?.accepted == true { action.fulfill() } else { action.fail() }
        }
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        if let start = action as? CXStartCallAction, pendingStart == start.callUUID {
            finish(notify: false, outcome: "failed", fromProvider: true)
        } else if pendingAnswer === action {
            mark("answer-timeout")
            pendingAnswer = nil
            finish(notify: true, outcome: "failed")
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard action.callUUID == systemID else { action.fail(); return }
        logActivity("CALLKIT endAction id=\(serialLabel)")
        endLocal(action: action)
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard action.callUUID == systemID, let audioTrack else { action.fail(); return }
        muted = action.isMuted
        audioTrack.isEnabled = !muted
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        systemAudio = true
        logActivity("CALLKIT audio=activated")
        mark("audio-activated")
        let rtc = RTCAudioSession.sharedInstance()
        rtc.audioSessionDidActivate(audioSession)
        rtc.isAudioEnabled = true
        startRingbackIfReady()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        stopRingback()
        systemAudio = false
        completeEndTone(fallback: true)
        mark("audio-deactivated")
        logActivity("CALLKIT audio=deactivated")
        let rtc = RTCAudioSession.sharedInstance()
        rtc.isAudioEnabled = false
        rtc.audioSessionDidDeactivate(audioSession)
    }
}
