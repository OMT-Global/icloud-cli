import Foundation
import Testing
@testable import ICloudCLICore

private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Fixtures/SystemStatus")

@Test func readsStorageQuotaStatusFixture() throws {
    let status = try ICloudStorageStatusReader(cacheFile: fixtures.appendingPathComponent("MobileMeAccounts.plist")).readStatus()

    #expect(status.totalBytes == 200_000_000_000)
    #expect(status.usedBytes == 75_000_000_000)
    #expect(status.availableBytes == 125_000_000_000)
    #expect(status.accountEmail == "operator@example.com")
}

@Test func storagePrefersExplicitAccountQuotaBlock() throws {
    let status = try ICloudStorageStatusReader(cacheFile: fixtures.appendingPathComponent("MobileMeAccountsPreferred.plist")).readStatus()

    #expect(status.totalBytes == 400_000_000_000)
    #expect(status.usedBytes == 100_000_000_000)
    #expect(status.availableBytes == 300_000_000_000)
    #expect(status.accountEmail == "preferred@example.com")
}

@Test func storageRejectsAmbiguousAccountQuotaBlocks() {
    let cacheFile = fixtures.appendingPathComponent("MobileMeAccountsAmbiguous.plist")

    #expect(throws: ICloudStorageStatusError.unreadable(cacheFile.path)) {
        try ICloudStorageStatusReader(cacheFile: cacheFile).readStatus()
    }
    #expect(ICloudStorageStatusError.unreadable(cacheFile.path).localizedDescription.contains("unsupported schema"))
}

@Test func readsFocusStatusFixture() throws {
    let status = try FocusStatusReader(focusDirectory: fixtures.appendingPathComponent("Focus")).readStatus()

    #expect(status.activeFocus == "Work")
    #expect(status.allFocusModes == ["Sleep", "Work"])
    #expect(status.endsAt != nil)
}

@Test func readsDevicesFixture() throws {
    let devices = try ICloudDevicesReader(cacheFile: fixtures.appendingPathComponent("MobileMeAccounts.plist")).listDevices()

    #expect(devices.count == 2)
    #expect(devices.first?.name == "Example Mac")
    #expect(devices.first?.isCurrentDevice == true)
}

@Test func devicesPreferExplicitAccountDeviceBlock() throws {
    let devices = try ICloudDevicesReader(cacheFile: fixtures.appendingPathComponent("MobileMeAccountsPreferred.plist")).listDevices()

    #expect(devices.count == 1)
    #expect(devices.first?.name == "Preferred Mac")
    #expect(devices.first?.model == "Mac15,10")
    #expect(devices.first?.osVersion == "15.5")
    #expect(devices.first?.isCurrentDevice == true)
}

@Test func devicesRejectAmbiguousAccountDeviceBlocks() {
    let cacheFile = fixtures.appendingPathComponent("MobileMeAccountsAmbiguous.plist")

    #expect(throws: ICloudDevicesError.unreadable(cacheFile.path)) {
        try ICloudDevicesReader(cacheFile: cacheFile).listDevices()
    }
    #expect(ICloudDevicesError.unreadable(cacheFile.path).localizedDescription.contains("unsupported schema"))
}

@Test func rejectsUnanchoredMobileMeLookalikes() {
    let cacheFile = fixtures.appendingPathComponent("MobileMeAccountsUnanchored.plist")

    #expect(throws: ICloudStorageStatusError.unreadable(cacheFile.path)) {
        try ICloudStorageStatusReader(cacheFile: cacheFile).readStatus()
    }
    #expect(throws: ICloudDevicesError.unreadable(cacheFile.path)) {
        try ICloudDevicesReader(cacheFile: cacheFile).listDevices()
    }
}

@Test func rendersStatusCommandsAsText() throws {
    let runner = CommandRunner()
    let storage = ICloudStorageStatus(totalBytes: 200_000_000_000, usedBytes: 75_000_000_000, availableBytes: 125_000_000_000, accountEmail: "operator@example.com", lastRefreshedAt: nil)
    #expect(try runner.render(storage, format: .text).contains("75.0 GB used"))

    let focus = FocusStatus(activeFocus: nil, startedAt: nil, endsAt: nil, allFocusModes: [])
    #expect(try runner.render(focus, format: .text) == "Focus: none")
}

@Test func snapshotDoesNotEchoUnsupportedIncludesIntoSafeExports() throws {
    let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: output) }
    let runner = CommandRunner(output: { _ in })
    let arguments = ["icloud-cli", "snapshot", "--include", "private-label", "--output", output.path]

    for flags in [[], ["--redaction", "safe"]] {
        #expect(runner.run(arguments: arguments + flags) == 0)
        let data = try Data(contentsOf: output)
        let report = try JSONDecoder().decode(SnapshotReport.self, from: data)
        #expect(report.redaction == "safe")
        #expect(report.entries.map(\.ok) == [false])
        #expect(!String(decoding: data, as: UTF8.self).contains("private-label"))
    }

    #expect(runner.run(arguments: arguments + ["--redaction", "raw"]) == 0)
    let raw = try JSONDecoder().decode(SnapshotReport.self, from: Data(contentsOf: output))
    #expect(raw.entries.first?.command == "private-label")
    #expect(raw.entries.first?.summary.contains("private-label") == true)
}

@Test func snapshotProtectsFocusNameAndLocalDiagnostics() throws {
    let builder = SnapshotBuilder(focusReader: FocusStatusReader(focusDirectory: fixtures.appendingPathComponent("Focus")))
    let commands = ["focus-status", "unknown", "focus-status"]
    let safe = builder.build(options: MetadataOptions(include: commands))
    #expect(safe.entries.map(\.command) == ["focus-status", "unsupported", "focus-status"])
    #expect(safe.entries.map(\.ok) == [true, false, true])
    #expect(safe.entries.first?.summary == "active")
    #expect(!(try CommandRunner().render(safe, format: .text)).contains("Work"))

    let raw = builder.build(options: MetadataOptions(include: commands, redaction: .raw))
    #expect(raw.entries.first?.summary == "Work")

    let missing = fixtures.appendingPathComponent("missing-private-directory")
    let failing = SnapshotBuilder(focusReader: FocusStatusReader(focusDirectory: missing))
    let failure = failing.build(options: MetadataOptions(include: ["focus-status"], redaction: .safe))
    let entry = try #require(failure.entries.first)
    #expect(entry.command == "focus-status")
    #expect(!entry.ok)
    #expect(entry.summary.contains("Run the command directly"))
    #expect(!(try CommandRunner().render(failure, format: .json)).contains("missing-private-directory"))

    let diagnostic = failing.build(options: MetadataOptions(include: ["focus-status"], redaction: .raw))
    #expect(diagnostic.entries.first?.summary.contains(missing.path) == true)
}
