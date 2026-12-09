#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod archive;
mod lan_server;
mod models;
mod scanner;
mod win_platform;

use archive::{
    extract_group, probe_archive, sanitize_windows_folder_name, scan_archive_groups,
    ArchiveProbeResult, ExtractError, ExtractionCancelToken, ExtractionOutcome,
};
use base64::Engine as _;
use chrono::{DateTime, Utc};
use lan_server::{
    build_direct_http_client, fast_transfer_remote_game, fetch_remote_catalog, pull_remote_saves,
    MdnsController, WiFiTransferServer,
};
use models::{
    directory_size, format_bytes, normalize_path_str, snapshot_files_in, ActiveSessionDto,
    AppPaths, AppPreferences, AppSnapshotDto, ArchiveGroup, EngineOverride, EngineVersion,
    GameEntry, ManagedGameRecord, OrphanSaveEntry, RemoteGameItem, WiFiServerStatusDto,
    CACHED_COVER_FILENAME,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{BufRead, BufReader};
use std::net::UdpSocket;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::{
    AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindowBuilder, WindowEvent,
};
use uuid::Uuid;
use win_platform::{
    apply_floating_ball_win32_style, get_cursor_pos, get_primary_work_area, get_window_rect,
    set_process_windows_visible, set_window_rect_no_activate, show_and_focus_window,
    show_window_no_activate, verify_windows_hello, BossKeyManager, CREATE_NO_WINDOW_FLAG,
};

struct RunningGameProcess {
    game_id: String,
    game_title: String,
    engine_version: EngineVersion,
    is_muted: bool,
    pid: u32,
    ctrl_file: PathBuf,
    ctrl_token: String,
}

impl RunningGameProcess {
    fn send_udp_command(&mut self, cmd: &str) -> Option<String> {
        let port_str = fs::read_to_string(&self.ctrl_file).ok()?;
        let port: u16 = port_str.trim().parse().ok()?;
        let sock = UdpSocket::bind("127.0.0.1:0").ok()?;
        let _ = sock.set_read_timeout(Some(Duration::from_millis(350)));
        let payload = format!("{}:{}", self.ctrl_token, cmd);
        let _ = sock.send_to(payload.as_bytes(), ("127.0.0.1", port));
        let mut buf = [0u8; 128];
        if let Ok((n, _)) = sock.recv_from(&mut buf) {
            let reply = String::from_utf8_lossy(&buf[..n]).trim().to_string();
            if reply.starts_with("MUTED:") {
                self.is_muted = reply.contains('1');
            }
            return Some(reply);
        }
        None
    }
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct PasswordPromptEvent {
    group: ArchiveGroup,
    error_message: Option<String>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct CleanupArchiveEvent {
    group: ArchiveGroup,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct FloatingBallStateDto {
    is_expanded: bool,
    is_docked_right: bool,
    is_muted: bool,
    game_title: String,
}

struct PendingLaunchSpec {
    game_id: String,
    resume_snapshot: bool,
    remote_item: Option<RemoteGameItem>,
}

struct CoreInner {
    prefs: AppPreferences,
    records_map: HashMap<String, ManagedGameRecord>,
    games: Vec<GameEntry>,
    archived_games: Vec<GameEntry>,
    all_managed_entries: Vec<GameEntry>,
    pending_archives: Vec<ArchiveGroup>,
    orphan_saves: Vec<OrphanSaveEntry>,
    icon_cache: HashMap<String, (u64, String)>, // path -> (mtime_secs, data_url)

    is_extracting: bool,
    extraction_progress: f64,
    extraction_status: String,
    cancel_token: Option<Arc<ExtractionCancelToken>>,
    password_staging_cleanup: Option<PathBuf>,
    pending_password_group: Option<ArchiveGroup>,

    active_game: Option<RunningGameProcess>,
    pending_launch: Option<PendingLaunchSpec>,
    boss_hidden: bool,
    main_was_visible_before_boss: bool,

    ball_expanded: bool,
    ball_drag_offset: Option<(i32, i32)>,
}

pub struct AppCore {
    paths: AppPaths,
    inner: Mutex<CoreInner>,
    wifi_server: WiFiTransferServer,
    mdns: MdnsController,
    boss_key_mgr: Mutex<Option<BossKeyManager>>,
}

impl AppCore {
    fn new(app_handle: AppHandle) -> Arc<Self> {
        let paths = AppPaths::resolve();
        let prefs: AppPreferences = fs::read(paths.prefs_file())
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();

        let records_map: HashMap<String, ManagedGameRecord> = fs::read(paths.records_file())
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();

        let ah_for_mdns = app_handle.clone();
        let mdns = MdnsController::new(Arc::new(move || {
            let _ = ah_for_mdns.emit("filebox://state-updated", ());
        }));

        let core = Arc::new(Self {
            paths,
            inner: Mutex::new(CoreInner {
                prefs,
                records_map,
                games: Vec::new(),
                archived_games: Vec::new(),
                all_managed_entries: Vec::new(),
                pending_archives: Vec::new(),
                orphan_saves: Vec::new(),
                icon_cache: HashMap::new(),
                is_extracting: false,
                extraction_progress: 0.0,
                extraction_status: String::new(),
                cancel_token: None,
                password_staging_cleanup: None,
                pending_password_group: None,
                active_game: None,
                pending_launch: None,
                boss_hidden: false,
                main_was_visible_before_boss: true,
                ball_expanded: false,
                ball_drag_offset: None,
            }),
            wifi_server: WiFiTransferServer::new(),
            mdns,
            boss_key_mgr: Mutex::new(None),
        });

        core.refresh_all_internal();

        // Spawn Global Boss Key listener thread
        let core_weak = Arc::downgrade(&core);
        let ah_boss = app_handle.clone();
        let mgr = BossKeyManager::spawn(move || {
            if let Some(c) = core_weak.upgrade() {
                c.toggle_boss_stealth(&ah_boss);
            }
        });
        {
            let guard = core.inner.lock().unwrap();
            mgr.update_shortcut(guard.prefs.boss_key_enabled, &guard.prefs.boss_key_shortcut);
        }
        *core.boss_key_mgr.lock().unwrap() = Some(mgr);

        core
    }

    fn save_prefs(paths: &AppPaths, prefs: &AppPreferences) {
        if let Ok(bytes) = serde_json::to_vec_pretty(prefs) {
            let _ = fs::write(paths.prefs_file(), bytes);
        }
    }

    fn save_records(paths: &AppPaths, records: &HashMap<String, ManagedGameRecord>) {
        if let Ok(bytes) = serde_json::to_vec_pretty(records) {
            let _ = fs::write(paths.records_file(), bytes);
        }
    }

    fn emit_state(&self, app: &AppHandle) {
        let _ = app.emit("filebox://state-updated", ());
    }

    fn emit_toast(&self, app: &AppHandle, msg: impl Into<String>) {
        let _ = app.emit("filebox://toast", msg.into());
    }

    fn emit_error(&self, app: &AppHandle, msg: impl Into<String>) {
        let _ = app.emit("filebox://error", msg.into());
    }

    fn cache_cover_icon_if_available(&self, id: &str, icon_path: Option<&Path>) {
        let Some(src) = icon_path else {
            return;
        };
        if !src.is_file() {
            return;
        }
        let save_folder = self.paths.saves_dir().join(id);
        let _ = fs::create_dir_all(&save_folder);
        let cached_cover = save_folder.join(CACHED_COVER_FILENAME);
        let _ = fs::copy(src, cached_cover);
    }

    fn load_icon_data_url(
        cache: &mut HashMap<String, (u64, String)>,
        path: &Path,
    ) -> Option<String> {
        let meta = path.metadata().ok()?;
        if meta.len() == 0 || meta.len() > 2 * 1024 * 1024 {
            return None;
        }
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let key = path.to_string_lossy().to_string();
        if let Some((cached_mtime, url)) = cache.get(&key) {
            if *cached_mtime == mtime {
                return Some(url.clone());
            }
        }
        let bytes = fs::read(path).ok()?;
        let mime = match path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase()
            .as_str()
        {
            "jpg" | "jpeg" => "image/jpeg",
            "webp" => "image/webp",
            "bmp" => "image/bmp",
            _ => "image/png",
        };
        let b64 = base64::engine::general_purpose::STANDARD.encode(&bytes);
        let data_url = format!("data:{};base64,{}", mime, b64);
        cache.insert(key, (mtime, data_url.clone()));
        Some(data_url)
    }

    fn make_stable_record_id(
        records_map: &HashMap<String, ManagedGameRecord>,
        extracted_root: &Path,
        game_root: &Path,
        parsed_title: &str,
    ) -> String {
        let base_name = sanitize_windows_folder_name(
            extracted_root
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("Game"),
        );
        if let Some(archived_match) = records_map
            .values()
            .find(|r| r.is_archived && (r.id == base_name || r.title == parsed_title))
        {
            return archived_match.id.clone();
        }
        let sub_name = sanitize_windows_folder_name(
            game_root
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or(&base_name),
        );
        let combined = if base_name.eq_ignore_ascii_case(&sub_name) {
            base_name
        } else {
            format!("{}_{}", base_name, sub_name)
        };

        let game_std = normalize_path_str(game_root);
        if let Some(existing) = records_map.get(&combined) {
            if !existing.game_root_path.eq_ignore_ascii_case(&game_std) && !existing.is_archived {
                let suffix = Uuid::new_v4().to_string()[..4].to_string();
                return format!("{}_{}", combined, suffix);
            }
        }
        combined
    }

    fn register_or_update_record_locked(
        &self,
        inner: &mut CoreInner,
        extracted_root: &Path,
        game_root: &Path,
        source_label: &str,
    ) {
        let ext_std = normalize_path_str(extracted_root);
        let game_std = normalize_path_str(game_root);

        if inner.prefs.ignored_source_paths.remove(&ext_std) {
            Self::save_prefs(&self.paths, &inner.prefs);
        }

        let (ver, reason) = scanner::detect_engine(game_root);
        let (title, icon_path) = scanner::parse_title_and_icon(game_root);

        if let Some(existing_id) = inner
            .records_map
            .iter()
            .find(|(_, r)| r.game_root_path.eq_ignore_ascii_case(&game_std))
            .map(|(k, _)| k.clone())
        {
            if let Some(rec) = inner.records_map.get_mut(&existing_id) {
                rec.title = title;
                rec.detected_engine = ver;
                rec.detection_reason = reason;
                rec.is_archived = false;
            }
            self.cache_cover_icon_if_available(&existing_id, icon_path.as_deref());
            Self::save_records(&self.paths, &inner.records_map);
            return;
        }

        let id =
            Self::make_stable_record_id(&inner.records_map, extracted_root, game_root, &title);
        let prev = inner.records_map.get(&id).cloned();

        let rec = ManagedGameRecord {
            id: id.clone(),
            title,
            custom_title: prev.as_ref().and_then(|p| p.custom_title.clone()),
            extracted_root_path: ext_std,
            game_root_path: game_std,
            source_label: source_label.to_string(),
            detected_engine: ver,
            detection_reason: reason,
            engine_override: prev
                .as_ref()
                .map(|p| p.engine_override)
                .unwrap_or(EngineOverride::Auto),
            extracted_at: Utc::now(),
            last_played_at: prev.as_ref().and_then(|p| p.last_played_at),
            launch_count: prev.as_ref().map(|p| p.launch_count).unwrap_or(0),
            is_archived: false,
        };
        inner.records_map.insert(id.clone(), rec);
        self.cache_cover_icon_if_available(&id, icon_path.as_deref());
        Self::save_records(&self.paths, &inner.records_map);
    }

    pub fn refresh_all_internal(&self) {
        self.paths.ensure_directories();
        let mut inner = self.inner.lock().unwrap();

        let active_lib = self
            .paths
            .active_games_library_dir(inner.prefs.custom_games_library_path.as_deref());
        let mut scan_dirs = vec![self.paths.default_games_dir()];
        if !normalize_path_str(&active_lib)
            .eq_ignore_ascii_case(&normalize_path_str(&self.paths.default_games_dir()))
        {
            scan_dirs.push(active_lib.clone());
        }

        // 1. Auto-discover untracked game folders in library dirs
        for lib_dir in scan_dirs {
            if let Ok(entries) = fs::read_dir(&lib_dir) {
                for entry in entries.flatten() {
                    let folder = entry.path();
                    if !folder.is_dir() {
                        continue;
                    }
                    let fname = folder.file_name().and_then(|s| s.to_str()).unwrap_or("");
                    if fname.starts_with('.') {
                        continue;
                    }
                    let folder_std = normalize_path_str(&folder);
                    if inner
                        .prefs
                        .ignored_source_paths
                        .iter()
                        .any(|ig| ig.eq_ignore_ascii_case(&folder_std))
                    {
                        continue;
                    }
                    let already_tracked = inner.records_map.values().any(|r| {
                        r.extracted_root_path.eq_ignore_ascii_case(&folder_std) && !r.is_archived
                    });
                    if !already_tracked {
                        let roots = scanner::find_game_roots(&folder);
                        for r in roots {
                            self.register_or_update_record_locked(
                                &mut inner,
                                &folder,
                                &r,
                                "本地库自动扫描",
                            );
                        }
                    }
                }
            }
        }

        // 2. Scan Imports/ and auto-adopt extracted folders dropped directly into Imports/
        let mut remaining_import_files = Vec::new();
        if let Ok(import_items) = fs::read_dir(self.paths.imports_dir()) {
            for item in import_items.flatten() {
                let p = item.path();
                let fname = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
                if fname.starts_with('.') {
                    continue;
                }
                if p.is_dir() {
                    let roots = scanner::find_game_roots(&p);
                    if !roots.is_empty() {
                        let safe = sanitize_windows_folder_name(fname);
                        let mut dst = active_lib.join(&safe);
                        let mut idx = 2usize;
                        while dst.exists() {
                            dst = active_lib.join(format!("{}_{}", safe, idx));
                            idx += 1;
                        }
                        if fs::rename(&p, &dst).is_ok() {
                            let strip = inner.prefs.strip_redundant_shell_on_extract;
                            for nr in scanner::find_game_roots(&dst) {
                                if strip {
                                    let _ = scanner::persist_engine_hint_and_strip_shell(&nr);
                                }
                                self.register_or_update_record_locked(
                                    &mut inner,
                                    &dst,
                                    &nr,
                                    "Imports 目录移入",
                                );
                            }
                            continue;
                        }
                    }
                }
                remaining_import_files.push(p);
            }
        }
        inner.pending_archives = scan_archive_groups(&remaining_import_files, false);

        // 3. Build GameEntry list
        let mut all_entries = Vec::new();
        let records_snapshot: Vec<ManagedGameRecord> =
            inner.records_map.values().cloned().collect();

        for rec in records_snapshot {
            let ext_path = PathBuf::from(&rec.extracted_root_path);
            let g_root = PathBuf::from(&rec.game_root_path);
            let g_dir = g_root.join("game");
            let exists = g_dir.is_dir();

            let mut title = rec.title.clone();
            let mut icon_file: Option<PathBuf> = None;
            let mut detected_ver = rec.detected_engine;
            let mut reason = rec.detection_reason.clone();

            let save_folder = self.paths.saves_dir().join(&rec.id);
            let cached_cover = save_folder.join(CACHED_COVER_FILENAME);

            if exists {
                let parsed = scanner::parse_title_and_icon(&g_root);
                title = parsed.0;
                icon_file = parsed.1;
                let det = scanner::detect_engine(&g_root);
                detected_ver = det.0;
                reason = det.1;
                if icon_file.is_some() && !cached_cover.is_file() {
                    self.cache_cover_icon_if_available(&rec.id, icon_file.as_deref());
                }
            }
            if cached_cover.is_file() {
                // Prefer latest live snapshot cover if available, or fallback to game icon
                icon_file = Some(cached_cover);
            }

            let icon_data_url = icon_file
                .as_deref()
                .and_then(|p| Self::load_icon_data_url(&mut inner.icon_cache, p));

            let source_size = if exists {
                directory_size(&ext_path)
            } else {
                0
            };
            let save_size = if save_folder.is_dir() {
                directory_size(&save_folder)
            } else {
                0
            };
            let has_snap = !snapshot_files_in(&save_folder).is_empty();

            let display_title = rec
                .custom_title
                .as_ref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string())
                .unwrap_or_else(|| title.clone());

            let effective_engine = match rec.engine_override {
                EngineOverride::Auto => detected_ver,
                EngineOverride::Force7 => EngineVersion::RenPy7,
                EngineOverride::Force8 => EngineVersion::RenPy8,
            };

            let is_archived = rec.is_archived && !exists;
            let formatted_game_size = if exists {
                format_bytes(source_size)
            } else if is_archived {
                "已归档释放空间".to_string()
            } else {
                "源文件已移除".to_string()
            };
            let formatted_save_size = if save_size > 0 {
                format_bytes(save_size)
            } else {
                "无存档".to_string()
            };

            all_entries.push(GameEntry {
                id: rec.id,
                title,
                custom_title: rec.custom_title,
                display_title,
                extracted_root_path: rec.extracted_root_path,
                root_path: rec.game_root_path,
                game_dir_path: g_dir.to_string_lossy().to_string(),
                source_label: rec.source_label,
                source_exists: exists,
                is_archived,
                detected_engine: detected_ver,
                effective_engine,
                effective_engine_badge: effective_engine.short_badge().to_string(),
                detection_reason: reason,
                engine_override: rec.engine_override,
                icon_file_path: icon_file,
                icon_data_url,
                has_snapshot: has_snap,
                game_bytes: source_size,
                save_bytes: save_size,
                formatted_game_size,
                formatted_save_size,
                extracted_at: rec.extracted_at,
                last_played_at: rec.last_played_at,
                launch_count: rec.launch_count,
            });
        }

        all_entries.sort_by(|a, b| {
            let d1 = a.last_played_at.unwrap_or(a.extracted_at);
            let d2 = b.last_played_at.unwrap_or(b.extracted_at);
            d2.cmp(&d1)
        });

        inner.games = all_entries
            .iter()
            .filter(|e| e.source_exists)
            .cloned()
            .collect();
        inner.archived_games = all_entries
            .iter()
            .filter(|e| !e.source_exists && e.is_archived)
            .cloned()
            .collect();
        inner.all_managed_entries = all_entries;

        // 4. Scan Orphan Saves
        let known_ids: HashSet<String> = inner
            .all_managed_entries
            .iter()
            .map(|e| e.id.clone())
            .collect();
        let mut orphans = Vec::new();
        if let Ok(save_folders) = fs::read_dir(self.paths.saves_dir()) {
            for sf in save_folders.flatten() {
                let p = sf.path();
                if !p.is_dir() {
                    continue;
                }
                let sid = p
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_string();
                if !sid.is_empty() && !known_ids.contains(&sid) {
                    let sz = directory_size(&p);
                    if sz > 0 {
                        let mod_time: DateTime<Utc> = p
                            .metadata()
                            .ok()
                            .and_then(|m| m.modified().ok())
                            .map(DateTime::<Utc>::from)
                            .unwrap_or_else(Utc::now);
                        orphans.push(OrphanSaveEntry {
                            id: sid,
                            save_path: normalize_path_str(&p),
                            size_bytes: sz,
                            modified_at: mod_time,
                            formatted_size: format_bytes(sz),
                        });
                    }
                }
            }
        }
        orphans.sort_by(|a, b| b.modified_at.cmp(&a.modified_at));
        inner.orphan_saves = orphans;
    }

    fn snapshot_dto(&self) -> AppSnapshotDto {
        let inner = self.inner.lock().unwrap();
        let active_lib = self
            .paths
            .active_games_library_dir(inner.prefs.custom_games_library_path.as_deref());
        let active_session = inner.active_game.as_ref().map(|ag| ActiveSessionDto {
            game_id: ag.game_id.clone(),
            game_title: ag.game_title.clone(),
            engine_version: ag.engine_version,
            is_muted: ag.is_muted,
            is_boss_hidden: inner.boss_hidden,
        });
        let discovered_hosts = self
            .mdns
            .discovered_hosts
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();

        AppSnapshotDto {
            games: inner.games.clone(),
            archived_games: inner.archived_games.clone(),
            all_managed_entries: inner.all_managed_entries.clone(),
            pending_archives: inner.pending_archives.clone(),
            orphan_saves: inner.orphan_saves.clone(),
            prefs: inner.prefs.clone(),
            current_games_library_dir: normalize_path_str(&active_lib),
            imports_dir: normalize_path_str(&self.paths.imports_dir()),
            active_session,
            wifi_status: self.wifi_server.status(),
            discovered_hosts,
            is_extracting: inner.is_extracting,
            extraction_progress: inner.extraction_progress,
            extraction_status: inner.extraction_status.clone(),
        }
    }

    // ========================================================================
    // Global Boss Key Toggle (Instant Hide/Mute <-> Restore)
    // ========================================================================

    pub fn toggle_boss_stealth(&self, app: &AppHandle) {
        let (now_hidden, game_pid, restore_main) = {
            let mut inner = self.inner.lock().unwrap();
            inner.boss_hidden = !inner.boss_hidden;
            let hiding = inner.boss_hidden;
            let pid = inner.active_game.as_ref().map(|g| g.pid);

            if hiding {
                inner.main_was_visible_before_boss = app
                    .get_webview_window("main")
                    .and_then(|w| w.is_visible().ok())
                    .unwrap_or(true);
                if let Some(ref mut ag) = inner.active_game {
                    let _ = ag.send_udp_command("BOSS_HIDE");
                }
            } else if let Some(ref mut ag) = inner.active_game {
                let _ = ag.send_udp_command("BOSS_SHOW");
            }
            (hiding, pid, inner.main_was_visible_before_boss)
        };

        if now_hidden {
            if let Some(pid) = game_pid {
                set_process_windows_visible(pid, false);
            }
            if let Some(ball) = app.get_webview_window("floating-ball") {
                let _ = ball.hide();
            }
            if let Some(main_w) = app.get_webview_window("main") {
                let _ = main_w.hide();
            }
        } else {
            if restore_main || game_pid.is_none() {
                if let Some(main_w) = app.get_webview_window("main") {
                    show_and_focus_window(&main_w);
                }
            }
            if let Some(pid) = game_pid {
                set_process_windows_visible(pid, true);
                let show_ball = self.inner.lock().unwrap().prefs.show_floating_ball;
                if show_ball {
                    if let Some(ball) = app.get_webview_window("floating-ball") {
                        show_window_no_activate(&ball);
                    }
                }
            }
        }

        self.emit_state(app);
    }

    // ========================================================================
    // Floating Ball Overlay Window Lifecycle & Positioning
    // ========================================================================

    pub fn show_floating_ball(&self, app: &AppHandle) {
        let (ratio_y, docked_right) = {
            let mut inner = self.inner.lock().unwrap();
            inner.ball_expanded = false;
            (
                inner.prefs.floating_ball_ratio_y,
                inner.prefs.floating_ball_docked_right,
            )
        };

        let ball_win = if let Some(existing) = app.get_webview_window("floating-ball") {
            existing
        } else {
            let Ok(created) = WebviewWindowBuilder::new(
                app,
                "floating-ball",
                WebviewUrl::App("index.html?window=ball".into()),
            )
            .title("FileBox HUD")
            .inner_size(64.0, 64.0)
            .decorations(false)
            .transparent(true)
            .always_on_top(true)
            .skip_taskbar(true)
            .resizable(false)
            .focused(false)
            .visible(false)
            .shadow(false)
            .build() else {
                return;
            };
            created
        };

        apply_floating_ball_win32_style(&ball_win);

        let scale = ball_win.scale_factor().unwrap_or(1.0);
        let w = (64.0 * scale).round() as i32;
        let h = (64.0 * scale).round() as i32;
        let margin = (10.0 * scale).round() as i32;
        let (wx, wy, ww, wh) = get_primary_work_area();

        let x = if docked_right {
            wx + ww - w - margin
        } else {
            wx + margin
        };
        let y = wy + ((ratio_y.clamp(0.05, 0.95) * ((wh - h).max(1) as f64)).round() as i32);

        set_window_rect_no_activate(&ball_win, x, y, w, h);
        show_window_no_activate(&ball_win);
        let _ = app.emit("filebox://ball-updated", ());
    }

    pub fn close_floating_ball(&self, app: &AppHandle) {
        if let Some(ball) = app.get_webview_window("floating-ball") {
            let _ = ball.hide();
        }
    }

    // ========================================================================
    // Game Process Launching (Local & Zero-Download LAN Streaming)
    // ========================================================================

    pub fn launch_game_internal(
        self: &Arc<Self>,
        app: &AppHandle,
        game_id: &str,
        resume_snapshot: bool,
        remote_item: Option<RemoteGameItem>,
    ) -> Result<(), String> {
        // Check if a game is already running -> activate if same, else snapshot-quit & hot-switch
        let target_session_id = if let Some(ref ri) = remote_item {
            format!("remote::{}", ri.id)
        } else {
            game_id.to_string()
        };

        {
            let mut inner = self.inner.lock().unwrap();
            let local_next_title = inner
                .games
                .iter()
                .find(|g| g.id == game_id)
                .map(|g| g.display_title.clone());

            if inner.active_game.is_some() {
                let is_same = inner
                    .active_game
                    .as_ref()
                    .map(|c| c.game_id == target_session_id)
                    .unwrap_or(false);

                if is_same {
                    let (pid, title) = {
                        let current = inner.active_game.as_mut().unwrap();
                        let _ = current.send_udp_command("ACTIVATE");
                        (current.pid, current.game_title.clone())
                    };
                    set_process_windows_visible(pid, true);
                    drop(inner);
                    self.emit_toast(app, format!("已将「{}」切回前台", title));
                    return Ok(());
                }

                let next_title = remote_item
                    .as_ref()
                    .map(|r| r.title.clone())
                    .or(local_next_title)
                    .unwrap_or_else(|| game_id.to_string());

                let cur_title = {
                    let current = inner.active_game.as_mut().unwrap();
                    let t = current.game_title.clone();
                    let _ = current.send_udp_command("SNAPSHOT_QUIT");
                    t
                };

                inner.pending_launch = Some(PendingLaunchSpec {
                    game_id: game_id.to_string(),
                    resume_snapshot,
                    remote_item,
                });
                drop(inner);
                self.emit_toast(
                    app,
                    format!(
                        "正在自动保存「{}」实时快照并无缝切换至「{}」…",
                        cur_title, next_title
                    ),
                );
                return Ok(());
            }
        }

        let (
            engine_ver,
            game_title,
            game_base,
            game_dir,
            save_dir,
            remote_env,
            start_muted,
            hide_taskbar,
            show_ball,
        ) = {
            let mut inner = self.inner.lock().unwrap();
            let start_muted = inner.prefs.start_game_muted;
            let hide_taskbar = inner.prefs.hide_game_taskbar_icon;
            let show_ball = inner.prefs.show_floating_ball;

            if let Some(ref item) = remote_item {
                let server_url = inner
                    .prefs
                    .remote_server_url
                    .trim()
                    .trim_end_matches('/')
                    .to_string();
                if server_url.is_empty() {
                    return Err("请先连接局域网 FileBox 主机".to_string());
                }
                let safe_id = sanitize_windows_folder_name(&item.id);
                let stub_base = self.paths.remote_stubs_dir().join(&safe_id);
                let stub_game_dir = stub_base.join("game");
                let s_dir = self.paths.saves_dir().join(&safe_id);
                let cache_dir = stub_base.join("stream_cache");
                let _ = fs::create_dir_all(&stub_game_dir);
                let _ = fs::create_dir_all(&s_dir);
                let _ = fs::create_dir_all(&cache_dir);

                (
                    item.engine_version(),
                    format!("{} (局域网直玩)", item.title),
                    stub_base,
                    stub_game_dir,
                    s_dir,
                    Some((
                        server_url,
                        item.id.clone(),
                        cache_dir,
                        inner.prefs.remote_cache_limit_mb,
                    )),
                    start_muted,
                    hide_taskbar,
                    show_ball,
                )
            } else {
                let entry = inner
                    .games
                    .iter()
                    .find(|g| g.id == game_id && g.source_exists)
                    .cloned()
                    .ok_or_else(|| {
                        "该游戏已处于归档/移除状态，请重新导入游戏包，或前往「局域网直玩」连接主机直接续玩。"
                            .to_string()
                    })?;

                if let Some(rec) = inner.records_map.get_mut(game_id) {
                    rec.last_played_at = Some(Utc::now());
                    rec.launch_count += 1;
                    Self::save_records(&self.paths, &inner.records_map);
                }

                let s_dir = self.paths.saves_dir().join(&entry.id);
                let _ = fs::create_dir_all(&s_dir);

                (
                    entry.effective_engine,
                    entry.display_title,
                    PathBuf::from(&entry.root_path),
                    PathBuf::from(&entry.game_dir_path),
                    s_dir,
                    None,
                    start_muted,
                    hide_taskbar,
                    show_ball,
                )
            }
        };

        let pyw_bin = self.paths.engine_pythonw_bin(engine_ver);
        let engine_root = self.paths.engine_root(engine_ver);
        let bootstrap = self.paths.bootstrap_py();

        if !pyw_bin.is_file() {
            return Err(format!(
                "未找到 {} 局部运行组件 ({})。\n请先运行 windows\\setup.bat 自动拉取内置双引擎。",
                engine_ver.as_str(),
                pyw_bin.display()
            ));
        }

        let token = Uuid::new_v4().to_string().replace('-', "");
        let ctrl_file = self
            .paths
            .run_dir()
            .join(format!("ctrl_{}.txt", Uuid::new_v4()));
        let _ = fs::remove_file(&ctrl_file);

        let mut cmd = Command::new(&pyw_bin);
        cmd.args(["-O", &bootstrap.to_string_lossy()])
            .current_dir(&game_base)
            .env("FILEBOX_ENGINE_ROOT", &engine_root)
            .env("FILEBOX_GAME_BASE", &game_base)
            .env("FILEBOX_GAME_DIR", &game_dir)
            .env("FILEBOX_SAVE_DIR", &save_dir)
            .env("FILEBOX_CTRL_FILE", &ctrl_file)
            .env("FILEBOX_CTRL_TOKEN", &token)
            .env("FILEBOX_INITIAL_MUTE", if start_muted { "1" } else { "0" })
            .env(
                "FILEBOX_RESUME_SNAPSHOT",
                if resume_snapshot { "1" } else { "0" },
            )
            .env(
                "FILEBOX_HIDE_TASKBAR",
                if hide_taskbar { "1" } else { "0" },
            )
            .env("FILEBOX_PARENT_PID", std::process::id().to_string());

        if let Some((srv_url, r_gid, r_cache, r_mb)) = remote_env {
            cmd.env("FILEBOX_REMOTE_URL", srv_url)
                .env("FILEBOX_REMOTE_GAME_ID", r_gid)
                .env("FILEBOX_REMOTE_CACHE_DIR", r_cache)
                .env("FILEBOX_REMOTE_CACHE_MB", r_mb.to_string());
        }

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("启动游戏引擎失败：{}", e))?;
        let child_pid = child.id();

        {
            let mut inner = self.inner.lock().unwrap();
            inner.boss_hidden = false;
            inner.active_game = Some(RunningGameProcess {
                game_id: target_session_id.clone(),
                game_title,
                engine_version: engine_ver,
                is_muted: start_muted,
                pid: child_pid,
                ctrl_file: ctrl_file.clone(),
                ctrl_token: token,
            });
        }

        self.refresh_all_internal();
        if show_ball {
            self.show_floating_ball(app);
        }
        self.emit_state(app);

        // Spawn process exit watcher for snapshot refresh & hot-switch continuation
        let core_cl = Arc::clone(self);
        let app_cl = app.clone();
        std::thread::spawn(move || {
            let _ = child.wait();
            let _ = fs::remove_file(&ctrl_file);

            let next_launch = {
                let mut inner = core_cl.inner.lock().unwrap();
                if inner
                    .active_game
                    .as_ref()
                    .map(|g| g.pid == child_pid)
                    .unwrap_or(false)
                {
                    inner.active_game = None;
                }
                inner.boss_hidden = false;
                inner.pending_launch.take()
            };

            core_cl.close_floating_ball(&app_cl);
            core_cl.refresh_all_internal();
            core_cl.emit_state(&app_cl);

            if let Some(spec) = next_launch {
                if let Err(err) = core_cl.launch_game_internal(
                    &app_cl,
                    &spec.game_id,
                    spec.resume_snapshot,
                    spec.remote_item,
                ) {
                    core_cl.emit_error(&app_cl, err);
                }
            }
        });

        Ok(())
    }

    pub fn graceful_suspend_on_exit(&self) {
        let mut active_opt = self.inner.lock().unwrap().active_game.take();
        if let Some(ref mut ag) = active_opt {
            let _ = ag.send_udp_command("SNAPSHOT_QUIT");
            let start = Instant::now();
            while start.elapsed() < Duration::from_millis(1600) {
                if !ag.ctrl_file.exists() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(60));
            }
            let _ = Command::new("taskkill")
                .args(["/F", "/T", "/PID", &ag.pid.to_string()])
                .creation_flags(CREATE_NO_WINDOW_FLAG)
                .status();
        }
    }

    // ========================================================================
    // Extraction Pipeline (Probe -> Auto Password Trial -> Extract -> Nested Relay)
    // ========================================================================

    pub fn start_extraction_flow(self: &Arc<Self>, app: &AppHandle, group: ArchiveGroup) {
        {
            let mut inner = self.inner.lock().unwrap();
            if inner.is_extracting {
                drop(inner);
                self.emit_error(app, "当前已有后台任务正在进行中，请稍候。");
                return;
            }
            if !group.missing_volume_names.is_empty() {
                let list = group
                    .missing_volume_names
                    .iter()
                    .take(5)
                    .cloned()
                    .collect::<Vec<_>>()
                    .join("\n• ");
                drop(inner);
                self.emit_error(
                    app,
                    format!(
                        "分卷压缩包不完整，缺少以下分卷：\n• {}\n\n请补齐全部同组分卷后再解压。",
                        list
                    ),
                );
                return;
            }

            inner.is_extracting = true;
            inner.extraction_progress = 0.01;
            inner.extraction_status = format!("正在预检 {}…", group.base_title);
        }
        self.emit_state(app);

        let saved_pws = self.inner.lock().unwrap().prefs.saved_passwords.clone();
        let core_cl = Arc::clone(self);
        let app_cl = app.clone();

        std::thread::spawn(move || {
            let probe = probe_archive(&core_cl.paths, &group, &saved_pws);
            match probe {
                ArchiveProbeResult::Ready { uncompressed_bytes } => {
                    core_cl.execute_extraction_blocking(
                        &app_cl,
                        group,
                        None,
                        uncompressed_bytes,
                        None,
                    );
                }
                ArchiveProbeResult::UnlockedWithSavedPassword {
                    password,
                    uncompressed_bytes,
                } => {
                    core_cl.emit_toast(
                        &app_cl,
                        format!("已用密码本自动匹配解锁：{}", group.base_title),
                    );
                    core_cl.execute_extraction_blocking(
                        &app_cl,
                        group,
                        Some(password),
                        uncompressed_bytes,
                        None,
                    );
                }
                ArchiveProbeResult::RequiresPassword => {
                    {
                        let mut inner = core_cl.inner.lock().unwrap();
                        inner.is_extracting = false;
                        inner.password_staging_cleanup = None;
                        inner.pending_password_group = Some(group.clone());
                    }
                    core_cl.emit_state(&app_cl);
                    let _ = app_cl.emit(
                        "filebox://password-prompt",
                        PasswordPromptEvent {
                            group,
                            error_message: None,
                        },
                    );
                }
                ArchiveProbeResult::MissingVolumes(missing) => {
                    core_cl.inner.lock().unwrap().is_extracting = false;
                    core_cl.emit_state(&app_cl);
                    core_cl.emit_error(&app_cl, format!("缺少分卷：{}", missing.join(", ")));
                }
                ArchiveProbeResult::Failed(msg) => {
                    core_cl.inner.lock().unwrap().is_extracting = false;
                    core_cl.emit_state(&app_cl);
                    core_cl.emit_error(&app_cl, msg);
                }
            }
        });
    }

    fn execute_extraction_blocking(
        self: &Arc<Self>,
        app: &AppHandle,
        group: ArchiveGroup,
        password: Option<String>,
        estimated_bytes: u64,
        staging_to_clean: Option<PathBuf>,
    ) {
        let token = ExtractionCancelToken::new();
        let (saved_pws, lib_dir, strip_shell) = {
            let mut inner = self.inner.lock().unwrap();
            inner.cancel_token = Some(token.clone());
            inner.is_extracting = true;
            inner.extraction_progress = 0.02;
            inner.extraction_status = format!("正在解压 {}…", group.base_title);
            (
                inner.prefs.saved_passwords.clone(),
                self.paths
                    .active_games_library_dir(inner.prefs.custom_games_library_path.as_deref()),
                inner.prefs.strip_redundant_shell_on_extract,
            )
        };
        self.emit_state(app);

        let core_prog = Arc::clone(self);
        let app_prog = app.clone();
        let outcome = extract_group(
            &self.paths,
            &group,
            password.as_deref(),
            &saved_pws,
            estimated_bytes,
            &lib_dir,
            strip_shell,
            &token,
            move |pct, msg| {
                {
                    let mut inner = core_prog.inner.lock().unwrap();
                    inner.extraction_progress = pct;
                    inner.extraction_status = msg;
                }
                core_prog.emit_state(&app_prog);
            },
        );

        match outcome {
            Ok(ExtractionOutcome::Installed(bundle)) => {
                if let Some(ref st) = staging_to_clean {
                    let _ = fs::remove_dir_all(st);
                }
                {
                    let mut inner = self.inner.lock().unwrap();
                    inner.is_extracting = false;
                    inner.cancel_token = None;
                    if let Some(ref pw) = password {
                        if !pw.is_empty() {
                            inner.prefs.saved_passwords.retain(|x| x != pw);
                            inner.prefs.saved_passwords.insert(0, pw.clone());
                            inner.prefs.saved_passwords.truncate(25);
                            Self::save_prefs(&self.paths, &inner.prefs);
                        }
                    }
                    let label = format!("解压自 {}", bundle.source_archive_name);
                    for g_root in &bundle.game_roots {
                        self.register_or_update_record_locked(
                            &mut inner,
                            &bundle.extracted_root,
                            g_root,
                            &label,
                        );
                    }
                }
                self.refresh_all_internal();
                self.emit_state(app);

                if bundle.stripped_shell_bytes > 0 {
                    self.emit_toast(
                        app,
                        format!(
                            "导入成功！自动剥离无用废壳立省 {}",
                            format_bytes(bundle.stripped_shell_bytes)
                        ),
                    );
                } else {
                    self.emit_toast(
                        app,
                        format!("成功解压导入 {} 款游戏！", bundle.game_roots.len()),
                    );
                }

                if staging_to_clean.is_none() {
                    let _ = app.emit("filebox://cleanup-archive", CleanupArchiveEvent { group });
                }
            }
            Ok(ExtractionOutcome::NestedNeedsPassword {
                nested_group,
                staging_dir,
            }) => {
                {
                    let mut inner = self.inner.lock().unwrap();
                    inner.is_extracting = false;
                    inner.cancel_token = None;
                    if let Some(ref pw) = password {
                        if !pw.is_empty() {
                            inner.prefs.saved_passwords.retain(|x| x != pw);
                            inner.prefs.saved_passwords.insert(0, pw.clone());
                            inner.prefs.saved_passwords.truncate(25);
                            Self::save_prefs(&self.paths, &inner.prefs);
                        }
                    }
                    inner.password_staging_cleanup = Some(staging_dir);
                    inner.pending_password_group = Some(nested_group.clone());
                }
                self.emit_state(app);
                let msg = format!(
                    "检测到内层加密压缩包（{}），请输入内层密码",
                    nested_group.base_title
                );
                let _ = app.emit(
                    "filebox://password-prompt",
                    PasswordPromptEvent {
                        group: nested_group,
                        error_message: Some(msg),
                    },
                );
            }
            Err(ExtractError::WrongPassword) => {
                {
                    let mut inner = self.inner.lock().unwrap();
                    inner.is_extracting = false;
                    inner.cancel_token = None;
                    inner.password_staging_cleanup = staging_to_clean;
                    inner.pending_password_group = Some(group.clone());
                }
                self.emit_state(app);
                let _ = app.emit(
                    "filebox://password-prompt",
                    PasswordPromptEvent {
                        group,
                        error_message: Some(
                            "密码错误，请重新输入（注意大小写或多余空格）".to_string(),
                        ),
                    },
                );
            }
            Err(ExtractError::Cancelled) => {
                if let Some(st) = staging_to_clean {
                    let _ = fs::remove_dir_all(st);
                }
                {
                    let mut inner = self.inner.lock().unwrap();
                    inner.is_extracting = false;
                    inner.cancel_token = None;
                }
                self.refresh_all_internal();
                self.emit_state(app);
                self.emit_toast(app, "已取消解压并清理临时文件");
            }
            Err(ExtractError::Other(msg)) => {
                if let Some(st) = staging_to_clean {
                    let _ = fs::remove_dir_all(st);
                }
                {
                    let mut inner = self.inner.lock().unwrap();
                    inner.is_extracting = false;
                    inner.cancel_token = None;
                }
                self.refresh_all_internal();
                self.emit_state(app);
                self.emit_error(app, msg);
            }
        }
    }
}

// ============================================================================
// Tauri Commands Exposed to React Frontend
// ============================================================================

#[tauri::command]
fn get_app_snapshot(core: State<'_, Arc<AppCore>>) -> AppSnapshotDto {
    core.snapshot_dto()
}

#[tauri::command]
fn refresh_all(app: AppHandle, core: State<'_, Arc<AppCore>>) -> AppSnapshotDto {
    core.refresh_all_internal();
    core.emit_state(&app);
    core.snapshot_dto()
}

#[tauri::command]
async fn pick_and_import_files(app: AppHandle, core: State<'_, Arc<AppCore>>) -> Result<(), String> {
    let picked = tokio::task::spawn_blocking(|| {
        rfd::FileDialog::new()
            .set_title("选择压缩包（可多选分卷或伪装包）")
            .pick_files()
    })
    .await
    .map_err(|e| e.to_string())?;

    if let Some(files) = picked {
        let strs: Vec<String> = files
            .into_iter()
            .map(|p| p.to_string_lossy().to_string())
            .collect();
        import_external_paths(app, core, strs)?;
    }
    Ok(())
}

#[tauri::command]
async fn pick_and_import_folder(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
) -> Result<(), String> {
    let picked = tokio::task::spawn_blocking(|| {
        rfd::FileDialog::new()
            .set_title("选择已解压的 Ren'Py 游戏文件夹")
            .pick_folders()
    })
    .await
    .map_err(|e| e.to_string())?;

    if let Some(folders) = picked {
        let strs: Vec<String> = folders
            .into_iter()
            .map(|p| p.to_string_lossy().to_string())
            .collect();
        import_external_paths(app, core, strs)?;
    }
    Ok(())
}

#[tauri::command]
fn import_external_paths(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    paths: Vec<String>,
) -> Result<(), String> {
    let mut non_game_paths: Vec<PathBuf> = Vec::new();
    let mut registered_count = 0usize;

    {
        let mut inner = core.inner.lock().unwrap();
        for raw in paths {
            let pb = PathBuf::from(&raw);
            if pb.is_dir() {
                let roots = scanner::find_game_roots(&pb);
                if !roots.is_empty() {
                    for r in roots {
                        core.register_or_update_record_locked(
                            &mut inner,
                            &pb,
                            &r,
                            "外部文件夹导入",
                        );
                        registered_count += 1;
                    }
                    continue;
                }
            }
            non_game_paths.push(pb);
        }
    }

    if registered_count > 0 {
        core.refresh_all_internal();
        core.emit_state(&app);
        core.emit_toast(
            &app,
            format!("已加入书架与管理列表（共 {} 款游戏）", registered_count),
        );
    }

    if non_game_paths.is_empty() {
        return Ok(());
    }

    // If user selected/dropped a single split volume, auto-group sibling volumes in its parent folder!
    if non_game_paths.len() == 1 && non_game_paths[0].is_file() {
        let single = &non_game_paths[0];
        let single_norm = normalize_path_str(single);
        if let Some(parent) = single.parent() {
            if let Ok(entries) = fs::read_dir(parent) {
                let siblings: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
                let all_groups = scan_archive_groups(&siblings, true);
                if let Some(matched) = all_groups.into_iter().find(|g| {
                    g.volume_paths
                        .iter()
                        .any(|vp| vp.eq_ignore_ascii_case(&single_norm))
                }) {
                    core.start_extraction_flow(&app, matched);
                    return Ok(());
                }
            }
        }
    }

    let groups = scan_archive_groups(&non_game_paths, true);
    let Some(first_group) = groups.into_iter().next() else {
        core.emit_error(&app, "未识别到支持的压缩包或标准 Ren'Py 游戏目录。");
        return Ok(());
    };

    core.start_extraction_flow(&app, first_group);
    Ok(())
}

#[tauri::command]
fn start_pending_extraction(app: AppHandle, core: State<'_, Arc<AppCore>>, group_id: String) {
    let found = core
        .inner
        .lock()
        .unwrap()
        .pending_archives
        .iter()
        .find(|g| g.id == group_id)
        .cloned();
    if let Some(g) = found {
        core.start_extraction_flow(&app, g);
    }
}

#[tauri::command]
fn submit_extraction_password(app: AppHandle, core: State<'_, Arc<AppCore>>, password: String) {
    let pw = password.trim_matches('\r').trim_matches('\n').to_string();
    if pw.is_empty() {
        return;
    }
    let (group_opt, staging_opt) = {
        let mut inner = core.inner.lock().unwrap();
        (
            inner.pending_password_group.take(),
            inner.password_staging_cleanup.take(),
        )
    };
    if let Some(group) = group_opt {
        let core_cl = Arc::clone(&*core);
        std::thread::spawn(move || {
            core_cl.execute_extraction_blocking(&app, group, Some(pw), 0, staging_opt);
        });
    }
}

#[tauri::command]
fn cancel_password_prompt(app: AppHandle, core: State<'_, Arc<AppCore>>) {
    let staging = {
        let mut inner = core.inner.lock().unwrap();
        inner.pending_password_group = None;
        inner.password_staging_cleanup.take()
    };
    if let Some(st) = staging {
        let _ = fs::remove_dir_all(st);
    }
    core.emit_state(&app);
}

#[tauri::command]
fn cancel_active_task(core: State<'_, Arc<AppCore>>) {
    let tok = core.inner.lock().unwrap().cancel_token.clone();
    if let Some(t) = tok {
        t.cancel();
    }
}

#[tauri::command]
fn trash_archive_group(app: AppHandle, core: State<'_, Arc<AppCore>>, volume_paths: Vec<String>, formatted_size: String) {
    for vp in volume_paths {
        let p = PathBuf::from(&vp);
        if p.exists() {
            let _ = trash::delete(&p);
        }
    }
    core.refresh_all_internal();
    core.emit_state(&app);
    core.emit_toast(&app, format!("已将原压缩包移至回收站，释放 {}", formatted_size));
}

#[tauri::command]
fn launch_game(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    game_id: String,
    resume_snapshot: bool,
) -> Result<(), String> {
    core.launch_game_internal(&app, &game_id, resume_snapshot, None)
}

#[tauri::command]
fn launch_remote_game(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    item: RemoteGameItem,
    resume_snapshot: bool,
) -> Result<(), String> {
    core.launch_game_internal(&app, &item.id.clone(), resume_snapshot, Some(item))
}

#[tauri::command]
fn send_session_command(app: AppHandle, core: State<'_, Arc<AppCore>>, cmd: String) {
    let pid_opt = {
        let mut inner = core.inner.lock().unwrap();
        if let Some(ref mut ag) = inner.active_game {
            let _ = ag.send_udp_command(&cmd);
            Some(ag.pid)
        } else {
            None
        }
    };
    if cmd == "ACTIVATE" {
        if let Some(pid) = pid_opt {
            set_process_windows_visible(pid, true);
        }
    }
    core.emit_state(&app);
    let _ = app.emit("filebox://ball-updated", ());
}

#[tauri::command]
fn trigger_boss_key_manual(app: AppHandle, core: State<'_, Arc<AppCore>>) {
    core.toggle_boss_stealth(&app);
}

#[tauri::command]
fn clear_snapshot(app: AppHandle, core: State<'_, Arc<AppCore>>, game_id: String, title: String) {
    let save_dir = core.paths.saves_dir().join(&game_id);
    for f in snapshot_files_in(&save_dir) {
        let _ = fs::remove_file(f);
    }
    core.refresh_all_internal();
    core.emit_state(&app);
    core.emit_toast(&app, format!("已清除「{}」的实时快照", title));
}

#[tauri::command]
fn strip_shell_manual(app: AppHandle, core: State<'_, Arc<AppCore>>, game_id: String) {
    let root_opt = core
        .inner
        .lock()
        .unwrap()
        .games
        .iter()
        .find(|g| g.id == game_id && g.source_exists)
        .map(|g| PathBuf::from(&g.root_path));

    if let Some(root) = root_opt {
        let freed = scanner::persist_engine_hint_and_strip_shell(&root);
        core.refresh_all_internal();
        core.emit_state(&app);
        if freed > 0 {
            core.emit_toast(
                &app,
                format!("已剥离冗余外壳文件，无损释放 {}", format_bytes(freed)),
            );
        } else {
            core.emit_toast(&app, "该游戏目录已是纯净状态，无需剥壳");
        }
    }
}

#[tauri::command]
fn slim_game_webp(app: AppHandle, core: State<'_, Arc<AppCore>>, game_id: String) {
    let game_opt = {
        let mut inner = core.inner.lock().unwrap();
        if inner.is_extracting {
            drop(inner);
            core.emit_error(&app, "当前已有后台任务正在执行，请稍候。");
            return;
        }
        let found = inner
            .games
            .iter()
            .find(|g| g.id == game_id && g.source_exists)
            .cloned();
        if let Some(ref g) = found {
            inner.is_extracting = true;
            inner.extraction_progress = 0.02;
            inner.extraction_status = format!("正在启动视觉无损 WebP 瘦身：{}…", g.display_title);
        }
        found
    };

    let Some(game) = game_opt else {
        return;
    };
    core.emit_state(&app);

    let py_bin = core.paths.engine_console_python_bin(EngineVersion::RenPy8);
    let eng_root = core.paths.engine_root(EngineVersion::RenPy8);
    let slimmer = core.paths.slimmer_py();
    if !py_bin.is_file() {
        core.inner.lock().unwrap().is_extracting = false;
        core.emit_state(&app);
        core.emit_error(
            &app,
            "未找到局部 Ren'Py 8 Python 运行时，请先执行 setup.bat 初始化环境。",
        );
        return;
    }

    let token = ExtractionCancelToken::new();
    core.inner.lock().unwrap().cancel_token = Some(token.clone());
    let core_cl = Arc::clone(&*core);

    std::thread::spawn(move || {
        let mut child = match Command::new(&py_bin)
            .args([&slimmer.to_string_lossy().to_string(), &game.game_dir_path, "85"])
            .env("FILEBOX_ENGINE_ROOT", &eng_root)
            .env("SDL_VIDEODRIVER", "dummy")
            .env("SDL_AUDIODRIVER", "dummy")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .creation_flags(CREATE_NO_WINDOW_FLAG)
            .spawn()
        {
            Ok(c) => c,
            Err(e) => {
                let mut inner = core_cl.inner.lock().unwrap();
                inner.is_extracting = false;
                inner.cancel_token = None;
                drop(inner);
                core_cl.emit_state(&app);
                core_cl.emit_error(&app, format!("瘦身进程启动失败：{}", e));
                return;
            }
        };

        token
            .active_pid
            .store(child.id(), std::sync::atomic::Ordering::SeqCst);

        let mut saved_bytes: u64 = 0;
        let mut converted_count: u64 = 0;

        if let Some(stdout) = child.stdout.take() {
            let reader = BufReader::new(stdout);
            for line in reader.lines().flatten() {
                if let Some(rest) = line.strip_prefix("PROGRESS:") {
                    let mut parts = rest.splitn(2, ':');
                    if let (Some(p_str), Some(msg)) = (parts.next(), parts.next()) {
                        if let Ok(pct) = p_str.parse::<f64>() {
                            {
                                let mut inner = core_cl.inner.lock().unwrap();
                                inner.extraction_progress = (pct / 100.0).clamp(0.01, 0.99);
                                inner.extraction_status = msg.to_string();
                            }
                            core_cl.emit_state(&app);
                        }
                    }
                } else if let Some(json_str) = line.strip_prefix("RESULT:") {
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(json_str) {
                        saved_bytes = val.get("savedBytes").and_then(|v| v.as_u64()).unwrap_or(0);
                        converted_count =
                            val.get("converted").and_then(|v| v.as_u64()).unwrap_or(0);
                    }
                }
            }
        }

        let _ = child.wait();
        {
            let mut inner = core_cl.inner.lock().unwrap();
            inner.is_extracting = false;
            inner.cancel_token = None;
        }
        core_cl.refresh_all_internal();
        core_cl.emit_state(&app);

        if token.is_cancelled() {
            core_cl.emit_toast(&app, "已停止瘦身操作");
        } else if converted_count > 0 {
            core_cl.emit_toast(
                &app,
                format!(
                    "瘦身完成！重编码 {} 张图片，成功节省 {}",
                    converted_count,
                    format_bytes(saved_bytes)
                ),
            );
        } else {
            core_cl.emit_toast(&app, "检查完毕：包内图片已是最优体积，无需重编码");
        }
    });
}

#[tauri::command]
fn set_engine_override(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    game_id: String,
    override_mode: EngineOverride,
) {
    {
        let mut inner = core.inner.lock().unwrap();
        if let Some(rec) = inner.records_map.get_mut(&game_id) {
            rec.engine_override = override_mode;
            AppCore::save_records(&core.paths, &inner.records_map);
        }
    }
    core.refresh_all_internal();
    core.emit_state(&app);
}

#[tauri::command]
fn rename_game(app: AppHandle, core: State<'_, Arc<AppCore>>, game_id: String, new_title: String) {
    {
        let mut inner = core.inner.lock().unwrap();
        if let Some(rec) = inner.records_map.get_mut(&game_id) {
            let trimmed = new_title.trim();
            rec.custom_title = if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_string())
            };
            AppCore::save_records(&core.paths, &inner.records_map);
        }
    }
    core.refresh_all_internal();
    core.emit_state(&app);
}

