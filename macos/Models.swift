import Foundation
import AppKit

enum EngineVersion: String, Codable, CaseIterable {
    case renpy7 = "Ren'Py 7.8.7"
    case renpy8 = "Ren'Py 8.6.2"

    var shortBadge: String {
        switch self {
        case .renpy7: return "Ren'Py 7 (Py2)"
        case .renpy8: return "Ren'Py 8 (Py3)"
        }
    }
}

enum EngineOverride: String, Codable, CaseIterable {
    case auto = "auto"
    case force7 = "renpy7"
    case force8 = "renpy8"

    var label: String {
        switch self {
        case .auto: return "自动识别"
        case .force7: return "强制 Ren'Py 7.8.7"
        case .force8: return "强制 Ren'Py 8.6.2"
        }
    }
}

enum ArchiveKind: String, Codable {
    case sevenZip = "7z"
    case rar = "RAR"
    case zip = "ZIP"
    case generic = "Archive"
}

struct ArchiveGroup: Identifiable, Hashable {
    let id: String
    let baseTitle: String
    let kind: ArchiveKind
    let primaryURL: URL
    let volumeURLs: [URL]
    let missingVolumeNames: [String]
    let totalBytes: Int64
    let isDisguised: Bool
    let isExternal: Bool

    var isMultiVolume: Bool {
        volumeURLs.count > 1 || !missingVolumeNames.isEmpty
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

struct PersistedEngineHint: Codable {
    let engine: EngineVersion
    let reason: String
}

struct ManagedGameRecord: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var customTitle: String?
    var extractedRootPath: String
    var gameRootPath: String
    var sourceLabel: String
    var detectedEngine: EngineVersion
    var detectionReason: String
    var engineOverride: EngineOverride = .auto
    var extractedAt: Date
    var lastPlayedAt: Date?
    var launchCount: Int = 0
    var isArchived: Bool = false
}

struct GameEntry: Identifiable, Hashable {
    let id: String
    var title: String
    var customTitle: String?
    let extractedRootURL: URL
    let rootURL: URL
    let gameDirURL: URL
    let sourceLabel: String
    let sourceExists: Bool
    let isArchived: Bool
    let detectedEngine: EngineVersion
    let detectionReason: String
    var engineOverride: EngineOverride
    let iconURL: URL?
    let hasSnapshot: Bool
    let gameBytes: Int64
    var saveBytes: Int64
    var extractedAt: Date
    var lastPlayedAt: Date?
    var launchCount: Int

    var displayTitle: String {
        if let c = customTitle, !c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return c
        }
        return title
    }

    var effectiveEngine: EngineVersion {
        switch engineOverride {
        case .auto: return detectedEngine
        case .force7: return .renpy7
        case .force8: return .renpy8
        }
    }

    var formattedGameSize: String {
        if sourceExists {
            return ByteCountFormatter.string(fromByteCount: gameBytes, countStyle: .file)
        }
        return isArchived ? "已归档释放空间" : "源文件已移除"
    }

    var formattedSaveSize: String {
        saveBytes > 0 ? ByteCountFormatter.string(fromByteCount: saveBytes, countStyle: .file) : "无存档"
    }
}

struct RemoteGameItem: Identifiable, Codable, Hashable {
    let id: String
    let title: String
    let engineRaw: String
    let gameBytes: Int64
    let hasSnapshot: Bool
    let hasIcon: Bool

    var engineVersion: EngineVersion {
        engineRaw.contains("7") ? .renpy7 : .renpy8
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: gameBytes, countStyle: .file)
    }
}

struct OrphanSaveEntry: Identifiable, Hashable {
    let id: String
    let saveURL: URL
    let sizeBytes: Int64
    let modifiedAt: Date

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

struct AppPreferences: Codable {
    var savedPasswords: [String] = []
    var privacyBlurOnInactive: Bool = true
    var appLockEnabled: Bool = false
    var fallbackPin: String = ""
    var startGameMuted: Bool = false
    var showFloatingBall: Bool = true
    var stripRedundantShellOnExtract: Bool = true
    var customGamesLibraryPath: String? = nil
    var remoteServerURL: String = ""
    var remoteCacheLimitMB: Int = 512
    var ignoredSourcePaths: Set<String> = []
}

struct InstalledArchiveBundle {
    let extractedRootURL: URL
    let gameRootURLs: [URL]
    let sourceArchiveName: String
    let strippedShellBytes: Int64
}

enum AppPaths {
    static let bundleURL: URL = Bundle.main.bundleURL

    static let containerRoot: URL = {
        let parent = bundleURL.deletingLastPathComponent()
        return parent.appendingPathComponent("Data", isDirectory: true)
    }()

    static var importsDir: URL { containerRoot.appendingPathComponent("Imports", isDirectory: true) }
    static var defaultGamesDir: URL { containerRoot.appendingPathComponent("Games", isDirectory: true) }
    static var savesDir: URL { containerRoot.appendingPathComponent("Saves", isDirectory: true) }
    static var configDir: URL { containerRoot.appendingPathComponent("Config", isDirectory: true) }
    static var runDir: URL { configDir.appendingPathComponent("run", isDirectory: true) }
    static var remoteStubsDir: URL { configDir.appendingPathComponent("remote_stubs", isDirectory: true) }
    static var prefsFile: URL { configDir.appendingPathComponent("preferences.json") }
    static var recordsFile: URL { configDir.appendingPathComponent("managed_records.json") }

    static let snapshotSlotPrefix = "_filebox_snap-1"
    static let engineHintFilename = ".filebox_engine.json"
    static let cachedCoverFilename = ".filebox_cover.png"

    static func activeGamesLibraryDir(customPath: String?) -> URL {
        if let cp = customPath, !cp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let customURL = URL(fileURLWithPath: cp, isDirectory: true)
            try? FileManager.default.createDirectory(at: customURL, withIntermediateDirectories: true)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: customURL.path, isDirectory: &isDir), isDir.boolValue {
                return customURL
            }
        }
        return defaultGamesDir
    }

    static func snapshotFileURLs(in saveDir: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: saveDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        return items.filter { $0.lastPathComponent.hasPrefix(snapshotSlotPrefix) && $0.pathExtension == "save" }
    }

    static var resourcesDir: URL {
        Bundle.main.resourceURL ?? bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
    }

    static var sevenZipBin: URL { resourcesDir.appendingPathComponent("bin/7zz") }
    static var unrarBin: URL { resourcesDir.appendingPathComponent("bin/unrar") }
    static var bootstrapPy: URL { resourcesDir.appendingPathComponent("filebox_bootstrap.py") }
    static var slimmerPy: URL { resourcesDir.appendingPathComponent("filebox_slimmer.py") }

    static func engineRoot(for version: EngineVersion) -> URL {
        switch version {
        case .renpy7:
            return resourcesDir.appendingPathComponent("Engines/renpy7", isDirectory: true)
        case .renpy8:
            return resourcesDir.appendingPathComponent("Engines/renpy8", isDirectory: true)
        }
    }

    static func enginePythonBin(for version: EngineVersion) -> URL {
        engineRoot(for: version).appendingPathComponent("renpy.app/Contents/MacOS/pythonw")
    }

    static func engineConsolePythonBin(for version: EngineVersion) -> URL {
        engineRoot(for: version).appendingPathComponent("renpy.app/Contents/MacOS/python")
    }

    static func ensureDirectories() {
        let fm = FileManager.default
        for dir in [containerRoot, importsDir, defaultGamesDir, savesDir, configDir, runDir, remoteStubsDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent == ".DS_Store" { continue }
            if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               vals.isRegularFile == true {
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }
}
