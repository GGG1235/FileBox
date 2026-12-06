import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum MainTabMode: String, CaseIterable {
    case bookshelf = "游戏书架"
    case remoteLAN = "局域网直玩"
    case management = "管理列表"
}

enum ManageFilter: String, CaseIterable {
    case all = "全部记录"
    case launched = "曾经启动"
    case archived = "已归档"
    case missingSource = "源文件已移除"
}

@main
struct FileBoxApp: App {
    @StateObject private var vm = FileBoxViewModel()

    var body: some Scene {
        WindowGroup("FileBox") {
            MainBookshelfView(vm: vm)
                .frame(minWidth: 920, minHeight: 600)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    vm.isAppInactive = true
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    vm.isAppInactive = false
                    vm.refreshAll()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    vm.suspendActiveGameOnExit()
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("导入压缩包 / 分卷 / 游戏文件夹…") {
                    vm.openExternalImportPanel()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("切换默认游戏库目录（支持外置硬盘）…") {
                    vm.chooseCustomGamesLibraryFolder()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                Button("刷新列表") {
                    vm.refreshAll()
                }
                .keyboardShortcut("r", modifiers: [.command])
            }
        }
    }
}

struct MainBookshelfView: View {
    @ObservedObject var vm: FileBoxViewModel
    @State private var activeTab: MainTabMode = .bookshelf
    @State private var searchQuery = ""
    @State private var isDropTargeted = false

    private var filteredBookshelfGames: [GameEntry] {
        guard !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty else { return vm.games }
        return vm.games.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(searchQuery) ||
            $0.id.localizedCaseInsensitiveContains(searchQuery) ||
            $0.sourceLabel.localizedCaseInsensitiveContains(searchQuery)
        }
    }

    private let gridColumns = [
        GridItem(.adaptive(minimum: 240, maximum: 300), spacing: 16)
    ]

    var body: some View {
        ZStack {
            NavigationStack {
                VStack(spacing: 0) {
                    // Top Status Banners
                    VStack(spacing: 10) {
                        if let active = vm.activeSession {
                            HStack(spacing: 12) {
                                Image(systemName: "gamecontroller.fill")
                                    .foregroundStyle(.green)
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("正在运行：\(active.gameTitle)")
                                        .font(.headline)
                                    Text("引擎：\(active.engineVersion.rawValue) · 直接点击其他游戏可自动保存快照并无缝切换")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("切至前台") {
                                    active.sendCommand("ACTIVATE")
                                }
                                .buttonStyle(.bordered)
                                Button("挂起收起（自动存快照）") {
                                    active.sendCommand("SNAPSHOT_QUIT")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.teal)
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.green.opacity(0.1)))
                        }

                        if vm.isExtracting {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    ProgressView().controlSize(.small)
                                    Text(vm.extractionStatus)
                                        .font(.subheadline.weight(.medium))
                                    Spacer()
                                    Button("取消") {
                                        vm.cancelActiveExtraction()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                ProgressView(value: vm.extractionProgress, total: 1.0)
                                    .progressViewStyle(.linear)
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.09)))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, (vm.activeSession != nil || vm.isExtracting) ? 14 : 0)

                    switch activeTab {
                    case .bookshelf:
                        bookshelfScrollContent
                    case .remoteLAN:
                        RemoteLANStreamingView(vm: vm)
                    case .management:
                        ManagementListView(vm: vm, searchQuery: searchQuery)
                    }
                }
                .searchable(text: $searchQuery, prompt: "搜索游戏或记录…")
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        Picker("视图", selection: $activeTab) {
                            Text("游戏书架 (\(vm.games.count))").tag(MainTabMode.bookshelf)
                            Text("局域网直玩").tag(MainTabMode.remoteLAN)
                            Text("管理列表 (\(vm.allManagedEntries.count))").tag(MainTabMode.management)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 330)
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            vm.openExternalImportPanel()
                        } label: {
                            Label("导入压缩包 / 分卷", systemImage: "plus.rectangle.on.folder")
                        }

                        Button {
                            vm.showWiFiSheet = true
                        } label: {
                            Label(vm.wifiServer.isRunning ? "局域网服务已开" : "局域网传包/共享", systemImage: vm.wifiServer.isRunning ? "antenna.radiowaves.left.and.right.circle.fill" : "wifi")
                        }

                        Button {
                            NSWorkspace.shared.open(vm.currentGamesLibraryDir)
                        } label: {
                            Label("游戏库目录", systemImage: "externaldrive")
                        }
                        .help("当前游戏库目录：\(vm.currentGamesLibraryDir.path)")

                        Button {
                            vm.refreshAll()
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }

