import AVFoundation
import AVKit
import ImageIO
import Intents
import Photos
import PhotosUI
import PushKit
import QuickLook
import QuickLookThumbnailing
import Security
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import UserNotifications

@main
struct ExtensionApp: App {
    @UIApplicationDelegateAdaptor(MessagePushDelegate.self) private var messagePush
    @StateObject private var model = PhoneModel.shared
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    @State private var launching = true
    @State private var tab = Page.messages
    @State private var unreadMissedCalls = 0
    @State private var importedPhotos: [URL] = []
    @State private var showingImportedPhotos = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            let unreadMessages = model.unreadMessageCount
            let badge = IconBadgeUpdate(
                count: model.signedIn ? unreadMessages + unreadMissedCalls : 0,
                isActive: scenePhase == .active
            )
            Group {
                if launching {
                    StartupView()
                } else if let saved = model.rememberedLogin, !LegalConsent.accepted(saved.historyKey) {
                    ConsentPrompt(model: model, language: $language, saved: saved)
                        .id(saved.historyKey)
                } else if model.signedIn {
                    Dashboard(model: model, tab: $tab, language: $language, unreadMissedCalls: unreadMissedCalls)
                        .id(DashboardIdentity(language: language, accountKey: model.storageAccountKey))
                } else {
                    Login(model: model, language: $language)
                }
            }
            .environment(\.locale, language.locale)
            .onChange(of: scenePhase, initial: true) { _, phase in
                model.voice.acceptingInvites = phase == .active
                if phase == .background {
                    model.setRegistrationPaused(true)
                } else if phase == .active {
                    model.setRegistrationPaused(false)
                }
            }
            .task(id: scenePhase) {
                if scenePhase == .active {
                    model.publishPhotoShareSession()
                    await model.restoreLogin()
                    launching = false
                    await model.registerMessageNotifications()
                    model.reloadSharedHistory()
                    model.clearReadNotifications()
                    model.importSharedSends()
                    showSharedPhotos()
                    await model.processSharedPhotoQueue()
                } else {
                    model.publishPhotoShareSession()
                }
            }
            .onContinueUserActivity("INStartCallIntent", perform: model.continueSystemCall)
            .onContinueUserActivity("INStartAudioCallIntent", perform: model.continueSystemCall)
            .onReceive(messagePush.$token) { token in
                model.messagePushToken = token
                if token != nil { Task { await model.publishMessageDevice() } }
            }
            .onReceive(messagePush.$destination.compactMap { $0 }) { destination in
                model.messagePushDestination = destination
            }
            .onChange(of: model.account?.identity) { _, _ in
                importedPhotos = []
                showingImportedPhotos = false
                model.publishPhotoShareSession()
                showSharedPhotos()
                if scenePhase == .active { Task { await model.processSharedPhotoQueue() } }
            }
            .sheet(isPresented: $showingImportedPhotos) {
                ChatPhotoForwardSheet(model: model, files: importedPhotos, title: "图片", sentFile: { photo in
                    try? ShareInbox.remove(photo)
                }) { showingImportedPhotos = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                model.voice.audioInterruption(type)
            }
            .onReceive(model.voice.$unreadMissedCalls) { unreadMissedCalls = $0 }
            .task(id: launching ? nil : badge) {
                if !launching { await badge.apply { model.voice.logActivity($0) } }
            }
            .onChange(of: badge.count) { _, count in
                if badge.isActive {
                    Task { await model.publishMessageDevice(force: count == 0) }
                }
            }
            .onChange(of: unreadMessages) { previous, count in
                if count < previous { model.clearReadNotifications() }
            }
            .onChange(of: model.signedIn) { _, signedIn in
                if !signedIn { tab = .messages }
            }
        }
    }

    private func showSharedPhotos() {
        guard scenePhase == .active, model.account != nil, !showingImportedPhotos,
              let key = model.account?.storageKey, let photos = try? ShareInbox.pending(accountKey: key), !photos.isEmpty else { return }
        importedPhotos = photos
        showingImportedPhotos = true
    }
}

private struct DashboardIdentity: Hashable {
    let language: AppLanguage
    let accountKey: String?
}

private struct StartupView: View {
    var body: some View {
        ZStack {
            Color("LaunchBackground")
            Image("LaunchGlyph")
                .resizable()
                .scaledToFit()
                .frame(width: 256.0 / 3, height: 256.0 / 3)
                .accessibilityHidden(true)
            ProgressView()
                .tint(.white)
                .accessibilityLabel(AppLanguage.text("正在登录…"))
                .offset(y: 68)
        }
        .ignoresSafeArea()
    }
}

private struct MessagePushDestination: Equatable {
    let id = UUID()
    let recipient: String
    let sender: String
}

@MainActor
private final class MessagePushDelegate: NSObject, UIApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    @Published private(set) var token: String?
    @Published private(set) var destination: MessagePushDestination?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        PhoneModel.shared.startVoIP()
        Task {
            await EdgeRouting.shared.start { event in
                Task { @MainActor in PhoneModel.shared.voice.logActivity(event) }
            }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        token = deviceToken.map { String(format: "%02x", $0) }.joined()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // Foreground message delivery already handles in-app sound and vibration.
        notification.request.trigger is UNPushNotificationTrigger ? [] : [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              response.notification.request.trigger is UNPushNotificationTrigger,
              let sender = response.notification.request.content.userInfo["sender"] as? String,
              let recipient = response.notification.request.content.userInfo["recipient"] as? String,
              SIPAccount.validUser(sender), SIPAccount.validUser(recipient) else { return }
        destination = MessagePushDestination(recipient: recipient, sender: sender)
    }
}

private struct IconBadgeUpdate: Equatable {
    let count: Int
    let isActive: Bool

    @MainActor func apply(log: (String) -> Void) async {
        let center = UNUserNotificationCenter.current()
        if count > 0 && isActive, await center.notificationSettings().authorizationStatus == .notDetermined {
            guard !Task.isCancelled else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        guard !Task.isCancelled else { return }
        for attempt in 1...3 {
            do {
                try await center.setBadgeCount(count)
                log("BADGE local count=\(count) active=\(isActive)")
                return
            } catch {
                log("BADGE local failed count=\(count) attempt=\(attempt) code=\((error as NSError).code)")
                guard attempt < 3, !Task.isCancelled else { return }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }
}

@MainActor
final class PhoneModel: NSObject, ObservableObject {
    static let shared = PhoneModel()
    private var registry: PKPushRegistry?
    private var voipToken: String?
    private var voipSync: Task<Void, Never>?
    private var voipRetry: Task<Void, Never>?
    @Published private(set) var account: SIPAccount?
    @Published fileprivate private(set) var rememberedLogin = RememberedSIPLogin.load()
    @Published private(set) var restoreError: String?
    @Published private var sendingMessageIDs: Set<UUID> = []
    @Published private var processingSharedPhotos = false
    var sending: Bool { !sendingMessageIDs.isEmpty || processingSharedPhotos }
    @Published private(set) var connecting = false
    @Published private(set) var history: [OutgoingMessage] = []
    @Published private(set) var preparingIncomingPhotos: Set<UUID> = []
    @Published private(set) var failedIncomingPhotos: Set<UUID> = []
    @Published private(set) var attachmentCacheRevision = 0

    var unreadMessageCount: Int { history.reduce(0) { $0 + ($1.isUnread ? 1 : 0) } }

    var unreadByConversation: [String: Int] {
        history.reduce(into: [:]) { counts, message in
            if message.isUnread { counts[message.recipient, default: 0] += 1 }
        }
    }
    @Published var error: String?
    fileprivate var messagePushToken: String?
    @Published fileprivate var messagePushDestination: MessagePushDestination?
    private var publishedMessageDevice: (account: String, token: String, muted: String, sound: String, badge: Int, date: Date)?
    private var updatingMessageDevice = false
    private var retryMessageDevice = false
    private var badgeRetry: Task<Void, Never>?
    private var attemptedMessageNotificationAuthorization = false
    private var lastMessageNotificationSettings: String?
    private var loggingOut = false

    private(set) var accountSession = AccountSession()
    private var photoShareSession = ShareInbox.attachmentSession()
    private var switchPushCleanup: Task<Void, Never>?

    var attachmentService: AttachmentService? {
        guard let account, AccountSession.supports(account) else { return nil }
        return AttachmentService(account: account, session: accountSession)
    }

    func attachmentService(for attachment: ChatAttachment) -> AttachmentService? {
        if attachment.isLocalOnly || attachment.localStorageID != nil {
            return storageAccount.map { AttachmentService(account: $0, session: accountSession) }
        }
        return attachmentService
    }
    let voice = VoiceCall()
    private var receiptTask: Task<Void, Never>?
    private var visibleConversation: String?
    @Published private(set) var typingPeer: String?
    private var typingExpiry: Task<Void, Never>?
    private var typingIdle: Task<Void, Never>?
    private var composingFor: String?
    private var lastTypingSent: ContinuousClock.Instant?
    private var mqtt: MQTTChat?
    private var mqttTask: Task<Void, Never>?
    private var mqttGeneration = UUID()
    private var messagesPaused = false

    var signedIn: Bool { account != nil || rememberedLogin != nil }

    override init() {
        super.init()
        voice.onCallRecorded = { [weak self] recent, record in
            self?.saveCallRecord(recent, record: record)
        }
        voice.onCallEnded = { [weak self] in
            guard let self else { return }
            // Allow a pending decline or hangup to reach the peer after reconnecting.
            while self.voice.needsEndDelivery {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
            }
            if self.messagesPaused, !self.voice.needsCallTransport, self.mqttTask != nil {
                self.stopMQTT()
            }
        }
        if let rememberedLogin {
            history = loadHistory(key: rememberedLogin.historyKey)
            loadContacts(for: rememberedLogin.historyKey)
            voice.prepareActivityLog(user: rememberedLogin.user, host: rememberedLogin.host, port: rememberedLogin.port)
            voice.restoreMissedCallBadge(user: rememberedLogin.user, host: rememberedLogin.host, port: rememberedLogin.port)
        }
    }

    private func historyKey(_ account: SIPAccount) -> String { account.storageKey }

    private var persistedHistoryKey: String?
    private var persistedHistory: [UUID: OutgoingMessage] = [:]

    @Published private(set) var contactsData = Data() {
        didSet {
            // Keep PushKit reporting synchronous without decoding contacts or avatars on arrival.
            voice.callNames = SIPContact.byRecipient(contactsData, account: storageAccount).compactMapValues {
                let name = $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? nil : name
            }
        }
    }

    private var storageAccount: SIPAccount? {
        account ?? rememberedLogin.map { SIPAccount(host: $0.host, port: $0.port, user: $0.user, password: "") }
    }

    var storageAccountKey: String? { storageAccount?.storageKey }

    private func loadContacts(for key: String) {
        do { contactsData = try SIPContact.loadOrInitialize(accountKey: key) }
        catch { contactsData = Data(); self.error = error.localizedDescription }
    }

    func saveContacts(_ data: Data) -> Bool {
        guard let key = storageAccountKey, !loggingOut else { return false }
        do {
            try SIPContact.store(data, accountKey: key)
            contactsData = data
            publishPhotoShareSession()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func loadHistory(key: String) -> [OutgoingMessage] {
        do {
            let store = try ChatHistoryStore.shared(accountKey: key)
            var stored = try store.load(account: key, migrating: [])
            var changed: [OutgoingMessage] = []
            for index in stored.indices {
                if stored[index].callLog != nil, stored[index].status == 0 {
                    // Retire unsent call logs from previous releases without publishing them.
                    stored[index].status = 200
                    changed.append(stored[index])
                } else if !sendingMessageIDs.contains(stored[index].id), stored[index].status == OutgoingMessage.sendingLocally {
                    stored[index].status = OutgoingMessage.sendFailed
                    changed.append(stored[index])
                } else if stored[index].mqtt == true, stored[index].callLog == nil,
                          stored[index].incoming == true, let id = stored[index].remoteID,
                          stored[index].text.hasPrefix("{"),
                          let payload = try? JSONDecoder().decode(MQTTMessage.self, from: Data(stored[index].text.utf8)),
                          let record = payload.callRecord(messageID: id) {
                    stored[index].callLog = record
                    stored[index].delivery = nil
                    stored[index].dispositions = nil
                    changed.append(stored[index])
                }
            }
            if !changed.isEmpty { try store.save(account: key, changed: changed, deleted: []) }
            persistedHistoryKey = key
            persistedHistory = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return stored
        } catch {
            self.error = error.localizedDescription
            return persistedHistoryKey == key ? history : []
        }
    }

    func registerMessageNotifications() async {
        #if !targetEnvironment(simulator)
        guard let account, AccountSession.supports(account), !loggingOut else { return }
        let center = UNUserNotificationCenter.current()
        var settings = await center.notificationSettings()
        if NotificationPreferences.needsNotificationAuthorization(settings),
           !attemptedMessageNotificationAuthorization {
            attemptedMessageNotificationAuthorization = true
            _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
            settings = await center.notificationSettings()
        }
        guard self.account?.identity == account.identity, !loggingOut else { return }
        let state = "PUSH permissions alert=\(NotificationPreferences.settingName(settings.alertSetting)) sound=\(NotificationPreferences.settingName(settings.soundSetting)) lockScreen=\(NotificationPreferences.settingName(settings.lockScreenSetting))"
        if state != lastMessageNotificationSettings {
            lastMessageNotificationSettings = state
            voice.logActivity(state)
        }
        let enabled = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
        if enabled { UIApplication.shared.registerForRemoteNotifications() }
        await publishMessageDevice(remove: !enabled, force: true)
        #endif
    }

    func publishMessageDevice(remove: Bool = false, force: Bool = false, attempt: Int = 0) async {
        if !remove { await switchPushCleanup?.value }
        guard let account, AccountSession.supports(account), let token = messagePushToken,
              let environment = Bundle.main.object(forInfoDictionaryKey: "VoIPPushEnvironment") as? String,
              ["sandbox", "production"].contains(environment) else {
            voice.logActivity("BADGE sync skipped missing account, token or environment")
            return
        }
        if remove {
            while updatingMessageDevice && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, self.account?.identity == account.identity else { return }
        } else if updatingMessageDevice {
            retryMessageDevice = true
            return
        }
        if !remove {
            guard !loggingOut else { return }
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus),
                  self.account?.identity == account.identity, !loggingOut else { return }
            if updatingMessageDevice { retryMessageDevice = true; return }
        }
        let muted = NotificationPreferences.mutedSenders(account: account)
        let sound = NotificationPreferences.remoteMessageSound
        let badge = min(unreadMessageCount + voice.unreadMissedCalls, 9999)
        if !remove, !force, let sent = publishedMessageDevice, sent.account == account.identity,
           sent.token == token, sent.muted == muted, sent.sound == sound, sent.badge == badge,
           Date.now.timeIntervalSince(sent.date) < 3600 {
            voice.logActivity("BADGE sync skipped cache count=\(badge)")
            return
        }
        badgeRetry?.cancel()
        badgeRetry = nil
        updatingMessageDevice = true
        defer {
            updatingMessageDevice = false
            if retryMessageDevice, !loggingOut {
                retryMessageDevice = false
                // A forced refresh may have arrived during the previous request.
                Task { await publishMessageDevice(force: true) }
            }
        }
        do {
            try await accountSession.updateVoIPDevice(account, token: token, environment: environment,
                                                     remove: remove, mutedSenders: muted, sound: sound, badge: badge)
            guard self.account?.identity == account.identity else { return }
            publishedMessageDevice = remove ? nil : (account.identity, token, muted, sound, badge, .now)
            voice.logActivity("BADGE synced count=\(badge) forced=\(force) remove=\(remove)")
            voice.logActivity("PUSH message device=\(remove ? "removed" : "registered")")
        } catch {
            guard self.account?.identity == account.identity else { return }
            publishedMessageDevice = nil
            voice.logActivity("BADGE sync failed count=\(badge) attempt=\(attempt + 1) remove=\(remove)")
            guard !remove, !loggingOut, !retryMessageDevice, attempt < 3 else { return }
            let delay = [2, 5, 15][attempt]
            badgeRetry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, !Task.isCancelled, self.account?.identity == account.identity,
                      self.messagePushToken == token, !self.loggingOut else { return }
                self.badgeRetry = nil
                await self.publishMessageDevice(force: true, attempt: attempt + 1)
            }
        }
    }

    enum LoginMode { case remember, once, restore }

    fileprivate func confirmAndRestore(_ saved: RememberedSIPLogin) async {
        guard rememberedLogin?.historyKey == saved.historyKey else { return }
        LegalConsent.accept(saved.historyKey)
        objectWillChange.send()
        await restoreLogin()
        publishPhotoShareSession()
        await processSharedPhotoQueue()
    }

    func restoreLogin() async {
        guard account == nil, !connecting, !loggingOut,
              let saved = rememberedLogin, LegalConsent.accepted(saved.historyKey),
              let password = SavedSIPPassword.load(for: saved.credentialKey) else { return }
        _ = await login(host: saved.host, port: saved.port, user: saved.user,
                        password: password, mode: .restore)
    }

    func login(host: String, port: UInt16, user: String, password: String,
               mode: LoginMode) async -> Bool {
        guard account == nil, !connecting, !loggingOut else { return false }
        connecting = true
        error = nil
        restoreError = nil
        defer { connecting = false }
        let candidate = SIPAccount(host: host, port: port, user: user, password: password)
        guard mode != .restore || LegalConsent.accepted(candidate.storageKey) else { return false }
        do {
            _ = try await accountSession.mqttTicket(for: candidate)
            if mode != .restore { LegalConsent.accept(candidate.storageKey) }
            voice.prepareActivityLog(user: user, host: host, port: port)
            voice.restoreMissedCallBadge(user: user, host: host, port: port)
            if mode == .remember {
                let saved = RememberedSIPLogin(host: host, port: port, user: user)
                if SavedSIPPassword.save(password, for: saved.credentialKey) {
                    saved.store()
                    rememberedLogin = saved
                } else {
                    RememberedSIPLogin.clear()
                    rememberedLogin = nil
                    error = AppLanguage.text("已登录，但无法将密码保存到钥匙串。")
                }
            }
            if mode == .once {
                RememberedSIPLogin.clear()
                rememberedLogin = nil
            }
            account = candidate
            prefetchIncomingTURN()
            syncVoIP()
            history = loadHistory(key: historyKey(candidate))
            loadContacts(for: candidate.storageKey)
            voice.onUnansweredIncoming = { [weak self] recipient, declined, duration in
                self?.replyToUnansweredCall(from: recipient, userDeclined: declined, ringingDuration: duration)
            }
            startMQTT()
            if UIApplication.shared.applicationState == .active {
                Task { await registerMessageNotifications() }
            }
            return true
        } catch {
            if mode == .restore {
                restoreError = error.localizedDescription
            } else {
                self.error = error.localizedDescription
            }
            return false
        }
    }

    private var pendingRedial: (key: String, peer: String, deadline: ContinuousClock.Instant)?
    private var redialTimeout: Task<Void, Never>?

    fileprivate func continueSystemCall(_ activity: NSUserActivity) {
        let contacts: [INPerson]?
        switch activity.interaction?.intent {
        case let intent as INStartCallIntent:
            guard intent.callCapability != .videoCall else { return }
            contacts = intent.contacts?.isEmpty == false ? intent.contacts : intent.callRecordToCallBack?.participants
        case let intent as INStartAudioCallIntent:
            contacts = intent.contacts
        default: return
        }
        guard let contacts, contacts.count == 1, let peer = contacts.first?.personHandle?.value,
              let account = storageAccount, VoiceCall.canDial(peer), peer != account.user,
              voice.phase == .idle, !loggingOut, !managingAccounts, pendingRedial == nil else { return }
        pendingRedial = (account.storageKey, peer, .now.advanced(by: .seconds(15)))
        redialTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, let request = self.pendingRedial else { return }
            self.cancelRedial()
            if self.storageAccountKey == request.key && self.voice.phase == .idle {
                self.error = MQTTChatError.unavailable.localizedDescription
            }
        }
        startMQTT()
        resumeRedial()
    }

    private func cancelRedial() {
        pendingRedial = nil
        redialTimeout?.cancel()
        redialTimeout = nil
    }

    private func resumeRedial() {
        guard let request = pendingRedial else { return }
        guard request.key == storageAccountKey, request.deadline > .now,
              !loggingOut, !managingAccounts, voice.phase == .idle else { cancelRedial(); return }
        guard !messagesPaused, account != nil, mqtt?.liveSince != nil else { return }
        cancelRedial()
        voice.dial(request.peer)
    }

    func setRegistrationPaused(_ paused: Bool) {
        if messagesPaused && !paused { Task { await EdgeRouting.shared.foreground() } }
        messagesPaused = paused
        voice.logActivity("APP active=\(!paused)")
        if paused {
            cancelRedial()
            if voice.needsCallTransport {
                stopComposing()
                clearTypingIndicator()
                voice.logActivity("WEBRTC background call retained")
            } else {
                stopMQTT()
            }
        } else {
            startMQTT()
            resumeRedial()
            syncVoIP()
        }
    }

    private func replyToUnansweredCall(from recipient: String, userDeclined: Bool, ringingDuration: Duration) {
        guard let account,
              let reply = AutoReplyPreferences.reply(userDeclined: userDeclined, ringingDuration: ringingDuration)
        else { return }
        Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(15)
            while !Task.isCancelled, ContinuousClock.now < deadline,
                  let self, self.account?.identity == account.identity {
                if self.mqtt != nil {
                    _ = await self.send(to: recipient, text: reply)
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func send(to recipient: String, text: String, media: DraftMedia? = nil,
              messageID id: UUID = UUID(), sharedThumbnail: URL? = nil,
              uploadedAttachment: ChatAttachment? = nil, quote: ChatQuote? = nil,
              forwarded: Bool = false, queuedAt: Date = .now,
              publishAfter predecessor: Task<Void, Never>? = nil, onQueued: (() -> Void)? = nil) async -> Bool {
        guard ShareInbox.needsTextFile(text) else {
            return await sendSingle(to: recipient, text: text, media: media, messageID: id,
                                    sharedThumbnail: sharedThumbnail, uploadedAttachment: uploadedAttachment,
                                    quote: quote, forwarded: forwarded, queuedAt: queuedAt,
                                    publishAfter: predecessor, onQueued: onQueued)
        }
        guard text.utf8.count <= ShareInbox.maxBytes else {
            error = AttachmentError.size.localizedDescription
            return false
        }
        guard let owner = storageAccount, !loggingOut, !managingAccounts,
              !sendingMessageIDs.contains(id) else { return false }
        let key = owner.storageKey
        let hasMedia = media != nil || uploadedAttachment != nil
        let fileID = hasMedia ? UUID() : id
        let document = DraftMedia(name: ShareInbox.textFileName(fileID), kind: .file, data: Data(text.utf8))
        // Keep the draft intact if the generated file cannot be saved for retry.
        let local: ChatAttachment
        do {
            local = try AttachmentService(account: owner, session: accountSession)
                .stageOutgoing(id: fileID, name: document.name, kind: .file, data: document.data, file: nil)
        } catch {
            self.error = AppLanguage.text("发送失败") + "\n" + error.localizedDescription
            return false
        }
        // A chat message can carry one attachment. Queue both before waiting on either upload.
        if hasMedia {
            let original = Task { @MainActor in
                guard self.storageAccountKey == key else { return false }
                return await self.sendSingle(to: recipient, text: "", media: media, messageID: id,
                                             sharedThumbnail: sharedThumbnail, uploadedAttachment: uploadedAttachment,
                                             quote: quote, forwarded: forwarded, queuedAt: queuedAt,
                                             publishAfter: predecessor)
            }
            let ordered = Task { _ = await original.value }
            let sent = await sendSingle(to: recipient, text: "", media: document, messageID: fileID, stagedFile: local,
                                        forwarded: forwarded, queuedAt: queuedAt.addingTimeInterval(0.000001),
                                        publishAfter: ordered, onQueued: onQueued)
            let originalSent = await original.value
            return originalSent && sent
        }
        return await sendSingle(to: recipient, text: "", media: document, messageID: id, stagedFile: local, quote: quote,
                                forwarded: forwarded, queuedAt: queuedAt, publishAfter: predecessor, onQueued: onQueued)
    }

    private func sendSingle(to recipient: String, text: String, media: DraftMedia?, messageID id: UUID,
                            sharedThumbnail: URL? = nil, uploadedAttachment: ChatAttachment? = nil,
                            stagedFile: ChatAttachment? = nil, quote: ChatQuote? = nil, forwarded: Bool, queuedAt: Date,
                            publishAfter predecessor: Task<Void, Never>?, onQueued: (() -> Void)? = nil) async -> Bool {
        guard let key = storageAccountKey, !loggingOut, !managingAccounts,
              sendingMessageIDs.insert(id).inserted else { return false }
        defer { sendingMessageIDs.remove(id) }

        let localService = storageAccount.map { AttachmentService(account: $0, session: accountSession) }
        var record = OutgoingMessage(id: id, recipient: recipient, text: text, sentAt: queuedAt,
                                     status: OutgoingMessage.sendingLocally, attachment: uploadedAttachment,
                                     cpimID: id.uuidString.lowercased(), quote: quote,
                                     pendingAttachmentName: media?.name, mqtt: true)
        var staged: ChatAttachment?
        if uploadedAttachment == nil, let media {
            staged = stagedFile ?? (try? localService?.stageOutgoing(id: id, name: media.name, kind: media.kind,
                                                                    data: media.data, file: media.videoFile?.url))
            if let staged {
                record.attachment = staged
                record.pendingAttachmentName = nil
            }
        }
        if var attachment = record.attachment, attachment.isImage, attachment.pixelSize == nil,
           let file = try? localService?.localFile(attachment, outgoing: true) {
            attachment.readImageDimensions(file: file)
            record.attachment = attachment
        }
        save(record, key: key)
        onQueued?()
        var sendError: Error?
        do {
            guard let account, mqtt != nil else { throw MQTTChatError.unavailable }
            if uploadedAttachment == nil, let media {
                guard let service = attachmentService else { throw AttachmentError.configuration }
                let name = staged?.name ?? media.name
                let uploaded: ChatAttachment
                if let file = media.videoFile {
                    uploaded = try await service.uploadVideo(file.url, name: name, recipient: recipient,
                                                             retainLocalCopy: staged == nil)
                } else {
                    uploaded = try await service.upload(media.data, name: name, kind: media.kind, recipient: recipient,
                                                        retainLocalCopy: staged == nil)
                }
                record.attachment = uploaded
                if let staged {
                    record.attachment?.localStorageID = staged.localFileID
                    record.attachment?.duration = staged.duration ?? uploaded.duration
                }
                record.pendingAttachmentName = nil
            }
            await predecessor?.value
            guard self.account?.identity == account.identity, let mqtt else { throw MQTTChatError.unavailable }
            let message = try MQTTMessage.chat(text: text, attachment: record.attachment, replyTo: quote?.sourceID)
            voice.logActivity("MESSAGE Outgoing id=\(id) type=\(message.type.rawValue) from=\(account.user) to=\(recipient)")
            try await mqtt.publishMessage(to: recipient, id: id, message: message)
            record.status = 202
            voice.logActivity("MESSAGE Sent id=\(id) status=\(record.status) from=\(account.user) to=\(recipient)")
            if let attachment = record.attachment, attachment.isImage, let sharedThumbnail,
               let thumbnail = UIImage(contentsOfFile: sharedThumbnail.path) {
                try? ChatImageThumbnails.save(thumbnail, for: attachment.localFileID, accountKey: key)
            }
            if forwarded { record.shareAcceptedAtUnix = Date.now.timeIntervalSince1970 }
        } catch {
            record.status = OutgoingMessage.sendFailed
            sendError = error
        }
        let currentDelivery = history.first(where: { $0.id == id })?.delivery
        record.delivery = currentDelivery
        if record.didFailSending, let delivery = record.delivery, delivery > .submitted { record.status = 202 }
        save(record, key: key)
        if record.didFailSending, let sendError {
            voice.logActivity("MESSAGE Failed id=\(id) mqtt=\(mqtt != nil)")
            error = AppLanguage.text("发送失败") + "\n" + sendError.localizedDescription
        }
        return !record.didFailSending
    }

    private func receiveMQTT(_ event: MQTTChat.Event, account: SIPAccount, transport: MQTTChat) -> Bool {
        let sender = event.sender
        let wireID = event.id.uuidString.lowercased()
        if event.isReceipt {
            guard event.payload == "read" || event.payload == "delivered" else { return true }
            return applyReceipt(id: wireID, state: event.payload == "read" ? .read : .received,
                                from: sender, account: account)
        }
        var sentAt = Date(timeIntervalSince1970: Double(event.brokerTimeMilliseconds ?? 0) / 1_000)
        // History is newest first. Preserve MQTT arrival order within a broker millisecond.
        if let milliseconds = event.brokerTimeMilliseconds,
           let previous = history.first(where: {
               $0.incoming == true && $0.recipient == sender && $0.brokerTimeMilliseconds == milliseconds
           }) {
            sentAt = Date(timeIntervalSince1970: previous.sentAt.timeIntervalSince1970.nextUp)
        }
        let data = Data(event.payload.utf8)
        if event.callAction != nil {
            if let signal = try? JSONDecoder().decode(VoiceSignal.self, from: data) {
                voice.receive(event, signal: signal, on: transport)
            }
            return true
        }
        let payload = try? JSONDecoder().decode(MQTTMessage.self, from: data)
        // Consume legacy call events without overwriting this device's call result.
        if payload?.type == .call || payload?.type == .callLog { return true }
        let content: (text: String, attachment: ChatAttachment?)
        if let payload {
            guard let decoded = payload.chatContent() else { return true }
            content = decoded
        } else {
            // Old durable broker events may still be pending during the upgrade.
            // Controls and malformed typed JSON must never become chat bubbles.
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let kind = object["type"] as? String, MQTTMessage.Kind(rawValue: kind) != nil { return true }
            let attachment = ChatAttachment.decode(event.payload)
            content = (attachment == nil ? event.payload : "", attachment)
        }
        if let previous = history.first(where: {
            $0.incoming == true && $0.recipient == sender && $0.matchesReference(wireID)
        }) {
            if persistedHistory[previous.id] != previous { persist(for: account) }
            return persistedHistory[previous.id] == previous
        }
        if typingPeer == sender { clearTypingIndicator() }
        let standardQuote = payload?.referencedMessageID.flatMap { sourceID -> ChatQuote? in
            guard sourceID != wireID else { return nil }
            let original = history.first { $0.recipient == sender && $0.matchesReference(sourceID) }
            return ChatQuote(summary: original?.summary ?? AppLanguage.text("找不到原消息"), sourceID: sourceID)
        }
        let message = OutgoingMessage(id: UUID(), recipient: sender, text: content.text,
                                      sentAt: sentAt, status: 200,
                                      incoming: true, attachment: content.attachment,
                                      delivery: !messagesPaused && visibleConversation == sender ? .read : .received,
                                      remoteID: event.id, cpimID: wireID, dispositions: ["positive-delivery", "display"],
                                      quote: standardQuote, mqtt: true,
                                      brokerTimeMilliseconds: event.brokerTimeMilliseconds)
        if content.attachment?.isImage == true { prepareIncomingPhoto(message) }
        save(message, for: account)
        guard persistedHistory[message.id] == message else { return false }
        let logID = wireID
        let messageType = message.attachment?.kind.rawValue ?? "text"
        let state = message.delivery == .read ? "Read" : "Delivered"
        voice.logActivity("MESSAGE Incoming id=\(logID) type=\(messageType) from=\(sender) to=\(account.user) state=\(state)")
        if !NotificationPreferences.conversationIsMuted(account: account, recipient: sender) {
            NotificationPreferences.receivedMessage(id: message.id, sender: sender, recipient: account.user,
                                                      duringCall: voice.phase.active)
        }
        flushReceipts()
        return true
    }

    private func saveCallRecord(_ recent: RecentCall, record: MQTTCallRecord) {
        // A PushKit call can end before login finishes. Use the same account as local history.
        guard let key = storageAccountKey, persistedHistoryKey == key,
              !history.contains(where: { $0.recipient == recent.number && $0.callLog?.callId == record.callId }) else { return }
        let message = OutgoingMessage(recipient: recent.number, text: "", sentAt: .now, status: 200,
                                      incoming: recent.incoming, callLog: record)
        save(message, key: key)
    }

    func prepareIncomingPhoto(_ message: OutgoingMessage) {
        guard let attachment = message.attachment, attachment.isImage,
              let account, let service = attachmentService,
              preparingIncomingPhotos.insert(message.id).inserted else { return }
        failedIncomingPhotos.remove(message.id)
        Task {
            defer { preparingIncomingPhotos.remove(message.id) }
            let key = attachment.localFileID
            do {
                let image: UIImage
                if let stored = ChatImageThumbnails.image(for: key, accountKey: account.storageKey) {
                    image = stored
                } else {
                    let file = try await service.file(attachment, outgoing: false)
                    guard let decoded = await Task.detached(priority: .utility, operation: {
                        chatPhotoImage(file, maxPixels: 660)
                    }).value else { throw AttachmentError.download }
                    image = decoded
                }
                guard self.account?.identity == account.identity,
                      history.contains(where: { $0.id == message.id }) else { return }
                try? ChatImageThumbnails.save(image, for: key, accountKey: account.storageKey)
                MessageBubble.storeThumbnail(image, for: message.id, account: account)
            } catch {
                if self.account?.identity == account.identity,
                   history.contains(where: { $0.id == message.id }) {
                    failedIncomingPhotos.insert(message.id)
                }
            }
        }
    }

    private func applyReceipt(id: String, state: DeliveryState, from sender: String, account: SIPAccount) -> Bool {
        if !history.contains(where: { $0.id == UUID(uuidString: id) || $0.matchesReference(id) }) {
            reloadSharedHistory()
            importSharedSends()
        }
        let receipt = state == .read ? "Read" : "Delivered"
        voice.logActivity("RECEIPT Incoming id=\(id) from=\(sender) to=\(account.user) state=\(receipt)")
        guard let index = history.firstIndex(where: {
            $0.incoming != true && $0.recipient == sender && ($0.id == UUID(uuidString: id) || $0.matchesReference(id))
        }) else {
            voice.logActivity("RECEIPT Unmatched id=\(id) state=\(receipt)")
            return true
        }
        if state > (history[index].delivery ?? .submitted) {
            let previous = history[index]
            history[index].delivery = state
            history[index].status = 202
            persist(for: account)
            guard persistedHistory[previous.id] == history[index] else {
                history[index] = previous
                voice.logActivity("RECEIPT SaveFailed id=\(id) state=\(receipt)")
                return false
            }
            voice.logActivity("RECEIPT Applied id=\(id) state=\(receipt)")
        }
        return true
    }

    private var notificationCleanup: Task<Void, Never>?

    fileprivate func clearReadNotifications() {
        guard let key = storageAccountKey, !messagesPaused else { return }
        notificationCleanup?.cancel()
        let cutoff = Date.now
        notificationCleanup = Task { [weak self] in
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications()
            guard !Task.isCancelled, let self, !self.messagesPaused, !self.loggingOut,
                  self.storageAccountKey == key, self.persistedHistoryKey == key,
                  let user = self.storageAccount?.user, !delivered.isEmpty else { return }

            // APNs supplies only the two peers. Wait for the last cursor page before
            // treating an empty conversation as read, including after a cold start.
            let synced = self.mqtt?.liveSince != nil
            let unread = Set(self.history.lazy.filter(\.isUnread).map(\.recipient))
            let ids = delivered.compactMap { notification -> String? in
                guard notification.date <= cutoff else { return nil }
                let request = notification.request
                let info = request.content.userInfo
                if request.trigger is UNPushNotificationTrigger {
                    guard synced, info["recipient"] as? String == user,
                          let sender = info["sender"] as? String, SIPAccount.validUser(sender),
                          !unread.contains(sender), let aps = info["aps"] as? [String: Any],
                          let alert = aps["alert"] as? [String: Any],
                          alert["loc-key"] as? String == "收到新消息" else { return nil }
                    return request.identifier
                }
                if info["kind"] as? String == "chat" {
                    guard info["recipient"] as? String == user,
                          let sender = info["sender"] as? String else { return nil }
                    if synced && !unread.contains(sender) { return request.identifier }
                }
                // Older local alerts used the local message UUID without metadata.
                guard request.trigger == nil, let id = UUID(uuidString: request.identifier),
                      let message = self.persistedHistory[id], message.incoming == true,
                      message.callLog == nil, message.delivery == .read else { return nil }
                return request.identifier
            }
            if !ids.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: ids)
                self.voice.logActivity("PUSH removed count=\(ids.count) synced=\(synced)")
            }
        }
    }

    func showConversation(_ recipient: String) {
        if visibleConversation != recipient {
            stopComposing()
            clearTypingIndicator()
        }
        visibleConversation = recipient
        guard let key = account.map(historyKey) ?? rememberedLogin?.historyKey,
              let user = account?.user ?? rememberedLogin?.user else { return }
        let unread = history.indices.filter {
            history[$0].callLog == nil && history[$0].incoming == true && history[$0].recipient == recipient && history[$0].delivery != .read
        }
        for index in unread {
            let message = history[index]
            let id = message.cpimID ?? message.remoteID?.uuidString ?? message.transportID ?? message.id.uuidString
            voice.logActivity("MESSAGE Read id=\(id) from=\(recipient) to=\(user)")
            history[index].delivery = .read
        }
        if !unread.isEmpty { persistHistory(key: key) }
        clearReadNotifications()
        flushReceipts()
    }

    func hideConversation(_ recipient: String) {
        guard visibleConversation == recipient else { return }
        stopComposing()
        clearTypingIndicator()
        visibleConversation = nil
    }

    func composing(to recipient: String) {
        guard visibleConversation == recipient, let mqtt, mqtt.supportsTyping else { return }
        let now = ContinuousClock.now
        if composingFor != recipient {
            stopComposing()
            composingFor = recipient
        }
        if lastTypingSent.map({ $0.duration(to: now) >= .seconds(2) }) ?? true {
            mqtt.publishTyping(to: recipient, active: true)
            lastTypingSent = now
        }
        typingIdle?.cancel()
        typingIdle = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.stopComposing()
        }
    }

    func stopComposing() {
        if let composingFor { mqtt?.publishTyping(to: composingFor, active: false) }
        resetComposing()
    }

    private func resetComposing() {
        typingIdle?.cancel()
        typingIdle = nil
        composingFor = nil
        lastTypingSent = nil
    }

    private func receiveTyping(from sender: String, active: Bool) {
        guard visibleConversation == sender else { return }
        guard active else { clearTypingIndicator(); return }
        typingExpiry?.cancel()
        if typingPeer != sender { typingPeer = sender }
        typingExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.clearTypingIndicator()
        }
    }

    private func clearTypingIndicator() {
        typingExpiry?.cancel()
        typingExpiry = nil
        if typingPeer != nil { typingPeer = nil }
    }

    private func prefetchIncomingTURN() {
        guard !loggingOut, let account, AccountSession.supports(account) else { return }
        voice.prefetchPendingPush(for: account.user) { [accountSession] in
            try await accountSession.turnCredentials(for: account)
        }
    }

    private func startMQTT() {
        guard mqttTask == nil, (!messagesPaused || voice.needsCallTransport), !loggingOut, let account, AccountSession.supports(account) else { return }
        let generation = mqttGeneration
        let cursorKey = "mqtt.cursor.\(account.storageKey)"
        mqttTask = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled, let self, self.mqttGeneration == generation {
                let transport = MQTTChat(account: account)
                // SUBACK can be followed by replay while start() is still awaiting I/O.
                var earlySignals: [MQTTChat.Event] = []
                transport.onEvent = { [weak self, weak transport] event in
                    guard let self, let transport, self.mqttGeneration == generation else { return false }
                    if event.callAction != nil && self.mqtt !== transport {
                        guard earlySignals.count < 64 else { return false }
                        earlySignals.append(event)
                        return true
                    }
                    return self.receiveMQTT(event, account: account, transport: transport)
                }
                transport.onTyping = { [weak self] sender, active in
                    guard let self, self.mqttGeneration == generation else { return }
                    self.receiveTyping(from: sender, active: active)
                }
                transport.renewTicket = { [weak self] in
                    guard let self, self.mqttGeneration == generation else { throw CancellationError() }
                    return try await self.accountSession.mqttTicket(for: account, forceRefresh: true)
                }
                transport.onCursor = { [weak self, weak transport] cursor in
                    guard let self, self.mqttGeneration == generation else { return }
                    UserDefaults.standard.set(String(cursor), forKey: cursorKey)
                    if transport?.liveSince != nil {
                        self.voice.logActivity("MQTT caughtUp")
                        self.resumeRedial()
                        self.clearReadNotifications()
                    }
                }
                do {
                    let cursor = UserDefaults.standard.string(forKey: cursorKey).flatMap(Int64.init) ?? 0
                    self.voice.logActivity("MQTT connecting")
                    let start = ContinuousClock.now
                    try await transport.start(session: self.accountSession, cursor: cursor)
                    guard !Task.isCancelled, self.mqttGeneration == generation else { transport.close(); return }
                    let elapsed = start.duration(to: .now).components
                    let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                    self.voice.logActivity("MQTT connectMs=\(ms)")
                    self.mqtt = transport
                    if transport.liveSince != nil { self.clearReadNotifications() }
                    self.voice.logActivity("MQTT connected typing=\(transport.supportsTyping) calls=\(transport.supportsCalls)")
                    self.voice.attach(transport, account: account) { [weak self] in
                        guard let self, self.mqttGeneration == generation else { throw CancellationError() }
                        return try await self.accountSession.turnCredentials(for: account)
                    }
                    if transport.supportsCalls {
                        for event in earlySignals {
                            _ = self.receiveMQTT(event, account: account, transport: transport)
                        }
                    }
                    earlySignals.removeAll()
                    self.resumeRedial()
                    self.flushReceipts()
                    delay = 1
                    await transport.waitUntilClosed()
                } catch {
                    transport.close()
                }
                guard !Task.isCancelled, self.mqttGeneration == generation else { return }
                self.voice.logActivity("MQTT disconnected retrySeconds=\(delay)")
                self.voice.disconnect(notify: false)
                if self.messagesPaused && !self.voice.needsCallTransport {
                    self.stopMQTT()
                    return
                }
                self.mqtt = nil
                self.resetComposing()
                self.clearTypingIndicator()
                self.receiptTask?.cancel()
                self.receiptTask = nil
                try? await Task.sleep(for: .milliseconds(delay * 1000 + Int.random(in: 0...400)))
                delay = min(30, delay * 2)
            }
        }
    }

