import Foundation
import SQLite3

enum DeliveryState: Int, Codable, Comparable {
    case submitted, received, read

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var symbol: String {
        switch self {
        case .submitted, .received: "envelope"
        case .read: "envelope.open"
        }
    }

    var label: String {
        switch self {
        case .submitted: AppLanguage.text("已投送")
        case .received: AppLanguage.text("已接收")
        case .read: AppLanguage.text("已读")
        }
    }
}

struct ChatQuote: Codable, Equatable {
    let sender: String
    let summary: String
    var sourceID: String?

    init(sender: String, summary: String, sourceID: String? = nil) {
        self.sender = sender
        self.sourceID = sourceID.flatMap(Self.validReference)
        self.summary = String(summary.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(120))
    }

    static func validReference(_ id: String) -> String? {
        guard (1...128).contains(id.utf8.count),
              id.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return id
    }

    static func decode(_ text: String) -> (quote: Self, reply: String)? {
        guard text.hasPrefix("> ["), let split = text.range(of: "\n\n") else { return nil }
        let header = text[text.index(text.startIndex, offsetBy: 3)..<split.lowerBound]
        guard let bracket = header.range(of: "] "),
              !header.contains(where: \.isNewline) else { return nil }
        let address = header[..<bracket.lowerBound].split(separator: "|", maxSplits: 1)
        guard let first = address.first else { return nil }
        let sender = String(first)
        let sourceID = address.count == 2 ? String(address[1]) : nil
        let summary = String(header[bracket.upperBound...])
        let reply = String(text[split.upperBound...])
        guard SIPAccount.validUser(sender), !summary.isEmpty, summary.count <= 120, !reply.isEmpty else { return nil }
        return (Self(sender: sender, summary: summary, sourceID: sourceID), reply)
    }
}

struct OutgoingMessage: Codable, Identifiable, Equatable {
    var id = UUID()
    let recipient: String
    let text: String
    let sentAt: Date
    var status: Int
    var incoming: Bool? = nil
    var attachment: ChatAttachment? = nil
    var delivery: DeliveryState? = nil
    var remoteID: UUID? = nil
    var transportID: String? = nil
    var acknowledged: DeliveryState? = nil
    var cpimID: String? = nil
    var dispositions: Set<String>? = nil
    var shareAcceptedAtUnix: Double? = nil
    var quote: ChatQuote? = nil

    func matchesReference(_ id: String) -> Bool {
        if [cpimID, transportID, remoteID?.uuidString, self.id.uuidString].contains(id) { return true }
        let prefix = "https-share-"
        guard id.hasPrefix(prefix), let uuid = UUID(uuidString: String(id.dropFirst(prefix.count))) else {
            return false
        }
        return remoteID == uuid || self.id == uuid
    }

    var hasVisualPreview: Bool {
        attachment?.kind == .image || attachment?.isVideo == true
    }

    var isUnread: Bool { incoming == true && delivery == .received }

    var receiptDue: DeliveryState? {
        guard incoming == true, remoteID != nil || cpimID != nil else { return nil }
        let state = delivery ?? .received
        let requested: DeliveryState
        if let dispositions {
            if state == .read, dispositions.contains("display") { requested = .read }
            else if dispositions.contains("positive-delivery") { requested = .received }
            else { return nil }
        } else {
            requested = state
        }
        return requested > (acknowledged ?? .submitted) ? requested : nil
    }

    var summary: String {
        guard let attachment else { return text }
        if attachment.isVideo { return "[\(AppLanguage.text("视频"))]" }
        let label = "[\(attachment.kind.label)]"
        return attachment.kind == .file ? label + " " + attachment.name : label
    }
}

