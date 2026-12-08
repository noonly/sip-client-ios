import SwiftUI
import UIKit

struct DiagnosticReport {
    static let maxBytes = 128 * 1024
    let text: String

    private static let date = #"\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\]"#
    private static let id = #"[A-Za-z0-9_.+~@%\-]{1,128}"#
    private static let user = #"[A-Za-z0-9_.+~\-]{1,64}"#
    private static let methods: Set<String> = ["MESSAGE", "INVITE", "ACK", "CANCEL", "BYE", "PRACK", "UPDATE", "INFO"]
    private static let events = try! NSRegularExpression(pattern: [
        "^\(date) MESSAGE Outgoing id=\(id) type=(?:text|voice|image|file) from=\(user) to=\(user)$",
        "^\(date) MESSAGE Sent id=\(id) status=[1-6][0-9]{2} from=\(user) to=\(user)$",
        "^\(date) MESSAGE Incoming id=\(id) type=(?:text|voice|image|file) from=\(user) to=\(user) state=(?:Read|Delivered)$",
        "^\(date) MESSAGE Read id=\(id) from=\(user) to=\(user)$",
        "^\(date) RECEIPT (?:Incoming|Outgoing) id=\(id) from=\(user) to=\(user) state=(?:Read|Delivered)(?: status=(?:[1-6][0-9]{2}|failed))?$",
        "^\(date) CALL state=[A-Za-z]{1,32} id=\(id) from=\(user) to=\(user) reason=[A-Za-z]{1,32}$",
        "^\(date) REGISTER state=[A-Za-z]{1,32} code=[0-9]{1,3} reason=[A-Za-z]{1,32}$"
    ].joined(separator: "|"))
    private static let packetID = try! NSRegularExpression(pattern: "^" + id + "$")

