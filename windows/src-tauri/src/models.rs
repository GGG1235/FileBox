use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum EngineVersion {
    #[serde(rename = "Ren'Py 7.8.7")]
    RenPy7,
    #[serde(rename = "Ren'Py 8.6.2")]
    RenPy8,
}

impl EngineVersion {
    pub fn as_str(&self) -> &'static str {
        match self {
            EngineVersion::RenPy7 => "Ren'Py 7.8.7",
            EngineVersion::RenPy8 => "Ren'Py 8.6.2",
        }
    }

    pub fn short_badge(&self) -> &'static str {
        match self {
            EngineVersion::RenPy7 => "Ren'Py 7 (Py2)",
            EngineVersion::RenPy8 => "Ren'Py 8 (Py3)",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum EngineOverride {
    #[serde(rename = "auto")]
    Auto,
    #[serde(rename = "renpy7")]
    Force7,
    #[serde(rename = "renpy8")]
    Force8,
}

impl Default for EngineOverride {
    fn default() -> Self {
        EngineOverride::Auto
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ArchiveKind {
    #[serde(rename = "7z")]
    SevenZip,
    #[serde(rename = "RAR")]
    Rar,
    #[serde(rename = "ZIP")]
    Zip,
    #[serde(rename = "Archive")]
    Generic,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveGroup {
    pub id: String,
    pub base_title: String,
    pub kind: ArchiveKind,
    pub primary_path: String,
    pub volume_paths: Vec<String>,
    pub missing_volume_names: Vec<String>,
    pub total_bytes: u64,
    pub is_disguised: bool,
    pub is_external: bool,
    pub is_multi_volume: bool,
    pub formatted_size: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedEngineHint {
    pub engine: EngineVersion,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManagedGameRecord {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub custom_title: Option<String>,
    pub extracted_root_path: String,
    pub game_root_path: String,
    pub source_label: String,
    pub detected_engine: EngineVersion,
    pub detection_reason: String,
    #[serde(default)]
    pub engine_override: EngineOverride,
    pub extracted_at: DateTime<Utc>,
    #[serde(default)]
    pub last_played_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub launch_count: u32,
    #[serde(default)]
    pub is_archived: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GameEntry {
    pub id: String,
    pub title: String,
    pub custom_title: Option<String>,
    pub display_title: String,
    pub extracted_root_path: String,
    pub root_path: String,
    pub game_dir_path: String,
    pub source_label: String,
    pub source_exists: bool,
    pub is_archived: bool,
    pub detected_engine: EngineVersion,
    pub effective_engine: EngineVersion,
    pub effective_engine_badge: String,
    pub detection_reason: String,
    pub engine_override: EngineOverride,
    #[serde(skip_serializing)]
    pub icon_file_path: Option<PathBuf>,
    pub icon_data_url: Option<String>,
    pub has_snapshot: bool,
    pub game_bytes: u64,
    pub save_bytes: u64,
    pub formatted_game_size: String,
    pub formatted_save_size: String,
    pub extracted_at: DateTime<Utc>,
    pub last_played_at: Option<DateTime<Utc>>,
    pub launch_count: u32,
}

/// Wire-compatible with macOS & iOS `/api/remote/games`
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteGameItem {
    pub id: String,
    pub title: String,
    pub engine_raw: String,
    pub game_bytes: u64,
    pub has_snapshot: bool,
    pub has_icon: bool,
}

impl RemoteGameItem {
    pub fn engine_version(&self) -> EngineVersion {
        if self.engine_raw.contains('7') {
            EngineVersion::RenPy7
        } else {
            EngineVersion::RenPy8
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OrphanSaveEntry {
    pub id: String,
    pub save_path: String,
    pub size_bytes: u64,
    pub modified_at: DateTime<Utc>,
    pub formatted_size: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoveredLANHost {
    pub id: String,
    pub name: String,
    pub url_string: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActiveSessionDto {
    pub game_id: String,
    pub game_title: String,
    pub engine_version: EngineVersion,
    pub is_muted: bool,
    pub is_boss_hidden: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WiFiServerStatusDto {
    pub is_running: bool,
    pub server_url: String,
    pub active_upload_status: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AppPreferences {
    pub saved_passwords: Vec<String>,
    pub privacy_blur_on_inactive: bool,
    pub app_lock_enabled: bool,
    pub fallback_pin: String,
    pub start_game_muted: bool,
    pub show_floating_ball: bool,
    pub hide_game_taskbar_icon: bool,
    pub boss_key_enabled: bool,
    pub boss_key_shortcut: String,
    pub floating_ball_ratio_y: f64,
    pub floating_ball_docked_right: bool,
    pub strip_redundant_shell_on_extract: bool,
    pub custom_games_library_path: Option<String>,
    pub remote_server_url: String,
    pub remote_cache_limit_mb: u32,
    pub ignored_source_paths: HashSet<String>,
}

impl Default for AppPreferences {
    fn default() -> Self {
        Self {
            saved_passwords: Vec::new(),
            privacy_blur_on_inactive: true,
            app_lock_enabled: false,
            fallback_pin: String::new(),
            start_game_muted: false,
            show_floating_ball: true,
            hide_game_taskbar_icon: false,
            boss_key_enabled: true,
            boss_key_shortcut: "Alt+Q".to_string(),
            floating_ball_ratio_y: 0.55,
            floating_ball_docked_right: true,
            strip_redundant_shell_on_extract: true,
            custom_games_library_path: None,
            remote_server_url: String::new(),
            remote_cache_limit_mb: 512,
            ignored_source_paths: HashSet::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppSnapshotDto {
    pub games: Vec<GameEntry>,
    pub archived_games: Vec<GameEntry>,
    pub all_managed_entries: Vec<GameEntry>,
    pub pending_archives: Vec<ArchiveGroup>,
    pub orphan_saves: Vec<OrphanSaveEntry>,
    pub prefs: AppPreferences,
    pub current_games_library_dir: String,
    pub imports_dir: String,
    pub active_session: Option<ActiveSessionDto>,
    pub wifi_status: WiFiServerStatusDto,
    pub discovered_hosts: Vec<DiscoveredLANHost>,
    pub is_extracting: bool,
    pub extraction_progress: f64,
    pub extraction_status: String,
}

#[derive(Debug, Clone)]
pub struct InstalledArchiveBundle {
    pub extracted_root: PathBuf,
    pub game_roots: Vec<PathBuf>,
    pub source_archive_name: String,
    pub stripped_shell_bytes: u64,
}

pub const SNAPSHOT_SLOT_PREFIX: &str = "_filebox_snap-1";
pub const ENGINE_HINT_FILENAME: &str = ".filebox_engine.json";
pub const CACHED_COVER_FILENAME: &str = ".filebox_cover.png";

#[derive(Debug, Clone)]
pub struct AppPaths {
    pub container_root: PathBuf,
    pub resources_dir: PathBuf,
}

impl AppPaths {
    pub fn resolve() -> Self {
        let exe_path = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("."));
        let exe_dir = exe_path.parent().unwrap_or_else(|| Path::new(".")).to_path_buf();

        // Resolve resources directory:
        // 1) <exe_dir>/resources (Portable & NSIS layout)
        // 2) CARGO_MANIFEST_DIR/resources (cargo run / tauri dev)
        let mut resources_dir = exe_dir.join("resources");
        if !resources_dir.join("filebox_bootstrap.py").is_file() {
            let manifest_res = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("resources");
            if manifest_res.is_dir() {
                resources_dir = manifest_res;
            }
        }

        // Resolve Data directory (Green portable isolation first!)
        let container_root = if cfg!(debug_assertions) {
            // In dev mode, place Data inside windows/Data so cargo rebuilds never touch it
            let win_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .parent()
                .map(|p| p.to_path_buf())
                .unwrap_or_else(|| exe_dir.clone());
            win_root.join("Data")
        } else {
            let local_data = exe_dir.join("Data");
            if Self::is_dir_writable(&local_data) {
                local_data
            } else {
                let fallback = std::env::var_os("LOCALAPPDATA")
                    .map(PathBuf::from)
                    .unwrap_or_else(|| exe_dir.clone())
                    .join("FileBox")
                    .join("Data");
                fallback
            }
        };

        let paths = Self {
            container_root,
            resources_dir,
        };
        paths.ensure_directories();
        paths
    }

    fn is_dir_writable(dir: &Path) -> bool {
        if fs::create_dir_all(dir).is_err() {
            return false;
        }
        let probe = dir.join(".write_probe");
        match fs::write(&probe, b"ok") {
            Ok(_) => {
                let _ = fs::remove_file(&probe);
                true
            }
            Err(_) => false,
        }
    }

    pub fn imports_dir(&self) -> PathBuf {
        self.container_root.join("Imports")
    }
    pub fn default_games_dir(&self) -> PathBuf {
        self.container_root.join("Games")
    }
    pub fn saves_dir(&self) -> PathBuf {
        self.container_root.join("Saves")
    }
    pub fn config_dir(&self) -> PathBuf {
        self.container_root.join("Config")
    }
    pub fn run_dir(&self) -> PathBuf {
        self.config_dir().join("run")
    }
    pub fn remote_stubs_dir(&self) -> PathBuf {
        self.config_dir().join("remote_stubs")
    }
    pub fn prefs_file(&self) -> PathBuf {
        self.config_dir().join("preferences.json")
    }
    pub fn records_file(&self) -> PathBuf {
        self.config_dir().join("managed_records.json")
    }

    pub fn active_games_library_dir(&self, custom_path: Option<&str>) -> PathBuf {
        if let Some(cp) = custom_path {
            let trimmed = cp.trim();
            if !trimmed.is_empty() {
                let p = PathBuf::from(trimmed);
                let _ = fs::create_dir_all(&p);
                if p.is_dir() {
                    return p;
                }
            }
        }
        self.default_games_dir()
    }

    pub fn seven_zip_bin(&self) -> PathBuf {
        self.resources_dir.join("bin").join("7z.exe")
    }
    pub fn unrar_bin(&self) -> PathBuf {
        self.resources_dir.join("bin").join("unrar.exe")
    }
    pub fn bootstrap_py(&self) -> PathBuf {
        self.resources_dir.join("filebox_bootstrap.py")
    }
    pub fn slimmer_py(&self) -> PathBuf {
        self.resources_dir.join("filebox_slimmer.py")
    }

    pub fn engine_root(&self, ver: EngineVersion) -> PathBuf {
        match ver {
            EngineVersion::RenPy7 => self.resources_dir.join("Engines").join("renpy7"),
            EngineVersion::RenPy8 => self.resources_dir.join("Engines").join("renpy8"),
        }
    }

    pub fn engine_pythonw_bin(&self, ver: EngineVersion) -> PathBuf {
        let root = self.engine_root(ver);
        match ver {
            EngineVersion::RenPy7 => root.join("lib").join("py2-windows-x86_64").join("pythonw.exe"),
            EngineVersion::RenPy8 => root.join("lib").join("py3-windows-x86_64").join("pythonw.exe"),
        }
    }

    pub fn engine_console_python_bin(&self, ver: EngineVersion) -> PathBuf {
        let root = self.engine_root(ver);
        match ver {
            EngineVersion::RenPy7 => root.join("lib").join("py2-windows-x86_64").join("python.exe"),
            EngineVersion::RenPy8 => root.join("lib").join("py3-windows-x86_64").join("python.exe"),
        }
    }

    pub fn ensure_directories(&self) {
        for d in [
            &self.container_root,
            &self.imports_dir(),
            &self.default_games_dir(),
            &self.saves_dir(),
            &self.config_dir(),
            &self.run_dir(),
            &self.remote_stubs_dir(),
        ] {
            let _ = fs::create_dir_all(d);
        }
    }
}

pub fn snapshot_files_in(save_dir: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Ok(entries) = fs::read_dir(save_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_file() {
                if let Some(name) = path.file_name().and_then(|s| s.to_str()) {
                    if name.starts_with(SNAPSHOT_SLOT_PREFIX) && name.ends_with(".save") {
                        out.push(path);
                    }
                }
            }
        }
    }
    out
}

pub fn directory_size(root: &Path) -> u64 {
    if !root.exists() {
        return 0;
    }
    walkdir::WalkDir::new(root)
        .into_iter()
        .filter_map(|e| e.ok())
        .filter(|e| e.file_type().is_file())
        .filter_map(|e| e.metadata().ok())
        .map(|m| m.len())
        .sum()
}

pub fn format_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = KB * 1024.0;
    const GB: f64 = MB * 1024.0;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.2} GB", b / GB)
    } else if b >= MB {
        format!("{:.1} MB", b / MB)
    } else if b >= KB {
        format!("{:.0} KB", b / KB)
    } else {
        format!("{} B", bytes)
    }
}

pub fn normalize_path_str(p: &Path) -> String {
    let raw = fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    let s = raw.to_string_lossy().to_string();
    // Strip Windows extended-length prefix \\?\ for clean display & compatibility with Python 2.7
    if let Some(stripped) = s.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{}", stripped)
    } else if let Some(stripped) = s.strip_prefix(r"\\?\") {
        stripped.to_string()
    } else {
        s
    }
}