#[tauri::command]
fn perform_delete_action(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    game_ids: Vec<String>,
    mode: String, // "listOnly" | "archive" | "deleteWithFiles"
    also_delete_saves: bool,
) {
    let mut trashed_paths = HashSet::new();
    let mut total_freed: u64 = 0;

    {
        let mut inner = core.inner.lock().unwrap();
        let target_entries: Vec<GameEntry> = inner
            .all_managed_entries
            .iter()
            .filter(|e| game_ids.contains(&e.id))
            .cloned()
            .collect();

        match mode.as_str() {
            "listOnly" => {
                for entry in &target_entries {
                    let ext_std = normalize_path_str(Path::new(&entry.extracted_root_path));
                    inner.prefs.ignored_source_paths.insert(ext_std);
                    inner.records_map.remove(&entry.id);
                }
                AppCore::save_prefs(&core.paths, &inner.prefs);
                AppCore::save_records(&core.paths, &inner.records_map);
                drop(inner);
                core.refresh_all_internal();
                core.emit_state(&app);
                core.emit_toast(
                    &app,
                    format!(
                        "已从列表中移除 {} 条记录（源文件夹与存档均已保留）",
                        target_entries.len()
                    ),
                );
                return;
            }
            "archive" => {
                for entry in &target_entries {
                    core.cache_cover_icon_if_available(&entry.id, entry.icon_file_path.as_deref());
                    let ext_pb = PathBuf::from(&entry.extracted_root_path);
                    let norm = normalize_path_str(&ext_pb).to_lowercase();
                    if trashed_paths.insert(norm) && ext_pb.exists() {
                        total_freed += entry.game_bytes;
                        let _ = trash::delete(&ext_pb);
                    }
                    if let Some(rec) = inner.records_map.get_mut(&entry.id) {
                        rec.is_archived = true;
                    }
                }
                AppCore::save_records(&core.paths, &inner.records_map);
                drop(inner);
                core.refresh_all_internal();
                core.emit_state(&app);
                core.emit_toast(
                    &app,
                    format!(
                        "已归档释放 {} 空间，封面卡片与实时快照已完好保留！",
                        format_bytes(total_freed)
                    ),
                );
                return;
            }
            _ => {
                for entry in &target_entries {
                    let ext_pb = PathBuf::from(&entry.extracted_root_path);
                    let norm = normalize_path_str(&ext_pb);
                    if trashed_paths.insert(norm.to_lowercase()) && ext_pb.exists() {
                        let _ = trash::delete(&ext_pb);
                    }
                    if also_delete_saves {
                        let save_dir = core.paths.saves_dir().join(&entry.id);
                        if save_dir.exists() {
                            let _ = trash::delete(&save_dir);
                        }
                    }
                    inner.prefs.ignored_source_paths.remove(&norm);
                    inner.records_map.remove(&entry.id);
                }
                AppCore::save_prefs(&core.paths, &inner.prefs);
                AppCore::save_records(&core.paths, &inner.records_map);
            }
        }
    }

    core.refresh_all_internal();
    core.emit_state(&app);
    let save_note = if also_delete_saves {
        "及独立存档"
    } else {
        "（独立存档已保留）"
    };
    core.emit_toast(
        &app,
        format!("已删除列表记录并将源文件夹移至回收站{}", save_note),
    );
}

