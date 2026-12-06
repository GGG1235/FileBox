import Foundation
import SwiftUI
import AppKit
import LocalAuthentication

struct DeletePromptContext: Identifiable {
    let id = UUID()
    let entries: [GameEntry]

    var totalSourceBytes: Int64 {
        var seen = Set<String>()
        var sum: Int64 = 0
        for e in entries where e.sourceExists {
            let p = e.extractedRootURL.standardizedFileURL.path
            if seen.insert(p).inserted {
                sum += e.gameBytes
            }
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

@MainActor
final class FileBoxViewModel: ObservableObject {
    @Published var games: [GameEntry] = []
    @Published var archivedGames: [GameEntry] = []
    @Published var allManagedEntries: [GameEntry] = []
    @Published var pendingArchives: [ArchiveGroup] = []
    @Published var orphanSaves: [OrphanSaveEntry] = []
    @Published var prefs: AppPreferences = AppPreferences()

    // Remote LAN Streaming Client State
    @Published var remoteGames: [RemoteGameItem] = []
    @Published var isLoadingRemote = false
    let bonjourBrowser = BonjourHostBrowser()

    // Background Task / Extraction / Slimming Progress State
    @Published var isExtracting = false
    @Published var extractionProgress: Double = 0
    @Published var extractionStatus = ""
    private var currentCancelToken: ArchiveEngine.CancellationToken?

    // Password sheet state
    @Published var passwordPromptGroup: ArchiveGroup?
    @Published var passwordPromptStagingCleanup: URL?
    @Published var passwordInput = ""
    @Published var passwordErrorMessage: String?

    // Post-extraction archive cleanup prompt
    @Published var cleanupCandidateGroup: ArchiveGroup?

    // Unified Delete / Archive Choice Modal
    @Published var deletePromptContext: DeletePromptContext?

    // Rename dialog
    @Published var renameTargetGame: GameEntry?
    @Published var renameInputText = ""

    // Banners & alerts
    @Published var bannerMessage: String?
    @Published var alertTitle = ""
    @Published var showAlert = false
    @Published var alertBody = ""

    // Active game & floating ball
    @Published var activeSession: ActiveGameSession?
    private let floatingBall = FloatingBallWindowController()
    private var pendingLaunchAfterSuspend: (() -> Void)?

    // Privacy & Lock
    @Published var isLocked = false
    @Published var isAppInactive = false

    // Sheets
    @Published var showWiFiSheet = false
    @Published var showSettingsSheet = false
    let wifiServer = WiFiTransferServer()

    private var recordsMap: [String: ManagedGameRecord] = [:]

    var currentGamesLibraryDir: URL {
        AppPaths.activeGamesLibraryDir(customPath: prefs.customGamesLibraryPath)
    }

    init() {
        AppPaths.ensureDirectories()
        loadPreferences()
        loadRecords()
        if prefs.appLockEnabled {
            isLocked = true
        }
        wifiServer.gamesProvider = { [weak self] in
            self?.games ?? []
        }
        wifiServer.onUploadCompleted = { [weak self] in
            Task { @MainActor in
                self?.refreshAll()
                self?.showToast("已收到局域网上传的文件")
            }
        }
        wifiServer.onRemoteSnapshotUpdated = { [weak self] in
            Task { @MainActor in
                self?.refreshAll()
                self?.showToast("已同步来自局域网设备的最新游戏快照")
            }
        }
        refreshAll()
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

    // MARK: - Custom External Games Library Directory

    func chooseCustomGamesLibraryFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择游戏解压存储库目录（可选外接移动硬盘 / NAS 挂载目录）"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "设为游戏库"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        prefs.customGamesLibraryPath = url.standardizedFileURL.path
        savePreferences()
        refreshAll()
        showToast("已将默认游戏库切换至：\(url.path)")
    }

    func resetToDefaultGamesLibraryFolder() {
        prefs.customGamesLibraryPath = nil
        savePreferences()
        refreshAll()
        showToast("已恢复默认 Data/Games 游戏库目录")
    }

    // MARK: - Registering Extracted & Imported Games

    private func cacheCoverIconIfAvailable(id: String, iconURL: URL?) {
        guard let srcIcon = iconURL, FileManager.default.fileExists(atPath: srcIcon.path) else { return }
        let saveFolder = AppPaths.savesDir.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        let cachedCover = saveFolder.appendingPathComponent(AppPaths.cachedCoverFilename)
        if let img = NSImage(contentsOf: srcIcon),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: cachedCover, options: .atomic)
        }
    }

    private func makeStableRecordID(extractedRoot: URL, gameRoot: URL, parsedTitle: String) -> String {
        // Reconnect automatically if an archived game shares the exact same folder name or title!
        let baseName = extractedRoot.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        if let archivedMatch = recordsMap.values.first(where: { $0.isArchived && ($0.id == baseName || $0.title == parsedTitle) }) {
            return archivedMatch.id
        }
        let subName = gameRoot.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let combined = (baseName == subName) ? baseName : "\(baseName)_\(subName)"
        if let existing = recordsMap[combined],
           existing.gameRootPath != gameRoot.standardizedFileURL.path && !existing.isArchived {
            let hashSuffix = String(abs(gameRoot.standardizedFileURL.path.hashValue) % 10000)
            return "\(combined)_\(hashSuffix)"
        }
        return combined
    }

    private func registerOrUpdateRecord(extractedRoot: URL, gameRoot: URL, sourceLabel: String) {
        let extStd = extractedRoot.standardizedFileURL.path
        let gameStd = gameRoot.standardizedFileURL.path

        if prefs.ignoredSourcePaths.remove(extStd) != nil {
            savePreferences()
        }

        let (ver, reason) = RenPyScanner.detectEngine(for: gameRoot)
        let (title, iconURL) = RenPyScanner.parseTitleAndIcon(for: gameRoot)

        if let match = recordsMap.first(where: { $0.value.gameRootPath == gameStd }) {
            let existingID = match.key
            var existingRec = match.value
            existingRec.title = title
            existingRec.detectedEngine = ver
            existingRec.detectionReason = reason
            existingRec.isArchived = false
            recordsMap[existingID] = existingRec
            cacheCoverIconIfAvailable(id: existingID, iconURL: iconURL)
            saveRecords()
            return
        }

        let id = makeStableRecordID(extractedRoot: extractedRoot, gameRoot: gameRoot, parsedTitle: title)
        let prev = recordsMap[id]

        let rec = ManagedGameRecord(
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
        recordsMap[id] = rec
        cacheCoverIconIfAvailable(id: id, iconURL: iconURL)
        saveRecords()
    }

    // MARK: - Refreshing Bookshelf, Archived Shelf, Management List, Imports & Saves

    func refreshAll() {
        AppPaths.ensureDirectories()
        let fm = FileManager.default

        // 1. Scan both default Data/Games AND custom external library folder
        var scanDirs = [AppPaths.defaultGamesDir]
        let activeLib = currentGamesLibraryDir
        if activeLib.standardizedFileURL.path != AppPaths.defaultGamesDir.standardizedFileURL.path {
            scanDirs.append(activeLib)
        }

        var didAutoDiscover = false
        for libDir in scanDirs {
            if let items = try? fm.contentsOfDirectory(at: libDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for folder in items {
                    guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                    let folderStd = folder.standardizedFileURL.path
                    if prefs.ignoredSourcePaths.contains(folderStd) { continue }

                    let alreadyTracked = recordsMap.values.contains { $0.extractedRootPath == folderStd && !$0.isArchived }
                    if !alreadyTracked {
                        let roots = RenPyScanner.findGameRoots(inside: folder)
                        for r in roots {
                            registerOrUpdateRecord(extractedRoot: folder, gameRoot: r, sourceLabel: "本地库自动扫描")
                            didAutoDiscover = true
                        }
                    }
                }
            }
        }
        if didAutoDiscover { saveRecords() }

        // 2. Build GameEntry list
        var allEntries: [GameEntry] = []

        for (_, rec) in recordsMap {
            let extURL = URL(fileURLWithPath: rec.extractedRootPath, isDirectory: true)
            let gRootURL = URL(fileURLWithPath: rec.gameRootPath, isDirectory: true)
            let gDirURL = gRootURL.appendingPathComponent("game", isDirectory: true)

            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: gDirURL.path, isDirectory: &isDir) && isDir.boolValue

            var title = rec.title
            var iconURL: URL? = nil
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
                    cacheCoverIconIfAvailable(id: rec.id, iconURL: iconURL)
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

        allEntries.sort {
            let d1 = $0.lastPlayedAt ?? $0.extractedAt
            let d2 = $1.lastPlayedAt ?? $1.extractedAt
            return d1 > d2
        }

        self.allManagedEntries = allEntries
        self.games = allEntries.filter { $0.sourceExists }
        self.archivedGames = allEntries.filter { !$0.sourceExists && $0.isArchived }

        // 3. Scan Imports/
        if let importItems = try? fm.contentsOfDirectory(at: AppPaths.importsDir, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey], options: [.skipsHiddenFiles]) {
            var remainingURLs: [URL] = []
            var adoptedAny = false
            for item in importItems {
                if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    let roots = RenPyScanner.findGameRoots(inside: item)
                    if !roots.isEmpty {
                        let dst = uniqueGameDestination(baseName: item.lastPathComponent)
                        if (try? fm.moveItem(at: item, to: dst)) != nil {
                            let newRoots = RenPyScanner.findGameRoots(inside: dst)
                            for nr in newRoots {
                                if prefs.stripRedundantShellOnExtract {
                                    _ = RenPyScanner.persistEngineHintAndStripShell(in: nr)
                                }
                                registerOrUpdateRecord(extractedRoot: dst, gameRoot: nr, sourceLabel: "Imports 目录移入")
                            }
                            adoptedAny = true
                            continue
                        }
                    }
                }
                remainingURLs.append(item)
            }
            self.pendingArchives = ArchiveEngine.shared.scanArchiveGroups(in: remainingURLs, isExternal: false)
            if adoptedAny {
                DispatchQueue.main.async { self.refreshAll() }
                return
            }
        } else {
            self.pendingArchives = []
        }

        // 4. Scan Orphan Saves (neither active nor in archivedGames)
        let knownIDs = Set(allEntries.map { $0.id })
        var orphans: [OrphanSaveEntry] = []
        if let saveFolders = try? fm.contentsOfDirectory(at: AppPaths.savesDir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) {
            for sf in saveFolders {
                guard (try? sf.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let sid = sf.lastPathComponent
                if !knownIDs.contains(sid) {
                    let sz = AppPaths.directorySize(at: sf)
                    if sz > 0 {
                        let mod = (try? sf.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                        orphans.append(OrphanSaveEntry(id: sid, saveURL: sf, sizeBytes: sz, modifiedAt: mod))
                    }
                }
            }
        }
        self.orphanSaves = orphans.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func restoreIgnoredLocalFolders() {
        prefs.ignoredSourcePaths.removeAll()
        savePreferences()
        refreshAll()
        showToast("已恢复扫描全部本地游戏目录")
    }

    private func uniqueGameDestination(baseName: String) -> URL {
        let libDir = currentGamesLibraryDir
        let clean = baseName.replacingOccurrences(of: "/", with: "_")
        var dst = libDir.appendingPathComponent(clean, isDirectory: true)
        var idx = 2
        while FileManager.default.fileExists(atPath: dst.path) {
            dst = libDir.appendingPathComponent("\(clean)_\(idx)", isDirectory: true)
            idx += 1
        }
        return dst
    }

    // MARK: - Space Optimization Tools (Shell Strip & Visual-Lossless WebP Slimming)

    func stripRedundantShellManual(_ game: GameEntry) {
        guard game.sourceExists else { return }
        let freed = RenPyScanner.persistEngineHintAndStripShell(in: game.rootURL)
        refreshAll()
        if freed > 0 {
            let fStr = ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)
            showToast("已剥离冗余外壳文件，无损释放 \(fStr)")
        } else {
            showToast("该游戏目录已是纯净状态，无需剥壳")
        }
    }

    func slimGameImagesToWebP(_ game: GameEntry) {
        guard game.sourceExists else { return }
        guard !isExtracting else {
            presentError("当前已有后台任务正在执行，请稍候。")
            return
        }

        isExtracting = true
        extractionProgress = 0.02
        extractionStatus = "正在启动视觉无损 WebP 瘦身：\(game.displayTitle)…"

        let token = ArchiveEngine.CancellationToken()
        self.currentCancelToken = token

        let pyBin = AppPaths.engineConsolePythonBin(for: .renpy8)
        let engRoot = AppPaths.engineRoot(for: .renpy8)
        let slimmer = AppPaths.slimmerPy
        let gameDir = game.gameDirURL

        Task.detached(priority: .userInitiated) {
            let proc = Process()
            token.activeProcess = proc
            proc.executableURL = pyBin
            proc.arguments = [slimmer.path, gameDir.path, "85"]

            var env = ProcessInfo.processInfo.environment
            env["FILEBOX_ENGINE_ROOT"] = engRoot.path
            env["SDL_VIDEODRIVER"] = "dummy"
            env["SDL_AUDIODRIVER"] = "dummy"
            proc.environment = env

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe

            var savedBytes: Int64 = 0
            var convertedCount: Int = 0
            let lock = NSLock()

            pipe.fileHandleForReading.readabilityHandler = { fh in
                let data = fh.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                for line in text.components(separatedBy: .newlines) {
                    if line.hasPrefix("PROGRESS:") {
                        let parts = line.split(separator: ":", maxSplits: 2)
                        if parts.count == 3, let pct = Double(parts[1]) {
                            let msg = String(parts[2])
                            Task { @MainActor in
                                self.extractionProgress = min(max(pct / 100.0, 0.01), 0.99)
                                self.extractionStatus = msg
                            }
                        }
                    } else if line.hasPrefix("RESULT:") {
                        let jsonStr = String(line.dropFirst("RESULT:".count))
                        if let jData = jsonStr.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any] {
                            lock.lock()
                            savedBytes = (obj["savedBytes"] as? NSNumber)?.int64Value ?? 0
                            convertedCount = (obj["converted"] as? NSNumber)?.intValue ?? 0
                            lock.unlock()
                        }
                    }
                }
            }

            do {
                try proc.run()
                proc.waitUntilExit()
                pipe.fileHandleForReading.readabilityHandler = nil
            } catch {
                await MainActor.run {
                    self.isExtracting = false
                    self.currentCancelToken = nil
                    self.presentError("瘦身执行失败：\(error.localizedDescription)")
                }
                return
            }

            await MainActor.run {
                self.isExtracting = false
                self.currentCancelToken = nil
                self.refreshAll()
                if token.isCancelled {
                    self.showToast("已停止瘦身操作")
                } else if convertedCount > 0 {
                    let savedStr = ByteCountFormatter.string(fromByteCount: savedBytes, countStyle: .file)
                    self.showToast("瘦身完成！重编码 \(convertedCount) 张图片，成功节省 \(savedStr)")
                } else {
                    self.showToast("检查完毕：包内图片已是最优体积，无需重编码")
                }
            }
        }
    }

    // MARK: - External Import

    func openExternalImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择压缩包（可多选分卷）或已解压的游戏文件夹"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "导入"

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        handleExternalURLs(panel.urls)
    }

