import Foundation

public enum FederatedSearchError: Error, LocalizedError, Equatable {
    case invalidCursor
    case invalidTimeBound(String)
    case invertedTimeRange
    case sensitiveConfirmationRequired
    public var errorDescription: String? {
        switch self {
        case .invalidCursor: "Invalid federated search cursor."
        case .invalidTimeBound(let flag): "\(flag) requires an ISO 8601 timestamp with a time zone."
        case .invertedTimeRange: "--since must be earlier than or equal to --until."
        case .sensitiveConfirmationRequired: "Body search requires --include-sensitive, --include-bodies, and --confirm-sensitive."
        }
    }
}

public struct FederatedSearchRequest: Equatable, Sendable {
    public let query: String
    public let providers: [String]
    public let since: String?
    public let until: String?
    public let limit: Int
    public let cursor: String?
    public let includeSensitive: Bool
    public let includeBodies: Bool
    public let confirmSensitive: Bool

    public init(query: String, providers: [String], since: String?, until: String?, limit: Int, cursor: String?, includeSensitive: Bool, includeBodies: Bool, confirmSensitive: Bool) {
        self.query = query; self.providers = providers; self.since = since; self.until = until; self.limit = limit; self.cursor = cursor; self.includeSensitive = includeSensitive; self.includeBodies = includeBodies; self.confirmSensitive = confirmSensitive
    }
}

public struct FederatedSearchEvidence: Codable, Equatable, Sendable {
    public let source: String
    public let providerSchemaVersion: String
    public let sourceFingerprint: String?
    public let archivedAt: String
}

public struct FederatedSearchHit: Codable, Equatable, Sendable {
    public let providerId: String
    public let recordId: String
    public let timestamp: String
    public let sensitivity: ProviderSensitivity
    public let snippet: String
    public let snippetRedacted: Bool
    public let evidence: FederatedSearchEvidence
}

public struct FederatedSearchPage: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let hits: [FederatedSearchHit]
    public let nextCursor: String?
    public let totalMatched: Int
    public init(hits: [FederatedSearchHit], nextCursor: String?, totalMatched: Int) { self.schemaVersion = "icloud-cli.federated-search.v1"; self.hits = hits; self.nextCursor = nextCursor; self.totalMatched = totalMatched }
}

