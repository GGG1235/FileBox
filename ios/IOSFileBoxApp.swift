import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct IOSFileBoxApp: App {
    @StateObject private var vm = IOSFileBoxViewModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            IOSMainContainerView(vm: vm)
                .onChange(of: scenePhase) { newPhase in
                    switch newPhase {
                    case .active:
                        vm.isAppInactive = false
                        vm.refreshAll()
                    case .inactive, .background:
                        vm.isAppInactive = true
                    @unknown default:
                        break
                    }
                }
        }
    }
}

struct IOSMainContainerView: View {
    @ObservedObject var vm: IOSFileBoxViewModel

    var body: some View {
        ZStack {
            TabView {
                IOSBookshelfTab(vm: vm)
                    .tabItem { Label("游戏书架", systemImage: "square.grid.2x2.fill") }

                IOSRemoteLANTab(vm: vm)
                    .tabItem { Label("局域网直玩", systemImage: "antenna.radiowaves.left.and.right") }

                IOSManagementListTab(vm: vm)
                    .tabItem { Label("管理列表", systemImage: "list.bullet.clipboard") }

                IOSSettingsAndWiFiTab(vm: vm)
                    .tabItem { Label("传包与设置", systemImage: "gearshape.fill") }
            }

            // Busy Progress Overlay Banner
            if vm.isBusy {
                VStack {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            ProgressView()
                            Text(vm.busyStatus)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Button("取消") { vm.cancelActiveTask() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        ProgressView(value: vm.busyProgress, total: 1.0)
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.regularMaterial).shadow(radius: 6))
                    .padding()
                    Spacer()
                }
            }

            // Toast
            if let toast = vm.bannerMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.black.opacity(0.84)))
                        .padding(.bottom, 64)
                }
                .transition(.opacity)
            }

            // Multitasking App Switcher Privacy Blur
            if vm.prefs.privacyBlurOnInactive && vm.isAppInactive {
                ZStack {
                    Rectangle().fill(.regularMaterial).ignoresSafeArea()
                    VStack(spacing: 10) {
                        Image(systemName: "eye.slash.fill").font(.largeTitle).foregroundStyle(.secondary)
                        Text("FileBox").font(.headline).foregroundStyle(.secondary)
                    }
                }
            }

            // Face ID Lock Screen
            if vm.isLocked {
                ZStack {
                    Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
                    VStack(spacing: 18) {
                        Image(systemName: "lock.shield.fill").font(.system(size: 48))
                        Text("FileBox 已锁定").font(.title3.weight(.semibold))
                        Button {
                            vm.requestBiometricUnlock()
                        } label: {
                            Label("Face ID / 密码解锁", systemImage: "faceid")
                                .padding(.horizontal, 14).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .onAppear { vm.requestBiometricUnlock() }
            }
        }
        .sheet(item: $vm.activePickerMode) { mode in
            IOSDocumentPicker(mode: mode) { urls in
                vm.handlePickedURLs(urls, mode: mode)
            }
        }
        .sheet(item: $vm.passwordPromptGroup) { (group: ArchiveGroup) in
            IOSPasswordSheet(vm: vm, group: group)
        }
        .sheet(item: $vm.deletePromptContext) { (ctx: DeletePromptContext) in
            IOSDeleteChoiceSheet(vm: vm, context: ctx)
        }
        .sheet(item: $vm.renameTargetGame) { _ in
            NavigationStack {
                Form {
                    TextField("输入新标题（留空恢复默认）", text: $vm.renameInputText)
                }
                .navigationTitle("重命名标题")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { vm.renameTargetGame = nil } }
                    ToolbarItem(placement: .confirmationAction) { Button("保存") { vm.confirmRename() } }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: Binding(get: { vm.shareFileURL != nil }, set: { if !$0 { vm.shareFileURL = nil } })) {
            if let u = vm.shareFileURL {
                IOSShareSheet(items: [u])
            }
        }
        .alert(
            "解压完成，是否清理原压缩包？",
            isPresented: Binding(get: { vm.cleanupCandidateGroup != nil }, set: { if !$0 { vm.cleanupCandidateGroup = nil } }),
            presenting: vm.cleanupCandidateGroup
        ) { (group: ArchiveGroup) in
            Button("删除原压缩包（释放 \(group.formattedSize)）", role: .destructive) {
                vm.removeArchiveFiles(group)
            }
            Button("保留原包", role: .cancel) { vm.cleanupCandidateGroup = nil }
        } message: { (group: ArchiveGroup) in
            Text("「\(group.baseTitle)」已导入书架，清理原压缩包可避免双倍占用存储空间。")
        }
        .alert(
            "跨代引擎切换确认",
            isPresented: Binding(get: { vm.crossEnginePrompt != nil }, set: { if !$0 { vm.crossEnginePrompt = nil } }),
            presenting: vm.crossEnginePrompt
        ) { (ctx: CrossEngineSwitchContext) in
            Button("确认切换") {
                vm.confirmCrossEngineSwitch(ctx)
            }
            Button("留在当前", role: .cancel) {
                vm.crossEnginePrompt = nil
            }
        } message: { (ctx: CrossEngineSwitchContext) in
            Text("《\(ctx.currentTitle)》的实时快照已妥善保存。\n\n受 iOS 单进程限制，从 \(ctx.currentEngine.shortBadge) 切换到 \(ctx.targetEngine.shortBadge) 需重置引擎环境——确认后重新点开桌面图标将自动直达《\(ctx.targetDisplayTitle)》。")
        }
        .alert(vm.alertTitle, isPresented: $vm.showAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(vm.alertBody)
        }
    }
}

