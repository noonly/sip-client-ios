import AudioToolbox
import SwiftUI
import UIKit
import UserNotifications

enum NotificationTone: String, CaseIterable, Identifiable {
    case system, soft, double

    var id: Self { self }

    var label: String {
        switch self {
        case .system: AppLanguage.text("系统默认")
        case .soft: AppLanguage.text("轻柔")
        case .double: AppLanguage.text("双音")
        }
    }

    var filename: String? {
        switch self {
        case .system: nil
        case .soft: "AlertSoft.wav"
        case .double: "AlertDouble.wav"
        }
    }
}

@MainActor
enum NotificationPreferences {
    static let ringKey = "notifications.ring"
    static let ringtoneKey = "notifications.ringtone"
    static let messageToneKey = "notifications.messageTone"
    static let inAppSoundKey = "notifications.inAppSound"
    static let inAppVibrationKey = "notifications.inAppVibration"
    static let inAppSoundDefault = false
    static let inAppVibrationDefault = true

    private static var systemSounds: [String: SystemSoundID] = [:]

    static var rings: Bool { enabled(ringKey, fallback: true) }
    static var ringtone: NotificationTone { tone(ringtoneKey) }
    static var remoteMessageSound: String { tone(messageToneKey).filename ?? "default" }

    static func needsNotificationAuthorization(_ settings: UNNotificationSettings) -> Bool {
        settings.authorizationStatus == .notDetermined ||
        (settings.authorizationStatus == .authorized && settings.soundSetting == .notSupported) ||
        settings.authorizationStatus == .provisional
    }

    static func settingName(_ setting: UNNotificationSetting) -> String {
        switch setting {
        case .enabled: "enabled"
        case .disabled: "disabled"
        case .notSupported: "notSupported"
        @unknown default: "unknown"
        }
    }

    private static func enabled(_ key: String, fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }

    private static func tone(_ key: String) -> NotificationTone {
        UserDefaults.standard.string(forKey: key).flatMap(NotificationTone.init(rawValue:)) ?? .system
    }

    static func play(_ tone: NotificationTone) {
        playSound(named: tone.filename ?? "AlertSoft.wav")
    }

    static func playCallEnd() {
        playSound(named: "CallEnd.wav")
    }

    private static func playSound(named name: String) {
        if let sound = systemSounds[name] {
            AudioServicesPlaySystemSound(sound)
            return
        }
        guard let url = Bundle.main.url(forResource: name, withExtension: nil) else { return }
        var id: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &id) == kAudioServicesNoError else { return }
        systemSounds[name] = id
        AudioServicesPlaySystemSound(id)
    }

    static func conversationMutedKey(account: SIPAccount, recipient: String) -> String {
        "account-v2.conversation-muted.\(account.storageKey)/\(recipient)"
    }

    static func mutedSenders(account: SIPAccount) -> String {
        let prefix = conversationMutedKey(account: account, recipient: "")
        return UserDefaults.standard.dictionaryRepresentation().compactMap { key, value -> String? in
            guard key.hasPrefix(prefix), value as? Bool == true else { return nil }
            let recipient = String(key.dropFirst(prefix.count))
            return SIPAccount.validUser(recipient) ? recipient : nil
        }.sorted().joined(separator: ",")
    }

    static func conversationIsMuted(account: SIPAccount, recipient: String) -> Bool {
        UserDefaults.standard.bool(forKey: conversationMutedKey(account: account, recipient: recipient))
    }

    static func receivedMessage(id: UUID, sender: String, recipient: String, duringCall: Bool) {
        let messageTone = tone(messageToneKey)
        if UIApplication.shared.applicationState == .active {
            if !duringCall, enabled(inAppSoundKey, fallback: inAppSoundDefault) { play(messageTone) }
            if enabled(inAppVibrationKey, fallback: inAppVibrationDefault) {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
            return
        }
        let content = UNMutableNotificationContent()
        content.title = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Crocodile Call"
        content.userInfo = ["kind": "chat", "sender": sender, "recipient": recipient]
        content.body = AppLanguage.text("收到新消息")
        content.sound = messageTone.filename.map {
            UNNotificationSound(named: UNNotificationSoundName(rawValue: $0))
        } ?? .default
        let request = UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil)
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.alertSetting == .enabled, UIApplication.shared.applicationState != .active else { return }
            try? await center.add(request)
        }
    }
}