#[tauri::command]
fn restore_ignored_folders(app: AppHandle, core: State<'_, Arc<AppCore>>) {
    {
        let mut inner = core.inner.lock().unwrap();
        inner.prefs.ignored_source_paths.clear();
        AppCore::save_prefs(&core.paths, &inner.prefs);
    }
    core.refresh_all_internal();
    core.emit_state(&app);
    core.emit_toast(&app, "已恢复扫描全部本地游戏目录");
}

#[tauri::command]
async fn export_saves_backup(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    game_id: String,
) -> Result<(), String> {
    let save_dir = core.paths.saves_dir().join(&game_id);
    if !save_dir.is_dir() {
        core.emit_error(&app, "该游戏暂无存档文件。");
        return Ok(());
    }

    let default_name = format!("{}_存档备份.zip", sanitize_windows_folder_name(&game_id));
    let out_opt = tokio::task::spawn_blocking(move || {
        rfd::FileDialog::new()
            .set_title("导出独立存档备份")
            .set_file_name(&default_name)
            .add_filter("ZIP 压缩包", &["zip"])
            .save_file()
    })
    .await
    .map_err(|e| e.to_string())?;

    let Some(out_path) = out_opt else {
        return Ok(());
    };

    let _ = fs::remove_file(&out_path);
    let sevenz = core.paths.seven_zip_bin();
    let out_cl = out_path.clone();
    let ok = tokio::task::spawn_blocking(move || {
        Command::new(sevenz)
            .args(["a", "-tzip", "-y"])
            .arg(&out_cl)
            .arg(&save_dir)
            .creation_flags(CREATE_NO_WINDOW_FLAG)
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    })
    .await
    .unwrap_or(false);

    if ok {
        let fname = out_path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("存档备份.zip");
        core.emit_toast(&app, format!("存档备份已导出至 {}", fname));
    } else {
        core.emit_error(&app, "打包存档备份失败，请确认局部 7z.exe 组件已就绪。");
    }
    Ok(())
}

