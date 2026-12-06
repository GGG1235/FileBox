import Foundation
import SwiftUI
import UIKit
import LocalAuthentication

struct DeletePromptContext: Identifiable {
    let id = UUID()
    let entries: [GameEntry]

    var totalSourceBytes: Int64 {
        var seen = Set<String>()
        var sum: Int64 = 0
        for e in entries where e.sourceExists {
            let p = e.extractedRootURL.standardizedFileURL.path
            if seen.insert(p).inserted { sum += e.gameBytes }
        }
        return sum
    }

    var formattedTotalSourceSize: String {
        ByteCountFormatter.string(fromByteCount: totalSourceBytes, countStyle: .file)
    }

    var anySourceExists: Bool {
        entries.contains { $0.sourceExists }
    }
}

enum PickerMode: Identifiable {
    case importArchiveFiles
    case importFolder
    case bindExternalUSBDrive

    var id: Int {
        switch self {
        case .importArchiveFiles: return 1
        case .importFolder: return 2
        case .bindExternalUSBDrive: return 3
        }
    }
}

struct CrossEngineSwitchContext: Identifiable {
    let id = UUID()
    let targetGameID: String
    let targetDisplayTitle: String
    let targetEngine: EngineVersion
    let currentTitle: String
    let currentEngine: EngineVersion
    let isRemote: Bool
    let resumeSnapshot: Bool
}

@MainActor
final class IOSFileBoxViewModel: ObservableObject {
    @Published var games: [GameEntry] = []
    @Published var archivedGames: [GameEntry] = []
    @Published var allManagedEntries: [GameEntry] = []
    @Published var pendingArchives: [ArchiveGroup] = []
    @Published var orphanSaves: [OrphanSaveEntry] = []
    @Published var prefs: AppPreferences = AppPreferences()

    // Remote LAN Streaming
    @Published var remoteGames: [RemoteGameItem] = []
    @Published var isLoadingRemote = false
    let bonjourBrowser = BonjourHostBrowser()
    let wifiServer = WiFiTransferServer()

    // Progress state
    @Published var isBusy = false
    @Published var busyProgress: Double = 0
    @Published var busyStatus = ""
    private var currentCancelToken: ArchiveEngine.CancellationToken?

    // Prompts & Pickers
    @Published var activePickerMode: PickerMode?
    @Published var passwordPromptGroup: ArchiveGroup?
    @Published var passwordPromptStagingCleanup: URL?
    @Published var passwordInput = ""
    @Published var passwordErrorMessage: String?
    @Published var cleanupCandidateGroup: ArchiveGroup?
    @Published var deletePromptContext: DeletePromptContext?
    @Published var renameTargetGame: GameEntry?
    @Published var renameInputText = ""
    @Published var shareFileURL: URL?

    // Alerts & Toast
    @Published var bannerMessage: String?
    @Published var alertTitle = "提示"
    @Published var showAlert = false
    @Published var alertBody = ""

    // Privacy, Lock & In-App Engine Suspension State
    @Published var isLocked = false
    @Published var isAppInactive = false
    @Published var isInEngineMode = false
    @Published var loadedEngineVersion: EngineVersion? = nil
    @Published var activeEngineGameID: String? = nil
    @Published var activeEngineGameTitle: String = ""
    @Published var isGameSuspendedOnShelf = false
    @Published var crossEnginePrompt: CrossEngineSwitchContext? = nil

    private var recordsMap: [String: ManagedGameRecord] = [:]
    private var suspendObserver: NSObjectProtocol?

    var currentGamesLibraryDir: URL {
        AppPaths.resolveActiveGamesLibraryDir(bookmarkData: prefs.externalUSBBookmarkData)
    }

