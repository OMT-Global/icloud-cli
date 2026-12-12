import Foundation
import Testing
@testable import ICloudCLICore

@Test func messagesArchiveIsIncrementalDeduplicatedAndPreservesGroupChats() throws {
    let root = try messagesArchiveFixture("incremental")
    defer { try? FileManager.default.removeItem(at: root) }
    let database = root.appendingPathComponent("chat.db")
    try makeMessagesArchiveDatabase(database)
    let archive = root.appendingPathComponent("archive")
    let adapter = MessagesArchiveAdapter(archiveDirectory: archive)

    let first = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 100)
    let second = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 100)

    #expect(first.status.activeItemCount == 2)
    #expect(second.upsertedCount == 0)
    #expect(second.status.cursor?.hasPrefix("v1:") == true)
    let hits = try adapter.search(query: "group", includeBodies: false, limit: 10)
    #expect(hits.map(\.chatIdentifier) == ["chat-group"])
    #expect(hits.first?.body == nil)

    let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3"); process.arguments = [database.path, "DELETE FROM recent_messages WHERE messageId='m1';"]
    try process.run(); process.waitUntilExit()
    let deleted = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 100)
    #expect(deleted.tombstonedCount == 1)
}

@Test func messagesArchivePaginatesMessagesWithEqualTimestamps() throws {
    let root = try messagesArchiveFixture("equal-timestamps")
    defer { try? FileManager.default.removeItem(at: root) }
    let database = root.appendingPathComponent("chat.db")
    try runMessagesArchiveSQL(database, """
    CREATE TABLE recent_messages (messageId TEXT, chatIdentifier TEXT, sender TEXT, sentAt TEXT, isFromMe INTEGER, body TEXT);
    INSERT INTO recent_messages VALUES ('m1', 'chat-one', '+15550001', '100', 0, 'first');
    INSERT INTO recent_messages VALUES ('m2', 'chat-two', '+15550002', '100', 0, 'second');
    """)
    let adapter = MessagesArchiveAdapter(archiveDirectory: root.appendingPathComponent("archive"))

    let first = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)
    let second = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)

    #expect(first.upsertedCount == 1)
    #expect(second.upsertedCount == 1)
    #expect(second.status.activeItemCount == 2)
    #expect(try adapter.search(query: "", includeBodies: false, limit: 10).map(\.messageId) == ["m2", "m1"])
}

@Test func messagesArchiveBodiesRequireExplicitRetentionAndSearchConfirmation() throws {
    let root = try messagesArchiveFixture("bodies")
    defer { try? FileManager.default.removeItem(at: root) }
    let database = root.appendingPathComponent("chat.db")
    try makeMessagesArchiveDatabase(database)
    let adapter = MessagesArchiveAdapter(archiveDirectory: root.appendingPathComponent("archive"))

    #expect(throws: MessagesArchiveError.bodyRetentionRequired) {
        try adapter.sync(database: database, includeBodies: true, bodyRetentionDays: nil, limit: 10)
    }
    _ = try adapter.sync(database: database, includeBodies: true, bodyRetentionDays: 7, limit: 10)
    #expect(throws: MessagesArchiveError.sensitiveConfirmationRequired) {
        try adapter.search(query: "secret", includeBodies: true, confirmSensitive: false, limit: 10)
    }
    #expect(try adapter.search(query: "secret", includeBodies: true, confirmSensitive: true, limit: 10).count == 1)

    let future = MessagesArchiveAdapter(archiveDirectory: root.appendingPathComponent("archive"), now: { Date(timeIntervalSinceNow: 8 * 86_400) })
    _ = try future.sync(database: database, includeBodies: true, bodyRetentionDays: 7, limit: 10)
    #expect(try future.search(query: "secret", includeBodies: true, confirmSensitive: true, limit: 10).isEmpty)
}

