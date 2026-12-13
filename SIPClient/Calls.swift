import AVFoundation
import CallKit
import CryptoKit
import OSLog
import SwiftUI
import UIKit
import linphonesw

final class SIPActivityLog: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "win.amazonberry.sipclient.activity-log")
    private static let trackedMethods: Set<String> = [
        "MESSAGE", "INVITE", "ACK", "CANCEL", "BYE", "PRACK", "UPDATE", "INFO"
    ]
    struct DayLog: Sendable {
        let day: String
        let text: String
    }

    struct Page: Sendable, Identifiable {
        let id: UInt64
        let lines: [String]

        var previousOffset: UInt64? { id == 0 ? nil : id }
    }

    private static let retentionDays = 30
    private let legacyURL: URL
    private let directory: URL
    private var lastPrunedDay: String?

    init(accountKey: String) throws {
        let root = try ShareInbox.accountDirectory(accountKey)
        legacyURL = root.appendingPathComponent("activity.log")
        directory = root.appendingPathComponent("Logs", isDirectory: true)
        Self.queue.async { try? self.pruneIfNeeded(now: .now) }
    }

    static func isRelevantSIPPacket(_ message: String) -> Bool {
        let lines = message.split(whereSeparator: \.isNewline)
        guard let index = lines.firstIndex(where: {
            let words = $0.split(separator: " ")
            return words.first == "SIP/2.0" || (words.count == 3 && words.last == "SIP/2.0")
        }) else { return false }
        let startLine = lines[index].split(separator: " ")
        if startLine.first != "SIP/2.0" {
            return startLine.first.map { trackedMethods.contains(String($0)) } ?? false
        }
        let cseq = lines[lines.index(after: index)...].first { $0.lowercased().hasPrefix("cseq:") }
        return cseq?.split(whereSeparator: \.isWhitespace).last.map { trackedMethods.contains(String($0)) } ?? false
    }

    func append(_ raw: String) {
        guard !raw.isEmpty else { return }
        let date = Date.now
        Self.queue.async {
            do {
                try self.pruneIfNeeded(now: date)
                try self.write(raw, date: date)
            } catch {
                Logger(subsystem: "win.amazonberry.sipclient", category: "SIPLog").error("Could not write SIP activity log")
            }
        }
    }

    func days() async throws -> [String] {
        try await perform {
            try self.retainedFiles(now: .now).reversed().map { $0.deletingPathExtension().lastPathComponent }
        }
    }

    func read(days: Set<String>? = nil) async throws -> [DayLog] {
        try await perform {
            try self.retainedFiles(now: .now).compactMap { file in
                let day = file.deletingPathExtension().lastPathComponent
                guard days?.contains(day) != false else { return nil }
                return DayLog(day: day, text: try String(contentsOf: file, encoding: .utf8))
            }
        }
    }

    func page(day: String, before offset: UInt64? = nil) async throws -> Page? {
        try await perform {
            guard let file = try self.retainedFiles(now: .now).first(where: {
                $0.deletingPathExtension().lastPathComponent == day
            }) else { return nil }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let fileSize = try handle.seekToEnd()
            let end = min(offset ?? fileSize, fileSize)
            guard end > 0 else { return nil }

            let pageSize: UInt64 = 32 * 1024
            let start = end > pageSize ? end - pageSize : 0
            try handle.seek(toOffset: start)
            let data = try handle.read(upToCount: Int(end - start)) ?? Data()
            guard !data.isEmpty else { return nil }
            var first = data.startIndex
            if start > 0 {
                if let newline = data.firstIndex(of: 10), newline + 1 < data.endIndex {
                    first = newline + 1
                } else {
                    // A single long line can span pages. Start on a UTF-8 scalar boundary.
                    while first < data.endIndex && data[first] & 0xc0 == 0x80 { first += 1 }
                }
            }
            let text = String(decoding: data[first...], as: UTF8.self)
                .replacingOccurrences(of: "\r\n", with: "\n")
            var lines = text.components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }
            return Page(id: start + UInt64(first - data.startIndex), lines: lines)
        }
    }

    func clear() async throws {
        try await perform {
            let manager = FileManager.default
            for url in [self.legacyURL, self.directory] where manager.fileExists(atPath: url.path) {
                try manager.removeItem(at: url)
            }
            self.lastPrunedDay = nil
        }
    }

    private func pruneIfNeeded(now: Date) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let day = Self.dayKey(now, calendar: calendar)
        guard lastPrunedDay != day else { return }
        _ = try retainedFiles(now: now)
        lastPrunedDay = day
    }

    private static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private func retainedFiles(now: Date) throws -> [URL] {
        let manager = FileManager.default
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let earliest = calendar.date(byAdding: .day, value: -(Self.retentionDays - 1), to: calendar.startOfDay(for: now)) ?? now
        let firstDay = Self.dayKey(earliest, calendar: calendar)
        let currentDay = Self.dayKey(now, calendar: calendar)
        if manager.fileExists(atPath: legacyURL.path) {
            let old = try String(contentsOf: legacyURL, encoding: .utf8)
            let format = ISO8601DateFormatter()
            let events = old.split(separator: "\n").compactMap { line -> (Date, String)? in
                guard line.first == "[", let end = line.firstIndex(of: "]"),
                      let date = format.date(from: String(line[line.index(after: line.startIndex)..<end])),
                      date >= earliest, date <= now else { return nil }
                let event = line[line.index(after: end)...]
                guard [" MESSAGE ", " RECEIPT ", " CALL ", " REGISTER "].contains(where: { event.hasPrefix($0) }) else { return nil }
                return (date, String(line))
            }
            for (date, line) in events { try write(line, date: date) }
            try manager.removeItem(at: legacyURL)
        }
        guard manager.fileExists(atPath: directory.path) else { return [] }
        var files: [URL] = []
        for file in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where file.pathExtension == "log" {
            let day = file.deletingPathExtension().lastPathComponent
            if day < firstDay || day > currentDay {
                try manager.removeItem(at: file)
            } else {
                files.append(file)
            }
        }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func write(_ raw: String, date: Date) throws {
        let manager = FileManager.default
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let url = directory.appendingPathComponent(Self.dayKey(date, calendar: calendar) + ".log")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        if !manager.fileExists(atPath: url.path) {
            try Data().write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((raw.hasSuffix("\n") ? raw : raw + "\n").utf8))
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async { continuation.resume(with: Result { try operation() }) }
        }
    }
}

