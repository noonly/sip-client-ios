import AVFoundation
import SwiftUI
import UIKit
import WebRTC

struct VoiceSignal: Codable {
    struct Candidate: Codable, Equatable {
        let candidate: String
        let sdpMid: String?
        let sdpMLineIndex: Int32
    }

    let type: String
    let action: String
    let callId: String
    var expires: Int64? = nil
    var sdp: String? = nil
    var candidate: Candidate? = nil
}

@MainActor
final class VoiceCall: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle, incoming, connecting, ringing, connected, ending, ended, failed

        var active: Bool {
            switch self {
            case .incoming, .connecting, .ringing, .connected, .ending: true
            default: false
            }
        }

        var label: String {
            switch self {
            case .idle: ""
            case .incoming: AppLanguage.text("来电")
            case .connecting: AppLanguage.text("正在连接…")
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
        var answeredAt: ContinuousClock.Instant?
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
    private var session: Session?
    private var peer: RTCPeerConnection?
    private var audioTrack: RTCAudioTrack?
    private var audioActive = false
    private var ring: AVAudioPlayer?
    private var timeout: Task<Void, Never>?
    private var negotiation: Task<Void, Never>?
    private var recovery: Task<Void, Never>?
    private var candidateDrain: Task<Void, Never>?
    var acceptingInvites = false
    var onCallEnded: (() -> Void)?
    var onUnansweredIncoming: ((String, Bool, Duration) -> Void)?
    private var seenEvents: [String: Date] = [:]
    private var finished: [String: Date] = [:]

    var connectedSeconds: Int64 {
        session?.connectedAt.map { $0.duration(to: .now).components.seconds } ?? 0
    }

    static func canDial(_ number: String) -> Bool { SIPAccount.validUser(number) && number != "+" }

    func attach(_ transport: MQTTChat, account: SIPAccount, credentials: @escaping () async throws -> TURNResponse) {
        self.transport = transport
        self.account = account
        self.credentials = credentials
    }

    func disconnect(notify: Bool) {
        finish(notify: notify, outcome: "hangup")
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
        account = nil
        seenEvents = [:]
        finished = [:]
        reset()
    }

    func receive(_ event: MQTTChat.Event, signal: VoiceSignal, on connection: MQTTChat) {
        guard transport === connection, event.sender != account?.user,
              Self.canDial(event.sender), let uuid = UUID(uuidString: signal.callId),
              uuid.uuidString.lowercased() == signal.callId else { return }
        let now = Date.now
        seenEvents = seenEvents.filter { $0.value > now }
        finished = finished.filter { $0.value > now }
        let eventKey = event.sender + "/" + event.id.uuidString
        guard seenEvents[eventKey] == nil, seenEvents.count < 2048 else { return }
        seenEvents[eventKey] = now.addingTimeInterval(90)
        let key = event.sender + "/" + signal.callId
        guard finished[key] == nil else { return }

        if signal.action == "invite" {
            guard acceptingInvites, let live = connection.liveSince,
                  event.brokerTimeMilliseconds.map({ Double($0) / 1000 >= floor(live.timeIntervalSince1970 * 1000) / 1000 }) ?? true,
                  event.payload.utf8.count <= 512, let expires = signal.expires,
                  Double(expires) > now.timeIntervalSince1970,
                  Double(expires) <= now.timeIntervalSince1970 + 30 else { return }
            if let session {
                if session.id != signal.callId || session.peer != event.sender {
                    publish("busy", id: signal.callId, to: event.sender)
                }
                return
            }
            let call = Session(id: signal.callId, peer: event.sender, outgoing: false)
            begin(call, phase: .incoming, seconds: min(25, Double(expires) - now.timeIntervalSince1970))
            publish("ringing", id: call.id, to: call.peer)
            startRing()
            return
        }

        guard let call = session, call.id == signal.callId, call.peer == event.sender else {
            if signal.action == "cancel", connection.liveSince != nil {
                finished[key] = now.addingTimeInterval(90)
            }
            return
        }
        switch signal.action {
        case "cancel" where !call.outgoing:
            finish(notify: false, outcome: "cancel")
        case "hangup":
            finish(notify: false, outcome: "hangup")
        case "reject", "busy":
            if call.outgoing && !call.accepted { finish(notify: false, outcome: signal.action) }
        case "ringing" where call.outgoing && call.stage == .ringing:
            phase = .ringing
        case "accept" where call.outgoing && call.stage == .ringing:
            session?.accepted = true
            session?.stage = .awaitingAnswer
            phase = .connecting
            setTimeout(35, serial: call.serial)
            negotiation = Task { await self.makeOffer(serial: call.serial) }
        case "offer" where !call.outgoing && call.stage == .awaitingOffer:
            guard let sdp = signal.sdp, Self.audioSDP(sdp) else { finish(notify: true, outcome: "failed"); return }
            session?.stage = .negotiating
            negotiation = Task { await self.negotiate(serial: call.serial, remote: RTCSessionDescription(type: .offer, sdp: sdp)) }
        case "answer" where call.outgoing && call.stage == .awaitingAnswer:
            guard let sdp = signal.sdp, Self.audioSDP(sdp), peer != nil else { return }
            session?.stage = .negotiating
            negotiation = Task { await self.negotiate(serial: call.serial, remote: RTCSessionDescription(type: .answer, sdp: sdp)) }
        case "candidate" where call.accepted:
            if let candidate = signal.candidate { enqueue(candidate, serial: call.serial) }
        default:
            break
        }
    }

    func dial(_ number: String) async {
        guard session == nil, Self.canDial(number), number != account?.user, transport?.liveSince != nil else {
            if session == nil { error = MQTTChatError.unavailable.localizedDescription }
            return
        }
        let call = Session(id: UUID().uuidString.lowercased(), peer: number, outgoing: true)
        begin(call, phase: .connecting, seconds: 25)
        do {
            try await send("invite", call: call, expires: Int64(Date.now.timeIntervalSince1970) + 25)
        } catch {
            if session?.serial == call.serial { finish(notify: false, outcome: "failed") }
        }
    }

    func answer() async {
        guard let call = session, !call.outgoing, call.stage == .ringing else { return }
        ring?.stop()
        ring = nil
        session?.stage = .preparing
        session?.answeredAt = .now
        phase = .connecting
        do {
            try await preparePeer(serial: call.serial)
            try check(call.serial)
            session?.stage = .awaitingOffer
            session?.accepted = true
            setTimeout(35, serial: call.serial)
            try await send("accept", call: call)
        } catch {
            fail(error, stage: "accept", serial: call.serial)
        }
    }

    func hangUp() {
        let outcome = session.map { !$0.outgoing && !$0.accepted } == true ? "reject" : "hangup"
        finish(notify: true, outcome: outcome, showFailure: false)
    }

    func toggleMute() {
        guard let audioTrack, phase == .connected else { return }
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

    func audioInterrupted() {
        if audioActive { finish(notify: true, outcome: "failed") }
    }

    private func begin(_ call: Session, phase: Phase, seconds: Double) {
        error = nil
        endedConnectedSeconds = nil
        session = call
        logActivity("WEBRTC call=\(call.id.prefix(8)) direction=\(call.outgoing ? "outgoing" : "incoming")")
        number = call.peer
        self.phase = phase
        setTimeout(seconds, serial: call.serial)
    }

    private func check(_ serial: UUID) throws {
        guard session?.serial == serial, !Task.isCancelled else { throw CancellationError() }
    }

    private func setTimeout(_ seconds: Double, serial: UUID) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.session?.serial == serial else { return }
            self.finish(notify: true, outcome: "timeout")
        }
    }

    private func startRing() {
        guard NotificationPreferences.rings else { return }
        let filename = NotificationPreferences.ringtone.filename ?? "AlertSoft.wav"
        guard let url = Bundle.main.url(forResource: filename, withExtension: nil) else { return }
        ring = try? AVAudioPlayer(contentsOf: url)
        ring?.numberOfLoops = -1
        ring?.play()
    }

    private func preparePeer(serial: UUID) async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            if session?.serial == serial { error = AppLanguage.text("请在设置中允许使用麦克风。") }
            throw MQTTChatError.unavailable
        }
        try check(serial)
        guard let credentials else { throw MQTTChatError.unavailable }
        logActivity("WEBRTC call=\(serialLabel) turn-request")
        let ticket = try await credentials()
        try check(serial)
        logActivity("WEBRTC call=\(serialLabel) turn-ready")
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
        let audio = RTCAudioSession.sharedInstance()
        let settings = RTCAudioSessionConfiguration.webRTC()
        settings.category = AVAudioSession.Category.playAndRecord.rawValue
        settings.mode = AVAudioSession.Mode.voiceChat.rawValue
        settings.categoryOptions = [.allowBluetoothHFP]
        audio.lockForConfiguration()
        defer { audio.unlockForConfiguration() }
        try audio.setConfiguration(settings, active: true)
        audioActive = true
        let track = Self.factory.audioTrack(with: Self.factory.audioSource(with: constraints), trackId: "voice")
        guard peer.add(track, streamIds: ["audio"]) != nil else { throw MQTTChatError.unavailable }
        audioTrack = track
    }

    private var serialLabel: String { session.map { String($0.id.prefix(8)) } ?? "-" }

    private func fail(_ error: Error, stage: String, serial: UUID) {
        guard session?.serial == serial else { return }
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
        if call.localDescriptionSent {
            publishCandidate(candidate, call: call)
        } else if call.localCandidates.count < 64, !call.localCandidates.contains(candidate) {
            session?.localCandidates.append(candidate)
        }
    }

    private func publishCandidate(_ candidate: VoiceSignal.Candidate, call: Session) {
        let frame = VoiceSignal(type: "call", action: "candidate", callId: call.id, candidate: candidate)
        if let data = try? JSONEncoder().encode(frame) {
            transport?.enqueueCall(to: call.peer, payload: data)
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
        let frame = VoiceSignal(type: "call", action: action, callId: call.id, expires: expires, sdp: sdp)
        try await transport.publishCall(to: call.peer, payload: JSONEncoder().encode(frame))
    }

    private func publish(_ action: String, id: String, to recipient: String) {
        guard let transport else { return }
        let frame = VoiceSignal(type: "call", action: action, callId: id)
        if let payload = try? JSONEncoder().encode(frame) {
            transport.enqueueCall(to: recipient, payload: payload)
        }
    }

    private func finish(notify: Bool, outcome: String, showFailure: Bool = true) {
        guard let call = session else { return }
        // Keep the process runnable while the final signaling and call log are sent,
        // even after the active audio session is released on the lock screen.
        var backgroundTask = UIBackgroundTaskIdentifier.invalid
        func endBackgroundTask() {
            guard backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        if UIApplication.shared.applicationState == .background, audioActive {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish WebRTC call") {
                endBackgroundTask()
            }
        }
        session = nil
        finished[call.peer + "/" + call.id] = Date.now.addingTimeInterval(90)
        if notify {
            publish(call.accepted ? "hangup" : call.outgoing ? "cancel" : "reject", id: call.id, to: call.peer)
        }
        timeout?.cancel()
        negotiation?.cancel()
        recovery?.cancel()
        candidateDrain?.cancel()
        candidateDrain = nil
        ring?.stop()
        ring = nil
        peer?.close()
        peer = nil
        audioTrack = nil
        if audioActive {
            let audio = RTCAudioSession.sharedInstance()
            audio.lockForConfiguration()
            try? audio.overrideOutputAudioPort(.none)
            try? audio.setActive(false)
            audio.unlockForConfiguration()
            audioActive = false
        }
        muted = false
        speaker = false
        let seconds = call.connectedAt.map { $0.duration(to: .now).components.seconds }
        endedConnectedSeconds = seconds
        logActivity("WEBRTC call=\(call.id.prefix(8)) ended=\(outcome) duration=\(seconds ?? 0)")
        let missed = !call.outgoing && seconds == nil && ["timeout", "cancel"].contains(outcome)
        recentCalls.insert(RecentCall(id: call.id, number: call.peer, address: nil, startedAt: call.started,
                                      duration: Int(seconds ?? 0), incoming: !call.outgoing,
                                      status: seconds != nil ? .Success : missed ? .Missed : .Declined,
                                      hungUpBeforeAnswer: seconds == nil && ["cancel", "reject", "hangup"].contains(outcome)), at: 0)
        if missed { unreadMissedCalls += 1 }
        saveHistory()
        if missed || (!call.outgoing && !call.accepted && outcome == "reject") {
            onUnansweredIncoming?(call.peer, outcome == "reject", call.startedClock.duration(to: .now))
        }
        if showFailure && ["failed", "busy", "reject"].contains(outcome) {
            phase = .failed
        } else {
            phase = .idle
        }
        let finalTransport = transport
        Task {
            if call.outgoing, let transport = finalTransport {
                let payload: [String: Any] = ["type": "call_log", "callId": call.id, "result": outcome, "duration": seconds ?? 0]
                if let data = try? JSONSerialization.data(withJSONObject: payload),
                   let body = String(data: data, encoding: .utf8), let id = UUID(uuidString: call.id) {
                    try? await transport.publishMessage(to: call.peer, id: id, body: body)
                }
            }
            self.onCallEnded?()
            endBackgroundTask()
        }
    }

    private func iceChanged(_ state: RTCIceConnectionState, peer: RTCPeerConnection) {
        guard self.peer === peer, let call = session else { return }
        logActivity("WEBRTC call=\(serialLabel) ice-state=\(state.rawValue)")
        switch state {
        case .connected, .completed:
            recovery?.cancel()
            timeout?.cancel()
            if session?.connectedAt == nil {
                session?.connectedAt = .now
                let elapsed = call.answeredAt.map { $0.duration(to: .now).components }
                let milliseconds = elapsed.map { $0.seconds * 1_000 + $0.attoseconds / 1_000_000_000_000_000 }
                let timing = milliseconds.map { " answerToConnectMs=\($0)" } ?? ""
                logActivity("WEBRTC call=\(call.id.prefix(8)) connected\(timing)")
            }
            session?.stage = .connected
            phase = .connected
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

    func shouldPresentIncomingCall(for phase: Phase) -> Bool { phase == .incoming }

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

extension VoiceCall: RTCPeerConnectionDelegate {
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