public struct FederatedArchiveSearch: Sendable {
    public let archiveDirectory: URL
    public init(archiveDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".icloud-cli/archives")) { self.archiveDirectory = archiveDirectory }

    public func search(_ request: FederatedSearchRequest) throws -> FederatedSearchPage {
        if request.includeBodies && (!request.includeSensitive || !request.confirmSensitive) { throw FederatedSearchError.sensitiveConfirmationRequired }
        let offset = try decodeCursor(request.cursor)
        let selected = Set(request.providers)
        let needle = request.query.lowercased()
        let parser = SearchTimeParser()
        let since = try request.since.map { try parser.bound($0, flag: "--since") }
        let until = try request.until.map { try parser.bound($0, flag: "--until") }
        if let since, let until, since > until { throw FederatedSearchError.invertedTimeRange }
        var hits: [(instant: Duration?, hit: FederatedSearchHit)] = []

        for provider in ProviderRegistry.manifest.providers where provider.capabilities.contains("archive-metadata") {
            if !selected.isEmpty && !selected.contains(provider.id) { continue }
            if provider.sensitivity == .high && !request.includeSensitive { continue }
            guard let document = try? ProviderArchiveStore(rootDirectory: archiveDirectory).read(providerId: provider.id) else { continue }
            for record in document.records where record.tombstonedAt == nil {
                guard let fields = record.fields else { continue }
                let searchable = searchableStrings(fields, includeBodies: request.includeBodies)
                guard needle.isEmpty || ([record.id] + searchable).joined(separator: " ").lowercased().contains(needle) else { continue }
                let timestamp = record.sourceModifiedAt ?? record.archivedAt
                let instant: Duration?
                if provider.id == "messages", let source = record.sourceModifiedAt, let nanos = Int64(source) {
                    instant = .nanoseconds(nanos)
                } else {
                    instant = parser.instant(timestamp)
                }
                if let since { guard let instant, instant >= since else { continue } }
                if let until { guard let instant, instant <= until else { continue } }
                let redacted = provider.sensitivity == .high && !request.includeBodies
                let snippet = redacted ? "[redacted high-sensitivity metadata]" : String((searchable.first(where: { $0.lowercased().contains(needle) }) ?? searchable.first ?? record.id).prefix(160))
                let hit = FederatedSearchHit(providerId: provider.id, recordId: record.id, timestamp: timestamp, sensitivity: provider.sensitivity, snippet: snippet, snippetRedacted: redacted, evidence: FederatedSearchEvidence(source: "provider-archive", providerSchemaVersion: document.providerSchemaVersion, sourceFingerprint: document.sourceFingerprint, archivedAt: record.archivedAt))
                hits.append((instant, hit))
            }
        }
        hits.sort { lhs, rhs in
            if lhs.instant != rhs.instant {
                guard let left = lhs.instant else { return false }
                guard let right = rhs.instant else { return true }
                return left > right
            }
            return (lhs.hit.providerId, lhs.hit.recordId) > (rhs.hit.providerId, rhs.hit.recordId)
        }
        let limit = min(max(request.limit, 1), 1_000)
        let page = hits.dropFirst(min(offset, hits.count)).prefix(limit).map(\.hit)
        let nextOffset = offset + page.count
        return FederatedSearchPage(hits: page, nextCursor: nextOffset < hits.count ? "offset:\(nextOffset)" : nil, totalMatched: hits.count)
    }

    private func decodeCursor(_ cursor: String?) throws -> Int {
        guard let cursor else { return 0 }
        guard cursor.hasPrefix("offset:"), let value = Int(cursor.dropFirst(7)), value >= 0 else { throw FederatedSearchError.invalidCursor }
        return value
    }

    private func searchableStrings(_ fields: [String: ArchiveValue], includeBodies: Bool) -> [String] {
        fields.sorted(by: { $0.key < $1.key }).flatMap { key, value -> [String] in
            strings(value, key: key, includeBodies: includeBodies)
        }
    }

    private func strings(_ value: ArchiveValue, key: String? = nil, includeBodies: Bool) -> [String] {
        if let key, ArchivePrivacy.isSensitiveField(key), !includeBodies { return [] }
        return switch value {
        case .string(let value): [value]
        case .int(let value): [String(value)]
        case .double(let value): [String(value)]
        case .bool(let value): [String(value)]
        case .null: []
        case .array(let values): values.flatMap { strings($0, includeBodies: includeBodies) }
        case .object(let values): values.sorted(by: { $0.key < $1.key }).flatMap { strings($0.value, key: $0.key, includeBodies: includeBodies) }
        }
    }
}

private struct SearchTimeParser {
    private let formatter = DateFormatter()
    private let timestamp = /([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{1,9}))?(Z|[+-][0-9]{2}:?[0-9]{2})/

    init() {
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        formatter.isLenient = false
    }

    func bound(_ value: String, flag: String) throws -> Duration {
        guard let time = instant(value) else { throw FederatedSearchError.invalidTimeBound(flag) }
        return time
    }

    // Compare exact offsets from Apple's 2001 reference date. Date alone rounds nearby nanoseconds.
    func instant(_ value: String) -> Duration? {
        guard let match = value.wholeMatch(of: timestamp),
              let date = formatter.date(from: "\(match.1)\(match.3)") else { return nil }
        let seconds = Duration.seconds(Int64(date.timeIntervalSinceReferenceDate))
        guard let fraction = match.2 else { return seconds }
        let padded = String(fraction).padding(toLength: 9, withPad: "0", startingAt: 0)
        guard let nanos = Int(padded) else { return nil }
        return seconds + .nanoseconds(nanos)
    }
}