                        Button {
                            vm.showSettingsSheet = true
                        } label: {
                            Label("设置与瘦身配置", systemImage: "gearshape")
                        }
                    }
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDropProviders(providers)
                return true
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .background(Color.accentColor.opacity(0.08))
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }

            if let banner = vm.bannerMessage {
                VStack {
                    Spacer()
                    Text(banner)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.black.opacity(0.82)))
                        .padding(.bottom, 22)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if vm.prefs.privacyBlurOnInactive && vm.isAppInactive {
                ZStack {
                    Rectangle().fill(.regularMaterial)
                    VStack(spacing: 10) {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        Text("FileBox 隐私保护已遮挡画面")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                    }
                }
                .ignoresSafeArea()
            }

            if vm.isLocked {
                LockOverlayView(vm: vm)
            }
        }
        .sheet(item: $vm.passwordPromptGroup) { (group: ArchiveGroup) in
            PasswordPromptSheet(vm: vm, group: group)
        }
        .sheet(item: $vm.deletePromptContext) { (ctx: DeletePromptContext) in
            DeleteChoiceSheet(vm: vm, context: ctx)
        }
        .sheet(item: $vm.renameTargetGame) { _ in
            VStack(spacing: 16) {
                Text("重命名标题")
                    .font(.headline)
                TextField("输入新标题（留空恢复默认）", text: $vm.renameInputText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
                HStack {
                    Button("取消") { vm.renameTargetGame = nil }
                    Button("保存") { vm.confirmRename() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
        }
        .sheet(isPresented: $vm.showWiFiSheet) {
            WiFiTransferSheet(vm: vm, server: vm.wifiServer)
        }
        .sheet(isPresented: $vm.showSettingsSheet) {
            SettingsAndVaultSheet(vm: vm)
        }
        .alert(
            "解压成功，是否清理原压缩包？",
            isPresented: Binding(
                get: { vm.cleanupCandidateGroup != nil },
                set: { if !$0 { vm.cleanupCandidateGroup = nil } }
            ),
            presenting: vm.cleanupCandidateGroup
        ) { (group: ArchiveGroup) in
            Button("移至废纸篓（释放 \(group.formattedSize)）", role: .destructive) {
                vm.trashArchiveGroup(group)
            }
            Button("保留原压缩包", role: .cancel) {
                vm.cleanupCandidateGroup = nil
            }
        } message: { (group: ArchiveGroup) in
            Text("「\(group.baseTitle)」已导入书架。原压缩包共 \(group.volumeURLs.count) 个文件（\(group.formattedSize)）。")
        }
        .alert(vm.alertTitle, isPresented: $vm.showAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(vm.alertBody)
        }
    }

    private var bookshelfScrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if !vm.pendingArchives.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("待解压压缩包 (Imports 共享目录)", systemImage: "archivebox.fill")
                                .font(.headline)
                            Spacer()
                            Button("打开 Imports 目录") {
                                NSWorkspace.shared.open(AppPaths.importsDir)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }

                        ForEach(vm.pendingArchives) { group in
                            PendingArchiveRow(group: group) {
                                vm.startExtractionFlow(for: group)
                            } onTrash: {
                                vm.trashArchiveGroup(group)
                            }
                        }
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
                }

                // Active Playable Bookshelf
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("本地游戏书架 (\(filteredBookshelfGames.count))", systemImage: "square.grid.2x2.fill")
                            .font(.headline)
                        Spacer()
                        Text("当前库位置：\(vm.currentGamesLibraryDir.path)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    if filteredBookshelfGames.isEmpty {
                        emptyStateView
                    } else {
                        LazyVGrid(columns: gridColumns, spacing: 16) {
                            ForEach(filteredBookshelfGames) { game in
                                GameCardView(
                                    game: game,
                                    isCurrentlyRunning: vm.activeSession?.gameID == game.id,
                                    onLaunch: { vm.launchGame(game, resumeSnapshot: true) },
                                    onLaunchMainMenu: { vm.launchGame(game, resumeSnapshot: false) },
                                    onClearSnapshot: { vm.clearSnapshot(for: game) },
                                    onSlimWebP: { vm.slimGameImagesToWebP(game) },
                                    onStripShell: { vm.stripRedundantShellManual(game) },
                                    onSetOverride: { mode in vm.setEngineOverride(for: game, overrideMode: mode) },
                                    onRename: {
                                        vm.renameInputText = game.displayTitle
                                        vm.renameTargetGame = game
                                    },
                                    onExportSave: { vm.exportSavesBackup(gameID: game.id) },
                                    onOpenExtractedRootFinder: { NSWorkspace.shared.open(game.extractedRootURL) },
                                    onOpenSaveFinder: {
                                        let sDir = AppPaths.savesDir.appendingPathComponent(game.id, isDirectory: true)
                                        try? FileManager.default.createDirectory(at: sDir, withIntermediateDirectories: true)
                                        NSWorkspace.shared.open(sDir)
                                    },
                                    onRequestDelete: { vm.requestDelete(entries: [game]) }
                                )
                            }
                        }
                    }
                }

                // Archived Games Section (Body deleted to free space, Cover + Saves + Instant Snapshot preserved!)
                if !vm.archivedGames.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("已归档暂存（已释放本体空间 · 封面、存档与实时快照完好保留）", systemImage: "archivebox.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)

                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(vm.archivedGames) { arc in
                                HStack(spacing: 12) {
                                    Group {
                                        if let iconURL = arc.iconURL, let nsImg = NSImage(contentsOf: iconURL) {
                                            Image(nsImage: nsImg).resizable().scaledToFill()
                                        } else {
                                            ZStack {
                                                Color.gray.opacity(0.25)
                                                Image(systemName: "archivebox").foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .frame(width: 46, height: 46)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .saturation(0.4)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(arc.displayTitle)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            if arc.hasSnapshot {
                                                Text("⚡ 快照已保留")
                                                    .font(.system(size: 9, weight: .semibold))
                                                    .foregroundStyle(.teal)
                                            }
                                            Text("存档：\(arc.formattedSaveSize)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor).opacity(0.75)))
                                .contextMenu {
                                    Button("导出存档备份 (.zip)…") { vm.exportSavesBackup(gameID: arc.id) }
                                    Button("彻底移除归档记录…", role: .destructive) { vm.requestDelete(entries: [arc]) }
                                }
                            }
                        }
                    }
                    .padding(.top, 8)
                }

                if !vm.orphanSaves.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("其他保留的独立存档", systemImage: "externaldrive.badge.checkmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ForEach(vm.orphanSaves) { orphan in
                            HStack {
                                Image(systemName: "doc.zipper").foregroundStyle(.blue)
                                Text(orphan.id).font(.subheadline.weight(.medium))
                                Text(orphan.formattedSize).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("导出备份") { vm.exportSavesBackup(gameID: orphan.id) }
                                    .buttonStyle(.bordered).controlSize(.small)
                                Button(role: .destructive) { vm.deleteOrphanSave(orphan) } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("书架暂无游戏")
                .font(.title3.weight(.semibold))
            Text("支持拖入压缩包/分卷或已解压文件夹 · 自动剥离冗余外壳 · 一键 WebP 瘦身 · 局域网免下载流式直玩")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("选择文件导入…") {
                vm.openExternalImportPanel()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 52)
        .background(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.secondary.opacity(0.22), style: StrokeStyle(lineWidth: 1.5, dash: [6])))
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                        lock.lock(); urls.append(url); lock.unlock()
                    } else if let url = item as? URL {
                        lock.lock(); urls.append(url); lock.unlock()
                    }
                }
            }
        }
        group.notify(queue: .main) {
            if !urls.isEmpty { vm.handleExternalURLs(urls) }
        }
    }
}