// MARK: - Tab 1: Bookshelf

struct IOSBookshelfTab: View {
    @ObservedObject var vm: IOSFileBoxViewModel
    @State private var searchText = ""

    private var filtered: [GameEntry] {
        guard !searchText.isEmpty else { return vm.games }
        return vm.games.filter { $0.displayTitle.localizedCaseInsensitiveContains(searchText) }
    }

    private let columns = [GridItem(.adaptive(minimum: 250, maximum: 360), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if vm.isGameSuspendedOnShelf, !vm.activeEngineGameTitle.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "pause.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("挂起待命中：\(vm.activeEngineGameTitle)")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text("实时快照已存盘 · 音频与渲染零功耗挂起")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                vm.resumeSuspendedImmediately()
                            } label: {
                                Label("秒回现场", systemImage: "play.fill")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .controlSize(.small)
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.green.opacity(0.13))
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.green.opacity(0.35), lineWidth: 1))
                        )
                    }

                    if let usbName = vm.prefs.externalUSBDisplayName {
                        HStack {
                            Image(systemName: "externaldrive.fill.badge.checkmark").foregroundStyle(.green)
                            Text("当前绑定外置库：\(usbName)（本机零占用）")
                                .font(.caption.weight(.medium))
                            Spacer()
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.12)))
                    }

                    // Pending Archives from Files App / Wi-Fi Upload
                    if !vm.pendingArchives.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("待解压压缩包（来自“文件”App 或 Wi-Fi 直传）", systemImage: "archivebox.fill")
                                .font(.subheadline.weight(.semibold))

                            ForEach(vm.pendingArchives) { group in
                                HStack(spacing: 10) {
                                    Image(systemName: "doc.zipper").foregroundStyle(.orange).font(.title3)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            Text(group.baseTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                                            Text(group.kind.rawValue)
                                                .font(.system(size: 9, weight: .bold))
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .background(Capsule().fill(Color.orange.opacity(0.2)))
                                            if group.isMultiVolume {
                                                Text("\(group.volumeURLs.count)卷")
                                                    .font(.system(size: 9))
                                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                                    .background(Capsule().fill(Color.blue.opacity(0.18)))
                                            }
                                        }
                                        if !group.missingVolumeNames.isEmpty {
                                            Text("缺少：\(group.missingVolumeNames.joined(separator: ", "))")
                                                .font(.caption2).foregroundStyle(.red)
                                        } else {
                                            Text(group.formattedSize).font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Button("解压") { vm.startExtractionFlow(for: group) }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .disabled(!group.missingVolumeNames.isEmpty)
                                }
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground)))
                            }
                        }
                    }

                    // Active Games Grid
                    if filtered.isEmpty {
                        VStack(spacing: 14) {
                            Image(systemName: "tray.and.arrow.down")
                                .font(.system(size: 42)).foregroundStyle(.secondary)
                            Text("书架暂无游戏")
                                .font(.headline)
                            Text("支持点右上角「+ 导入」选取压缩包/分卷或外接 U 盘目录\n也可通过「文件 → 我的 iPhone/iPad → FileBox」直接放入 .7z / .rar / .zip")
                                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(filtered) { game in
                                IOSGameCard(vm: vm, game: game)
                            }
                        }
                    }

                    // Archived Shelf
                    if !vm.archivedGames.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("已归档暂存（已释放本体空间 · 快照与存档保留）", systemImage: "archivebox.circle.fill")
                                .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)

                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(vm.archivedGames) { arc in
                                    HStack(spacing: 10) {
                                        if let icon = arc.iconURL, let data = try? Data(contentsOf: icon), let uiImg = UIImage(data: data) {
                                            Image(uiImage: uiImg).resizable().scaledToFill()
                                                .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10)).saturation(0.4)
                                        } else {
                                            RoundedRectangle(cornerRadius: 10).fill(Color.gray.opacity(0.2)).frame(width: 44, height: 44)
                                        }
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(arc.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                                            Text(arc.hasSnapshot ? "⚡ 快照已保留 · \(arc.formattedSaveSize)" : "存档：\(arc.formattedSaveSize)")
                                                .font(.caption2).foregroundStyle(.teal)
                                        }
                                        Spacer()
                                    }
                                    .padding(10)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                                    .contextMenu {
                                        Button("分享导出存档 (.zip)") { vm.shareSaveZip(gameID: arc.id) }
                                        Button("彻底移除记录", role: .destructive) { vm.requestDelete(entries: [arc]) }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("FileBox")
            .searchable(text: $searchText, prompt: "搜索游戏…")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            vm.activePickerMode = .importArchiveFiles
                        } label: {
                            Label("选择压缩包 / 多选分卷文件", systemImage: "doc.zipper")
                        }
                        Button {
                            vm.activePickerMode = .importFolder
                        } label: {
                            Label("选择分卷所在文件夹 / 游戏目录", systemImage: "folder.badge.plus")
                        }
                        Divider()
                        Button {
                            vm.refreshAll()
                        } label: {
                            Label("刷新书架", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Label("导入", systemImage: "plus.circle.fill")
                    }
                }
            }
        }
    }
}