@Test func messagesArchiveReadsAppleSchemaAcrossEqualDatesAndTombstonesDeletedRows() throws {
    let root = try messagesArchiveFixture("apple")
    defer { try? FileManager.default.removeItem(at: root) }
    let database = root.appendingPathComponent("chat.db")
    try makeAppleMessagesArchiveDatabase(database)
    let archive = root.appendingPathComponent("archive")
    let adapter = MessagesArchiveAdapter(archiveDirectory: archive)

    let first = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)
    #expect(first.status.activeItemCount == 1)
    let initial = try #require(adapter.search(query: "", includeBodies: false, limit: 1).first)
    #expect(initial.messageId == "9")
    #expect(initial.chatIdentifier == "chat-group")
    #expect(initial.sender == "member@example.org")
    #expect(initial.sentAt == "771206400000000000")
    #expect(!initial.isFromMe)

    let second = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)
    #expect(second.upsertedCount == 1)
    #expect(second.status.activeItemCount == 2)
    let repeated = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)
    #expect(repeated.upsertedCount == 0)
    #expect(repeated.tombstonedCount == 0)
    #expect(repeated.status.cursor == second.status.cursor)
    let document = try ProviderArchiveStore(rootDirectory: archive).read(providerId: "messages")
    #expect(document.records.allSatisfy { $0.fields?["body"] == nil })

    try runMessagesArchiveSQL(database, "DELETE FROM message WHERE ROWID = 9;")
    let deleted = try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)
    #expect(deleted.tombstonedCount == 1)
    let remaining = try adapter.search(query: "", includeBodies: false, limit: 10)
    #expect(remaining.map(\.messageId) == ["10"])
    #expect(remaining.first?.isFromMe == true)
}

@Test func messagesArchiveAppleBodyRequiresExplicitRetentionAndConfirmedSearch() throws {
    let root = try messagesArchiveFixture("apple-bodies")
    defer { try? FileManager.default.removeItem(at: root) }
    let database = root.appendingPathComponent("chat.db")
    try makeAppleMessagesArchiveDatabase(database)
    let adapter = MessagesArchiveAdapter(archiveDirectory: root.appendingPathComponent("archive"))
    #expect(throws: MessagesArchiveError.bodyRetentionRequired) {
        try adapter.sync(database: database, includeBodies: true, bodyRetentionDays: nil, limit: 10)
    }
    _ = try adapter.sync(database: database, includeBodies: true, bodyRetentionDays: 7, limit: 10)
    #expect(try adapter.search(query: "blueprint", includeBodies: false, limit: 10).isEmpty)
    #expect(throws: MessagesArchiveError.sensitiveConfirmationRequired) {
        try adapter.search(query: "blueprint", includeBodies: true, limit: 10)
    }
    let hits = try adapter.search(query: "blueprint", includeBodies: true, confirmSensitive: true, limit: 10)
    #expect(hits.map(\.body) == ["group blueprint"])
}

@Test func messagesArchiveDoesNotRetryASelectedSchemaFailureAsAnotherLayout() throws {
    let root = try messagesArchiveFixture("invalid-row")
    defer { try? FileManager.default.removeItem(at: root) }
    let database = root.appendingPathComponent("chat.db")
    try makeAppleMessagesArchiveDatabase(database)
    try runMessagesArchiveSQL(database, """
    CREATE TABLE recent_messages (messageId TEXT, chatIdentifier TEXT, sender TEXT, sentAt TEXT, isFromMe INTEGER);
    INSERT INTO recent_messages VALUES ('m1', NULL, NULL, '100', 1);
    """)
    let adapter = MessagesArchiveAdapter(archiveDirectory: root.appendingPathComponent("archive"))
    #expect(throws: LocalInventoryError.sqliteFailure("SQLite returned an invalid JSON result")) {
        try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)
    }
}