// MARK: - Remote LAN Zero-Download Streaming View

struct RemoteLANStreamingView: View {
    @ObservedObject var vm: FileBoxViewModel
    @ObservedObject private var browser: BonjourHostBrowser

    init(vm: FileBoxViewModel) {
        self.vm = vm
        self.browser = vm.bonjourBrowser
    }

    private let gridColumns = [
        GridItem(.adaptive(minimum: 240, maximum: 300), spacing: 16)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("连接局域网 FileBox 主机（免下载整包 · HTTP Range 按需流式直玩 + 双向同步快照）", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.headline)
                        Spacer()
                        Button("扫描局域网主机") {
                            browser.startBrowsing()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if !browser.discoveredHosts.isEmpty {
                        HStack(spacing: 8) {
                            Text("自动发现主机：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(browser.discoveredHosts) { host in
                                Button("\(host.name) (\(host.urlString))") {
                                    vm.fetchRemoteCatalog(serverURL: host.urlString)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }

                    HStack {
                        TextField("输入远端 FileBox 地址（如 http://192.168.1.10:8680）", text: $vm.prefs.remoteServerURL)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { vm.fetchRemoteCatalog() }

                        Button("连接并加载书架") {
                            vm.fetchRemoteCatalog()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))

                if vm.isLoadingRemote {
                    HStack {
                        ProgressView()
                        Text("正在读取远端主机游戏书架…").font(.subheadline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(40)
                } else if vm.remoteGames.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "wifi.circle")
                            .font(.system(size: 38))
                            .foregroundStyle(.secondary)
                        Text("在同一 Wi-Fi 的另一台设备开启「局域网传包/共享」后，此处可直接免下载流式畅玩其书架上的全部游戏")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 16) {
                        ForEach(vm.remoteGames) { item in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 12) {
                                    AsyncImage(url: URL(string: "\(vm.prefs.remoteServerURL)/api/remote/icon?id=\(item.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? item.id)")) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: {
                                        ZStack {
                                            Color.blue.opacity(0.2)
                                            Image(systemName: "cloud.fill").foregroundStyle(.blue)
                                        }
                                    }
                                    .frame(width: 52, height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.title)
                                            .font(.headline)
                                            .lineLimit(2)
                                        HStack(spacing: 6) {
                                            Text(item.engineVersion.shortBadge)
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.blue)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(Color.blue.opacity(0.14)))
                                            if item.hasSnapshot {
                                                Text("⚡ 跨端快照")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(.teal)
                                            }
                                        }
                                    }
                                }
                                Divider()
                                HStack(spacing: 8) {
                                    Text(item.formattedSize)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if vm.hasLocalCopy(of: item) {
                                        Button {
                                            vm.syncRemoteSavesOnly(item)
                                        } label: {
                                            Label("同步进度", systemImage: "arrow.triangle.2.circlepath")
                                                .font(.caption.weight(.semibold))
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(.green)
                                        .disabled(vm.isExtracting)
                                    } else {
                                        Button {
                                            vm.fastTransferRemoteGame(item)
                                        } label: {
                                            Label("快传到本机", systemImage: "arrow.down.doc.fill")
                                                .font(.caption.weight(.semibold))
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.indigo)
                                        .disabled(vm.isExtracting)
                                    }

                                    Button {
                                        vm.launchRemoteGame(item, resumeSnapshot: true)
                                    } label: {
                                        Label(item.hasSnapshot ? "流式续玩" : "流式直玩", systemImage: "bolt.horizontal.fill")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.teal)
                                }
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
                        }
                    }
                }
            }
            .padding(20)
        }
        .onAppear {
            browser.startBrowsing()
        }
    }
}