struct RecentCall: Identifiable {
    let id: String
    let number: String
    let address: String?
    let startedAt: Date
    let duration: Int
    let incoming: Bool
    let status: Call.Status
    let hungUpBeforeAnswer: Bool

    enum HistoryArrow {
        case incoming, outgoing, incomingUnconnected, outgoingUnconnected
        case incomingHungUp, outgoingHungUp
    }

    var connected: Bool { status == .Success || status == .AcceptedElsewhere }
    var isMissedIncomingCall: Bool { incoming && status == .Missed }
    var direction: String { incoming ? AppLanguage.text("来电") : AppLanguage.text("去电") }

    var connectionStatusLabel: String {
        if connected { return AppLanguage.text("已接通") }
        return incoming || hungUpBeforeAnswer ? AppLanguage.text("未接通") : AppLanguage.text("未打通")
    }

    var historyArrow: HistoryArrow {
        if connected { return incoming ? .incoming : .outgoing }
        if hungUpBeforeAnswer { return incoming ? .incomingHungUp : .outgoingHungUp }
        return incoming ? .incomingUnconnected : .outgoingUnconnected
    }

    static func wasHungUp(status: Call.Status, code: Int?, reason: Reason?) -> Bool {
        switch status {
        case .DeclinedElsewhere:
            return true
        case .Declined:
            return reason == nil || reason == Reason.None || reason == .Declined
        case .Aborted:
            if reason == .NoResponse || reason == .NotAnswered { return false }
            return reason == .Declined || code == 487
        default:
            return false
        }
    }
}

@MainActor
final class VoiceCall: NSObject, ObservableObject {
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

    @Published private(set) var phase: Phase = .idle {
        didSet {
            if phase != .incoming {
                if oldValue == .incoming, let incomingRangAt {
                    incomingRingingDuration = incomingRangAt.duration(to: .now)
                }
                fallbackRingtone?.cancel()
                fallbackRingtone = nil
            }
        }
    }
    private var fallbackRingtone: Task<Void, Never>?
    @Published private(set) var endedConnectedSeconds: Int64?
    @Published private(set) var recentCalls: [RecentCall] = []
    @Published private(set) var unreadMissedCalls = 0
    @Published private(set) var isRegistered = false
    private var sharedRoomRevision: Data?
    private var reloadingSharedRooms = false
    private var pushCallID: String?
    private var dismissedPushID: String?
    private var pushedAnswer: CXAnswerCallAction?
    private var pushTimeout: Task<Void, Never>?
    private var pushAudioActive = false

    private var typingTransport: SIPClient?
    private var registrationPaused = false
    private var unregisterTask: UIBackgroundTaskIdentifier = .invalid
    private var unregisteringForSwitch = false
    private var switchUnregistration: CheckedContinuation<Void, Error>?
    @Published private(set) var incoming = false
    @Published private(set) var number = ""
    @Published private(set) var muted = false
    @Published private(set) var speaker = false
    @Published var error: String?
    var onMessage: ((String, String, UUID?, String, String, Date?, String?) -> Void)?
    var onReceipt: ((String, UUID, DeliveryState) -> Void)?
    var onTyping: ((String, Bool) -> Void)?
    var onUnansweredIncoming: ((String, Bool, Duration) -> Void)?

    private static let usesCallKit: Bool = {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }()
    private static let callKitLog = Logger(subsystem: "win.amazonberry.sipclient", category: "CallKit")
    private lazy var callController = CXCallController()
    private lazy var callProvider: CXProvider = {
        let config = CXProviderConfiguration()
        config.includesCallsInRecents = true
        config.supportedHandleTypes = [.generic]
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        let provider = CXProvider(configuration: config)
        provider.setDelegate(self, queue: .main)
        return provider
    }()
    private var systemCallID: UUID?
    private var systemStartPending = false

