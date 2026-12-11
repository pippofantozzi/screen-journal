import Foundation
import JournalCore
import SQLite3

/// Reads the WhatsApp Mac app's own database, read-only. macOS may ask once to let Screen Journal see another app's data.
/// Only media the Mac app downloaded is on disk.
struct WhatsAppStore {
    enum Failure: Error, Equatable {
        case selectionChanged
        case notInstalled
        case unreadable(String)
    }

    static let container = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Group Containers/group.net.whatsapp.WhatsApp.shared")

    /// Where `WhatsApp.Media.file` paths start.
    static let messageFolder = container.appending(path: "Message")

    /// Core Data dates count from 2001.
    private static let epoch = Date(timeIntervalSinceReferenceDate: 0)

    /// One-to-one chats and groups, most recent first.
    static func chats() -> Result<[WhatsApp.Chat], Failure> {
        query { _ in
            """
            SELECT Z_PK, ZPARTNERNAME, ZLASTMESSAGEDATE FROM ZWACHATSESSION
            WHERE ZSESSIONTYPE IN (0, 1) AND ZREMOVED = 0 AND ZPARTNERNAME IS NOT NULL
            ORDER BY ZLASTMESSAGEDATE DESC
            """
        } read: { row in
            WhatsApp.Chat(id: row.int(0), name: row.text(1) ?? "", lastMessage: epoch.addingTimeInterval(row.double(2)))
        }
    }

    struct Preview: Sendable {
        let id: Int64
        let date: Date
        let sender: WhatsApp.Sender
        let body: String
        let searchable: String
        let media: WhatsApp.Media?
    }

    enum Selection: Sendable {
        case last(Int)
        case range([Int64])
    }

    private static func predicate(_ chat: WhatsApp.Chat) -> String {
        let types = WhatsApp.exportedTypes.map(String.init).joined(separator: ",")
        return "m.ZCHATSESSION = \(chat.id) AND m.ZMESSAGETYPE IN (\(types))"
    }

    private static let newestFirst = "ORDER BY m.ZMESSAGEDATE DESC, m.Z_PK DESC"

    private static func messageRows<T>(in chat: WhatsApp.Chat, through: String = "", limit: String = "",
                                       read: (Row) -> T) -> Result<[T], Failure> {
        query({ hasContacts in
            let contactLookup = hasContacts
                ? "(SELECT ZFULLNAME FROM contacts.ZWAADDRESSBOOKCONTACT WHERE ZLID = g.ZMEMBERJID OR ZWHATSAPPID = g.ZMEMBERJID LIMIT 1),"
                : ""
            return """
                SELECT m.ZMESSAGEDATE, m.ZISFROMME, m.ZMESSAGETYPE, COALESCE(m.ZTEXT, i.ZTITLE), i.ZMEDIALOCALPATH,
                       CASE WHEN g.Z_PK IS NOT NULL THEN COALESCE(
                           \(contactLookup)
                           (SELECT ZPUSHNAME FROM ZWAPROFILEPUSHNAME WHERE ZJID = g.ZMEMBERJID LIMIT 1),
                           'Unknown') END, m.Z_PK
                FROM ZWAMESSAGE m
                LEFT JOIN ZWAMEDIAITEM i ON i.Z_PK = m.ZMEDIAITEM
                LEFT JOIN ZWAGROUPMEMBER g ON g.Z_PK = m.ZGROUPMEMBER
                WHERE \(predicate(chat)) \(through)
                \(newestFirst) \(limit)
                """
        }, read: read)
    }

    static func previews(in chat: WhatsApp.Chat) async -> Result<[Preview], Failure> {
        messageRows(in: chat) { row in
            var body = row.text(3) ?? ""
            var media: WhatsApp.Media?
            if case .media(let kind) = WhatsApp.content(ofType: Int(row.int(2))) {
                media = WhatsApp.Media(kind: kind, file: row.text(4))
                body = "[\(kind.rawValue)] " + body
            }
            return Preview(id: row.int(6), date: row.date, sender: row.sender, body: body,
                           searchable: WhatsApp.searchText(body), media: media)
        }
    }

    static func estimate(_ rows: ArraySlice<Preview>) async -> WhatsApp.Estimate {
        var result = WhatsApp.Estimate()
        for row in rows {
            if Task.isCancelled { break }
            guard let media = row.media else { continue }
            let size = media.file.flatMap { path in
                try? messageFolder.appending(path: path).resourceValues(forKeys: [.fileSizeKey]).fileSize
            }
            result.include(kind: media.kind, bytes: size.map(Int64.init))
        }
        return result
    }

    static func messages(in chat: WhatsApp.Chat, selection: Selection) -> Result<[WhatsApp.Message], Failure> {
        let count: Int
        let through: String
        switch selection {
        case .last(let limit):
            count = max(0, limit)
            through = ""
        case .range(let ids):
            guard let latest = ids.first else { return .failure(.selectionChanged) }
            count = ids.count
            through = "AND (m.ZMESSAGEDATE, m.Z_PK) <= (SELECT ZMESSAGEDATE, Z_PK FROM ZWAMESSAGE WHERE Z_PK = \(latest))"
        }
        var found: [Int64] = []
        return messageRows(in: chat, through: through, limit: "LIMIT \(count)") { row -> WhatsApp.Message in
            found.append(row.int(6))
            var media: WhatsApp.Media?
            if case .media(let kind) = WhatsApp.content(ofType: Int(row.int(2))) {
                let file = row.text(4).flatMap { FileManager.default.fileExists(atPath: messageFolder.appending(path: $0).path) ? $0 : nil }
                media = WhatsApp.Media(kind: kind, file: file)
            }
            return WhatsApp.Message(
                date: row.date,
                from: row.sender,
                text: row.text(3),
                media: media
            )
        }.flatMap { messages in
            if case .range(let expected) = selection, expected != found { return .failure(.selectionChanged) }
            return .success(messages.reversed())
        }
    }

    // MARK: SQLite

    struct Row {
        let statement: OpaquePointer
        var date: Date { epoch.addingTimeInterval(double(0)) }
        var sender: WhatsApp.Sender { int(1) == 1 ? .you : .member(text(5)) }
        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func text(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
    }

    /// Read-only but WAL-aware, so the latest messages count even before WhatsApp checkpoints them.
    /// Attaches ContactsV2.sqlite when present; missing contacts DB gracefully falls back to profile names.
    private static func query<T>(_ makeSQL: (_ hasContacts: Bool) -> String, read: (Row) -> T) -> Result<[T], Failure> {
        let file = container.appending(path: "ChatStorage.sqlite")
        guard FileManager.default.fileExists(atPath: file.path) else { return .failure(.notInstalled) }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            return .failure(.unreadable(String(cString: sqlite3_errmsg(db))))
        }
        let contactsFile = container.appending(path: "ContactsV2.sqlite")
        let hasContacts: Bool
        if FileManager.default.fileExists(atPath: contactsFile.path) {
            let escaped = contactsFile.path.replacingOccurrences(of: "'", with: "''")
            hasContacts = sqlite3_exec(db, "ATTACH DATABASE '\(escaped)' AS contacts", nil, nil, nil) == SQLITE_OK
        } else {
            hasContacts = false
        }
        let sql = makeSQL(hasContacts)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return .failure(.unreadable(String(cString: sqlite3_errmsg(db))))
        }
        var rows: [T] = []
        while !Task.isCancelled {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(read(Row(statement: statement)))
            case SQLITE_DONE: return .success(rows)
            default: return .failure(.unreadable(String(cString: sqlite3_errmsg(db))))
            }
        }
        return .failure(.selectionChanged)
    }
}