// MARK: - Management List View

struct ManagementListView: View {
    @ObservedObject var vm: FileBoxViewModel
    let searchQuery: String

    @State private var filter: ManageFilter = .all
    @State private var selectedIDs: Set<String> = []

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private var filteredEntries: [GameEntry] {
        vm.allManagedEntries.filter { item in
            let matchesSearch = searchQuery.trimmingCharacters(in: .whitespaces).isEmpty ||
                item.displayTitle.localizedCaseInsensitiveContains(searchQuery) ||
                item.sourceLabel.localizedCaseInsensitiveContains(searchQuery) ||
                item.extractedRootURL.path.localizedCaseInsensitiveContains(searchQuery)
            guard matchesSearch else { return false }

            switch filter {
            case .all: return true
            case .launched: return item.launchCount > 0 || item.lastPlayedAt != nil
            case .archived: return item.isArchived
            case .missingSource: return !item.sourceExists
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Picker("筛选", selection: $filter) {
                    ForEach(ManageFilter.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 390)

                Spacer()

                if !filteredEntries.isEmpty {
                    Button(selectedIDs.count == filteredEntries.count ? "取消全选" : "全选当前") {
                        if selectedIDs.count == filteredEntries.count {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(filteredEntries.map { $0.id })
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if !selectedIDs.isEmpty {
                    Button(role: .destructive) {
                        let targets = vm.allManagedEntries.filter { selectedIDs.contains($0.id) }
                        vm.requestDelete(entries: targets)
                        selectedIDs.removeAll()
                    } label: {
                        Label("批量管理/删除 (\(selectedIDs.count))…", systemImage: "trash")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)

            if filteredEntries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "list.bullet.clipboard")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("暂无符合条件的解压或运行记录")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredEntries) { entry in
                            ManagementRowView(
                                entry: entry,
                                isSelected: selectedIDs.contains(entry.id),
                                dateFormatter: Self.dateFmt,
                                onToggleSelect: {
                                    if selectedIDs.contains(entry.id) { selectedIDs.remove(entry.id) }
                                    else { selectedIDs.insert(entry.id) }
                                },
                                onLaunch: { vm.launchGame(entry, resumeSnapshot: true) },
                                onSlim: { vm.slimGameImagesToWebP(entry) },
                                onRevealSource: {
                                    if entry.sourceExists {
                                        NSWorkspace.shared.activateFileViewerSelecting([entry.extractedRootURL])
                                    } else {
                                        vm.presentError("源文件夹已归档或移除：\n\(entry.extractedRootURL.path)")
                                    }
                                },
                                onDelete: {
                                    vm.requestDelete(entries: [entry])
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }

            if !vm.prefs.ignoredSourcePaths.isEmpty {
                HStack {
                    Image(systemName: "eye.slash").font(.caption).foregroundStyle(.secondary)
                    Text("当前有 \(vm.prefs.ignoredSourcePaths.count) 个本地游戏文件夹之前选择了「仅从列表移除」。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("重新扫描恢复到列表") { vm.restoreIgnoredLocalFolders() }
                        .buttonStyle(.link).font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
        }
    }
}

struct ManagementRowView: View {
    let entry: GameEntry
    let isSelected: Bool
    let dateFormatter: DateFormatter
    let onToggleSelect: () -> Void
    let onLaunch: () -> Void
    let onSlim: () -> Void
    let onRevealSource: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onToggleSelect) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 16))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)

            Group {
                if let iconURL = entry.iconURL, let nsImg = NSImage(contentsOf: iconURL) {
                    Image(nsImage: nsImg).resizable().scaledToFill()
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(entry.sourceExists ? Color.indigo.opacity(0.2) : Color.gray.opacity(0.2))
                        Image(systemName: entry.sourceExists ? "gamecontroller" : "archivebox")
                            .foregroundStyle(entry.sourceExists ? .indigo : .secondary)
                    }
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(entry.displayTitle)
                        .font(.headline)
                        .foregroundStyle(entry.sourceExists ? .primary : .secondary)

                    Text(entry.effectiveEngine.shortBadge)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(entry.effectiveEngine == .renpy8 ? .blue : .orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill((entry.effectiveEngine == .renpy8 ? Color.blue : Color.orange).opacity(0.14)))

                    Text(entry.sourceLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))

                    if entry.hasSnapshot {
                        Text("⚡ 快照待续")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.teal.opacity(0.15)))
                    }

                    if !entry.sourceExists {
                        Text(entry.isArchived ? "已归档省空间" : "源文件夹已移除")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(entry.isArchived ? .purple : .red)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill((entry.isArchived ? Color.purple : Color.red).opacity(0.12)))
                    }
                }

                HStack(spacing: 14) {
                    Label("导入：\(dateFormatter.string(from: entry.extractedAt))", systemImage: "tray.and.arrow.down")
                    if let lp = entry.lastPlayedAt {
                        Label("最近：\(dateFormatter.string(from: lp))（\(entry.launchCount) 次）", systemImage: "play.circle")
                            .foregroundStyle(.green)
                    } else {
                        Label("尚未启动", systemImage: "clock")
                    }
                    Text("体积：\(entry.formattedGameSize) · 存档：\(entry.formattedSaveSize)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Text("源文件夹：\(entry.extractedRootURL.path)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            HStack(spacing: 8) {
                if entry.sourceExists {
                    Button(entry.hasSnapshot ? "继续" : "启动", action: onLaunch)
                        .buttonStyle(.borderedProminent)
                        .tint(entry.hasSnapshot ? .teal : .accentColor)
                        .controlSize(.small)

                    Button("WebP瘦身", action: onSlim)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("将散装或 RPA 包内大型 PNG 转为高质量 WebP，立省 50%~75% 空间")

                    Button("定位源文件", action: onRevealSource)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Button(role: .destructive, action: onDelete) {
                    Label("删除/归档…", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(isSelected ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1.5)
                )
        )
    }
}

// MARK: - Three-Way Delete / Archive Choice Sheet

struct DeleteChoiceSheet: View {
    @ObservedObject var vm: FileBoxViewModel
    let context: DeletePromptContext
    @State private var alsoDeleteSaves = false

    private var titleSummary: String {
        if context.entries.count == 1, let first = context.entries.first {
            return "「\(first.displayTitle)」"
        }
        return "所选的 \(context.entries.count) 款游戏"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 32))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("选择处理方式：\(titleSummary)")
                        .font(.headline)
                    Text("可选择仅移除列表记录、归档腾出空间（保留卡片与快照），或彻底删除整个解压出来的源文件夹。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("关联的解压源文件夹（整个压缩包解压目录）：")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(context.entries) { item in
                            HStack {
                                Image(systemName: item.sourceExists ? "folder.fill" : "folder.badge.minus")
                                    .foregroundStyle(item.sourceExists ? .blue : .secondary)
                                    .font(.caption)
                                Text(item.extractedRootURL.path)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(item.formattedGameSize)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxHeight: 84)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))

            if context.anySourceExists {
                Toggle("彻底删除源文件时，一并删除独立存档与实时快照（Saves）", isOn: $alsoDeleteSaves)
                    .font(.caption)
            }

            Divider()

            VStack(spacing: 10) {
                // Option 1: List Only
                Button {
                    vm.performDeleteListOnly(context: context)
                } label: {
                    HStack {
                        Image(systemName: "list.bullet.rectangle")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("仅删除列表记录（保留硬盘源文件夹）")
                                .font(.subheadline.weight(.semibold))
                            Text("只从 FileBox 中移除记录，硬盘上解压出来的整个文件夹与存档原封不动")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)

                // Option 2: Archive (Delete heavy game body, keep card + cover + saves + snapshot!)
                if context.anySourceExists {
                    Button {
                        vm.performArchiveKeepSnapshot(context: context)
                    } label: {
                        HStack {
                            Image(systemName: "archivebox.fill")
                                .foregroundStyle(.purple)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("归档腾空间：删除源文件夹（释放 \(context.formattedTotalSourceSize)），保留封面卡片与实时快照")
                                    .font(.subheadline.weight(.semibold))
                                Text("清理几个 GB 的游戏本体，但在书架归档区保留卡片、存档和 ⚡ 快照进度，日后重导无缝续玩")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.purple.opacity(0.12)))
                    }
                    .buttonStyle(.plain)

                    // Option 3: Delete List + Source Folder
                    Button {
                        vm.performDeleteWithSourceFiles(context: context, alsoDeleteSaves: alsoDeleteSaves)
                    } label: {
                        HStack {
                            Image(systemName: "trash.fill")
                                .foregroundStyle(.white)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("删除列表记录 + 源文件（整个解压文件夹，释放 \(context.formattedTotalSourceSize)）")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Text(alsoDeleteSaves
                                     ? "将整个压缩包解压出来的文件夹及独立存档全部移至废纸篓"
                                     : "移除列表记录并将整个解压文件夹移至废纸篓（独立存档仍保留）")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.88))
                            }
                            Spacer()
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack {
                Spacer()
                Button("取消") {
                    vm.deletePromptContext = nil
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 560)
    }
}

// MARK: - Other Subviews

struct PendingArchiveRow: View {
    let group: ArchiveGroup
    let onExtract: () -> Void
    let onTrash: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.zipper")
                .font(.title2)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(group.baseTitle).font(.subheadline.weight(.semibold))
                    Text(group.kind.rawValue)
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.18)))
                    if group.isMultiVolume {
                        Text("共 \(group.volumeURLs.count) 卷")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.blue.opacity(0.16)))
                    }
                    if group.isDisguised {
                        Text("伪装后缀已识别")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.purple.opacity(0.15)))
                    }
                }

                if !group.missingVolumeNames.isEmpty {
                    Text("缺少分卷：\(group.missingVolumeNames.joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.red)
                } else {
                    Text("总大小：\(group.formattedSize)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("解压导入", action: onExtract)
                .buttonStyle(.borderedProminent).controlSize(.small)
                .disabled(!group.missingVolumeNames.isEmpty)
            Button(role: .destructive, action: onTrash) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
    }
}

struct GameCardView: View {
    let game: GameEntry
    let isCurrentlyRunning: Bool
    let onLaunch: () -> Void
    let onLaunchMainMenu: () -> Void
    let onClearSnapshot: () -> Void
    let onSlimWebP: () -> Void
    let onStripShell: () -> Void
    let onSetOverride: (EngineOverride) -> Void
    let onRename: () -> Void
    let onExportSave: () -> Void
    let onOpenExtractedRootFinder: () -> Void
    let onOpenSaveFinder: () -> Void
    let onRequestDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Group {
                    if let iconURL = game.iconURL, let nsImg = NSImage(contentsOf: iconURL) {
                        Image(nsImage: nsImg).resizable().scaledToFill()
                    } else {
                        ZStack {
                            LinearGradient(colors: [.indigo.opacity(0.7), .blue.opacity(0.5)], startPoint: .topLeading, endPoint: .bottomTrailing)
                            Image(systemName: "sparkles.tv").font(.title2).foregroundStyle(.white)
                        }
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(game.displayTitle)
                        .font(.headline)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        Text(game.effectiveEngine.shortBadge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(game.effectiveEngine == .renpy8 ? .blue : .orange)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill((game.effectiveEngine == .renpy8 ? Color.blue : Color.orange).opacity(0.15)))

                        if game.hasSnapshot {
                            Text("⚡ 快照待续")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.teal)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.teal.opacity(0.15)))
                        } else if game.launchCount > 0 {
                            Text("运行 \(game.launchCount) 次")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }

            Divider()

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("体积：\(game.formattedGameSize)")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("存档：\(game.formattedSaveSize)")
                        .font(.caption2)
                        .foregroundStyle(game.saveBytes > 0 ? .green : .secondary)
                }
                Spacer()
                Button(role: .destructive, action: onRequestDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .help("归档腾空间 / 删除…")

                Button(action: onLaunch) {
                    Label(
                        isCurrentlyRunning ? "运行中" : (game.hasSnapshot ? "继续" : "启动"),
                        systemImage: isCurrentlyRunning ? "macwindow.on.rectangle" : (game.hasSnapshot ? "bolt.fill" : "play.fill")
                    )
                    .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(isCurrentlyRunning ? .green : (game.hasSnapshot ? .teal : .accentColor))
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.06), radius: 5, y: 2)
        )
        .help("来源：\(game.sourceLabel)\n识别依据：\(game.detectionReason)")
        .contextMenu {
            Button(game.hasSnapshot ? "继续上次快照进度" : "启动游戏", action: onLaunch)
            if game.hasSnapshot {
                Button("从主菜单启动（忽略本次快照）", action: onLaunchMainMenu)
                Button("清除实时快照", action: onClearSnapshot)
            }
            Divider()
            Button("一键视觉无损瘦身 (PNG/RPA → WebP)…", action: onSlimWebP)
            Button("剥离冗余引擎废壳 (省 150~350MB)", action: onStripShell)
            Divider()
            Menu("切换运行引擎（当前：\(game.engineOverride.label)）") {
                ForEach(EngineOverride.allCases, id: \.self) { mode in
                    Button {
                        onSetOverride(mode)
                    } label: {
                        if game.engineOverride == mode {
                            Label(mode.label, systemImage: "checkmark")
                        } else {
                            Text(mode.label)
                        }
                    }
                }
            }
            Button("重命名标题…", action: onRename)
            Button("导出存档备份 (.zip)…", action: onExportSave)
            Divider()
            Button("在访达中查看解压源文件夹", action: onOpenExtractedRootFinder)
            Button("在访达中查看独立存档", action: onOpenSaveFinder)
            Divider()
            Button("归档腾空间 / 删除选项…", role: .destructive, action: onRequestDelete)
        }
    }
}