    init() {
        AppPaths.ensureDirectories()
        loadPreferences()
        loadRecords()
        if prefs.appLockEnabled {
            isLocked = true
        }
        wifiServer.gamesProvider = { [weak self] in self?.games ?? [] }
        wifiServer.onUploadCompleted = { [weak self] in
            Task { @MainActor in
                self?.refreshAll()
                self?.showToast("已接收网页上传的压缩包")
            }
        }
        suspendObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(FBNotificationEngineDidSuspendToShelf),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                IOSFloatingOverlayManager.shared.removeAll()
                self.isInEngineMode = false
                self.isGameSuspendedOnShelf = true
                self.refreshAll()
                self.showToast("⚡ 已保存实时快照并挂起回书架")
            }
        }
        refreshAll()
        if !isLocked {
            checkPendingCrossEngineAutoLaunch()
        }
    }

    // MARK: - Persistence

    func loadPreferences() {
        if let data = try? Data(contentsOf: AppPaths.prefsFile),
           let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data) {
            self.prefs = decoded
        }
    }

    func savePreferences() {
        if let data = try? JSONEncoder().encode(prefs) {
            try? data.write(to: AppPaths.prefsFile, options: .atomic)
        }
    }

    private func loadRecords() {
        if let data = try? Data(contentsOf: AppPaths.recordsFile),
           let decoded = try? JSONDecoder().decode([String: ManagedGameRecord].self, from: data) {
            self.recordsMap = decoded
        }
    }

    private func saveRecords() {
        if let data = try? JSONEncoder().encode(recordsMap) {
            try? data.write(to: AppPaths.recordsFile, options: .atomic)
        }
    }

    func rememberPassword(_ pw: String) {
        guard !pw.isEmpty else { return }
        prefs.savedPasswords.removeAll { $0 == pw }
        prefs.savedPasswords.insert(pw, at: 0)
        if prefs.savedPasswords.count > 25 {
            prefs.savedPasswords = Array(prefs.savedPasswords.prefix(25))
        }
        savePreferences()
    }

    func removeSavedPassword(_ pw: String) {
        prefs.savedPasswords.removeAll { $0 == pw }
        savePreferences()
    }

    // MARK: - External USB-C Drive Bookmark Binding

    func bindExternalDriveFolder(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let bData = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            prefs.externalUSBBookmarkData = bData
            prefs.externalUSBDisplayName = url.lastPathComponent
            savePreferences()
            refreshAll()
            showToast("已绑定外置游戏库：\(url.lastPathComponent)")
        } catch {
            presentError("绑定外部存储失败：\(error.localizedDescription)")
        }
    }

    func unbindExternalDrive() {
        prefs.externalUSBBookmarkData = nil
        prefs.externalUSBDisplayName = nil
        savePreferences()
        refreshAll()
        showToast("已切回本机内部游戏库")
    }

    // MARK: - Record Registration & Scanning

    private func cacheCoverIcon(id: String, iconURL: URL?) {
        guard let src = iconURL, let data = try? Data(contentsOf: src), let img = UIImage(data: data), let png = img.pngData() else { return }
        let saveFolder = AppPaths.savesDir.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        try? png.write(to: saveFolder.appendingPathComponent(AppPaths.cachedCoverFilename), options: .atomic)
    }

    private func makeStableID(extractedRoot: URL, gameRoot: URL, parsedTitle: String) -> String {
        let baseName = extractedRoot.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        if let archivedMatch = recordsMap.values.first(where: { $0.isArchived && ($0.id == baseName || $0.title == parsedTitle) }) {
            return archivedMatch.id
        }
        let subName = gameRoot.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let combined = (baseName == subName) ? baseName : "\(baseName)_\(subName)"
        if let existing = recordsMap[combined],
           existing.gameRootPath != gameRoot.standardizedFileURL.path && !existing.isArchived {
            return "\(combined)_\(abs(gameRoot.standardizedFileURL.path.hashValue) % 10000)"
        }
        return combined
    }

    private func registerOrUpdateRecord(extractedRoot: URL, gameRoot: URL, sourceLabel: String) {
        let extStd = extractedRoot.standardizedFileURL.path
        let gameStd = gameRoot.standardizedFileURL.path
        if prefs.ignoredSourcePaths.remove(extStd) != nil { savePreferences() }

        let (ver, reason) = RenPyScanner.detectEngine(for: gameRoot)
        let (title, iconURL) = RenPyScanner.parseTitleAndIcon(for: gameRoot)

        if let match = recordsMap.first(where: { $0.value.gameRootPath == gameStd }) {
            let eid = match.key
            var rec = match.value
            rec.title = title
            rec.detectedEngine = ver
            rec.detectionReason = reason
            rec.isArchived = false
            recordsMap[eid] = rec
            cacheCoverIcon(id: eid, iconURL: iconURL)
            saveRecords()
            return
        }

        let id = makeStableID(extractedRoot: extractedRoot, gameRoot: gameRoot, parsedTitle: title)
        let prev = recordsMap[id]
        recordsMap[id] = ManagedGameRecord(
            id: id,
            title: title,
            customTitle: prev?.customTitle,
            extractedRootPath: extStd,
            gameRootPath: gameStd,
            sourceLabel: sourceLabel,
            detectedEngine: ver,
            detectionReason: reason,
            engineOverride: prev?.engineOverride ?? .auto,
            extractedAt: Date(),
            lastPlayedAt: prev?.lastPlayedAt,
            launchCount: prev?.launchCount ?? 0,
            isArchived: false
        )
        cacheCoverIcon(id: id, iconURL: iconURL)
        saveRecords()
    }

    func refreshAll() {
        AppPaths.ensureDirectories()
        let fm = FileManager.default

        var scanDirs = [AppPaths.defaultGamesDir]
        let activeLib = currentGamesLibraryDir
        if activeLib.standardizedFileURL.path != AppPaths.defaultGamesDir.standardizedFileURL.path {
            scanDirs.append(activeLib)
        }

        var didDiscover = false
        for libDir in scanDirs {
            if let items = try? fm.contentsOfDirectory(at: libDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for folder in items {
                    guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                    let folderStd = folder.standardizedFileURL.path
                    if prefs.ignoredSourcePaths.contains(folderStd) { continue }
                    if !recordsMap.values.contains(where: { $0.extractedRootPath == folderStd && !$0.isArchived }) {
                        for r in RenPyScanner.findGameRoots(inside: folder) {
                            registerOrUpdateRecord(extractedRoot: folder, gameRoot: r, sourceLabel: "存储库扫描")
                            didDiscover = true
                        }
                    }
                }
            }
        }
        if didDiscover { saveRecords() }

        var allEntries: [GameEntry] = []
        for (_, rec) in recordsMap {
            let extURL = URL(fileURLWithPath: rec.extractedRootPath, isDirectory: true)
            let gRootURL = URL(fileURLWithPath: rec.gameRootPath, isDirectory: true)
            let gDirURL = gRootURL.appendingPathComponent("game", isDirectory: true)

            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: gDirURL.path, isDirectory: &isDir) && isDir.boolValue

            var title = rec.title
            var iconURL: URL?
            var detectedVer = rec.detectedEngine
            var reason = rec.detectionReason

            let saveFolder = AppPaths.savesDir.appendingPathComponent(rec.id, isDirectory: true)
            let cachedCover = saveFolder.appendingPathComponent(AppPaths.cachedCoverFilename)

            if exists {
                let parsed = RenPyScanner.parseTitleAndIcon(for: gRootURL)
                title = parsed.0
                iconURL = parsed.1
                let det = RenPyScanner.detectEngine(for: gRootURL)
                detectedVer = det.0
                reason = det.1
                if iconURL != nil && !fm.fileExists(atPath: cachedCover.path) {
                    cacheCoverIcon(id: rec.id, iconURL: iconURL)
                }
            }
            if iconURL == nil && fm.fileExists(atPath: cachedCover.path) {
                iconURL = cachedCover
            }

            let sourceSize = exists ? AppPaths.directorySize(at: extURL) : 0
            let sSize = fm.fileExists(atPath: saveFolder.path) ? AppPaths.directorySize(at: saveFolder) : 0
            let hasSnap = !AppPaths.snapshotFileURLs(in: saveFolder).isEmpty

            allEntries.append(GameEntry(
                id: rec.id,
                title: title,
                customTitle: rec.customTitle,
                extractedRootURL: extURL,
                rootURL: gRootURL,
                gameDirURL: gDirURL,
                sourceLabel: rec.sourceLabel,
                sourceExists: exists,
                isArchived: rec.isArchived && !exists,
                detectedEngine: detectedVer,
                detectionReason: reason,
                engineOverride: rec.engineOverride,
                iconURL: iconURL,
                hasSnapshot: hasSnap,
                gameBytes: sourceSize,
                saveBytes: sSize,
                extractedAt: rec.extractedAt,
                lastPlayedAt: rec.lastPlayedAt,
                launchCount: rec.launchCount
            ))
        }

        allEntries.sort { ($0.lastPlayedAt ?? $0.extractedAt) > ($1.lastPlayedAt ?? $1.extractedAt) }
        self.allManagedEntries = allEntries
        self.games = allEntries.filter { $0.sourceExists }
        self.archivedGames = allEntries.filter { !$0.sourceExists && $0.isArchived }

        // Scan BOTH Documents/ root (excluding system folders) AND Documents/Imports/ so Files App drops work anywhere!
        let reservedNames: Set<String> = ["Imports", "Games", "Saves", "Config"]
        var candidateArchiveURLs: [URL] = []
        if let rootItems = try? fm.contentsOfDirectory(at: AppPaths.documentsDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for item in rootItems where !reservedNames.contains(item.lastPathComponent) {
                candidateArchiveURLs.append(item)
            }
        }
        if let impItems = try? fm.contentsOfDirectory(at: AppPaths.importsDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            candidateArchiveURLs.append(contentsOf: impItems)
        }
        self.pendingArchives = ArchiveEngine.shared.scanArchiveGroups(in: candidateArchiveURLs, isExternal: false)
    }

    func restoreIgnoredFolders() {
        prefs.ignoredSourcePaths.removeAll()
        savePreferences()
        refreshAll()
        showToast("已恢复扫描全部本地目录")
    }

    // MARK: - Picker Handling & Extraction

    func handlePickedURLs(_ urls: [URL], mode: PickerMode) {
        guard !urls.isEmpty else { return }
        if mode == .bindExternalUSBDrive, let first = urls.first {
            bindExternalDriveFolder(first)
            return
        }

        let fm = FileManager.default
        var archiveCandidates: [URL] = []
        var registeredCount = 0

        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }

            var isDir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue {
                let roots = RenPyScanner.findGameRoots(inside: u)
                if !roots.isEmpty {
                    // Copy or register depending on whether inside accessible location
                    let dst = currentGamesLibraryDir.appendingPathComponent(u.lastPathComponent, isDirectory: true)
                    if !fm.fileExists(atPath: dst.path), (try? fm.copyItem(at: u, to: dst)) != nil {
                        for r in RenPyScanner.findGameRoots(inside: dst) {
                            if prefs.stripRedundantShellOnExtract { _ = RenPyScanner.persistEngineHintAndStripShell(in: r) }
                            registerOrUpdateRecord(extractedRoot: dst, gameRoot: r, sourceLabel: "文件夹导入")
                            registeredCount += 1
                        }
                    } else {
                        for r in roots {
                            registerOrUpdateRecord(extractedRoot: u, gameRoot: r, sourceLabel: "外部目录接入")
                            registeredCount += 1
                        }
                    }
                    continue
                }
            }
            archiveCandidates.append(u)
        }

        if registeredCount > 0 {
            refreshAll()
            showToast("已导入 \(registeredCount) 款游戏")
        }
        guard !archiveCandidates.isEmpty else { return }

        let groups = ArchiveEngine.shared.scanArchiveGroups(in: archiveCandidates, isExternal: true)
        guard let firstGroup = groups.first else {
            if archiveCandidates.count == 1 {
                presentError("未能识别该文件；若是分卷压缩包，请框选全部同组分卷，或点「选择压缩包所在文件夹」一次性授权整组读取。")
            }
            return
        }
        startExtractionFlow(for: firstGroup)
    }

    func startExtractionFlow(for group: ArchiveGroup) {
        guard !isBusy else { return }
        if !group.missingVolumeNames.isEmpty {
            presentError("缺少分卷：\n\(group.missingVolumeNames.joined(separator: "\n"))\n\n若是外部目录分卷，请使用「选择压缩包所在文件夹」一次性授权全部同组分卷。")
            return
        }

        isBusy = true
        busyProgress = 0.01
        busyStatus = "正在预检 \(group.baseTitle)…"
        let savedPWs = prefs.savedPasswords

        Task.detached(priority: .userInitiated) {
            let probe = ArchiveEngine.shared.probeArchive(group: group, savedPasswords: savedPWs)
            await MainActor.run {
                switch probe {
                case .ready(let bytes):
                    self.executeExtraction(group: group, password: nil, estimatedBytes: bytes, stagingToClean: nil)
                case .unlockedWithSavedPassword(let pw, let bytes):
                    self.showToast("已用密码本自动解锁：\(group.baseTitle)")
                    self.executeExtraction(group: group, password: pw, estimatedBytes: bytes, stagingToClean: nil)
                case .requiresPassword:
                    self.isBusy = false
                    self.passwordInput = ""
                    self.passwordErrorMessage = nil
                    self.passwordPromptStagingCleanup = nil
                    self.passwordPromptGroup = group
                case .missingVolumes(let m):
                    self.isBusy = false
                    self.presentError("缺少分卷：\(m.joined(separator: ", "))")
                case .failed(let msg):
                    self.isBusy = false
                    self.presentError(msg)
                }
            }
        }
    }

    func submitPasswordAndExtract() {
        guard let group = passwordPromptGroup else { return }
        guard !passwordInput.isEmpty else {
            passwordErrorMessage = "请输入解压密码"
            return
        }
        let pw = passwordInput
        let st = passwordPromptStagingCleanup
        passwordPromptGroup = nil
        passwordPromptStagingCleanup = nil
        isBusy = true
        busyProgress = 0.02
        busyStatus = "正在解密解压 \(group.baseTitle)…"
        executeExtraction(group: group, password: pw, estimatedBytes: 0, stagingToClean: st)
    }

    func cancelPasswordPrompt() {
        if let st = passwordPromptStagingCleanup { try? FileManager.default.removeItem(at: st) }
        passwordPromptStagingCleanup = nil
        passwordPromptGroup = nil
    }

    func cancelActiveTask() {
        currentCancelToken?.cancel()
    }

    private func executeExtraction(group: ArchiveGroup, password: String?, estimatedBytes: Int64, stagingToClean: URL?) {
        let token = ArchiveEngine.CancellationToken()
        self.currentCancelToken = token
        let savedPWs = prefs.savedPasswords
        let libDir = currentGamesLibraryDir
        let stripShell = prefs.stripRedundantShellOnExtract

        Task.detached(priority: .userInitiated) {
            do {
                let outcome = try ArchiveEngine.shared.extractGroup(
                    group: group,
                    password: password,
                    savedPasswords: savedPWs,
                    uncompressedEstimate: estimatedBytes,
                    targetLibraryDir: libDir,
                    stripRedundantShell: stripShell,
                    token: token,
                    onProgress: { pct, msg in
                        Task { @MainActor in
                            self.busyProgress = pct
                            self.busyStatus = msg
                        }
                    }
                )
                if let st = stagingToClean { try? FileManager.default.removeItem(at: st) }

                await MainActor.run {
                    self.isBusy = false
                    self.currentCancelToken = nil
                    if let pw = password, !pw.isEmpty { self.rememberPassword(pw) }

                    switch outcome {
                    case .installedBundle(let bundle):
                        for gr in bundle.gameRootURLs {
                            self.registerOrUpdateRecord(
                                extractedRoot: bundle.extractedRootURL,
                                gameRoot: gr,
                                sourceLabel: "解压自 \(bundle.sourceArchiveName)"
                            )
                        }
                        self.refreshAll()
                        if bundle.strippedShellBytes > 0 {
                            let sStr = ByteCountFormatter.string(fromByteCount: bundle.strippedShellBytes, countStyle: .file)
                            self.showToast("导入完成！自动剥壳立省 \(sStr)")
                        } else {
                            self.showToast("成功导入书架！")
                        }
                        if stagingToClean == nil {
                            self.cleanupCandidateGroup = group
                        }
                    case .nestedNeedsPassword(let innerGroup, let innerStaging):
                        self.passwordInput = ""
                        self.passwordErrorMessage = "检测到内层加密包 \(innerGroup.baseTitle)，请输入内层密码"
                        self.passwordPromptStagingCleanup = innerStaging
                        self.passwordPromptGroup = innerGroup
                    }
                }
            } catch {
                let nsErr = error as NSError
                await MainActor.run {
                    self.isBusy = false
                    self.currentCancelToken = nil
                    if nsErr.code == 401 {
                        self.passwordErrorMessage = "密码不正确，请重新输入"
                        self.passwordPromptStagingCleanup = stagingToClean
                        self.passwordPromptGroup = group
                    } else {
                        if let st = stagingToClean { try? FileManager.default.removeItem(at: st) }
                        if nsErr.code == -999 {
                            self.showToast("已取消操作并清理临时目录")
                        } else {
                            self.presentError(error.localizedDescription)
                        }
                    }
                }
            }
        }
    }

    func removeArchiveFiles(_ group: ArchiveGroup) {
        for u in group.volumeURLs {
            let sc = u.startAccessingSecurityScopedResource()
            try? FileManager.default.removeItem(at: u)
            if sc { u.stopAccessingSecurityScopedResource() }
        }
        cleanupCandidateGroup = nil
        refreshAll()
        showToast("已清理原压缩包，释放 \(group.formattedSize)")
    }

    // MARK: - Space Slimmer & Shell Stripper

    func slimGameWebP(_ game: GameEntry) {
        guard game.sourceExists && !isBusy else { return }
        if isSuspendedGame(game) {
            presentError("《\(game.displayTitle)》正处于后台挂起运行中，请先切换到其他游戏或重启后再执行归档包图片重打包。")
            return
        }
        isBusy = true
        busyProgress = 0.02
        busyStatus = "正在并行重编码图片为高画质 WebP…"
        let gDir = game.gameDirURL

        Task.detached(priority: .userInitiated) {
            let (cnt, saved) = IOSSpaceSlimmer.slimGameDirectory(at: gDir, quality: 85.0) { pct, msg in
                Task { @MainActor in
                    self.busyProgress = pct
                    self.busyStatus = msg
                }
            }
            await MainActor.run {
                self.isBusy = false
                self.refreshAll()
                if cnt > 0 {
                    let sStr = ByteCountFormatter.string(fromByteCount: saved, countStyle: .file)
                    self.showToast("瘦身成功！转换 \(cnt) 张大图，节省 \(sStr)")
                } else {
                    self.showToast("该游戏图片已是最优体积")
                }
            }
        }
    }

    func stripShellManual(_ game: GameEntry) {
        guard game.sourceExists else { return }
        let freed = RenPyScanner.persistEngineHintAndStripShell(in: game.rootURL)
        refreshAll()
        showToast(freed > 0 ? "已剥离废壳释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))" : "目录已无冗余外壳")
    }

    // MARK: - Delete / Archive Choices

    func requestDelete(entries: [GameEntry]) {
        guard !entries.isEmpty else { return }
        deletePromptContext = DeletePromptContext(entries: entries)
    }

    func performDeleteListOnly(context: DeletePromptContext) {
        for e in context.entries {
            prefs.ignoredSourcePaths.insert(e.extractedRootURL.standardizedFileURL.path)
            recordsMap.removeValue(forKey: e.id)
        }
        savePreferences()
        saveRecords()
        deletePromptContext = nil
        refreshAll()
        showToast("已从列表移除记录（源文件夹保留）")
    }

    func performArchiveKeepSnapshot(context: DeletePromptContext) {
        for e in context.entries {
            if e.id == activeEngineGameID {
                activeEngineGameID = nil
                activeEngineGameTitle = ""
                isGameSuspendedOnShelf = false
            }
            cacheCoverIcon(id: e.id, iconURL: e.iconURL)
            try? FileManager.default.removeItem(at: e.extractedRootURL)
            if var r = recordsMap[e.id] {
                r.isArchived = true
                recordsMap[e.id] = r
            }
        }
        saveRecords()
        deletePromptContext = nil
        refreshAll()
        showToast("已归档释放 \(context.formattedTotalSourceSize)，封面与实时快照已保留")
    }

    func performDeleteWithSource(context: DeletePromptContext, alsoDeleteSaves: Bool) {
        for e in context.entries {
            if e.id == activeEngineGameID {
                activeEngineGameID = nil
                activeEngineGameTitle = ""
                isGameSuspendedOnShelf = false
            }
            try? FileManager.default.removeItem(at: e.extractedRootURL)
            if alsoDeleteSaves {
                try? FileManager.default.removeItem(at: AppPaths.savesDir.appendingPathComponent(e.id, isDirectory: true))
            }
            prefs.ignoredSourcePaths.remove(e.extractedRootURL.standardizedFileURL.path)
            recordsMap.removeValue(forKey: e.id)
        }
        savePreferences()
        saveRecords()
        deletePromptContext = nil
        refreshAll()
        showToast("已彻底删除游戏源文件夹与记录")
    }

    // MARK: - Remote LAN Streaming & Single-Process Engine Launch

    func fetchRemoteCatalog(serverURL: String? = nil) {
        let raw = (serverURL ?? prefs.remoteServerURL).trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !raw.isEmpty else { return }
        let normalized = raw.hasPrefix("http") ? raw : "http://\(raw)"
        prefs.remoteServerURL = normalized
        savePreferences()

        guard let url = URL(string: "\(normalized)/api/remote/games") else { return }
        isLoadingRemote = true
        BonjourHostBrowser.directSession.dataTask(with: url) { [weak self] data, _, err in
            Task { @MainActor in
                guard let self = self else { return }
                self.isLoadingRemote = false
                if let err = err {
                    self.presentError("无法连接局域网主机（\(normalized)）：\(err.localizedDescription)\n\n若手机开启了全局 TUN 类代理工具（如 Hiddify / Clash），请开启「绕过局域网」或暂时关闭代理后再连。")
                    return
                }
                if let data = data, let list = try? JSONDecoder().decode([RemoteGameItem].self, from: data) {
                    self.remoteGames = list
                    self.showToast("已发现 \(list.count) 款局域网游戏（支持流式直玩与一键快传）")
                }
            }
        }.resume()
    }

    func hasLocalCopy(of item: RemoteGameItem) -> Bool {
        return games.contains(where: { $0.id == item.id || $0.displayTitle == item.title })
    }

    func syncRemoteSavesOnly(_ item: RemoteGameItem) {
        let serverURL = prefs.remoteServerURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !serverURL.isEmpty, !isBusy else { return }
        let encID = item.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? item.id
        let localMatchID = games.first(where: { $0.id == item.id || $0.displayTitle == item.title })?.id ?? item.id
        let saveDir = AppPaths.savesDir.appendingPathComponent(localMatchID, isDirectory: true)
        try? FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)

        Task {
            do {
                let count = try await Self.pullRemoteSaves(serverURL: serverURL, encGameID: encID, destSaveDir: saveDir, session: BonjourHostBrowser.directSession)
                self.refreshAll()
                self.showToast(count > 0 ? "已同步 \(count) 个最新进度/快照文件" : "本机已是最新存档进度")
            } catch {
                self.presentError("同步存档失败：\(error.localizedDescription)")
            }
        }
    }

    func fastTransferRemoteGame(_ item: RemoteGameItem) {
        let serverURL = prefs.remoteServerURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !serverURL.isEmpty, !isBusy else { return }

        let targetLib = currentGamesLibraryDir
        if let avail = (try? targetLib.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage),
           avail > 0, Int64(avail) < item.gameBytes + 150 * 1024 * 1024 {
            let needStr = ByteCountFormatter.string(fromByteCount: item.gameBytes, countStyle: .file)
            let freeStr = ByteCountFormatter.string(fromByteCount: Int64(avail), countStyle: .file)
            presentError("设备可用空间不足：快传《\(item.title)》需约 \(needStr)，当前仅剩 \(freeStr)。可先清理空间或直接使用「流式直玩」。")
            return
        }

        let token = ArchiveEngine.CancellationToken()
        self.currentCancelToken = token
        self.isBusy = true
        self.busyProgress = 0.01
        self.busyStatus = "正在请求《\(item.title)》文件清单…"
        UIApplication.shared.isIdleTimerDisabled = true

        let safeFolder = item.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let stagingRoot = targetLib.appendingPathComponent(".fastxfer_\(UUID().uuidString.prefix(8))_\(safeFolder)", isDirectory: true)
        let finalRoot = targetLib.appendingPathComponent(safeFolder, isDirectory: true)
        let saveDir = AppPaths.savesDir.appendingPathComponent(item.id, isDirectory: true)

        Task.detached(priority: .userInitiated) { [weak self] in
            let cfg = URLSessionConfiguration.ephemeral
            cfg.connectionProxyDictionary = [:]
            cfg.timeoutIntervalForRequest = 60
            cfg.timeoutIntervalForResource = 7200
            let xferSession = URLSession(configuration: cfg)
            defer {
                xferSession.finishTasksAndInvalidate()
                Task { @MainActor in
                    if self?.wifiServer.isRunning != true {
                        UIApplication.shared.isIdleTimerDisabled = false
                    }
                }
            }

            let fm = FileManager.default
            do {
                let encID = item.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? item.id
                guard let manifestURL = URL(string: "\(serverURL)/api/remote/manifest?id=\(encID)") else {
                    throw NSError(domain: "FastTransfer", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的主机地址"])
                }
                let (mData, _) = try await xferSession.data(from: manifestURL)
                guard let mObj = try JSONSerialization.jsonObject(with: mData) as? [String: Any],
                      let rawFiles = mObj["files"] as? [[String: Any]] else {
                    throw NSError(domain: "FastTransfer", code: -2, userInfo: [NSLocalizedDescriptionKey: "解析远端清单失败"])
                }

                struct FileSpec: Sendable {
                    let relPath: String
                    let size: Int64
                }
                var specs: [FileSpec] = []
                var totalBytes: Int64 = 0
                for entry in rawFiles {
                    guard let p = entry["path"] as? String else { continue }
                    let low = p.lowercased()
                    if low.hasPrefix("cache/") && low.hasSuffix(".rpyb") { continue }
                    let sz = (entry["size"] as? NSNumber)?.int64Value ?? 0
                    specs.append(FileSpec(relPath: p, size: sz))
                    totalBytes += sz
                }
                let expectedTotal = max(1, totalBytes)

                let stagingGameDir = stagingRoot.appendingPathComponent("game", isDirectory: true)
                let stagingSDKFontsDir = stagingRoot.appendingPathComponent("sdk-fonts", isDirectory: true)
                try fm.createDirectory(at: stagingGameDir, withIntermediateDirectories: true)

                actor ByteCounter {
                    var doneBytes: Int64 = 0
                    var lastReportTime: TimeInterval = 0
                    func add(_ n: Int64) -> (Int64, Bool) {
                        doneBytes += n
                        let now = Date().timeIntervalSince1970
                        if now - lastReportTime >= 0.12 {
                            lastReportTime = now
                            return (doneBytes, true)
                        }
                        return (doneBytes, false)
                    }
                }
                let counter = ByteCounter()

                try await withThrowingTaskGroup(of: Void.self) { group in
                    let maxConcurrent = 4
                    var idx = 0

                    func enqueueNext() {
                        guard idx < specs.count else { return }
                        let spec = specs[idx]
                        idx += 1
                        group.addTask {
                            if token.isCancelled { throw CancellationError() }
                            var allowed = CharacterSet.urlQueryAllowed
                            allowed.remove(charactersIn: "&+=?")
                            let encPath = spec.relPath.addingPercentEncoding(withAllowedCharacters: allowed) ?? spec.relPath
                            guard let fURL = URL(string: "\(serverURL)/api/remote/file?id=\(encID)&path=\(encPath)") else { return }

                            let (tmpFile, resp) = try await xferSession.download(from: fURL)
                            if token.isCancelled {
                                try? fm.removeItem(at: tmpFile)
                                throw CancellationError()
                            }
                            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                                try? fm.removeItem(at: tmpFile)
                                throw NSError(domain: "FastTransfer", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "拉取文件失败 (\(spec.relPath))"])
                            }

                            let dstFile: URL
                            if spec.relPath.hasPrefix("@sdk-fonts/") {
                                let sub = String(spec.relPath.dropFirst("@sdk-fonts/".count))
                                dstFile = stagingSDKFontsDir.appendingPathComponent(sub)
                            } else {
                                dstFile = stagingGameDir.appendingPathComponent(spec.relPath)
                            }
                            try fm.createDirectory(at: dstFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                            if fm.fileExists(atPath: dstFile.path) { try? fm.removeItem(at: dstFile) }
                            try fm.moveItem(at: tmpFile, to: dstFile)

                            let (curBytes, shouldReport) = await counter.add(spec.size)
                            if shouldReport {
                                let pct = min(0.98, Double(curBytes) / Double(expectedTotal))
                                let curStr = ByteCountFormatter.string(fromByteCount: curBytes, countStyle: .file)
                                let totStr = ByteCountFormatter.string(fromByteCount: expectedTotal, countStyle: .file)
                                await MainActor.run {
                                    self?.busyProgress = pct
                                    self?.busyStatus = "正在快传《\(item.title)》 (\(Int(pct * 100))% · \(curStr) / \(totStr))"
                                }
                            }
                        }
                    }

                    for _ in 0..<min(maxConcurrent, specs.count) {
                        enqueueNext()
                    }
                    while try await group.next() != nil {
                        if token.isCancelled {
                            group.cancelAll()
                            throw CancellationError()
                        }
                        enqueueNext()
                    }
                }

                // Persist engine version hint
                let hint = PersistedEngineHint(engine: item.engineVersion, reason: "局域网快传 (\(item.engineVersion.rawValue))")
                if let hData = try? JSONEncoder().encode(hint) {
                    try? hData.write(to: stagingRoot.appendingPathComponent(AppPaths.engineHintFilename), options: .atomic)
                }

                // Sync cover icon + remote snapshots/saves
                try? fm.createDirectory(at: saveDir, withIntermediateDirectories: true)
                if let iconURL = URL(string: "\(serverURL)/api/remote/icon?id=\(encID)"),
                   let (iconData, iconResp) = try? await xferSession.data(from: iconURL),
                   (iconResp as? HTTPURLResponse)?.statusCode == 200, !iconData.isEmpty {
                    try? iconData.write(to: saveDir.appendingPathComponent(AppPaths.cachedCoverFilename), options: .atomic)
                }
                _ = try? await Self.pullRemoteSaves(serverURL: serverURL, encGameID: encID, destSaveDir: saveDir, session: xferSession)

                if fm.fileExists(atPath: finalRoot.path) {
                    try fm.removeItem(at: finalRoot)
                }
                try fm.moveItem(at: stagingRoot, to: finalRoot)

                await MainActor.run {
                    guard let self = self else { return }
                    let rec = ManagedGameRecord(
                        id: item.id,
                        title: item.title,
                        customTitle: self.recordsMap[item.id]?.customTitle,
                        extractedRootPath: finalRoot.standardizedFileURL.path,
                        gameRootPath: finalRoot.standardizedFileURL.path,
                        sourceLabel: "局域网快传",
                        detectedEngine: item.engineVersion,
                        detectionReason: "局域网快传 (\(item.engineVersion.rawValue))",
                        engineOverride: self.recordsMap[item.id]?.engineOverride ?? .auto,
                        extractedAt: Date(),
                        lastPlayedAt: Date(),
                        launchCount: self.recordsMap[item.id]?.launchCount ?? 0,
                        isArchived: false
                    )
                    self.recordsMap[item.id] = rec
                    self.saveRecords()
                    self.isBusy = false
                    self.refreshAll()
                    self.showToast("⚡《\(item.title)》快传完成！已加入本地书架并同步最新进度")
                }
            } catch is CancellationError {
                try? fm.removeItem(at: stagingRoot)
                await MainActor.run {
                    self?.isBusy = false
                    self?.showToast("已取消局域网快传并清理临时文件")
                }
            } catch {
                try? fm.removeItem(at: stagingRoot)
                await MainActor.run {
                    self?.isBusy = false
                    if token.isCancelled {
                        self?.showToast("已取消局域网快传并清理临时文件")
                    } else {
                        self?.presentError("局域网快传中断：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    nonisolated private static func pullRemoteSaves(serverURL: String, encGameID: String, destSaveDir: URL, session: URLSession) async throws -> Int {
        guard let listURL = URL(string: "\(serverURL)/api/remote/saves-list?id=\(encGameID)") else { return 0 }
        let (sData, _) = try await session.data(from: listURL)
        guard let sObj = try JSONSerialization.jsonObject(with: sData) as? [String: Any],
              let files = sObj["files"] as? [[String: Any]] else { return 0 }
        let fm = FileManager.default
        var pulled = 0
        for f in files {
            guard let sname = f["name"] as? String else { continue }
            let remoteMtime = (f["mtime"] as? NSNumber)?.doubleValue ?? 0
            let localFile = destSaveDir.appendingPathComponent((sname as NSString).lastPathComponent)
            let localMtime = ((try? localFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970) ?? 0
            if remoteMtime > localMtime + 1.0 || !fm.fileExists(atPath: localFile.path) {
                let encName = sname.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sname
                if let dlURL = URL(string: "\(serverURL)/api/remote/save-file?id=\(encGameID)&name=\(encName)") {
                    let (bytes, resp) = try await session.data(from: dlURL)
                    if (resp as? HTTPURLResponse)?.statusCode == 200 {
                        if sname.hasPrefix(AppPaths.snapshotSlotPrefix) && sname.hasSuffix(".save") {
                            for old in AppPaths.snapshotFileURLs(in: destSaveDir) { try? fm.removeItem(at: old) }
                        }
                        try bytes.write(to: localFile, options: .atomic)
                        pulled += 1
                    }
                }
            }
        }
        return pulled
    }

    func isSuspendedGame(_ game: GameEntry) -> Bool {
        return isGameSuspendedOnShelf && activeEngineGameID == game.id
    }

    func resumeSuspendedImmediately() {
        guard isGameSuspendedOnShelf, activeEngineGameID != nil else { return }
        FBConfigureIOSAudioSession(prefs.respectSilentSwitch)

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let ctrlFile = AppPaths.runDir.appendingPathComponent("ctrl_ios.txt")
        writeActiveLaunchSpec(
            gameBase: "",
            gameDir: "",
            saveDir: "",
            ctrlToken: token,
            resumeSnapshot: true,
            remoteServer: nil,
            remoteID: nil,
            remoteCacheDir: nil
        )
        let bridge = IOSGameControlBridge(isMuted: prefs.startGameMuted, ctrlFileURL: ctrlFile, ctrlToken: token)
        IOSFloatingOverlayManager.shared.installOverlays(
            bridge: bridge,
            showBall: prefs.showFloatingBall,
            enablePrivacyBlur: prefs.privacyBlurOnInactive
        )
        isInEngineMode = true
        isGameSuspendedOnShelf = false
        FBWakeSuspendedIOSGame(1)
    }

    func launchLocalGame(_ game: GameEntry, resumeSnapshot: Bool = true) {
        guard game.sourceExists else {
            presentError("该游戏已归档释放空间，请重新导包或前往「局域网直玩」连接电脑直接续玩。")
            return
        }

        // Fast path: 0-second instant return if tapping the currently suspended game!
        if isGameSuspendedOnShelf && activeEngineGameID == game.id && loadedEngineVersion == game.effectiveEngine && resumeSnapshot {
            resumeSuspendedImmediately()
            return
        }

        if let loaded = loadedEngineVersion, loaded != game.effectiveEngine {
            crossEnginePrompt = CrossEngineSwitchContext(
                targetGameID: game.id,
                targetDisplayTitle: game.displayTitle,
                targetEngine: game.effectiveEngine,
                currentTitle: activeEngineGameTitle.isEmpty ? "上一款游戏" : activeEngineGameTitle,
                currentEngine: loaded,
                isRemote: false,
                resumeSnapshot: resumeSnapshot
            )
            return
        }

        if var rec = recordsMap[game.id] {
            rec.lastPlayedAt = Date()
            rec.launchCount += 1
            recordsMap[game.id] = rec
            saveRecords()
        }

        let saveDir = AppPaths.savesDir.appendingPathComponent(game.id, isDirectory: true)
        try? FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)

        startEmbeddedEngine(
            gameID: game.id,
            displayTitle: game.displayTitle,
            engineVer: game.effectiveEngine,
            gameBase: game.rootURL,
            gameDir: game.gameDirURL,
            saveDir: saveDir,
            resumeSnapshot: resumeSnapshot,
            remoteServer: nil,
            remoteID: nil,
            remoteCacheDir: nil
        )
    }

    func launchRemoteGame(_ item: RemoteGameItem) {
        let serverURL = prefs.remoteServerURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !serverURL.isEmpty else { return }

        if isGameSuspendedOnShelf && activeEngineGameID == item.id && loadedEngineVersion == item.engineVersion {
            resumeSuspendedImmediately()
            return
        }

        if let loaded = loadedEngineVersion, loaded != item.engineVersion {
            crossEnginePrompt = CrossEngineSwitchContext(
                targetGameID: item.id,
                targetDisplayTitle: item.title,
                targetEngine: item.engineVersion,
                currentTitle: activeEngineGameTitle.isEmpty ? "上一款游戏" : activeEngineGameTitle,
                currentEngine: loaded,
                isRemote: true,
                resumeSnapshot: true
            )
            return
        }

        let stubBase = AppPaths.remoteStubsDir.appendingPathComponent(item.id, isDirectory: true)
        let stubGameDir = stubBase.appendingPathComponent("game", isDirectory: true)
        let saveDir = AppPaths.savesDir.appendingPathComponent(item.id, isDirectory: true)
        let cacheDir = stubBase.appendingPathComponent("stream_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: stubGameDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        startEmbeddedEngine(
            gameID: item.id,
            displayTitle: item.title,
            engineVer: item.engineVersion,
            gameBase: stubBase,
            gameDir: stubGameDir,
            saveDir: saveDir,
            resumeSnapshot: true,
            remoteServer: serverURL,
            remoteID: item.id,
            remoteCacheDir: cacheDir
        )
    }

    func confirmCrossEngineSwitch(_ ctx: CrossEngineSwitchContext) {
        crossEnginePrompt = nil
        let pendingURL = AppPaths.runDir.appendingPathComponent("pending_cross_engine_launch.json")
        let payload: [String: Any] = [
            "gameID": ctx.targetGameID,
            "isRemote": ctx.isRemote,
            "resumeSnapshot": ctx.resumeSnapshot,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
            try? data.write(to: pendingURL, options: .atomic)
        }
        FBWakeSuspendedIOSGame(3)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            exit(0)
        }
    }

    private func checkPendingCrossEngineAutoLaunch() {
        let pendingURL = AppPaths.runDir.appendingPathComponent("pending_cross_engine_launch.json")
        guard let data = try? Data(contentsOf: pendingURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let targetID = obj["gameID"] as? String,
              let ts = obj["timestamp"] as? Double else {
            return
        }
        try? FileManager.default.removeItem(at: pendingURL)
        guard Date().timeIntervalSince1970 - ts < 120 else { return }
        let resumeSnap = (obj["resumeSnapshot"] as? Bool) ?? true
        let isRemote = (obj["isRemote"] as? Bool) ?? false
        if !isRemote, let targetGame = games.first(where: { $0.id == targetID }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.launchLocalGame(targetGame, resumeSnapshot: resumeSnap)
            }
        }
    }

    private func writeActiveLaunchSpec(
        gameBase: String,
        gameDir: String,
        saveDir: String,
        ctrlToken: String,
        resumeSnapshot: Bool,
        remoteServer: String?,
        remoteID: String?,
        remoteCacheDir: String?
    ) {
        let specFile = AppPaths.runDir.appendingPathComponent("active_launch_spec.json")
        let dict: [String: Any] = [
            "gameBase": gameBase,
            "gameDir": gameDir,
            "saveDir": saveDir,
            "ctrlToken": ctrlToken,
            "initialMute": prefs.startGameMuted,
            "resumeSnapshot": resumeSnapshot,
            "remoteURL": remoteServer ?? "",
            "remoteGameID": remoteID ?? "",
            "remoteCacheDir": remoteCacheDir ?? "",
            "remoteCacheMB": prefs.remoteCacheLimitMB
        ]
        if let d = try? JSONSerialization.data(withJSONObject: dict, options: []) {
            try? d.write(to: specFile, options: .atomic)
        }
    }

    private func startEmbeddedEngine(
        gameID: String,
        displayTitle: String,
        engineVer: EngineVersion,
        gameBase: URL,
        gameDir: URL,
        saveDir: URL,
        resumeSnapshot: Bool,
        remoteServer: String?,
        remoteID: String?,
        remoteCacheDir: URL?
    ) {
        guard !isInEngineMode else { return }
        isInEngineMode = true
        isGameSuspendedOnShelf = false
        activeEngineGameID = gameID
        activeEngineGameTitle = displayTitle

        FBConfigureIOSAudioSession(prefs.respectSilentSwitch)

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let ctrlFile = AppPaths.runDir.appendingPathComponent("ctrl_ios.txt")
        let specFile = AppPaths.runDir.appendingPathComponent("active_launch_spec.json")

        writeActiveLaunchSpec(
            gameBase: gameBase.path,
            gameDir: gameDir.path,
            saveDir: saveDir.path,
            ctrlToken: token,
            resumeSnapshot: resumeSnapshot,
            remoteServer: remoteServer,
            remoteID: remoteID,
            remoteCacheDir: remoteCacheDir?.path
        )

        let bridge = IOSGameControlBridge(isMuted: prefs.startGameMuted, ctrlFileURL: ctrlFile, ctrlToken: token)
        IOSFloatingOverlayManager.shared.installOverlays(
            bridge: bridge,
            showBall: prefs.showFloatingBall,
            enablePrivacyBlur: prefs.privacyBlurOnInactive
        )

        // If the same major engine is already loaded in memory, hot-switch via utter_restart (action == 2)!
        if loadedEngineVersion == engineVer {
            FBWakeSuspendedIOSGame(2)
            return
        }

        loadedEngineVersion = engineVer
        try? FileManager.default.removeItem(at: ctrlFile)

        let engineResRoot = AppPaths.engineRoot(for: engineVer)
        setenv("FILEBOX_IOS_EMBEDDED", "1", 1)
        setenv("FILEBOX_LAUNCH_SPEC_FILE", specFile.path, 1)
        setenv("FILEBOX_ENGINE_ROOT", engineResRoot.path, 1)
        setenv("FILEBOX_GAME_BASE", gameBase.path, 1)
        setenv("FILEBOX_GAME_DIR", gameDir.path, 1)
        setenv("FILEBOX_SAVE_DIR", saveDir.path, 1)
        setenv("FILEBOX_CTRL_FILE", ctrlFile.path, 1)
        setenv("FILEBOX_CTRL_TOKEN", token, 1)
        setenv("FILEBOX_INITIAL_MUTE", prefs.startGameMuted ? "1" : "0", 1)
        setenv("FILEBOX_RESUME_SNAPSHOT", resumeSnapshot ? "1" : "0", 1)
        setenv("SDL_TOUCH_MOUSE_EVENTS", "1", 1)

        if let rSrv = remoteServer, let rID = remoteID, let rCache = remoteCacheDir {
            setenv("FILEBOX_REMOTE_URL", rSrv, 1)
            setenv("FILEBOX_REMOTE_GAME_ID", rID, 1)
            setenv("FILEBOX_REMOTE_CACHE_DIR", rCache.path, 1)
            setenv("FILEBOX_REMOTE_CACHE_MB", "\(prefs.remoteCacheLimitMB)", 1)
        } else {
            unsetenv("FILEBOX_REMOTE_URL")
            unsetenv("FILEBOX_REMOTE_GAME_ID")
        }

        // IMPORTANT: Launch from a CFRunLoopTimer (NOT DispatchQueue.main!) so libdispatch's main queue
        // is NEVER blocked on the stack while SDL_PumpEvents spins CFRunLoopRunInMode!
        let major = engineVer.majorInt
        let resPath = engineResRoot.path
        let bootPath = AppPaths.bootstrapPy.path
        let basePath = gameBase.path
        let timer = Timer(timeInterval: 0.15, repeats: false) { _ in
            _ = FBLaunchIsolatedRenPyEngine(major, resPath, bootPath, basePath)
            exit(0)
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: - Utilities

    func setEngineOverride(for game: GameEntry, mode: EngineOverride) {
        guard var r = recordsMap[game.id] else { return }
        r.engineOverride = mode
        recordsMap[game.id] = r
        saveRecords()
        refreshAll()
    }

    func clearSnapshot(for game: GameEntry) {
        let saveDir = AppPaths.savesDir.appendingPathComponent(game.id, isDirectory: true)
        for u in AppPaths.snapshotFileURLs(in: saveDir) { try? FileManager.default.removeItem(at: u) }
        refreshAll()
        showToast("已清除实时快照")
    }

    func confirmRename() {
        guard let target = renameTargetGame, var r = recordsMap[target.id] else { return }
        let t = renameInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        r.customTitle = t.isEmpty ? nil : t
        recordsMap[target.id] = r
        saveRecords()
        renameTargetGame = nil
        refreshAll()
    }

    func shareSaveZip(gameID: String) {
        let saveDir = AppPaths.savesDir.appendingPathComponent(gameID, isDirectory: true)
        guard FileManager.default.fileExists(atPath: saveDir.path) else {
            presentError("暂无可导出的存档")
            return
        }
        let zipOut = AppPaths.runDir.appendingPathComponent("\(gameID)_存档备份.zip")
        try? FileManager.default.removeItem(at: zipOut)
        _ = FBRun7zzInProcess(["a", "-tzip", "-y", zipOut.path, saveDir.path], nil)
        if FileManager.default.fileExists(atPath: zipOut.path) {
            self.shareFileURL = zipOut
        }
    }

    func requestBiometricUnlock() {
        let ctx = LAContext()
        var err: NSError?
        if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "解锁 FileBox") { ok, _ in
                DispatchQueue.main.async {
                    if ok {
                        self.isLocked = false
                        self.checkPendingCrossEngineAutoLaunch()
                    }
                }
            }
        }
    }

    func showToast(_ msg: String) {
        withAnimation { bannerMessage = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            if self?.bannerMessage == msg { withAnimation { self?.bannerMessage = nil } }
        }
    }

    func presentError(_ msg: String) {
        alertBody = msg
        showAlert = true
    }
}
