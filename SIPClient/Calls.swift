import AVFoundation
import SwiftUI
import linphonesw

struct RecentCall: Identifiable {
    enum EndedBeforeAnswer {
        case local, peer
    }

    let id: String
    let number: String
    let address: String?
    let startedAt: Date
    let duration: Int
    let incoming: Bool
    let connected: Bool
    let endedBeforeAnswer: EndedBeforeAnswer?

    var direction: String { incoming ? AppLanguage.text("来电") : AppLanguage.text("去电") }
    var icon: String {
        switch endedBeforeAnswer {
        case .local: incoming ? "arrow.turn.down.right" : "arrow.turn.up.left"
        case .peer: incoming ? "arrow.turn.down.left" : "arrow.turn.up.right"
        case nil: incoming ? "arrow.down.left" : "arrow.up.right"
        }
    }

    var accessibilityLabel: String {
        let outcome: String
        if connected {
            outcome = AppLanguage.text("，已接通")
        } else if endedBeforeAnswer == .local {
            outcome = AppLanguage.text("，我在接通前挂断")
        } else if endedBeforeAnswer == .peer {
            outcome = AppLanguage.text("，对方在接通前挂断")
        } else {
            outcome = AppLanguage.text("，未接通")
        }
        return direction + outcome
    }
}

@MainActor
final class VoiceCall: ObservableObject {
    enum Phase: Equatable {
        case idle, incoming, connecting, ringing, connected, ending, ended, failed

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