    private func stopMQTT() {
        voice.disconnect(notify: true)
        mqttGeneration = UUID()
        mqttTask?.cancel()
        mqttTask = nil
        if let composingFor { mqtt?.publishTyping(to: composingFor, active: false, closing: true) }
        else { mqtt?.flushAndClose() }
        mqtt = nil
        resetComposing()
        clearTypingIndicator()
        receiptTask?.cancel()
        receiptTask = nil
    }

    private func flushReceipts() {
        guard receiptTask == nil, let mqtt, let account,
              history.contains(where: { $0.mqtt == true && $0.receiptDue != nil }) else { return }
        receiptTask = Task { [weak self] in
            defer { if self?.mqtt === mqtt { self?.receiptTask = nil } }
            while !Task.isCancelled, let self, self.mqtt === mqtt,
                  let message = self.history.last(where: { $0.mqtt == true && $0.receiptDue != nil }),
                  let due = message.receiptDue, let id = message.receiptID {
                let state = message.acknowledged == nil ? DeliveryState.received : due
                do {
                    try await mqtt.publishReceipt(to: message.recipient, id: id, read: state == .read)
                    guard !Task.isCancelled, self.mqtt === mqtt else { return }
                    guard let index = self.history.firstIndex(where: { $0.id == message.id }) else { continue }
                    let previous = self.history[index]
                    self.history[index].acknowledged = state
                    self.persist(for: account)
                    if self.persistedHistory[message.id] != self.history[index] {
                        self.history[index] = previous
                        mqtt.close()
                        return
                    }
                } catch {
                    mqtt.close()
                    return
                }
            }
        }
    }

    func publishPhotoShareSession() {
        guard !loggingOut else { return }
        let remembered = rememberedLogin.map {
            SIPAccount(host: $0.host, port: $0.port, user: $0.user, password: "")
        }
        guard let account = account ?? remembered, AccountSession.supports(account) else {
            ShareInbox.clearSession()
            return
        }
        guard LegalConsent.accepted(account.storageKey) else { return }
        let contacts = SIPContact.byRecipient(contactsData, account: account)
        let recipients = shareRecipients(account: account, contacts: contacts)
        ShareInbox.publish(account, recipients: recipients)
        if let current = self.account, let photoShareSession {
            Task { try? await photoShareSession.provision(current) }
        }
    }

    func shareRecipients(account: SIPAccount, contacts: [String: SIPContact]) -> [ShareInbox.Recipient] {
        let numbers = Set(contacts.keys).union(history.map(\.recipient))
        return numbers.filter { $0 != account.user && SIPAccount.validUser($0) }.map { number in
            let contact = contacts[number]
            return ShareInbox.Recipient(number: number, name: contact?.displayName(fallback: number) ?? number,
                                        avatar: contact?.avatar)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.number < $1.number : order == .orderedAscending
        }
    }

    func reloadSharedHistory() {
        guard let key = account.map(historyKey) ?? rememberedLogin?.historyKey else { return }
        history = loadHistory(key: key)
    }