#[tauri::command]
fn delete_orphan_save(app: AppHandle, core: State<'_, Arc<AppCore>>, save_path: String) {
    let p = PathBuf::from(&save_path);
    if p.exists() {
        let _ = trash::delete(&p);
    }
    core.refresh_all_internal();
    core.emit_state(&app);
}

#[tauri::command]
fn open_in_explorer(app: AppHandle, core: State<'_, Arc<AppCore>>, path: String, select_item: bool) {
    let pb = PathBuf::from(&path);
    if !pb.exists() {
        let _ = fs::create_dir_all(&pb);
    }
    if !pb.exists() {
        core.emit_error(&app, format!("目录不存在：\n{}", path));
        return;
    }
    if select_item {
        let _ = Command::new("explorer.exe")
            .arg(format!("/select,{}", pb.display()))
            .spawn();
    } else {
        let _ = Command::new("explorer.exe").arg(&pb).spawn();
    }
}

#[tauri::command]
fn open_game_save_folder(app: AppHandle, core: State<'_, Arc<AppCore>>, game_id: String) {
    let s_dir = core.paths.saves_dir().join(&game_id);
    let _ = fs::create_dir_all(&s_dir);
    open_in_explorer(app, core, s_dir.to_string_lossy().to_string(), false);
}

#[tauri::command]
fn open_url_in_browser(url: String) {
    if url.starts_with("http://") || url.starts_with("https://") {
        let _ = Command::new("cmd")
            .args(["/C", "start", "", &url])
            .creation_flags(CREATE_NO_WINDOW_FLAG)
            .spawn();
    }
}

