import Foundation

public enum MessagesArchiveError: Error, LocalizedError, Equatable {
    case bodyRetentionRequired
    case sensitiveConfirmationRequired

    public var errorDescription: String? {
        switch self {
        case .bodyRetentionRequired: "Archiving message bodies requires --body-retention-days with a positive bounded value."
        case .sensitiveConfirmationRequired: "Searching archived message bodies requires --confirm-sensitive."
        }
    }
}

public struct MessagesArchiveHit: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let messageId: String
    public let chatIdentifier: String
    public let sender: String?
    public let sentAt: String?
    public let isFromMe: Bool
    public let body: String?
}

private struct MessagesArchiveRow: Decodable {
    let messageId: String
    let chatIdentifier: String
    let sender: String?
    let sentAt: String?
    let isFromMe: Int
    let body: String?
}

private struct MessagesArchiveCursor {
    let sentAt: String
    let messageId: String?

    init?(storedValue: String?) {
        guard let storedValue else { return nil }
        guard storedValue.hasPrefix("v1:") else {
            self.init(sentAt: storedValue, messageId: nil)
            return
        }

        let parts = storedValue.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              let sentAtData = Data(base64Encoded: String(parts[1])),
              let messageIdData = Data(base64Encoded: String(parts[2])),
              let sentAt = String(data: sentAtData, encoding: .utf8),
              let messageId = String(data: messageIdData, encoding: .utf8) else {
            self.init(sentAt: storedValue, messageId: nil)
            return
        }
        self.init(sentAt: sentAt, messageId: messageId)
    }

    init(sentAt: String, messageId: String?) {
        self.sentAt = sentAt
        self.messageId = messageId
    }

    var storedValue: String {
        guard let messageId else { return sentAt }
        return "v1:\(Data(sentAt.utf8).base64EncodedString()):\(Data(messageId.utf8).base64EncodedString())"
    }
}

public struct MessagesArchiveAdapter: Sendable {
    public let archiveDirectory: URL
    private let now: @Sendable () -> Date

