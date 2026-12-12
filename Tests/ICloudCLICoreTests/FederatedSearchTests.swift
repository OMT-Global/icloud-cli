import Foundation
import Testing
@testable import ICloudCLICore

@Test func federatedSearchRanksPagesAndPreservesProvenance() throws {
    let root = try federatedSearchFixture("ranking")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProviderArchiveStore(rootDirectory: root)
    _ = try store.sync(searchBatch(provider: "drive", records: [searchRecord("d1", "Quarterly plan", "2026-07-10T10:00:00Z")]), budget: .defaultPolling)
    _ = try store.sync(searchBatch(provider: "shortcuts", records: [searchRecord("s1", "Plan review", "2026-07-11T10:00:00Z")]), budget: .defaultPolling)

    let engine = FederatedArchiveSearch(archiveDirectory: root)
    let first = try engine.search(FederatedSearchRequest(query: "plan", providers: [], since: nil, until: nil, limit: 1, cursor: nil, includeSensitive: false, includeBodies: false, confirmSensitive: false))
    #expect(first.hits.map(\.recordId) == ["s1"])
    #expect(first.hits.first?.evidence.providerSchemaVersion == "shortcuts.v1")
    #expect(first.nextCursor != nil)
    let second = try engine.search(FederatedSearchRequest(query: "plan", providers: [], since: nil, until: nil, limit: 1, cursor: first.nextCursor, includeSensitive: false, includeBodies: false, confirmSensitive: false))
    #expect(second.hits.map(\.recordId) == ["d1"])
}