#[tauri::command]
async fn choose_custom_library_folder(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
) -> Result<(), String> {
    let picked = tokio::task::spawn_blocking(|| {
        rfd::FileDialog::new()
            .set_title("选择游戏解压存储库目录（可选外接移动固态硬盘 / NAS 挂载目录）")
            .pick_folder()
    })
    .await
    .map_err(|e| e.to_string())?;

    if let Some(folder) = picked {
        let norm = normalize_path_str(&folder);
        {
            let mut inner = core.inner.lock().unwrap();
            inner.prefs.custom_games_library_path = Some(norm.clone());
            AppCore::save_prefs(&core.paths, &inner.prefs);
        }
        core.refresh_all_internal();
        core.emit_state(&app);
        core.emit_toast(&app, format!("已将默认游戏库切换至：{}", norm));
    }
    Ok(())
}

#[tauri::command]
fn reset_default_library_folder(app: AppHandle, core: State<'_, Arc<AppCore>>) {
    {
        let mut inner = core.inner.lock().unwrap();
        inner.prefs.custom_games_library_path = None;
        AppCore::save_prefs(&core.paths, &inner.prefs);
    }
    core.refresh_all_internal();
    core.emit_state(&app);
    core.emit_toast(&app, "已恢复默认 Data\\Games 游戏库目录");
}