    private var core: Core?
    private var delegate: CoreDelegateStub?
    private var loggingService: LoggingService?
    private var loggingDelegate: LoggingServiceDelegateStub?
    private var previousLogMask: UInt?
    private(set) var activityLog: SIPActivityLog?
    private var sdkAccount: Account?
    private var configuration: SIPAccount?
    private var registration: CheckedContinuation<Void, Error>?
    private var call: Call?
    private var attempt: UUID?
    private var connectedAt: ContinuousClock.Instant?
    private var userHungUpBeforeAnswer = false
    private var incomingRangAt: ContinuousClock.Instant?
    private var incomingRingingDuration: Duration?
    private var hangUpsByCallID: [String: Bool] = [:]
    private var seenMissedCallIDs: Set<String> = []
    private var missedCallsBadgeKey: String?
    private var hasLoadedRecentCalls = false
    private var hangUpStorageKey: String? {
        configuration.map { "account-v2.callHangUps.\($0.storageKey)" }
    }
    private var audioActive = false
    private var rooms = [String: ChatRoom]()
    private var outgoing = [UUID: (ChatMessage, ChatMessageDelegateStub)]()
    private var pending = [UUID: CheckedContinuation<Int, Error>]()

    func prepareActivityLog(user: String, host: String, port: UInt16) {
        activityLog = try? SIPActivityLog(accountKey: ShareInbox.accountKey(user: user, host: host))
    }

    func discardActivityLog() async throws {
        let log = activityLog
        activityLog = nil
        try await log?.clear()
    }

    func logActivity(_ event: String) {
        activityLog?.append("[\(Date.now.formatted(.iso8601))] \(event)")
    }