    func processSharedPhotoQueue() async {
        guard let account, AccountSession.supports(account), !processingSharedPhotos, !loggingOut else { return }
        let identity = account.identity
        let snapshot = ShareInbox.Session(host: account.host, port: account.port, user: account.user, recipients: [])
        let key = snapshot.key
        processingSharedPhotos = true
        defer { processingSharedPhotos = false }

        do {
            for (folder, pending) in ShareInbox.jobs(for: key) {
                if pending.usesHTTPS == true {
                    if let photoShareSession {
                        do {
                            try await ShareInbox.sendHTTPSJob(in: folder, snapshot: snapshot,
                                                              session: photoShareSession, skipIfBusy: true)
                            guard self.account?.identity == identity, !loggingOut else { return }
                            reloadSharedHistory()
                        } catch is CancellationError {
                            return
                        } catch {
                            let code = (error as? DiagnosticSubmissionError)?.diagnosticCode
                                ?? "\((error as NSError).domain) \((error as NSError).code)"
                            voice.logActivity("SHARE Retry failed: \(code)")
                        }
                    }
                    continue
                }
                guard mqtt != nil else { continue }
                var job = pending
                while job.nextIndex < job.messageIDs.count {
                    guard !Task.isCancelled, mqtt != nil, self.account?.identity == identity else { return }
                    let index = job.nextIndex
                    let id = job.messageIDs[index]
                    if !history.contains(where: { $0.id == id }) {
                        let recipient = job.recipients[index / job.photos.count]
                        let name = job.photos[index % job.photos.count]
                        guard name != ".", name != "..", !name.isEmpty,
                              name == (name as NSString).lastPathComponent else { throw AttachmentError.download }
                        let file = folder.appendingPathComponent(name)
                        if [ShareInbox.linkExtension, ShareInbox.textExtension].contains(file.pathExtension) {
                            let text = try ShareInbox.messageText(String(contentsOf: file, encoding: .utf8))
                            guard await send(to: recipient, text: text, messageID: id) else { return }
                        } else {
                            let kind: MediaKind = ShareInbox.isVideo(named: name) ? .file : .image
                            let uploaded = job.uploadedImages?[id]
                            let media: DraftMedia?
                            if let uploaded, let service = attachmentService {
                                let destination = try service.localFile(uploaded, outgoing: true)
                                if !FileManager.default.fileExists(atPath: destination.path) {
                                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                                            withIntermediateDirectories: true)
                                    try FileManager.default.copyItem(at: file, to: destination)
                                }
                                media = nil
                            } else {
                                media = try DraftMedia.read(file, kind: kind, name: name, copyVideo: false)
                            }
                            guard await send(to: recipient, text: "", media: media, messageID: id,
                                             sharedThumbnail: kind == .image ? ShareInbox.stagedThumbnail(for: file) : nil,
                                             uploadedAttachment: uploaded)
                            else { return }
                        }
                    }
                    job.nextIndex += 1
                    try ShareInbox.saveJob(job, in: folder)
                }
                try FileManager.default.removeItem(at: folder)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func importSharedSends() {
        guard let account, let service = attachmentService,
              let folder = try? ShareInbox.sentFolder(account) else { return }
        let shared = AttachmentService(account: account, session: accountSession)
        let manager = FileManager.default
        for (record, photo) in ShareInbox.sentPhotos(in: folder) {
            do {
                let source = try shared.localFile(photo.attachment, outgoing: true)
                let destination = try service.localFile(photo.attachment, outgoing: true)
                if !manager.fileExists(atPath: destination.path) {
                    try manager.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                    try manager.copyItem(at: source, to: destination)
                }
                if !history.contains(where: { $0.id == photo.id }) {
                    save(OutgoingMessage(id: photo.id, recipient: photo.recipient, text: "", sentAt: photo.sentAt,
                                         status: photo.status, attachment: photo.attachment, delivery: .submitted), for: account)
                    voice.logActivity("MESSAGE Sent id=\(photo.id) status=\(photo.status) from=\(account.user) to=\(photo.recipient)")
                }
                try manager.removeItem(at: record)
                try? manager.removeItem(at: source.deletingLastPathComponent())
            } catch {
                continue
            }
        }
    }

    private func save(_ message: OutgoingMessage, for account: SIPAccount) {
        save(message, key: historyKey(account))
    }

    private func save(_ message: OutgoingMessage, key: String) {
        if let index = history.firstIndex(where: { $0.id == message.id }) {
            if history[index].sentAt == message.sentAt {
                history[index] = message
                persistHistory(key: key)
                return
            }
            history.remove(at: index)
        }
        let index = history.firstIndex {
            $0.sentAt < message.sentAt || ($0.sentAt == message.sentAt && $0.id.uuidString < message.id.uuidString)
        } ?? history.endIndex
        history.insert(message, at: index)
        persistHistory(key: key)
    }

    fileprivate func clearActivityLog() async throws {
        try await voice.activityLog?.clear()
        let key = account.map(historyKey) ?? rememberedLogin?.historyKey
        if let key { UserDefaults.standard.removeObject(forKey: "log." + key) }
    }

    private func persist(for account: SIPAccount) {
        persistHistory(key: historyKey(account))
    }

    private func persistHistory(key: String) {
        let current = Dictionary(history.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        do {
            let store = try ChatHistoryStore.shared(accountKey: key)
            if persistedHistoryKey != key {
                let previous = try store.load(account: key, migrating: [])
                persistedHistoryKey = key
                persistedHistory = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            let changed = current.values.filter { persistedHistory[$0.id] != $0 }
            let deleted = Set(persistedHistory.keys).subtracting(current.keys)
            try store.save(account: key, changed: changed, deleted: deleted)
            persistedHistory = current
        } catch {
            self.error = error.localizedDescription
        }
    }

    func deleteLocalMessage(_ id: UUID) {
        guard !sendingMessageIDs.contains(id), let key = account.map(historyKey) ?? rememberedLogin?.historyKey else { return }
        removeImageThumbnails(from: history.filter { $0.id == id })
        history.removeAll { $0.id == id }
        persistHistory(key: key)
    }

    func deleteConversation(_ recipient: String) {
        deleteConversations([recipient])
    }

    func deleteConversations(_ recipients: Set<String>) {
        guard let account, !sending, !recipients.isEmpty else { return }
        removeImageThumbnails(from: history.filter { recipients.contains($0.recipient) })
        history.removeAll { recipients.contains($0.recipient) }
        persist(for: account)
    }

    var localChatHistoryBytes: Int64 {
        let messageBytes = Int64((try? JSONEncoder().encode(history))?.count ?? 0)
        return messageBytes + localChatMediaBytes(for: history)
    }

    func localChatMediaBytes(for messages: [OutgoingMessage]) -> Int64 {
        let service = storageAccount.map { AttachmentService(account: $0, session: accountSession) }
        var originals = Set<URL>()
        var imageIDs = Set<String>()
        for message in messages {
            guard let attachment = message.attachment else { continue }
            if attachment.isImage { imageIDs.insert(attachment.localFileID) }
            if let service {
                originals.formUnion(service.localCopyLocations(attachment, outgoing: message.incoming != true))
            }
        }
        let thumbnails = imageIDs.reduce(Int64(0)) { $0 + ChatImageThumbnails.size(for: $1, accountKey: storageAccount?.storageKey) }
        return originals.reduce(thumbnails) { total, file in
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  values.isRegularFile == true else { return total }
            return total + Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
    }

    private func removeImageThumbnails(from messages: [OutgoingMessage]) {
        let removed = Set(messages.map(\.id))
        let retained = Set(history.lazy.filter { !removed.contains($0.id) }
            .compactMap { $0.attachment?.localFileID })
        let service = storageAccount.map { AttachmentService(account: $0, session: accountSession) }
        for message in messages {
            guard let attachment = message.attachment else { continue }
            let id = attachment.localFileID
            guard !retained.contains(id) else { continue }
            if attachment.isImage { ChatImageThumbnails.remove(id, accountKey: storageAccountKey) }
            service?.removeStaged(attachment)
        }
    }

    func attachmentCacheDidClear() {
        MessageBubble.clearThumbnailCache()
        attachmentCacheRevision += 1
    }

    func clearChatHistory() {
        guard let account, !sending else { return }
        removeImageThumbnails(from: history)
        history.removeAll()
        persist(for: account)
    }

    @Published fileprivate private(set) var managingAccounts = false

    fileprivate var canManageAccounts: Bool {
        !managingAccounts && !loggingOut && !sending && !connecting && !voice.phase.active && !processingSharedPhotos
    }

    fileprivate func savedAccounts() throws -> [RememberedSIPLogin] {
        let current = storageAccount.map { RememberedSIPLogin(host: $0.host, port: $0.port, user: $0.user) }
        let available = try SavedSIPPassword.accountKeys().compactMap(RememberedSIPLogin.init(credentialKey:))
        var seen = Set<String>()
        let ordered = (current.map { active in available.filter { $0.credentialKey == active.credentialKey } } ?? [])
            + available
        return ordered.filter { seen.insert($0.historyKey).inserted }
    }

    fileprivate func switchAccount(to target: RememberedSIPLogin) async {
        cancelRedial()
        guard canManageAccounts else { return }
        guard SavedSIPPassword.load(for: target.credentialKey) != nil else {
            error = AppLanguage.text("找不到已保存的密码，请重新登录。")
            return
        }
        managingAccounts = true
        defer { managingAccounts = false }
        if signedIn { beginAccountSwitch() }
        history = loadHistory(key: target.historyKey)
        voice.prepareActivityLog(user: target.user, host: target.host, port: target.port)
        voice.restoreMissedCallBadge(user: target.user, host: target.host, port: target.port)
        target.store()
        rememberedLogin = target
        loadContacts(for: target.historyKey)
        let start = ContinuousClock.now
        await restoreLogin()
        let elapsed = ContinuousClock.now - start
        let milliseconds = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        voice.logActivity("ACCOUNT switch registrationElapsedMs=\(milliseconds)")
        await switchPushCleanup?.value
        switchPushCleanup = nil
    }

    private func beginAccountSwitch() {
        let previous = account ?? storageAccount
        let oldSession = accountSession
        let oldShareSession = photoShareSession
        let remoteToken = messagePushToken
        let environment = Bundle.main.object(forInfoDictionaryKey: "VoIPPushEnvironment") as? String
        syncVoIP(remove: true)
        let removal = voipSync
        accountSession = AccountSession()
        photoShareSession = ShareInbox.attachmentSession()

        loggingOut = true
        detachLocalAccount(removeShareCredentials: false)
        loggingOut = false
        switchPushCleanup = Task { [weak self] in
            guard let self else { return }
            await removal?.value
            // Finish older push requests before changing ownership of the token.
            while self.updatingMessageDevice {
                try? await Task.sleep(for: .milliseconds(25))
            }
            if let previous, let environment, AccountSession.supports(previous) {
                await self.removePushForSwitch(previous, session: oldSession,
                                               token: remoteToken, environment: environment)
            }
            async let end: Void = oldSession.end(previous)
            async let endShare: Void? = oldShareSession?.end(previous)
            _ = await (end, endShare)
        }
    }

    private func removePushForSwitch(_ account: SIPAccount, session: AccountSession,
                                     token: String?, environment: String) async {
        guard let token, ["sandbox", "production"].contains(environment) else { return }
        try? await session.updateVoIPDevice(account, token: token, environment: environment,
                                            remove: true, mutedSenders: "")
    }

    fileprivate func deleteSavedAccount(_ target: RememberedSIPLogin) async {
        guard canManageAccounts else { return }
        managingAccounts = true
        defer { managingAccounts = false }
        do {
            let matchingKeys = try SavedSIPPassword.accountKeys().compactMap(RememberedSIPLogin.init(credentialKey:))
                .filter { $0.historyKey == target.historyKey }
                .map(\.credentialKey)
            if storageAccountKey == target.historyKey {
                await logout()
                try await voice.discardActivityLog()
            }
            WebLinkCard.cancelPendingPreviews(accountKey: target.historyKey)
            let folder = try ShareInbox.accountDirectory(target.historyKey)
            do { try FileManager.default.removeItem(at: folder) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}

            let account = SIPAccount(host: target.host, port: target.port, user: target.user, password: "")
            await AccountSession().end(account)
            await ShareInbox.attachmentSession()?.end(account)

            for credential in Set(matchingKeys + [target.credentialKey]) {
                try ShareInbox.removeLegacyPassword(for: credential)
                let status = SavedSIPPassword.remove(for: credential)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
            }
            let defaults = UserDefaults.standard
            for key in defaults.dictionaryRepresentation().keys where
                key.hasPrefix("account-v2.conversation-muted.\(target.historyKey)/") {
                defaults.removeObject(forKey: key)
            }
            for key in ["account-v2.callHangUps.\(target.historyKey)",
                        "account-v2.missedCallsBadge.\(target.historyKey).seen",
                        "account-v2.missedCallsBadge.\(target.historyKey).unread",
                        "webrtc.calls.\(target.historyKey)", "webrtc.calls.\(target.historyKey).unread"] {
                defaults.removeObject(forKey: key)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func logout() async {
        cancelRedial()
        guard signedIn, !sending, !connecting else { return }
        loggingOut = true
        defer { loggingOut = false }
        retryMessageDevice = false
        syncVoIP(remove: true)
        await voipSync?.value
        await publishMessageDevice(remove: true)
        messagePushDestination = nil
        let previousAccount = account ?? storageAccount
        await photoShareSession?.end(previousAccount)
        detachLocalAccount(removeShareCredentials: true)
        await accountSession.end(previousAccount)
    }

    private func detachLocalAccount(removeShareCredentials: Bool) {
        RememberedSIPLogin.clear()
        ShareInbox.clearSession(removeCredentials: removeShareCredentials)
        badgeRetry?.cancel()
        badgeRetry = nil
        retryMessageDevice = false
        publishedMessageDevice = nil
        messagePushDestination = nil
        rememberedLogin = nil
        restoreError = nil
        stopMQTT()
        visibleConversation = nil
        voice.onUnansweredIncoming = nil
        voice.stop()
        account = nil
        history = []
        contactsData = Data()
        persistedHistoryKey = nil
        persistedHistory.removeAll()
        preparingIncomingPhotos.removeAll()
        failedIncomingPhotos.removeAll()
        MessageBubble.clearThumbnailCache()
    }
}

fileprivate struct RememberedSIPLogin: Codable {
    private static let storageKey = "rememberedSIPLogin"

    let host: String
    let port: UInt16
    let user: String

    var credentialKey: String { "\(user)@\(host.lowercased()):\(port)" }
    var historyKey: String { ShareInbox.accountKey(user: user, host: host) }

    init(host: String, port: UInt16, user: String) {
        self.host = host
        self.port = port
        self.user = user
    }

    init?(credentialKey: String) {
        let parts = credentialKey.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, SIPAccount.validUser(String(parts[0])) else { return nil }
        let endpoint = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        guard endpoint.count == 2, ServerConfiguration.validSIPHost(String(endpoint[0])),
              let port = UInt16(endpoint[1]), port > 0 else { return nil }
        self.init(host: String(endpoint[0]), port: port, user: String(parts[0]))
    }

    static func load() -> Self? {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func store() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
}

private struct LanguagePicker: View {
    @Binding var language: AppLanguage

    var body: some View {
        Picker(AppLanguage.text("应用语言"), selection: $language) {
            ForEach(AppLanguage.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .pickerStyle(.menu)
    }
}

private struct LegalLinks: View {
    @Environment(\.locale) private var locale

    private func url(_ page: String) -> URL {
        URL(string: "https://crocodile-call-policy.amazonberry.win/")!
            .appendingPathComponent(page)
            .appending(queryItems: [URLQueryItem(name: "lang", value: locale.identifier)])
    }

    var body: some View {
        Link(AppLanguage.text("用户协议"), destination: url("terms"))
        Link(AppLanguage.text("隐私政策"), destination: url("privacy"))
    }
}

private struct AgreementChoice: View {
    @Binding var agreed: Bool

    var body: some View {
        Button { agreed.toggle() } label: {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: agreed ? "checkmark.square.fill" : "square")
                    .foregroundStyle(Color.accentColor)
                Text(AppLanguage.text("我已阅读并同意用户协议和隐私政策"))
                    .font(.subheadline).foregroundStyle(.primary)
            }
        }
        .accessibilityAddTraits(agreed ? .isSelected : [])
    }
}

private struct ConsentPrompt: View {
    @ObservedObject var model: PhoneModel
    @Binding var language: AppLanguage
    let saved: RememberedSIPLogin
    @State private var agreed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(AppLanguage.text("账号 ID"), value: saved.user)
                    LanguagePicker(language: $language)
                }
                Section {
                    LegalLinks()
                    AgreementChoice(agreed: $agreed)
                }
                Section {
                    Button(AppLanguage.text("同意并继续")) {
                        Task { await model.confirmAndRestore(saved) }
                    }.disabled(!agreed || model.connecting || model.managingAccounts)
                    Button(AppLanguage.text("退出登录"), role: .destructive) {
                        Task { await model.logout() }
                    }.disabled(model.connecting || model.managingAccounts)
                }
            }
            .navigationTitle(AppLanguage.text("用户协议"))
        }
    }
}

struct Login: View {
    @ObservedObject var model: PhoneModel
    @Binding var language: AppLanguage
    @State private var configuration: ServerConfiguration
    @State private var configuring = false
    @State private var user: String
    @State private var password = ""
    @State private var askingToRemember = false
    @State private var agreedKey: String?

    init(model: PhoneModel, language: Binding<AppLanguage>) {
        self.model = model
        _language = language
        let saved = RememberedSIPLogin.load()
        var configuration = ServerConfiguration()
        if let saved {
            configuration.sipHost = saved.host
            configuration.sipPort = saved.port
        }
        _configuration = State(initialValue: ServerConfiguration.load() ?? configuration)
        _user = State(initialValue: saved?.user ?? "")
    }

    private var credentialKey: String {
        guard SIPAccount.validUser(user) else { return "" }
        return RememberedSIPLogin(host: configuration.sipHost, port: configuration.sipPort, user: user).credentialKey
    }

    private var previouslyAccepted: Bool {
        !credentialKey.isEmpty && LegalConsent.accepted(ShareInbox.accountKey(user: user, host: configuration.sipHost))
    }

    private var valid: Bool {
        !credentialKey.isEmpty && !password.isEmpty && (previouslyAccepted || agreedKey == credentialKey)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 14) {
                        Image("LoginIcon")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 76, height: 76)
                            .clipShape(.rect(cornerRadius: 18))
                            .accessibilityHidden(true)
                        Text(AppLanguage.text("CFBundleDisplayName", table: "InfoPlist"))
                            .font(.largeTitle.bold())
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .listRowBackground(Color.clear)
                }
                Section {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(AppLanguage.text("账号 ID")).font(.subheadline).foregroundStyle(.secondary)
                        TextField(AppLanguage.text("账号 ID"), text: $user)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(AppLanguage.text("密码")).font(.subheadline).foregroundStyle(.secondary)
                        SecureField(AppLanguage.text("密码"), text: $password)
                            .textContentType(.password)
                    }
                }
                Section {
                    LegalLinks()
                    if !previouslyAccepted {
                        AgreementChoice(agreed: Binding(get: { agreedKey == credentialKey },
                            set: { agreedKey = $0 ? credentialKey : nil }))
                            .disabled(credentialKey.isEmpty)
                    }
                }
                Section {
                    Button { askingToRemember = true } label: {
                        HStack(spacing: 10) {
                            if model.connecting { ProgressView().tint(.white) }
                            Text(AppLanguage.text(model.connecting ? "正在登录…" : "登录"))
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!valid || model.connecting || model.managingAccounts)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                Section {
                    Button {
                        configuring = true
                    } label: {
                        Label(AppLanguage.text("服务器配置"), systemImage: "gearshape")
                    }
                    .disabled(model.connecting)
                    LanguagePicker(language: $language)
                        .disabled(model.connecting)
                }
            }
            .frame(maxWidth: 540)
            .frame(maxWidth: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $configuring) {
                ServerConfigurationView(configuration: configuration) { updated in
                    configuration = updated
                    updated.save()
                }
            }
            .task(id: credentialKey) {
                #if DEBUG
                if credentialKey == "1006@tt.amazonberry.win:5060",
                   let initialPassword = getenv("SIP_INITIAL_PASSWORD") {
                    let initial = String(cString: initialPassword)
                    unsetenv("SIP_INITIAL_PASSWORD")
                    password = initial
                    return
                }
                #endif
                password = credentialKey.isEmpty ? "" : SavedSIPPassword.load(for: credentialKey) ?? ""
            }
            .alert(AppLanguage.text("保存密码并自动登录？"), isPresented: $askingToRemember) {
                Button(AppLanguage.text("保存并登录")) { signIn(mode: .remember) }
                Button(AppLanguage.text("仅本次登录")) { signIn(mode: .once) }
                Button(AppLanguage.text("取消"), role: .cancel) {}
            }
            .appError(model)
        }
    }

    private func signIn(mode: PhoneModel.LoginMode) {
        guard valid else { return }
        let credentials = SIPAccount(host: configuration.sipHost, port: configuration.sipPort,
                                     user: user, password: password)
        Task {
            if await model.login(host: credentials.host, port: credentials.port,
                                 user: credentials.user, password: credentials.password, mode: mode) {
                password = ""
            }
        }
    }
}

private struct ServerConfigurationView: View {
    @Environment(\.dismiss) private var dismiss
    private let configuration: ServerConfiguration
    @State private var images: String
    @State private var attachments: String
    @State private var logs: String
    let onSave: (ServerConfiguration) -> Void

    init(configuration: ServerConfiguration, onSave: @escaping (ServerConfiguration) -> Void) {
        self.configuration = configuration
        _images = State(initialValue: configuration.imageURL.absoluteString)
        _attachments = State(initialValue: configuration.attachmentURL.absoluteString)
        _logs = State(initialValue: configuration.logsURL.absoluteString)
        self.onSave = onSave
    }

    private var validated: ServerConfiguration? {
        guard let imageURL = ServerConfiguration.httpsURL(images),
              let attachmentURL = ServerConfiguration.httpsURL(attachments),
              let logsURL = ServerConfiguration.httpsURL(logs, logs: true) else { return nil }
        return ServerConfiguration(sipHost: configuration.sipHost, sipPort: configuration.sipPort, imageURL: imageURL,
                                   attachmentURL: attachmentURL, logsURL: logsURL)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    field("图片服务器地址", text: $images)
                    field("附件服务器地址", text: $attachments)
                    field("日志提交地址", text: $logs)
                }
            }
            .navigationTitle(AppLanguage.text("服务器配置"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLanguage.text("保存")) {
                        guard let validated else { return }
                        onSave(validated)
                        dismiss()
                    }
                    .disabled(validated == nil)
                }
            }
        }
    }

    private func field(_ title: String.LocalizationValue, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(AppLanguage.text(title)).font(.subheadline).foregroundStyle(.secondary)
            TextField(AppLanguage.text(title), text: text)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }
}


private enum Page: Hashable { case contacts, phone, messages, settings }

private enum HistoryDeletion: String, Identifiable {
    case chats, calls

    var id: Self { self }
    var title: String { self == .chats ? AppLanguage.text("清空聊天记录") : AppLanguage.text("清空通话记录") }
}

private struct Dashboard: View {
    @ObservedObject var model: PhoneModel
    @Binding var tab: Page
    @Binding var language: AppLanguage
    let unreadMissedCalls: Int
    @Environment(\.scenePhase) private var scenePhase
    @State private var conversations: [String] = []
    @State private var dismissedChatReminders = Set<UUID>()
    @State private var composing = false
    @State private var recipient = ""
    @State private var historyToDelete: HistoryDeletion?
    @State private var conversationToDelete: String?