#[tauri::command]
fn update_preferences(app: AppHandle, core: State<'_, Arc<AppCore>>, prefs: AppPreferences) {
    let has_active_game = {
        let mut inner = core.inner.lock().unwrap();
        inner.prefs = prefs.clone();
        AppCore::save_prefs(&core.paths, &inner.prefs);
        inner.active_game.is_some()
    };

    if let Some(ref mgr) = *core.boss_key_mgr.lock().unwrap() {
        mgr.update_shortcut(prefs.boss_key_enabled, &prefs.boss_key_shortcut);
    }

    if has_active_game {
        if prefs.show_floating_ball {
            core.show_floating_ball(&app);
        } else {
            core.close_floating_ball(&app);
        }
    }
    core.emit_state(&app);
}

#[tauri::command]
fn add_saved_password(app: AppHandle, core: State<'_, Arc<AppCore>>, password: String) {
    let pw = password.trim().to_string();
    if pw.is_empty() {
        return;
    }
    {
        let mut inner = core.inner.lock().unwrap();
        inner.prefs.saved_passwords.retain(|x| x != &pw);
        inner.prefs.saved_passwords.insert(0, pw);
        inner.prefs.saved_passwords.truncate(25);
        AppCore::save_prefs(&core.paths, &inner.prefs);
    }
    core.emit_state(&app);
}

