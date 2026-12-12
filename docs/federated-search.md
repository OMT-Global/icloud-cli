# Federated local search

`icloud-cli search QUERY` scans opted-in provider archive documents and returns `icloud-cli.federated-search.v1`. Every hit keeps its provider id and provider-native record id, timestamp, sensitivity, redaction state, archive schema version, source fingerprint, and archive timestamp. Search does not create global people, place, trip, or account identities.

Search orders matches by the instant they occurred, newest first. Ties use provider ID and then record ID, both descending. Each page contains up to 1,000 results. Repeat `--provider ID` to restrict providers and pass the returned cursor with the same filters to continue. Deleted or tombstoned records are excluded.

Time bounds are inclusive. Use `--since` and `--until` separately or together with ISO 8601 timestamps such as `2026-07-10T09:00:00Z` or `2026-07-10T11:00:00.125+02:00`. Include seconds and a time zone. Fractional seconds support up to nine digits. Invalid timestamps and reversed ranges return an error.

Search preserves the original timestamp in each hit. It interprets integer Messages source times as nanoseconds since 2001-01-01 UTC. If the source time is absent, search uses the archive time. If the chosen timestamp cannot be interpreted, the record sorts last in unbounded searches and is excluded whenever either time bound is set.

High-sensitivity providers are excluded unless `--include-sensitive` is present. Body, content, and attachment fields are never indexed unless `--include-bodies` is also present, which requires `--confirm-sensitive`. High-sensitivity metadata-only snippets remain redacted even when the provider is included.

The implementation builds no secondary identity or search database: each query reads the current versioned provider archives. Therefore archive retention and tombstones apply immediately, reindexing means rerunning the query, and archive schema migration occurs through the shared archive reader. A provider joins only after its manifest declares `archive-metadata`; unsupported or missing archives are skipped without weakening another provider's result provenance.