    func start(account: SIPAccount) async throws {
        prepareActivityLog(user: account.user, host: account.host, port: account.port)
        let factory = Factory.Instance
        let dataDirectory = try ChatHistoryStore.prepareSDKDirectory(accountKey: account.storageKey)
        let cacheDirectory = dataDirectory.appendingPathComponent("Cache", isDirectory: true)
        let downloadDirectory = dataDirectory.appendingPathComponent("Downloads", isDirectory: true)
        for directory in [cacheDirectory, downloadDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        factory.dataDir = dataDirectory.path + "/"
        factory.configDir = dataDirectory.path + "/"
        factory.cacheDir = cacheDirectory.path + "/"
        factory.downloadDir = downloadDirectory.path + "/"
        sharedRoomRevision = ChatHistoryStore.sdkRoomRevision(accountKey: account.storageKey)
        let core = try factory.createCore(configPath: nil, factoryConfigPath: nil, systemContext: nil)
        core.setUserAgent(name: SIPUserAgent.value, version: nil)
        self.core = core
        configuration = account
        if let activityLog {
            let service = LoggingService.Instance
            let listener = LoggingServiceDelegateStub { _, _, _, message in
                if SIPActivityLog.isRelevantSIPPacket(message) { activityLog.append(message) }
            }
            previousLogMask = service.logLevelMask
            service.addDelegate(delegate: listener)
            service.logLevel = .Message
            loggingService = service
            loggingDelegate = listener
        }
        restoreMissedCallBadge(user: account.user, host: account.host, port: account.port)
        if let key = hangUpStorageKey {
            hangUpsByCallID = UserDefaults.standard.dictionary(forKey: key) as? [String: Bool] ?? [:]
        }
        core.ipv6Enabled = true
        core.callkitEnabled = Self.usesCallKit
        core.pushNotificationEnabled = false
        core.chatMessagesAggregationEnabled = false
        core.autoSendRingingEnabled = true
        core.echoCancellationEnabled = true
        core.audioAdaptiveJittcompEnabled = true
        let nat = try core.createNatPolicy()
        nat.iceEnabled = true
        core.natPolicy = nat
        if let notifications = core.imNotifPolicy {
            notifications.enableAll()
            notifications.sendImdnDelivered = false
            notifications.sendImdnDisplayed = false
            notifications.sendImdnDeliveryError = false
        }

        let delegate = CoreDelegateStub(
            onCallStateChanged: { [weak self] callbackCore, call, state, _ in
                Task { @MainActor in
                    guard let self, self.core === callbackCore else { return }
                    self.update(call, state: state)
                }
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
            onIsComposingReceived: { [weak self] callbackCore, room in
                guard let user = room.peerAddress?.username else { return }
                let composing = room.isRemoteComposing
                Task { @MainActor in
                    guard let self, self.core === callbackCore, self.isRegistered, !self.registrationPaused else { return }
                    self.onTyping?(user, composing)
                }
            },
            onAccountRegistrationStateChanged: { [weak self] callbackCore, registeredAccount, state, _ in
                let code = registeredAccount.errorInfo?.protocolCode ?? 0
                let reason = registeredAccount.errorInfo?.reason
                Task { @MainActor in
                    guard let self, self.core === callbackCore else { return }
                    if state == .Ok || state == .Failed || state == .Cleared {
                        self.logActivity("REGISTER state=\(state) code=\(code) reason=\(String(describing: reason))")
                    }
                    let registered = state == .Ok && !self.unregisteringForSwitch &&
                        (!self.registrationPaused || self.pushCallID != nil)
                    if self.isRegistered != registered { self.isRegistered = registered }
                    if state == .Cleared || state == .Failed {
                        self.endUnregisterTask()
                        if self.unregisteringForSwitch, self.sdkAccount === registeredAccount {
                            let result: Result<Void, Error>
                            if state == .Cleared { result = .success(()) }
                            else if code >= 300 { result = .failure(SIPError.response(code)) }
                            else { result = .failure(SIPError.connection) }
                            self.finishSwitchUnregistration(result)
                        }
                    }
                    if state == .Ok {
                        self.finishRegistration(.success(()))
                        self.updateRegistrationAvailability()
                    }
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
        if account.host.caseInsensitiveCompare("tt.amazonberry.win") == .orderedSame && account.port == 5060 {
            // Reuse the registrar's Digest authentication context for subsequent SIP requests.
            parameters.realm = "voip-server"
        }
        parameters.outboundProxyEnabled = true
        parameters.cpimInBasicChatRoomEnabled = true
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

    func deleteRecentCall(_ id: String) {
        guard let core, let sdkAccount,
              let entry = sdkAccount.callLogs.enumerated().first(where: {
                  recentCallID($0.element, index: $0.offset) == id
              }) else { return }
        if let callID = entry.element.callId, hangUpsByCallID.removeValue(forKey: callID) != nil {
            saveHangUpOutcomes()
        }
        core.removeCallLog(callLog: entry.element)
        refreshRecentCalls()
    }

    private func recentCallID(_ log: CallLog, index: Int) -> String {
        log.callId ?? "\(log.startDate)/\(index)"
    }

    func clearRecentCalls() {
        guard let sdkAccount else { return }
        sdkAccount.clearCallLogs()
        seenMissedCallIDs.removeAll()
        hangUpsByCallID.removeAll()
        if let key = hangUpStorageKey { UserDefaults.standard.removeObject(forKey: key) }
        refreshRecentCalls()
    }

    func restoreMissedCallBadge(user: String, host: String, port: UInt16) {
        let key = "account-v2.missedCallsBadge.\(ShareInbox.accountKey(user: user, host: host))"
        missedCallsBadgeKey = key
        let defaults = UserDefaults.standard
        seenMissedCallIDs = Set(defaults.stringArray(forKey: key + ".seen") ?? [])
        unreadMissedCalls = defaults.integer(forKey: key + ".unread")
    }

    func markMissedCallsSeen(in calls: [RecentCall]) {
        guard hasLoadedRecentCalls else { return }
        seenMissedCallIDs.formUnion(calls.lazy.filter(\.isMissedIncomingCall).map(\.id))
        updateMissedCallBadge(from: calls)
    }

    private func updateMissedCallBadge(from calls: [RecentCall]) {
        guard let key = missedCallsBadgeKey else { return }
        let missedIDs = Set(calls.lazy.filter(\.isMissedIncomingCall).map(\.id))
        seenMissedCallIDs.formIntersection(missedIDs)
        let unread = missedIDs.subtracting(seenMissedCallIDs).count
        if unreadMissedCalls != unread { unreadMissedCalls = unread }
        let defaults = UserDefaults.standard
        defaults.set(seenMissedCallIDs.sorted(), forKey: key + ".seen")
        defaults.set(unread, forKey: key + ".unread")
    }

    func deleteConversation(_ recipient: String) {
        guard let sdkAccount else { return }
        for room in sdkAccount.chatRooms where room.peerAddress?.username == recipient {
            room.deleteHistory()
        }
        rooms.removeValue(forKey: recipient)
    }

    func clearChatHistory() {
        guard let sdkAccount, pending.isEmpty else { return }
        for id in Array(outgoing.keys) { removeMessageListener(id) }
        for room in sdkAccount.chatRooms { room.deleteHistory() }
        rooms.removeAll()
    }

    private func refreshRecentCalls() {
        guard let sdkAccount else { return }
        let previousOutcomes = hangUpsByCallID
        let activeCallID = call?.callLog?.callId
        hasLoadedRecentCalls = true
        recentCalls = sdkAccount.callLogs.enumerated().map { index, log in
            let address = log.remoteAddress
            let number = address?.username ?? address?.asStringUriOnly() ?? AppLanguage.text("未知分机")
            let timestamp = log.startDate
            let incoming = log.dir == .Incoming
            let error = log.errorInfo
            let detectedHangUp = RecentCall.wasHungUp(status: log.status, code: error?.protocolCode, reason: error?.reason)
            let id = log.callId
            let hungUp = id.flatMap { hangUpsByCallID[$0] } ?? detectedHangUp
            if let id, id != activeCallID, hangUpsByCallID[id] == nil {
                // A later refresh may no longer include the original SIP error information.
                hangUpsByCallID[id] = hungUp
            }
            return RecentCall(id: recentCallID(log, index: index),
                              number: number, address: address?.asStringUriOnly(),
                              startedAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
                              duration: max(0, log.duration), incoming: incoming,
                              status: log.status, hungUpBeforeAnswer: hungUp)
        }.sorted { $0.startedAt > $1.startedAt }
        updateMissedCallBadge(from: recentCalls)
        if hangUpsByCallID != previousOutcomes { saveHangUpOutcomes() }
    }

    private func saveHangUpOutcomes() {
        if let key = hangUpStorageKey {
            UserDefaults.standard.set(hangUpsByCallID, forKey: key)
        }
    }

    private func recordHangUpOutcome(for eventCall: Call) {
        guard let log = eventCall.callLog, let id = log.callId else { return }
        if userHungUpBeforeAnswer {
            hangUpsByCallID[id] = true
        } else if hangUpsByCallID[id] == nil {
            hangUpsByCallID[id] = RecentCall.wasHungUp(
                status: log.status, code: log.errorInfo?.protocolCode, reason: eventCall.reason
            )
        } else {
            return
        }
        saveHangUpOutcomes()
        refreshRecentCalls()
    }

    private func finishRegistration(_ result: Result<Void, Error>) {
        let continuation = registration
        registration = nil
        if case .success = result { refreshRecentCalls() }
        continuation?.resume(with: result)
    }

    func setRegistrationPaused(_ paused: Bool) {
        registrationPaused = paused
        if paused { closeTypingTransport() }
        refreshSharedRoomsAndRegistration()
    }

    func refreshSharedRoomsAndRegistration() {
        guard !unregisteringForSwitch else { return }
        if !registrationPaused, !phase.active, let account = configuration,
           sharedRoomRevision != ChatHistoryStore.sdkRoomRevision(accountKey: account.storageKey), !reloadingSharedRooms {
            reloadingSharedRooms = true
            let previousRevision = sharedRoomRevision
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.reloadingSharedRooms = false }
                guard !self.registrationPaused, self.configuration?.identity == account.identity else { return }
                self.stop()
                do {
                    try await self.start(account: account)
                } catch {
                    guard self.configuration?.identity == account.identity else { return }
                    self.stop()
                    self.configuration = account
                    self.sharedRoomRevision = previousRevision
                    self.logActivity("REGISTER state=Failed code=0 reason=SharedRoomReload")
                }
            }
            return
        }
        if !reloadingSharedRooms { updateRegistrationAvailability() }
    }

    private func updateRegistrationAvailability() {
        let pause = unregisteringForSwitch || (registrationPaused && pushCallID == nil)
        guard registration == nil, let sdkAccount, let params = sdkAccount.params,
              params.registerEnabled == pause, let updated = params.clone() else { return }
        if pause {
            endUnregisterTask()
            unregisterTask = UIApplication.shared.beginBackgroundTask(withName: "SIP unregister") { [weak self] in
                Task { @MainActor in self?.endUnregisterTask() }
            }
            isRegistered = false
        } else {
            endUnregisterTask()
        }
        updated.registerEnabled = !pause
        sdkAccount.params = updated
    }

    func unregisterForAccountSwitch() async throws {
        guard let sdkAccount, sdkAccount.state != .Cleared else { return }
        unregisteringForSwitch = true
        closeTypingTransport()
        let timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(10)) }
            catch { return }
            self?.finishSwitchUnregistration(.failure(SIPError.timeout))
        }
        defer { timeout.cancel() }
        do {
            try await withCheckedThrowingContinuation { continuation in
                switchUnregistration = continuation
                updateRegistrationAvailability()
            }
        } catch {
            unregisteringForSwitch = false
            updateRegistrationAvailability()
            throw error
        }
    }

    private func finishSwitchUnregistration(_ result: Result<Void, Error>) {
        let continuation = switchUnregistration
        switchUnregistration = nil
        continuation?.resume(with: result)
    }

    private func endUnregisterTask() {
        guard unregisterTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(unregisterTask)
        unregisterTask = .invalid
    }

    func stop() {
        finishSwitchUnregistration(.failure(SIPError.connection))
        unregisteringForSwitch = false
        closeTypingTransport()
        resetVoIPPush()
        endUnregisterTask()
        finishRegistration(.failure(SIPError.connection))
        for continuation in pending.values { continuation.resume(throwing: SIPError.connection) }
        pending.removeAll()
        for (message, listener) in outgoing.values { message.removeDelegate(delegate: listener) }
        outgoing.removeAll()
        rooms.removeAll()
        if let delegate { core?.removeDelegate(delegate: delegate) }
        delegate = nil
        if let call { try? call.terminate() }
        endSystemCall(reason: .failed)
        phase = .idle
        reset()
        core?.stop()
        if let loggingService, let loggingDelegate {
            loggingService.removeDelegate(delegate: loggingDelegate)
            if let previousLogMask { loggingService.logLevelMask = previousLogMask }
        }
        loggingService = nil
        loggingDelegate = nil
        previousLogMask = nil
        core = nil
        sdkAccount = nil
        isRegistered = false
        configuration = nil
        hangUpsByCallID.removeAll()
        hasLoadedRecentCalls = false
        recentCalls = []
    }

    func message(to user: String, body: String, contentType: String = "text/plain",
                 messageID: UUID? = nil, referenceID: String? = nil,
                 onProtocolID: ((String) -> Void)? = nil) async throws -> Int {
        guard let core, let configuration, let sdkAccount else { throw SIPError.connection }
        let room = try chatRoom(for: user, core: core, configuration: configuration)
        let textCPIM = contentType == CPIMMessage.type ? CPIMMessage(body) : nil
        let nativeCPIM = textCPIM?.contentType == "text/plain" && textCPIM?.replyReference == nil
        let limit = contentType == CPIMMessage.type && !nativeCPIM ? 4096 : 1000
        guard (nativeCPIM ? textCPIM?.body.utf8.count ?? 0 : body.utf8.count) <= limit else {
            throw SIPError.tooLong
        }
        let id = messageID ?? UUID()
        if let params = sdkAccount.params?.clone(), params.cpimInBasicChatRoomEnabled != nativeCPIM {
            params.cpimInBasicChatRoomEnabled = nativeCPIM
            sdkAccount.params = params
        }
        let chat: ChatMessage
        if let referenceID {
            guard let original = room.findMessage(messageId: referenceID) ??
                outgoing.values.first(where: { $0.0.messageId == referenceID })?.0 else {
                throw SIPError.originalMessageUnavailable
            }
            chat = try room.createReplyMessage(message: original)
        } else {
            chat = try room.createEmptyMessage()
        }
        let content = try Factory.Instance.createContent()
        if contentType == CPIMMessage.notificationType {
            content.type = "message"
            content.subtype = "imdn+xml"
            content.disposition = "notification"
        } else if contentType == CPIMMessage.type && !nativeCPIM {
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
            let listener = ChatMessageDelegateStub(onMsgStateChanged: { [weak self] message, state in
                Task { @MainActor in
                    if state == .Delivered || state == .DeliveredToUser || state == .Displayed {
                        let transportID = message.messageId
                        if !transportID.isEmpty { onProtocolID?(transportID) }
                    }
                    self?.messageChanged(id, to: user, state: state, trackReceipts: tracked)
                }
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

    func observeReceipt(id: UUID, protocolID: String, to user: String) -> DeliveryState? {
        let message: ChatMessage
        if let tracked = outgoing[id]?.0 {
            message = tracked
        } else {
            guard let core, let configuration,
                  let room = try? chatRoom(for: user, core: core, configuration: configuration),
                  let stored = room.findMessage(messageId: protocolID), stored.isOutgoing else { return nil }
            message = stored
            if message.state != .Displayed {
                let listener = ChatMessageDelegateStub(onMsgStateChanged: { [weak self] message, state in
                    Task { @MainActor in
                        guard let self, self.outgoing[id]?.0 === message else { return }
                        self.messageChanged(id, to: user, state: state, trackReceipts: true)
                    }
                })
                outgoing[id] = (message, listener)
                message.addDelegate(delegate: listener)
            }
        }
        switch message.state {
        case .Displayed: return .read
        case .DeliveredToUser: return .received
        default: return nil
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
        if let (message, listener) = outgoing.removeValue(forKey: id) {
            message.removeDelegate(delegate: listener)
        }
    }

    private static let sipMessageDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    private func receive(room: ChatRoom, message: ChatMessage) {
        guard let sender = message.fromAddress?.username, SIPAccount.validUser(sender) else { return }
        rooms[sender] = room
        let id = UUID(uuidString: message.getCustomHeader(headerName: "X-SIPClient-Message-ID"))
        let sipDate = Self.sipMessageDateFormatter.date(from: message.getCustomHeader(headerName: "Date"))
        let sdkDate = message.time > 0 ? Date(timeIntervalSince1970: TimeInterval(message.time)) : nil
        let sentAt = sipDate ?? sdkDate
        if let content = message.contents.first, content.type == "message",
           content.subtype == "imdn+xml", let text = content.utf8Text {
            onMessage?(sender, text, id, CPIMMessage.notificationType, message.messageId, sentAt, nil)
        } else if let text = message.utf8Text {
            onMessage?(sender, text, id, "text/plain", message.messageId, sentAt, message.replyMessageId)
        } else if let content = message.contents.first, let text = content.utf8Text {
            onMessage?(sender, text, id, "\(content.type)/\(content.subtype)", message.messageId, sentAt, message.replyMessageId)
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
        guard isRegistered, !registrationPaused, let configuration, SIPAccount.validUser(user) else { return }
        if let typingTransport {
            Task { await typingTransport.compose(to: user) }
            return
        }

        let transport = SIPClient(account: configuration)
        typingTransport = transport
        Task {
            do {
                _ = try await transport.start(registering: false)
                guard typingTransport === transport, isRegistered, !registrationPaused else { return }
                await transport.compose(to: user)
            } catch {
                if typingTransport === transport { closeTypingTransport() }
            }
        }
    }

    private func closeTypingTransport() {
        typingTransport?.close()
        typingTransport = nil
    }

    func markRead(_ sender: String) { rooms[sender]?.markAsRead() }

    static func canDial(_ number: String) -> Bool {
        SIPAccount.validUser(number) ||
        (!number.isEmpty && number.utf8.count <= 32 &&
         number.utf8.allSatisfy { (48...57).contains($0) || $0 == 42 || $0 == 35 })
    }

    func shouldPresentIncomingCall(for phase: Phase) -> Bool {
        incoming && phase == (systemCallID == nil ? .incoming : .connecting)
    }

    func dial(_ number: String) async {
        guard configuration != nil, phase == .idle, systemCallID == nil, Self.canDial(number) else { return }
        guard Self.usesCallKit else {
            await dialSIP(number)
            return
        }
        _ = callProvider
        core?.callkitEnabled = true
        let configuration = callProvider.configuration
        configuration.ringtoneSound = NotificationPreferences.rings
            ? NotificationPreferences.ringtone.filename : "AlertSilent.wav"
        callProvider.configuration = configuration
        let id = UUID()
        systemCallID = id
        systemStartPending = true
        do {
            let action = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: number))
            try await callController.request(CXTransaction(action: action))
        } catch {
            guard systemCallID == id, systemStartPending, phase == .idle else { return }
            logCallKitError(error, operation: "start")
            systemCallID = nil
            systemStartPending = false
            await dialSIP(number)
        }
    }

    private func dialSIP(_ number: String) async {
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
        guard phase == .incoming else { return }
        if let id = systemCallID {
            await requestSystemAction(CXAnswerCallAction(call: id))
        } else {
            await answerSIP()
        }
    }

    private func answerSIP() async {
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
        core.callkitEnabled = systemCallID != nil
        if !core.callkitEnabled {
            try session.setActive(true)
            audioActive = true
        }
        core.micEnabled = true
    }

    func hangUp() {
        if let id = systemCallID {
            Task { await requestSystemAction(CXEndCallAction(call: id)) }
        } else {
            hangUpSIP(userInitiated: true)
        }
    }

    private func hangUpSIP(userInitiated: Bool = false) {
        guard phase.active, phase != .ending else { return }
        guard let call else { finish(.ended); return }
        let ringing = phase == .incoming
        phase = .ending
        userHungUpBeforeAnswer = userInitiated && connectedAt == nil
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
        guard phase == .connected else { return }
        if let id = systemCallID {
            let action = CXSetMutedCallAction(call: id, muted: !muted)
            Task { await requestSystemAction(action) }
        } else {
            setMuted(!muted)
        }
    }

    private func setMuted(_ value: Bool) {
        muted = value
        core?.micEnabled = !value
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
        endedConnectedSeconds = nil
        incoming = false
        number = ""
        error = nil
        if phase != .idle { phase = .idle }
    }

    private func update(_ eventCall: Call, state: Call.State) {
        switch state {
        case .IncomingReceived, .OutgoingInit, .OutgoingRinging, .Connected, .Error, .End:
            let callID = eventCall.callLog?.callId ?? "unknown"
            let from = eventCall.callLog?.fromAddress?.asStringUriOnly() ?? "unknown"
            let to = eventCall.callLog?.toAddress?.asStringUriOnly() ?? "unknown"
            logActivity("CALL state=\(state) id=\(callID) from=\(from) to=\(to) reason=\(eventCall.reason)")
        default:
            break
        }
        if state == .IncomingReceived {
            let wakeID = eventCall.remoteParams?.getCustomHeader(headerName: "X-VoIP-Push-ID")
            if let wakeID, !wakeID.isEmpty, wakeID == dismissedPushID {
                try? eventCall.decline(reason: .Declined)
            } else if let wakeID, !wakeID.isEmpty, wakeID == pushCallID, call == nil {
                call = eventCall
                if pushAudioActive { core?.activateAudioSession(activated: true) }
                pushTimeout?.cancel()
                pushTimeout = nil
                if let answer = pushedAnswer {
                    pushedAnswer = nil
                    provider(callProvider, perform: answer)
                }
            } else if phase.active || systemCallID != nil {
                try? eventCall.decline(reason: .Busy)
            } else {
                call = eventCall
                endedConnectedSeconds = nil
                incoming = true
                incomingRangAt = .now
                number = eventCall.remoteAddress?.username ?? AppLanguage.text("未知分机")
                error = nil
                if Self.usesCallKit { reportIncomingCall(eventCall) }
                phase = .incoming
                if !Self.usesCallKit { startFallbackRingtone() }
            }
            return
        }
        guard call === eventCall, phase.active else { return }
        switch state {
        case .OutgoingRinging, .OutgoingEarlyMedia:
            if phase == .connecting { phase = .ringing }
        case .Connected, .StreamsRunning:
            guard phase != .ending else { return }
            if connectedAt == nil {
                connectedAt = .now
                if !incoming, !systemStartPending, let id = systemCallID {
                    callProvider.reportOutgoingCall(with: id, connectedAt: Date())
                }
            }
            phase = .connected
        case .Error:
            recordHangUpOutcome(for: eventCall)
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
            recordHangUpOutcome(for: eventCall)
            if !incoming && connectedAt == nil && phase != .ending {
                finish(.failed, systemReason: .unanswered)
            } else {
                finish(.ended)
            }
        default: break
        }
    }

    private func finish(_ phase: Phase, error: String? = nil, systemReason: CXCallEndedReason? = nil) {
        let unanswered = incoming && connectedAt == nil
        let replyRecipient = unanswered && call != nil ? call?.remoteAddress?.username : nil
        let userDeclined = userHungUpBeforeAnswer
        let ringingDuration = incomingRingingDuration ?? incomingRangAt.map { $0.duration(to: .now) }
        let dismissUnansweredIncoming = unanswered && (self.phase == .incoming || phase == .ended)
        let defaultReason: CXCallEndedReason = phase == .failed ? .failed : unanswered ? .unanswered : .remoteEnded
        endSystemCall(reason: systemReason ?? defaultReason)
        if pushCallID != nil {
            resetVoIPPush()
            updateRegistrationAvailability()
        }
        endedConnectedSeconds = connectedAt == nil ? nil : connectedSeconds
        resetCall()
        if dismissUnansweredIncoming {
            incoming = false
            number = ""
            self.error = nil
            self.phase = .idle
        } else {
            self.error = error
            self.phase = phase
        }
        if let replyRecipient, let ringingDuration, SIPAccount.validUser(replyRecipient),
           replyRecipient != configuration?.user {
            onUnansweredIncoming?(replyRecipient, userDeclined, ringingDuration)
        }
    }

    private func resetCall() {
        attempt = nil
        call = nil
        connectedAt = nil
        userHungUpBeforeAnswer = false
        incomingRangAt = nil
        incomingRingingDuration = nil
        if audioActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioActive = false
        }
        muted = false
        speaker = false
    }
}


@MainActor
extension VoiceCall: @preconcurrency CXProviderDelegate {
    private func requestSystemAction(_ action: CXCallAction) async {
        do {
            try await callController.request(CXTransaction(action: action))
        } catch {
            guard systemCallID == action.callUUID else { return }
            logCallKitError(error, operation: "action")
            switch action {
            case is CXEndCallAction:
                endSystemCall(reason: .failed)
                hangUpSIP(userInitiated: true)
            case is CXAnswerCallAction where phase == .incoming:
                endSystemCall(reason: .failed)
                await answerSIP()
            case let mute as CXSetMutedCallAction:
                setMuted(mute.isMuted)
            default:
                break
            }
        }
    }

    private func startFallbackRingtone() {
        guard fallbackRingtone == nil else { return }
        fallbackRingtone = Task { @MainActor [weak self] in
            while !Task.isCancelled, self?.phase == .incoming {
                if NotificationPreferences.rings { NotificationPreferences.play(NotificationPreferences.ringtone) }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func reportVoIPPush(id: String?, caller: String, expiry: TimeInterval,
                        completion: @escaping () -> Void) -> Bool {
        if let id, id == pushCallID || id == call?.remoteParams?.getCustomHeader(headerName: "X-VoIP-Push-ID") {
            completion()
            return false
        }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: caller.isEmpty ? "Unknown" : caller)
        update.supportsHolding = false
        let uuid = UUID()
        let seconds = expiry - Date.now.timeIntervalSince1970
        guard let id, id.count == 24, id.allSatisfy(\.isHexDigit),
              (0...30).contains(seconds), !phase.active, systemCallID == nil else {
            callProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
                Task { @MainActor in
                    if error == nil { self?.callProvider.reportCall(with: uuid, endedAt: .now, reason: .unanswered) }
                    completion()
                }
            }
            return false
        }
        pushCallID = id
        systemCallID = uuid
        incoming = true
        number = caller
        incomingRangAt = .now
        endedConnectedSeconds = nil
        error = nil
        phase = .incoming
        callProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            Task { @MainActor in
                if let self, error != nil, self.systemCallID == uuid {
                    self.finish(.failed)
                }
                completion()
            }
        }
        updateRegistrationAvailability()
        pushTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.pushCallID == id, self.call == nil else { return }
            self.finish(.ended)
        }
        return true
    }

    private func resetVoIPPush() {
        if let pushCallID { dismissedPushID = pushCallID }
        pushCallID = nil
        pushTimeout?.cancel()
        pushTimeout = nil
        pushedAnswer?.fail()
        pushedAnswer = nil
        pushAudioActive = false
    }

    private func reportIncomingCall(_ sipCall: Call) {
        core?.callkitEnabled = true
        let id = UUID()
        systemCallID = id
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: number)
        update.localizedCallerName = sipCall.remoteAddress?.displayName
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        callProvider.reportNewIncomingCall(with: id, update: update) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in
                guard let self, self.systemCallID == id else { return }
                self.logCallKitError(error, operation: "incoming")
                self.systemCallID = nil
                let failure = error as NSError
                let code = CXErrorCodeIncomingCallError.Code(rawValue: failure.code)
                if failure.domain != CXErrorDomainIncomingCall || code == .unknown || code == .unentitled {
                    // Keep ringing in the app when the system presentation is unavailable.
                    if self.phase == .incoming {
                        self.phase = .incoming
                        self.startFallbackRingtone()
                    }
                } else {
                    self.hangUpSIP()
                }
            }
        }
    }

