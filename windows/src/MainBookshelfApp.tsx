import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWebviewWindow } from "@tauri-apps/api/webviewWindow";
import {
  Archive,
  ArchiveRestore,
  Bolt,
  Check,
  CheckSquare,
  Cloud,
  Copy,
  Download,
  ExternalLink,
  EyeOff,
  FileArchive,
  FolderInput,
  FolderOpen,
  Gamepad2,
  HardDrive,
  KeyRound,
  LayoutGrid,
  ListChecks,
  Lock,
  MoreHorizontal,
  Play,
  Plus,
  Radio,
  RefreshCw,
  Search,
  Settings,
  ShieldAlert,
  Sparkles,
  Square,
  Trash2,
  Wifi,
  X,
} from "lucide-react";
import {
  type AppPreferences,
  type AppSnapshotDto,
  type ArchiveGroup,
  type CleanupArchiveEvent,
  type EngineOverride,
  type GameEntry,
  type PasswordPromptEvent,
  type RemoteGameItem,
  formatByteSize,
} from "./types";

type MainTab = "bookshelf" | "remoteLAN" | "management";
type ManageFilter = "all" | "launched" | "archived" | "missingSource";

interface ContextMenuState {
  game: GameEntry;
  x: number;
  y: number;
}

export const MainBookshelfApp: React.FC = () => {
  const [snap, setSnap] = useState<AppSnapshotDto | null>(null);
  const [activeTab, setActiveTab] = useState<MainTab>("bookshelf");
  const [searchQuery, setSearchQuery] = useState("");
  const [manageFilter, setManageFilter] = useState<ManageFilter>("all");
  const [selectedIds, setSelectedIds] = useState<Set<string>>(new Set());

  // LAN Remote Play state
  const [remoteUrlInput, setRemoteUrlInput] = useState("");
  const [remoteGames, setRemoteGames] = useState<RemoteGameItem[]>([]);
  const [isLoadingRemote, setIsLoadingRemote] = useState(false);

  // Drag & Drop state
  const [isDragOver, setIsDragOver] = useState(false);

  // Privacy & Lock state
  const [isWindowInactive, setIsWindowInactive] = useState(false);
  const [isLocked, setIsLocked] = useState(false);
  const [lockInitialized, setLockInitialized] = useState(false);
  const [pinInput, setPinInput] = useState("");
  const [lockError, setLockError] = useState<string | null>(null);

  // Modals & Popups
  const [ctxMenu, setCtxMenu] = useState<ContextMenuState | null>(null);
  const [showWiFiModal, setShowWiFiModal] = useState(false);
  const [showSettingsModal, setShowSettingsModal] = useState(false);
  const [deleteTargets, setDeleteTargets] = useState<GameEntry[] | null>(null);
  const [alsoDeleteSaves, setAlsoDeleteSaves] = useState(false);
  const [renameGameTarget, setRenameGameTarget] = useState<GameEntry | null>(null);
  const [renameText, setRenameText] = useState("");

  const [pwPrompt, setPwPrompt] = useState<PasswordPromptEvent | null>(null);
  const [pwInput, setPwInput] = useState("");
  const [cleanupArchive, setCleanupArchive] = useState<ArchiveGroup | null>(null);

  // Toast & Alert
  const [toast, setToast] = useState<string | null>(null);
  const [errorAlert, setErrorAlert] = useState<string | null>(null);
  const toastTimerRef = useRef<number | null>(null);

  const showToastMsg = useCallback((msg: string) => {
    setToast(msg);
    if (toastTimerRef.current) window.clearTimeout(toastTimerRef.current);
    toastTimerRef.current = window.setTimeout(() => setToast(null), 3400);
  }, []);

  const loadSnapshot = useCallback(async () => {
    try {
      const data = await invoke<AppSnapshotDto>("get_app_snapshot");
      setSnap(data);
      setRemoteUrlInput((prev) => (prev ? prev : data.prefs.remoteServerUrl || ""));
      if (!lockInitialized) {
        setLockInitialized(true);
        if (data.prefs.appLockEnabled) {
          setIsLocked(true);
        }
      }
    } catch (e) {
      setErrorAlert(String(e));
    }
  }, [lockInitialized]);

  useEffect(() => {
    loadSnapshot();

    const unlisteners: Array<Promise<() => void>> = [];
    unlisteners.push(
      listen("filebox://state-updated", () => {
        loadSnapshot();
      })
    );
    unlisteners.push(
      listen<string>("filebox://toast", (ev) => {
        showToastMsg(ev.payload);
      })
    );
    unlisteners.push(
      listen<string>("filebox://error", (ev) => {
        setErrorAlert(ev.payload);
      })
    );
    unlisteners.push(
      listen<PasswordPromptEvent>("filebox://password-prompt", (ev) => {
        setPwPrompt(ev.payload);
        setPwInput("");
      })
    );
    unlisteners.push(
      listen<CleanupArchiveEvent>("filebox://cleanup-archive", (ev) => {
        setCleanupArchive(ev.payload.group);
      })
    );

    const win = getCurrentWebviewWindow();
    unlisteners.push(
      win.onDragDropEvent((ev) => {
        if (ev.payload.type === "enter" || ev.payload.type === "over") {
          setIsDragOver(true);
        } else if (ev.payload.type === "leave") {
          setIsDragOver(false);
        } else if (ev.payload.type === "drop") {
          setIsDragOver(false);
          if (ev.payload.paths && ev.payload.paths.length > 0) {
            invoke("import_external_paths", { paths: ev.payload.paths }).catch((err) =>
              setErrorAlert(String(err))
            );
          }
        }
      })
    );

    const onBlur = () => setIsWindowInactive(true);
    const onFocus = () => {
      setIsWindowInactive(false);
      invoke("refresh_all").catch(() => {});
    };
    const onGlobalClick = () => setCtxMenu(null);

    window.addEventListener("blur", onBlur);
    window.addEventListener("focus", onFocus);
    window.addEventListener("click", onGlobalClick);

    return () => {
      unlisteners.forEach((p) => p.then((fn) => fn()));
      window.removeEventListener("blur", onBlur);
      window.removeEventListener("focus", onFocus);
      window.removeEventListener("click", onGlobalClick);
    };
  }, [loadSnapshot, showToastMsg]);

  const filteredBookshelf = useMemo(() => {
    if (!snap) return [];
    const q = searchQuery.trim().toLowerCase();
    if (!q) return snap.games;
    return snap.games.filter(
      (g) =>
        g.displayTitle.toLowerCase().includes(q) ||
        g.id.toLowerCase().includes(q) ||
        g.sourceLabel.toLowerCase().includes(q)
    );
  }, [snap, searchQuery]);

  const filteredManaged = useMemo(() => {
    if (!snap) return [];
    const q = searchQuery.trim().toLowerCase();
    return snap.allManagedEntries.filter((item) => {
      const matchQ =
        !q ||
        item.displayTitle.toLowerCase().includes(q) ||
        item.sourceLabel.toLowerCase().includes(q) ||
        item.extractedRootPath.toLowerCase().includes(q);
      if (!matchQ) return false;
      switch (manageFilter) {
        case "launched":
          return item.launchCount > 0 || item.lastPlayedAt !== null;
        case "archived":
          return item.isArchived;
        case "missingSource":
          return !item.sourceExists;
        default:
          return true;
      }
    });
  }, [snap, searchQuery, manageFilter]);

  const handleLaunchGame = async (game: GameEntry, resumeSnapshot = true) => {
    try {
      await invoke("launch_game", { gameId: game.id, resumeSnapshot });
    } catch (e) {
      setErrorAlert(String(e));
    }
  };

  const handleConnectRemote = async (overrideUrl?: string) => {
    const targetUrl = (overrideUrl ?? remoteUrlInput).trim();
    if (!targetUrl) return;
    if (overrideUrl) setRemoteUrlInput(overrideUrl);
    setIsLoadingRemote(true);
    try {
      const items = await invoke<RemoteGameItem[]>("fetch_remote_games", {
        serverUrl: targetUrl,
      });
      setRemoteGames(items);
    } catch (e) {
      setErrorAlert(String(e));
    } finally {
      setIsLoadingRemote(false);
    }
  };

  const openContextMenu = (e: React.MouseEvent, game: GameEntry) => {
    e.preventDefault();
    e.stopPropagation();
    const x = Math.min(e.clientX, window.innerWidth - 260);
    const y = Math.min(e.clientY, window.innerHeight - 360);
    setCtxMenu({ game, x, y });
  };

  const updatePrefs = async (next: AppPreferences) => {
    if (snap) {
      setSnap({ ...snap, prefs: next });
    }
    await invoke("update_preferences", { prefs: next });
  };

  if (!snap) {
    return (
      <div className="w-screen h-screen flex items-center justify-center bg-[#0f1117] text-slate-400 text-sm">
        正在加载 FileBox 游戏容器…
      </div>
    );
  }

  const deleteTotalBytes = (() => {
    if (!deleteTargets) return 0;
    const seen = new Set<string>();
    let sum = 0;
    for (const t of deleteTargets) {
      if (t.sourceExists) {
        const k = t.extractedRootPath.toLowerCase();
        if (!seen.has(k)) {
          seen.add(k);
          sum += t.gameBytes;
        }
      }
    }
    return sum;
  })();
  const anyDeleteSourceExists = deleteTargets?.some((t) => t.sourceExists) ?? false;

  return (
    <div className="w-screen h-screen flex flex-col bg-[#0f1117] text-slate-100 select-none overflow-hidden relative">
      {/* Top Header Toolbar */}
      <header className="h-14 px-5 border-b border-white/10 bg-[#141720]/90 backdrop-blur-md flex items-center justify-between gap-3 shrink-0">
        {/* Segmented View Tabs */}
        <div className="flex items-center bg-[#0b0d12] p-1 rounded-xl border border-white/10">
          <TabBtn
            active={activeTab === "bookshelf"}
            onClick={() => setActiveTab("bookshelf")}
            icon={<LayoutGrid className="w-3.5 h-3.5" />}
            label={`游戏书架 (${snap.games.length})`}
          />
          <TabBtn
            active={activeTab === "remoteLAN"}
            onClick={() => {
              setActiveTab("remoteLAN");
              invoke("scan_lan_hosts").catch(() => {});
            }}
            icon={<Radio className="w-3.5 h-3.5" />}
            label="局域网直玩"
          />
          <TabBtn
            active={activeTab === "management"}
            onClick={() => setActiveTab("management")}
            icon={<ListChecks className="w-3.5 h-3.5" />}
            label={`管理列表 (${snap.allManagedEntries.length})`}
          />
        </div>

        {/* Search Input */}
        <div className="relative flex-1 max-w-xs">
          <Search className="w-3.5 h-3.5 text-slate-400 absolute left-3 top-1/2 -translate-y-1/2" />
          <input
            type="text"
            value={searchQuery}
            onChange={(e) => setSearchQuery(e.target.value)}
            placeholder="搜索游戏标题、来源或路径…"
            className="w-full pl-8 pr-7 py-1.5 rounded-lg bg-[#0b0d12] border border-white/10 text-xs text-slate-100 placeholder-slate-500 focus:outline-none focus:border-indigo-500/70"
          />
          {searchQuery && (
            <button
              type="button"
              onClick={() => setSearchQuery("")}
              className="absolute right-2 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-300"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          )}
        </div>

        {/* Action Buttons */}
        <div className="flex items-center gap-1.5">
          <button
            type="button"
            onClick={() => invoke("pick_and_import_files")}
            className="px-2.5 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-medium flex items-center gap-1.5 transition cursor-pointer"
            title="导入压缩包 / 多卷分卷 / 伪装后缀包"
          >
            <Plus className="w-3.5 h-3.5" />
            <span>导入压缩包</span>
          </button>

          <button
            type="button"
            onClick={() => invoke("pick_and_import_folder")}
            className="px-2.5 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-slate-200 text-xs flex items-center gap-1.5 transition cursor-pointer"
            title="直接导入已解压的游戏文件夹"
          >
            <FolderInput className="w-3.5 h-3.5 text-indigo-300" />
            <span>导入目录</span>
          </button>

          <button
            type="button"
            onClick={async () => {
              setShowWiFiModal(true);
              if (!snap.wifiStatus.isRunning) {
                try {
                  await invoke("toggle_wifi_server", { enable: true });
                } catch (e) {
                  setErrorAlert(String(e));
                }
              }
            }}
            className={`px-2.5 py-1.5 rounded-lg border text-xs flex items-center gap-1.5 transition cursor-pointer ${
              snap.wifiStatus.isRunning
                ? "bg-teal-500/15 border-teal-400/40 text-teal-300"
                : "bg-white/5 hover:bg-white/10 border-white/10 text-slate-200"
            }`}
          >
            <Wifi className="w-3.5 h-3.5" />
            <span>{snap.wifiStatus.isRunning ? "局域网已开" : "传包/共享"}</span>
          </button>

          <button
            type="button"
            onClick={() =>
              invoke("open_in_explorer", {
                path: snap.currentGamesLibraryDir,
                selectItem: false,
              })
            }
            title={`打开当前游戏库目录：${snap.currentGamesLibraryDir}`}
            className="p-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-slate-300 transition cursor-pointer"
          >
            <HardDrive className="w-4 h-4" />
          </button>

          <button
            type="button"
            onClick={() => invoke("refresh_all")}
            title="刷新列表"
            className="p-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-slate-300 transition cursor-pointer"
          >
            <RefreshCw className="w-4 h-4" />
          </button>

          <button
            type="button"
            onClick={() => setShowSettingsModal(true)}
            title="设置、老板键与密码记忆本"
            className="p-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-slate-300 transition cursor-pointer"
          >
            <Settings className="w-4 h-4" />
          </button>
        </div>
      </header>

      {/* Top Running Game & Extraction Progress Banners */}
      {(snap.activeSession || snap.isExtracting) && (
        <div className="px-5 pt-3 space-y-2.5 shrink-0">
          {snap.activeSession && (
            <div className="px-4 py-2.5 rounded-xl bg-emerald-500/10 border border-emerald-500/25 flex items-center justify-between gap-4">
              <div className="flex items-center gap-3 min-w-0">
                <Gamepad2 className="w-5 h-5 text-emerald-400 shrink-0" />
                <div className="min-w-0">
                  <div className="text-sm font-semibold text-emerald-200 truncate">
                    正在运行：{snap.activeSession.gameTitle}
                  </div>
                  <div className="text-[11px] text-slate-400 truncate">
                    引擎：{snap.activeSession.engineVersion} · 点击其他游戏可自动保存实时快照并无缝热切换
                    {snap.prefs.bossKeyEnabled
                      ? ` · 老板键 [${snap.prefs.bossKeyShortcut}] 一键隐身静音`
                      : ""}
                  </div>
                </div>
              </div>
              <div className="flex items-center gap-2 shrink-0">
                <button
                  type="button"
                  onClick={() => invoke("send_session_command", { cmd: "ACTIVATE" })}
                  className="px-3 py-1.5 rounded-lg bg-white/10 hover:bg-white/15 text-xs font-medium transition cursor-pointer"
                >
                  切至前台
                </button>
                <button
                  type="button"
                  onClick={() => invoke("send_session_command", { cmd: "SNAPSHOT_QUIT" })}
                  className="px-3 py-1.5 rounded-lg bg-teal-600 hover:bg-teal-500 text-white text-xs font-semibold transition cursor-pointer"
                >
                  挂起收起（自动存快照）
                </button>
              </div>
            </div>
          )}

          {snap.isExtracting && (
            <div className="px-4 py-3 rounded-xl bg-indigo-500/10 border border-indigo-500/25 space-y-2">
              <div className="flex items-center justify-between gap-3">
                <div className="flex items-center gap-2 text-xs font-medium text-indigo-200 truncate">
                  <RefreshCw className="w-3.5 h-3.5 animate-spin text-indigo-400 shrink-0" />
                  <span className="truncate">{snap.extractionStatus}</span>
                </div>
                <button
                  type="button"
                  onClick={() => invoke("cancel_active_task")}
                  className="px-2.5 py-1 rounded-md bg-white/10 hover:bg-white/15 text-xs text-slate-200 shrink-0 cursor-pointer"
                >
                  取消
                </button>
              </div>
              <div className="w-full h-1.5 rounded-full bg-white/10 overflow-hidden">
                <div
                  className="h-full bg-gradient-to-r from-indigo-500 to-teal-400 transition-all duration-150"
                  style={{
                    width: `${Math.round(Math.min(100, Math.max(2, snap.extractionProgress * 100)))}%`,
                  }}
                />
              </div>
            </div>
          )}
        </div>
      )}

      {/* Main Content Body */}
      <main className="flex-1 overflow-y-auto px-5 py-4">
        {activeTab === "bookshelf" && (
          <div className="space-y-6">
            {/* Pending Archives in Imports/ */}
            {snap.pendingArchives.length > 0 && (
              <section className="p-4 rounded-2xl bg-[#161923] border border-white/8 space-y-3">
                <div className="flex items-center justify-between">
                  <div className="flex items-center gap-2 text-sm font-semibold text-amber-300">
                    <FileArchive className="w-4 h-4" />
                    <span>待解压压缩包 (Imports 共享目录 · {snap.pendingArchives.length})</span>
                  </div>
                  <button
                    type="button"
                    onClick={() =>
                      invoke("open_in_explorer", {
                        path: snap.importsDir,
                        selectItem: false,
                      })
                    }
                    className="text-xs text-indigo-400 hover:text-indigo-300 cursor-pointer"
                  >
                    打开 Imports 目录
                  </button>
                </div>

                <div className="space-y-2">
                  {snap.pendingArchives.map((grp) => (
                    <div
                      key={grp.id}
                      className="px-3.5 py-2.5 rounded-xl bg-black/25 border border-white/5 flex items-center justify-between gap-3"
                    >
                      <div className="min-w-0 space-y-0.5">
                        <div className="flex items-center gap-2 flex-wrap">
                          <span className="text-sm font-medium text-slate-100 truncate">
                            {grp.baseTitle}
                          </span>
                          <span className="px-2 py-0.5 rounded-full text-[10px] font-bold bg-amber-500/20 text-amber-300">
                            {grp.kind}
                          </span>
                          {grp.isMultiVolume && (
                            <span className="px-2 py-0.5 rounded-full text-[10px] font-medium bg-blue-500/20 text-blue-300">
                              共 {grp.volumePaths.length} 卷
                            </span>
                          )}
                          {grp.isDisguised && (
                            <span className="px-2 py-0.5 rounded-full text-[10px] font-medium bg-purple-500/20 text-purple-300">
                              伪装后缀已识别
                            </span>
                          )}
                        </div>
                        {grp.missingVolumeNames.length > 0 ? (
                          <div className="text-xs text-rose-400">
                            缺少分卷：{grp.missingVolumeNames.join(", ")}
                          </div>
                        ) : (
                          <div className="text-xs text-slate-400">总大小：{grp.formattedSize}</div>
                        )}
                      </div>

                      <div className="flex items-center gap-2 shrink-0">
                        <button
                          type="button"
                          disabled={grp.missingVolumeNames.length > 0 || snap.isExtracting}
                          onClick={() =>
                            invoke("start_pending_extraction", { groupId: grp.id })
                          }
                          className="px-3 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 disabled:opacity-40 text-white text-xs font-medium cursor-pointer"
                        >
                          解压导入
                        </button>
                        <button
                          type="button"
                          onClick={() =>
                            invoke("trash_archive_group", {
                              volumePaths: grp.volumePaths,
                              formattedSize: grp.formattedSize,
                            })
                          }
                          title="移至回收站"
                          className="p-1.5 rounded-lg hover:bg-rose-500/15 text-slate-400 hover:text-rose-400 cursor-pointer"
                        >
                          <Trash2 className="w-4 h-4" />
                        </button>
                      </div>
                    </div>
                  ))}
                </div>
              </section>
            )}

            {/* Local Playable Bookshelf */}
            <section className="space-y-3">
              <div className="flex items-center justify-between gap-4">
                <div className="flex items-center gap-2 text-sm font-semibold text-slate-200">
                  <LayoutGrid className="w-4 h-4 text-indigo-400" />
                  <span>本地游戏书架 ({filteredBookshelf.length})</span>
                </div>
                <div className="text-[11px] text-slate-500 font-mono truncate max-w-md">
                  当前库位置：{snap.currentGamesLibraryDir}
                </div>
              </div>

              {filteredBookshelf.length === 0 ? (
                <div className="py-16 px-6 rounded-2xl border-2 border-dashed border-white/10 bg-white/[0.015] flex flex-col items-center justify-center text-center gap-3">
                  <FolderOpen className="w-10 h-10 text-slate-500" />
                  <div className="text-base font-semibold text-slate-200">书架暂无游戏</div>
                  <p className="text-xs text-slate-400 max-w-lg leading-relaxed">
                    支持直接将 <span className="text-slate-200">.zip / .rar / .7z / 多卷分卷 / 伪装后缀包</span> 或已解压文件夹拖入窗口 · 自动密码本解锁 · 自动剥离冗余废壳 · 一键 WebP 瘦身 · 局域网免下载跨端直玩
                  </p>
                  <div className="flex items-center gap-2.5 mt-1">
                    <button
                      type="button"
                      onClick={() => invoke("pick_and_import_files")}
                      className="px-4 py-2 rounded-xl bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-semibold cursor-pointer"
                    >
                      选择压缩包导入…
                    </button>
                    <button
                      type="button"
                      onClick={() => invoke("pick_and_import_folder")}
                      className="px-4 py-2 rounded-xl bg-white/8 hover:bg-white/12 text-slate-200 text-xs font-medium cursor-pointer"
                    >
                      选择游戏文件夹…
                    </button>
                  </div>
                </div>
              ) : (
                <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4 gap-4">
                  {filteredBookshelf.map((game) => {
                    const isRunning = snap.activeSession?.gameId === game.id;
                    return (
                      <div
                        key={game.id}
                        onContextMenu={(e) => openContextMenu(e, game)}
                        title={`来源：${game.sourceLabel}\n识别依据：${game.detectionReason}`}
                        className="p-3.5 rounded-2xl bg-[#161923] hover:bg-[#1a1e2b] border border-white/8 hover:border-white/15 shadow-sm flex flex-col justify-between gap-3 transition group"
                      >
                        <div className="flex items-start gap-3">
                          <div className="w-14 h-14 rounded-xl overflow-hidden bg-gradient-to-br from-indigo-600/60 to-teal-600/50 shrink-0 flex items-center justify-center border border-white/10">
                            {game.iconDataUrl ? (
                              <img
                                src={game.iconDataUrl}
                                alt={game.displayTitle}
                                className="w-full h-full object-cover"
                              />
                            ) : (
                              <Sparkles className="w-6 h-6 text-white/80" />
                            )}
                          </div>

                          <div className="min-w-0 flex-1 space-y-1.5">
                            <div className="flex items-start justify-between gap-1">
                              <h3 className="text-sm font-semibold text-slate-100 line-clamp-2 leading-snug">
                                {game.displayTitle}
                              </h3>
                              <button
                                type="button"
                                onClick={(e) => openContextMenu(e, game)}
                                className="p-1 rounded-md text-slate-400 hover:text-white hover:bg-white/10 shrink-0 cursor-pointer"
                                title="更多操作"
                              >
                                <MoreHorizontal className="w-4 h-4" />
                              </button>
                            </div>

                            <div className="flex items-center gap-1.5 flex-wrap">
                              <span
                                className={`px-2 py-0.5 rounded-full text-[10px] font-semibold ${
                                  game.effectiveEngine.includes("8")
                                    ? "bg-blue-500/15 text-blue-300"
                                    : "bg-amber-500/15 text-amber-300"
                                }`}
                              >
                                {game.effectiveEngineBadge}
                              </span>
                              {game.hasSnapshot ? (
                                <span className="px-2 py-0.5 rounded-full text-[10px] font-semibold bg-teal-500/15 text-teal-300">
                                  ⚡ 快照待续
                                </span>
                              ) : (
                                game.launchCount > 0 && (
                                  <span className="text-[10px] text-slate-500">
                                    运行 {game.launchCount} 次
                                  </span>
                                )
                              )}
                            </div>
                          </div>
                        </div>

                        <div className="pt-2.5 border-t border-white/6 flex items-center justify-between gap-2">
                          <div className="text-[11px] space-y-0.5">
                            <div className="text-slate-400">体积：{game.formattedGameSize}</div>
                            <div
                              className={
                                game.saveBytes > 0 ? "text-emerald-400" : "text-slate-500"
                              }
                            >
                              存档：{game.formattedSaveSize}
                            </div>
                          </div>

                          <div className="flex items-center gap-1.5">
                            <button
                              type="button"
                              onClick={() => {
                                setAlsoDeleteSaves(false);
                                setDeleteTargets([game]);
                              }}
                              title="归档腾空间 / 删除选项…"
                              className="p-2 rounded-lg bg-white/5 hover:bg-rose-500/15 text-slate-400 hover:text-rose-300 transition cursor-pointer"
                            >
                              <Trash2 className="w-3.5 h-3.5" />
                            </button>

                            <button
                              type="button"
                              onClick={() => handleLaunchGame(game, true)}
                              className={`px-3.5 py-1.5 rounded-lg text-xs font-semibold flex items-center gap-1.5 transition cursor-pointer ${
                                isRunning
                                  ? "bg-emerald-600 hover:bg-emerald-500 text-white"
                                  : game.hasSnapshot
                                  ? "bg-teal-600 hover:bg-teal-500 text-white"
                                  : "bg-indigo-600 hover:bg-indigo-500 text-white"
                              }`}
                            >
                              {game.hasSnapshot ? (
                                <Bolt className="w-3.5 h-3.5" />
                              ) : (
                                <Play className="w-3.5 h-3.5" />
                              )}
                              <span>
                                {isRunning ? "运行中" : game.hasSnapshot ? "继续" : "启动"}
                              </span>
                            </button>
                          </div>
                        </div>
                      </div>
                    );
                  })}
                </div>
              )}
            </section>

            {/* Archived Shelf (Body removed to save GBs, cover + saves + instant snapshot preserved!) */}
            {snap.archivedGames.length > 0 && (
              <section className="space-y-3 pt-2">
                <div className="flex items-center gap-2 text-xs font-semibold text-slate-400">
                  <Archive className="w-4 h-4 text-purple-400" />
                  <span>
                    已归档暂存（已释放本体空间 · 封面、独立存档与 ⚡ 实时快照完好保留，重新导包自动续玩）
                  </span>
                </div>
                <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4 gap-3">
                  {snap.archivedGames.map((arc) => (
                    <div
                      key={arc.id}
                      className="p-3 rounded-xl bg-[#141720]/80 border border-white/6 flex items-center justify-between gap-3"
                    >
                      <div className="flex items-center gap-3 min-w-0">
                        <div className="w-11 h-11 rounded-lg overflow-hidden bg-slate-800 shrink-0 flex items-center justify-center grayscale opacity-80">
                          {arc.iconDataUrl ? (
                            <img
                              src={arc.iconDataUrl}
                              alt={arc.displayTitle}
                              className="w-full h-full object-cover"
                            />
                          ) : (
                            <Archive className="w-5 h-5 text-slate-400" />
                          )}
                        </div>
                        <div className="min-w-0 space-y-0.5">
                          <div className="text-xs font-semibold text-slate-200 truncate">
                            {arc.displayTitle}
                          </div>
                          <div className="flex items-center gap-2 text-[11px]">
                            {arc.hasSnapshot && (
                              <span className="text-teal-400 font-medium">⚡ 快照已保留</span>
                            )}
                            <span className="text-slate-500">存档：{arc.formattedSaveSize}</span>
                          </div>
                        </div>
                      </div>
                      <div className="flex items-center gap-1 shrink-0">
                        <button
                          type="button"
                          onClick={() => invoke("export_saves_backup", { gameId: arc.id })}
                          title="导出存档备份 (.zip)"
                          className="p-1.5 rounded-lg hover:bg-white/10 text-slate-400 hover:text-slate-200 cursor-pointer"
                        >
                          <Download className="w-3.5 h-3.5" />
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            setAlsoDeleteSaves(false);
                            setDeleteTargets([arc]);
                          }}
                          title="移除归档记录"
                          className="p-1.5 rounded-lg hover:bg-rose-500/15 text-slate-400 hover:text-rose-400 cursor-pointer"
                        >
                          <Trash2 className="w-3.5 h-3.5" />
                        </button>
                      </div>
                    </div>
                  ))}
                </div>
              </section>
            )}

            {/* Orphan Saves */}
            {snap.orphanSaves.length > 0 && (
              <section className="space-y-2.5 pt-2">
                <div className="text-xs font-semibold text-slate-400">其他保留的独立存档</div>
                <div className="space-y-2">
                  {snap.orphanSaves.map((orph) => (
                    <div
                      key={orph.id}
                      className="px-3.5 py-2 rounded-xl bg-[#141720] border border-white/6 flex items-center justify-between"
                    >
                      <div className="flex items-center gap-2.5 text-xs">
                        <FileArchive className="w-4 h-4 text-blue-400" />
                        <span className="font-medium text-slate-200">{orph.id}</span>
                        <span className="text-slate-500">{orph.formattedSize}</span>
                      </div>
                      <div className="flex items-center gap-2">
                        <button
                          type="button"
                          onClick={() => invoke("export_saves_backup", { gameId: orph.id })}
                          className="px-2.5 py-1 rounded-md bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
                        >
                          导出备份
                        </button>
                        <button
                          type="button"
                          onClick={() =>
                            invoke("delete_orphan_save", { savePath: orph.savePath })
                          }
                          className="p-1.5 rounded-md hover:bg-rose-500/15 text-slate-400 hover:text-rose-400 cursor-pointer"
                        >
                          <Trash2 className="w-3.5 h-3.5" />
                        </button>
                      </div>
                    </div>
                  ))}
                </div>
              </section>
            )}
          </div>
        )}

        {/* TAB 2: Remote LAN Zero-Download Streaming & Fast Transfer */}
        {activeTab === "remoteLAN" && (
          <div className="space-y-5">
            <div className="p-4 rounded-2xl bg-[#161923] border border-white/8 space-y-3">
              <div className="flex items-center justify-between gap-4">
                <div className="flex items-center gap-2 text-sm font-semibold text-slate-100">
                  <Radio className="w-4 h-4 text-teal-400" />
                  <span>
                    连接局域网 FileBox 主机（免下载整包 · HTTP Range 按需流式直玩 + 双向同步快照）
                  </span>
                </div>
                <button
                  type="button"
                  onClick={() => invoke("scan_lan_hosts")}
                  className="px-3 py-1 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
                >
                  扫描局域网主机
                </button>
              </div>

              {snap.discoveredHosts.length > 0 && (
                <div className="flex items-center gap-2 flex-wrap">
                  <span className="text-xs text-slate-400">自动发现主机：</span>
                  {snap.discoveredHosts.map((h) => (
                    <button
                      key={h.id}
                      type="button"
                      onClick={() => handleConnectRemote(h.urlString)}
                      className="px-2.5 py-1 rounded-lg bg-teal-500/15 hover:bg-teal-500/25 border border-teal-400/30 text-xs text-teal-200 cursor-pointer"
                    >
                      {h.name} ({h.urlString})
                    </button>
                  ))}
                </div>
              )}

              <div className="flex items-center gap-2">
                <input
                  type="text"
                  value={remoteUrlInput}
                  onChange={(e) => setRemoteUrlInput(e.target.value)}
                  onKeyDown={(e) => e.key === "Enter" && handleConnectRemote()}
                  placeholder="输入远端 Mac / iOS / Windows FileBox 地址（如 http://192.168.1.10:8680）"
                  className="flex-1 px-3 py-2 rounded-xl bg-[#0b0d12] border border-white/10 text-xs text-slate-100 placeholder-slate-500 focus:outline-none focus:border-teal-500/70 font-mono"
                />
                <button
                  type="button"
                  onClick={() => handleConnectRemote()}
                  disabled={isLoadingRemote}
                  className="px-4 py-2 rounded-xl bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-semibold cursor-pointer"
                >
                  连接并加载书架
                </button>
              </div>
            </div>

            {isLoadingRemote ? (
              <div className="py-16 flex items-center justify-center gap-2.5 text-sm text-slate-400">
                <RefreshCw className="w-4 h-4 animate-spin text-teal-400" />
                <span>正在读取远端主机游戏书架…</span>
              </div>
            ) : remoteGames.length === 0 ? (
              <div className="py-16 flex flex-col items-center justify-center gap-2 text-slate-400 text-xs">
                <Cloud className="w-10 h-10 text-slate-600" />
                <p>
                  在同一 Wi-Fi（或手机个人热点）的另一台设备开启「传包/共享」后，此处可直接免下载流式畅玩或一键快传
                </p>
              </div>
            ) : (
              <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-4">
                {remoteGames.map((item) => {
                  const hasLocal = snap.games.some(
                    (g) => g.id === item.id || g.displayTitle === item.title
                  );
                  const baseSrv = (snap.prefs.remoteServerUrl || remoteUrlInput).replace(
                    /\/+$/,
                    ""
                  );
                  const iconUrl = item.hasIcon
                    ? `${baseSrv}/api/remote/icon?id=${encodeURIComponent(item.id)}`
                    : null;

                  return (
                    <div
                      key={item.id}
                      className="p-4 rounded-2xl bg-[#161923] border border-white/8 flex flex-col justify-between gap-3"
                    >
                      <div className="flex items-center gap-3">
                        <div className="w-13 h-13 rounded-xl overflow-hidden bg-blue-500/15 shrink-0 flex items-center justify-center">
                          {iconUrl ? (
                            <img
                              src={iconUrl}
                              alt={item.title}
                              className="w-13 h-13 object-cover"
                            />
                          ) : (
                            <Cloud className="w-6 h-6 text-blue-400" />
                          )}
                        </div>
                        <div className="min-w-0 space-y-1">
                          <div className="text-sm font-semibold text-slate-100 line-clamp-2">
                            {item.title}
                          </div>
                          <div className="flex items-center gap-1.5 flex-wrap">
                            <span className="px-2 py-0.5 rounded-full text-[10px] font-semibold bg-blue-500/15 text-blue-300">
                              {item.engineRaw.includes("7") ? "Ren'Py 7 (Py2)" : "Ren'Py 8 (Py3)"}
                            </span>
                            {item.hasSnapshot && (
                              <span className="text-[10px] font-semibold text-teal-300">
                                ⚡ 跨端快照
                              </span>
                            )}
                          </div>
                        </div>
                      </div>

                      <div className="pt-2.5 border-t border-white/6 flex items-center justify-between gap-2">
                        <span className="text-xs text-slate-400">
                          {formatByteSize(item.gameBytes)}
                        </span>
                        <div className="flex items-center gap-1.5">
                          {hasLocal ? (
                            <button
                              type="button"
                              disabled={snap.isExtracting}
                              onClick={() =>
                                invoke("sync_remote_saves", { item }).catch((e) =>
                                  setErrorAlert(String(e))
                                )
                              }
                              className="px-2.5 py-1.5 rounded-lg bg-emerald-500/15 hover:bg-emerald-500/25 border border-emerald-400/30 text-emerald-300 text-xs font-medium cursor-pointer"
                            >
                              同步进度
                            </button>
                          ) : (
                            <button
                              type="button"
                              disabled={snap.isExtracting}
                              onClick={() =>
                                invoke("fast_transfer_game", { item }).catch((e) =>
                                  setErrorAlert(String(e))
                                )
                              }
                              className="px-2.5 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 disabled:opacity-40 text-white text-xs font-semibold cursor-pointer"
                            >
                              快传到本机
                            </button>
                          )}

                          <button
                            type="button"
                            onClick={() =>
                              invoke("launch_remote_game", {
                                item,
                                resumeSnapshot: true,
                              }).catch((e) => setErrorAlert(String(e)))
                            }
                            className="px-3 py-1.5 rounded-lg bg-teal-600 hover:bg-teal-500 text-white text-xs font-semibold cursor-pointer"
                          >
                            {item.hasSnapshot ? "流式续玩" : "流式直玩"}
                          </button>
                        </div>
                      </div>
                    </div>
                  );
                })}
              </div>
            )}
          </div>
        )}

        {/* TAB 3: Management List View */}
        {activeTab === "management" && (
          <div className="space-y-4">
            <div className="flex items-center justify-between gap-3 flex-wrap">
              <div className="flex items-center bg-[#141720] p-1 rounded-xl border border-white/8">
                {(
                  [
                    ["all", "全部记录"],
                    ["launched", "曾经启动"],
                    ["archived", "已归档"],
                    ["missingSource", "源文件已移除"],
                  ] as Array<[ManageFilter, string]>
                ).map(([key, label]) => (
                  <button
                    key={key}
                    type="button"
                    onClick={() => setManageFilter(key)}
                    className={`px-3 py-1 rounded-lg text-xs font-medium transition cursor-pointer ${
                      manageFilter === key
                        ? "bg-indigo-600 text-white"
                        : "text-slate-400 hover:text-slate-200"
                    }`}
                  >
                    {label}
                  </button>
                ))}
              </div>

              <div className="flex items-center gap-2">
                {filteredManaged.length > 0 && (
                  <button
                    type="button"
                    onClick={() => {
                      if (selectedIds.size === filteredManaged.length) {
                        setSelectedIds(new Set());
                      } else {
                        setSelectedIds(new Set(filteredManaged.map((e) => e.id)));
                      }
                    }}
                    className="px-3 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
                  >
                    {selectedIds.size === filteredManaged.length ? "取消全选" : "全选当前"}
                  </button>
                )}

                {selectedIds.size > 0 && (
                  <button
                    type="button"
                    onClick={() => {
                      const targets = snap.allManagedEntries.filter((e) =>
                        selectedIds.has(e.id)
                      );
                      setAlsoDeleteSaves(false);
                      setDeleteTargets(targets);
                      setSelectedIds(new Set());
                    }}
                    className="px-3 py-1.5 rounded-lg bg-rose-600 hover:bg-rose-500 text-white text-xs font-semibold flex items-center gap-1.5 cursor-pointer"
                  >
                    <Trash2 className="w-3.5 h-3.5" />
                    <span>批量管理/删除 ({selectedIds.size})…</span>
                  </button>
                )}
              </div>
            </div>

            {filteredManaged.length === 0 ? (
              <div className="py-16 text-center text-xs text-slate-500">
                暂无符合条件的解压或运行记录
              </div>
            ) : (
              <div className="space-y-2.5">
                {filteredManaged.map((entry) => {
                  const checked = selectedIds.has(entry.id);
                  return (
                    <div
                      key={entry.id}
                      className={`p-3 rounded-xl bg-[#161923] border flex items-center justify-between gap-4 transition ${
                        checked ? "border-indigo-500/60" : "border-white/8"
                      }`}
                    >
                      <div className="flex items-center gap-3 min-w-0 flex-1">
                        <button
                          type="button"
                          onClick={() => {
                            const next = new Set(selectedIds);
                            if (checked) next.delete(entry.id);
                            else next.add(entry.id);
                            setSelectedIds(next);
                          }}
                          className="text-slate-400 hover:text-indigo-400 shrink-0 cursor-pointer"
                        >
                          {checked ? (
                            <CheckSquare className="w-4 h-4 text-indigo-400" />
                          ) : (
                            <Square className="w-4 h-4" />
                          )}
                        </button>

                        <div className="w-11 h-11 rounded-lg overflow-hidden bg-slate-800 shrink-0 flex items-center justify-center">
                          {entry.iconDataUrl ? (
                            <img
                              src={entry.iconDataUrl}
                              alt={entry.displayTitle}
                              className="w-full h-full object-cover"
                            />
                          ) : (
                            <Gamepad2 className="w-5 h-5 text-slate-400" />
                          )}
                        </div>

                        <div className="min-w-0 flex-1 space-y-1">
                          <div className="flex items-center gap-2 flex-wrap">
                            <span
                              className={`text-sm font-semibold ${
                                entry.sourceExists ? "text-slate-100" : "text-slate-400"
                              }`}
                            >
                              {entry.displayTitle}
                            </span>
                            <span className="px-2 py-0.5 rounded-full text-[10px] font-semibold bg-blue-500/15 text-blue-300">
                              {entry.effectiveEngineBadge}
                            </span>
                            <span className="px-2 py-0.5 rounded-full text-[10px] bg-white/8 text-slate-400">
                              {entry.sourceLabel}
                            </span>
                            {entry.hasSnapshot && (
                              <span className="px-2 py-0.5 rounded-full text-[10px] font-semibold bg-teal-500/15 text-teal-300">
                                ⚡ 快照待续
                              </span>
                            )}
                            {!entry.sourceExists && (
                              <span
                                className={`px-2 py-0.5 rounded-full text-[10px] font-semibold ${
                                  entry.isArchived
                                    ? "bg-purple-500/15 text-purple-300"
                                    : "bg-rose-500/15 text-rose-300"
                                }`}
                              >
                                {entry.isArchived ? "已归档省空间" : "源文件夹已移除"}
                              </span>
                            )}
                          </div>

                          <div className="text-xs text-slate-400 flex items-center gap-3 flex-wrap">
                            <span>导入：{new Date(entry.extractedAt).toLocaleString()}</span>
                            {entry.lastPlayedAt ? (
                              <span className="text-emerald-400">
                                最近：{new Date(entry.lastPlayedAt).toLocaleString()}（
                                {entry.launchCount} 次）
                              </span>
                            ) : (
                              <span>尚未启动</span>
                            )}
                            <span>
                              体积：{entry.formattedGameSize} · 存档：{entry.formattedSaveSize}
                            </span>
                          </div>

                          <div className="text-[11px] text-slate-500 font-mono truncate">
                            源文件夹：{entry.extractedRootPath}
                          </div>
                        </div>
                      </div>

                      <div className="flex items-center gap-2 shrink-0">
                        {entry.sourceExists && (
                          <>
                            <button
                              type="button"
                              onClick={() => handleLaunchGame(entry, true)}
                              className="px-3 py-1.5 rounded-lg bg-teal-600 hover:bg-teal-500 text-white text-xs font-semibold cursor-pointer"
                            >
                              {entry.hasSnapshot ? "继续" : "启动"}
                            </button>
                            <button
                              type="button"
                              onClick={() => invoke("slim_game_webp", { gameId: entry.id })}
                              title="将散装或 RPA 包内大型 PNG 转为高质量 WebP，立省 50%~75% 空间"
                              className="px-2.5 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
                            >
                              WebP瘦身
                            </button>
                            <button
                              type="button"
                              onClick={() =>
                                invoke("open_in_explorer", {
                                  path: entry.extractedRootPath,
                                  selectItem: true,
                                })
                              }
                              className="px-2.5 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
                            >
                              定位源文件
                            </button>
                          </>
                        )}
                        <button
                          type="button"
                          onClick={() => {
                            setAlsoDeleteSaves(false);
                            setDeleteTargets([entry]);
                          }}
                          className="px-2.5 py-1.5 rounded-lg bg-rose-500/15 hover:bg-rose-500/25 text-rose-300 text-xs font-medium cursor-pointer"
                        >
                          删除/归档…
                        </button>
                      </div>
                    </div>
                  );
                })}
              </div>
            )}

            {snap.prefs.ignoredSourcePaths.length > 0 && (
              <div className="pt-2 flex items-center gap-2 text-xs text-slate-400">
                <EyeOff className="w-3.5 h-3.5" />
                <span>
                  当前有 {snap.prefs.ignoredSourcePaths.length} 个本地游戏文件夹之前选择了「仅从列表移除」。
                </span>
                <button
                  type="button"
                  onClick={() => invoke("restore_ignored_folders")}
                  className="text-indigo-400 hover:text-indigo-300 underline cursor-pointer"
                >
                  重新扫描恢复到列表
                </button>
              </div>
            )}
          </div>
        )}
      </main>

      {/* Drag & Drop Target Overlay */}
      {isDragOver && (
        <div className="absolute inset-3 rounded-2xl border-2 border-dashed border-indigo-400 bg-indigo-500/15 backdrop-blur-[2px] pointer-events-none flex flex-col items-center justify-center gap-2 z-40">
          <FolderInput className="w-12 h-12 text-indigo-300" />
          <div className="text-base font-semibold text-white">
            松开鼠标即可自动导入压缩包、分卷包或游戏文件夹
          </div>
        </div>
      )}

      {/* Card Context Menu */}
      {ctxMenu && (
        <div
          style={{ left: ctxMenu.x, top: ctxMenu.y }}
          onClick={(e) => e.stopPropagation()}
          className="fixed z-50 w-64 py-1.5 rounded-xl bg-[#1c202e] border border-white/15 shadow-2xl text-xs text-slate-200"
        >
          <CtxItem
            label={ctxMenu.game.hasSnapshot ? "继续上次快照进度" : "启动游戏"}
            onClick={() => {
              handleLaunchGame(ctxMenu.game, true);
              setCtxMenu(null);
            }}
          />
          {ctxMenu.game.hasSnapshot && (
            <>
              <CtxItem
                label="从主菜单启动（忽略本次快照）"
                onClick={() => {
                  handleLaunchGame(ctxMenu.game, false);
                  setCtxMenu(null);
                }}
              />
              <CtxItem
                label="清除实时快照"
                onClick={() => {
                  invoke("clear_snapshot", {
                    gameId: ctxMenu.game.id,
                    title: ctxMenu.game.displayTitle,
                  });
                  setCtxMenu(null);
                }}
              />
            </>
          )}
          <div className="my-1 border-t border-white/10" />
          <CtxItem
            label="一键视觉无损瘦身 (PNG/RPA → WebP)…"
            onClick={() => {
              invoke("slim_game_webp", { gameId: ctxMenu.game.id });
              setCtxMenu(null);
            }}
          />
          <CtxItem
            label="剥离冗余引擎废壳 (省 150~350MB)"
            onClick={() => {
              invoke("strip_shell_manual", { gameId: ctxMenu.game.id });
              setCtxMenu(null);
            }}
          />
          <div className="my-1 border-t border-white/10" />
          <div className="px-3 py-1 text-[10px] text-slate-400">切换运行引擎版本</div>
          {(
            [
              ["auto", "自动识别"],
              ["renpy7", "强制 Ren'Py 7.8.7"],
              ["renpy8", "强制 Ren'Py 8.6.2"],
            ] as Array<[EngineOverride, string]>
          ).map(([mode, label]) => (
            <CtxItem
              key={mode}
              label={label}
              checked={ctxMenu.game.engineOverride === mode}
              onClick={() => {
                invoke("set_engine_override", {
                  gameId: ctxMenu.game.id,
                  overrideMode: mode,
                });
                setCtxMenu(null);
              }}
            />
          ))}
          <div className="my-1 border-t border-white/10" />
          <CtxItem
            label="重命名标题…"
            onClick={() => {
              setRenameGameTarget(ctxMenu.game);
              setRenameText(ctxMenu.game.displayTitle);
              setCtxMenu(null);
            }}
          />
          <CtxItem
            label="导出独立存档备份 (.zip)…"
            onClick={() => {
              invoke("export_saves_backup", { gameId: ctxMenu.game.id });
              setCtxMenu(null);
            }}
          />
          <CtxItem
            label="在资源管理器中查看源文件夹"
            onClick={() => {
              invoke("open_in_explorer", {
                path: ctxMenu.game.extractedRootPath,
                selectItem: false,
              });
              setCtxMenu(null);
            }}
          />
          <CtxItem
            label="在资源管理器中查看独立存档"
            onClick={() => {
              invoke("open_game_save_folder", { gameId: ctxMenu.game.id });
              setCtxMenu(null);
            }}
          />
          <div className="my-1 border-t border-white/10" />
          <CtxItem
            label="归档腾空间 / 删除选项…"
            danger
            onClick={() => {
              setAlsoDeleteSaves(false);
              setDeleteTargets([ctxMenu.game]);
              setCtxMenu(null);
            }}
          />
        </div>
      )}

      {/* Three-Way Delete / Archive Choice Modal */}
      {deleteTargets && (
        <ModalBackdrop onClose={() => setDeleteTargets(null)}>
          <div className="w-[540px] p-6 rounded-2xl bg-[#181c27] border border-white/12 shadow-2xl space-y-4">
            <div className="flex items-start gap-3">
              <ArchiveRestore className="w-7 h-7 text-amber-400 shrink-0 mt-0.5" />
              <div>
                <h3 className="text-base font-semibold text-white">
                  选择处理方式：
                  {deleteTargets.length === 1
                    ? `「${deleteTargets[0].displayTitle}」`
                    : `所选的 ${deleteTargets.length} 款游戏`}
                </h3>
                <p className="text-xs text-slate-400 mt-0.5">
                  可选择仅移除列表记录、归档腾出空间（保留卡片与快照），或将整个解压文件夹移至回收站。
                </p>
              </div>
            </div>

            <div className="p-3 rounded-xl bg-black/30 border border-white/6 max-h-28 overflow-y-auto space-y-1.5">
              {deleteTargets.map((item) => (
                <div
                  key={item.id}
                  className="flex items-center justify-between gap-2 text-[11px] font-mono text-slate-300"
                >
                  <span className="truncate">{item.extractedRootPath}</span>
                  <span className="text-slate-500 shrink-0">{item.formattedGameSize}</span>
                </div>
              ))}
            </div>

            {anyDeleteSourceExists && (
              <label className="flex items-center gap-2 text-xs text-slate-300 cursor-pointer">
                <input
                  type="checkbox"
                  checked={alsoDeleteSaves}
                  onChange={(e) => setAlsoDeleteSaves(e.target.checked)}
                  className="rounded accent-rose-500"
                />
                <span>彻底删除源文件时，一并删除独立存档与实时快照（Saves）</span>
              </label>
            )}

            <div className="space-y-2.5 pt-1">
              <button
                type="button"
                onClick={() => {
                  invoke("perform_delete_action", {
                    gameIds: deleteTargets.map((t) => t.id),
                    mode: "listOnly",
                    alsoDeleteSaves: false,
                  });
                  setDeleteTargets(null);
                }}
                className="w-full p-3 rounded-xl bg-white/6 hover:bg-white/10 text-left transition cursor-pointer"
              >
                <div className="text-xs font-semibold text-slate-100">
                  仅删除列表记录（保留硬盘源文件夹）
                </div>
                <div className="text-[11px] text-slate-400 mt-0.5">
                  只从 FileBox 中移除记录，硬盘上解压出来的文件夹与存档原封不动
                </div>
              </button>

              {anyDeleteSourceExists && (
                <>
                  <button
                    type="button"
                    onClick={() => {
                      invoke("perform_delete_action", {
                        gameIds: deleteTargets.map((t) => t.id),
                        mode: "archive",
                        alsoDeleteSaves: false,
                      });
                      setDeleteTargets(null);
                    }}
                    className="w-full p-3 rounded-xl bg-purple-500/15 hover:bg-purple-500/25 border border-purple-400/25 text-left transition cursor-pointer"
                  >
                    <div className="text-xs font-semibold text-purple-200">
                      归档腾空间：删除源文件夹（释放 {formatByteSize(deleteTotalBytes)}），保留封面卡片与实时快照
                    </div>
                    <div className="text-[11px] text-purple-300/75 mt-0.5">
                      清理几个 GB 的游戏本体，但在书架归档区保留卡片、存档和 ⚡ 快照进度，日后重导无缝续玩
                    </div>
                  </button>

                  <button
                    type="button"
                    onClick={() => {
                      invoke("perform_delete_action", {
                        gameIds: deleteTargets.map((t) => t.id),
                        mode: "deleteWithFiles",
                        alsoDeleteSaves,
                      });
                      setDeleteTargets(null);
                    }}
                    className="w-full p-3 rounded-xl bg-rose-600 hover:bg-rose-500 text-left transition cursor-pointer"
                  >
                    <div className="text-xs font-semibold text-white">
                      删除列表记录 + 源文件（移至回收站，释放 {formatByteSize(deleteTotalBytes)}）
                    </div>
                    <div className="text-[11px] text-white/85 mt-0.5">
                      {alsoDeleteSaves
                        ? "将整个解压文件夹及独立存档全部移至 Windows 回收站"
                        : "移除列表记录并将解压文件夹移至回收站（独立存档仍保留）"}
                    </div>
                  </button>
                </>
              )}
            </div>

            <div className="flex justify-end pt-1">
              <button
                type="button"
                onClick={() => setDeleteTargets(null)}
                className="px-4 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
              >
                取消
              </button>
            </div>
          </div>
        </ModalBackdrop>
      )}

      {/* Password Prompt Modal */}
      {pwPrompt && (
        <ModalBackdrop
          onClose={() => {
            invoke("cancel_password_prompt");
            setPwPrompt(null);
          }}
        >
          <div className="w-[440px] p-6 rounded-2xl bg-[#181c27] border border-white/12 shadow-2xl space-y-4">
            <div className="flex items-center gap-3">
              <KeyRound className="w-6 h-6 text-amber-400 shrink-0" />
              <div>
                <h3 className="text-base font-semibold text-white">需要解压密码</h3>
                <div className="text-xs text-slate-400">
                  {pwPrompt.group.baseTitle} ({pwPrompt.group.kind} · {pwPrompt.group.formattedSize})
                </div>
              </div>
            </div>

            {pwPrompt.errorMessage && (
              <div className="text-xs text-rose-400 bg-rose-500/10 px-3 py-2 rounded-lg">
                {pwPrompt.errorMessage}
              </div>
            )}

            <input
              type="text"
              autoFocus
              value={pwInput}
              onChange={(e) => setPwInput(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter" && pwInput.trim()) {
                  invoke("submit_extraction_password", { password: pwInput });
                  setPwPrompt(null);
                }
              }}
              placeholder="输入解压密码（成功后自动记入密码本）"
              className="w-full px-3 py-2 rounded-xl bg-[#0b0d12] border border-white/15 text-xs text-white focus:outline-none focus:border-indigo-500 font-mono"
            />

            {snap.prefs.savedPasswords.length > 0 && (
              <div className="space-y-1.5">
                <div className="text-[11px] text-slate-400">点击快速填入历史常用密码：</div>
                <div className="flex items-center gap-1.5 flex-wrap max-h-24 overflow-y-auto">
                  {snap.prefs.savedPasswords.map((pw) => (
                    <button
                      key={pw}
                      type="button"
                      onClick={() => {
                        invoke("submit_extraction_password", { password: pw });
                        setPwPrompt(null);
                      }}
                      className="px-2.5 py-1 rounded-md bg-white/8 hover:bg-indigo-500/25 text-xs font-mono text-slate-200 cursor-pointer"
                    >
                      {pw}
                    </button>
                  ))}
                </div>
              </div>
            )}

            <div className="flex justify-end gap-2 pt-1">
              <button
                type="button"
                onClick={() => {
                  invoke("cancel_password_prompt");
                  setPwPrompt(null);
                }}
                className="px-3.5 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-300 cursor-pointer"
              >
                取消
              </button>
              <button
                type="button"
                disabled={!pwInput.trim()}
                onClick={() => {
                  invoke("submit_extraction_password", { password: pwInput });
                  setPwPrompt(null);
                }}
                className="px-4 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 disabled:opacity-40 text-white text-xs font-semibold cursor-pointer"
              >
                解锁并解压
              </button>
            </div>
          </div>
        </ModalBackdrop>
      )}

      {/* Post-Extraction Cleanup Original Archive Prompt */}
      {cleanupArchive && (
        <ModalBackdrop onClose={() => setCleanupArchive(null)}>
          <div className="w-[420px] p-6 rounded-2xl bg-[#181c27] border border-white/12 shadow-2xl space-y-4">
            <h3 className="text-base font-semibold text-white">解压成功，是否清理原压缩包？</h3>
            <p className="text-xs text-slate-300 leading-relaxed">
              「{cleanupArchive.baseTitle}」已导入书架。原压缩包共{" "}
              {cleanupArchive.volumePaths.length} 个文件（{cleanupArchive.formattedSize}）。
            </p>
            <div className="flex justify-end gap-2 pt-2">
              <button
                type="button"
                onClick={() => setCleanupArchive(null)}
                className="px-3.5 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
              >
                保留原压缩包
              </button>
              <button
                type="button"
                onClick={() => {
                  invoke("trash_archive_group", {
                    volumePaths: cleanupArchive.volumePaths,
                    formattedSize: cleanupArchive.formattedSize,
                  });
                  setCleanupArchive(null);
                }}
                className="px-4 py-1.5 rounded-lg bg-rose-600 hover:bg-rose-500 text-white text-xs font-semibold cursor-pointer"
              >
                移至回收站（释放 {cleanupArchive.formattedSize}）
              </button>
            </div>
          </div>
        </ModalBackdrop>
      )}

      {/* Rename Modal */}
      {renameGameTarget && (
        <ModalBackdrop onClose={() => setRenameGameTarget(null)}>
          <div className="w-[360px] p-6 rounded-2xl bg-[#181c27] border border-white/12 shadow-2xl space-y-4">
            <h3 className="text-base font-semibold text-white">重命名标题</h3>
            <input
              type="text"
              autoFocus
              value={renameText}
              onChange={(e) => setRenameText(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter") {
                  invoke("rename_game", {
                    gameId: renameGameTarget.id,
                    newTitle: renameText,
                  });
                  setRenameGameTarget(null);
                }
              }}
              placeholder="输入新标题（留空恢复默认）"
              className="w-full px-3 py-2 rounded-xl bg-[#0b0d12] border border-white/15 text-xs text-white focus:outline-none focus:border-indigo-500"
            />
            <div className="flex justify-end gap-2">
              <button
                type="button"
                onClick={() => setRenameGameTarget(null)}
                className="px-3.5 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-300 cursor-pointer"
              >
                取消
              </button>
              <button
                type="button"
                onClick={() => {
                  invoke("rename_game", {
                    gameId: renameGameTarget.id,
                    newTitle: renameText,
                  });
                  setRenameGameTarget(null);
                }}
                className="px-4 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-semibold cursor-pointer"
              >
                保存
              </button>
            </div>
          </div>
        </ModalBackdrop>
      )}

      {/* Wi-Fi Transfer & Remote Streaming Server Modal */}
      {showWiFiModal && (
        <ModalBackdrop onClose={() => setShowWiFiModal(false)}>
          <div className="w-[500px] p-6 rounded-2xl bg-[#181c27] border border-white/12 shadow-2xl space-y-4">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-2.5">
                <Wifi className="w-5 h-5 text-teal-400" />
                <h3 className="text-base font-semibold text-white">
                  局域网网页直传 & 跨端免下载直玩服务
                </h3>
              </div>
              <label className="flex items-center gap-2 text-xs cursor-pointer">
                <input
                  type="checkbox"
                  checked={snap.wifiStatus.isRunning}
                  onChange={(e) =>
                    invoke("toggle_wifi_server", { enable: e.target.checked }).catch((err) =>
                      setErrorAlert(String(err))
                    )
                  }
                  className="accent-teal-500 w-4 h-4"
                />
                <span>{snap.wifiStatus.isRunning ? "已开启" : "已关闭"}</span>
              </label>
            </div>

            {snap.wifiStatus.isRunning && (
              <div className="space-y-3">
                <p className="text-xs text-slate-400 leading-relaxed">
                  1. 浏览器打开下方地址可拖拽直传大体积分卷压缩包；
                  <br />
                  2. 同一 Wi-Fi / 手机热点下的 iPhone / iPad / Mac 打开 FileBox「局域网直玩」将通过 mDNS (Bonjour) 自动发现本机，免下载直接畅玩本机书架所有游戏并双向同步实时快照：
                </p>

                <div className="p-3.5 rounded-xl bg-teal-500/10 border border-teal-400/25 flex items-center justify-between gap-3">
                  <span className="font-mono text-base font-semibold text-teal-200 select-all">
                    {snap.wifiStatus.serverUrl}
                  </span>
                  <div className="flex items-center gap-2">
                    <button
                      type="button"
                      onClick={() => {
                        navigator.clipboard.writeText(snap.wifiStatus.serverUrl);
                        showToastMsg("已复制服务地址");
                      }}
                      className="px-2.5 py-1.5 rounded-lg bg-white/10 hover:bg-white/15 text-xs flex items-center gap-1 cursor-pointer"
                    >
                      <Copy className="w-3.5 h-3.5" />
                      <span>复制</span>
                    </button>
                    <button
                      type="button"
                      onClick={() =>
                        invoke("open_url_in_browser", { url: snap.wifiStatus.serverUrl })
                      }
                      className="px-3 py-1.5 rounded-lg bg-teal-600 hover:bg-teal-500 text-white text-xs font-semibold flex items-center gap-1 cursor-pointer"
                    >
                      <ExternalLink className="w-3.5 h-3.5" />
                      <span>浏览器打开</span>
                    </button>
                  </div>
                </div>

                {snap.wifiStatus.activeUploadStatus && (
                  <div className="text-xs text-amber-300 flex items-center gap-2">
                    <RefreshCw className="w-3.5 h-3.5 animate-spin" />
                    <span>{snap.wifiStatus.activeUploadStatus}</span>
                  </div>
                )}
              </div>
            )}

            <div className="flex justify-end">
              <button
                type="button"
                onClick={() => setShowWiFiModal(false)}
                className="px-4 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-semibold cursor-pointer"
              >
                完成
              </button>
            </div>
          </div>
        </ModalBackdrop>
      )}

      {/* Settings, Boss Key & Password Vault Modal */}
      {showSettingsModal && (
        <SettingsModal
          snap={snap}
          onUpdatePrefs={updatePrefs}
          onLockTest={() => {
            setShowSettingsModal(false);
            setIsLocked(true);
          }}
          onClose={() => setShowSettingsModal(false)}
        />
      )}

      {/* Toast Notification */}
      {toast && (
        <div className="fixed bottom-6 left-1/2 -translate-x-1/2 z-50 px-4 py-2 rounded-full bg-slate-900/95 border border-white/15 shadow-xl text-xs font-medium text-white">
          {toast}
        </div>
      )}

      {/* Error Alert Modal */}
      {errorAlert && (
        <ModalBackdrop onClose={() => setErrorAlert(null)}>
          <div className="w-[420px] p-6 rounded-2xl bg-[#181c27] border border-rose-500/30 shadow-2xl space-y-4">
            <div className="flex items-center gap-2.5 text-rose-300 font-semibold text-sm">
              <ShieldAlert className="w-5 h-5" />
              <span>提示</span>
            </div>
            <div className="text-xs text-slate-200 whitespace-pre-wrap leading-relaxed">
              {errorAlert}
            </div>
            <div className="flex justify-end">
              <button
                type="button"
                onClick={() => setErrorAlert(null)}
                className="px-4 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-semibold cursor-pointer"
              >
                好
              </button>
            </div>
          </div>
        </ModalBackdrop>
      )}

      {/* Privacy Blur Overlay When Window Inactive */}
      {snap.prefs.privacyBlurOnInactive && isWindowInactive && !isLocked && (
        <div className="fixed inset-0 z-40 backdrop-blur-xl bg-[#0b0d12]/75 flex flex-col items-center justify-center gap-2.5 pointer-events-none">
          <EyeOff className="w-10 h-10 text-slate-400" />
          <div className="text-sm font-semibold text-slate-300">
            FileBox 隐私保护已遮挡画面
          </div>
        </div>
      )}

      {/* App Lock Overlay (Windows Hello / PIN) */}
      {isLocked && (
        <div className="fixed inset-0 z-50 backdrop-blur-2xl bg-[#0b0d12]/90 flex flex-col items-center justify-center gap-4 p-6">
          <Lock className="w-12 h-12 text-indigo-400" />
          <div className="text-lg font-semibold text-white">FileBox 已锁定</div>
          {lockError && <div className="text-xs text-rose-400 max-w-sm text-center">{lockError}</div>}

          <button
            type="button"
            onClick={async () => {
              setLockError(null);
              try {
                const ok = await invoke<boolean>("verify_unlock", { pinAttempt: null });
                if (ok) setIsLocked(false);
              } catch (e) {
                setLockError(String(e));
              }
            }}
            className="px-5 py-2.5 rounded-xl bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-semibold cursor-pointer"
          >
            使用 Windows Hello / 系统 PIN 解锁
          </button>

          {snap.prefs.fallbackPin && (
            <div className="flex items-center gap-2 mt-2">
              <input
                type="password"
                value={pinInput}
                onChange={(e) => setPinInput(e.target.value)}
                onKeyDown={async (e) => {
                  if (e.key === "Enter" && pinInput) {
                    try {
                      const ok = await invoke<boolean>("verify_unlock", {
                        pinAttempt: pinInput,
                      });
                      if (ok) {
                        setPinInput("");
                        setLockError(null);
                        setIsLocked(false);
                      }
                    } catch (err) {
                      setLockError(String(err));
                    }
                  }
                }}
                placeholder="或输入自定义解锁密码"
                className="px-3 py-1.5 rounded-lg bg-black/40 border border-white/15 text-xs text-white focus:outline-none focus:border-indigo-500"
              />
              <button
                type="button"
                onClick={async () => {
                  try {
                    const ok = await invoke<boolean>("verify_unlock", {
                      pinAttempt: pinInput,
                    });
                    if (ok) {
                      setPinInput("");
                      setLockError(null);
                      setIsLocked(false);
                    }
                  } catch (err) {
                    setLockError(String(err));
                  }
                }}
                className="px-3 py-1.5 rounded-lg bg-white/10 hover:bg-white/15 text-xs text-white cursor-pointer"
              >
                解锁
              </button>
            </div>
          )}
        </div>
      )}
    </div>
  );
};