    func handleExternalURLs(_ urls: [URL]) {
        let fm = FileManager.default
        var nonGameURLs: [URL] = []
        var registeredFolderCount = 0

        for u in urls {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue {
                let roots = RenPyScanner.findGameRoots(inside: u)
                if !roots.isEmpty {
                    for r in roots {
                        registerOrUpdateRecord(extractedRoot: u, gameRoot: r, sourceLabel: "外部文件夹导入")
                        registeredFolderCount += 1
                    }
                    continue
                }
            }
            nonGameURLs.append(u)
        }

        if registeredFolderCount > 0 {
            refreshAll()
            showToast("已加入书架与管理列表（共 \(registeredFolderCount) 款游戏）")
        }

        guard !nonGameURLs.isEmpty else { return }

        if nonGameURLs.count == 1, let single = nonGameURLs.first {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: single.path, isDirectory: &isDir), !isDir.boolValue {
                let parent = single.deletingLastPathComponent()
                if let siblings = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    let allGroups = ArchiveEngine.shared.scanArchiveGroups(in: siblings, isExternal: true)
                    if let matchingGroup = allGroups.first(where: { $0.volumeURLs.contains(single.standardizedFileURL) || $0.volumeURLs.map({ $0.path }).contains(single.path) }) {
                        startExtractionFlow(for: matchingGroup)
                        return
                    }
                }
            }
        }

        let groups = ArchiveEngine.shared.scanArchiveGroups(in: nonGameURLs, isExternal: true)
        guard let firstGroup = groups.first else {
            presentError("未识别到支持的压缩包或标准 Ren'Py 游戏目录。")
            return
        }
        startExtractionFlow(for: firstGroup)
    }

    // MARK: - Extraction Flow

    func startExtractionFlow(for group: ArchiveGroup) {
        guard !isExtracting else {
            presentError("当前已有后台任务正在进行中，请稍候。")
            return
        }

        if !group.missingVolumeNames.isEmpty {
            let list = group.missingVolumeNames.prefix(5).joined(separator: "\n• ")
            presentError("分卷压缩包不完整，缺少以下分卷：\n• \(list)\n\n请补齐全部同组分卷后再解压。")
            return
        }

        isExtracting = true
        extractionProgress = 0.01
        extractionStatus = "正在预检 \(group.baseTitle)…"

        let savedPWs = prefs.savedPasswords
        Task.detached(priority: .userInitiated) {
            let probe = ArchiveEngine.shared.probeArchive(group: group, savedPasswords: savedPWs)
            await MainActor.run {
                switch probe {
                case .ready(let bytes):
                    self.executeExtraction(group: group, password: nil, estimatedBytes: bytes, stagingToClean: nil)
                case .unlockedWithSavedPassword(let pw, let bytes):
                    self.showToast("已用密码本自动匹配解锁：\(group.baseTitle)")
                    self.executeExtraction(group: group, password: pw, estimatedBytes: bytes, stagingToClean: nil)
                case .requiresPassword:
                    self.isExtracting = false
                    self.passwordInput = ""
                    self.passwordErrorMessage = nil
                    self.passwordPromptStagingCleanup = nil
                    self.passwordPromptGroup = group
                case .missingVolumes(let missing):
                    self.isExtracting = false
                    self.presentError("缺少分卷：\(missing.joined(separator: ", "))")
                case .failed(let msg):
                    self.isExtracting = false
                    self.presentError(msg)
                }
            }
        }
    }

    func submitPasswordAndExtract() {
        guard let group = passwordPromptGroup else { return }
        let pw = passwordInput
        guard !pw.isEmpty else {
            passwordErrorMessage = "请输入密码"
            return
        }
        let stagingCleanup = passwordPromptStagingCleanup
        passwordPromptGroup = nil
        passwordPromptStagingCleanup = nil
        passwordErrorMessage = nil

        isExtracting = true
        extractionProgress = 0.02
        extractionStatus = "正在验证密码并解压 \(group.baseTitle)…"
        executeExtraction(group: group, password: pw, estimatedBytes: 0, stagingToClean: stagingCleanup)
    }

    func cancelPasswordPrompt() {
        if let st = passwordPromptStagingCleanup {
            try? FileManager.default.removeItem(at: st)
        }
        passwordPromptStagingCleanup = nil
        passwordPromptGroup = nil
        passwordErrorMessage = nil
    }

    func cancelActiveExtraction() {
        currentCancelToken?.cancel()
    }

    private func executeExtraction(group: ArchiveGroup, password: String?, estimatedBytes: Int64, stagingToClean: URL?) {
        let token = ArchiveEngine.CancellationToken()
        self.currentCancelToken = token
        let savedPWs = prefs.savedPasswords
        let libDir = currentGamesLibraryDir
        let shouldStripShell = prefs.stripRedundantShellOnExtract

        Task.detached(priority: .userInitiated) {
            do {
                let outcome = try ArchiveEngine.shared.extractGroup(
                    group: group,
                    password: password,
                    savedPasswords: savedPWs,
                    uncompressedEstimate: estimatedBytes,
                    targetLibraryDir: libDir,
                    stripRedundantShell: shouldStripShell,
                    token: token,
                    onProgress: { pct, msg in
                        Task { @MainActor in
                            self.extractionProgress = pct
                            self.extractionStatus = msg
                        }
                    }
                )

                if let st = stagingToClean {
                    try? FileManager.default.removeItem(at: st)
                }

                await MainActor.run {
                    self.isExtracting = false
                    self.currentCancelToken = nil
                    if let pw = password, !pw.isEmpty {
                        self.rememberPassword(pw)
                    }

                    switch outcome {
                    case .installedBundle(let bundle):
                        for gRoot in bundle.gameRootURLs {
                            self.registerOrUpdateRecord(
                                extractedRoot: bundle.extractedRootURL,
                                gameRoot: gRoot,
                                sourceLabel: "解压自 \(bundle.sourceArchiveName)"
                            )
                        }
                        self.refreshAll()
                        if bundle.strippedShellBytes > 0 {
                            let savedShell = ByteCountFormatter.string(fromByteCount: bundle.strippedShellBytes, countStyle: .file)
                            self.showToast("导入成功！自动剥离无用废壳立省 \(savedShell)")
                        } else {
                            self.showToast("成功解压导入 \(bundle.gameRootURLs.count) 款游戏！")
                        }
                        if stagingToClean == nil {
                            self.cleanupCandidateGroup = group
                        }
                    case .nestedNeedsPassword(let innerGroup, let innerStaging):
                        self.passwordInput = ""
                        self.passwordErrorMessage = "检测到内层加密压缩包（\(innerGroup.baseTitle)），请输入内层密码"
                        self.passwordPromptStagingCleanup = innerStaging
                        self.passwordPromptGroup = innerGroup
                    }
                }
            } catch {
                let nsErr = error as NSError
                await MainActor.run {
                    self.isExtracting = false
                    self.currentCancelToken = nil
                    if nsErr.code == 401 {
                        self.passwordErrorMessage = "密码错误，请重新输入（注意大小写或多余空格）"
                        self.passwordPromptStagingCleanup = stagingToClean
                        self.passwordPromptGroup = group
                    } else if nsErr.code == -999 {
                        if let st = stagingToClean { try? FileManager.default.removeItem(at: st) }
                        self.showToast("已取消解压并清理临时文件")
                    } else {
                        if let st = stagingToClean { try? FileManager.default.removeItem(at: st) }
                        self.presentError(error.localizedDescription)
                    }
                }
            }
        }
    }

    func trashArchiveGroup(_ group: ArchiveGroup) {
        for url in group.volumeURLs {
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        cleanupCandidateGroup = nil
        refreshAll()
        showToast("已将原压缩包移至废纸篓，释放 \(group.formattedSize)")
    }

    // MARK: - Three-Way Delete / Archive Management

    func requestDelete(entries: [GameEntry]) {
        guard !entries.isEmpty else { return }
        self.deletePromptContext = DeletePromptContext(entries: entries)
    }

    /// Choice 1: Remove from FileBox list only (keep extracted source folder & saves on disk).
    func performDeleteListOnly(context: DeletePromptContext) {
        for entry in context.entries {
            let extStd = entry.extractedRootURL.standardizedFileURL.path
            prefs.ignoredSourcePaths.insert(extStd)
            recordsMap.removeValue(forKey: entry.id)
        }
        savePreferences()
        saveRecords()
        deletePromptContext = nil
        refreshAll()
        showToast("已从列表中移除 \(context.entries.count) 条记录（源文件夹与存档均已保留）")
    }

    /// Choice 2 (Archive Mode): Trash heavy game body to free GBs of space, while preserving card, cover icon, saves & instant snapshot!
    func performArchiveKeepSnapshot(context: DeletePromptContext) {
        let fm = FileManager.default
        var trashedPaths = Set<String>()

        for entry in context.entries {
            cacheCoverIconIfAvailable(id: entry.id, iconURL: entry.iconURL)
            let extURL = entry.extractedRootURL.standardizedFileURL
            if trashedPaths.insert(extURL.path).inserted, fm.fileExists(atPath: extURL.path) {
                try? fm.trashItem(at: extURL, resultingItemURL: nil)
            }
            if var rec = recordsMap[entry.id] {
                rec.isArchived = true
                recordsMap[entry.id] = rec
            }
        }
        saveRecords()
        deletePromptContext = nil
        refreshAll()
        showToast("已归档释放 \(context.formattedTotalSourceSize) 空间，封面卡片与实时快照已保留！")
    }

    /// Choice 3: Delete BOTH list record AND entire extracted source folder (plus optional saves).
    func performDeleteWithSourceFiles(context: DeletePromptContext, alsoDeleteSaves: Bool) {
        let fm = FileManager.default
        var trashedPaths = Set<String>()

        for entry in context.entries {
            let extURL = entry.extractedRootURL.standardizedFileURL
            if trashedPaths.insert(extURL.path).inserted, fm.fileExists(atPath: extURL.path) {
                try? fm.trashItem(at: extURL, resultingItemURL: nil)
            }
            if alsoDeleteSaves {
                let saveContainer = AppPaths.savesDir.appendingPathComponent(entry.id, isDirectory: true)
                if fm.fileExists(atPath: saveContainer.path) {
                    try? fm.trashItem(at: saveContainer, resultingItemURL: nil)
                }
            }
            prefs.ignoredSourcePaths.remove(extURL.path)
            recordsMap.removeValue(forKey: entry.id)
        }
        savePreferences()
        saveRecords()
        deletePromptContext = nil
        refreshAll()

        let saveNote = alsoDeleteSaves ? "及独立存档" : "（独立存档已保留）"
        showToast("已删除列表记录并将整个解压源文件夹移至废纸篓\(saveNote)")
    }

    // MARK: - Remote LAN Zero-Download Discovery & Streaming Launch

    func fetchRemoteCatalog(serverURL: String? = nil) {
        let raw = (serverURL ?? prefs.remoteServerURL).trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !raw.isEmpty else { return }
        let normalized = raw.hasPrefix("http") ? raw : "http://\(raw)"
        prefs.remoteServerURL = normalized
        savePreferences()

        guard let url = URL(string: "\(normalized)/api/remote/games") else {
            presentError("无效的局域网地址：\(normalized)")
            return
        }

        isLoadingRemote = true
        BonjourHostBrowser.directSession.dataTask(with: url) { [weak self] data, _, err in
            Task { @MainActor in
                guard let self = self else { return }
                self.isLoadingRemote = false
                if let err = err {
                    self.presentError("连接局域网主机失败：\(err.localizedDescription)")
                    return
                }
                guard let data = data,
                      let items = try? JSONDecoder().decode([RemoteGameItem].self, from: data) else {
                    self.presentError("无法解析远端主机书架列表")
                    return
                }
                self.remoteGames = items
                self.showToast("已刷新局域网书架（共 \(items.count) 款游戏，支持流式直玩与快传）")
            }
        }.resume()
    }

    func hasLocalCopy(of item: RemoteGameItem) -> Bool {
        return games.contains(where: { $0.id == item.id || $0.displayTitle == item.title })
    }

    func syncRemoteSavesOnly(_ item: RemoteGameItem) {
        let serverURL = prefs.remoteServerURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !serverURL.isEmpty, !isExtracting else { return }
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
        guard !serverURL.isEmpty, !isExtracting else { return }

        let targetLib = currentGamesLibraryDir
        if let avail = (try? targetLib.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage),
           avail > 0, Int64(avail) < item.gameBytes + 200 * 1024 * 1024 {
            let needStr = ByteCountFormatter.string(fromByteCount: item.gameBytes, countStyle: .file)
            let freeStr = ByteCountFormatter.string(fromByteCount: Int64(avail), countStyle: .file)
            presentError("磁盘可用空间不足：快传《\(item.title)》需约 \(needStr)，当前仅剩 \(freeStr)。")
            return
        }

        let token = ArchiveEngine.CancellationToken()
        self.currentCancelToken = token
        self.isExtracting = true
        self.extractionProgress = 0.01
        self.extractionStatus = "正在获取《\(item.title)》快传清单…"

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
            defer { xferSession.finishTasksAndInvalidate() }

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
                                    self?.extractionProgress = pct
                                    self?.extractionStatus = "正在快传《\(item.title)》 (\(Int(pct * 100))% · \(curStr) / \(totStr))"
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

                let hint = PersistedEngineHint(engine: item.engineVersion, reason: "局域网快传 (\(item.engineVersion.rawValue))")
                if let hData = try? JSONEncoder().encode(hint) {
                    try? hData.write(to: stagingRoot.appendingPathComponent(AppPaths.engineHintFilename), options: .atomic)
                }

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
                    self.isExtracting = false
                    self.refreshAll()
                    self.showToast("⚡《\(item.title)》快传完成！已加入本地书架并同步最新进度")
                }
            } catch is CancellationError {
                try? fm.removeItem(at: stagingRoot)
                await MainActor.run {
                    self?.isExtracting = false
                    self?.showToast("已取消局域网快传并清理临时文件")
                }
            } catch {
                try? fm.removeItem(at: stagingRoot)
                await MainActor.run {
                    self?.isExtracting = false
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

    func launchRemoteGame(_ item: RemoteGameItem, resumeSnapshot: Bool = true) {
        let serverURL = prefs.remoteServerURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !serverURL.isEmpty else { return }

        let remoteSessionID = "remote::\(item.id)"
        if let current = activeSession {
            if current.gameID == remoteSessionID {
                current.sendCommand("ACTIVATE")
                return
            }
            pendingLaunchAfterSuspend = { [weak self] in
                self?.launchRemoteGame(item, resumeSnapshot: resumeSnapshot)
            }
            showToast("正在保存「\(current.gameTitle)」实时快照并切换至局域网直玩「\(item.title)」…")
            current.sendCommand("SNAPSHOT_QUIT")
            return
        }

        let engineVer = item.engineVersion
        let pyBin = AppPaths.enginePythonBin(for: engineVer)
        let engineRoot = AppPaths.engineRoot(for: engineVer)
        let bootstrap = AppPaths.bootstrapPy

        let stubBase = AppPaths.remoteStubsDir.appendingPathComponent(item.id, isDirectory: true)
        let stubGameDir = stubBase.appendingPathComponent("game", isDirectory: true)
        let saveDir = AppPaths.savesDir.appendingPathComponent(item.id, isDirectory: true)
        let streamCacheDir = stubBase.appendingPathComponent("stream_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: stubGameDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: streamCacheDir, withIntermediateDirectories: true)

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let ctrlFile = AppPaths.runDir.appendingPathComponent("ctrl_\(UUID().uuidString).txt")
        try? FileManager.default.removeItem(at: ctrlFile)

        let proc = Process()
        proc.executableURL = pyBin
        proc.arguments = ["-O", bootstrap.path]
        proc.currentDirectoryURL = stubBase

        var env = ProcessInfo.processInfo.environment
        env["FILEBOX_ENGINE_ROOT"] = engineRoot.path
        env["FILEBOX_GAME_BASE"] = stubBase.path
        env["FILEBOX_GAME_DIR"] = stubGameDir.path
        env["FILEBOX_SAVE_DIR"] = saveDir.path
        env["FILEBOX_CTRL_FILE"] = ctrlFile.path
        env["FILEBOX_CTRL_TOKEN"] = token
        env["FILEBOX_INITIAL_MUTE"] = prefs.startGameMuted ? "1" : "0"
        env["FILEBOX_RESUME_SNAPSHOT"] = resumeSnapshot ? "1" : "0"
        env["FILEBOX_PARENT_PID"] = "\(ProcessInfo.processInfo.processIdentifier)"
        env["FILEBOX_REMOTE_URL"] = serverURL
        env["FILEBOX_REMOTE_GAME_ID"] = item.id
        env["FILEBOX_REMOTE_CACHE_DIR"] = streamCacheDir.path
        env["FILEBOX_REMOTE_CACHE_MB"] = "\(prefs.remoteCacheLimitMB)"
        proc.environment = env

        let session = ActiveGameSession(
            gameID: remoteSessionID,
            gameTitle: "\(item.title) (局域网直玩)",
            engineVersion: engineVer,
            isMuted: prefs.startGameMuted,
            process: proc,
            ctrlFileURL: ctrlFile,
            ctrlToken: token
        )

        proc.terminationHandler = { [weak self] _ in
            try? FileManager.default.removeItem(at: ctrlFile)
            Task { @MainActor in
                guard let self = self else { return }
                self.floatingBall.close()
                self.activeSession = nil
                self.refreshAll()
                self.fetchRemoteCatalog()
                if let nextAction = self.pendingLaunchAfterSuspend {
                    self.pendingLaunchAfterSuspend = nil
                    nextAction()
                }
            }
        }

        do {
            try proc.run()
            self.activeSession = session
            if prefs.showFloatingBall {
                self.floatingBall.show(for: session)
            }
        } catch {
            presentError("远程直玩启动失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Launching Local Games

    func launchGame(_ game: GameEntry, resumeSnapshot: Bool = true) {
        guard game.sourceExists else {
            presentError("该游戏已处于归档/移除状态，请重新导入游戏包，或前往「局域网直玩」连接主机直接续玩。")
            return
        }

        if let current = activeSession {
            if current.gameID == game.id {
                current.sendCommand("ACTIVATE")
                showToast("已将「\(game.displayTitle)」切回前台")
                return
            }
            let targetID = game.id
            pendingLaunchAfterSuspend = { [weak self] in
                guard let self = self else { return }
                let updated = self.games.first(where: { $0.id == targetID }) ?? game
                self.launchGame(updated, resumeSnapshot: resumeSnapshot)
            }
            showToast("正在自动保存「\(current.gameTitle)」快照并切换至「\(game.displayTitle)」…")
            current.sendCommand("SNAPSHOT_QUIT")
            let oldProc = current.process
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if oldProc.isRunning {
                    oldProc.terminate()
                }
            }
            return
        }

        let engineVer = game.effectiveEngine
        let pyBin = AppPaths.enginePythonBin(for: engineVer)
        let engineRoot = AppPaths.engineRoot(for: engineVer)
        let bootstrap = AppPaths.bootstrapPy

        guard FileManager.default.isExecutableFile(atPath: pyBin.path) else {
            presentError("未找到 \(engineVer.rawValue) 运行组件：\(pyBin.path)")
            return
        }

        let saveDir = AppPaths.savesDir.appendingPathComponent(game.id, isDirectory: true)
        try? FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let ctrlFile = AppPaths.runDir.appendingPathComponent("ctrl_\(UUID().uuidString).txt")
        try? FileManager.default.removeItem(at: ctrlFile)

        let proc = Process()
        proc.executableURL = pyBin
        proc.arguments = ["-O", bootstrap.path]
        proc.currentDirectoryURL = game.rootURL

        var env = ProcessInfo.processInfo.environment
        env["FILEBOX_ENGINE_ROOT"] = engineRoot.path
        env["FILEBOX_GAME_BASE"] = game.rootURL.path
        env["FILEBOX_GAME_DIR"] = game.gameDirURL.path
        env["FILEBOX_SAVE_DIR"] = saveDir.path
        env["FILEBOX_CTRL_FILE"] = ctrlFile.path
        env["FILEBOX_CTRL_TOKEN"] = token
        env["FILEBOX_INITIAL_MUTE"] = prefs.startGameMuted ? "1" : "0"
        env["FILEBOX_RESUME_SNAPSHOT"] = resumeSnapshot ? "1" : "0"
        env["FILEBOX_PARENT_PID"] = "\(ProcessInfo.processInfo.processIdentifier)"
        proc.environment = env

        if var rec = recordsMap[game.id] {
            rec.lastPlayedAt = Date()
            rec.launchCount += 1
            recordsMap[game.id] = rec
            saveRecords()
        }

        let session = ActiveGameSession(
            gameID: game.id,
            gameTitle: game.displayTitle,
            engineVersion: engineVer,
            isMuted: prefs.startGameMuted,
            process: proc,
            ctrlFileURL: ctrlFile,
            ctrlToken: token
        )

        proc.terminationHandler = { [weak self] _ in
            try? FileManager.default.removeItem(at: ctrlFile)
            Task { @MainActor in
                guard let self = self else { return }
                self.floatingBall.close()
                self.activeSession = nil
                self.refreshAll()
                if let nextAction = self.pendingLaunchAfterSuspend {
                    self.pendingLaunchAfterSuspend = nil
                    nextAction()
                }
            }
        }

        do {
            try proc.run()
            self.activeSession = session
            refreshAll()
            if prefs.showFloatingBall {
                self.floatingBall.show(for: session)
            }
        } catch {
            presentError("启动失败：\(error.localizedDescription)")
        }
    }

    func clearSnapshot(for game: GameEntry) {
        let saveDir = AppPaths.savesDir.appendingPathComponent(game.id, isDirectory: true)
        for url in AppPaths.snapshotFileURLs(in: saveDir) {
            try? FileManager.default.removeItem(at: url)
        }
        refreshAll()
        showToast("已清除「\(game.displayTitle)」的实时快照")
    }

    func suspendActiveGameOnExit() {
        guard let current = activeSession, current.process.isRunning else { return }
        pendingLaunchAfterSuspend = nil
        current.sendCommand("SNAPSHOT_QUIT")
        let deadline = Date().addingTimeInterval(1.5)
        while current.process.isRunning && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if current.process.isRunning {
            current.process.terminate()
        }
    }

    // MARK: - Metadata & Save Backup

    func setEngineOverride(for game: GameEntry, overrideMode: EngineOverride) {
        guard var rec = recordsMap[game.id] else { return }
        rec.engineOverride = overrideMode
        recordsMap[game.id] = rec
        saveRecords()
        refreshAll()
    }

    func confirmRename() {
        guard let target = renameTargetGame, var rec = recordsMap[target.id] else { return }
        let trimmed = renameInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        rec.customTitle = trimmed.isEmpty ? nil : trimmed
        recordsMap[target.id] = rec
        saveRecords()
        renameTargetGame = nil
        refreshAll()
    }

    func exportSavesBackup(gameID: String) {
        let saveDir = AppPaths.savesDir.appendingPathComponent(gameID, isDirectory: true)
        guard FileManager.default.fileExists(atPath: saveDir.path) else {
            presentError("该游戏暂无存档文件。")
            return
        }

        let savePanel = NSSavePanel()
        savePanel.title = "导出独立存档备份"
        savePanel.nameFieldStringValue = "\(gameID)_存档备份.zip"
        guard savePanel.runModal() == .OK, let outURL = savePanel.url else { return }

        try? FileManager.default.removeItem(at: outURL)
        let proc = Process()
        proc.executableURL = AppPaths.sevenZipBin
        proc.arguments = ["a", "-tzip", "-y", outURL.path, saveDir.path]
        try? proc.run()
        proc.waitUntilExit()
        showToast("存档备份已导出至 \(outURL.lastPathComponent)")
    }

    func deleteOrphanSave(_ orphan: OrphanSaveEntry) {
        try? FileManager.default.trashItem(at: orphan.saveURL, resultingItemURL: nil)
        refreshAll()
    }

    func requestBiometricUnlock() {
        let context = LAContext()
        var authError: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) {
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "解锁 FileBox") { success, _ in
                DispatchQueue.main.async {
                    if success {
                        self.isLocked = false
                    }
                }
            }
        }
    }

    func showToast(_ message: String) {
        withAnimation {
            self.bannerMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            if self?.bannerMessage == message {
                withAnimation { self?.bannerMessage = nil }
            }
        }
    }

    func presentError(_ body: String, title: String = "提示") {
        self.alertTitle = title
        self.alertBody = body
        self.showAlert = true
    }
}