    private func logCallKitError(_ error: Error, operation: String) {
        let failure = error as NSError
        Self.callKitLog.error("\(operation, privacy: .public): \(failure.domain, privacy: .public) \(failure.code)")
    }

    private func endSystemCall(reason: CXCallEndedReason) {
        guard let id = systemCallID else { return }
        systemCallID = nil
        if !systemStartPending {
            callProvider.reportCall(with: id, endedAt: Date(), reason: reason)
        }
        systemStartPending = false
    }

    func providerDidReset(_ provider: CXProvider) {
        systemCallID = nil
        systemStartPending = false
        resetVoIPPush()
        updateRegistrationAvailability()
        core?.activateAudioSession(activated: false)
        hangUpSIP()
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard systemCallID == action.callUUID, systemStartPending, phase == .idle else {
            action.fail()
            return
        }
        Task {
            guard systemCallID == action.callUUID else { action.fail(); return }
            await dialSIP(action.handle.value)
            guard systemCallID == action.callUUID, call != nil else {
                action.fail()
                return
            }
            systemStartPending = false
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
            if connectedAt != nil {
                provider.reportOutgoingCall(with: action.callUUID, connectedAt: Date())
            }
            action.fulfill()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard systemCallID == action.callUUID, phase == .incoming else {
            action.fail()
            return
        }
        if pushCallID != nil, call == nil {
            pushedAnswer = action
            return
        }
        Task {
            guard systemCallID == action.callUUID, phase == .incoming else { action.fail(); return }
            await answerSIP()
            guard systemCallID == action.callUUID, call != nil else {
                action.fail()
                return
            }
            action.fulfill()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard systemCallID == action.callUUID else {
            action.fail()
            return
        }
        systemCallID = nil
        systemStartPending = false
        hangUpSIP(userInitiated: true)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard systemCallID == action.callUUID, phase.active else {
            action.fail()
            return
        }
        setMuted(action.isMuted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        guard systemCallID != nil else { return }
        pushAudioActive = pushCallID != nil
        guard let core, core.callkitEnabled else { return }
        core.activateAudioSession(activated: true)
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        pushAudioActive = false
        guard let core, core.callkitEnabled else { return }
        core.activateAudioSession(activated: false)
    }
}