@Test func federatedSearchRejectsInvalidBoundsAtTheCLI() throws {
    let root = try federatedSearchFixture("invalid-bounds")
    defer { try? FileManager.default.removeItem(at: root) }
    let arguments = ["icloud-cli", "search", "plan", "--archive-dir", root.path]
    for (options, expected) in [
        (["--since", "not-a-date"], "--since"),
        (["--until", "2026-02-30T00:00:00Z"], "--until"),
        (["--since", "2026-07-10T00:00:00Zextra"], "--since"),
        (["--until", "2026-07-10T12:34:56"], "--until"),
        (["--since", "2026-07-10T09:00:00Z", "--until", "2026-07-10T10:00:00+02:00"], "--until"),
    ] {
        let runner = CommandRunner(output: { _ in Issue.record("Unexpected results for invalid bounds") },
                                   errorOutput: { message in #expect(message.contains(expected)) })
        #expect(runner.run(arguments: arguments + options) == 1)
    }
}

@Test func federatedSearchFiltersAndPaginatesByInstant() throws {
    let root = try federatedSearchFixture("instants")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProviderArchiveStore(rootDirectory: root)
    _ = try store.sync(searchBatch(provider: "drive", records: [
        searchRecord("early", "Plan", "2026-07-10T10:00:00+02:00"),
        searchRecord("a", "Plan", "2026-07-10T11:00:00+02:00"),
        searchRecord("b", "Plan", "2026-07-10T09:00:00Z"),
        searchRecord("late", "Plan", "2026-07-10T08:00:00.123456789-01:00"),
        searchRecord("outside", "Plan", "2026-07-10T09:00:00.123456790Z"),
        searchRecord("unknown", "Plan", "not-a-date"),
    ]), budget: .defaultPolling)
    _ = try store.sync(searchBatch(provider: "shortcuts", records: [
        searchRecord("s", "Plan", "2026-07-10T09:00:00.000Z"),
    ]), budget: .defaultPolling)

    let engine = FederatedArchiveSearch(archiveDirectory: root)
    func page(_ cursor: String?) throws -> FederatedSearchPage {
        try engine.search(FederatedSearchRequest(query: "plan", providers: [], since: "2026-07-10T10:00:00+01:00",
            until: "2026-07-10T09:00:00.123456789Z", limit: 2, cursor: cursor,
            includeSensitive: false, includeBodies: false, confirmSensitive: false))
    }
    let first = try page(nil)
    #expect(first.totalMatched == 4)
    #expect(first.hits.map(\.recordId) == ["late", "s"])
    #expect(first.hits.first?.timestamp == "2026-07-10T08:00:00.123456789-01:00")
    let cursor = try #require(first.nextCursor)
    let second = try page(cursor)
    #expect(second.hits.map(\.recordId) == ["b", "a"])
    #expect(second.nextCursor == nil)

    let unbounded = try engine.search(FederatedSearchRequest(query: "plan", providers: [], since: nil,
        until: nil, limit: 10, cursor: nil, includeSensitive: false, includeBodies: false, confirmSensitive: false))
    #expect(unbounded.hits.map(\.recordId) == ["outside", "late", "s", "b", "a", "early", "unknown"])
}

@Test func federatedSearchUsesArchiveTimeOnlyWhenSourceTimeIsAbsent() throws {
    let root = try federatedSearchFixture("missing-time")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProviderArchiveStore(rootDirectory: root, now: { Date(timeIntervalSinceReferenceDate: 0) })
    _ = try store.sync(searchBatch(provider: "drive", records: [
        ArchiveInputRecord(id: "fallback", sourceModifiedAt: nil, fields: ["title": .string("Plan")]),
        searchRecord("invalid", "Plan", "not-a-date"),
    ]), budget: .defaultPolling)
    let engine = FederatedArchiveSearch(archiveDirectory: root)
    let bound = "2001-01-01T00:00:00Z"
    for (since, until) in [(bound, nil), (nil, bound)] as [(String?, String?)] {
        let page = try engine.search(FederatedSearchRequest(query: "plan", providers: [], since: since, until: until,
            limit: 10, cursor: nil, includeSensitive: false, includeBodies: false, confirmSensitive: false))
        #expect(page.hits.map(\.recordId) == ["fallback"])
        #expect(page.hits.first?.timestamp == bound)
    }
}

@Test func federatedSearchInterpretsAppleNanosecondsOnlyForMessages() throws {
    let root = try federatedSearchFixture("messages-times")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProviderArchiveStore(rootDirectory: root)
    let appleDate = "788918400500000000"
    for provider in ["messages", "drive"] {
        _ = try store.sync(searchBatch(provider: provider, records: [
            searchRecord("match", "Plan", appleDate),
            searchRecord("older", "Plan", "788918400499999999"),
        ]), budget: .defaultPolling)
    }
    let page = try FederatedArchiveSearch(archiveDirectory: root).search(FederatedSearchRequest(
        query: "plan", providers: [], since: "2026-01-01T00:00:00.5Z", until: "2026-01-01T00:00:00.500Z",
        limit: 10, cursor: nil, includeSensitive: true, includeBodies: false, confirmSensitive: false))
    #expect(page.hits.map(\.providerId) == ["messages"])
    #expect(page.hits.first?.timestamp == appleDate)
    #expect(page.hits.first?.snippetRedacted == true)
}

@Test func federatedSearchRequiresExplicitSensitiveAndBodyOptIn() throws {
    let root = try federatedSearchFixture("sensitive")
    defer { try? FileManager.default.removeItem(at: root) }
    let adapter = MessagesArchiveAdapter(archiveDirectory: root)
    let db = root.appendingPathComponent("chat.db")
    try makeFederatedMessagesDB(db)
    _ = try adapter.sync(database: db, includeBodies: true, bodyRetentionDays: 7, limit: 10)
    let engine = FederatedArchiveSearch(archiveDirectory: root)

    let hidden = try engine.search(FederatedSearchRequest(query: "secret", providers: [], since: nil, until: nil, limit: 10, cursor: nil, includeSensitive: false, includeBodies: false, confirmSensitive: false))
    #expect(hidden.hits.isEmpty)
    #expect(throws: FederatedSearchError.sensitiveConfirmationRequired) {
        try engine.search(FederatedSearchRequest(query: "secret", providers: ["messages"], since: nil, until: nil, limit: 10, cursor: nil, includeSensitive: true, includeBodies: true, confirmSensitive: false))
    }
    let visible = try engine.search(FederatedSearchRequest(query: "secret", providers: ["messages"], since: nil, until: nil, limit: 10, cursor: nil, includeSensitive: true, includeBodies: true, confirmSensitive: true))
    #expect(visible.hits.first?.snippetRedacted == false)
    #expect(visible.hits.first?.providerId == "messages")
}

@Test func federatedSearchExcludesLegacySensitiveFieldAliasesUntilBodyOptIn() throws {
    let root = try federatedSearchFixture("legacy-sensitive-aliases")
    defer { try? FileManager.default.removeItem(at: root) }
    let aliases: [String: ArchiveValue] = [
        "bodyText": .string("top-secret-alias"),
        "metadata": .object(["htmlBody": .string("nested-secret-alias")]),
        "attachmentData": .string("attachment-secret-alias")
    ]
    let archivedAt = "2026-07-20T00:00:00Z"
    let legacyDocument = ProviderArchiveDocument(schemaVersion: "icloud-cli.archive.v1", providerId: "messages", providerSchemaVersion: "messages.v1", cursor: "done", sourceFingerprint: "legacy-fixture", lastAttemptAt: archivedAt, lastSuccessAt: archivedAt, freshness: .fresh, activeItemCount: 1, tombstoneCount: 0, totalRecordCount: 1, failure: nil, records: [ArchivedRecord(id: "legacy-message", sourceModifiedAt: archivedAt, archivedAt: archivedAt, tombstonedAt: nil, fields: aliases)])
    try JSONEncoder().encode(legacyDocument).write(to: root.appendingPathComponent("messages.json"))
    let engine = FederatedArchiveSearch(archiveDirectory: root)

    let hidden = try engine.search(FederatedSearchRequest(query: "nested-secret-alias", providers: ["messages"], since: nil, until: nil, limit: 10, cursor: nil, includeSensitive: true, includeBodies: false, confirmSensitive: false))
    #expect(hidden.hits.isEmpty)
    #expect(hidden.totalMatched == 0)

    let visible = try engine.search(FederatedSearchRequest(query: "nested-secret-alias", providers: ["messages"], since: nil, until: nil, limit: 10, cursor: nil, includeSensitive: true, includeBodies: true, confirmSensitive: true))
    #expect(visible.hits.map(\.recordId) == ["legacy-message"])
}

@Test func parsesFederatedSearchFiltersAndPagination() throws {
    let command = try CLIParser().parse(arguments: ["icloud-cli", "search", "plan", "--provider", "drive", "--since", "2026-01-01T00:00:00Z", "--cursor", "offset:2", "--limit", "5"])
    guard case .federatedSearch(let options) = command else { Issue.record("Expected federated search"); return }
    #expect(options.query == "plan" && options.providers == ["drive"] && options.cursor == "offset:2" && options.limit == 5)
}

private func searchBatch(provider: String, records: [ArchiveInputRecord]) -> ArchiveSyncBatch {
    ArchiveSyncBatch(schemaVersion: "icloud-cli.archive-sync.v1", providerId: provider, providerSchemaVersion: "\(provider).v1", sourceFingerprint: "fixture", cursor: "done", records: records, deletedIds: [], failure: nil)
}

private func searchRecord(_ id: String, _ title: String, _ timestamp: String) -> ArchiveInputRecord {
    ArchiveInputRecord(id: id, sourceModifiedAt: timestamp, fields: ["title": .string(title)])
}

private func federatedSearchFixture(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("icloud-cli-search-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeFederatedMessagesDB(_ url: URL) throws {
    let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [url.path, "CREATE TABLE recent_messages (messageId TEXT, chatIdentifier TEXT, sender TEXT, sentAt TEXT, isFromMe INTEGER, body TEXT); INSERT INTO recent_messages VALUES ('m1','group','sender','200',0,'secret body');"]
    try process.run(); process.waitUntilExit(); #expect(process.terminationStatus == 0)
}