struct PasswordPromptSheet: View {
    @ObservedObject var vm: FileBoxViewModel
    let group: ArchiveGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "lock.doc.fill").font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要解压密码").font(.headline)
                    Text("\(group.baseTitle) (\(group.kind.rawValue) · \(group.formattedSize))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let err = vm.passwordErrorMessage {
                Text(err).font(.caption).foregroundStyle(.red)
            }
            TextField("输入解压密码（已关闭自动首字母大写与标点替换）", text: $vm.passwordInput)
                .textFieldStyle(.roundedBorder)
                .disableAutocorrection(true)
                .onSubmit { vm.submitPasswordAndExtract() }

            if !vm.prefs.savedPasswords.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("点击快速填入历史常用密码：").font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(vm.prefs.savedPasswords, id: \.self) { pw in
                                Button(pw) {
                                    vm.passwordInput = pw
                                    vm.submitPasswordAndExtract()
                                }
                                .buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("取消") { vm.cancelPasswordPrompt() }
                Button("解锁并解压") { vm.submitPasswordAndExtract() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}

struct WiFiTransferSheet: View {
    @ObservedObject var vm: FileBoxViewModel
    @ObservedObject var server: WiFiTransferServer

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "antenna.radiowaves.left.and.right.circle.fill")
                    .font(.title2).foregroundStyle(.blue)
                Text("局域网网页直传 & 跨端免下载直玩服务")
                    .font(.headline)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { server.isRunning },
                    set: { on in on ? server.start() : server.stop() }
                ))
                .toggleStyle(.switch)
            }

            if server.isRunning {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. 浏览器打开下方地址可拖拽直传大体积分卷包；\n2. 同一 Wi-Fi 下的 iPhone / iPad 打开 FileBox「局域网直玩」将通过 Bonjour 自动发现本机，免下载直接畅玩本机书架所有游戏并双向同步实时快照：")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text(server.serverURLString)
                            .font(.system(.title3, design: .monospaced).weight(.semibold))
                            .textSelection(.enabled)
                        Spacer()
                        Button("复制地址") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(server.serverURLString, forType: .string)
                            vm.showToast("已复制服务地址")
                        }
                        .buttonStyle(.bordered)
                        Button("浏览器打开") {
                            if let u = URL(string: server.serverURLString) { NSWorkspace.shared.open(u) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.blue.opacity(0.1)))

                    if let status = server.activeUploadStatus {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(status).font(.caption)
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("完成") { vm.showWiFiSheet = false }
            }
        }
        .padding(24)
        .frame(width: 510)
        .onAppear {
            if !server.isRunning { server.start() }
        }
    }
}