    var body: some View {
        let unread = model.unreadByConversation
        let contacts = SIPContact.byRecipient(model.contactsData, account: model.account)
        return TabView(selection: $tab) {
            NavigationStack {
                ContactsPage(model: model, dial: dialContact, openMessages: openConversation)
            }.tabItem { Label(AppLanguage.text("通讯录"), systemImage: "person.crop.rectangle") }.tag(Page.contacts)

            NavigationStack {
                PhonePage(voiceCall: model.voice, isSelected: tab == .phone, contacts: contacts, openMessages: openConversation)
            }
            .tabItem { Label(AppLanguage.text("电话"), systemImage: "phone") }
            .badge(unreadMissedCalls)
            .tag(Page.phone)

            NavigationStack(path: $conversations) {
                List(recentConversations) { message in
                    Button {
                        openConversation(message.recipient)
                    } label: {
                        let unreadCount = unread[message.recipient, default: 0]
                        let contact = contacts[message.recipient]
                        HStack(spacing: 12) {
                            ContactAvatar(data: contact?.avatar, size: 36)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(contact?.displayName(fallback: message.recipient) ?? message.recipient)
                                        .font(.headline.weight(unreadCount > 0 ? .bold : .semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(message.hasKnownTime
                                         ? message.sentAt.formatted(.relative(presentation: .named).locale(AppLanguage.formattingLocale))
                                         : AppLanguage.text("时间未知"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                HStack(spacing: 8) {
                                    Group {
                                        if message.attachment == nil, let url = WebLinkCard.firstURL(in: message.text) {
                                            WebLinkSummary(url: url, accountKey: model.storageAccountKey)
                                        } else {
                                            Text(message.summary)
                                        }
                                    }
                                    .fontWeight(unreadCount > 0 ? .bold : .regular)
                                    .lineLimit(1)
                                    .foregroundStyle(.secondary)
                                    Spacer(minLength: 0)
                                    if unreadCount > 0 {
                                        Text(unreadCount.formatted())
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .frame(minWidth: 20, minHeight: 20)
                                            .background(Color.red, in: Capsule())
                                            .accessibilityLabel(AppLanguage.text("\(unreadCount) 条未读消息"))
                                    }
                                    if message.incoming != true && message.callLog == nil {
                                        DeliveryStatusIcon(state: message.delivery ?? .submitted,
                                                           pending: message.isSending, failed: message.didFailSending)
                                            .font(.caption)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            conversationToDelete = message.recipient
                        } label: {
                            Label(AppLanguage.text("删除聊天"), systemImage: "trash")
                        }
                        .disabled(model.sending || model.account == nil)
                    }
                }
                .alert(AppLanguage.text("删除聊天"), isPresented: Binding(
                    get: { conversationToDelete != nil },
                    set: { if !$0 { conversationToDelete = nil } }
                ), presenting: conversationToDelete) { recipient in
                    Button(AppLanguage.text("删除聊天"), role: .destructive) {
                        model.deleteConversation(recipient)
                    }
                    Button(AppLanguage.text("取消"), role: .cancel) {}
                } message: { _ in
                    Text(AppLanguage.text("将删除当前账号在这台设备上的对应记录，删除后无法恢复。"))
                }
                .overlay {
                    if recentConversations.isEmpty {
                        ContentUnavailableView {
                            Label(AppLanguage.text("暂无聊天记录"), systemImage: "bubble.left.and.bubble.right")
                        } actions: {
                            Button(AppLanguage.text("新建聊天")) { startConversation() }
                        }
                    }
                }
                .navigationTitle(AppLanguage.text("信息"))
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(AppLanguage.text("新建聊天"), systemImage: "square.and.pencil") { startConversation() }
                    }
                }
                .navigationDestination(for: String.self) { destination in
                    Conversation(model: model, recipient: destination, contact: contacts[destination],
                                 dial: dialContact, openMessages: openConversation,
                                 dismissedChatReminders: $dismissedChatReminders)
                        .id(destination)
                }
                .sheet(isPresented: $composing) {
                    NavigationStack {
                        Form {
                            TextField(AppLanguage.text("好友账号"), text: $recipient)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onSubmit { createConversation() }
                        }
                        .navigationTitle(AppLanguage.text("新建聊天"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(AppLanguage.text("取消")) { composing = false }
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button(AppLanguage.text("打开")) { createConversation() }.disabled(!SIPAccount.validUser(recipient))
                            }
                        }
                    }
                    .presentationDetents([.medium])
                }
            }
            .toolbar(conversations.isEmpty ? .visible : .hidden, for: .tabBar)
            .tabItem { Label(AppLanguage.text("信息"), systemImage: "message") }
            .badge(model.unreadMessageCount)
            .tag(Page.messages)

            NavigationStack {
                Form {
                    if let user = model.account?.user ?? model.rememberedLogin?.user {
                        LabeledContent(AppLanguage.text("当前账号"), value: user)
                    }
                    if model.account == nil {
                        if model.connecting {
                            ProgressView(AppLanguage.text("正在登录…"))
                        } else {
                            if let error = model.restoreError {
                                Text(error).font(.footnote).foregroundStyle(.secondary)
                            }
                            Button(AppLanguage.text("登录")) { Task { await model.restoreLogin() } }
                        }
                    }
                    NavigationLink(AppLanguage.text("账号")) {
                        SavedAccountsPage(model: model)
                    }
                    Section {
                        LanguagePicker(language: $language)
                        NavigationLink(AppLanguage.text("通知")) {
                            NotificationSettingsPage { Task { await model.publishMessageDevice() } }
                        }
                        NavigationLink(AppLanguage.text("自动回复")) {
                            AutoReplySettingsPage()
                        }
                    }
                    Section(AppLanguage.text("本机记录")) {
                        NavigationLink(AppLanguage.text("存储空间")) {
                            StorageManagementPage(model: model)
                        }
                        NavigationLink(AppLanguage.text("消息日志")) {
                            MessageLogPage(model: model)
                        }
                        Button(AppLanguage.text("清空聊天记录"), role: .destructive) { historyToDelete = .chats }
                            .disabled(model.sending)
                        Button(AppLanguage.text("清空通话记录"), role: .destructive) { historyToDelete = .calls }
                            .disabled(model.voice.phase.active)
                    }

                    Section {
                        LegalLinks()
                        Link("support@amazonberry.win", destination: URL(string: "mailto:support@amazonberry.win")!)
                        LabeledContent(AppLanguage.text("App 版本号"), value: AppBuildInfo.appVersion ?? "—")
                        LabeledContent(AppLanguage.text("编译版本号"), value: AppBuildInfo.buildRevision ?? "—")
                    }

                    Button(AppLanguage.text("退出登录"), role: .destructive) {
                        Task { await model.logout() }
                    }.disabled(model.sending || model.connecting || model.managingAccounts)
                }
                .navigationTitle(AppLanguage.text("设置"))
                .alert(item: $historyToDelete) { deletion in
                    Alert(
                        title: Text(deletion.title),
                        message: Text(AppLanguage.text("将删除当前账号在这台设备上的对应记录，删除后无法恢复。")),
                        primaryButton: .destructive(Text(AppLanguage.text("清空"))) {
                            switch deletion {
                            case .chats: model.clearChatHistory()
                            case .calls:
                                if !model.voice.phase.active { model.voice.clearRecentCalls() }
                            }
                        },
                        secondaryButton: .cancel(Text(AppLanguage.text("取消")))
                    )
                }
            }.tabItem { Label(AppLanguage.text("设置"), systemImage: "gearshape") }.tag(Page.settings)
        }
        .background { CallPresentation(voice: model.voice, contacts: contacts).frame(width: 0, height: 0) }
        .onChange(of: model.messagePushDestination, initial: true) { _, destination in
            guard let destination,
                  destination.recipient == (model.account?.user ?? model.rememberedLogin?.user) else { return }
            openConversation(destination.sender)
            model.messagePushDestination = nil
        }
        .appError(model)
    }

    private var recentConversations: [OutgoingMessage] {
        var recipients = Set<String>()
        return model.history.filter { recipients.insert($0.recipient).inserted }
    }

    private func startConversation() {
        recipient = ""
        composing = true
    }

    private func createConversation() {
        guard SIPAccount.validUser(recipient) else { return }
        composing = false
        openConversation(recipient)
    }

    private func dialContact(_ number: String) {
        guard model.voice.phase == .idle, VoiceCall.canDial(number) else { return }
        model.voice.dial(number)
    }

    private func openConversation(_ number: String) {
        conversations = [number]
        tab = .messages
        if scenePhase == .active { model.showConversation(number) }
    }
}

private struct SavedAccountsPage: View {
    @ObservedObject var model: PhoneModel
    @State private var accounts: [RememberedSIPLogin] = []
    @State private var accountToDelete: RememberedSIPLogin?

    var body: some View {
        List {
            if accounts.isEmpty {
                ContentUnavailableView(AppLanguage.text("暂无已保存的账号"), systemImage: "person.crop.circle")
            }
            ForEach(accounts, id: \.historyKey) { account in
                let current = model.storageAccountKey == account.historyKey
                HStack(spacing: 12) {
                    Text(account.user).font(.headline)
                    Spacer()
                    if current {
                        Text(AppLanguage.text("当前账号")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button(AppLanguage.text("切换")) { Task { await model.switchAccount(to: account) } }
                            .buttonStyle(.bordered)
                            .disabled(!model.canManageAccounts)
                    }
                    Button(role: .destructive) { accountToDelete = account } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(AppLanguage.text("删除账号及本机记录"))
                    .disabled(!model.canManageAccounts)
                }
            }
            Button(AppLanguage.text("登录其他账号")) { Task { await model.logout() } }
                .disabled(!model.canManageAccounts)
        }
        .navigationTitle(AppLanguage.text("账号"))
        .task { refresh() }
        .alert(AppLanguage.text("删除账号及本机记录"), isPresented: Binding(
            get: { accountToDelete != nil },
            set: { if !$0 { accountToDelete = nil } }
        ), presenting: accountToDelete) { account in
            Button(AppLanguage.text("删除"), role: .destructive) {
                Task {
                    await model.deleteSavedAccount(account)
                    refresh()
                }
            }
            Button(AppLanguage.text("取消"), role: .cancel) {}
        } message: { account in
            Text("\(account.user)\n" + AppLanguage.text("将清空此账号的本机聊天、联系人、通话、附件、日志和已保存的密码。此操作无法恢复。"))
        }
    }

    private func refresh() {
        do { accounts = try model.savedAccounts() }
        catch { model.error = error.localizedDescription }
    }
}

private struct MessageLogPage: View {
    @ObservedObject var model: PhoneModel
    @State private var days: [String] = []
    @State private var selection = Set<String>()
    @State private var selecting = false
    @State private var preparing = false
    @State private var copied = false
    @State private var actionError: String?
    @State private var diagnosticReport: DiagnosticReport?

    var body: some View {
        List(days, id: \.self) { day in
            if selecting {
                Button {
                    if !selection.insert(day).inserted { selection.remove(day) }
                } label: {
                    HStack {
                        Image(systemName: selection.contains(day) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selection.contains(day) ? Color.accentColor : .secondary)
                        Text(day).foregroundStyle(.primary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection.contains(day) ? [.isSelected] : [])
            } else if let log = model.voice.activityLog {
                NavigationLink {
                    MessageLogDayPage(day: day, log: log)
                } label: {
                    Text(day)
                }
            }
        }
        .overlay {
            if days.isEmpty {
                ContentUnavailableView(AppLanguage.text("暂无消息日志"), systemImage: "doc.text")
            }
        }
        .navigationTitle(AppLanguage.text("消息日志"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(AppLanguage.text(selecting ? "取消" : "选择")) {
                    selecting.toggle()
                    selection = []
                }
                .disabled(days.isEmpty || preparing)

                if !selecting {
                    Menu {
                        Button(AppLanguage.text(copied ? "已复制" : "复制全部"), systemImage: "doc.on.doc") {
                            Task {
                                do {
                                    let entries = try await model.voice.activityLog?.read() ?? []
                                    UIPasteboard.general.string = entries.map(\.text).joined()
                                    copied = true
                                } catch { actionError = error.localizedDescription }
                            }
                        }
                        Button(AppLanguage.text("清空全部"), systemImage: "trash", role: .destructive) {
                            Task {
                                do {
                                    try await model.clearActivityLog()
                                    days = []
                                    selection = []
                                    copied = false
                                } catch { actionError = error.localizedDescription }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .disabled(days.isEmpty)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack {
                    Spacer()
                    if preparing { ProgressView() }
                    Button(AppLanguage.text("提交诊断日志")) {
                        Task { await prepareReport() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selection.isEmpty || preparing)
                }
                .padding()
                .background(.bar)
            }
        }
        .sheet(isPresented: Binding(
            get: { diagnosticReport != nil }, set: { if !$0 { diagnosticReport = nil } }
        )) {
            if let diagnosticReport { DiagnosticUploadView(report: diagnosticReport, model: model) }
        }
        .alert(AppLanguage.text("消息日志"), isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button(AppLanguage.text("好"), role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .task(id: model.account?.identity) {
            days = []
            selection = []
            selecting = false
            while !Task.isCancelled {
                if let available = try? await model.voice.activityLog?.days(), !Task.isCancelled,
                   available != days {
                    days = available
                    selection.formIntersection(available)
                    if available.isEmpty { selecting = false }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func prepareReport() async {
        guard !preparing, !selection.isEmpty, let log = model.voice.activityLog else { return }
        let selected = selection
        preparing = true
        defer { preparing = false }
        do {
            let entries = try await log.read(days: selected)
            let report = await Task.detached(priority: .userInitiated) { DiagnosticReport(days: entries) }.value
            diagnosticReport = report
        } catch { actionError = error.localizedDescription }
    }
}

private struct MessageLogDayPage: View {
    let day: String
    let log: SIPActivityLog
    @State private var pages: [SIPActivityLog.Page] = []
    @State private var loading = true
    @State private var copying = false
    @State private var copied = false
    @State private var error: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if let offset = pages.first?.previousOffset {
                        Button(AppLanguage.text("加载更早记录")) {
                            loading = true
                            Task {
                                await load(before: offset)
                                if let page = pages.first { proxy.scrollTo(page.id, anchor: .top) }
                            }
                        }
                        .disabled(loading)
                    }
                    ForEach(pages) { page in
                        ForEach(page.lines.indices, id: \.self) { index in
                            let line = Text(verbatim: page.lines[index])
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if index == 0 { line.id(page.id) }
                            else { line }
                        }
                    }
                }
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .padding()
            }
            .defaultScrollAnchor(.bottom)
        }
        .overlay {
            if pages.isEmpty {
                if loading { ProgressView() }
                else if error == nil {
                    ContentUnavailableView(AppLanguage.text("暂无消息日志"), systemImage: "doc.text")
                }
            }
        }
        .navigationTitle(day)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(AppLanguage.text(copied ? "已复制" : "复制全部")) {
                    copying = true
                    Task {
                        defer { copying = false }
                        do {
                            UIPasteboard.general.string = try await log.read(days: [day]).first?.text ?? ""
                            copied = true
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .disabled(pages.isEmpty || copying)
            }
        }
        .alert(AppLanguage.text("消息日志"), isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .task {
            if pages.isEmpty {
                loading = true
                await load(before: nil)
            }
        }
    }

    private func load(before offset: UInt64?) async {
        defer { loading = false }
        do {
            if let page = try await log.page(day: day, before: offset), !Task.isCancelled {
                pages.insert(page, at: 0)
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct PhonePage: View {
    @ObservedObject var voiceCall: VoiceCall
    let isSelected: Bool
    let contacts: [String: SIPContact]
    let openMessages: (String) -> Void
    @State private var showingDialPad = false
    @State private var selectedNumber: String?
    @Environment(\.scenePhase) private var scenePhase

    private var isHistoryVisible: Bool {
        isSelected && scenePhase == .active && selectedNumber == nil && !showingDialPad
    }

    var body: some View {
        List(voiceCall.recentCalls) { call in
            let contact = contacts[call.number]
            HStack(spacing: 12) {
                Button {
                    selectedNumber = call.number
                } label: {
                    HStack(spacing: 12) {
                        ContactAvatar(data: contact?.avatar, size: 38)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(contact?.displayName(fallback: call.number) ?? call.number)
                                    .font(.headline)
                                    .lineLimit(1)
                                if let contact, !contact.name.isEmpty, contact.name != call.number {
                                    Text(call.number).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            CallTimeLabel(call: call)
                        }
                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(AppLanguage.text("打开通话详情"))

                Button {
                    dial(call.number)
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .background(.tint.opacity(0.12), in: Circle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(AppLanguage.text("回拨 \(call.number)"))
                .disabled(voiceCall.phase != .idle || !VoiceCall.canDial(call.number))
            }
            .padding(.vertical, 4)
            .modifier(CallDeletionMenu(voiceCall: voiceCall, call: call))
        }
        .overlay {
            if voiceCall.recentCalls.isEmpty {
                ContentUnavailableView(AppLanguage.text("暂无通话记录"), systemImage: "phone")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Spacer()
                Button {
                    showingDialPad = true
                } label: {
                    Image(systemName: "circle.grid.3x3.fill")
                        .font(.title2.weight(.semibold))
                        .frame(width: 54, height: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .accessibilityLabel(AppLanguage.text("打开拨号键盘"))
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        }
        .navigationTitle(AppLanguage.text("电话"))
        .navigationDestination(item: $selectedNumber) { number in
            CallDetails(
                voiceCall: voiceCall,
                number: number,
                contact: contacts[number],
                dial: { dial(number) },
                openMessages: { openMessages(number) }
            )
        }
        .onChange(of: isHistoryVisible, initial: true) { _, visible in
            if visible { voiceCall.markMissedCallsSeen(in: voiceCall.recentCalls) }
        }
        .onReceive(voiceCall.$recentCalls) { calls in
            if isHistoryVisible { voiceCall.markMissedCallsSeen(in: calls) }
        }
        .sheet(isPresented: $showingDialPad) {
            NavigationStack { DialPad(voiceCall: voiceCall) }
        }
    }

    private func dial(_ number: String) {
        guard voiceCall.phase == .idle, VoiceCall.canDial(number) else { return }
        voiceCall.dial(number)
    }
}

private struct CallHistoryArrow: View {
    let arrow: RecentCall.HistoryArrow
    @ScaledMetric(relativeTo: .caption) private var size = 14.0

    var body: some View {
        Group {
            switch arrow {
            case .incoming:
                Image(systemName: "arrow.down.left").foregroundStyle(.green)
            case .outgoing:
                Image(systemName: "arrow.up.right").foregroundStyle(.blue)
            case .incomingUnconnected:
                Image(systemName: "arrow.down.left").foregroundStyle(.red)
            case .outgoingUnconnected:
                Image(systemName: "arrow.up.right").foregroundStyle(.red)
            case .incomingHungUp, .outgoingHungUp:
                FoldedCallArrow()
                    .stroke(.red, style: StrokeStyle(lineWidth: size * 0.13, lineCap: .round, lineJoin: .round))
                    .rotationEffect(.degrees(arrow == .incomingHungUp ? 180 : 0))
            }
        }
        .fontWeight(.semibold)
        .frame(width: size, height: size)
    }
}

private struct FoldedCallArrow: Shape {
    func path(in rect: CGRect) -> Path {
        let left = rect.width * 0.12
        let right = rect.width * 0.88
        let top = rect.height * 0.30
        let bottom = rect.height * 0.70
        let arrowhead = rect.width * 0.28
        return Path { path in
            path.move(to: CGPoint(x: left, y: bottom))
            path.addLine(to: CGPoint(x: rect.midX, y: top))
            path.addLine(to: CGPoint(x: right, y: bottom))
            path.move(to: CGPoint(x: right - arrowhead, y: bottom))
            path.addLine(to: CGPoint(x: right, y: bottom))
            path.addLine(to: CGPoint(x: right, y: bottom - arrowhead))
        }
    }
}

private struct CallTimeLabel: View {
    let call: RecentCall

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            CallHistoryArrow(arrow: call.historyArrow)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(call.direction)
            Text(call.startedAt.shortCommunicationTime)
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
        .accessibilityValue(call.connectionStatusLabel)
    }
}

private struct CallDeletionMenu: ViewModifier {
    let voiceCall: VoiceCall
    let call: RecentCall

    func body(content: Content) -> some View {
        content.contextMenu {
            Button(role: .destructive) {
                voiceCall.deleteRecentCall(call.id)
            } label: {
                Label(AppLanguage.text("删除通话记录"), systemImage: "trash")
            }
        }
    }
}

private struct CallDetails: View {
    @ObservedObject var voiceCall: VoiceCall
    let number: String
    let contact: SIPContact?
    let dial: () -> Void
    let openMessages: () -> Void

    private var calls: [RecentCall] { voiceCall.recentCalls.filter { $0.number == number } }

    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    ContactAvatar(data: contact?.avatar, size: 64)
                    Text(contact?.displayName(fallback: number) ?? number)
                        .font(.title2.weight(.semibold))
                    if let contact, !contact.name.isEmpty, contact.name != number {
                        Text(number).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)

                HStack(spacing: 12) {
                    Button(action: dial) {
                        Label(AppLanguage.text("通话"), systemImage: "phone")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .disabled(voiceCall.phase != .idle || !VoiceCall.canDial(number))

                    Button(action: openMessages) {
                        Label(AppLanguage.text("信息"), systemImage: "message")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .disabled(!SIPAccount.validUser(number))
                }
                .buttonStyle(.bordered)
            }

            if let contact, !contact.company.isEmpty || !contact.title.isEmpty || !contact.notes.isEmpty {
                Section(AppLanguage.text("好友资料")) {
                    if !contact.company.isEmpty { LabeledContent(AppLanguage.text("公司"), value: contact.company) }
                    if !contact.title.isEmpty { LabeledContent(AppLanguage.text("职位"), value: contact.title) }
                    if !contact.notes.isEmpty { LabeledContent(AppLanguage.text("备注"), value: contact.notes) }
                }
            }

            Section(AppLanguage.text("通话记录")) {
                ForEach(calls) { call in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(call.direction).font(.headline)
                            CallTimeLabel(call: call)
                        }
                        Spacer()
                        if call.connected {
                            Text(durationLabel(for: call))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(call.connectionStatusLabel)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .modifier(CallDeletionMenu(voiceCall: voiceCall, call: call))
                }
            }
        }
        .navigationTitle(AppLanguage.text("号码详情"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func durationLabel(for call: RecentCall) -> String {
        Duration.seconds(call.duration)
            .formatted(.time(pattern: call.duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

private struct DialPad: View {
    @ObservedObject var voiceCall: VoiceCall
    @Environment(\.dismiss) private var dismiss
    @State private var number = ""

    private let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)

    var body: some View {
        ScrollView {
            keypad.frame(maxWidth: 340).padding(24).frame(maxWidth: .infinity)
        }
        .navigationTitle(AppLanguage.text("拨号键盘"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(AppLanguage.text("关闭")) { dismiss() }
            }
        }
        .onChange(of: voiceCall.phase) { _, phase in
            if phase.active { dismiss() }
        }
    }

    private var keypad: some View {
        VStack(spacing: 20) {
            Text(number.isEmpty ? AppLanguage.text("输入账号") : number)
                .font(number.isEmpty ? .title2 : .system(size: 40, weight: .medium, design: .monospaced))
                .foregroundStyle(number.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity, minHeight: 52)
                .accessibilityLabel(AppLanguage.text("账号 ID"))
                .accessibilityValue(number.isEmpty ? AppLanguage.text("未输入") : number)

            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(keys, id: \.self) { key in
                    Button {
                        if number.count < 32 { number.append(key) }
                    } label: {
                        Text(key)
                            .font(.system(size: 28, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 58)
                            .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(number.count >= 32)
                }
            }

            HStack(spacing: 12) {
                Button(action: call) {
                    Label(AppLanguage.text("拨号"), systemImage: "phone.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(number.isEmpty || voiceCall.phase != .idle)

                Button {
                    if !number.isEmpty { number.removeLast() }
                } label: {
                    Image(systemName: "delete.left")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(AppLanguage.text("删除末位"))
                .disabled(number.isEmpty)
            }

        }
    }

    private func call() {
        let destination = number
        voiceCall.dial(destination)
    }
}

// A non-key scene window keeps call controls above sheets without taking over text input.
private struct CallPresentation: UIViewRepresentable {
    @ObservedObject var voice: VoiceCall
    let contacts: [String: SIPContact]
    @Environment(\.locale) var locale

    private var shouldShowControls: Bool {
        // CallKit owns the answer and decline controls until the user accepts.
        if voice.phase == .incoming && voice.hasSystemCall { return false }
        return voice.phase != .idle || voice.error != nil
    }

    final class Anchor: UIView {
        weak var attachedScene: UIWindowScene?
        var overlay: CallWindow?
        var content: CallPresentation?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { attachedScene = window.windowScene }
            refresh()
        }

        func refresh() {
            guard let content, content.shouldShowControls else {
                overlay?.isHidden = true
                overlay = nil
                return
            }
            if overlay == nil, let scene = attachedScene {
                window?.endEditing(true)
                let call = CallWindow(windowScene: scene)
                call.windowLevel = .normal + 1
                call.backgroundColor = .clear
                call.rootViewController = CallContainer()
                overlay = call
            }
            (overlay?.rootViewController as? CallContainer)?.update(content)
            overlay?.isHidden = false
        }
    }

    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) {
        view.content = self
        view.refresh()
    }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.content = nil
        view.refresh()
    }

    final class CallWindow: UIWindow {
        override var canBecomeKey: Bool { false }
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            if let controller = rootViewController as? CallContainer,
               !controller.host.view.frame.contains(controller.view.convert(point, from: self)) { return nil }
            return super.hitTest(point, with: event)
        }
    }

    final class CallContainer: UIViewController {
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        private var content: CallPresentation?
        private var compact = false
        private var position: CGPoint?
        private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(moveBar))

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            addChild(host)
            host.view.backgroundColor = .clear
            view.addSubview(host.view)
            host.didMove(toParent: self)
            host.view.addGestureRecognizer(pan)
        }

        func update(_ value: CallPresentation) {
            content = value
            if !value.voice.phase.active { compact = false }
            render()
        }

        private func render() {
            guard let content else { return }
            loadViewIfNeeded()
            let voice = content.voice
            pan.isEnabled = compact
            view.accessibilityViewIsModal = !compact
            if compact {
                host.rootView = AnyView(CallBar(voice: voice) { [weak self] in
                    self?.view.window?.windowScene?.keyWindow?.endEditing(true)
                    self?.compact = false
                    self?.render()
                }.environment(\.locale, content.locale))
            } else {
                host.rootView = AnyView(NavigationStack {
                    ScrollView {
                        CallControls(voiceCall: voice, contacts: content.contacts) { voice.reset() }
                            .frame(maxWidth: .infinity)
                    }
                    .navigationTitle(AppLanguage.text("语音通话"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if voice.phase.active {
                            ToolbarItem(placement: .topBarLeading) {
                                Button { [weak self] in
                                    self?.compact = true
                                    self?.render()
                                } label: { Image(systemName: "chevron.down") }
                                .accessibilityLabel(AppLanguage.text("最小化通话"))
                            }
                        }
                    }
                }.environment(\.locale, content.locale))
            }
            view.setNeedsLayout()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            guard compact else { host.view.frame = view.bounds; return }
            let area = view.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 10, dy: 6)
            let origin = position ?? CGPoint(x: area.maxX - 128, y: area.minY + 50)
            host.view.frame = CGRect(x: max(area.minX, min(origin.x, area.maxX - 128)),
                                     y: max(area.minY, min(origin.y, area.maxY - 48)),
                                     width: 128, height: 48)
        }

        @objc private func moveBar(_ gesture: UIPanGestureRecognizer) {
            let delta = gesture.translation(in: view)
            position = CGPoint(x: host.view.frame.minX + delta.x, y: host.view.frame.minY + delta.y)
            gesture.setTranslation(.zero, in: view)
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }
}

private struct CallBar: View {
    @ObservedObject var voice: VoiceCall
    let restore: () -> Void

    var body: some View {
        Button(action: restore) {
            HStack(spacing: 6) {
                Image(systemName: voice.muted ? "mic.slash.fill" : "phone.fill")
                if voice.phase == .connected {
                    VStack(spacing: 0) {
                        Text(voice.phase.label)
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let seconds = voice.connectedSeconds
                            Text(Duration.seconds(seconds), format: .time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond(padMinuteToLength: 2)))
                                .monospacedDigit()
                        }
                    }
                    .font(.caption.bold())
                } else {
                    Text(voice.phase.label)
                }
            }
            .font(.subheadline.bold())
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.02, green: 0.47, blue: 0.29), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLanguage.text("返回通话"))
        .accessibilityValue(voice.phase.label)
    }
}

private struct CallControls: View {
    @ObservedObject var voiceCall: VoiceCall
    let contacts: [String: SIPContact]
    let close: () -> Void

    var body: some View {
        let contact = contacts[voiceCall.number]
        VStack(spacing: 24) {
            if let contact { ContactAvatar(data: contact.avatar, size: 64) }
            Text(contact?.displayName(fallback: voiceCall.number) ?? voiceCall.number)
                .font(.system(size: 40, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            if let contact, contact.displayName(fallback: voiceCall.number) != voiceCall.number {
                Text(voiceCall.number).foregroundStyle(.secondary)
            }
            VStack(spacing: 8) {
                Text(voiceCall.phase.label).foregroundStyle(.secondary)
                if voiceCall.phase == .connected {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        durationText(voiceCall.connectedSeconds)
                    }
                } else if let seconds = voiceCall.endedConnectedSeconds {
                    durationText(seconds)
                }
            }
            if voiceCall.phase == .incoming {
                HStack(spacing: 20) {
                    Button(AppLanguage.text("拒接"), systemImage: "phone.down.fill") { voiceCall.hangUp() }
                        .buttonStyle(.borderedProminent).tint(.red)
                    Button(AppLanguage.text("接听"), systemImage: "phone.fill") { Task { await voiceCall.answer() } }
                        .buttonStyle(.borderedProminent).tint(.green)
                }
            } else if voiceCall.phase.active {
                HStack(spacing: 24) {
                    Button(voiceCall.muted ? AppLanguage.text("取消静音") : AppLanguage.text("静音"),
                           systemImage: voiceCall.muted ? "mic.slash.fill" : "mic") {
                        voiceCall.toggleMute()
                    }
                    Button(voiceCall.speaker ? AppLanguage.text("关闭扬声器") : AppLanguage.text("扬声器"),
                           systemImage: voiceCall.speaker ? "speaker.wave.3.fill" : "speaker.wave.2") {
                        voiceCall.toggleSpeaker()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(voiceCall.phase != .connected)
                Button(AppLanguage.text("挂断"), systemImage: "phone.down.fill") { voiceCall.hangUp() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(voiceCall.phase == .ending)
            } else {
                Button(AppLanguage.text("关闭"), action: close).buttonStyle(.borderedProminent)
            }
            if let error = voiceCall.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(24)
    }

    private func durationText(_ seconds: Int64) -> some View {
        let style = Duration.TimeFormatStyle(
            pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond(padMinuteToLength: 2),
            locale: AppLanguage.formattingLocale
        )
        return Text(Duration.seconds(seconds), format: style)
            .font(.title2.monospacedDigit())
    }
}

struct DraftMedia {
    let name: String
    let kind: MediaKind
    let data: Data
    var videoFile: VideoFile? = nil

    final class VideoFile {
        let url: URL
        private let temporaryFolder: URL?

        init(_ source: URL, copy: Bool) throws {
            if copy {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let destination = folder.appendingPathComponent(source.lastPathComponent)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                do {
                    try FileManager.default.copyItem(at: source, to: destination)
                    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                          ofItemAtPath: destination.path)
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
                temporaryFolder = folder
                url = destination
            } else {
                temporaryFolder = nil
                url = source
            }
        }

        deinit {
            if let temporaryFolder { try? FileManager.default.removeItem(at: temporaryFolder) }
        }
    }

    static func read(_ url: URL, kind: MediaKind, name: String, copyVideo: Bool = true) throws -> DraftMedia {
        let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        let isVideo = kind == .file && ShareInbox.isVideo(named: name)
        let limit = isVideo ? ShareInbox.maxVideoBytes : AttachmentService.maxSize
        guard metadata.isRegularFile == true, let size = metadata.fileSize, (1...limit).contains(size) else {
            throw isVideo ? AttachmentError.videoSize : AttachmentError.size
        }
        if isVideo {
            return DraftMedia(name: name, kind: kind, data: Data(), videoFile: try VideoFile(url, copy: copyVideo))
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= limit else { throw AttachmentError.size }
        return DraftMedia(name: name, kind: kind, data: data)
    }
}

@MainActor
private final class ChatInputHandle {
    weak var view: ChatInputView?
}

private struct ChatInput: UIViewRepresentable {
    let handle: ChatInputHandle
    @Binding var draft: String
    @Binding var focused: Bool
    let placeholder: String

    func makeUIView(context: Context) -> ChatInputView {
        let view = ChatInputView()
        handle.view = view
        return view
    }

    func updateUIView(_ view: ChatInputView, context: Context) {
        view.onChange = { draft = $0 }
        view.onFocus = { if focused != $0 { focused = $0 } }
        view.editor.accessibilityLabel = placeholder
        // Respect active IME composition. Emoji insertion and failed-send recovery
        // are the only external draft changes while the editor is mounted.
        if view.editor.markedTextRange == nil, view.editor.text != draft {
            view.editor.text = draft
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatInputView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let editor = uiView.editor
        let line = ceil((editor.font ?? UIFont.preferredFont(forTextStyle: .body)).lineHeight)
        let height = editor.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)).height
        let padding = editor.textContainerInset.top + editor.textContainerInset.bottom
        return CGSize(width: width, height: max(48, min(line * 5 + padding, max(line + padding, ceil(height)))))
    }

    static func dismantleUIView(_ view: ChatInputView, coordinator: ()) {
        view.editor.delegate = nil
        view.onChange = nil
        view.onFocus = nil
    }
}

@MainActor
private final class ChatInputView: UIView, UITextViewDelegate {
    static let contentInsets = UIEdgeInsets(top: 12, left: 14, bottom: 12, right: 0)
    private(set) var editor = UITextView()
    var onChange: ((String) -> Void)?
    var onFocus: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        install(editor)
    }

    required init?(coder: NSCoder) { nil }

    private func install(_ input: UITextView) {
        input.frame = bounds
        input.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        input.backgroundColor = .clear
        input.font = .preferredFont(forTextStyle: .body)
        input.adjustsFontForContentSizeCategory = true
        // Keep the whole visible text area tappable, including the space around the first line.
        input.textContainerInset = Self.contentInsets
        input.textContainer.lineFragmentPadding = 0
        input.showsVerticalScrollIndicator = false
        input.delegate = self
        addSubview(input)
    }

    // Move directly to the real editor for the next message. Never hand focus
    // back to the old input, including when MQTT finishes or dictation finalizes.
    func advance() -> String {
        let previous = editor
        let active = previous.isFirstResponder
        let next = UITextView()
        next.accessibilityLabel = previous.accessibilityLabel
        previous.delegate = nil
        editor = next
        install(next)
        if active && !next.becomeFirstResponder() {
            // If UIKit refuses a transfer, keep the visible keyboard and avoid
            // scheduling any focus change that could interrupt the next utterance.
            next.removeFromSuperview()
            editor = previous
            previous.text = ""
            previous.delegate = self
            return "changed"
        }
        previous.removeFromSuperview()
        return "replaced"
    }

    func textViewDidChange(_ textView: UITextView) {
        guard textView === editor else { return }
        onChange?(textView.text ?? "")
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        if textView === editor { onFocus?(true) }
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        if textView === editor { onFocus?(false) }
    }
}

struct Conversation: View {
    @ObservedObject var model: PhoneModel
    let recipient: String
    let contact: SIPContact?
    let dial: (String) -> Void
    let openMessages: (String) -> Void
    @Binding var dismissedChatReminders: Set<UUID>
    @State private var showingContactEditor = false
    @State private var showingConversationSettings = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = ""
    @State private var conversationWidth: CGFloat = 0
    @State private var composerFocused = false
    @State private var chatInput = ChatInputHandle()
    @State private var submittingDraft = false
    @State private var lastComposerSend: (id: UUID, time: ContinuousClock.Instant)?
    @State private var scrollRequest: ConversationScrollRequest?
    @State private var historyBoundary: ConversationHistoryPage.Boundary?
    @State private var showingEmoji = false
    @State private var importingFile = false
    @State private var choosingPhoto = false
    @State private var pickedMedia: [LibraryMediaSelection] = []
    @State private var pickedOriginal = false
    @State private var showingCamera = false
    @State private var openingCamera = false
    @State private var pendingMedia: DraftMedia?
    @State private var attachmentPreview: URL?
    @State private var messageToForward: OutgoingMessage?
    @State private var draftQuote: ChatQuote?
    @State private var quoteHighlight: QuoteHighlight?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct QuoteHighlight: Equatable, Identifiable {
        let id = UUID()
        let messageID: UUID
    }
    @State private var showLatestShortcut = false
    @State private var quoteUnavailable = false
    @State private var messageToDelete: OutgoingMessage?
    @State private var gallery: ChatImageGallery.Selection?
    @State private var voicePlayback = ChatVoicePlayback()
    @State private var loadingMedia = false
    @State private var recordingTask: Task<Void, Never>?
    @State private var startingRecorder = false
    @StateObject private var recorder = VoiceRecorder()

    private let emoji = ["😀", "😂", "😊", "😍", "🤔", "😢", "😅", "👍", "👏", "🙏", "❤️", "🎉", "👋", "👌", "🔥", "✅"]

    var body: some View {
        let conversationName = contact?.displayName(fallback: recipient) ?? recipient
        let otherUnread = model.history.lazy.filter { $0.recipient != recipient && $0.isUnread }
        let avatarLimit = reminderAvatarLimit(for: conversationName)
        var unreadSenders: [String] = []
        if avatarLimit > 0 {
            for message in otherUnread where !dismissedChatReminders.contains(message.id) {
                if !unreadSenders.contains(message.recipient) { unreadSenders.append(message.recipient) }
                if unreadSenders.count == avatarLimit { break }
            }
        }
        let newest = model.history.lazy.filter { $0.recipient == recipient }
        let page = ConversationHistoryPage(history: model.history, recipient: recipient, through: historyBoundary)
        let messages = page.messages
        let quoteReferences = Set((messages.compactMap { $0.quote?.sourceID } + [draftQuote?.sourceID].compactMap { $0 })
            .compactMap(ChatQuote.validReference))
        let quoteSources = quoteReferences.isEmpty ? [:] : Dictionary(newest.compactMap { message -> (String, OutgoingMessage)? in
            guard let id = message.cpimID.flatMap(ChatQuote.validReference),
                  quoteReferences.contains(id) else { return nil }
            return (id, message)
        }, uniquingKeysWith: { first, _ in first })
        let localContacts = quoteReferences.isEmpty && unreadSenders.isEmpty
            ? [:] : SIPContact.byRecipient(model.contactsData, account: model.account)
        let rows = messages.filter { $0.attachment?.pixelSize != nil || !model.preparingIncomingPhotos.contains($0.id) }.map { message in
            let quoteSource = message.quote?.sourceID.flatMap { quoteSources[$0] }
            return ConversationRow(message: message, quoteSource: quoteSource,
                                   quoteSender: quotedSender(for: quoteSource, contacts: localContacts),
                                   highlighted: quoteHighlight?.messageID == message.id,
                                   photoFailed: message.attachment?.pixelSize == nil && model.failedIncomingPhotos.contains(message.id),
                                   photoPreparing: model.preparingIncomingPhotos.contains(message.id))
        }
        return Group {
            if rows.isEmpty {
                ContentUnavailableView(AppLanguage.text("暂无聊天记录"), systemImage: "message")
            } else {
                ConversationList(rows: rows, request: scrollRequest, reduceMotion: reduceMotion,
                                 imageSize: { imageSize(for: $0) }, reachedLatest: {
                    showLatestShortcut = false
                }, hasEarlierMessages: page.next != nil, loadEarlier: { [historyBoundary] in
                    // A queued callback from an older render must never undo a quote jump or a later page.
                    guard self.historyBoundary == historyBoundary, let next = page.next else { return }
                    self.historyBoundary = next
                }) { row, size in
                    if row.photoFailed {
                        Button {
                            model.prepareIncomingPhoto(row.message)
                        } label: {
                            Label(row.message.attachment?.name ?? AppLanguage.text("图片"), systemImage: "arrow.clockwise")
                                .lineLimit(1)
                                .padding(12)
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        MessageBubble(model: model, message: row.message, playback: voicePlayback,
                                      quoteSource: row.quoteSource, quoteSender: row.quoteSender,
                                      imageDisplaySize: size, photoPreparing: row.photoPreparing, preview: $attachmentPreview, quoteMessage: {
                            guard model.account != nil, let id = row.message.cpimID.flatMap(MQTTMessage.reference) else { return }
                            draftQuote = ChatQuote(summary: row.message.summary, sourceID: id)
                            chatInput.view?.editor.becomeFirstResponder()
                        }, jumpToQuote: {
                            jumpToOriginal(of: row.message)
                        }, forward: {
                            messageToForward = row.message
                        }, resend: {
                            resend(row.message)
                        }, delete: {
                            messageToDelete = row.message
                        }) { thumbnail in
                            let galleryMedia = model.history.filter { $0.recipient == recipient && $0.hasVisualPreview }
                            setGallery(ChatImageGallery.Selection(id: row.message.id, media: Array(galleryMedia.reversed()),
                                                                  thumbnail: thumbnail))
                        }
                        .background(Color.accentColor.opacity(row.highlighted ? 0.24 : 0),
                                    in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showLatestShortcut {
                Button(action: returnToLatestMessage) {
                    Image(systemName: "arrow.down")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLanguage.text("返回最新消息"))
                .padding(12)
            }
        }
        .task(id: quoteHighlight?.id) {
            guard quoteHighlight != nil else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            quoteHighlight = nil
        }
        .onChange(of: composerFocused) { _, focused in
            model.voice.logActivity("COMPOSER focus=\(focused)")
            if focused { returnToLatestMessage() }
            else { model.stopComposing() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            if composerFocused {
                model.voice.logActivity("COMPOSER keyboard=shown")
                returnToLatestMessage()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            model.voice.logActivity("COMPOSER keyboard=hidden")
        }
        .quickLookPreview($attachmentPreview)
        .fullScreenCover(item: $gallery) { selection in
            ChatImageGallery(model: model, selection: selection,
                             peerName: contact?.displayName(fallback: recipient) ?? recipient) {
                setGallery(nil)
            }
        }
        .onReceive(model.voice.$phase) { phase in
            if phase.active {
                voicePlayback.stop(deactivate: false)
                recordingTask?.cancel()
                if let file = recorder.stop(deactivate: false) { try? FileManager.default.removeItem(at: file) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if showingEmoji {
                    ScrollView(.horizontal) {
                        HStack(spacing: 4) {
                            ForEach(emoji, id: \.self) { symbol in
                                Button {
                                    draft.append(symbol)
                                } label: {
                                    Text(symbol)
                                        .font(.title2)
                                        .frame(width: 44, height: 44)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }
                    .scrollIndicators(.hidden)
                }
                if let draftQuote {
                    HStack {
                        let source = draftQuote.sourceID.flatMap { quoteSources[$0] }
                        ChatQuoteLabel(quote: draftQuote, source: source,
                                       sender: quotedSender(for: source, contacts: localContacts),
                                       service: model.attachmentService)
                        Spacer()
                        Button(AppLanguage.text("取消引用"), systemImage: "xmark.circle.fill") {
                            self.draftQuote = nil
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                }
                if let media = pendingMedia {
                    HStack {
                        Label(media.name, systemImage: ShareInbox.isVideo(named: media.name) ? "play.rectangle" : media.kind.icon)
                            .lineLimit(1)
                        Spacer()
                        Button(AppLanguage.text("移除附件"), systemImage: "xmark.circle.fill") {
                            pendingMedia = nil
                        }
                        .labelStyle(.iconOnly)
                        .disabled(submittingDraft)
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                }
                HStack(alignment: .bottom, spacing: 4) {
                    if recorder.recording {
                        Button(role: .cancel) {
                            if let url = recorder.stop() { try? FileManager.default.removeItem(at: url) }
                        } label: {
                            Image(systemName: "xmark.circle.fill").font(.title2).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(AppLanguage.text("取消"))
                        HStack(spacing: 8) {
                            Circle().fill(.red).frame(width: 8, height: 8)
                            HStack(spacing: 3) {
                                ForEach(recorder.levels.indices, id: \.self) { index in
                                    Capsule()
                                        .fill(Color.accentColor)
                                        .frame(width: 3, height: 3 + recorder.levels[index] * 19)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .animation(.linear(duration: 0.07), value: recorder.levels)
                            let seconds = Int(recorder.elapsed)
                            Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 44)
                        Button(action: finishRecording) { sendButtonLabel }
                        .accessibilityLabel(AppLanguage.text(submittingDraft ? "发送中" : "发送"))
                        .disabled(submittingDraft)
                    } else {
                        Menu {
                            Button(AppLanguage.text("拍照"), systemImage: "camera", action: openCamera)
                            Button(AppLanguage.text("图片"), systemImage: "photo") {
                                choosingPhoto = true
                            }
                            Button(AppLanguage.text("文件"), systemImage: "doc") { importingFile = true }
                            Button(showingEmoji ? AppLanguage.text("收起表情") : AppLanguage.text("选择表情"),
                                   systemImage: showingEmoji ? "face.smiling.fill" : "face.smiling") {
                                showingEmoji.toggle()
                            }
                        } label: {
                            Image(systemName: "plus.circle").font(.title2).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(AppLanguage.text("添加附件"))
                        .disabled(submittingDraft || loadingMedia || startingRecorder || openingCamera)

                        HStack(alignment: .bottom, spacing: 0) {
                            ChatInput(handle: chatInput, draft: $draft, focused: $composerFocused,
                                      placeholder: AppLanguage.text("输入消息"))
                                .overlay(alignment: .leading) {
                                    if draft.isEmpty {
                                        Text(AppLanguage.text("输入消息")).foregroundStyle(.placeholder)
                                            .padding(.leading, ChatInputView.contentInsets.left)
                                            .allowsHitTesting(false).accessibilityHidden(true)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 48)

                            Button(action: beginRecording) {
                                Image(systemName: "mic")
                                    .font(.title3)
                                    .frame(width: 44, height: 48)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(AppLanguage.text("录制语音"))
                            .disabled(submittingDraft || startingRecorder ||
                                      pendingMedia != nil || model.voice.phase.active)
                        }
                        .background(Color(uiColor: .secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 20))
                        .overlay {
                            RoundedRectangle(cornerRadius: 20)
                                .strokeBorder(Color(uiColor: .separator).opacity(0.55))
                                .allowsHitTesting(false)
                        }

                        Button(action: send) { sendButtonLabel }
                        .accessibilityLabel(AppLanguage.text(submittingDraft ? "发送中" : "发送"))
                        .disabled(submittingDraft || startingRecorder ||
                                  (!composerFocused && pendingMedia == nil &&
                                   draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .background(.bar)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { conversationWidth = $0 }
        .navigationTitle(conversationName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !unreadSenders.isEmpty {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 4) {
                        ForEach(unreadSenders, id: \.self) { sender in
                            let contact = localContacts[sender]
                            let name = contact?.displayName(fallback: sender) ?? sender
                            Button { openMessages(sender) } label: {
                                if let avatar = contact?.avatar {
                                    ContactAvatar(data: avatar, size: 26)
                                        .frame(width: 30, height: 40)
                                        .contentShape(Rectangle())
                                } else {
                                    Text(sender == name ? String(sender.suffix(2)) : String(name.prefix(1)))
                                        .font(.caption2.weight(.semibold))
                                        .frame(width: 26, height: 26)
                                        .background(Color.accentColor.opacity(0.14), in: Circle())
                                        .frame(width: 30, height: 40)
                                        .contentShape(Rectangle())
                                }
                            }
                            .accessibilityLabel(name)
                            .accessibilityHint(AppLanguage.text("信息"))
                        }

                        Button {
                            dismissedChatReminders = Set(otherUnread.map(\.id))
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 40)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(AppLanguage.text("关闭"))
                    }
                    .buttonStyle(.plain)
                }
            }
            ToolbarItem(placement: .principal) {
                Button {
                    showingContactEditor = true
                } label: {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            ContactAvatar(data: contact?.avatar, size: 26)
                            Text(conversationName).font(.headline).lineLimit(1)
                        }
                        if model.typingPeer == recipient {
                            Text(AppLanguage.text("对方正在输入…"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(AppLanguage.text(contact == nil ? "添加好友" : "编辑好友"))
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { dial(recipient) } label: {
                    Label(AppLanguage.text("通话"), systemImage: "phone")
                }
                .disabled(model.voice.phase != .idle || !VoiceCall.canDial(recipient))
                Button { showingConversationSettings = true } label: {
                    Label(AppLanguage.text("聊天设置"), systemImage: "line.3.horizontal")
                }
            }
        }
        .navigationDestination(isPresented: $showingConversationSettings) {
            ConversationSettingsPage(model: model, recipient: recipient)
        }
        .navigationDestination(isPresented: $showingContactEditor) {
            if model.account != nil {
                ContactEditor(draft: contact ?? SIPContact(address: recipient),
                              existing: contact != nil) { updated in
                    guard let data = SIPContact.saving(updated, in: model.contactsData) else { return false }
                    return model.saveContacts(data)
                }
                .toolbar(.hidden, for: .tabBar)
            }
        }
        .fullScreenCover(isPresented: $showingCamera) {
            ChatCamera { image in
                showingCamera = false
                if let image { sendLibraryMedia([.camera(image)]) }
            }
            .ignoresSafeArea()
        }
        .alert(AppLanguage.text("找不到原消息"), isPresented: $quoteUnavailable) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        }
        .sheet(item: $messageToForward) { message in
            ChatPhotoForwardSheet(model: model, files: [], message: message) {
                messageToForward = nil
            }
        }
        .alert(AppLanguage.text("删除消息"), isPresented: Binding(
            get: { messageToDelete != nil },
            set: { if !$0 { messageToDelete = nil } }
        ), presenting: messageToDelete) { message in
            Button(AppLanguage.text("删除消息"), role: .destructive) {
                if voicePlayback.activeID == message.id { voicePlayback.stop() }
                model.deleteLocalMessage(message.id)
            }
            Button(AppLanguage.text("取消"), role: .cancel) {}
        } message: { _ in
            Text(AppLanguage.text("这条消息只会从这台设备删除。"))
        }
        .sheet(isPresented: $choosingPhoto, onDismiss: {
            let items = pickedMedia
            pickedMedia = []
            if !items.isEmpty { sendLibraryMedia(items, original: pickedOriginal) }
        }) {
            ChatPhotoPicker(canConfigureVideoAudio: { !model.voice.phase.active }) { items, original in
                pickedMedia = items
                pickedOriginal = original
                choosingPhoto = false
            }
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let name = url.lastPathComponent
                let kind: MediaKind = ChatAttachment.isImageFile(named: name) ? .image : .file
                try stageFile(url, kind: kind, name: name)
            } catch {
                if (error as NSError).code != NSUserCancelledError {
                    model.error = error.localizedDescription
                }
            }
        }
        .onChange(of: draft) { _, value in
            // Observe only the first nonempty change, never the text or individual keystrokes.
            if !value.isEmpty, let last = lastComposerSend {
                lastComposerSend = nil
                let elapsed = last.time.duration(to: .now)
                if elapsed < .seconds(10) {
                    let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
                    model.voice.logActivity("COMPOSER next id=\(last.id) elapsedMs=\(ms) focused=\(composerFocused)")
                }
            }
            if scenePhase == .active, composerFocused,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                model.composing(to: recipient)
            } else {
                model.stopComposing()
            }
        }
        .onAppear {
            if historyBoundary == nil { historyBoundary = page.boundary }
            if scenePhase == .active { model.showConversation(recipient) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.showConversation(recipient) }
            else { model.hideConversation(recipient) }
        }
        .onDisappear {
            voicePlayback.stop()
            model.hideConversation(recipient)
            recordingTask?.cancel()
            if let recording = recorder.stop() { try? FileManager.default.removeItem(at: recording) }
        }
    }

    private func reminderAvatarLimit(for title: String) -> Int {
        let nameWidth = (title as NSString).size(withAttributes: [
            .font: UIFont.preferredFont(forTextStyle: .headline)
        ]).width
        let titleWidth = ceil(nameWidth) + 32
        let spaceOnEachSide = (conversationWidth - titleWidth) / 2
        // Leave room for the centered title, both trailing actions, and the system back control.
        guard spaceOnEachSide >= 106 else { return 0 }
        let reminderWidth = spaceOnEachSide - 64
        let closeWidth: CGFloat = 24
        let avatarAndSpacing: CGFloat = 34
        if reminderWidth >= closeWidth + 2 * avatarAndSpacing { return 2 }
        return reminderWidth >= closeWidth + avatarAndSpacing ? 1 : 0
    }

    private func setGallery(_ selection: ChatImageGallery.Selection?) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { gallery = selection }
    }

    private func openCamera() {
        guard !openingCamera, !submittingDraft, !loadingMedia else { return }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            model.error = AppLanguage.text("无法使用相机。")
            return
        }
        openingCamera = true
        chatInput.view?.editor.resignFirstResponder()
        Task {
            defer { openingCamera = false }
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            let allowed = status == .notDetermined
                ? await AVCaptureDevice.requestAccess(for: .video)
                : status == .authorized
            if allowed {
                showingCamera = true
            } else {
                model.error = AppLanguage.text("请在设置中允许相机权限后再拍照。")
            }
        }
    }

    private func sendLibraryMedia(_ items: [LibraryMediaSelection], original: Bool = false) {
        guard !loadingMedia, let key = model.storageAccountKey else { return }
        loadingMedia = true
        let originalQuote = draftQuote
        Task {
            defer { loadingMedia = false }
            var failure: String?
            var quote = originalQuote
            var previous: Task<Void, Never>?
            var lastTime = Date.distantPast
            for item in items {
                do {
                    let media = try await item.media(original: original)
                    guard model.storageAccountKey == key else { return }
                    let messageQuote = quote
                    quote = nil
                    let queuedAt = max(Date.now, lastTime.addingTimeInterval(0.000001))
                    lastTime = queuedAt
                    let predecessor = previous
                    previous = Task { @MainActor in
                        if model.storageAccountKey == key {
                            await model.send(to: recipient, text: "", media: media, quote: messageQuote,
                                             queuedAt: queuedAt, publishAfter: predecessor) {
                                if let messageQuote, draftQuote == messageQuote { draftQuote = nil }
                                returnToLatestMessage()
                            }
                        }
                        // A skipped or failed upload must not let later items bypass the chain.
                        await predecessor?.value
                    }
                } catch {
                    if failure == nil { failure = error.localizedDescription }
                }
            }
            if model.error == nil, let failure { model.error = failure }
        }
    }

    private func beginRecording() {
        voicePlayback.stop()
        chatInput.view?.editor.resignFirstResponder()
        showingEmoji = false
        startingRecorder = true
        recordingTask = Task {
            defer { startingRecorder = false }
            do { try await recorder.start() }
            catch is CancellationError { }
            catch { model.error = error.localizedDescription }
        }
    }

    private func finishRecording() {
        guard !submittingDraft, let url = recorder.stop() else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let media = try DraftMedia.read(url, kind: .voice, name: AppLanguage.text("语音消息.m4a"))
            let quote = draftQuote
            submittingDraft = true
            Task {
                var queued = false
                await model.send(to: recipient, text: "", media: media, quote: quote) {
                    queued = true
                    submittingDraft = false
                    if draftQuote == quote { draftQuote = nil }
                    returnToLatestMessage()
                }
                if !queued {
                    submittingDraft = false
                    pendingMedia = media
                }
            }
        } catch { model.error = error.localizedDescription }
    }

    private func stageFile(_ url: URL, kind: MediaKind, name: String) throws {
        pendingMedia = try DraftMedia.read(url, kind: kind, name: name)
    }

    private func quotedSender(for source: OutgoingMessage?, contacts: [String: SIPContact]) -> String? {
        guard let source, let account = model.account else { return nil }
        let number = source.incoming == true ? source.recipient : account.user
        return contacts[number]?.displayName(fallback: number) ?? number
    }

    private func jumpToOriginal(of reply: OutgoingMessage) {
        guard let source = reply.quote?.sourceID else { return }
        guard let original = model.history.first(where: {
            $0.recipient == recipient && $0.id != reply.id && $0.matchesReference(source)
        }) else {
            quoteUnavailable = true
            return
        }
        let conversation = model.history.lazy.filter { $0.recipient == recipient }
        for (index, message) in conversation.enumerated() {
            if message.id == historyBoundary?.id { break }
            if message.id == original.id {
                if index >= ConversationHistoryPage.size {
                    historyBoundary = .init(id: original.id, count: index + 1)
                }
                break
            }
        }
        quoteHighlight = QuoteHighlight(messageID: original.id)
        scrollRequest = ConversationScrollRequest(destination: .message(original.id))
        showLatestShortcut = true
    }

    private func imageSize(for message: OutgoingMessage) -> CGSize? {
        guard let attachment = message.attachment, attachment.isImage else { return nil }
        if let size = attachment.pixelSize { return ChatImageThumbnails.displaySize(for: size) }
        let cachedSize = MessageBubble.cachedThumbnail(for: message.id, account: model.account)?.size
            ?? ChatImageThumbnails.dimensions(for: attachment.localFileID, accountKey: model.storageAccountKey)
        let localFile = try? model.attachmentService(for: attachment)?.localFile(attachment, outgoing: message.incoming != true)
        return (cachedSize ?? localFile.flatMap(ChatImageThumbnails.dimensions(at:)))
            .flatMap(ChatImageThumbnails.displaySize(for:))
    }

    private func returnToLatestMessage() {
        showLatestShortcut = false
        scrollRequest = ConversationScrollRequest(destination: .latest)
    }

    private func resend(_ message: OutgoingMessage) {
        guard message.didFailSending, let key = model.storageAccountKey else { return }
        Task {
            guard model.storageAccountKey == key else { return }
            do {
                var media: DraftMedia?
                if let attachment = message.attachment {
                    guard let service = model.attachmentService(for: attachment) else {
                        throw AttachmentError.configuration
                    }
                    let file = try await service.file(attachment, outgoing: true)
                    media = try DraftMedia.read(file, kind: attachment.kind, name: attachment.name, copyVideo: false)
                } else if message.pendingAttachmentName != nil {
                    throw AttachmentError.download
                }
                guard model.storageAccountKey == key else { return }
                returnToLatestMessage()
                await model.send(to: recipient, text: message.text, media: media, quote: message.quote)
            } catch {
                guard model.storageAccountKey == key else { return }
                model.error = AppLanguage.text("发送失败") + "\n" + error.localizedDescription
            }
        }
    }

    private var sendButtonLabel: some View {
        Group {
            if submittingDraft { ProgressView() }
            else { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) }
        }
        .frame(width: 44, height: 44)
    }

    private func send() {
        guard !submittingDraft else { return }
        model.stopComposing()
        let input = chatInput.view
        let editor = input?.editor
        let focused = editor?.isFirstResponder == true
        let marked = editor?.markedTextRange != nil
        if marked { editor?.unmarkText() }
        let originalDraft = focused ? (editor?.text ?? draft) : draft
        let trimmed = originalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = !trimmed.isEmpty && ShareInbox.needsTextFile(originalDraft) ? originalDraft : trimmed
        guard body.utf8.count <= ShareInbox.maxBytes else {
            model.error = AttachmentError.size.localizedDescription
            return
        }
        let media = pendingMedia
        let quote = draftQuote
        let id = UUID()
        model.voice.logActivity("COMPOSER tap id=\(id) focused=\(focused) editor=\(editor != nil) marked=\(marked) media=\(media != nil)")
        guard model.storageAccountKey != nil, media != nil || !body.isEmpty else {
            model.voice.logActivity("COMPOSER skipped id=\(id)")
            return
        }
        submittingDraft = true
        let edit = input?.advance() ?? "noEditor"
        draft = ""
        lastComposerSend = (id, .now)
        model.voice.logActivity("COMPOSER send id=\(id) focused=\(focused) edit=\(edit)")
        Task {
            var queued = false
            await model.send(to: recipient, text: body, media: media, messageID: id, quote: quote) {
                queued = true
                model.voice.logActivity("COMPOSER queued id=\(id)")
                submittingDraft = false
                if media != nil { pendingMedia = nil }
                if draftQuote == quote { draftQuote = nil }
                returnToLatestMessage()
            }
            if !queued {
                lastComposerSend = nil
                model.voice.logActivity("COMPOSER notQueued id=\(id)")
                if draft.isEmpty { draft = originalDraft }
                submittingDraft = false
            }
        }
    }
}

private struct ConversationSettingsPage: View {
    @ObservedObject var model: PhoneModel
    let recipient: String
    @State private var editing: SIPContact?
    @State private var confirmingRemoval = false

    private var contact: SIPContact? {
        SIPContact.byRecipient(model.contactsData, account: model.account)[recipient]
    }

    private var media: [OutgoingMessage] {
        model.history.filter { $0.recipient == recipient && $0.hasVisualPreview }
    }

    var body: some View {
        let previews = media
        Form {
            Section {
                if let contact {
                    Button(role: .destructive) {
                        confirmingRemoval = true
                    } label: {
                        Label(AppLanguage.text("删除好友"), systemImage: "person.badge.minus")
                    }
                    .confirmationDialog(AppLanguage.text("删除好友"), isPresented: $confirmingRemoval,
                                        titleVisibility: .visible) {
                        Button(AppLanguage.text("删除好友"), role: .destructive) {
                            if let data = SIPContact.deleting(contact.id, in: model.contactsData) { _ = model.saveContacts(data) }
                        }
                    }
                } else if model.account != nil {
                    Button {
                        editing = SIPContact(address: recipient)
                    } label: {
                        Label(AppLanguage.text("添加好友"), systemImage: "person.badge.plus")
                    }
                }
                if let account = model.account {
                    ConversationReminderToggle(key: NotificationPreferences.conversationMutedKey(
                        account: account, recipient: recipient
                    )) { Task { await model.publishMessageDevice() } }
                }
            }
            Section {
                NavigationLink {
                    ConversationMediaPage(model: model, recipient: recipient,
                                          peerName: contact?.displayName(fallback: recipient) ?? recipient)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(AppLanguage.text("图片和视频"))
                        if !previews.isEmpty {
                            HStack(spacing: 5) {
                                ForEach(Array(previews.prefix(4))) { item in
                                    ConversationMediaThumbnail(model: model, message: item)
                                        .frame(maxWidth: 64)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(AppLanguage.text("聊天设置"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $editing) { draft in
            ContactEditor(draft: draft, existing: false) { updated in
                guard let data = SIPContact.saving(updated, in: model.contactsData) else { return false }
                return model.saveContacts(data)
            }
        }
    }
}

private struct ConversationReminderToggle: View {
    @AppStorage private var muted: Bool
    let changed: () -> Void

    init(key: String, changed: @escaping () -> Void) {
        _muted = AppStorage(wrappedValue: false, key)
        self.changed = changed
    }

    var body: some View {
        Toggle(isOn: Binding(get: { !muted }, set: { muted = !$0; changed() })) {
            Label(AppLanguage.text("消息提醒"), systemImage: "bell")
        }
    }
}

private struct ConversationMediaPage: View {
    @ObservedObject var model: PhoneModel
    let recipient: String
    let peerName: String
    @State private var gallery: ChatImageGallery.Selection?

    var body: some View {
        let media = model.history.filter { $0.recipient == recipient && $0.hasVisualPreview }
        let calendar = Calendar.current
        let groups = Dictionary(grouping: media) { calendar.startOfDay(for: $0.sentAt) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                ForEach(groups.keys.sorted(by: >), id: \.self) { day in
                    Section {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) {
                            ForEach(groups[day] ?? []) { item in
                                Button {
                                    let cached = MessageBubble.cachedThumbnail(for: item.id, account: model.account)
                                    gallery = .init(id: item.id, media: Array(media.reversed()), thumbnail: cached)
                                } label: {
                                    ConversationMediaThumbnail(model: model, message: item)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(item.attachment?.name ?? AppLanguage.text("图片和视频"))
                                .accessibilityValue(item.hasKnownTime ? item.sentAt.shortCommunicationTime : AppLanguage.text("时间未知"))
                            }
                        }
                    } header: {
                        Text(day.formatted(.dateTime.year().month().day().locale(AppLanguage.formattingLocale)))
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 7)
                            .background(.background)
                    }
                }
            }
            .padding(.horizontal)
        }
        .overlay {
            if media.isEmpty {
                ContentUnavailableView(AppLanguage.text("暂无图片或视频"), systemImage: "photo.on.rectangle")
            }
        }
        .navigationTitle(AppLanguage.text("图片和视频"))
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $gallery) { selection in
            ChatImageGallery(model: model, selection: selection, peerName: peerName) { gallery = nil }
        }
    }
}

private struct ConversationMediaThumbnail: View {
    let model: PhoneModel
    let message: OutgoingMessage
    @State private var image: UIImage?

    var body: some View {
        let video = message.attachment?.isVideo == true
        Color(uiColor: .secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    if let preview = image ?? MessageBubble.cachedThumbnail(for: message.id, account: model.account) {
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    } else {
                        Image(systemName: video ? "video" : "photo")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if video {
                    Image(systemName: "play.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(.black.opacity(0.65), in: .circle)
                        .padding(4)
                }
            }
            .clipShape(.rect(cornerRadius: 5))
            .task(id: message.id) {
                guard MessageBubble.cachedThumbnail(for: message.id, account: model.account) == nil,
                      let attachment = message.attachment else { return }
                if !video, let cached = ChatImageThumbnails.image(for: attachment.localFileID, accountKey: model.storageAccountKey) {
                    image = cached
                    return
                }
                guard let service = model.attachmentService(for: attachment),
                      let file = try? await service.file(attachment, outgoing: message.incoming != true),
                      !Task.isCancelled else { return }
                if video {
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 360, height: 360)
                    if let frame = try? await generator.image(at: .zero).image, !Task.isCancelled {
                        image = UIImage(cgImage: frame)
                    }
                } else {
                    let thumbnail = await Task.detached(priority: .utility) { chatPhotoImage(file, maxPixels: 360) }.value
                    if !Task.isCancelled { image = thumbnail }
                }
            }
    }
}

private struct ChatCamera: UIViewControllerRepresentable {
    let finish: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.mediaTypes = [UTType.image.identifier]
        camera.cameraCaptureMode = .photo
        camera.delegate = context.coordinator
        return camera
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {
        context.coordinator.finish = finish
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var finish: (UIImage?) -> Void

        init(finish: @escaping (UIImage?) -> Void) { self.finish = finish }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            finish(nil)
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }
    }
}

private enum LibraryMediaSelection {
    case asset(PHAsset)
    case provider(NSItemProvider)
    case prepared(DraftMedia)
    case camera(UIImage)

    @MainActor
    func media(original: Bool = false) async throws -> DraftMedia {
        switch self {
        case .asset(let asset):
            return try await ChatPhotoPicker.media(for: asset, original: original)
        case .provider(let provider):
            return try await Self.readProvider(provider, original: original)
        case .prepared(let media):
            return media
        case .camera(let image):
            let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
            let longestSide = max(pixels.width, pixels.height)
            guard longestSide > 0 else { throw AttachmentError.download }
            let factor = min(1, CGFloat(PhotoUploadImage.maximumSide) / longestSide)
            let size = CGSize(width: pixels.width * factor, height: pixels.height * factor)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let data = renderer.jpegData(withCompressionQuality: PhotoUploadImage.jpegQuality) { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            guard (1...AttachmentService.maxSize).contains(data.count) else { throw AttachmentError.size }
            return DraftMedia(name: AppLanguage.text("图片") + ".jpg", kind: .image, data: data)
        }
    }

    private static func readProvider(_ provider: NSItemProvider, original: Bool) async throws -> DraftMedia {
        let isVideo = !provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        let expected: UTType = isVideo ? .movie : .image
        let type = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
            .first { $0.conforms(to: expected) } ?? expected
        let stream = AsyncThrowingStream<DraftMedia, Error> { continuation in
            let progress = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { file, error in
                do {
                    guard let file else { throw error ?? AttachmentError.download }
                    let media: DraftMedia
                    if isVideo {
                        let candidate = ShareInbox.isVideo(named: file.lastPathComponent)
                            ? file.pathExtension : type.preferredFilenameExtension ?? ""
                        guard ShareInbox.isVideo(named: "Video." + candidate) else { throw AttachmentError.download }
                        media = try DraftMedia.read(file, kind: .file, name: AppLanguage.text("视频") + "." + candidate)
                    } else {
                        let photo = try PhotoUploadImage.prepare(file: file, original: original)
                        media = DraftMedia(name: AppLanguage.text("图片") + "." + photo.fileExtension,
                                           kind: .image, data: photo.data)
                    }
                    continuation.yield(media)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            let timeout = Task {
                try? await Task.sleep(for: .seconds(isVideo ? 120 : 25))
                if !Task.isCancelled { continuation.finish(throwing: AttachmentError.download) }
            }
            continuation.onTermination = { termination in
                timeout.cancel()
                if case .cancelled = termination { progress.cancel() }
            }
        }
        var iterator = stream.makeAsyncIterator()
        guard let media = try await iterator.next() else { throw CancellationError() }
        return media
    }
}

private struct SystemChatMediaPicker: UIViewControllerRepresentable {
    let finish: ([LibraryMediaSelection]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .any(of: [.images, .videos])
        configuration.selection = .ordered
        configuration.selectionLimit = 0
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {
        context.coordinator.finish = finish
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var finish: ([LibraryMediaSelection]) -> Void

        init(finish: @escaping ([LibraryMediaSelection]) -> Void) { self.finish = finish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            finish(results.map { .provider($0.itemProvider) })
        }
    }
}

private struct SystemChatMediaReview: View {
    let items: [LibraryMediaSelection]
    let canConfigureVideoAudio: () -> Bool
    let chooseAgain: () -> Void
    let send: ([LibraryMediaSelection], Bool) -> Void
    @Binding var sendOriginal: Bool

    private struct Page: Identifiable {
        let id = UUID()
        let item: LibraryMediaSelection
    }

    private struct Preview {
        let id: UUID
        let media: DraftMedia
        let image: UIImage?
        let player: AVPlayer?
    }

    private struct Request: Equatable {
        let id: UUID?
        let retry: Int
    }

    @State private var pages: [Page] = []
    @State private var selectedID: UUID?
    @State private var included: Set<UUID> = []
    @State private var preview: Preview?
    @State private var failure: String?
    @State private var retry = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: chooseAgain) {
                    Image(systemName: "chevron.left").frame(width: 48, height: 44)
                }
                .accessibilityLabel(AppLanguage.text("返回"))
                Spacer()
                if let index = pages.firstIndex(where: { $0.id == selectedID }) {
                    Text("\(index + 1) / \(pages.count)")
                        .monospacedDigit()
                }
                Spacer()
                if let selectedID {
                    let selected = included.contains(selectedID)
                    Button {
                        if selected { included.remove(selectedID) }
                        else { included.insert(selectedID) }
                    } label: {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title2)
                            .frame(width: 48, height: 44)
                    }
                    .accessibilityLabel(AppLanguage.text(selected ? "移除附件" : "选择"))
                }
            }
            .frame(height: 52)

            TabView(selection: $selectedID) {
                ForEach(pages) { page in
                    ZStack {
                        if let preview, preview.id == page.id {
                            if let image = preview.image {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFit()
                            } else if let player = preview.player {
                                VideoPlayer(player: player)
                            }
                        } else if page.id == selectedID {
                            if let failure {
                                VStack(spacing: 10) {
                                    Text(failure).multilineTextAlignment(.center)
                                    Button { retry += 1 } label: {
                                        Label(AppLanguage.text("重试"), systemImage: "arrow.clockwise")
                                    }
                                }
                                .padding(18)
                            } else {
                                ProgressView().tint(.white)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .tag(Optional(page.id))
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            HStack {
                Toggle(AppLanguage.text("原图"), isOn: $sendOriginal)
                    .fixedSize()
                Spacer()
                Button {
                    send(pages.filter { included.contains($0.id) }.map { page in
                        if let preview, preview.id == page.id, !sendOriginal || preview.media.kind != .image { return .prepared(preview.media) }
                        return page.item
                    }, sendOriginal)
                } label: {
                    Text("\(AppLanguage.text("发送")) (\(included.count))")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .disabled(included.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            .zIndex(1)
        }
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .onAppear {
            guard pages.isEmpty else { return }
            pages = items.map { Page(item: $0) }
            included = Set(pages.map(\.id))
            selectedID = pages.first?.id
        }
        .onDisappear { preview?.player?.pause() }
        .task(id: Request(id: selectedID, retry: retry)) {
            guard let id = selectedID else { return }
            await loadPreview(id)
        }
    }

    private func loadPreview(_ id: UUID) async {
        failure = nil
        guard preview?.id != id, let page = pages.first(where: { $0.id == id }) else { return }
        preview?.player?.pause()
        preview = nil
        do {
            let media = try await page.item.media()
            try Task.checkCancellation()
            if let file = media.videoFile {
                let player = AVPlayer(url: file.url)
                player.isMuted = !canConfigureVideoAudio()
                preview = Preview(id: id, media: media, image: nil, player: player)
            } else {
                let data = media.data
                let image = await Task.detached(priority: .userInitiated) {
                    let options = [kCGImageSourceShouldCache: false] as CFDictionary
                    return CGImageSourceCreateWithData(data as CFData, options)
                        .flatMap { chatPhotoThumbnail($0, maxPixels: 2000) }
                }.value
                try Task.checkCancellation()
                guard let image else { throw AttachmentError.download }
                preview = Preview(id: id, media: media, image: image, player: nil)
            }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

private struct LimitedPhotoAccessPresenter: UIViewControllerRepresentable {
    let request: UUID?
    let finished: () -> Void

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        guard let request, request != context.coordinator.handledRequest else { return }
        context.coordinator.handledRequest = request
        Task { @MainActor in
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited, let parent = controller.parent {
                _ = await PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: parent)
            }
            finished()
        }
    }

    final class Coordinator {
        var handledRequest: UUID?
    }
}

private struct ChatPhotoPicker: View {
    let canConfigureVideoAudio: () -> Bool
    let send: ([LibraryMediaSelection], Bool) -> Void
    @State private var sendOriginal = false
    @Environment(\.dismiss) private var dismiss
    private enum Category: String, CaseIterable {
        case all, photos, videos

        var title: String {
            switch self {
            case .all: AppLanguage.text("全部")
            case .photos: AppLanguage.text("图片")
            case .videos: AppLanguage.text("视频")
            }
        }
    }

    private enum LibraryTab {
        case photos, albums
    }

    @State private var libraryTab = LibraryTab.photos
    @State private var category = Category.all
    @State private var albums: [PHAssetCollection] = []
    @State private var albumID: String?
    @State private var albumAssets: [PHAsset] = []
    @State private var assets: [PHAsset] = []
    @State private var selection: [PHAsset] = []
    private struct Preview: Identifiable {
        let id: String
        let thumbnail: UIImage?
    }

    @State private var previewID: String?
    @State private var preview: Preview?
    @State private var sendingSelection = false
    @State private var systemSelection: [LibraryMediaSelection] = []
    @State private var systemReview: [LibraryMediaSelection]?
    @State private var pickerIdentity = UUID()
    @State private var libraryAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var showingSystemPicker = false
    @State private var limitedAccessRequest: UUID?

    private var canBrowseLibrary: Bool { libraryAccess == .authorized || libraryAccess == .limited }

    private var filteredAssets: [PHAsset] {
        let source = albumID == nil ? assets : albumAssets
        switch category {
        case .all: return source
        case .photos: return source.filter { $0.mediaType == .image }
        case .videos: return source.filter { $0.mediaType == .video }
        }
    }

    private var reviewAssets: [PHAsset] {
        let visible = filteredAssets
        let ids = Set(visible.map(\.localIdentifier))
        return visible + selection.filter { !ids.contains($0.localIdentifier) }
    }

    var body: some View {
        Group {
            if let systemReview {
                SystemChatMediaReview(items: systemReview, canConfigureVideoAudio: canConfigureVideoAudio,
                                      chooseAgain: {
                    pickerIdentity = UUID()
                    self.systemReview = nil
                }, send: send, sendOriginal: $sendOriginal)
            } else if libraryAccess == .notDetermined {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !canBrowseLibrary {
                SystemChatMediaPicker { items in
                    if items.isEmpty { dismiss() }
                    else { systemReview = items }
                }
                .id(pickerIdentity)
            } else {
                VStack(spacing: 0) {
                    pickerHeader
                    Divider()
                    if libraryTab == .photos || albumID != nil {
                        mediaGrid
                    } else {
                        albumGrid
                    }
                    HStack {
                        Toggle(AppLanguage.text("原图"), isOn: $sendOriginal)
                            .fixedSize()
                        Spacer()
                        if libraryAccess == .limited {
                            Button(AppLanguage.text("授权更多照片"), systemImage: "plus.circle") {
                                limitedAccessRequest = UUID()
                            }
                            .disabled(limitedAccessRequest != nil)
                        } else {
                            Button(AppLanguage.text("系统相册"), systemImage: "photo.on.rectangle") {
                                showingSystemPicker = true
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
                .background(Color(uiColor: .systemBackground))
            }
        }
        .background {
            LimitedPhotoAccessPresenter(request: limitedAccessRequest) {
                loadLibrary()
                limitedAccessRequest = nil
            }
            .frame(width: 0, height: 0)
        }
        .sheet(isPresented: $showingSystemPicker, onDismiss: {
            let items = systemSelection
            systemSelection = []
            if !items.isEmpty { systemReview = items }
        }) {
            SystemChatMediaPicker { items in
                systemSelection = items
                showingSystemPicker = false
            }
        }
        .task {
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            loadLibrary()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            loadLibrary()
        }
        .onChange(of: albumID) { _, _ in loadAlbum() }
        .fullScreenCover(item: $preview, onDismiss: {
            previewID = nil
            if sendingSelection { send(selection.map { .asset($0) }, sendOriginal) }
        }) { initial in
            photoReview(currentID: previewID ?? initial.id, initial: initial)
                .presentationBackground(.black)
        }
    }

    private var pickerHeader: some View {
        HStack(spacing: 14) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(Color(uiColor: .secondarySystemBackground), in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLanguage.text("取消"))

            Picker(AppLanguage.text("相簿"), selection: $libraryTab) {
                Text(AppLanguage.text("图片")).tag(LibraryTab.photos)
                Text(AppLanguage.text("相簿")).tag(LibraryTab.albums)
            }
            .pickerStyle(.segmented)
            .onChange(of: libraryTab) { _, _ in
                albumID = nil
                category = .all
            }

            sendButton
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var mediaGrid: some View {
        VStack(spacing: 8) {
            if let album = albums.first(where: { $0.localIdentifier == albumID }) {
                HStack {
                    Button { albumID = nil } label: {
                        Label(AppLanguage.text("相簿"), systemImage: "chevron.left")
                    }
                    Spacer()
                    Text(album.localizedTitle ?? AppLanguage.text("相簿")).font(.headline)
                }
                .padding(.horizontal, 16)
            }
            Picker(AppLanguage.text("全部"), selection: $category) {
                ForEach(Category.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 6)

            GeometryReader { geometry in
                let side = max(1, floor((geometry.size.width - 4) / 3))
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: 2), count: 3), spacing: 2) {
                        ForEach(filteredAssets, id: \.localIdentifier) { asset in
                            photoCell(asset, side: side)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .id(albumID)
                .defaultScrollAnchor(.top)
            }
        }
    }

    private var albumGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 16) {
                ForEach(albums, id: \.localIdentifier) { album in
                    Button {
                        category = .all
                        albumID = album.localIdentifier
                    } label: {
                        albumTile(album)
                    }
                    .buttonStyle(.plain)
                }
            }
            Button(AppLanguage.text("系统相册"), systemImage: "photo.on.rectangle") {
                showingSystemPicker = true
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)
        }
        .contentMargins(.horizontal, 16)
        .contentMargins(.top, 12)
    }

    private func albumTile(_ album: PHAssetCollection) -> some View {
        let options = PHFetchOptions()
        options.fetchLimit = 1
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let cover = PHAsset.fetchAssets(in: album, options: options).firstObject
        return VStack(alignment: .leading, spacing: 6) {
            Color(uiColor: .secondarySystemBackground)
                .aspectRatio(1.2, contentMode: .fit)
                .overlay {
                    if let cover { PhotoAssetImage(asset: cover) }
                    else { Image(systemName: "photo.stack").foregroundStyle(.secondary) }
                }
                .clipped()
                .clipShape(.rect(cornerRadius: 12))
            Text(album.localizedTitle ?? AppLanguage.text("相簿"))
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
    }

    private func photoReview(currentID: String, initial: Preview) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button { preview = nil } label: {
                    Image(systemName: "chevron.left").frame(width: 48, height: 44)
                }
                .accessibilityLabel(AppLanguage.text("关闭"))
                Spacer()
                if let current = reviewAssets.first(where: { $0.localIdentifier == currentID }) {
                    selectionButton(current, showOrder: false)
                        .padding(.trailing, 5)
                }
            }
            .frame(height: 52)

            PhotoPager(items: reviewAssets.map { asset in
                let placeholder = asset.localIdentifier == initial.id ? initial.thumbnail : nil
                return PhotoPage(id: asset.localIdentifier, source: .library(asset), placeholder: placeholder)
            },
                       selection: currentID, close: { preview = nil },
                       canConfigureVideoAudio: canConfigureVideoAudio, selected: { previewID = $0 })
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !selection.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(selection, id: \.localIdentifier) { asset in
                            Button { previewID = asset.localIdentifier } label: {
                                PhotoAssetImage(asset: asset)
                                    .frame(width: 54, height: 54)
                                    .clipped()
                                    .clipShape(.rect(cornerRadius: 6))
                                    .overlay(alignment: .bottomTrailing) {
                                        if asset.mediaType == .video { PhotoVideoBadge(duration: nil) }
                                    }
                                    .overlay {
                                        if asset.localIdentifier == currentID {
                                            RoundedRectangle(cornerRadius: 6)
                                                .strokeBorder(Color.accentColor, lineWidth: 2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(AppLanguage.text(asset.mediaType == .video ? "视频" : "图片"))
                        }
                    }
                    .padding(8)
                }
                .scrollIndicators(.hidden)
            }
            HStack {
                Toggle(AppLanguage.text("原图"), isOn: $sendOriginal)
                    .fixedSize()
                Spacer()
                Button(action: sendSelection) {
                    Text(AppLanguage.text("发送"))
                        .fontWeight(.semibold)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty || sendingSelection)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .accessibilityAction(.escape) { preview = nil }
    }

    private func photoCell(_ asset: PHAsset, side: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Button {
                previewID = nil
                preview = Preview(id: asset.localIdentifier,
                                  thumbnail: PhotoAssetImage.cachedThumbnail(for: asset))
            } label: {
                PhotoAssetImage(asset: asset)
                    .frame(width: side, height: side)
                    .clipped()
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottomTrailing) {
                        if asset.mediaType == .video { PhotoVideoBadge(duration: asset.duration) }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLanguage.text(asset.mediaType == .video ? "视频" : "图片"))
            selectionButton(asset).padding(5)
        }
    }

    private func selectionButton(_ asset: PHAsset, showOrder: Bool = true) -> some View {
        let index = selection.firstIndex { $0.localIdentifier == asset.localIdentifier }
        return Button {
            if let index { selection.remove(at: index) }
            else { selection.append(asset) }
        } label: {
            Group {
                if let index, showOrder {
                    Text(String(index + 1)).font(.caption.bold()).frame(width: 25, height: 25)
                        .background(Color.accentColor, in: Circle())
                } else if index != nil {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                } else {
                    Image(systemName: "circle").font(.title3)
                        .frame(width: 25, height: 25)
                        .background(.black.opacity(0.45), in: Circle())
                }
            }
            .foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLanguage.text(index == nil ? "图片" : "移除附件"))
        .accessibilityAddTraits(index == nil ? [] : [.isSelected])
    }

    private var sendButton: some View {
        Button(action: sendSelection) {
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(selection.isEmpty ? Color.secondary : .white)
                .frame(width: 44, height: 44)
                .background(selection.isEmpty ? Color(uiColor: .secondarySystemBackground) : .accentColor, in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLanguage.text("发送"))
        .accessibilityValue(Text(selection.count.formatted()))
        .disabled(selection.isEmpty || sendingSelection)
    }

    private func sendSelection() {
        guard !selection.isEmpty, !sendingSelection else { return }
        sendingSelection = true
        if preview != nil {
            preview = nil
        } else {
            send(selection.map { .asset($0) }, sendOriginal)
        }
    }

    private func loadLibrary() {
        libraryAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard canBrowseLibrary else { return }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var media: [PHAsset] = []
        for kind: PHAssetMediaType in [.image, .video] {
            PHAsset.fetchAssets(with: kind, options: options).enumerateObjects { asset, _, _ in
                media.append(asset)
            }
        }
        assets = media.sorted {
            let lhs = $0.creationDate ?? .distantPast
            let rhs = $1.creationDate ?? .distantPast
            return lhs == rhs ? $0.localIdentifier < $1.localIdentifier : lhs > rhs
        }
        var collections: [PHAssetCollection] = []
        for subtype: PHAssetCollectionSubtype in [.smartAlbumFavorites, .smartAlbumVideos, .smartAlbumScreenshots] {
            PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
                .enumerateObjects { album, _, _ in collections.append(album) }
        }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            .enumerateObjects { album, _, _ in collections.append(album) }
        albums = collections
        if let albumID, !albums.contains(where: { $0.localIdentifier == albumID }) {
            self.albumID = nil
        }
        loadAlbum()

        let available = Set(media.map(\.localIdentifier))
        selection.removeAll { !available.contains($0.localIdentifier) }
    }

    private func loadAlbum() {
        guard let album = albums.first(where: { $0.localIdentifier == albumID }) else {
            albumAssets = []
            return
        }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var media: [PHAsset] = []
        PHAsset.fetchAssets(in: album, options: options).enumerateObjects { asset, _, _ in
            if asset.mediaType == .image || asset.mediaType == .video { media.append(asset) }
        }
        albumAssets = media
    }

    static func media(for asset: PHAsset, original: Bool) async throws -> DraftMedia {
        if asset.mediaType == .video {
            let resources = PHAssetResource.assetResources(for: asset)
            guard let resource = resources.first(where: { $0.type == .fullSizeVideo })
                    ?? resources.first(where: { $0.type == .video }),
                  ShareInbox.isVideo(named: resource.originalFilename) else {
                throw AttachmentError.download
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let suffix = (resource.originalFilename as NSString).pathExtension
            let file = folder.appendingPathComponent("Video").appendingPathExtension(suffix)
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options)
            return try DraftMedia.read(file, kind: .file, name: AppLanguage.text("视频") + "." + suffix)
        }

        guard let data = await imageData(for: asset) else { throw AttachmentError.download }
        let photo = try await Task.detached(priority: .userInitiated) {
            try PhotoUploadImage.prepare(data, original: original)
        }.value
        return DraftMedia(name: AppLanguage.text("图片") + "." + photo.fileExtension, kind: .image, data: photo.data)
    }

    private static func imageData(for asset: PHAsset) async -> Data? {
        let stream = AsyncStream<Data> { continuation in
            let manager = PHImageManager.default()
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            let request = manager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                if (info?[PHImageCancelledKey] as? Bool) == true || info?[PHImageErrorKey] != nil {
                    continuation.finish()
                } else if (info?[PHImageResultIsDegradedKey] as? Bool) != true {
                    if let data { continuation.yield(data) }
                    continuation.finish()
                }
            }
            let timeout = Task {
                try? await Task.sleep(for: .seconds(25))
                if !Task.isCancelled { continuation.finish() }
            }
            continuation.onTermination = { _ in
                timeout.cancel()
                manager.cancelImageRequest(request)
            }
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}

private struct PhotoVideoBadge: View {
    let duration: TimeInterval?

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "play.fill")
            if let duration {
                Text(Duration.seconds(duration.rounded(.down))
                    .formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                    .monospacedDigit()
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.black.opacity(0.82), in: .capsule)
        .padding(5)
        .accessibilityHidden(true)
    }
}

private struct PhotoAssetImage: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var request: PHImageRequestID?
    @State private var requestToken: UUID?

    private static let manager = PHCachingImageManager()
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    static func cachedThumbnail(for asset: PHAsset) -> UIImage? {
        cache.object(forKey: asset.localIdentifier as NSString)
    }

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { Rectangle().fill(.secondary.opacity(0.15)) }
        }
        .onAppear {
            let key = asset.localIdentifier as NSString
            if let cached = Self.cache.object(forKey: key) {
                image = cached
                return
            }
            guard image == nil, request == nil else { return }
            let token = UUID()
            requestToken = token
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            request = Self.manager.requestImage(for: asset,
                targetSize: CGSize(width: 450, height: 450), contentMode: .aspectFill, options: options
            ) { result, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                Task { @MainActor in
                    guard requestToken == token else { return }
                    if let result {
                        image = result
                        if !degraded, let frame = result.cgImage {
                            Self.cache.setObject(result, forKey: key, cost: frame.bytesPerRow * frame.height)
                        }
                    }
                    if !degraded { request = nil }
                }
            }
        }
        .onDisappear {
            requestToken = nil
            if let request { Self.manager.cancelImageRequest(request) }
            request = nil
        }
    }
}

private struct DeliveryStatusIcon: View {
    let state: DeliveryState
    var pending = false
    var failed = false
    @ScaledMetric(relativeTo: .caption2) private var iconWidth: CGFloat = 18
    @ScaledMetric(relativeTo: .caption2) private var iconHeight: CGFloat = 15

    var body: some View {
        Image(systemName: failed ? "envelope" : pending ? "clock" : state.symbol)
            .foregroundStyle(failed ? Color.red : state == .submitted ? .gray : .green)
            .frame(width: iconWidth, height: iconHeight)
            .transaction { $0.animation = nil }
            .accessibilityLabel(Text(failed ? AppLanguage.text("发送失败") : pending ? AppLanguage.text("发送中") : state.label))
    }
}

enum ChatImageThumbnails {
    private static func file(for id: String, accountKey: String?) -> URL? {
        guard let accountKey, id.range(of: #"^[a-f0-9]{48}$"#, options: .regularExpression) != nil else { return nil }
        return try? ShareInbox.sharedThumbnail(for: id, accountKey: accountKey)
    }

    static func image(for id: String, accountKey: String?) -> UIImage? {
        file(for: id, accountKey: accountKey).flatMap { UIImage(contentsOfFile: $0.path) }
    }

    static func displaySize(for size: CGSize) -> CGSize? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let scale = 220 / max(size.width, size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    static func dimensions(for id: String, accountKey: String?) -> CGSize? {
        file(for: id, accountKey: accountKey).flatMap(dimensions(at:))
    }

    static func dimensions(at url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return ChatAttachment.imageDimensions(source)
    }

    static func size(for id: String, accountKey: String?) -> Int64 {
        guard let file = file(for: id, accountKey: accountKey),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return 0 }
        return Int64(size)
    }

    static func remove(_ id: String, accountKey: String?) {
        if let file = file(for: id, accountKey: accountKey) { try? FileManager.default.removeItem(at: file) }
    }

    static func save(_ image: UIImage, for id: String, accountKey: String?) throws {
        guard let file = file(for: id, accountKey: accountKey), let data = image.jpegData(compressionQuality: 0.84) else {
            throw AttachmentError.download
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
    }

    static func preserve(from original: URL, accountKey: String) throws {
        let id = original.deletingLastPathComponent().lastPathComponent
        if image(for: id, accountKey: accountKey) != nil { return }
        guard let thumbnail = chatPhotoImage(original, maxPixels: 660) else { throw AttachmentError.download }
        try save(thumbnail, for: id, accountKey: accountKey)
    }
}

private func chatPhotoImage(_ file: URL, maxPixels: Int) -> UIImage? {
    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(file as CFURL, sourceOptions) else { return nil }
    return chatPhotoThumbnail(source, maxPixels: maxPixels)
}

private func chatPhotoThumbnail(_ source: CGImageSource, maxPixels: Int) -> UIImage? {
    let options = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixels
    ] as CFDictionary
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
    return UIImage(cgImage: image)
}

private struct ChatImageGallery: View {
    struct Selection: Identifiable {
        let id: UUID
        let media: [OutgoingMessage]
        let thumbnail: UIImage?
    }

    let model: PhoneModel
    let selection: Selection
    let peerName: String
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var closing = false
    @State private var files: [UUID: URL] = [:]
    @State private var failedID: UUID?
    @State private var storedThumbnails: [UUID: UIImage] = [:]
    @State private var retry = 0
    @State private var currentID: UUID?
    @State private var forwarding: ChatPhotoPreviewItem?
    @State private var forwardCompleted = false
    @State private var didForward = false

    private var selectedID: UUID { currentID ?? selection.id }

    private var current: OutgoingMessage? {
        selection.media.first { $0.id == selectedID }
    }

    private func adjacentPhotos(to id: UUID) -> [OutgoingMessage] {
        guard let index = selection.media.firstIndex(where: { $0.id == id }) else { return [] }
        return [index - 1, index + 1].compactMap { neighbor in
            guard selection.media.indices.contains(neighbor),
                  selection.media[neighbor].attachment?.isImage == true else { return nil }
            return selection.media[neighbor]
        }
    }

    private var pages: [PhotoPage] {
        let neighboring = Set(adjacentPhotos(to: selectedID).map(\.id))
        return selection.media.map { item in
            let source: PhotoPage.Source
            if let file = files[item.id] {
                source = item.attachment?.isVideo == true ? .video(file) : .file(file)
            } else {
                source = .waiting(item.id)
            }
            let thumbnail = storedThumbnails[item.id]
                ?? (item.id == selection.id ? selection.thumbnail : nil)
                ?? (neighboring.contains(item.id) ? MessageBubble.cachedThumbnail(for: item.id, account: model.account) : nil)
            return PhotoPage(id: item.id.uuidString, source: source, placeholder: thumbnail)
        }
    }

    private struct LoadRequest: Equatable {
        let id: UUID
        let retry: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .leading) {
                if let current {
                    VStack(spacing: 2) {
                        Text(current.incoming == true ? peerName : (model.account?.user ?? AppLanguage.text("我")))
                            .font(.headline)
                        Text(current.hasKnownTime
                             ? current.sentAt.formatted(.dateTime.year().month().day().hour().minute().locale(AppLanguage.formattingLocale))
                             : AppLanguage.text("时间未知"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 56)
                    .frame(maxWidth: .infinity)
                }
                Button(AppLanguage.text("关闭"), systemImage: "xmark", action: dismissPreview)
                    .labelStyle(.iconOnly)
                    .frame(width: 48, height: 44)
            }
            .frame(height: 52)

            PhotoPager(items: pages, selection: selectedID.uuidString, close: dismissPreview,
                       canConfigureVideoAudio: { !model.voice.phase.active }, preloadsAdjacentImages: true) {
                currentID = UUID(uuidString: $0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if files[selectedID] == nil, storedThumbnails[selectedID] == nil {
                    if failedID == selectedID {
                        Button { retry += 1 } label: {
                            Image(systemName: "arrow.clockwise")
                                .padding(12)
                                .background(.black.opacity(0.75), in: .circle)
                        }
                        .accessibilityLabel(AppLanguage.text("重试"))
                    } else if selection.thumbnail == nil || selectedID != selection.id {
                        ProgressView().tint(.white).allowsHitTesting(false)
                    }
                }
            }

            HStack(spacing: 34) {
                if let file = files[selectedID] {
                    ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel(Text("Share"))
                    Button { forwarding = ChatPhotoPreviewItem(id: selectedID, file: file) } label: { Image(systemName: "arrowshape.turn.up.right") }
                        .accessibilityLabel(AppLanguage.text("转发"))
                }
            }
            .font(.title2)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
        }
        .foregroundStyle(.white)
        .scaleEffect(visible || reduceMotion ? 1 : 0.98)
        .opacity(visible ? 1 : 0)
        .background(Color.black.opacity(visible ? 1 : 0).ignoresSafeArea())
        .presentationBackground(.clear)
        .environment(\.colorScheme, .dark)
        .accessibilityAction(.escape, dismissPreview)
        .onAppear {
            guard !closing else { return }
            withAnimation(.easeOut(duration: 0.23)) { visible = true }
        }
        .task(id: LoadRequest(id: selectedID, retry: retry)) {
            await loadNearby(selectedID)
        }
        .sheet(item: $forwarding, onDismiss: {
            if forwardCompleted {
                forwardCompleted = false
                didForward = true
            }
        }) { item in
            ChatPhotoForwardSheet(model: model, files: [item.file]) {
                forwardCompleted = true
                forwarding = nil
            }
        }
        .alert(AppLanguage.text("已发送"), isPresented: $didForward) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        }
    }

    private func dismissPreview() {
        guard !closing else { return }
        closing = true
        withAnimation(.easeInOut(duration: 0.20)) {
            visible = false
        } completion: {
            close()
        }
    }

    private func loadNearby(_ id: UUID) async {
        let neighbors = adjacentPhotos(to: id)
        let nearby = neighbors + selection.media.filter { $0.id == id }
        var thumbnails: [UUID: UIImage] = [:]
        for item in nearby {
            guard let attachment = item.attachment, attachment.isImage,
                  let image = storedThumbnails[item.id]
                    ?? ChatImageThumbnails.image(for: attachment.localFileID, accountKey: model.storageAccountKey) else { continue }
            thumbnails[item.id] = image
        }
        storedThumbnails = thumbnails
        for item in nearby where files[item.id] == nil {
            guard let attachment = item.attachment, let service = model.attachmentService(for: attachment),
                  let url = try? service.localFile(attachment, outgoing: item.incoming != true),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            files[item.id] = url
        }
        await loadSelected(id)
        for item in neighbors where files[item.id] == nil && storedThumbnails[item.id] == nil {
            guard !Task.isCancelled else { return }
            guard let attachment = item.attachment, let service = model.attachmentService(for: attachment) else { continue }
            let file = try? await service.file(attachment, outgoing: item.incoming != true)
            if Task.isCancelled { return }
            files[item.id] = file
        }
    }

    private func loadSelected(_ id: UUID) async {
        guard let message = selection.media.first(where: { $0.id == id }),
              files[id] == nil || message.incoming == true,
              let attachment = message.attachment, let service = model.attachmentService(for: attachment) else { return }
        failedID = nil
        if files[id] == nil, storedThumbnails[id] != nil { return }
        do {
            let file = try await service.file(attachment, outgoing: message.incoming != true)
            try Task.checkCancellation()
            files[id] = file
        } catch {
            if !Task.isCancelled { failedID = id }
        }
    }
}

private struct ChatPhotoPreviewItem: Identifiable {
    let id: UUID
    let file: URL
}

private struct PhotoPage {
    enum Source: Equatable {
        case file(URL)
        case video(URL)
        case waiting(UUID)
        case photo(UUID, UIImage)
        case library(PHAsset)

        var cacheKey: String {
            switch self {
            case .file(let url), .video(let url): return url.absoluteString
            case .waiting(let id), .photo(let id, _): return id.uuidString
            case .library(let asset): return asset.localIdentifier
            }
        }

        @MainActor
        func image() async -> UIImage? {
            switch self {
            case .video, .waiting: return nil
            case .photo(_, let image): return image
            case .file(let url):
                return await Task.detached(priority: .userInitiated) {
                    chatPhotoImage(url, maxPixels: 2000)
                }.value
            case .library(let asset):
                return await withCheckedContinuation { continuation in
                    let options = PHImageRequestOptions()
                    options.deliveryMode = .highQualityFormat
                    options.resizeMode = .fast
                    options.isNetworkAccessAllowed = true
                    PHImageManager.default().requestImage(for: asset,
                        targetSize: CGSize(width: 2000, height: 2000),
                        contentMode: .aspectFit, options: options
                    ) { image, info in
                        guard (info?[PHImageResultIsDegradedKey] as? Bool) != true else { return }
                        continuation.resume(returning: image)
                    }
                }
            }
        }
    }

    let id: String
    let source: Source
    var placeholder: UIImage? = nil
}

private struct PhotoPager: UIViewControllerRepresentable {
    let items: [PhotoPage]
    let selection: String
    let close: () -> Void
    let canConfigureVideoAudio: () -> Bool
    var preloadsAdjacentImages = false
    let selected: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(pager: self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.view.backgroundColor = .black
        context.coordinator.apply(self, to: controller)
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.apply(self, to: controller)
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        private var pager: PhotoPager
        private var paging = false
        private var pending: PhotoPager?
        private let cache = NSCache<NSString, UIImage>()
        private var prefetch: [URL: Task<Void, Never>] = [:]

        init(pager: PhotoPager) {
            self.pager = pager
            cache.totalCostLimit = 48 * 1024 * 1024
        }

        func apply(_ newPager: PhotoPager, to controller: UIPageViewController) {
            if paging {
                pending = newPager
                return
            }
            pager = newPager
            let item = pager.items.first { $0.id == pager.selection } ?? pager.items.first
            guard let item else { return }
            preloadPhotos(around: item.id)
            let visible = controller.viewControllers?.first as? PhotoPageController
            if let visible, visible.item.id == item.id, visible.item.source == item.source {
                visible.updateWaitingThumbnail(item.placeholder)
                return
            }
            let next = page(item)
            visible?.setPlaybackVisible(false)
            controller.setViewControllers([next], direction: .forward, animated: false) { [weak controller, weak next] _ in
                guard let controller, let next, controller.viewIfLoaded?.window != nil,
                      controller.viewControllers?.first === next else { return }
                next.setPlaybackVisible(true)
            }
        }

        private func preloadPhotos(around id: String) {
            guard pager.preloadsAdjacentImages,
                  let index = pager.items.firstIndex(where: { $0.id == id }) else { return }
            let nearby: Set<URL> = Set([index - 1, index + 1].compactMap { neighbor in
                guard pager.items.indices.contains(neighbor),
                      case .file(let url) = pager.items[neighbor].source else { return nil }
                return url
            })
            for url in Array(prefetch.keys) where !nearby.contains(url) {
                prefetch.removeValue(forKey: url)?.cancel()
            }
            for url in nearby {
                let key = url.absoluteString as NSString
                guard prefetch[url] == nil, cache.object(forKey: key) == nil else { continue }
                prefetch[url] = Task { [weak self] in
                    let image = await PhotoPage.Source.file(url).image()
                    guard !Task.isCancelled, let self else { return }
                    self.prefetch[url] = nil
                    if let image, let frame = image.cgImage {
                        self.cache.setObject(image, forKey: key, cost: frame.bytesPerRow * frame.height)
                    }
                }
            }
        }

        deinit {
            for task in prefetch.values { task.cancel() }
        }

        private func page(_ item: PhotoPage) -> PhotoPageController {
            PhotoPageController(item: item, cache: cache, canConfigureVideoAudio: {
                [weak self] in self?.pager.canConfigureVideoAudio() ?? false
            }) { [weak self] in self?.pager.close() }
        }

        private func adjacent(to viewController: UIViewController, by offset: Int) -> UIViewController? {
            guard let current = viewController as? PhotoPageController,
                  let index = pager.items.firstIndex(where: { $0.id == current.item.id }),
                  pager.items.indices.contains(index + offset) else { return nil }
            return page(pager.items[index + offset])
        }

        func pageViewController(_ controller: UIPageViewController,
                                viewControllerBefore viewController: UIViewController) -> UIViewController? {
            adjacent(to: viewController, by: -1)
        }

        func pageViewController(_ controller: UIPageViewController,
                                viewControllerAfter viewController: UIViewController) -> UIViewController? {
            adjacent(to: viewController, by: 1)
        }

        func pageViewController(_ controller: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
            paging = true
        }

        func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            paging = false
            let visible = controller.viewControllers?.first as? PhotoPageController
            if let pending {
                self.pending = nil
                apply(PhotoPager(items: pending.items, selection: visible?.item.id ?? pending.selection,
                                     close: pending.close, canConfigureVideoAudio: pending.canConfigureVideoAudio,
                                     preloadsAdjacentImages: pending.preloadsAdjacentImages,
                                     selected: pending.selected), to: controller)
            }
            if let current = controller.viewControllers?.first as? PhotoPageController,
               controller.viewIfLoaded?.window != nil {
                current.setPlaybackVisible(true)
            }
            if completed, let visible { pager.selected(visible.item.id) }
        }
    }
}

@MainActor
private final class PhotoPageController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let item: PhotoPage
    private let cache: NSCache<NSString, UIImage>
    private let close: () -> Void
    private let canConfigureVideoAudio: () -> Bool
    private let photo = UIImageView()
    private var loading: Task<Void, Never>?
    private var player: AVPlayer?
    private var playButton: UIButton?
    private var slider: UISlider?
    private var timeLabel: UILabel?
    private var playerObserver: Any?
    private var seeking = false
    private var isVisible = false
    private var videoRequest: PHImageRequestID?

    init(item: PhotoPage, cache: NSCache<NSString, UIImage>, canConfigureVideoAudio: @escaping () -> Bool,
         close: @escaping () -> Void) {
        self.item = item
        self.cache = cache
        self.canConfigureVideoAudio = canConfigureVideoAudio
        self.close = close
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    func updateWaitingThumbnail(_ image: UIImage?) {
        guard case .waiting = item.source, let image else { return }
        photo.image = image
    }

    override func loadView() {
        if case .video(let file) = item.source {
            loadVideo(AVPlayerItem(url: file))
            return
        }
        if case .library(let asset) = item.source, asset.mediaType == .video {
            loadVideo(nil)
            return
        }
        let scroll = UIScrollView()
        view = scroll
        scroll.backgroundColor = .black
        scroll.delegate = self
        scroll.maximumZoomScale = 5
        scroll.panGestureRecognizer.isEnabled = false
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        photo.contentMode = .scaleAspectFit
        photo.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(photo)
        NSLayoutConstraint.activate([
            photo.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            photo.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            photo.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            photo.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            photo.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            photo.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor)
        ])
        scroll.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(closeOnTap)))

        let key = item.source.cacheKey as NSString
        if let image = cache.object(forKey: key) {
            photo.image = image
        } else {
            photo.image = item.placeholder
            let source = item.source
            loading = Task { [weak self] in
                let image = await source.image()
                guard !Task.isCancelled, let self, let image else { return }
                UIView.performWithoutAnimation { self.photo.image = image }
                if let cg = image.cgImage {
                    self.cache.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
                }
            }
        }
    }

    private func loadVideo(_ video: AVPlayerItem?) {
        let player = AVPlayer(playerItem: video)
        let surface = ChatVideoSurface()
        surface.backgroundColor = .black
        surface.playerLayer.player = player
        surface.playerLayer.videoGravity = .resizeAspect
        view = surface
        self.player = player

        let button = UIButton(type: .system)
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        button.layer.cornerRadius = 22
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addTarget(self, action: #selector(toggleVideo), for: .touchUpInside)
        let slider = UISlider()
        slider.isEnabled = false
        slider.minimumTrackTintColor = .white
        slider.accessibilityLabel = AppLanguage.text("播放进度")
        slider.addTarget(self, action: #selector(updateScrubTime), for: .valueChanged)
        slider.addTarget(self, action: #selector(seekVideo), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        let time = UILabel()
        time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        time.textColor = .white
        time.text = "0:00 / –:––"
        time.setContentHuggingPriority(.required, for: .horizontal)

        let controls = UIStackView(arrangedSubviews: [button, slider, time])
        controls.axis = .horizontal
        controls.alignment = .center
        controls.spacing = 10
        controls.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        controls.layer.cornerRadius = 12
        controls.isLayoutMarginsRelativeArrangement = true
        controls.layoutMargins = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 10)
        controls.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(controls)
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 12),
            controls.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -12),
            controls.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -12),
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44)
        ])
        self.slider = slider
        timeLabel = time
        if case .video = item.source {
            let tap = UITapGestureRecognizer(target: self, action: #selector(closeOnTap))
            tap.delegate = self
            surface.addGestureRecognizer(tap)
        }
        playButton = button
        updateVideoButton(playing: false)
        NotificationCenter.default.addObserver(self, selector: #selector(videoFinished(_:)),
                                               name: .AVPlayerItemDidPlayToEndTime, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setPlaybackVisible(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        setPlaybackVisible(false)
    }

    func setPlaybackVisible(_ visible: Bool) {
        guard let player, visible != isVisible else { return }
        isVisible = visible
        if !visible {
            if let playerObserver {
                player.removeTimeObserver(playerObserver)
                self.playerObserver = nil
            }
            player.pause()
            updateVideoButton(playing: false)
        } else {
            playerObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 4), queue: .main
            ) { [weak self] time in
                MainActor.assumeIsolated { self?.updateTimeline(time.seconds) }
            }
            if player.currentItem != nil {
                playVideo(player)
            } else {
                requestLibraryVideo()
            }
        }
    }

    private func updateTimeline(_ elapsed: Double) {
        guard let slider, let duration = player?.currentItem?.duration.seconds,
              duration.isFinite, duration > 0, !slider.isTracking, !seeking else { return }
        slider.maximumValue = Float(duration)
        slider.isEnabled = true
        slider.value = Float(elapsed.isFinite ? max(0, elapsed) : 0)
        showTime(Double(slider.value), duration: duration)
    }

    private func showTime(_ elapsed: Double, duration: Double) {
        let format = Duration.TimeFormatStyle.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)
        let position = Duration.seconds(elapsed.rounded(.down)).formatted(format)
        let total = Duration.seconds(duration.rounded(.down)).formatted(format)
        timeLabel?.text = position + " / " + total
        slider?.accessibilityValue = timeLabel?.text
    }

    @objc private func updateScrubTime() {
        guard let slider else { return }
        showTime(Double(slider.value), duration: Double(slider.maximumValue))
        if !slider.isTracking { seekVideo() }
    }

    @objc private func seekVideo() {
        guard let slider, let player, slider.isEnabled else { return }
        seeking = true
        player.seek(to: CMTime(seconds: Double(slider.value), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.seeking = false }
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let hit = touch.view else { return true }
        return ![playButton as UIControl?, slider as UIControl?].compactMap { $0 }
            .contains { hit === $0 || hit.isDescendant(of: $0) }
    }

    private func updateVideoButton(playing: Bool) {
        playButton?.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill"), for: .normal)
        playButton?.accessibilityLabel = AppLanguage.text(playing ? "暂停" : "播放")
    }

    @objc private func toggleVideo() {
        guard isVisible, let player else { return }
        guard player.currentItem != nil else {
            requestLibraryVideo()
            return
        }
        if player.rate != 0 {
            player.pause()
            updateVideoButton(playing: false)
        } else {
            playVideo(player)
        }
    }

    private func playVideo(_ player: AVPlayer) {
        if canConfigureVideoAudio() {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback,
                                                            options: .mixWithOthers)
        }
        player.play()
        updateVideoButton(playing: true)
    }

    private func requestLibraryVideo() {
        guard videoRequest == nil, let player, case .library(let asset) = item.source else { return }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        playButton?.isEnabled = false
        videoRequest = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { [weak self] item, _ in
            Task { @MainActor in
                guard let self else { return }
                self.videoRequest = nil
                self.playButton?.isEnabled = true
                guard let item else {
                    self.playButton?.setImage(UIImage(systemName: "arrow.clockwise"), for: .normal)
                    self.playButton?.accessibilityLabel = AppLanguage.text("重试")
                    return
                }
                player.replaceCurrentItem(with: item)
                if self.isVisible { self.playVideo(player) }
            }
        }
    }

    @objc private func videoFinished(_ notification: Notification) {
        guard let ended = notification.object as? AVPlayerItem, ended === player?.currentItem else { return }
        player?.seek(to: .zero)
        updateVideoButton(playing: false)
    }

    deinit {
        if let playerObserver { player?.removeTimeObserver(playerObserver) }
        loading?.cancel()
        if let videoRequest { PHImageManager.default().cancelImageRequest(videoRequest) }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        scrollView.panGestureRecognizer.isEnabled = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
    }

    @objc private func closeOnTap() { close() }
}

private final class ChatVideoSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct ChatPhotoForwardSheet: View {
    @ObservedObject var model: PhoneModel
    let files: [URL]
    var message: OutgoingMessage? = nil
    var title: String.LocalizationValue = "转发"
    var sentFile: (URL) -> Void = { _ in }
    let sent: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var recipient = ""
    @State private var forwarding = false
    @State private var failure: String?
    @State private var selected: [String] = []
    @State private var sentRecipients: [Int: Set<String>] = [:]

    private var selectionLocked: Bool { !sentRecipients.isEmpty }

    private var number: String { recipient.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var contacts: [String: SIPContact] {
        SIPContact.byRecipient(model.contactsData, account: model.account)
    }

    private var recipients: [String] {
        guard let account = model.account else { return [] }
        return ShareInbox.Session(host: account.host, port: account.port, user: account.user,
                                  recipients: model.shareRecipients(account: account, contacts: contacts))
            .recipientsByRecentShare().map(\.number)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField(AppLanguage.text("账号 ID"), text: $recipient)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(selectionLocked)
                        Button {
                            selected.append(number)
                            recipient = ""
                        } label: {
                            Image(systemName: "plus.circle")
                                .accessibilityLabel(AppLanguage.text("添加联系人"))
                        }
                        .buttonStyle(.borderless)
                        .disabled(selectionLocked || !SIPAccount.validUser(number) ||
                                  number == model.account?.user || selected.contains(number))
                    }
                    if forwarding { ProgressView() }
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
                let listed = recipients
                Section(AppLanguage.text("通讯录")) {
                    ForEach(listed + selected.filter { !listed.contains($0) }, id: \.self) { user in
                        recipientRow(user, contact: contacts[user])
                    }
                }
            }
            .disabled(forwarding)
            .navigationTitle(AppLanguage.text(title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { dismiss() }.disabled(forwarding)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLanguage.text("发送")) {
                        let destinations = selected
                        forwarding = true
                        failure = nil
                        Task { await forward(to: destinations) }
                    }
                    .disabled(forwarding || model.account == nil ||
                              selected.isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(forwarding)
    }

    private func recipientRow(_ user: String, contact: SIPContact?) -> some View {
        let isSelected = selected.contains(user)
        let name = contact?.displayName(fallback: user) ?? user
        return Button {
            if isSelected { selected.removeAll { $0 == user } }
            else { selected.append(user) }
        } label: {
            HStack(spacing: 12) {
                ContactAvatar(data: contact?.avatar, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(.primary)
                    if name != user { Text(user).font(.footnote).foregroundStyle(.secondary) }
                }
                Spacer()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(selectionLocked && !isSelected)
    }

    private func forward(to destinations: [String]) async {
        defer { forwarding = false }
        guard let identity = model.account?.identity else { return }
        var errors: [String: String] = [:]
        do {
            let count = message == nil ? files.count : 1
            for index in 0..<count {
                let remaining = destinations.filter {
                    sentRecipients[index]?.contains($0) != true && errors[$0] == nil
                }
                guard !remaining.isEmpty else { continue }
                let (text, media) = try await content(at: index)
                for destination in remaining {
                    guard model.account?.identity == identity else { return }
                    if await model.send(to: destination, text: text, media: media, forwarded: true) {
                        sentRecipients[index, default: []].insert(destination)
                    } else {
                        errors[destination] = model.error ?? AttachmentError.upload.localizedDescription
                        model.error = nil
                    }
                }
            }
            if !errors.isEmpty {
                failure = destinations.compactMap { destination in
                    errors[destination].map { "\(destination) · \($0)" }
                }.joined(separator: "\n")
                return
            }
            for file in files { sentFile(file) }
            sent()
        } catch {
            failure = error.localizedDescription
        }
    }
    private func content(at index: Int) async throws -> (String, DraftMedia?) {
        if let message {
            guard let attachment = message.attachment else { return (message.text, nil) }
            guard let service = model.attachmentService else { throw AttachmentError.configuration }
            let file = try await service.file(attachment, outgoing: message.incoming != true)
            let media = try DraftMedia.read(file, kind: attachment.kind, name: attachment.name, copyVideo: false)
            return ("", media)
        }
        let file = files[index]
        let kind: MediaKind = ShareInbox.isVideo(named: file.lastPathComponent) ? .file : .image
        return ("", try DraftMedia.read(file, kind: kind, name: file.lastPathComponent, copyVideo: false))
    }

}

private struct ChatQuoteLabel: View {
    let quote: ChatQuote
    let source: OutgoingMessage?
    let sender: String?
    let service: AttachmentService?
    var compact = false

    private var photo: OutgoingMessage? {
        source?.attachment?.isImage == true ? source : nil
    }
    @State private var thumbnail: UIImage?

    var body: some View {
        HStack(spacing: 7) {
            if photo != nil {
                let size: CGFloat = compact ? 30 : 34
                Group {
                    if let thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: size, height: size)
                .background(.primary.opacity(0.06))
                .clipShape(.rect(cornerRadius: 4))
                .accessibilityHidden(true)
            } else {
                Image(systemName: "quote.opening")
            }
            VStack(alignment: .leading, spacing: 2) {
                if let sender { Text(sender).fontWeight(.semibold) }
                Text(source?.summary ?? quote.summary).lineLimit(2)
            }
        }
        .font(compact ? .caption2 : .caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.primary.opacity(0.08), in: .rect(cornerRadius: 5))
        .task(id: photo?.id) {
            thumbnail = nil
            guard let photo, let attachment = photo.attachment else { return }
            let local = try? service?.localFile(attachment, outgoing: photo.incoming != true)
            let key = attachment.localFileID
            let accountKey = service?.account.storageKey
            let image = await Task.detached(priority: .utility) {
                ChatImageThumbnails.image(for: key, accountKey: accountKey) ?? local.flatMap { chatPhotoImage($0, maxPixels: 100) }
            }.value
            if !Task.isCancelled { thumbnail = image }
        }
    }
}

private struct MessageBubble: View {
    let model: PhoneModel
    let message: OutgoingMessage
    let playback: ChatVoicePlayback
    let quoteSource: OutgoingMessage?
    let quoteSender: String?
    let imageDisplaySize: CGSize?
    let photoPreparing: Bool
    @Binding var preview: URL?
    let quoteMessage: () -> Void
    let jumpToQuote: () -> Void
    let forward: () -> Void
    let resend: () -> Void
    let delete: () -> Void
    let openGallery: (UIImage?) -> Void
    @State private var downloading = false
    @State private var thumbnail: UIImage?
    @State private var measuredDuration: Double?
    @State private var imageUnavailable = false
    @State private var thumbnailRetry = 0
    @State private var thumbnailRevision: Int?

    private struct ThumbnailRequest: Hashable {
        let accountAndMessage: String
        let attachmentURL: URL?
        let retry: Int
        let cacheRevision: Int
        let photoPreparing: Bool
    }

    private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private static let documentTextCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 200
        return cache
    }()

    static func clearThumbnailCache() {
        thumbnailCache.removeAllObjects()
        documentTextCache.removeAllObjects()
    }

    static func storeThumbnail(_ image: UIImage, for id: UUID, account: SIPAccount) {
        guard let pixels = image.cgImage else { return }
        thumbnailCache.setObject(image, forKey: thumbnailKey(for: id, account: account),
                                 cost: pixels.bytesPerRow * pixels.height)
    }

    static func cachedThumbnail(for id: UUID, account: SIPAccount?) -> UIImage? {
        thumbnailCache.object(forKey: thumbnailKey(for: id, account: account))
    }

    private static func thumbnailKey(for id: UUID, account: SIPAccount?) -> NSString {
        ((account?.identity ?? "") + "/" + id.uuidString) as NSString
    }

    private var thumbnailKey: NSString {
        Self.thumbnailKey(for: message.id, account: model.account)
    }

    private var incoming: Bool { message.incoming == true }
    @State private var documentText: String?

    private var documentSuffix: String? {
        guard let attachment = message.attachment, attachment.kind == .file else { return nil }
        let suffix = (attachment.name as NSString).pathExtension.lowercased()
        return ["pdf", "txt"].contains(suffix) ? suffix : nil
    }

    private var hasVisualPreview: Bool { message.hasVisualPreview }

    var body: some View {
        VStack(alignment: incoming ? .leading : .trailing, spacing: 3) {
            if let quote = message.quote {
                Button(action: jumpToQuote) {
                    ChatQuoteLabel(quote: quote, source: quoteSource, sender: quoteSender,
                                   service: model.attachmentService, compact: true)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            if let record = message.callLog {
                withMessageMenu(
                    HStack(spacing: 10) {
                        Image(systemName: incoming ? "phone.arrow.down.left" : "phone.arrow.up.right")
                            .font(.title3)
                            .foregroundStyle(record.result == .connected ? Color.accentColor : .red)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(AppLanguage.text("语音通话")).font(.subheadline.weight(.medium))
                            Text(record.summary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                )
            } else if let attachment = message.attachment, attachment.isImage {
                imageAttachment(attachment)
            } else if message.attachment == nil, let url = WebLinkCard.firstURL(in: message.text) {
                withMessageMenu(WebLinkCard(url: url, accountKey: model.storageAccountKey, message: message.text))
            } else {
                withMessageMenu(
                    otherContent
                        .padding(.horizontal, hasVisualPreview ? 0 : 14)
                        .padding(.vertical, hasVisualPreview ? 0 : 9)
                        .foregroundStyle(incoming || hasVisualPreview || documentSuffix != nil ? Color.primary : .white)
                        .background(hasVisualPreview ? Color.clear :
                                    (incoming || documentSuffix != nil
                                        ? Color(uiColor: .secondarySystemBackground) : .accentColor),
                                    in: RoundedRectangle(cornerRadius: 18))
                )
            }
            HStack(spacing: 5) {
                Text(message.hasKnownTime ? message.sentAt.shortCommunicationTime : AppLanguage.text("时间未知"))
                    .foregroundStyle(.secondary)
                if !incoming && message.callLog == nil {
                    DeliveryStatusIcon(state: message.delivery ?? .submitted,
                                       pending: message.isSending, failed: message.didFailSending)
                }
            }
            .font(.caption2)
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity, alignment: incoming ? .leading : .trailing)
        .padding(incoming ? .trailing : .leading, 42)
        .task(id: ThumbnailRequest(accountAndMessage: thumbnailKey as String, attachmentURL: message.attachment?.url,
                                   retry: thumbnailRetry, cacheRevision: model.attachmentCacheRevision, photoPreparing: photoPreparing)) {
            guard !photoPreparing, let attachment = message.attachment, hasVisualPreview || documentSuffix != nil else { return }
            if thumbnailRevision != model.attachmentCacheRevision {
                thumbnailRevision = model.attachmentCacheRevision
                thumbnail = nil
                documentText = nil
            }
            if documentSuffix == "txt" {
                await loadDocumentText(attachment)
            } else {
                await loadThumbnail(attachment)
            }
        }
    }

    @ViewBuilder
    private var otherContent: some View {
        if let attachment = message.attachment {
            if attachment.kind == .voice {
                voiceAttachment(attachment)
            } else if attachment.isVideo {
                videoAttachment(attachment)
            } else if let documentSuffix {
                documentAttachment(attachment, suffix: documentSuffix)
            } else {
                Button { openFile(attachment) } label: {
                    if downloading { ProgressView() }
                    else { Label(attachment.name, systemImage: attachment.kind.icon) }
                }
                .buttonStyle(.plain)
                .disabled(downloading)
            }
        } else if let name = message.pendingAttachmentName {
            Label(name, systemImage: "paperclip")
        } else {
            Text(message.text)
        }
    }

    private func withMessageMenu<Content: View>(_ content: Content) -> some View {
        content
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 8))
            .contextMenu {
                if message.callLog == nil {
                    if message.didFailSending {
                        Button(AppLanguage.text("重新发送"), systemImage: "arrow.clockwise", action: resend)
                    }
                    if message.cpimID.flatMap(MQTTMessage.reference) != nil, !message.isSending, !message.didFailSending {
                        Button(AppLanguage.text("引用"), systemImage: "quote.bubble", action: quoteMessage)
                            .disabled(model.account == nil)
                    }
                    Button(AppLanguage.text("转发"), systemImage: "arrowshape.turn.up.right", action: forward)
                        .disabled(model.account == nil || message.isSending || message.pendingAttachmentName != nil)
                    if message.attachment == nil && message.pendingAttachmentName == nil {
                        Button(AppLanguage.text("复制"), systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = message.text
                        }
                    }
                }
                Button(role: .destructive, action: delete) {
                    Label(AppLanguage.text("删除消息"), systemImage: "trash")
                }
                .disabled(message.status == OutgoingMessage.sendingLocally)
            }
    }

    @ViewBuilder
    private func imageAttachment(_ attachment: ChatAttachment) -> some View {
        let thumbnail = thumbnail ?? Self.thumbnailCache.object(forKey: thumbnailKey)
        let size = imageDisplaySize ?? thumbnail.flatMap { ChatImageThumbnails.displaySize(for: $0.size) }
            ?? CGSize(width: 220, height: 220)
        if let thumbnail {
            withMessageMenu(
                Button { openGallery(thumbnail) } label: {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                        .frame(width: size.width, height: size.height)
                        .clipShape(.rect(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(attachment.name)
            )
        } else if imageUnavailable {
            withMessageMenu(
                Button { thumbnailRetry += 1 } label: {
                    Label(attachment.name, systemImage: "arrow.clockwise")
                        .lineLimit(2)
                        .frame(width: size.width, height: size.height)
                }
                .buttonStyle(.plain)
            )
        } else {
            withMessageMenu(ProgressView().frame(width: size.width, height: size.height))
        }
    }

    private func videoAttachment(_ attachment: ChatAttachment) -> some View {
        Button { openGallery(thumbnail ?? Self.thumbnailCache.object(forKey: thumbnailKey)) } label: {
            ZStack {
                Color(uiColor: .secondarySystemBackground)
                if let image = thumbnail ?? Self.thumbnailCache.object(forKey: thumbnailKey) {
                    Image(uiImage: image).resizable().scaledToFill()
                }
                if downloading {
                    ProgressView().tint(.white)
                        .padding(10)
                        .background(.black.opacity(0.65), in: .circle)
                } else {
                    Image(systemName: "play.fill")
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(.black.opacity(0.65), in: .circle)
                }
            }
            .frame(width: 220, height: 150)
            .clipShape(.rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(downloading)
        .accessibilityLabel(AppLanguage.text("视频"))
    }

    private func voiceAttachment(_ attachment: ChatAttachment) -> some View {
        Button {
            if playback.activeID == message.id {
                playback.stop()
            } else {
                Task {
                    downloading = true
                    defer { downloading = false }
                    do {
                        let file = try await attachmentFile(attachment)
                        guard !model.voice.phase.active else { return }
                        try playback.toggle(id: message.id, file: file)
                    } catch { model.error = error.localizedDescription }
                }
            }
        } label: {
            VoiceMessageLabel(playback: playback, messageID: message.id,
                              duration: measuredDuration ?? attachment.duration,
                              downloading: downloading)
        }
        .buttonStyle(.plain)
        .disabled(downloading || model.voice.phase.active)
        .task(id: attachment.url) {
            guard attachment.duration == nil, measuredDuration == nil, !downloading else { return }
            downloading = true
            defer { downloading = false }
            guard let file = try? await attachmentFile(attachment),
                  let duration = try? await AVURLAsset(url: file).load(.duration).seconds,
                  duration.isFinite, duration > 0 else { return }
            measuredDuration = duration
        }
    }

    private func documentAttachment(_ attachment: ChatAttachment, suffix: String) -> some View {
        Button { openFile(attachment) } label: {
            VStack(alignment: .leading, spacing: 7) {
                Group {
                    if let thumbnail = thumbnail ?? Self.thumbnailCache.object(forKey: thumbnailKey) {
                        Image(uiImage: thumbnail).resizable().scaledToFit()
                    } else if let text = documentText ?? Self.documentTextCache.object(forKey: thumbnailKey).map({ $0 as String }),
                              !text.isEmpty {
                        Text(text)
                            .font(.caption.monospaced())
                            .lineLimit(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    } else {
                        Image(systemName: suffix == "pdf" ? "doc.richtext" : "doc.plaintext")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 180, height: 112)
                .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(Color.primary)
                Label(attachment.name, systemImage: "doc")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if downloading { ProgressView().controlSize(.small) }
            }
        }
        .buttonStyle(.plain)
        .disabled(downloading)
    }

    private func loadDocumentText(_ attachment: ChatAttachment) async {
        guard documentText == nil, !Task.isCancelled else { return }
        let key = thumbnailKey
        if let cached = Self.documentTextCache.object(forKey: key) {
            documentText = cached.length == 0 ? nil : cached as String
            return
        }
        guard let file = try? await attachmentFile(attachment), !Task.isCancelled else { return }
        let text = await Task.detached(priority: .utility) {
            guard let handle = try? FileHandle(forReadingFrom: file) else { return nil as String? }
            defer { try? handle.close() }
            guard let bytes = try? handle.read(upToCount: 4096) else { return nil }
            let utf16 = bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF])
            let value = utf16 ? String(data: bytes, encoding: .utf16) : String(decoding: bytes, as: UTF8.self)
            return value.map { String($0.prefix(600)).trimmingCharacters(in: .whitespacesAndNewlines) }
        }.value
        if !Task.isCancelled, let text {
            Self.documentTextCache.setObject(text as NSString, forKey: key)
            documentText = text.isEmpty ? nil : text
        }
    }

    private func loadThumbnail(_ attachment: ChatAttachment) async {
        guard thumbnail == nil, !Task.isCancelled else { return }
        let key = thumbnailKey
        let attachmentID = attachment.localFileID
        let accountKey = model.storageAccountKey
        if let cached = Self.thumbnailCache.object(forKey: key) {
            thumbnail = cached
            return
        }
        if attachment.isImage, let stored = ChatImageThumbnails.image(for: attachmentID, accountKey: accountKey) {
            thumbnail = stored
            return
        }
        guard model.storageAccountKey != nil else { return }
        imageUnavailable = false
        do {
            let file = try await attachmentFile(attachment)
            try Task.checkCancellation()
            let image: UIImage?
            if attachment.isVideo {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 660, height: 660)
                image = try await UIImage(cgImage: generator.image(at: .zero).image)
            } else if documentSuffix == "pdf" {
                let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 360, height: 224),
                                                           scale: 1, representationTypes: .thumbnail)
                image = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
            } else {
                let decode = Task.detached(priority: .utility) {
                    guard !Task.isCancelled else { return nil as UIImage? }
                    return chatPhotoImage(file, maxPixels: 660)
                }
                image = await withTaskCancellationHandler {
                    await decode.value
                } onCancel: {
                    decode.cancel()
                }
            }
            try Task.checkCancellation()
            guard let image else { throw AttachmentError.download }
            guard model.storageAccountKey == accountKey else { return }
            if attachment.isImage { try? ChatImageThumbnails.save(image, for: attachmentID, accountKey: accountKey) }
            if let pixels = image.cgImage {
                Self.thumbnailCache.setObject(image, forKey: key, cost: pixels.bytesPerRow * pixels.height)
            }
            thumbnail = image
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { imageUnavailable = true }
        }
    }

    private func openFile(_ attachment: ChatAttachment) {
        downloading = true
        Task {
            defer { downloading = false }
            do { preview = try await attachmentFile(attachment) }
            catch { model.error = error.localizedDescription }
        }
    }

    private func attachmentFile(_ attachment: ChatAttachment) async throws -> URL {
        guard let service = model.attachmentService(for: attachment) else { throw AttachmentError.configuration }
        let id = message.remoteID ?? message.id
        do {
            let local = try service.localFile(attachment, outgoing: !incoming)
            let hadLocalFile = FileManager.default.fileExists(atPath: local.path)
            let file = try await service.file(attachment, outgoing: !incoming)
            if !hadLocalFile {
                model.voice.logActivity("ATTACHMENT Download id=\(id) type=\(attachment.kind.rawValue) status=200")
            }
            return file
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let status: String
            switch error {
            case AttachmentError.downloadHTTP(let code):
                status = (100...599).contains(code) ? String(code) : "Network"
            case is URLError:
                status = "Network"
            case is DiagnosticSubmissionError:
                status = "Auth"
            case AttachmentError.download:
                status = "InvalidFile"
            default:
                status = "LocalFile"
            }
            model.voice.logActivity("ATTACHMENT Download id=\(id) type=\(attachment.kind.rawValue) status=\(status)")
            throw error
        }
    }
}

private struct VoiceMessageLabel: View {
    @ObservedObject var playback: ChatVoicePlayback
    let messageID: UUID
    let duration: Double?
    let downloading: Bool

    var body: some View {
        let playing = playback.activeID == messageID
        let displayTime = (playing ? playback.remaining : duration).map(Self.durationText) ?? "–:––"
        HStack(spacing: 10) {
            if downloading { ProgressView().controlSize(.small) }
            else { Image(systemName: playing ? "stop.fill" : "play.fill").frame(width: 18) }
            Image(systemName: "waveform")
                .font(.title3)
                .symbolEffect(.variableColor.iterative.reversing, options: .repeating, isActive: playing)
            Text(displayTime).monospacedDigit()
        }
        .accessibilityLabel(MediaKind.voice.label)
        .accessibilityValue(displayTime)
    }

    private static func durationText(_ duration: Double) -> String {
        guard duration.isFinite, duration >= 0, duration < Double(Int.max) else { return "–:––" }
        let seconds = Int(duration.rounded(.up))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

}

private extension View {
    func appError(_ model: PhoneModel) -> some View {
        alert(AppLanguage.text("CFBundleDisplayName", table: "InfoPlist"), isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }
}

private extension Date {
    var shortCommunicationTime: String {
        let calendar = Calendar.current
        let now = Date.now
        if calendar.isDate(self, inSameDayAs: now) {
            return formatted(.dateTime.hour().minute().locale(AppLanguage.formattingLocale))
        }
        let monthDayAndTime = Date.FormatStyle.dateTime.month(.defaultDigits).day().hour().minute().locale(AppLanguage.formattingLocale)
        if calendar.isDate(self, equalTo: now, toGranularity: .year) {
            return formatted(monthDayAndTime)
        }
        return formatted(monthDayAndTime.year())
    }
}

extension PhoneModel: @preconcurrency PKPushRegistryDelegate {
    func startVoIP() {
        guard registry == nil else { return }
        #if !targetEnvironment(simulator)
        voice.configureProvider()
        let registry = PKPushRegistry(queue: .main)
        self.registry = registry
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        #endif
    }

    // Serialize token ownership changes across login, rotation and account switches.
    private func syncVoIP(remove: Bool = false, attempt: Int = 0) {
        voipRetry?.cancel()
        guard let token = voipToken, let account = account ?? (remove ? storageAccount : nil),
              AccountSession.supports(account), remove || !loggingOut,
              let environment = Bundle.main.object(forInfoDictionaryKey: "VoIPPushEnvironment") as? String,
              ["sandbox", "production"].contains(environment) else { return }
        let previous = voipSync
        let session = accountSession
        voipSync = Task {
            await previous?.value
            do {
                try await session.updateVoIPDevice(account, token: token, environment: environment, remove: remove)
                voice.logActivity("PUSH voip device=\(remove ? "removed" : "registered") env=\(environment)")
            } catch {
                voice.logActivity("PUSH voip sync failed remove=\(remove) attempt=\(attempt + 1)")
                guard !remove, attempt < 3, !loggingOut, self.account?.identity == account.identity,
                      token == voipToken else { return }
                voipRetry = Task {
                    do { try await Task.sleep(for: .seconds(2 << attempt)) } catch { return }
                    guard self.account?.identity == account.identity, token == voipToken else { return }
                    syncVoIP(attempt: attempt + 1)
                }
            }
        }
    }

    func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        voipToken = credentials.token.map { String(format: "%02x", $0) }.joined()
        syncVoIP()
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        guard type == .voIP else { return }
        syncVoIP(remove: true)
        voipToken = nil
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else { completion(); return }
        receiveVoIP(payload, required: true, completion: completion)
    }

    @available(iOS 26.4, *)
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingVoIPPushWith payload: PKPushPayload,
                      metadata: PKVoIPPushMetadata, withCompletionHandler completion: @escaping () -> Void) {
        receiveVoIP(payload, required: metadata.mustReport, completion: completion)
    }

    private func receiveVoIP(_ payload: PKPushPayload, required: Bool, completion: @escaping () -> Void) {
        let confirmed = storageAccountKey.map(LegalConsent.accepted) ?? false
        let user = loggingOut || !confirmed ? nil : account?.user ?? rememberedLogin?.user
        guard voice.reportPush(payload.dictionaryPayload, user: user, required: required,
                               completion: completion) else { return }
        prefetchIncomingTURN()
        if UIApplication.shared.applicationState == .background { messagesPaused = true }
        Task {
            await restoreLogin()
            guard voice.needsCallTransport else { return }
            if account == nil && !connecting { voice.failPendingPush(); return }
            startMQTT()
        }
    }
}