@Test func messagesArchiveDistinguishesStoreErrorsFromUnsupportedLayouts() throws {
    let root = try messagesArchiveFixture("missing")
    defer { try? FileManager.default.removeItem(at: root) }
    let database = root.appendingPathComponent("chat.db")
    let archive = root.appendingPathComponent("archive")
    let adapter = MessagesArchiveAdapter(archiveDirectory: archive)
    #expect(throws: LocalInventoryError.missingStore(database.path)) {
        try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)
    }
    try runMessagesArchiveSQL(database, "CREATE TABLE message (ROWID INTEGER PRIMARY KEY);")
    #expect(throws: LocalInventoryError.unsupportedSchema(store: database.path, detail: "unsupported Messages schema")) {
        try adapter.sync(database: database, includeBodies: false, bodyRetentionDays: nil, limit: 1)
    }
    #expect(!FileManager.default.fileExists(atPath: archive.appendingPathComponent("messages.json").path))
}

private func makeAppleMessagesArchiveDatabase(_ url: URL) throws {
    try runMessagesArchiveSQL(url, """
    CREATE TABLE message (ROWID INTEGER PRIMARY KEY, handle_id INTEGER, date INTEGER, is_from_me INTEGER, text TEXT);
    CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
    CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT);
    CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
    INSERT INTO handle VALUES (1, 'member@example.org');
    INSERT INTO chat VALUES (1, 'group-guid', 'chat-group');
    INSERT INTO message VALUES (9, 1, 771206400000000000, NULL, 'group blueprint');
    INSERT INTO message VALUES (10, NULL, 771206400000000000, 1, 'reply');
    INSERT INTO chat_message_join VALUES (1, 9), (1, 10);
    """)
}

@Test func parsesMessagesArchiveAndSearchCommands() throws {
    let archive = try CLIParser().parse(arguments: ["icloud-cli", "messages", "archive", "--confirm-sensitive", "--include-body", "--body-retention-days", "7", "--limit", "50"])
    guard case .messagesArchive(let options) = archive else { Issue.record("Expected messages archive"); return }
    #expect(options.confirmSensitive && options.includeBody && options.bodyRetentionDays == 7 && options.limit == 50)

    let search = try CLIParser().parse(arguments: ["icloud-cli", "messages", "search", "group", "--limit", "5"])
    guard case .messagesSearch(let options) = search else { Issue.record("Expected messages search"); return }
    #expect(options.query == "group" && options.limit == 5)
}

@Test func externalArchiveBatchCannotSelfAuthorizeMessageBodies() throws {
    let data = Data("""
    {"schemaVersion":"icloud-cli.archive-sync.v1","providerId":"messages","providerSchemaVersion":"messages.v1","sourceFingerprint":"source","records":[{"id":"m1","fields":{"body":"secret"}}],"deletedIds":[],"sensitiveFields":["body"]}
    """.utf8)
    let batch = try JSONDecoder().decode(ArchiveSyncBatch.self, from: data)
    #expect(batch.sensitiveFields == nil)
    let root = try messagesArchiveFixture("untrusted-batch")
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(throws: ProviderArchiveError.sensitiveField("body")) {
        try ProviderArchiveStore(rootDirectory: root).sync(batch, budget: .defaultPolling)
    }
}

private func messagesArchiveFixture(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("icloud-cli-messages-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeMessagesArchiveDatabase(_ url: URL) throws {
    let sql = """
    CREATE TABLE recent_messages (messageId TEXT, chatIdentifier TEXT, sender TEXT, sentAt TEXT, isFromMe INTEGER, body TEXT);
    INSERT INTO recent_messages VALUES ('m1', 'chat-direct', '+15550001', '100', 0, 'ordinary');
    INSERT INTO recent_messages VALUES ('m2', 'chat-group', '+15550002', '200', 1, 'group secret');
    """
    try runMessagesArchiveSQL(url, sql)
}

private func runMessagesArchiveSQL(_ url: URL, _ sql: String) throws {
    let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3"); process.arguments = [url.path, sql]
    try process.run(); process.waitUntilExit()
    #expect(process.terminationStatus == 0)
}