struct SettingsAndVaultSheet: View {
    @ObservedObject var vm: FileBoxViewModel
    @State private var newPasswordText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("FileBox 存储扩容、隐私设置与密码记忆本")
                .font(.headline)

            GroupBox("空间瘦身与外置存储库") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("解压入库时自动剥离无用外壳（删 .exe / Windows lib / 重复引擎，零损立省 150~350MB）", isOn: $vm.prefs.stripRedundantShellOnExtract)
                        .onChange(of: vm.prefs.stripRedundantShellOnExtract) { _ in vm.savePreferences() }

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("默认解压游戏库位置：")
                                .font(.caption.weight(.semibold))
                            Text(vm.currentGamesLibraryDir.path)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("更改目录（可选外接硬盘）…") {
                            vm.chooseCustomGamesLibraryFolder()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if vm.prefs.customGamesLibraryPath != nil {
                            Button("恢复默认") {
                                vm.resetToDefaultGamesLibraryFolder()
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                        }
                    }

                    HStack {
                        Text("局域网免下载直玩本地滚动缓存上限：\(vm.prefs.remoteCacheLimitMB) MB")
                            .font(.caption)
                        Spacer()
                        Picker("", selection: $vm.prefs.remoteCacheLimitMB) {
                            Text("256 MB").tag(256)
                            Text("512 MB").tag(512)
                            Text("1024 MB").tag(1024)
                            Text("2048 MB").tag(2048)
                        }
                        .frame(width: 110)
                        .onChange(of: vm.prefs.remoteCacheLimitMB) { _ in vm.savePreferences() }
                    }
                }
                .padding(8)
            }

            GroupBox("体验与隐私保护") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("游戏内显示智能边界感知悬浮球（回退/快进/隐藏UI/菜单/静音/收起存快照）", isOn: $vm.prefs.showFloatingBall)
                        .onChange(of: vm.prefs.showFloatingBall) { _ in vm.savePreferences() }

                    Toggle("默认静音启动游戏（防外放社死）", isOn: $vm.prefs.startGameMuted)
                        .onChange(of: vm.prefs.startGameMuted) { _ in vm.savePreferences() }

                    Toggle("窗口切至后台时自动叠加毛玻璃隐私遮罩", isOn: $vm.prefs.privacyBlurOnInactive)
                        .onChange(of: vm.prefs.privacyBlurOnInactive) { _ in vm.savePreferences() }

                    Toggle("启动 FileBox 时要求 Touch ID / 系统密码解锁", isOn: $vm.prefs.appLockEnabled)
                        .onChange(of: vm.prefs.appLockEnabled) { _ in vm.savePreferences() }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("常用解压密码记忆本") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("手动添加常用解压密码（如 https://t.me/xxx）", text: $newPasswordText)
                            .textFieldStyle(.roundedBorder)
                            .disableAutocorrection(true)
                        Button("添加") {
                            guard !newPasswordText.isEmpty else { return }
                            vm.rememberPassword(newPasswordText)
                            newPasswordText = ""
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if vm.prefs.savedPasswords.isEmpty {
                        Text("暂无已存密码。成功解压加密包后会自动记录。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(spacing: 5) {
                                ForEach(vm.prefs.savedPasswords, id: \.self) { pw in
                                    HStack {
                                        Text(pw).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                        Spacer()
                                        Button(role: .destructive) { vm.removeSavedPassword(pw) } label: {
                                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                                }
                            }
                        }
                        .frame(maxHeight: 110)
                    }
                }
                .padding(8)
            }

            HStack {
                Button("立即锁定测试") {
                    vm.showSettingsSheet = false
                    vm.isLocked = true
                }
                Spacer()
                Button("关闭") { vm.showSettingsSheet = false }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 560)
    }
}

struct LockOverlayView: View {
    @ObservedObject var vm: FileBoxViewModel

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThickMaterial)
            VStack(spacing: 16) {
                Image(systemName: "lock.shield.fill").font(.system(size: 46))
                Text("FileBox 已锁定").font(.title2.weight(.semibold))
                Button {
                    vm.requestBiometricUnlock()
                } label: {
                    Label("使用 Touch ID 或系统密码解锁", systemImage: "touchid")
                        .padding(.horizontal, 12).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .ignoresSafeArea()
        .onAppear { vm.requestBiometricUnlock() }
    }
}