#[tauri::command]
fn remove_saved_password(app: AppHandle, core: State<'_, Arc<AppCore>>, password: String) {
    {
        let mut inner = core.inner.lock().unwrap();
        inner.prefs.saved_passwords.retain(|x| x != &password);
        AppCore::save_prefs(&core.paths, &inner.prefs);
    }
    core.emit_state(&app);
}

// ============================================================================
// LAN Server, mDNS Discovery & Remote Streaming / Fast Transfer Commands
// ============================================================================

#[tauri::command]
async fn toggle_wifi_server(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    enable: bool,
) -> Result<WiFiServerStatusDto, String> {
    if enable {
        let core_games = Arc::clone(&*core);
        let core_up = Arc::clone(&*core);
        let app_up = app.clone();
        let core_snap = Arc::clone(&*core);
        let app_snap = app.clone();
        let core_prog = Arc::clone(&*core);
        let app_prog = app.clone();

        let status = core
            .wifi_server
            .start(
                core.paths.clone(),
                &core.mdns,
                Arc::new(move || core_games.inner.lock().unwrap().games.clone()),
                Arc::new(move || {
                    core_up.refresh_all_internal();
                    core_up.emit_state(&app_up);
                    core_up.emit_toast(&app_up, "已收到局域网上传的文件");
                }),
                Arc::new(move || {
                    core_snap.refresh_all_internal();
                    core_snap.emit_state(&app_snap);
                    core_snap.emit_toast(&app_snap, "已同步来自局域网设备的最新游戏快照");
                }),
                Arc::new(move || {
                    core_prog.emit_state(&app_prog);
                }),
            )
            .await?;
        core.emit_state(&app);
        Ok(status)
    } else {
        let status = core.wifi_server.stop(&core.mdns);
        core.emit_state(&app);
        Ok(status)
    }
}

#[tauri::command]
fn scan_lan_hosts(app: AppHandle, core: State<'_, Arc<AppCore>>) {
    let app_cl = app.clone();
    core.mdns.refresh_browse(Arc::new(move || {
        let _ = app_cl.emit("filebox://state-updated", ());
    }));
    core.emit_state(&app);
}

#[tauri::command]
async fn fetch_remote_games(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    server_url: String,
) -> Result<Vec<RemoteGameItem>, String> {
    let raw = server_url.trim().trim_end_matches('/').to_string();
    if raw.is_empty() {
        return Err("请输入远端 FileBox 主机地址".to_string());
    }
    let normalized = if raw.starts_with("http://") || raw.starts_with("https://") {
        raw
    } else {
        format!("http://{}", raw)
    };

    {
        let mut inner = core.inner.lock().unwrap();
        inner.prefs.remote_server_url = normalized.clone();
        AppCore::save_prefs(&core.paths, &inner.prefs);
    }
    core.emit_state(&app);

    let items = fetch_remote_catalog(&normalized).await?;
    core.emit_toast(
        &app,
        format!(
            "已刷新局域网书架（共 {} 款游戏，支持流式直玩与快传）",
            items.len()
        ),
    );
    Ok(items)
}

#[tauri::command]
async fn sync_remote_saves(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    item: RemoteGameItem,
) -> Result<(), String> {
    let (server_url, local_match_id) = {
        let inner = core.inner.lock().unwrap();
        let url = inner
            .prefs
            .remote_server_url
            .trim()
            .trim_end_matches('/')
            .to_string();
        let match_id = inner
            .games
            .iter()
            .find(|g| g.id == item.id || g.display_title == item.title)
            .map(|g| g.id.clone())
            .unwrap_or_else(|| sanitize_windows_folder_name(&item.id));
        (url, match_id)
    };
    if server_url.is_empty() {
        return Err("未配置远端主机地址".to_string());
    }
    let save_dir = core.paths.saves_dir().join(&local_match_id);
    let client = build_direct_http_client(15);
    let count = pull_remote_saves(&server_url, &item.id, &save_dir, &client).await?;
    core.refresh_all_internal();
    core.emit_state(&app);
    core.emit_toast(
        &app,
        if count > 0 {
            format!("已同步 {} 个最新进度/快照文件", count)
        } else {
            "本机已是最新存档进度".to_string()
        },
    );
    Ok(())
}

#[tauri::command]
async fn fast_transfer_game(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    item: RemoteGameItem,
) -> Result<(), String> {
    let (server_url, target_lib, token) = {
        let mut inner = core.inner.lock().unwrap();
        if inner.is_extracting {
            return Err("当前已有后台任务正在执行，请稍候。".to_string());
        }
        let url = inner
            .prefs
            .remote_server_url
            .trim()
            .trim_end_matches('/')
            .to_string();
        if url.is_empty() {
            return Err("未连接局域网主机".to_string());
        }
        let tok = ExtractionCancelToken::new();
        inner.is_extracting = true;
        inner.extraction_progress = 0.01;
        inner.extraction_status = format!("正在获取《{}》快传清单…", item.title);
        inner.cancel_token = Some(tok.clone());
        let lib = core
            .paths
            .active_games_library_dir(inner.prefs.custom_games_library_path.as_deref());
        (url, lib, tok)
    };
    core.emit_state(&app);

    let safe_id = sanitize_windows_folder_name(&item.id);
    let save_dir = core.paths.saves_dir().join(&safe_id);
    let core_prog = Arc::clone(&*core);
    let app_prog = app.clone();

    let res = fast_transfer_remote_game(
        &server_url,
        &item,
        &target_lib,
        &save_dir,
        token.clone(),
        move |pct, msg| {
            {
                let mut inner = core_prog.inner.lock().unwrap();
                inner.extraction_progress = pct;
                inner.extraction_status = msg;
            }
            core_prog.emit_state(&app_prog);
        },
    )
    .await;

    match res {
        Ok(final_root) => {
            let norm = normalize_path_str(&final_root);
            {
                let mut inner = core.inner.lock().unwrap();
                let prev = inner.records_map.get(&safe_id).cloned();
                let rec = ManagedGameRecord {
                    id: safe_id.clone(),
                    title: item.title.clone(),
                    custom_title: prev.as_ref().and_then(|p| p.custom_title.clone()),
                    extracted_root_path: norm.clone(),
                    game_root_path: norm,
                    source_label: "局域网快传".to_string(),
                    detected_engine: item.engine_version(),
                    detection_reason: format!("局域网快传 ({})", item.engine_version().as_str()),
                    engine_override: prev
                        .as_ref()
                        .map(|p| p.engine_override)
                        .unwrap_or(EngineOverride::Auto),
                    extracted_at: Utc::now(),
                    last_played_at: Some(Utc::now()),
                    launch_count: prev.as_ref().map(|p| p.launch_count).unwrap_or(0),
                    is_archived: false,
                };
                inner.records_map.insert(safe_id, rec);
                AppCore::save_records(&core.paths, &inner.records_map);
                inner.is_extracting = false;
                inner.cancel_token = None;
            }
            core.refresh_all_internal();
            core.emit_state(&app);
            core.emit_toast(
                &app,
                format!("⚡《{}》快传完成！已加入本地书架并同步最新进度", item.title),
            );
            Ok(())
        }
        Err(err) => {
            {
                let mut inner = core.inner.lock().unwrap();
                inner.is_extracting = false;
                inner.cancel_token = None;
            }
            core.emit_state(&app);
            if err == "CANCELLED" || token.is_cancelled() {
                core.emit_toast(&app, "已取消局域网快传并清理临时文件");
                Ok(())
            } else {
                core.emit_error(&app, format!("局域网快传中断：{}", err));
                Err(err)
            }
        }
    }
}

