import Foundation

public enum SupportBackupError: Error, Equatable {
    /// The file is missing required backup contents, or those contents do not decode.
    case invalidPackage
    /// `manifest.json` uses a format this version of Arkeys does not restore.
    case unsupportedFormat
    /// Reading or writing the package or the support folder failed.
    case failed
}

/// A portable ZIP copy of Application Support settings and keymap schemes.
///
/// Package layout:
/// ```text
/// manifest.json
/// settings.json
/// Keymaps/{bundleID}/manifest.json
/// Keymaps/{bundleID}/{schemeID}.json
/// ```
public enum SupportBackup {
    public static let formatVersion = 1
    public static let productName = "Arkeys"
    public static let fileExtension = "zip"

    /// `Arkeys-2026-11-30`, without an extension. The save panel adds `.zip`.
    public static func suggestedFilename(date: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let year = parts.year ?? 1970
        let month = parts.month ?? 1
        let day = parts.day ?? 1
        return String(format: "Arkeys-%04d-%02d-%02d", year, month, day)
    }

    public static func export(
        to destination: URL,
        supportRoot: URL? = nil,
        appVersion: String? = nil,
        createdAt: Date = Date()
    ) throws {
        let fileManager = FileManager.default
        let root = supportRoot ?? AppSupportPaths.rootDirectory()
        let work = fileManager.temporaryDirectory
            .appendingPathComponent("ArkeysBackup-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: work) }

        let stage = work.appendingPathComponent("payload", isDirectory: true)
        let archive = work.appendingPathComponent("backup.zip")

        do {
            try fileManager.createDirectory(at: stage, withIntermediateDirectories: true)
            try writeManifest(to: stage, appVersion: appVersion, createdAt: createdAt)
            try copySettings(from: root, to: stage)

            let sourceKeymaps = root.appendingPathComponent("Keymaps", isDirectory: true)
            if isRealDirectory(sourceKeymaps) {
                try copyRegularFiles(
                    from: sourceKeymaps,
                    to: stage.appendingPathComponent("Keymaps", isDirectory: true)
                )
            }

            try runDitto(["-c", "-k", "--norsrc", "--noextattr", stage.path, archive.path])
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: archive)
            } else {
                try fileManager.moveItem(at: archive, to: destination)
            }
        } catch {
            throw SupportBackupError.failed
        }
    }

    public static func restore(from package: URL, supportRoot: URL? = nil) throws {
        let fileManager = FileManager.default
        let destination = supportRoot ?? AppSupportPaths.rootDirectory()
        let scratch = fileManager.temporaryDirectory
            .appendingPathComponent("ArkeysBackup-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: scratch) }

        do {
            try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        } catch {
            throw SupportBackupError.failed
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: package.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw SupportBackupError.invalidPackage
        }
        do {
            // ditto keeps extracted paths inside `scratch` (it does not honor `..`).
            try runDitto(["-x", "-k", "--norsrc", "--noextattr", package.path, scratch.path])
        } catch {
            throw SupportBackupError.failed
        }

        let payload = try validatedPayload(in: scratch)
        try install(payload, supportRoot: destination)
    }

    // MARK: - Package validation & installation

    private struct Manifest: Codable {
        var formatVersion: Int
        var product: String
        var createdAt: Date
        var appVersion: String?
    }

    private struct Payload {
        var settingsData: Data
        var keymapsDirectory: URL?
    }

    private static func validatedPayload(in extractedRoot: URL) throws -> Payload {
        let root = try unwrappedPayloadRoot(in: extractedRoot)
        let entries = try visibleEntries(in: root)
        let names = Set(entries.map(\.lastPathComponent))
        guard names.isSubset(of: ["manifest.json", "settings.json", "Keymaps"]),
              names.contains("manifest.json"),
              names.contains("settings.json") else {
            throw SupportBackupError.invalidPackage
        }

        let manifestURL = root.appendingPathComponent("manifest.json")
        let settingsURL = root.appendingPathComponent("settings.json")
        guard isRegularFile(manifestURL), isRegularFile(settingsURL) else {
            throw SupportBackupError.invalidPackage
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? decoder.decode(Manifest.self, from: manifestData),
              manifest.product == productName else {
            throw SupportBackupError.invalidPackage
        }
        guard manifest.formatVersion == formatVersion else {
            throw SupportBackupError.unsupportedFormat
        }

        guard let settingsData = try? Data(contentsOf: settingsURL),
              (try? decoder.decode(AppSettings.self, from: settingsData)) != nil else {
            throw SupportBackupError.invalidPackage
        }

        var keymapsDirectory: URL?
        if names.contains("Keymaps") {
            let url = root.appendingPathComponent("Keymaps", isDirectory: true)
            try validateKeymapsDirectory(url, decoder: decoder)
            keymapsDirectory = url
        }
        return Payload(settingsData: settingsData, keymapsDirectory: keymapsDirectory)
    }

    private static func validateKeymapsDirectory(_ keymapsDir: URL, decoder: JSONDecoder) throws {
        guard isRealDirectory(keymapsDir) else {
            throw SupportBackupError.invalidPackage
        }
        for targetDir in try visibleEntries(in: keymapsDir) {
            guard isRealDirectory(targetDir) else {
                throw SupportBackupError.invalidPackage
            }
            let entries = try visibleEntries(in: targetDir)
            let manifestURL = targetDir.appendingPathComponent("manifest.json")
            guard isRegularFile(manifestURL),
                  let manifestData = try? Data(contentsOf: manifestURL),
                  let manifest = try? decoder.decode(TargetKeymapManifest.self, from: manifestData) else {
                throw SupportBackupError.invalidPackage
            }
            let expectedNames = Set(manifest.schemes.map { "\($0.id.uuidString).json" })
                .union(["manifest.json"])
            let actualNames = Set(entries.map(\.lastPathComponent))
            guard actualNames == expectedNames else {
                throw SupportBackupError.invalidPackage
            }
            for scheme in manifest.schemes {
                let schemeURL = targetDir.appendingPathComponent("\(scheme.id.uuidString).json")
                guard isRegularFile(schemeURL),
                      let schemeData = try? Data(contentsOf: schemeURL),
                      (try? decoder.decode(CanonicalKeymap.self, from: schemeData)) != nil else {
                    throw SupportBackupError.invalidPackage
                }
            }
        }
    }

    private static func unwrappedPayloadRoot(in root: URL) throws -> URL {
        let entries = try visibleEntries(in: root)
        if entries.count == 1,
           let single = entries.first,
           isRealDirectory(single),
           single.lastPathComponent != "Keymaps" {
            return single
        }
        return root
    }

    private static func visibleEntries(in directory: URL) throws -> [URL] {
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw SupportBackupError.invalidPackage
        }
        return contents.filter { $0.lastPathComponent != "__MACOSX" }
    }

    /// Write settings, then replace `Keymaps/`. Settings are restored if the replace fails.
    /// A crash between the two steps keeps the previous schemes.
    private static func install(_ payload: Payload, supportRoot: URL) throws {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: supportRoot, withIntermediateDirectories: true)
        } catch {
            throw SupportBackupError.failed
        }

        let settingsURL = supportRoot.appendingPathComponent("settings.json")
        let keymapsURL = supportRoot.appendingPathComponent("Keymaps", isDirectory: true)
        let previousSettings = try? Data(contentsOf: settingsURL)

        do {
            try payload.settingsData.write(to: settingsURL, options: .atomic)
            try replaceKeymaps(payload.keymapsDirectory, at: keymapsURL)
        } catch {
            if let previousSettings {
                try? previousSettings.write(to: settingsURL, options: .atomic)
            } else {
                try? fileManager.removeItem(at: settingsURL)
            }
            throw SupportBackupError.failed
        }
    }

    private static func replaceKeymaps(_ incoming: URL?, at destination: URL) throws {
        let fileManager = FileManager.default
        if (try? destination.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            try fileManager.removeItem(at: destination)
        }
        let exists = fileManager.fileExists(atPath: destination.path)
        if let incoming {
            if exists {
                _ = try fileManager.replaceItemAt(destination, withItemAt: incoming)
            } else {
                try fileManager.moveItem(at: incoming, to: destination)
            }
        } else if exists {
            try fileManager.removeItem(at: destination)
        }
    }

    // MARK: - File & archive helpers

    private static func writeManifest(to stage: URL, appVersion: String?, createdAt: Date) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let manifest = Manifest(
            formatVersion: formatVersion,
            product: productName,
            createdAt: createdAt,
            appVersion: appVersion
        )
        try encoder.encode(manifest).write(
            to: stage.appendingPathComponent("manifest.json"),
            options: .atomic
        )
    }

    /// Copy `settings.json` bytes. Re-encoding would drop keys this version does not know.
    private static func copySettings(from root: URL, to stage: URL) throws {
        let source = root.appendingPathComponent("settings.json")
        let destination = stage.appendingPathComponent("settings.json")
        if isRegularFile(source) {
            try FileManager.default.copyItem(at: source, to: destination)
        } else {
            try AppSettingsStore(fileURL: destination).save(AppSettings())
        }
    }

    private static func copyRegularFiles(from sourceRoot: URL, to destinationRoot: URL) throws {
        let fileManager = FileManager.default
        let rootURL = sourceRoot.standardizedFileURL
        let rootPath = rootURL.path
        let prefixCount = rootPath.hasSuffix("/") ? rootPath.count : rootPath.count + 1
        guard let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for case let url as URL in enumerator {
            if url.lastPathComponent == "__MACOSX" {
                enumerator.skipDescendants()
                continue
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let relative = String(url.standardizedFileURL.path.dropFirst(prefixCount))
            let destination = destinationRoot.appendingPathComponent(relative)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: url, to: destination)
        }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isSymbolicLink != true && values.isRegularFile == true
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isSymbolicLink != true && values.isDirectory == true
    }

    private static func runDitto(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SupportBackupError.failed
        }
    }
}
