import XCTest
@testable import KeymapCore

@MainActor
final class SupportBackupTests: XCTestCase {
    func testSuggestedFilenameUsesCalendarDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(
            SupportBackup.suggestedFilename(date: date, calendar: calendar),
            "Arkeys-1970-01-01"
        )
    }

    func testBackupRoundTripReplacesSettingsAndSchemes() throws {
        let source = try makeTempDir()
        let destination = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }

        let sourceStore = KeymapStore(directory: source.appendingPathComponent("Keymaps", isDirectory: true))
        var map = CanonicalKeymap(targetHint: "com.example.game", source: .arkeys(version: "1"))
        map.elements = [
            .button(ButtonElement(
                key: .virtual(0, name: "A"),
                transform: .init(x: 0.2, y: 0.3, size: 0.05)
            )),
        ]
        _ = try sourceStore.create(keymap: map, bundleID: "com.example.game", name: "方案甲")
        let settings = AppSettings(
            lastTargetBundleID: "com.example.game",
            lastTargetAppName: "示例",
            isEnabled: false,
            injectModeRaw: "hidTap",
            showMenuBarIcon: false,
            keymapButtonShape: .rectangle,
            showKeymapOverlay: true,
            keymapOverlayOpacity: 0.5
        )
        try AppSettingsStore(fileURL: source.appendingPathComponent("settings.json")).save(settings)

        let other = KeymapStore(directory: destination.appendingPathComponent("Keymaps", isDirectory: true))
        _ = try other.create(
            keymap: CanonicalKeymap(targetHint: "com.other.app", source: .arkeys(version: "1")),
            bundleID: "com.other.app",
            name: "将被替换"
        )
        try AppSettingsStore(fileURL: destination.appendingPathComponent("settings.json"))
            .save(AppSettings(isEnabled: true, showMenuBarIcon: true))

        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let package = makeTempPackageURL()
        defer { try? FileManager.default.removeItem(at: package) }
        try SupportBackup.export(
            to: package,
            supportRoot: source,
            appVersion: "1.2.3",
            createdAt: createdAt
        )

        let extracted = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: extracted) }
        try extractWithDitto(package, to: extracted)
        let manifest = try Data(contentsOf: extracted.appendingPathComponent("manifest.json"))
        XCTAssertTrue(String(decoding: manifest, as: UTF8.self).contains("\"appVersion\" : \"1.2.3\""))

        try SupportBackup.restore(from: package, supportRoot: destination)
        let loaded = AppSettingsStore(fileURL: destination.appendingPathComponent("settings.json")).load()
        XCTAssertEqual(loaded.lastTargetBundleID, "com.example.game")
        XCTAssertEqual(loaded.lastTargetAppName, "示例")
        XCTAssertFalse(loaded.isEnabled)
        XCTAssertEqual(loaded.injectModeRaw, "hidTap")
        XCTAssertFalse(loaded.showMenuBarIcon)
        XCTAssertEqual(loaded.keymapButtonShape, .rectangle)
        XCTAssertTrue(loaded.showKeymapOverlay)
        XCTAssertEqual(loaded.keymapOverlayOpacity, 0.5)

        let restored = KeymapStore(directory: destination.appendingPathComponent("Keymaps", isDirectory: true))
        XCTAssertEqual(restored.listAllTargets().map(\.bundleID), ["com.example.game"])
        XCTAssertEqual(restored.listSchemes(bundleID: "com.example.game").map(\.name), ["方案甲"])
        XCTAssertEqual(
            restored.loadActive(bundleID: "com.example.game")?.keymap.runnableButtons.first?.key.name,
            "A"
        )
    }

    func testRestoreWithoutKeymapsClearsExistingSchemes() throws {
        let source = try makeTempDir()
        let destination = try makeTempDir()
        let package = makeTempPackageURL()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: package)
        }
        try AppSettingsStore(fileURL: source.appendingPathComponent("settings.json"))
            .save(AppSettings(isEnabled: false))
        let store = KeymapStore(directory: destination.appendingPathComponent("Keymaps", isDirectory: true))
        _ = try store.create(
            keymap: CanonicalKeymap(targetHint: "com.example.app", source: .arkeys(version: "1")),
            bundleID: "com.example.app",
            name: "旧方案"
        )

        try SupportBackup.export(to: package, supportRoot: source)
        try SupportBackup.restore(from: package, supportRoot: destination)

        XCTAssertFalse(
            AppSettingsStore(fileURL: destination.appendingPathComponent("settings.json")).load().isEnabled
        )
        XCTAssertTrue(store.listAllTargets().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("Keymaps").path
        ))
    }

    func testUnsupportedFormatDoesNotReplaceSupportFiles() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsURL = root.appendingPathComponent("settings.json")
        try AppSettingsStore(fileURL: settingsURL).save(AppSettings(isEnabled: true, showMenuBarIcon: false))
        let original = try Data(contentsOf: settingsURL)

        let package = try makeZip([
            ("manifest.json", Data(#"{"createdAt":"2026-01-01T00:00:00Z","formatVersion":99,"product":"Arkeys"}"#.utf8)),
            ("settings.json", try JSONEncoder().encode(AppSettings(isEnabled: false))),
        ])
        defer { try? FileManager.default.removeItem(at: package) }

        XCTAssertThrowsError(try SupportBackup.restore(from: package, supportRoot: root)) { error in
            XCTAssertEqual(error as? SupportBackupError, .unsupportedFormat)
        }
        XCTAssertEqual(try Data(contentsOf: settingsURL), original)
    }

    func testInvalidPackageDoesNotReplaceSupportFiles() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsURL = root.appendingPathComponent("settings.json")
        try AppSettingsStore(fileURL: settingsURL).save(AppSettings(lastTargetAppName: "保持不变"))
        let original = try Data(contentsOf: settingsURL)

        let wrongProduct = try makeZip([
            ("manifest.json", Data(#"{"createdAt":"2026-01-01T00:00:00Z","formatVersion":1,"product":"Other"}"#.utf8)),
            ("settings.json", try JSONEncoder().encode(AppSettings())),
        ])
        defer { try? FileManager.default.removeItem(at: wrongProduct) }

        XCTAssertThrowsError(try SupportBackup.restore(from: wrongProduct, supportRoot: root)) { error in
            XCTAssertEqual(error as? SupportBackupError, .invalidPackage)
        }
        XCTAssertEqual(try Data(contentsOf: settingsURL), original)

        let notZip = makeTempPackageURL()
        try Data("not a zip".utf8).write(to: notZip)
        defer { try? FileManager.default.removeItem(at: notZip) }

        XCTAssertThrowsError(try SupportBackup.restore(from: notZip, supportRoot: root)) { error in
            XCTAssertEqual(error as? SupportBackupError, .failed)
        }
        XCTAssertEqual(try Data(contentsOf: settingsURL), original)
    }

    func testInvalidKeymapsPayloadDoesNotReplaceSupportFiles() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsURL = root.appendingPathComponent("settings.json")
        try AppSettingsStore(fileURL: settingsURL).save(AppSettings(lastTargetAppName: "保持不变"))
        let original = try Data(contentsOf: settingsURL)

        let validManifest = Data(#"{"createdAt":"2026-01-01T00:00:00Z","formatVersion":1,"product":"Arkeys"}"#.utf8)
        let validSettings = try JSONEncoder().encode(AppSettings())
        let schemeID = UUID()
        let targetManifest = Data("""
        {"activeSchemeID":"\(schemeID.uuidString)","bundleID":"com.example.game","schemes":[{"id":"\(schemeID.uuidString)","name":"A","updatedAt":"2026-01-01T00:00:00Z"}]}
        """.utf8)

        let missingSchemeFile = try makeZip([
            ("manifest.json", validManifest),
            ("settings.json", validSettings),
            ("Keymaps/com.example.game/manifest.json", targetManifest),
        ])
        defer { try? FileManager.default.removeItem(at: missingSchemeFile) }
        XCTAssertThrowsError(try SupportBackup.restore(from: missingSchemeFile, supportRoot: root)) { error in
            XCTAssertEqual(error as? SupportBackupError, .invalidPackage)
        }

        let corruptedScheme = try makeZip([
            ("manifest.json", validManifest),
            ("settings.json", validSettings),
            ("Keymaps/com.example.game/manifest.json", targetManifest),
            ("Keymaps/com.example.game/\(schemeID.uuidString).json", Data("not-json".utf8)),
        ])
        defer { try? FileManager.default.removeItem(at: corruptedScheme) }
        XCTAssertThrowsError(try SupportBackup.restore(from: corruptedScheme, supportRoot: root)) { error in
            XCTAssertEqual(error as? SupportBackupError, .invalidPackage)
        }

        XCTAssertEqual(try Data(contentsOf: settingsURL), original)
    }

    func testRestoreRejectsSymlinks() throws {
        let root = try makeTempDir()
        let stage = try makeTempDir()
        let package = makeTempPackageURL()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: stage)
            try? FileManager.default.removeItem(at: package)
            try? FileManager.default.removeItem(at: outside)
        }

        try Data(#"{"createdAt":"2026-01-01T00:00:00Z","formatVersion":1,"product":"Arkeys"}"#.utf8)
            .write(to: stage.appendingPathComponent("manifest.json"))
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: stage.appendingPathComponent("settings.json"),
            withDestinationURL: outside
        )
        try compressWithDitto(stage, to: package, keepParent: false)

        XCTAssertThrowsError(try SupportBackup.restore(from: package, supportRoot: root)) { error in
            XCTAssertEqual(error as? SupportBackupError, .invalidPackage)
        }
    }

    func testExportCopiesSettingsBytes() throws {
        let source = try makeTempDir()
        let package = makeTempPackageURL()
        let extracted = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: package)
            try? FileManager.default.removeItem(at: extracted)
        }

        let raw = Data(#"{"futureFlag":true,"isEnabled":false}"#.utf8)
        try raw.write(to: source.appendingPathComponent("settings.json"))
        try SupportBackup.export(to: package, supportRoot: source)
        try extractWithDitto(package, to: extracted)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("settings.json")), raw)
    }

    func testExportSkipsSymlinks() throws {
        let root = try makeTempDir()
        let package = makeTempPackageURL()
        let extracted = try makeTempDir()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: package)
            try? FileManager.default.removeItem(at: extracted)
            try? FileManager.default.removeItem(at: outside)
        }

        let keymaps = root.appendingPathComponent("Keymaps", isDirectory: true)
        try FileManager.default.createDirectory(at: keymaps, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: keymaps.appendingPathComponent("linked.json"),
            withDestinationURL: outside
        )

        try SupportBackup.export(to: package, supportRoot: root)
        try extractWithDitto(package, to: extracted)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: extracted.appendingPathComponent("Keymaps/linked.json").path
        ))
    }

    func testRestoresFinderRecompressedZipFolder() throws {
        let source = try makeTempDir()
        let destination = try makeTempDir()
        let exported = makeTempPackageURL()
        let unpackedFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Arkeys-2026-11-30-\(UUID().uuidString)", isDirectory: true)
        let recompressed = makeTempPackageURL()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: exported)
            try? FileManager.default.removeItem(at: unpackedFolder)
            try? FileManager.default.removeItem(at: recompressed)
        }

        let sourceStore = KeymapStore(directory: source.appendingPathComponent("Keymaps", isDirectory: true))
        _ = try sourceStore.create(
            keymap: CanonicalKeymap(targetHint: "com.example.game", source: .arkeys(version: "1")),
            bundleID: "com.example.game",
            name: "Finder 重压测试"
        )
        try AppSettingsStore(fileURL: source.appendingPathComponent("settings.json"))
            .save(AppSettings(lastTargetBundleID: "com.example.game", isEnabled: false))

        try SupportBackup.export(to: exported, supportRoot: source)
        try extractWithDitto(exported, to: unpackedFolder)
        try Data("finder".utf8).write(to: unpackedFolder.appendingPathComponent(".DS_Store"))
        try compressWithDitto(unpackedFolder, to: recompressed, keepParent: true)

        try SupportBackup.restore(from: recompressed, supportRoot: destination)
        XCTAssertFalse(
            AppSettingsStore(fileURL: destination.appendingPathComponent("settings.json")).load().isEnabled
        )
        let restored = KeymapStore(directory: destination.appendingPathComponent("Keymaps", isDirectory: true))
        XCTAssertEqual(restored.listSchemes(bundleID: "com.example.game").map(\.name), ["Finder 重压测试"])
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTempPackageURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(SupportBackup.fileExtension)
    }

    private func makeZip(_ files: [(String, Data)]) throws -> URL {
        let stage = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: stage) }
        for (path, data) in files {
            let url = stage.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url)
        }
        let archive = makeTempPackageURL()
        try compressWithDitto(stage, to: archive, keepParent: false)
        return archive
    }

    private func extractWithDitto(_ package: URL, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", package.path, directory.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func compressWithDitto(_ directory: URL, to package: URL, keepParent: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        var args = ["-c", "-k"]
        if keepParent { args.append("--keepParent") }
        args.append(contentsOf: [directory.path, package.path])
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