// ============================================================================
// App Lock (Windows Hello / System PIN + Custom Fallback PIN)
// ============================================================================

#[tauri::command]
async fn verify_unlock(
    core: State<'_, Arc<AppCore>>,
    pin_attempt: Option<String>,
) -> Result<bool, String> {
    if let Some(pin) = pin_attempt {
        let expected = core.inner.lock().unwrap().prefs.fallback_pin.clone();
        if !expected.is_empty() && pin == expected {
            return Ok(true);
        }
        return Err("自定义 PIN 码不正确".to_string());
    }
    verify_windows_hello("解锁 FileBox 本地隐私容器").await
}

// ============================================================================
// Floating Ball Window Commands (Non-Activating Resize, Drag & Magnetic Snap)
// ============================================================================

#[tauri::command]
fn floating_ball_get_state(core: State<'_, Arc<AppCore>>) -> FloatingBallStateDto {
    let inner = core.inner.lock().unwrap();
    let (muted, title) = inner
        .active_game
        .as_ref()
        .map(|g| (g.is_muted, g.game_title.clone()))
        .unwrap_or((false, String::new()));
    FloatingBallStateDto {
        is_expanded: inner.ball_expanded,
        is_docked_right: inner.prefs.floating_ball_docked_right,
        is_muted: muted,
        game_title: title,
    }
}

#[tauri::command]
fn floating_ball_set_expanded(
    app: AppHandle,
    core: State<'_, Arc<AppCore>>,
    expanded: Option<bool>,
) -> FloatingBallStateDto {
    let Some(ball_win) = app.get_webview_window("floating-ball") else {
        return floating_ball_get_state(core);
    };
    let Some((rx, ry, rw, rh)) = get_window_rect(&ball_win) else {
        return floating_ball_get_state(core);
    };

    let scale = ball_win.scale_factor().unwrap_or(1.0);
    let collapsed_w = (64.0 * scale).round() as i32;
    let expanded_w = (420.0 * scale).round() as i32;
    let target_h = (64.0 * scale).round() as i32;
    let margin = (10.0 * scale).round() as i32;
    let (wx, wy, ww, wh) = get_primary_work_area();

    let (was_expanded, prev_docked_right) = {
        let inner = core.inner.lock().unwrap();
        (inner.ball_expanded, inner.prefs.floating_ball_docked_right)
    };

    let orb_radius = collapsed_w / 2;
    let orb_center_x = if !was_expanded {
        rx + rw / 2
    } else if prev_docked_right {
        rx + rw - orb_radius
    } else {
        rx + orb_radius
    };
    let orb_center_y = ry + rh / 2;

    let next_expanded = expanded.unwrap_or(!was_expanded);
    let should_dock_right = orb_center_x >= (wx + ww / 2);
    let new_w = if next_expanded {
        expanded_w
    } else {
        collapsed_w
    };

    let mut new_x = if !next_expanded {
        orb_center_x - orb_radius
    } else if should_dock_right {
        orb_center_x + orb_radius - new_w
    } else {
        orb_center_x - orb_radius
    };
    let mut new_y = orb_center_y - target_h / 2;

    new_x = new_x.clamp(wx + margin, (wx + ww - new_w - margin).max(wx + margin));
    new_y = new_y.clamp(wy + margin, (wy + wh - target_h - margin).max(wy + margin));

    {
        let mut inner = core.inner.lock().unwrap();
        inner.ball_expanded = next_expanded;
        inner.prefs.floating_ball_docked_right = should_dock_right;
    }

    set_window_rect_no_activate(&ball_win, new_x, new_y, new_w, target_h);
    floating_ball_get_state(core)
}

#[tauri::command]
fn floating_ball_drag_start(app: AppHandle, core: State<'_, Arc<AppCore>>) {
    let Some(ball_win) = app.get_webview_window("floating-ball") else {
        return;
    };
    let (cx, cy) = get_cursor_pos();
    let scale = ball_win.scale_factor().unwrap_or(1.0);
    let collapsed_w = (64.0 * scale).round() as i32;
    let collapsed_h = (64.0 * scale).round() as i32;

    let mut inner = core.inner.lock().unwrap();
    if inner.ball_expanded {
        inner.ball_expanded = false;
        let nx = cx - collapsed_w / 2;
        let ny = cy - collapsed_h / 2;
        set_window_rect_no_activate(&ball_win, nx, ny, collapsed_w, collapsed_h);
        inner.ball_drag_offset = Some((collapsed_w / 2, collapsed_h / 2));
        let _ = app.emit("filebox://ball-updated", ());
    } else if let Some((rx, ry, _, _)) = get_window_rect(&ball_win) {
        inner.ball_drag_offset = Some((cx - rx, cy - ry));
    }
}

#[tauri::command]
fn floating_ball_drag_move(app: AppHandle, core: State<'_, Arc<AppCore>>) {
    let Some(ball_win) = app.get_webview_window("floating-ball") else {
        return;
    };
    let offset = {
        let inner = core.inner.lock().unwrap();
        inner.ball_drag_offset
    };
    let Some((ox, oy)) = offset else {
        return;
    };
    let (cx, cy) = get_cursor_pos();
    let scale = ball_win.scale_factor().unwrap_or(1.0);
    let w = (64.0 * scale).round() as i32;
    let h = (64.0 * scale).round() as i32;
    let margin = (6.0 * scale).round() as i32;
    let (wx, wy, ww, wh) = get_primary_work_area();

    let nx = (cx - ox).clamp(wx + margin, (wx + ww - w - margin).max(wx + margin));
    let ny = (cy - oy).clamp(wy + margin, (wy + wh - h - margin).max(wy + margin));
    set_window_rect_no_activate(&ball_win, nx, ny, w, h);
}

#[tauri::command]
fn floating_ball_drag_end(app: AppHandle, core: State<'_, Arc<AppCore>>) -> FloatingBallStateDto {
    let Some(ball_win) = app.get_webview_window("floating-ball") else {
        return floating_ball_get_state(core);
    };
    let Some((rx, ry, rw, rh)) = get_window_rect(&ball_win) else {
        return floating_ball_get_state(core);
    };

    let scale = ball_win.scale_factor().unwrap_or(1.0);
    let margin = (10.0 * scale).round() as i32;
    let (wx, wy, ww, wh) = get_primary_work_area();

    let on_right_half = (rx + rw / 2) >= (wx + ww / 2);
    let snapped_x = if on_right_half {
        wx + ww - rw - margin
    } else {
        wx + margin
    };
    let clamped_y = ry.clamp(wy + margin, (wy + wh - rh - margin).max(wy + margin));
    let denom = (wh - rh).max(1) as f64;
    let ratio_y = (((clamped_y - wy) as f64) / denom).clamp(0.05, 0.95);

    {
        let mut inner = core.inner.lock().unwrap();
        inner.ball_drag_offset = None;
        inner.prefs.floating_ball_docked_right = on_right_half;
        inner.prefs.floating_ball_ratio_y = ratio_y;
        AppCore::save_prefs(&core.paths, &inner.prefs);
    }

    set_window_rect_no_activate(&ball_win, snapped_x, clamped_y, rw, rh);
    floating_ball_get_state(core)
}

fn main() {
    tauri::Builder::default()
        .setup(|app| {
            if let Some(main_win) = app.get_webview_window("main") {
                if let Some(icon) = app.default_window_icon().cloned() {
                    let _ = main_win.set_icon(icon);
                } else if let Ok(fallback_icon) =
                    tauri::image::Image::from_bytes(include_bytes!("../icons/icon.png"))
                {
                    let _ = main_win.set_icon(fallback_icon);
                }
            }
            let core = AppCore::new(app.handle().clone());
            app.manage(core);
            Ok(())
        })
        .on_window_event(|window, event| {
            if window.label() == "main" {
                if let WindowEvent::CloseRequested { .. } = event {
                    if let Some(core) = window.try_state::<Arc<AppCore>>() {
                        core.graceful_suspend_on_exit();
                    }
                }
            }
        })
        .invoke_handler(tauri::generate_handler![
            get_app_snapshot,
            refresh_all,
            pick_and_import_files,
            pick_and_import_folder,
            import_external_paths,
            start_pending_extraction,
            submit_extraction_password,
            cancel_password_prompt,
            cancel_active_task,
            trash_archive_group,
            launch_game,
            launch_remote_game,
            send_session_command,
            trigger_boss_key_manual,
            clear_snapshot,
            strip_shell_manual,
            slim_game_webp,
            set_engine_override,
            rename_game,
            perform_delete_action,
            restore_ignored_folders,
            export_saves_backup,
            delete_orphan_save,
            open_in_explorer,
            open_game_save_folder,
            open_url_in_browser,
            choose_custom_library_folder,
            reset_default_library_folder,
            update_preferences,
            add_saved_password,
            remove_saved_password,
            toggle_wifi_server,
            scan_lan_hosts,
            fetch_remote_games,
            sync_remote_saves,
            fast_transfer_game,
            verify_unlock,
            floating_ball_get_state,
            floating_ball_set_expanded,
            floating_ball_drag_start,
            floating_ball_drag_move,
            floating_ball_drag_end,
        ])
        .run(tauri::generate_context!())
        .expect("error while running FileBox Windows application");
}