    init(raw: String) {
        var entries: [String] = []
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            if line.hasPrefix("channel ["),
               line.contains("message sent to ") || line.contains("new bytes from "),
               index < lines.count {
                let start = lines[index]
                index += 1
                let headerStart = index
                while index < lines.count && !lines[index].isEmpty && !lines[index].hasPrefix("channel [") {
                    index += 1
                }
                let headers = lines[headerStart..<index]
                if let event = Self.packetSummary(start: start, headers: headers) { entries.append(event) }
                if index < lines.count, lines[index].isEmpty {
                    index += 1
                    let length = headers.lazy
                        .first { $0.lowercased().hasPrefix("content-length:") || $0.lowercased().hasPrefix("l:") }
                        .flatMap { $0.split(separator: ":", maxSplits: 1).last }
                        .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                    // Skip the body by byte count, even if it looks like a log entry.
                    var remaining = max(0, length ?? 0)
                    while index < lines.count && remaining > 0 {
                        remaining -= lines[index].utf8.count + 1
                        index += 1
                    }
                }
            } else {
                let event = Self.normalized(line)
                if Self.isEvent(event) { entries.append(event) }
            }
        }
        var size = 0
        let recent = entries.reversed().prefix { entry in
            size += entry.utf8.count + 1
            return size <= Self.maxBytes
        }
        text = recent.reversed().joined(separator: "\n")
    }

    private static func normalized(_ line: String) -> String {
        // Keep extension numbers from CALL address fields and the SDK's short registration reason.
        let withoutDomains = line.replacingOccurrences(
            of: #"(?<=from=)sip:([A-Za-z0-9_.+~\-]{1,64})@[^\s]+|(?<=to=)sip:([A-Za-z0-9_.+~\-]{1,64})@[^\s]+"#,
            with: "$1$2", options: .regularExpression
        )
        return withoutDomains.replacingOccurrences(
            of: #"reason=Optional\(linphonesw\.Reason\.([A-Za-z]{1,32})\)$"#,
            with: "reason=$1", options: .regularExpression
        )
    }

    private static func isEvent(_ line: String) -> Bool {
        line.hasPrefix("[") && events.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    private static func packetSummary(start: String, headers: ArraySlice<String>) -> String? {
        let fields = start.split(separator: " ")
        guard fields.count >= 3 else { return nil }
        var method = String(fields[0])
        var status = "Request"
        var callID: String?
        var messageID: String?
        if method == "SIP/2.0" {
            status = String(fields[1])
            guard status.range(of: #"^[1-6][0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
            method = ""
        } else if fields.last != "SIP/2.0" {
            return nil
        }
        for header in headers {
            let pair = header.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            switch pair[0].lowercased() {
            case "cseq" where status != "Request":
                method = value.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
            case "call-id", "i": callID = value
            case "x-sipclient-message-id": messageID = value
            default: break
            }
        }
        guard methods.contains(method), let callID, validID(callID) else { return nil }
        let summary = "SIP method=\(method) status=\(status) call-id=\(callID)"
        if let messageID, validID(messageID) { return summary + " message-id=\(messageID)" }
        return summary
    }

    private static func validID(_ value: String) -> Bool {
        packetID.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }
}

struct DiagnosticUploadView: View {
    let report: DiagnosticReport
    @AppStorage("diagnosticServerURL") private var address = ""
    @State private var token = ""
    @State private var sending = false
    @State private var reportID: String?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var base: URL? {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host != nil, url.user == nil,
              url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    private var credentialKey: String? {
        base.map { "diagnostic-upload:" + $0.absoluteString }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let reportID {
                    Section(AppLanguage.text("诊断编号")) {
                        Text(reportID).monospaced().textSelection(.enabled)
                        Button(AppLanguage.text("复制编号"), systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = reportID
                        }
                    }
                } else {
                    Section(AppLanguage.text("诊断服务器")) {
                        TextField(AppLanguage.text("HTTPS 服务地址"), text: $address)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField(AppLanguage.text("诊断上传令牌"), text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .disabled(sending)
                    Section {
                        if report.text.isEmpty {
                            Text(AppLanguage.text("没有可提交的诊断记录")).foregroundStyle(.secondary)
                        } else {
                            Text(verbatim: report.text).font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    } header: {
                        Text(AppLanguage.text("上传预览"))
                    } footer: {
                        Text(AppLanguage.text("上传内容仅限诊断字段，不包含聊天正文、附件链接或认证信息。"))
                    }
                    Button(AppLanguage.text("确认提交")) { Task { await submit() } }
                        .disabled(sending || base == nil || !validToken || report.text.isEmpty)
                    if sending { ProgressView() }
                    if let error { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
            .navigationTitle(AppLanguage.text("提交诊断日志"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }.disabled(sending)
                }
            }
            .task(id: credentialKey) {
                token = credentialKey.flatMap { SavedSIPPassword.load(for: $0) } ?? ""
            }
            .interactiveDismissDisabled(sending)
        }
    }

    private var validToken: Bool {
        token.range(of: #"^[a-f0-9]{48}$"#, options: .regularExpression) != nil
    }

    private func submit() async {
        guard !sending, let base, let credentialKey, validToken, !report.text.isEmpty else { return }
        sending = true
        error = nil
        defer { sending = false }
        do {
            var request = URLRequest(url: base.appendingPathComponent("diagnostics"), timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await URLSession.shared.upload(
                for: request, from: Data(report.text.utf8), delegate: RejectRedirects()
            )
            guard (response as? HTTPURLResponse)?.statusCode == 201,
                  let id = String(data: data, encoding: .utf8),
                  id.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil else {
                error = AppLanguage.text("提交失败，请检查诊断服务地址和上传令牌。")
                return
            }
            _ = SavedSIPPassword.save(token, for: credentialKey)
            reportID = id
        } catch {
            self.error = AppLanguage.text("提交失败，请检查诊断服务地址和上传令牌。")
        }
    }
}