struct NotificationSettingsPage: View {
    let messageToneChanged: () -> Void
    @AppStorage(NotificationPreferences.ringKey) private var rings = true
    @AppStorage(NotificationPreferences.ringtoneKey) private var ringtone = NotificationTone.system
    @AppStorage(NotificationPreferences.messageToneKey) private var messageTone = NotificationTone.system
    @AppStorage(NotificationPreferences.inAppSoundKey) private var inAppSound = NotificationPreferences.inAppSoundDefault
    @AppStorage(NotificationPreferences.inAppVibrationKey) private var inAppVibration = NotificationPreferences.inAppVibrationDefault

    var body: some View {
        Form {
            Section(AppLanguage.text("声音")) {
                Toggle(AppLanguage.text("来电响铃"), isOn: $rings)
                Picker(AppLanguage.text("来电铃声"), selection: $ringtone) { tones }
                    .disabled(!rings)
                Picker(AppLanguage.text("通知声音"), selection: $messageTone) { tones }
            }
            Section {
                Toggle(AppLanguage.text("App 内通知声音"), isOn: $inAppSound)
                Toggle(AppLanguage.text("App 内消息震动"), isOn: $inAppVibration)
            }
            Button(AppLanguage.text("系统通知设置"), action: openSystemSettings)
        }
        .navigationTitle(AppLanguage.text("通知"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onChange(of: ringtone) { _, tone in
            if rings, tone != .system { NotificationPreferences.play(tone) }
        }
        .onChange(of: messageTone) { _, tone in
            NotificationPreferences.play(tone)
            messageToneChanged()
        }
    }

    private var tones: some View {
        ForEach(NotificationTone.allCases) { tone in
            Text(tone.label).tag(tone)
        }
    }

    private func openSystemSettings() {
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if NotificationPreferences.needsNotificationAuthorization(settings) {
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
                if settings.authorizationStatus == .notDetermined { return }
            }
            if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                await UIApplication.shared.open(url)
            }
        }
    }
}

enum AutoReplyPreferences {
    static let enabledKey = "autoReply.enabled"
    static let excludeDeclinedKey = "autoReply.excludeDeclined"
    static let textKey = "autoReply.text"
    static let limit = 1000
    static let minimumRingingSeconds = 30

    static func reply(userDeclined: Bool, ringingDuration: Duration) -> String? {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: enabledKey),
              ringingDuration >= .seconds(minimumRingingSeconds) else { return nil }
        let excludeDeclined = defaults.object(forKey: excludeDeclinedKey) as? Bool ?? true
        guard !userDeclined || !excludeDeclined,
              let text = defaults.string(forKey: textKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf8.count <= limit else { return nil }
        return text
    }
}

struct AutoReplySettingsPage: View {
    @AppStorage(AutoReplyPreferences.enabledKey) private var enabled = false
    @AppStorage(AutoReplyPreferences.excludeDeclinedKey) private var excludeDeclined = true
    @AppStorage(AutoReplyPreferences.textKey) private var text = ""

    var body: some View {
        Form {
            Section {
                Toggle(AppLanguage.text("未接来电自动回复"), isOn: $enabled)
                Toggle(AppLanguage.text("排除我主动挂断的来电"), isOn: $excludeDeclined)
            } footer: {
                Text(AppLanguage.text("来电响铃至少 \(AutoReplyPreferences.minimumRingingSeconds) 秒且未接通才会回复。"))
            }
            Section(AppLanguage.text("回复内容")) {
                TextField(AppLanguage.text("输入自动回复内容"), text: $text, axis: .vertical)
                    .lineLimit(3...8)
                if text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > AutoReplyPreferences.limit {
                    Text(AppLanguage.text("回复内容不能超过 1000 字节。"))
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(AppLanguage.text("自动回复"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
    }
}