        var active: Bool {
            switch self {
            case .incoming, .connecting, .ringing, .connected, .ending: true
            default: false
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var recentCalls: [RecentCall] = []
    @Published private(set) var incoming = false
    @Published private(set) var number = ""
    @Published private(set) var muted = false
    @Published private(set) var speaker = false
    @Published var error: String?
    var onMessage: ((String, String, UUID?, String) -> Void)?
    var onReceipt: ((String, UUID, DeliveryState) -> Void)?
    var onTyping: ((String, Bool) -> Void)?

    private var core: Core?
    private var delegate: CoreDelegateStub?
    private var sdkAccount: Account?
    private var configuration: SIPAccount?
    private var registration: CheckedContinuation<Void, Error>?
    private var call: Call?
    private var attempt: UUID?
    private var connectedAt: ContinuousClock.Instant?
    private var audioActive = false
    private var rooms = [String: ChatRoom]()
    private var outgoing = [UUID: (ChatMessage, ChatMessageDelegateStub)]()
    private var pending = [UUID: CheckedContinuation<Int, Error>]()
    private var recentMessages: [UUID] = []

    func start(account: SIPAccount) async throws {
        let factory = Factory.Instance
        let core = try factory.createCore(configPath: nil, factoryConfigPath: nil, systemContext: nil)
        self.core = core
        configuration = account
        core.ipv6Enabled = true
        core.callkitEnabled = false
        core.pushNotificationEnabled = false
        core.chatMessagesAggregationEnabled = false
        core.autoSendRingingEnabled = true
        core.echoCancellationEnabled = true
        core.audioAdaptiveJittcompEnabled = true
        let nat = try core.createNatPolicy()
        nat.iceEnabled = true
        core.natPolicy = nat
        core.imNotifPolicy?.enableAll()

        let delegate = CoreDelegateStub(
            onCallStateChanged: { [weak self] _, call, state, _ in
                Task { @MainActor in self?.update(call, state: state) }
            },
            onCallLogUpdated: { [weak self] callbackCore, _ in
                Task { @MainActor in
                    guard let self, self.core === callbackCore else { return }
                    self.refreshRecentCalls()
                }
            },
            onMessageReceived: { [weak self] _, room, message in
                Task { @MainActor in self?.receive(room: room, message: message) }
            },
            onIsComposingReceived: { [weak self] _, room in
                guard let user = room.peerAddress?.username else { return }
                let composing = room.isRemoteComposing
                Task { @MainActor in self?.onTyping?(user, composing) }
            },
            onAccountRegistrationStateChanged: { [weak self] callbackCore, registeredAccount, state, _ in
                let code = registeredAccount.errorInfo?.protocolCode ?? 0
                let reason = registeredAccount.errorInfo?.reason
                Task { @MainActor in
                    guard let self, self.core === callbackCore else { return }
                    if state == .Ok { self.finishRegistration(.success(())) }
                    if state == .Failed {
                        let error: SIPError
                        if code == 408 || reason == .NoResponse || reason == .NotAnswered { error = .timeout }
                        else if code >= 300 { error = .response(code) }
                        else if reason == .Forbidden || reason == .Unauthorized { error = .authentication }
                        else { error = .connection }
                        self.finishRegistration(.failure(error))
                    }
                }
            }
        )
        self.delegate = delegate
        core.addDelegate(delegate: delegate)
        try core.start()
        core.addAuthInfo(info: try factory.createAuthInfo(username: account.user, userid: nil,
                                                          passwd: account.password, ha1: nil, realm: nil,
                                                          domain: account.host))
        let parameters = try core.createAccountParams()
        try parameters.setIdentityaddress(newValue: factory.createAddress(addr: account.identity))
        try parameters.setServeraddress(newValue: factory.createAddress(addr: "\(account.registrar);transport=udp"))
        parameters.outboundProxyEnabled = true
        parameters.cpimInBasicChatRoomEnabled = false
        parameters.registerEnabled = true
        let registeredAccount = try core.createAccount(params: parameters)
        sdkAccount = registeredAccount
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            registration = continuation
            do {
                try core.addAccount(account: registeredAccount)
                core.defaultAccount = registeredAccount
            } catch {
                finishRegistration(.failure(error))
            }
            Task { @MainActor [weak self, weak core] in
                try? await Task.sleep(for: .seconds(12))
                guard let self, self.core === core else { return }
                self.finishRegistration(.failure(SIPError.timeout))
            }
        }
    }

    func clearRecentCalls() {
        sdkAccount?.clearCallLogs()
        refreshRecentCalls()
    }

    func clearChatHistory() {
        guard let sdkAccount, pending.isEmpty else { return }
        for id in Array(outgoing.keys) { removeMessageListener(id) }
        for room in sdkAccount.chatRooms { room.deleteHistory() }
        rooms.removeAll()
    }

    private func refreshRecentCalls() {
        guard let sdkAccount else { return }
        recentCalls = sdkAccount.callLogs.enumerated().map { index, log in
            let address = log.remoteAddress
            let number = address?.username ?? address?.asStringUriOnly() ?? AppLanguage.text("未知分机")
            let timestamp = log.startDate
            let incoming = log.dir == .Incoming
            let connected = log.status == .Success || log.status == .AcceptedElsewhere
            let error = log.errorInfo
            let endedBeforeAnswer = connected ? nil : Self.endedBeforeAnswer(
                incoming: incoming, status: log.status, code: error?.protocolCode, reason: error?.reason
            )
            return RecentCall(id: log.callId ?? "\(timestamp)/\(index)",
                              number: number, address: address?.asStringUriOnly(),
                              startedAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
                              duration: max(0, log.duration), incoming: incoming,
                              connected: connected, endedBeforeAnswer: endedBeforeAnswer)
        }.sorted { $0.startedAt > $1.startedAt }
    }

    private static func endedBeforeAnswer(
        incoming: Bool, status: Call.Status, code: Int?, reason: Reason?
    ) -> RecentCall.EndedBeforeAnswer? {
        if incoming {
            if status == .Declined && reason != .DoNotDisturb { return .local }
            // Linphone can record a canceled incoming call as missed.
            if status == .Aborted || (status == .Missed && code == 487) { return .peer }
        } else {
            if status == .Declined || code == 603 { return .peer }
            // The caller is this device. Keep signaling failures separate from cancellation.
            if status == .Aborted &&
                (code == 487 || ((code == nil || code == 0) && (reason == nil || reason == Reason.None))) {
                return .local
            }
        }
        return nil
    }

    private func finishRegistration(_ result: Result<Void, Error>) {
        let continuation = registration
        registration = nil
        if case .success = result { refreshRecentCalls() }
        continuation?.resume(with: result)
    }

    func stop() {
        finishRegistration(.failure(SIPError.connection))
        for continuation in pending.values { continuation.resume(throwing: SIPError.connection) }
        pending.removeAll()
        for (message, listener) in outgoing.values { message.removeDelegate(delegate: listener) }
        outgoing.removeAll()
        recentMessages.removeAll()
        rooms.removeAll()
        if let delegate { core?.removeDelegate(delegate: delegate) }
        delegate = nil
        if let call { try? call.terminate() }
        phase = .idle
        reset()
        core?.stop()
        core = nil
        sdkAccount = nil
        configuration = nil
        recentCalls = []
    }

    func message(to user: String, body: String, contentType: String = "text/plain",
                 messageID: UUID? = nil) async throws -> Int {
        guard let core, let configuration, let sdkAccount else { throw SIPError.connection }
        guard body.utf8.count <= 1000 else { throw SIPError.tooLong }
        let room = try chatRoom(for: user, core: core, configuration: configuration)
        let textCPIM = contentType == CPIMMessage.type ? CPIMMessage(body) : nil
        let nativeCPIM = textCPIM?.contentType == "text/plain"
        let id = messageID ?? UUID()
        if let params = sdkAccount.params?.clone(), params.cpimInBasicChatRoomEnabled != nativeCPIM {
            params.cpimInBasicChatRoomEnabled = nativeCPIM
            sdkAccount.params = params
        }
        let chat = try room.createEmptyMessage()
        let content = try Factory.Instance.createContent()
        if contentType == CPIMMessage.type && !nativeCPIM {
            content.type = "message"
            content.subtype = "cpim"
        } else {
            content.type = "text"
            content.subtype = "plain"
            content.addContentTypeParameter(name: "charset", value: "UTF-8")
        }
        content.utf8Text = nativeCPIM ? textCPIM?.body : body
        chat.addContent(content: content)
        if !nativeCPIM, let messageID {
            chat.addCustomHeader(headerName: "X-SIPClient-Message-ID", headerValue: messageID.uuidString)
        }
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            let tracked = messageID != nil
            if tracked {
                recentMessages.append(id)
                if recentMessages.count > 256,
                   let oldest = recentMessages.first(where: { pending[$0] == nil }) {
                    removeMessageListener(oldest)
                }
            }
            let listener = ChatMessageDelegateStub(onMsgStateChanged: { [weak self] _, state in
                Task { @MainActor in self?.messageChanged(id, to: user, state: state, trackReceipts: tracked) }
            })
            outgoing[id] = (chat, listener)
            chat.addDelegate(delegate: listener)
            chat.send()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(16))
                if let self, let waiter = self.pending.removeValue(forKey: id) {
                    self.removeMessageListener(id)
                    waiter.resume(throwing: SIPError.timeout)
                }
            }
        }
    }

    private func messageChanged(_ id: UUID, to user: String, state: ChatMessage.State, trackReceipts: Bool) {
        guard outgoing[id] != nil else { return }
        switch state {
        case .Delivered, .DeliveredToUser, .Displayed:
            if state == .DeliveredToUser { onReceipt?(user, id, .received) }
            if state == .Displayed { onReceipt?(user, id, .read) }
            pending.removeValue(forKey: id)?.resume(returning: 200)
            if !trackReceipts || state == .Displayed { removeMessageListener(id) }
        case .NotDelivered:
            let message = outgoing[id]?.0
            let code = message?.errorInfo?.protocolCode ?? 0
            pending.removeValue(forKey: id)?.resume(throwing: code > 0 ? SIPError.response(code) : SIPError.connection)
            removeMessageListener(id)
        default: break
        }
    }

    private func removeMessageListener(_ id: UUID) {
        recentMessages.removeAll { $0 == id }
        if let (message, listener) = outgoing.removeValue(forKey: id) {
            message.removeDelegate(delegate: listener)
        }
    }

    private func receive(room: ChatRoom, message: ChatMessage) {
        guard let sender = message.fromAddress?.username, SIPAccount.validUser(sender) else { return }
        rooms[sender] = room
        let id = UUID(uuidString: message.getCustomHeader(headerName: "X-SIPClient-Message-ID"))
        if let text = message.utf8Text {
            onMessage?(sender, text, id, "text/plain")
        } else if let content = message.contents.first, let text = content.utf8Text {
            onMessage?(sender, text, id, "\(content.type)/\(content.subtype)")
        }
    }

    private func chatRoom(for user: String, core: Core, configuration: SIPAccount) throws -> ChatRoom {
        if let room = rooms[user] { return room }
        let peer = try Factory.Instance.createAddress(addr: "sip:\(user)@\(configuration.host)")
        let room: ChatRoom
        if let existing = core.getChatRoom(addr: peer) { room = existing }
        else { room = try core.createChatRoom(participant: peer) }
        rooms[user] = room
        return room
    }

    func compose(to user: String) {
        guard let core, let configuration,
              let room = try? chatRoom(for: user, core: core, configuration: configuration) else { return }
        room.compose()
    }

    func markRead(_ sender: String) { rooms[sender]?.markAsRead() }

    static func canDial(_ number: String) -> Bool {
        SIPAccount.validUser(number) ||
        (!number.isEmpty && number.utf8.count <= 32 &&
         number.utf8.allSatisfy { (48...57).contains($0) || $0 == 42 || $0 == 35 })
    }

    func dial(_ number: String) async {
        guard let core, let account = configuration, phase == .idle, Self.canDial(number) else { return }
        let attempt = UUID()
        self.attempt = attempt
        self.number = number
        phase = .connecting
        let allowed = await microphoneAllowed()
        guard self.attempt == attempt else { return }
        guard allowed else {
            finish(.failed, error: AppLanguage.text("请在 iPhone 设置中允许麦克风访问。"))
            return
        }

        do {
            let destination = number.replacingOccurrences(of: "#", with: "%23")
            let address = try Factory.Instance.createAddress(addr: "sip:\(destination)@\(account.host):\(account.port);transport=udp")
            let params = try audioParameters(core, for: nil)
            try startAudio(core)
            guard let outgoing = core.inviteAddressWithParams(addr: address, params: params) else {
                finish(.failed, error: AppLanguage.text("SIP 呼叫未能发起，请检查分机号和网络。"))
                return
            }
            call = outgoing
        } catch {
            finish(.failed, error: AppLanguage.text("无法启动语音通话，请检查网络和麦克风权限。"))
        }
    }

    func answer() async {
        guard phase == .incoming, let core, let call else { return }
        phase = .connecting
        let allowed = await microphoneAllowed()
        guard self.call === call, phase == .connecting else { return }
        guard allowed else {
            try? call.decline(reason: .Declined)
            finish(.failed, error: AppLanguage.text("请在 iPhone 设置中允许麦克风访问。"))
            return
        }
        do {
            let params = try audioParameters(core, for: call)
            try startAudio(core)
            try call.acceptWithParams(params: params)
        } catch {
            try? call.terminate()
            finish(.failed, error: AppLanguage.text("无法接听此通话。"))
        }
    }

    private func microphoneAllowed() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
    }

    private func audioParameters(_ core: Core, for call: Call?) throws -> CallParams {
        let params = try core.createCallParams(call: call)
        params.account = sdkAccount
        params.audioEnabled = true
        params.audioDirection = .SendRecv
        params.videoEnabled = false
        return params
    }

    private func startAudio(_ core: Core) throws {
        guard !audioActive else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: .allowBluetoothHFP)
        try session.setActive(true)
        core.micEnabled = true
        audioActive = true
    }

    func hangUp() {
        guard phase.active, phase != .ending else { return }
        guard let call else { finish(.ended); return }
        let ringing = phase == .incoming
        phase = .ending
        do {
            if ringing { try call.decline(reason: .Declined) }
            else { try call.terminate() }
        } catch { finish(.failed, error: AppLanguage.text("通话已关闭，未收到挂断确认。")) }
    }

    var connectedSeconds: Int64 {
        guard let connectedAt else { return 0 }
        return max(0, connectedAt.duration(to: .now).components.seconds)
    }

    func toggleMute() {
        guard phase == .connected, let core else { return }
        muted.toggle()
        core.micEnabled = !muted
    }

    func toggleSpeaker() {
        guard phase == .connected else { return }
        do {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(speaker ? .none : .speaker)
            speaker.toggle()
        } catch { self.error = AppLanguage.text("无法切换音频输出。") }
    }

    func reset() {
        guard !phase.active else { return }
        resetCall()
        incoming = false
        number = ""
        error = nil
        phase = .idle
    }

    private func update(_ eventCall: Call, state: Call.State) {
        if state == .IncomingReceived {
            if phase.active {
                try? eventCall.decline(reason: .Busy)
            } else {
                call = eventCall
                incoming = true
                number = eventCall.remoteAddress?.username ?? AppLanguage.text("未知分机")
                error = nil
                phase = .incoming
            }
            return
        }
        guard call === eventCall, phase.active else { return }
        switch state {
        case .OutgoingRinging, .OutgoingEarlyMedia:
            if phase == .connecting { phase = .ringing }
        case .Connected, .StreamsRunning:
            guard phase != .ending else { return }
            if connectedAt == nil { connectedAt = .now }
            phase = .connected
        case .Error:
            let message: String
            switch eventCall.reason {
            case .Busy: message = AppLanguage.text("对方正在通话。")
            case .Declined: message = AppLanguage.text("对方拒接了来电。")
            case .NotFound: message = AppLanguage.text("服务器找不到这个分机。")
            case .Forbidden, .Unauthorized: message = AppLanguage.text("SIP 服务器拒绝了通话请求。")
            case .NotAnswered, .NoResponse: message = AppLanguage.text("对方未接听或服务器未响应。")
            default: message = AppLanguage.text("通话未接通，请检查网络和分机状态。")
            }
            finish(.failed, error: message)
        case .End, .Released:
            finish(.ended)
        default: break
        }
    }

    private func finish(_ phase: Phase, error: String? = nil) {
        resetCall()
        self.phase = phase
        self.error = error
    }

    private func resetCall() {
        attempt = nil
        call = nil
        connectedAt = nil
        if audioActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioActive = false
        }
        muted = false
        speaker = false
    }
}