struct IOSGameCard: View {
    @ObservedObject var vm: IOSFileBoxViewModel
    let game: GameEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Group {
                    if let u = game.iconURL, let d = try? Data(contentsOf: u), let img = UIImage(data: d) {
                        Image(uiImage: img).resizable().scaledToFill()
                    } else {
                        ZStack {
                            LinearGradient(colors: [.indigo, .blue], startPoint: .topLeading, endPoint: .bottomTrailing)
                            Image(systemName: "sparkles.tv").foregroundStyle(.white)
                        }
                    }
                }
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 4) {
                    Text(game.displayTitle).font(.headline).lineLimit(2)
                    HStack(spacing: 6) {
                        Text(game.effectiveEngine.shortBadge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(game.effectiveEngine == .renpy8 ? .blue : .orange)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill((game.effectiveEngine == .renpy8 ? Color.blue : Color.orange).opacity(0.15)))
                        if vm.isSuspendedGame(game) {
                            Text("🟢 挂起待命")
                                .font(.system(size: 10, weight: .semibold)).foregroundStyle(.green)
                        } else if game.hasSnapshot {
                            Text("⚡ 快照待续")
                                .font(.system(size: 10, weight: .semibold)).foregroundStyle(.teal)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("体积：\(game.formattedGameSize)").font(.caption).foregroundStyle(.secondary)
                    Text("存档：\(game.formattedSaveSize)").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button(role: .destructive) {
                    vm.requestDelete(entries: [game])
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)

                Button {
                    vm.launchLocalGame(game, resumeSnapshot: true)
                } label: {
                    if vm.isSuspendedGame(game) {
                        Label("秒回", systemImage: "bolt.circle.fill")
                            .font(.subheadline.weight(.semibold))
                    } else {
                        Label(game.hasSnapshot ? "继续" : "启动", systemImage: game.hasSnapshot ? "bolt.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.isSuspendedGame(game) ? .green : (game.hasSnapshot ? .teal : .accentColor))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
        .contextMenu {
            Button(game.hasSnapshot ? "继续上次快照" : "启动游戏") { vm.launchLocalGame(game, resumeSnapshot: true) }
            if game.hasSnapshot {
                Button("从主菜单启动（忽略快照）") { vm.launchLocalGame(game, resumeSnapshot: false) }
                Button("清除实时快照") { vm.clearSnapshot(for: game) }
            }
            Divider()
            Button("一键 WebP 视觉无损瘦身") { vm.slimGameWebP(game) }
            Button("剥离冗余引擎废壳") { vm.stripShellManual(game) }
            Menu("切换运行引擎") {
                ForEach(EngineOverride.allCases, id: \.self) { m in
                    Button(m.label) { vm.setEngineOverride(for: game, mode: m) }
                }
            }
            Button("重命名标题…") {
                vm.renameInputText = game.displayTitle
                vm.renameTargetGame = game
            }
            Button("导出/分享存档备份 (.zip)") { vm.shareSaveZip(gameID: game.id) }
            Divider()
            Button("归档腾空间 / 删除选项…", role: .destructive) { vm.requestDelete(entries: [game]) }
        }
    }
}

// MARK: - Tab 2: Remote LAN Zero-Download Play

struct IOSRemoteLANTab: View {
    @ObservedObject var vm: IOSFileBoxViewModel
    @ObservedObject private var browser: BonjourHostBrowser

    init(vm: IOSFileBoxViewModel) {
        self.vm = vm
        self.browser = vm.bonjourBrowser
    }

    private let columns = [GridItem(.adaptive(minimum: 250, maximum: 360), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("连接同一 Wi-Fi 下的 Mac 版 FileBox，0 下载流式直玩电脑书架大作，收起自动双向同步快照：")
                            .font(.caption).foregroundStyle(.secondary)

                        if !browser.discoveredHosts.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(browser.discoveredHosts) { host in
                                        Button("发现：\(host.name)") {
                                            vm.fetchRemoteCatalog(serverURL: host.urlString)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }

                        HStack {
                            TextField("http://192.168.1.x:8680", text: $vm.prefs.remoteServerURL)
                                .textFieldStyle(.roundedBorder)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .keyboardType(.URL)
                            Button("连接") { vm.fetchRemoteCatalog() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))

                    if vm.isLoadingRemote {
                        ProgressView("正在同步电脑书架…").frame(maxWidth: .infinity).padding(36)
                    } else {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(vm.remoteGames) { item in
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 12) {
                                        AsyncImage(url: URL(string: "\(vm.prefs.remoteServerURL)/api/remote/icon?id=\(item.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? item.id)")) { img in
                                            img.resizable().scaledToFill()
                                        } placeholder: {
                                            ZStack { Color.blue.opacity(0.18); Image(systemName: "cloud.fill").foregroundStyle(.blue) }
                                        }
                                        .frame(width: 50, height: 50).clipShape(RoundedRectangle(cornerRadius: 10))

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(item.title).font(.headline).lineLimit(1)
                                            Text("\(item.engineVersion.shortBadge) · \(item.formattedSize)")
                                                .font(.caption2).foregroundStyle(.secondary)
                                            if item.hasSnapshot {
                                                Text("⚡ 跨端快照可续玩").font(.caption2).foregroundStyle(.teal)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }

                                    Divider()

                                    HStack(spacing: 8) {
                                        if vm.hasLocalCopy(of: item) {
                                            Button {
                                                vm.syncRemoteSavesOnly(item)
                                            } label: {
                                                Label("已在本机·同步进度", systemImage: "arrow.triangle.2.circlepath")
                                                    .font(.caption.weight(.semibold))
                                            }
                                            .buttonStyle(.bordered)
                                            .tint(.green)
                                            .disabled(vm.isBusy)
                                        } else {
                                            Button {
                                                vm.fastTransferRemoteGame(item)
                                            } label: {
                                                Label("快传到本机", systemImage: "arrow.down.doc.fill")
                                                    .font(.caption.weight(.semibold))
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .tint(.indigo)
                                            .disabled(vm.isBusy)
                                        }

                                        Spacer()

                                        Button {
                                            vm.launchRemoteGame(item)
                                        } label: {
                                            Label(item.hasSnapshot ? "流式续玩" : "流式直玩", systemImage: "bolt.horizontal.fill")
                                                .font(.caption.weight(.semibold))
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.teal)
                                    }
                                }
                                .padding(12)
                                .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("局域网直玩")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { browser.startBrowsing() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .onAppear { browser.startBrowsing() }
        }
    }
}

// MARK: - Tab 3: Management List

struct IOSManagementListTab: View {
    @ObservedObject var vm: IOSFileBoxViewModel
    @State private var selectedIDs: Set<String> = []

    private static let df: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"; return f
    }()

    var body: some View {
        NavigationStack {
            List {
                ForEach(vm.allManagedEntries) { entry in
                    HStack(spacing: 12) {
                        Button {
                            if selectedIDs.contains(entry.id) { selectedIDs.remove(entry.id) }
                            else { selectedIDs.insert(entry.id) }
                        } label: {
                            Image(systemName: selectedIDs.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selectedIDs.contains(entry.id) ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(entry.displayTitle).font(.subheadline.weight(.semibold))
                                if entry.hasSnapshot {
                                    Text("⚡快照").font(.caption2).foregroundStyle(.teal)
                                }
                            }
                            Text("\(entry.sourceLabel) · 运行 \(entry.launchCount) 次 · \(entry.formattedGameSize)")
                                .font(.caption2).foregroundStyle(.secondary)
                            Text(entry.extractedRootURL.path)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            vm.requestDelete(entries: [entry])
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if !vm.prefs.ignoredSourcePaths.isEmpty {
                    Section {
                        Button("重新扫描恢复 \(vm.prefs.ignoredSourcePaths.count) 个仅移出列表的本地目录") {
                            vm.restoreIgnoredFolders()
                        }
                        .font(.footnote)
                    }
                }
            }
            .navigationTitle("解压与启动记录")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !selectedIDs.isEmpty {
                        Button("批量处理 (\(selectedIDs.count))", role: .destructive) {
                            let targets = vm.allManagedEntries.filter { selectedIDs.contains($0.id) }
                            vm.requestDelete(entries: targets)
                            selectedIDs.removeAll()
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Tab 4: Wi-Fi Transfer, USB Drive & Settings

struct IOSSettingsAndWiFiTab: View {
    @ObservedObject var vm: IOSFileBoxViewModel
    @ObservedObject private var server: WiFiTransferServer
    @State private var newPW = ""

    init(vm: IOSFileBoxViewModel) {
        self.vm = vm
        self.server = vm.wifiServer
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("局域网 Wi-Fi 网页传包") {
                    Toggle("开启局域网网页上传服务", isOn: Binding(
                        get: { server.isRunning },
                        set: { on in on ? server.start() : server.stop() }
                    ))
                    if server.isRunning {
                        HStack {
                            Text(server.serverURLString)
                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                            Spacer()
                            Button("复制") {
                                UIPasteboard.general.string = server.serverURLString
                                vm.showToast("已复制地址")
                            }
                        }
                        if let st = server.activeUploadStatus {
                            Text(st).font(.caption).foregroundStyle(.blue)
                        }
                    }
                }

                Section("空间扩容与外接 Type-C U盘") {
                    Toggle("解压时自动剥离无用外壳 (.exe / Windows 库)", isOn: $vm.prefs.stripRedundantShellOnExtract)
                        .onChange(of: vm.prefs.stripRedundantShellOnExtract) { _ in vm.savePreferences() }

                    if let usb = vm.prefs.externalUSBDisplayName {
                        HStack {
                            Text("外置游戏库：\(usb)")
                            Spacer()
                            Button("切回本机存储", role: .destructive) { vm.unbindExternalDrive() }
                        }
                    } else {
                        Button("绑定外接 Type-C U盘 / 移动硬盘为默认游戏库…") {
                            vm.activePickerMode = .bindExternalUSBDrive
                        }
                    }

                    Picker("局域网直玩滚动缓存上限", selection: $vm.prefs.remoteCacheLimitMB) {
                        Text("256 MB").tag(256)
                        Text("512 MB").tag(512)
                        Text("1024 MB").tag(1024)
                    }
                    .onChange(of: vm.prefs.remoteCacheLimitMB) { _ in vm.savePreferences() }
                }

                Section("隐私、防社死与触控") {
                    Toggle("遵循手机侧边静音模式（静音不外放、耳机正常响）", isOn: $vm.prefs.respectSilentSwitch)
                        .onChange(of: vm.prefs.respectSilentSwitch) { _ in vm.savePreferences() }
                    Toggle("游戏内显示智能边界感知悬浮球", isOn: $vm.prefs.showFloatingBall)
                        .onChange(of: vm.prefs.showFloatingBall) { _ in vm.savePreferences() }
                    Toggle("多任务后台自动毛玻璃遮罩", isOn: $vm.prefs.privacyBlurOnInactive)
                        .onChange(of: vm.prefs.privacyBlurOnInactive) { _ in vm.savePreferences() }
                    Toggle("启动要求 Face ID / 锁屏密码解锁", isOn: $vm.prefs.appLockEnabled)
                        .onChange(of: vm.prefs.appLockEnabled) { _ in vm.savePreferences() }
                }

                Section("常用解压密码记忆本（自动静默试密）") {
                    HStack {
                        TextField("添加常用密码（如 https://t.me/xxx）", text: $newPW)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                        Button("添加") {
                            guard !newPW.isEmpty else { return }
                            vm.rememberPassword(newPW)
                            newPW = ""
                        }
                    }
                    ForEach(vm.prefs.savedPasswords, id: \.self) { pw in
                        HStack {
                            Text(pw).font(.system(.caption, design: .monospaced))
                            Spacer()
                            Button(role: .destructive) { vm.removeSavedPassword(pw) } label: {
                                Image(systemName: "trash").font(.caption)
                            }
                        }
                    }
                }
            }
            .navigationTitle("传包与设置")
        }
    }
}

// MARK: - Sheets & UIKit Wrappers

struct IOSPasswordSheet: View {
    @ObservedObject var vm: IOSFileBoxViewModel
    let group: ArchiveGroup

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("\(group.baseTitle) (\(group.kind.rawValue) · \(group.formattedSize))")
                        .font(.subheadline)
                    if let err = vm.passwordErrorMessage {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }
                    TextField("输入解压密码", text: $vm.passwordInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                }
                if !vm.prefs.savedPasswords.isEmpty {
                    Section("历史常用密码（点选直接解压）") {
                        ForEach(vm.prefs.savedPasswords, id: \.self) { pw in
                            Button(pw) {
                                vm.passwordInput = pw
                                vm.submitPasswordAndExtract()
                            }
                        }
                    }
                }
            }
            .navigationTitle("输入解压密码")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { vm.cancelPasswordPrompt() } }
                ToolbarItem(placement: .confirmationAction) { Button("解压") { vm.submitPasswordAndExtract() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct IOSDeleteChoiceSheet: View {
    @ObservedObject var vm: IOSFileBoxViewModel
    let context: DeletePromptContext
    @State private var alsoDeleteSaves = false

    var body: some View {
        NavigationStack {
            List {
                Section("关联的解压源文件夹") {
                    ForEach(context.entries) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.displayTitle).font(.subheadline.weight(.semibold))
                            Text("\(item.extractedRootURL.path) (\(item.formattedGameSize))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }

                if context.anySourceExists {
                    Section {
                        Toggle("彻底删除源文件时，一并清空独立存档与快照", isOn: $alsoDeleteSaves)
                    }
                }

                Section("请选择处理方式") {
                    Button {
                        vm.performDeleteListOnly(context: context)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("仅删除列表记录（保留源文件夹）").font(.subheadline.weight(.semibold))
                            Text("只从列表中移除，存储空间内的解压文件夹与存档原封不动").font(.caption2).foregroundStyle(.secondary)
                        }
                    }

                    if context.anySourceExists {
                        Button {
                            vm.performArchiveKeepSnapshot(context: context)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("归档腾空间（释放 \(context.formattedTotalSourceSize)，保留卡片与实时快照）")
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(.purple)
                                Text("删掉游戏本体腾空间，保留封面、存档和 ⚡ 快照，日后重导或局域网直玩无缝接续")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }

                        Button(role: .destructive) {
                            vm.performDeleteWithSource(context: context, alsoDeleteSaves: alsoDeleteSaves)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("删除列表记录 + 源文件（整个解压文件夹，释放 \(context.formattedTotalSourceSize)）")
                                    .font(.subheadline.weight(.semibold))
                                Text(alsoDeleteSaves ? "同时删除独立存档" : "保留独立存档").font(.caption2)
                            }
                        }
                    }
                }
            }
            .navigationTitle("删除或归档")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { vm.deletePromptContext = nil } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct IOSDocumentPicker: UIViewControllerRepresentable {
    let mode: PickerMode
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = (mode == .importArchiveFiles) ? [.item, .data, .archive] : [.folder]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        picker.allowsMultipleSelection = (mode == .importArchiveFiles)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

struct IOSShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