struct ChatHistoryStore {
    private let databaseURL: URL

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    static func shared() throws -> Self {
        let folder = try ShareInbox.folder().deletingLastPathComponent()
            .appendingPathComponent("ChatHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return Self(databaseURL: folder.appendingPathComponent("messages.sqlite3"))
    }

    func load(account: String, migrating legacy: [OutgoingMessage]) throws -> [OutgoingMessage] {
        try withDatabase { db in
            try execute(db, "BEGIN IMMEDIATE")
            do {
                try statement(db, "INSERT OR IGNORE INTO migrations(account) VALUES(?)") { query in
                    try bind(account, at: 1, in: query, db: db)
                    try check(sqlite3_step(query), db, expected: SQLITE_DONE)
                }
                if sqlite3_changes(db) > 0 {
                    for message in legacy { try write(message, account: account, db: db, replace: false) }
                }
                try execute(db, "COMMIT")
            } catch {
                try? execute(db, "ROLLBACK")
                throw error
            }
            return try statement(db, "SELECT payload FROM messages WHERE account = ? ORDER BY sent_at DESC, id DESC") { query in
                try bind(account, at: 1, in: query, db: db)
                let decoder = JSONDecoder()
                var messages: [OutgoingMessage] = []
                var result = sqlite3_step(query)
                while result == SQLITE_ROW {
                    let data = Data(bytes: sqlite3_column_blob(query, 0), count: Int(sqlite3_column_bytes(query, 0)))
                    messages.append(try decoder.decode(OutgoingMessage.self, from: data))
                    result = sqlite3_step(query)
                }
                try check(result, db, expected: SQLITE_DONE)
                return messages
            }
        }
    }

    func recentlySharedRecipients(account: String) throws -> [String] {
        try withDatabase { db in
            try statement(db, """
                SELECT recipient FROM messages
                WHERE account = ? AND json_extract(CAST(payload AS TEXT), '$.status') = 202
                GROUP BY recipient
                ORDER BY MAX(COALESCE(json_extract(CAST(payload AS TEXT), '$.shareAcceptedAtUnix'), sent_at)) DESC,
                         recipient
                """) { query in
                try bind(account, at: 1, in: query, db: db)
                var recipients: [String] = []
                var result = sqlite3_step(query)
                while result == SQLITE_ROW {
                    if let value = sqlite3_column_text(query, 0) {
                        recipients.append(String(cString: value))
                    }
                    result = sqlite3_step(query)
                }
                try check(result, db, expected: SQLITE_DONE)
                return recipients
            }
        }
    }

    func insertSharedMessage(_ message: OutgoingMessage, account: String) throws {
        try withDatabase { db in
            try write(message, account: account, db: db, replace: false)
        }
    }

    func markSharedMessageAccepted(id: UUID, account: String) throws {
        try withDatabase { db in
            try execute(db, "BEGIN IMMEDIATE")
            do {
                let record: OutgoingMessage? = try statement(db, "SELECT payload FROM messages WHERE account = ? AND id = ?") { query in
                    try bind(account, at: 1, in: query, db: db)
                    try bind(id.uuidString, at: 2, in: query, db: db)
                    let status = sqlite3_step(query)
                    if status == SQLITE_DONE { return nil }
                    try check(status, db, expected: SQLITE_ROW)
                    let bytes = Data(bytes: sqlite3_column_blob(query, 0), count: Int(sqlite3_column_bytes(query, 0)))
                    return try JSONDecoder().decode(OutgoingMessage.self, from: bytes)
                }
                if var record {
                    record.status = 202
                    if record.shareAcceptedAtUnix == nil { record.shareAcceptedAtUnix = Date.now.timeIntervalSince1970 }
                    try write(record, account: account, db: db, replace: true)
                }
                try execute(db, "COMMIT")
            } catch {
                try? execute(db, "ROLLBACK")
                throw error
            }
        }
    }

    func save(account: String, changed: [OutgoingMessage], deleted: Set<UUID>) throws {
        guard !changed.isEmpty || !deleted.isEmpty else { return }
        try withDatabase { db in
            try execute(db, "BEGIN IMMEDIATE")
            do {
                for message in changed { try write(message, account: account, db: db, replace: true) }
                for id in deleted {
                    try statement(db, "DELETE FROM messages WHERE account = ? AND id = ?") { query in
                        try bind(account, at: 1, in: query, db: db)
                        try bind(id.uuidString, at: 2, in: query, db: db)
                        try check(sqlite3_step(query), db, expected: SQLITE_DONE)
                    }
                }
                try execute(db, "COMMIT")
            } catch {
                try? execute(db, "ROLLBACK")
                throw error
            }
        }
    }

    private func write(_ message: OutgoingMessage, account: String, db: OpaquePointer, replace: Bool) throws {
        let payload = try JSONEncoder().encode(message)
        let sql = replace ? "INSERT OR REPLACE" : "INSERT OR IGNORE"
        try statement(db, sql + " INTO messages(account,id,recipient,sent_at,payload) VALUES(?,?,?,?,?)") { query in
            try bind(account, at: 1, in: query, db: db)
            try bind(message.id.uuidString, at: 2, in: query, db: db)
            try bind(message.recipient, at: 3, in: query, db: db)
            try check(sqlite3_bind_double(query, 4, message.sentAt.timeIntervalSince1970), db)
            let result = payload.withUnsafeBytes {
                sqlite3_bind_blob(query, 5, $0.baseAddress, Int32($0.count), Self.transient)
            }
            try check(result, db)
            try check(sqlite3_step(query), db, expected: SQLITE_DONE)
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(databaseURL.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer { sqlite3_close(connection) }
        guard let connection else { throw Failure(message: "Unable to open chat history.") }
        try check(result, connection)
        try check(sqlite3_busy_timeout(connection, 3000), connection)
        try execute(connection, "CREATE TABLE IF NOT EXISTS migrations(account TEXT PRIMARY KEY)")
        try execute(connection, """
            CREATE TABLE IF NOT EXISTS messages(
                account TEXT NOT NULL, id TEXT NOT NULL, recipient TEXT NOT NULL,
                sent_at REAL NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(account,id)
            )
            """)
        try execute(connection, "CREATE INDEX IF NOT EXISTS message_conversation ON messages(account,recipient,sent_at,id)")
        try execute(connection, "CREATE INDEX IF NOT EXISTS message_account_time ON messages(account,sent_at,id)")
        return try body(connection)
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil), db)
    }

    private func statement<T>(_ db: OpaquePointer, _ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
        var query: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &query, nil), db)
        guard let query else { throw Failure(message: "Unable to prepare chat history query.") }
        defer { sqlite3_finalize(query) }
        return try body(query)
    }

    private func bind(_ value: String, at index: Int32, in query: OpaquePointer, db: OpaquePointer) throws {
        try check(sqlite3_bind_text(query, index, value, -1, Self.transient), db)
    }

    private func check(_ result: Int32, _ db: OpaquePointer, expected: Int32 = SQLITE_OK) throws {
        if result != expected { throw Failure(message: String(cString: sqlite3_errmsg(db))) }
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
