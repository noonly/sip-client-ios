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
    let summary: String
    var sourceID: String?

    init(summary: String, sourceID: String? = nil) {
        self.sourceID = sourceID.flatMap(Self.validReference)
        self.summary = String(summary.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(120))
    }

    static func validReference(_ id: String) -> String? {
        guard (1...128).contains(id.utf8.count),
              id.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return id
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
        return cpimID == id || transportID == id
    }

    var hasVisualPreview: Bool {
        attachment?.kind == .image || attachment?.isVideo == true
    }

    var isUnread: Bool { incoming == true && delivery == .received }

    var receiptDue: DeliveryState? {
        guard incoming == true, cpimID != nil, let dispositions else { return nil }
        let state = delivery ?? .received
        let requested: DeliveryState
        if state == .read, dispositions.contains("display") { requested = .read }
        else if dispositions.contains("positive-delivery") { requested = .received }
        else { return nil }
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
        try withDatabase(readOnly: true) { db in
            try statement(db, """
                SELECT recipient FROM messages
                WHERE account = ?
                  AND (json_extract(CAST(payload AS TEXT), '$.shareAcceptedAtUnix') IS NOT NULL
                       OR json_extract(CAST(payload AS TEXT), '$.status') = 202)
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

    static func sdkDirectory() throws -> URL {
        try ShareInbox.folder().deletingLastPathComponent().appendingPathComponent("LinphoneData", isDirectory: true)
    }

    static func prepareSDKDirectory() throws -> URL {
        let target = try sdkDirectory()
        let files = FileManager.default
        guard !files.fileExists(atPath: target.path) else { return target }
        let legacy = URL.applicationSupportDirectory.appendingPathComponent("linphone", isDirectory: true)
        let staging = target.deletingLastPathComponent().appendingPathComponent("Linphone-" + UUID().uuidString)
        defer { try? files.removeItem(at: staging) }
        if files.fileExists(atPath: legacy.path) {
            try files.copyItem(at: legacy, to: staging)
        } else {
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
        }
        try files.moveItem(at: staging, to: target)
        return target
    }

    static func sdkRoomRevision() -> Data? {
        guard let directory = try? sdkDirectory() else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent("share-room-revision"))
    }

    // These tables and enum values are from the Linphone 5.5 SQLite schema.
    static func recordSDKShare(_ id: UUID, account: SIPAccount, recipient: String, body: String, sentAt: Date) throws {
        let store = Self(databaseURL: try sdkDirectory().appendingPathComponent("linphone.db"))
        let timestamp = sentAt.formatted(.iso8601).replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "")
        try store.withDatabase(initializeHistory: false) { db in
            try store.execute(db, "PRAGMA foreign_keys=ON")
            try store.execute(db, "BEGIN IMMEDIATE")
            defer { try? store.execute(db, "ROLLBACK") }
            let local = account.identity
            let peer = "sip:\(recipient)@\(account.host)"
            try store.run(db, "INSERT OR IGNORE INTO sip_address(value) VALUES (?), (?)", [local, peer])
            let localID = try store.integer(db, "SELECT id FROM sip_address WHERE value = ?", [local])
            let peerID = try store.integer(db, "SELECT id FROM sip_address WHERE value = ?", [peer])
            try store.run(db, """
                INSERT OR IGNORE INTO chat_room(peer_sip_address_id, local_sip_address_id, creation_time, last_update_time, capabilities)
                VALUES (?, ?, ?, ?, 33)
                """, [peerID, localID, timestamp, timestamp])
            if sqlite3_changes(db) > 0 {
                let marker = try sdkDirectory().appendingPathComponent("share-room-revision")
                try Data(UUID().uuidString.utf8).write(to: marker, options: .atomic)
            }
            let roomID = try store.integer(db, "SELECT id FROM chat_room WHERE peer_sip_address_id = ? AND local_sip_address_id = ?", [peerID, localID])
            let exists = try store.integer(db, """
                SELECT EXISTS(SELECT 1 FROM conference_chat_message_event m JOIN conference_event e ON m.event_id=e.event_id
                WHERE e.chat_room_id=? AND m.direction=1 AND m.imdn_message_id=?)
                """, [roomID, id.uuidString])
            if exists == "0" {
                try store.run(db, "INSERT OR IGNORE INTO chat_room_participant(chat_room_id,participant_sip_address_id,is_admin) VALUES (?, ?, 0), (?, ?, 0)", [roomID, localID, roomID, peerID])
                try store.run(db, "INSERT INTO event(type, creation_time) VALUES (5, ?)", [timestamp])
                let event = String(sqlite3_last_insert_rowid(db))
                try store.run(db, "INSERT INTO conference_event(event_id,chat_room_id) VALUES (?, ?)", [event, roomID])
                try store.run(db, """
                    INSERT INTO conference_chat_message_event(event_id,from_sip_address_id,to_sip_address_id,time,imdn_message_id,state,direction,is_secured)
                    VALUES (?, ?, ?, ?, ?, 2, 1, 0)
                    """, [event, localID, peerID, timestamp, id.uuidString])
                try store.execute(db, "INSERT OR IGNORE INTO content_type(value) VALUES ('text/plain;charset=UTF-8')")
                try store.run(db, """
                    INSERT INTO chat_message_content(event_id,content_type_id,body)
                    SELECT ?, id, ? FROM content_type WHERE value='text/plain;charset=UTF-8'
                    """, [event, body])
                try store.run(db, "INSERT INTO chat_message_participant(event_id,participant_sip_address_id,state,state_change_time) VALUES (?, ?, 0, ?)", [event, peerID, timestamp])
                try store.run(db, """
                    UPDATE chat_room SET last_message_id=?, last_update_time=?
                    WHERE id=? AND last_update_time<=?
                    """, [event, timestamp, roomID, timestamp])
            }
            try store.execute(db, "COMMIT")
        }
    }

    static func sdkShareStatuses(account: String, host: String,
                                 pending: [(UUID, String)]) throws -> [(UUID, String, DeliveryState)] {
        guard !pending.isEmpty else { return [] }
        let store = Self(databaseURL: try sdkDirectory().appendingPathComponent("linphone.db"))
        return try store.withDatabase(readOnly: true, initializeHistory: false) { db in
            try store.statement(db, """
                SELECT COALESCE(MAX(m.state), 0) FROM conference_chat_message_event m
                JOIN sip_address f ON f.id=m.from_sip_address_id JOIN sip_address t ON t.id=m.to_sip_address_id
                WHERE f.value=? AND t.value=? AND m.imdn_message_id=? AND m.direction=1 AND m.state IN (6, 7)
                """) { query in
                var updates: [(UUID, String, DeliveryState)] = []
                for (id, recipient) in pending {
                    try store.check(sqlite3_reset(query), db)
                    try store.bind(account, at: 1, in: query, db: db)
                    try store.bind("sip:\(recipient)@\(host)", at: 2, in: query, db: db)
                    try store.bind(id.uuidString, at: 3, in: query, db: db)
                    try store.check(sqlite3_step(query), db, expected: SQLITE_ROW)
                    switch sqlite3_column_int(query, 0) {
                    case 6: updates.append((id, recipient, .received))
                    case 7: updates.append((id, recipient, .read))
                    default: break
                    }
                }
                return updates
            }
        }
    }

    private func run(_ db: OpaquePointer, _ sql: String, _ values: [String]) throws {
        try statement(db, sql) { query in
            for (index, value) in values.enumerated() { try bind(value, at: Int32(index + 1), in: query, db: db) }
            try check(sqlite3_step(query), db, expected: SQLITE_DONE)
        }
    }

    private func integer(_ db: OpaquePointer, _ sql: String, _ values: [String]) throws -> String {
        try statement(db, sql) { query in
            for (index, value) in values.enumerated() { try bind(value, at: Int32(index + 1), in: query, db: db) }
            try check(sqlite3_step(query), db, expected: SQLITE_ROW)
            return String(sqlite3_column_int64(query, 0))
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func withDatabase<T>(readOnly: Bool = false, initializeHistory: Bool = true, _ body: (OpaquePointer) throws -> T) throws -> T {
        var connection: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | (initializeHistory ? SQLITE_OPEN_CREATE : 0)
        let result = sqlite3_open_v2(databaseURL.path, &connection, flags, nil)
        defer { sqlite3_close(connection) }
        guard let connection else { throw Failure(message: "Unable to open chat history.") }
        try check(result, connection)
        try check(sqlite3_busy_timeout(connection, 3000), connection)
        if readOnly || !initializeHistory { return try body(connection) }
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