// ============================================================================
// Settings, Boss Key Recorder & Saved Password Vault Modal
// ============================================================================

const SettingsModal: React.FC<{
  snap: AppSnapshotDto;
  onUpdatePrefs: (next: AppPreferences) => Promise<void>;
  onLockTest: () => void;
  onClose: () => void;
}> = ({ snap, onUpdatePrefs, onLockTest, onClose }) => {
  const [newPw, setNewPw] = useState("");
  const [recordingBossKey, setRecordingBossKey] = useState(false);
  const p = snap.prefs;

  const handleBossKeyCapture = (e: React.KeyboardEvent<HTMLButtonElement>) => {
    if (!recordingBossKey) return;
    e.preventDefault();
    e.stopPropagation();

    const key = e.key;
    if (["Control", "Alt", "Shift", "Meta"].includes(key)) return;

    const parts: string[] = [];
    if (e.ctrlKey) parts.push("Ctrl");
    if (e.altKey) parts.push("Alt");
    if (e.shiftKey) parts.push("Shift");

    let normKey = "";
    if (/^F([1-9]|1[0-2])$/i.test(key)) {
      normKey = key.toUpperCase();
    } else if (key.length === 1 && /[a-zA-Z0-9`]/.test(key)) {
      normKey = key.toUpperCase();
    } else if (key === " ") {
      normKey = "Space";
    }

    if (!normKey) return;
    if (parts.length === 0 && !normKey.startsWith("F")) {
      // Require modifier for non-function keys so normal typing isn't hijacked
      parts.push("Alt");
    }
    parts.push(normKey);
    const shortcut = parts.join("+");
    setRecordingBossKey(false);
    onUpdatePrefs({ ...p, bossKeyShortcut: shortcut });
  };

  return (
    <ModalBackdrop onClose={onClose}>
      <div className="w-[580px] max-h-[86vh] overflow-y-auto p-6 rounded-2xl bg-[#181c27] border border-white/12 shadow-2xl space-y-5">
        <div className="flex items-center justify-between">
          <h3 className="text-base font-semibold text-white">
            FileBox 存储扩容、全局老板键、隐私设置与密码记忆本
          </h3>
          <button
            type="button"
            onClick={onClose}
            className="p-1 rounded-lg hover:bg-white/10 text-slate-400 cursor-pointer"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        {/* Section 1: Storage & Library */}
        <div className="p-4 rounded-xl bg-black/25 border border-white/8 space-y-3">
          <div className="text-xs font-semibold text-indigo-300">空间瘦身与外置存储库</div>

          <ToggleRow
            checked={p.stripRedundantShellOnExtract}
            onChange={(v) => onUpdatePrefs({ ...p, stripRedundantShellOnExtract: v })}
            label="解压入库时自动剥离无用外壳（删重复 lib / renpy / .sh / .app，无损立省 150~350MB）"
          />

          <div className="flex items-center justify-between gap-3 pt-1">
            <div className="min-w-0">
              <div className="text-xs font-medium text-slate-300">默认解压游戏库位置：</div>
              <div className="text-[11px] font-mono text-slate-400 truncate">
                {snap.currentGamesLibraryDir}
              </div>
            </div>
            <div className="flex items-center gap-2 shrink-0">
              <button
                type="button"
                onClick={() => invoke("choose_custom_library_folder")}
                className="px-2.5 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
              >
                更改目录（可选移动硬盘）…
              </button>
              {p.customGamesLibraryPath && (
                <button
                  type="button"
                  onClick={() => invoke("reset_default_library_folder")}
                  className="text-xs text-indigo-400 hover:text-indigo-300 cursor-pointer"
                >
                  恢复默认
                </button>
              )}
            </div>
          </div>

          <div className="flex items-center justify-between pt-1">
            <span className="text-xs text-slate-300">
              局域网免下载直玩本地滚动缓存上限：{p.remoteCacheLimitMb} MB
            </span>
            <select
              value={p.remoteCacheLimitMb}
              onChange={(e) =>
                onUpdatePrefs({ ...p, remoteCacheLimitMb: Number(e.target.value) })
              }
              className="px-2.5 py-1 rounded-lg bg-[#0b0d12] border border-white/15 text-xs text-slate-100"
            >
              <option value={256}>256 MB</option>
              <option value={512}>512 MB</option>
              <option value={1024}>1024 MB</option>
              <option value={2048}>2048 MB</option>
            </select>
          </div>
        </div>

        {/* Section 2: Boss Key, Floating Ball & Privacy */}
        <div className="p-4 rounded-xl bg-black/25 border border-white/8 space-y-2.5">
          <div className="text-xs font-semibold text-teal-300">体验、全局老板键与隐私保护</div>

          <div className="flex items-center justify-between gap-3 py-1">
            <ToggleRow
              checked={p.bossKeyEnabled}
              onChange={(v) => onUpdatePrefs({ ...p, bossKeyEnabled: v })}
              label="启用 Windows 全局老板键（一键瞬间隐藏游戏窗口 + 主窗口 + 悬浮球并自动静音，再按恢复）"
            />
            <button
              type="button"
              onClick={() => setRecordingBossKey(true)}
              onKeyDown={handleBossKeyCapture}
              onBlur={() => setRecordingBossKey(false)}
              className={`px-3 py-1 rounded-lg border text-xs font-mono shrink-0 cursor-pointer ${
                recordingBossKey
                  ? "bg-amber-500/20 border-amber-400 text-amber-200 animate-pulse"
                  : "bg-white/8 hover:bg-white/12 border-white/15 text-teal-300"
              }`}
              title="点击后按下新组合键（如 Alt+Q、Ctrl+Alt+B、F9）"
            >
              {recordingBossKey ? "请按下快捷键…" : p.bossKeyShortcut}
            </button>
          </div>

          <ToggleRow
            checked={p.showFloatingBall}
            onChange={(v) => onUpdatePrefs({ ...p, showFloatingBall: v })}
            label="游戏内显示无焦点置顶悬浮辅助球（回退 / 快进 / 隐藏UI / 菜单 / 静音 / 收起存快照）"
          />

          <ToggleRow
            checked={p.hideGameTaskbarIcon}
            onChange={(v) => onUpdatePrefs({ ...p, hideGameTaskbarIcon: v })}
            label="无痕模式：隐藏游戏子窗口在任务栏的独立图标"
          />

          <ToggleRow
            checked={p.startGameMuted}
            onChange={(v) => onUpdatePrefs({ ...p, startGameMuted: v })}
            label="默认静音启动游戏（防外放社死）"
          />

          <ToggleRow
            checked={p.privacyBlurOnInactive}
            onChange={(v) => onUpdatePrefs({ ...p, privacyBlurOnInactive: v })}
            label="主窗口切至后台时自动叠加毛玻璃隐私遮罩"
          />

          <ToggleRow
            checked={p.appLockEnabled}
            onChange={(v) => onUpdatePrefs({ ...p, appLockEnabled: v })}
            label="启动 FileBox 时要求 Windows Hello / PIN 码解锁"
          />

          <div className="flex items-center justify-between gap-3 pt-1">
            <span className="text-xs text-slate-400">备用自定义解锁密码（可选）：</span>
            <input
              type="password"
              value={p.fallbackPin}
              onChange={(e) => onUpdatePrefs({ ...p, fallbackPin: e.target.value })}
              placeholder="未配 Windows Hello 时可用此密码解锁"
              className="w-56 px-2.5 py-1 rounded-lg bg-[#0b0d12] border border-white/12 text-xs text-white"
            />
          </div>
        </div>

        {/* Section 3: Saved Password Vault */}
        <div className="p-4 rounded-xl bg-black/25 border border-white/8 space-y-2.5">
          <div className="text-xs font-semibold text-amber-300">常用解压密码记忆本</div>
          <div className="flex items-center gap-2">
            <input
              type="text"
              value={newPw}
              onChange={(e) => setNewPw(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter" && newPw.trim()) {
                  invoke("add_saved_password", { password: newPw });
                  setNewPw("");
                }
              }}
              placeholder="手动添加常用解压密码（加密包会自动静默匹配）"
              className="flex-1 px-3 py-1.5 rounded-lg bg-[#0b0d12] border border-white/12 text-xs text-white font-mono"
            />
            <button
              type="button"
              onClick={() => {
                if (!newPw.trim()) return;
                invoke("add_saved_password", { password: newPw });
                setNewPw("");
              }}
              className="px-3.5 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-semibold cursor-pointer"
            >
              添加
            </button>
          </div>

          {p.savedPasswords.length === 0 ? (
            <div className="text-xs text-slate-500">
              暂无已存密码。成功解压加密包后会自动记录。
            </div>
          ) : (
            <div className="max-h-28 overflow-y-auto space-y-1">
              {p.savedPasswords.map((pw) => (
                <div
                  key={pw}
                  className="px-2.5 py-1 rounded-md bg-white/5 flex items-center justify-between text-xs font-mono"
                >
                  <span className="select-all text-slate-200">{pw}</span>
                  <button
                    type="button"
                    onClick={() => invoke("remove_saved_password", { password: pw })}
                    className="text-slate-500 hover:text-rose-400 cursor-pointer"
                  >
                    <X className="w-3.5 h-3.5" />
                  </button>
                </div>
              ))}
            </div>
          )}
        </div>

        <div className="flex items-center justify-between pt-1">
          <button
            type="button"
            onClick={onLockTest}
            className="px-3.5 py-1.5 rounded-lg bg-white/8 hover:bg-white/12 text-xs text-slate-200 cursor-pointer"
          >
            立即锁定测试
          </button>
          <button
            type="button"
            onClick={onClose}
            className="px-5 py-1.5 rounded-lg bg-indigo-600 hover:bg-indigo-500 text-white text-xs font-semibold cursor-pointer"
          >
            关闭
          </button>
        </div>
      </div>
    </ModalBackdrop>
  );
};

const TabBtn: React.FC<{
  active: boolean;
  onClick: () => void;
  icon: React.ReactNode;
  label: string;
}> = ({ active, onClick, icon, label }) => (
  <button
    type="button"
    onClick={onClick}
    className={`px-3 py-1 rounded-lg text-xs font-medium flex items-center gap-1.5 transition cursor-pointer ${
      active
        ? "bg-indigo-600 text-white shadow-sm"
        : "text-slate-400 hover:text-slate-200"
    }`}
  >
    {icon}
    <span>{label}</span>
  </button>
);

const CtxItem: React.FC<{
  label: string;
  checked?: boolean;
  danger?: boolean;
  onClick: () => void;
}> = ({ label, checked, danger, onClick }) => (
  <button
    type="button"
    onClick={onClick}
    className={`w-full px-3 py-1.5 text-left flex items-center justify-between hover:bg-indigo-600/80 hover:text-white transition cursor-pointer ${
      danger ? "text-rose-400" : "text-slate-200"
    }`}
  >
    <span>{label}</span>
    {checked && <Check className="w-3.5 h-3.5" />}
  </button>
);

const ToggleRow: React.FC<{
  checked: boolean;
  onChange: (val: boolean) => void;
  label: string;
}> = ({ checked, onChange, label }) => (
  <label className="flex items-center gap-2.5 text-xs text-slate-200 cursor-pointer">
    <input
      type="checkbox"
      checked={checked}
      onChange={(e) => onChange(e.target.checked)}
      className="rounded accent-indigo-500 w-3.5 h-3.5 shrink-0"
    />
    <span className="leading-snug">{label}</span>
  </label>
);

const ModalBackdrop: React.FC<{
  onClose: () => void;
  children: React.ReactNode;
}> = ({ onClose, children }) => (
  <div
    onClick={onClose}
    className="fixed inset-0 z-50 bg-black/65 backdrop-blur-sm flex items-center justify-center p-4"
  >
    <div onClick={(e) => e.stopPropagation()}>{children}</div>
  </div>
);