    public init(archiveDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".icloud-cli/archives"), now: @escaping @Sendable () -> Date = { Date() }) {
        self.archiveDirectory = archiveDirectory
        self.now = now
    }

    public func sync(database: URL, includeBodies: Bool, bodyRetentionDays: Int?, limit: Int) throws -> ArchiveSyncResult {
        if includeBodies && (bodyRetentionDays == nil || bodyRetentionDays! <= 0 || bodyRetentionDays! > 365) {
            throw MessagesArchiveError.bodyRetentionRequired
        }
        let store = ProviderArchiveStore(
            rootDirectory: archiveDirectory,
            retention: ArchiveRetentionPolicy(tombstoneLifetimeSeconds: TimeInterval((bodyRetentionDays ?? 30) * 86_400), maximumRecords: 100_000)
        )
        let previous: ProviderArchiveDocument?
        do {
            previous = try store.read(providerId: "messages")
        } catch ProviderArchiveError.missingArchive {
            previous = nil
        }
        let batchLimit = min(max(limit, 1), 10_000)
        let (rows, currentIds) = try readBatch(
            database: database, after: MessagesArchiveCursor(storedValue: previous?.cursor),
            includeBodies: includeBodies, limit: batchLimit
        )
        var records = rows.map { row in
            var fields: [String: ArchiveValue] = [
                "chatIdentifier": .string(row.chatIdentifier),
                "sender": row.sender.map(ArchiveValue.string) ?? .null,
                "sentAt": row.sentAt.map(ArchiveValue.string) ?? .null,
                "isFromMe": .bool(row.isFromMe != 0),
            ]
            if includeBodies { fields["body"] = row.body.map(ArchiveValue.string) ?? .null }
            return ArchiveInputRecord(id: row.messageId, sourceModifiedAt: row.sentAt, fields: fields)
        }
        let expiry = bodyRetentionDays.map { now().addingTimeInterval(-TimeInterval($0 * 86_400)) }
        for record in previous?.records ?? [] where record.tombstonedAt == nil {
            guard var fields = record.fields, fields["body"] != nil else { continue }
            let bodyExpired = !includeBodies || expiry.map { cutoff in
                ISO8601DateFormatter().date(from: record.archivedAt).map { archivedAt in archivedAt < cutoff } ?? true
            } == true
            if bodyExpired {
                fields.removeValue(forKey: "body")
                records.append(ArchiveInputRecord(id: record.id, sourceModifiedAt: record.sourceModifiedAt, fields: fields))
            }
        }
        let cursor = rows.last.flatMap { row in
            row.sentAt.map { MessagesArchiveCursor(sentAt: $0, messageId: row.messageId).storedValue }
        } ?? previous?.cursor
        let values = try database.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let fingerprint = "size:\(values.fileSize ?? 0);modified:\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        let archivedIds = Set(previous?.records.filter { $0.tombstonedAt == nil }.map(\.id) ?? [])
        let deletedIds = currentIds.map { Array(archivedIds.subtracting($0)) } ?? []
        return try store.sync(
            ArchiveSyncBatch(schemaVersion: "icloud-cli.archive-sync.v1", providerId: "messages", providerSchemaVersion: "icloud-cli.messages-archive.v1", sourceFingerprint: fingerprint, cursor: cursor, records: records, deletedIds: deletedIds, failure: nil, sensitiveFields: includeBodies ? ["body"] : nil),
            budget: CrawlBudget(scanLimit: batchLimit, wallClockLimitMilliseconds: 10_000)
        )
    }

    public func search(query: String, includeBodies: Bool, confirmSensitive: Bool = false, limit: Int) throws -> [MessagesArchiveHit] {
        if includeBodies && !confirmSensitive { throw MessagesArchiveError.sensitiveConfirmationRequired }
        let needle = query.lowercased()
        return try ProviderArchiveStore(rootDirectory: archiveDirectory).read(providerId: "messages").records
            .filter { $0.tombstonedAt == nil }
            .compactMap { record -> MessagesArchiveHit? in
                guard let fields = record.fields, case .string(let chatIdentifier) = fields["chatIdentifier"] else { return nil }
                let sender = fields["sender"]?.stringValue
                let sentAt = fields["sentAt"]?.stringValue
                let isFromMe = fields["isFromMe"]?.boolValue ?? false
                let body = includeBodies ? fields["body"]?.stringValue : nil
                let searchable = [record.id, chatIdentifier, sender, body].compactMap { $0 }.joined(separator: " ").lowercased()
                guard needle.isEmpty || searchable.contains(needle) else { return nil }
                return MessagesArchiveHit(schemaVersion: "icloud-cli.messages-search.v1", messageId: record.id, chatIdentifier: chatIdentifier, sender: sender, sentAt: sentAt, isFromMe: isFromMe, body: body)
            }
            .sorted { ($0.sentAt ?? "", $0.messageId) > ($1.sentAt ?? "", $1.messageId) }
            .prefix(min(max(limit, 1), 1_000))
            .map { $0 }
    }

    private func readBatch(
        database: URL, after cursor: MessagesArchiveCursor?, includeBodies: Bool, limit: Int
    ) throws -> (rows: [MessagesArchiveRow], currentIds: Set<String>?) {
        struct Table: Decodable { let name: String }
        struct Identifier: Decodable { let id: String }
        let engine = SQLiteSnapshotQueryEngine.production(source: database)
        return try engine.withSnapshot { snapshot, workspace in
            let tables: [Table] = try engine.querySnapshot(snapshot, workspace: workspace, sql: """
                SELECT lower(name) AS name FROM sqlite_master
                WHERE type IN ('table', 'view')
                  AND lower(name) IN ('recent_messages', 'message', 'chat', 'handle', 'chat_message_join');
                """)
            let names = Set(tables.map(\.name))
            let rowsSQL: String
            let idsSQL: String
            if names.contains("recent_messages") {
                let body = includeBodies ? "body" : "NULL AS body"
                rowsSQL = """
                    SELECT messageId, chatIdentifier, sender, sentAt, isFromMe, \(body)
                    FROM recent_messages \(recentMessagesFloor(after: cursor))
                    ORDER BY sentAt ASC, messageId ASC LIMIT \(limit);
                    """
                idsSQL = "SELECT messageId AS id FROM recent_messages ORDER BY messageId LIMIT \(limit + 1);"
            } else if names.isSuperset(of: ["message", "chat", "handle", "chat_message_join"]) {
                let body = includeBodies ? "m.text" : "NULL"
                rowsSQL = """
                    SELECT CAST(m.ROWID AS TEXT) AS messageId,
                           COALESCE(c.chat_identifier, c.guid, h.id, 'unknown') AS chatIdentifier,
                           h.id AS sender, CAST(m.date AS TEXT) AS sentAt,
                           COALESCE(m.is_from_me, 0) AS isFromMe, \(body) AS body
                    FROM message m
                    LEFT JOIN handle h ON h.ROWID = m.handle_id
                    LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                    LEFT JOIN chat c ON c.ROWID = cmj.chat_id
                    \(appleMessagesFloor(after: cursor))
                    ORDER BY m.date ASC, m.ROWID ASC LIMIT \(limit);
                    """
                idsSQL = "SELECT CAST(ROWID AS TEXT) AS id FROM message ORDER BY ROWID LIMIT \(limit + 1);"
            } else {
                throw LocalInventoryError.unsupportedSchema(store: database.path, detail: "unsupported Messages schema")
            }

            let rows: [MessagesArchiveRow] = try engine.querySnapshot(snapshot, workspace: workspace, sql: rowsSQL)
            let ids: [Identifier] = try engine.querySnapshot(snapshot, workspace: workspace, sql: idsSQL)
            // A truncated identifier scan cannot establish deletions.
            return (rows, ids.count <= limit ? Set(ids.map(\.id)) : nil)
        }
    }

    private func recentMessagesFloor(after cursor: MessagesArchiveCursor?) -> String {
        guard let cursor else { return "" }
        let sentAt = sqlLiteral(cursor.sentAt)
        guard let messageId = cursor.messageId else { return "WHERE sentAt >= '\(sentAt)'" }
        return "WHERE (sentAt > '\(sentAt)' OR (sentAt = '\(sentAt)' AND messageId > '\(sqlLiteral(messageId))'))"
    }

    private func appleMessagesFloor(after cursor: MessagesArchiveCursor?) -> String {
        guard let cursor, let sentAt = Int64(cursor.sentAt) else { return "" }
        guard let messageId = cursor.messageId, let rowId = Int64(messageId) else { return "WHERE m.date >= \(sentAt)" }
        return "WHERE (m.date > \(sentAt) OR (m.date = \(sentAt) AND m.ROWID > \(rowId)))"
    }

    private func sqlLiteral(_ value: String) -> String { value.replacingOccurrences(of: "'", with: "''") }
}

private extension ArchiveValue {
    var stringValue: String? { if case .string(let value) = self { value } else { nil } }
    var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
}
