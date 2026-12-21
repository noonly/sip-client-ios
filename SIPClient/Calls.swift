import OSLog
import SwiftUI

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

struct RecentCall: Identifiable, Codable {
    enum Status: String, Codable { case Success, Missed, Declined }
    let id: String
    let number: String
    let address: String?
    let startedAt: Date
    let duration: Int
    let incoming: Bool
    let status: Status
    let hungUpBeforeAnswer: Bool

    enum HistoryArrow {
        case incoming, outgoing, incomingUnconnected, outgoingUnconnected
        case incomingHungUp, outgoingHungUp
    }

    var connected: Bool { status == .Success }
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
}
