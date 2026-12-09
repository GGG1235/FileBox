use crate::archive::{sanitize_windows_folder_name, ExtractionCancelToken};
use crate::models::{
    directory_size, format_bytes, snapshot_files_in, AppPaths, DiscoveredLANHost, GameEntry,
    PersistedEngineHint, RemoteGameItem, WiFiServerStatusDto, CACHED_COVER_FILENAME,
    ENGINE_HINT_FILENAME, SNAPSHOT_SLOT_PREFIX,
};
use crate::win_platform::{disk_free_bytes, PreventSleepGuard, CREATE_NO_WINDOW_FLAG};
use axum::{
    body::Body,
    extract::{Query, State},
    http::{header, HeaderMap, StatusCode},
    response::{Html, IntoResponse, Response},
    routing::{get, put},
    Json, Router,
};
use futures_util::StreamExt;
use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
use serde::Deserialize;
use std::fs;
use std::io::SeekFrom;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::sync::oneshot;
use tokio_util::io::ReaderStream;
use uuid::Uuid;

// ============================================================================
// Network Interface & Subnet Scoring (Hotspot + Clash/TUN Fake-IP Bypass)
// ============================================================================

pub fn list_valid_local_ipv4s() -> Vec<Ipv4Addr> {
    let mut out = Vec::new();
    if let Ok(ifaces) = local_ip_address::list_afinet_netifas() {
        for (name, ip) in ifaces {
            if let IpAddr::V4(v4) = ip {
                let oct = v4.octets();
                if oct[0] == 127 || (oct[0] == 169 && oct[1] == 254) || oct[0] == 0 {
                    continue;
                }
                // Skip Clash / Meta / Sing-box TUN virtual adapters (198.18.0.0/15)
                if oct[0] == 198 && (oct[1] == 18 || oct[1] == 19) {
                    continue;
                }
                let low_name = name.to_lowercase();
                if low_name.contains("loopback")
                    || low_name.contains("wsl")
                    || low_name.contains("vethernet")
                    || low_name.contains("clash")
                    || low_name.contains("tun")
                {
                    continue;
                }
                if !out.contains(&v4) {
                    out.push(v4);
                }
            }
        }
    }
    out
}

pub fn preferred_local_lan_ip() -> String {
    let ips = list_valid_local_ipv4s();
    let mut best: Option<(i32, Ipv4Addr)> = None;
    for ip in ips {
        let s = ip.to_string();
        let score = score_candidate_ip(&s, &[]);
        if best.map(|(bs, _)| score > bs).unwrap_or(true) {
            best = Some((score, ip));
        }
    }
    best.map(|(_, ip)| ip.to_string())
        .unwrap_or_else(|| "127.0.0.1".to_string())
}

fn local_active_subnets() -> Vec<String> {
    list_valid_local_ipv4s()
        .into_iter()
        .map(|v4| {
            let o = v4.octets();
            format!("{}.{}.{}.", o[0], o[1], o[2])
        })
        .collect()
}

fn score_candidate_ip(ip: &str, local_subnets: &[String]) -> i32 {
    if ip.starts_with("127.")
        || ip.starts_with("0.")
        || ip.starts_with("169.254.")
        || ip.starts_with("198.18.")
        || ip.starts_with("198.19.")
    {
        return -1;
    }
    if local_subnets.iter().any(|p| ip.starts_with(p)) {
        return 100;
    }
    if ip.starts_with("172.20.10.") {
        return 95; // iPhone Personal Hotspot
    }
    if ip.starts_with("192.168.") {
        return 90;
    }
    let parts: Vec<&str> = ip.split('.').collect();
    if parts.len() == 4 && parts[0] == "172" {
        if let Ok(sec) = parts[1].parse::<u8>() {
            if (16..=31).contains(&sec) {
                return 85;
            }
        }
    }
    if ip.starts_with("10.") {
        return 80;
    }
    20
}

pub fn build_direct_http_client(timeout_secs: u64) -> reqwest::Client {
    reqwest::Client::builder()
        .no_proxy()
        .connect_timeout(Duration::from_secs(6))
        .timeout(Duration::from_secs(timeout_secs))
        .build()
        .unwrap_or_else(|_| reqwest::Client::new())
}

// ============================================================================
// mDNS (_filebox._tcp.local.) Discovery Browser & Service Broadcaster
// ============================================================================

pub struct MdnsController {
    daemon: Option<ServiceDaemon>,
    advertised_fullname: Mutex<Option<String>>,
    pub discovered_hosts: Arc<Mutex<Vec<DiscoveredLANHost>>>,
}

impl MdnsController {
    pub fn new(on_hosts_updated: Arc<dyn Fn() + Send + Sync>) -> Self {
        let daemon = ServiceDaemon::new().ok();
        let discovered_hosts = Arc::new(Mutex::new(Vec::<DiscoveredLANHost>::new()));

        if let Some(ref d) = daemon {
            Self::spawn_browser_listener(d.clone(), discovered_hosts.clone(), on_hosts_updated);
        }

        Self {
            daemon,
            advertised_fullname: Mutex::new(None),
            discovered_hosts,
        }
    }

    fn spawn_browser_listener(
        daemon: ServiceDaemon,
        hosts: Arc<Mutex<Vec<DiscoveredLANHost>>>,
        on_updated: Arc<dyn Fn() + Send + Sync>,
    ) {
        let Ok(receiver) = daemon.browse("_filebox._tcp.local.") else {
            return;
        };
        std::thread::spawn(move || {
            while let Ok(event) = receiver.recv() {
                match event {
                    ServiceEvent::ServiceResolved(info) => {
                        let port = info.get_port();
                        if port == 0 {
                            continue;
                        }
                        let raw_name = info
                            .get_fullname()
                            .split("._filebox._tcp")
                            .next()
                            .unwrap_or("FileBox-Host")
                            .to_string();

                        // Skip self if same port & own IP
                        let own_ips: Vec<String> = list_valid_local_ipv4s()
                            .into_iter()
                            .map(|ip| ip.to_string())
                            .collect();

                        let subnets = local_active_subnets();
                        let mut candidates: Vec<String> = Vec::new();

                        if let Some(prop) = info.get_property_val_str("lan_ip") {
                            if !prop.is_empty() {
                                candidates.push(prop.to_string());
                            }
                        }
                        for addr in info.get_addresses_v4() {
                            let s = addr.to_string();
                            if !candidates.contains(&s) {
                                candidates.push(s);
                            }
                        }

                        // Ignore our own advertised service
                        if candidates.iter().any(|c| own_ips.contains(c))
                            && raw_name.contains(&hostname_label())
                        {
                            continue;
                        }

                        let mut ranked: Vec<(String, i32)> = candidates
                            .into_iter()
                            .map(|ip| {
                                let sc = score_candidate_ip(&ip, &subnets);
                                (ip, sc)
                            })
                            .filter(|(_, sc)| *sc > 0)
                            .collect();
                        ranked.sort_by(|a, b| b.1.cmp(&a.1));

                        if let Some((top_ip, _)) = ranked.first() {
                            let host_entry = DiscoveredLANHost {
                                id: raw_name.clone(),
                                name: raw_name,
                                url_string: format!("http://{}:{}", top_ip, port),
                            };
                            if let Ok(mut list) = hosts.lock() {
                                if let Some(existing) =
                                    list.iter_mut().find(|h| h.id == host_entry.id)
                                {
                                    *existing = host_entry;
                                } else {
                                    list.push(host_entry);
                                }
                            }
                            on_updated();
                        }
                    }
                    ServiceEvent::ServiceRemoved(_, fullname) => {
                        let short = fullname
                            .split("._filebox._tcp")
                            .next()
                            .unwrap_or(&fullname)
                            .to_string();
                        if let Ok(mut list) = hosts.lock() {
                            list.retain(|h| h.id != short);
                        }
                        on_updated();
                    }
                    _ => {}
                }
            }
        });
    }

    pub fn refresh_browse(&self, on_updated: Arc<dyn Fn() + Send + Sync>) {
        if let Ok(mut list) = self.discovered_hosts.lock() {
            list.clear();
        }
        if let Some(ref d) = self.daemon {
            let _ = d.stop_browse("_filebox._tcp.local.");
            Self::spawn_browser_listener(d.clone(), self.discovered_hosts.clone(), on_updated);
        }
    }

    pub fn advertise(&self, ip: &str, port: u16) {
        self.unadvertise();
        let Some(ref d) = self.daemon else {
            return;
        };
        if ip == "127.0.0.1" {
            return;
        }
        let instance_name = hostname_label();
        let host_dns = format!(
            "{}.local.",
            instance_name
                .chars()
                .map(|c| if c.is_ascii_alphanumeric() || c == '-' {
                    c
                } else {
                    '-'
                })
                .collect::<String>()
        );
        let props = [("lan_ip", ip)];
        if let Ok(info) = ServiceInfo::new(
            "_filebox._tcp.local.",
            &instance_name,
            &host_dns,
            ip,
            port,
            &props[..],
        ) {
            let fullname = info.get_fullname().to_string();
            if d.register(info).is_ok() {
                if let Ok(mut slot) = self.advertised_fullname.lock() {
                    *slot = Some(fullname);
                }
            }
        }
    }

    pub fn unadvertise(&self) {
        if let Some(ref d) = self.daemon {
            if let Ok(mut slot) = self.advertised_fullname.lock() {
                if let Some(fullname) = slot.take() {
                    let _ = d.unregister(&fullname);
                }
            }
        }
    }
}

fn hostname_label() -> String {
    std::env::var("COMPUTERNAME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "FileBox-Win".to_string())
}

// ============================================================================
// Axum HTTP Range Streaming & Web Upload Server
// ============================================================================

#[derive(Clone)]
struct ServerSharedCtx {
    paths: AppPaths,
    games_provider: Arc<dyn Fn() -> Vec<GameEntry> + Send + Sync>,
    active_upload_status: Arc<Mutex<Option<String>>>,
    on_upload_completed: Arc<dyn Fn() + Send + Sync>,
    on_remote_snapshot_updated: Arc<dyn Fn() + Send + Sync>,
    on_progress_updated: Arc<dyn Fn() + Send + Sync>,
}

pub struct WiFiTransferServer {
    is_running: Mutex<bool>,
    server_url: Mutex<String>,
    active_upload_status: Arc<Mutex<Option<String>>>,
    shutdown_tx: Mutex<Option<oneshot::Sender<()>>>,
}

impl WiFiTransferServer {
    pub fn new() -> Self {
        Self {
            is_running: Mutex::new(false),
            server_url: Mutex::new(String::new()),
            active_upload_status: Arc::new(Mutex::new(None)),
            shutdown_tx: Mutex::new(None),
        }
    }

    pub fn status(&self) -> WiFiServerStatusDto {
        WiFiServerStatusDto {
            is_running: *self.is_running.lock().unwrap(),
            server_url: self.server_url.lock().unwrap().clone(),
            active_upload_status: self.active_upload_status.lock().unwrap().clone(),
        }
    }

    pub async fn start(
        &self,
        paths: AppPaths,
        mdns: &MdnsController,
        games_provider: Arc<dyn Fn() -> Vec<GameEntry> + Send + Sync>,
        on_upload_completed: Arc<dyn Fn() + Send + Sync>,
        on_remote_snapshot_updated: Arc<dyn Fn() + Send + Sync>,
        on_progress_updated: Arc<dyn Fn() + Send + Sync>,
    ) -> Result<WiFiServerStatusDto, String> {
        if *self.is_running.lock().unwrap() {
            return Ok(self.status());
        }

        let mut listener = None;
        for port in [8680u16, 8681, 8688, 0] {
            let addr = SocketAddr::from(([0, 0, 0, 0], port));
            if let Ok(l) = tokio::net::TcpListener::bind(addr).await {
                listener = Some(l);
                break;
            }
        }
        let listener = listener.ok_or_else(|| "无法绑定局域网 HTTP 服务端口".to_string())?;
        let bound_port = listener
            .local_addr()
            .map_err(|e| e.to_string())?
            .port();

        let ip = preferred_local_lan_ip();
        let url_str = format!("http://{}:{}", ip, bound_port);

        let ctx = ServerSharedCtx {
            paths,
            games_provider,
            active_upload_status: self.active_upload_status.clone(),
            on_upload_completed,
            on_remote_snapshot_updated,
            on_progress_updated,
        };

        let app = Router::new()
            .route("/", get(handle_web_index))
            .route("/index.html", get(handle_web_index))
            .route("/api/list", get(handle_api_list))
            .route("/api/upload", put(handle_api_upload))
            .route("/api/save-zip", get(handle_api_save_zip))
            .route("/api/remote/games", get(handle_remote_games))
            .route("/api/remote/icon", get(handle_remote_icon))
            .route("/api/remote/manifest", get(handle_remote_manifest))
            .route("/api/remote/file", get(handle_remote_file_stream))
            .route("/api/remote/saves-list", get(handle_remote_saves_list))
            .route(
                "/api/remote/save-file",
                get(handle_remote_save_get).put(handle_remote_save_put),
            )
            .with_state(ctx);

        let (tx, rx) = oneshot::channel::<()>();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app)
                .with_graceful_shutdown(async {
                    let _ = rx.await;
                })
                .await;
        });

        *self.is_running.lock().unwrap() = true;
        *self.server_url.lock().unwrap() = url_str;
        *self.shutdown_tx.lock().unwrap() = Some(tx);

        mdns.advertise(&ip, bound_port);
        Ok(self.status())
    }

    pub fn stop(&self, mdns: &MdnsController) -> WiFiServerStatusDto {
        mdns.unadvertise();
        if let Some(tx) = self.shutdown_tx.lock().unwrap().take() {
            let _ = tx.send(());
        }
        *self.is_running.lock().unwrap() = false;
        *self.server_url.lock().unwrap() = String::new();
        *self.active_upload_status.lock().unwrap() = None;
        self.status()
    }
}

#[derive(Deserialize)]
struct IdQuery {
    id: Option<String>,
}

#[derive(Deserialize)]
struct UploadQuery {
    name: Option<String>,
}

#[derive(Deserialize)]
struct RemoteFileQuery {
    id: Option<String>,
    path: Option<String>,
}

#[derive(Deserialize)]
struct RemoteSaveQuery {
    id: Option<String>,
    name: Option<String>,
}

async fn handle_web_index() -> Html<&'static str> {
    Html(WEB_PORTAL_HTML)
}

async fn handle_api_list(State(ctx): State<ServerSharedCtx>) -> impl IntoResponse {
    let mut imports = Vec::new();
    if let Ok(entries) = fs::read_dir(ctx.paths.imports_dir()) {
        for e in entries.flatten() {
            let p = e.path();
            let name = p
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string();
            if name.starts_with('.') {
                continue;
            }
            let sz = p.metadata().map(|m| m.len()).unwrap_or(0);
            imports.push(serde_json::json!({
                "name": name,
                "size": format_bytes(sz),
            }));
        }
    }

    let mut saves = Vec::new();
    if let Ok(entries) = fs::read_dir(ctx.paths.saves_dir()) {
        for e in entries.flatten() {
            let p = e.path();
            if !p.is_dir() {
                continue;
            }
            let sz = directory_size(&p);
            if sz > 0 {
                let id = p
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_string();
                saves.push(serde_json::json!({
                    "id": id,
                    "size": format_bytes(sz),
                }));
            }
        }
    }

    Json(serde_json::json!({
        "imports": imports,
        "saves": saves,
    }))
}

async fn handle_api_upload(
    State(ctx): State<ServerSharedCtx>,
    Query(q): Query<UploadQuery>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    ctx.paths.ensure_directories();
    let raw_name = q.name.unwrap_or_else(|| "upload.bin".to_string());
    let clean_name = sanitize_windows_folder_name(
        Path::new(&raw_name)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("upload.bin"),
    );

    let content_len: u64 = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);

    let temp_path = ctx
        .paths
        .imports_dir()
        .join(format!(".uploading_{}_{}", Uuid::new_v4(), clean_name));
    let final_path = ctx.paths.imports_dir().join(&clean_name);

    let Ok(mut file) = tokio::fs::File::create(&temp_path).await else {
        return (StatusCode::INTERNAL_SERVER_ERROR, "Write error").into_response();
    };

    let mut stream = body.into_data_stream();
    let mut received: u64 = 0;
    let mut last_pct: i32 = -1;

    while let Some(chunk_res) = stream.next().await {
        let Ok(chunk) = chunk_res else {
            let _ = tokio::fs::remove_file(&temp_path).await;
            *ctx.active_upload_status.lock().unwrap() = None;
            (ctx.on_progress_updated)();
            return (StatusCode::BAD_REQUEST, "Stream aborted").into_response();
        };
        if file.write_all(&chunk).await.is_err() {
            let _ = tokio::fs::remove_file(&temp_path).await;
            *ctx.active_upload_status.lock().unwrap() = None;
            (ctx.on_progress_updated)();
            return (StatusCode::INTERNAL_SERVER_ERROR, "Disk write error").into_response();
        }
        received += chunk.len() as u64;
        if content_len > 0 {
            let pct = ((received as f64 / content_len as f64) * 100.0) as i32;
            if pct != last_pct {
                last_pct = pct;
                *ctx.active_upload_status.lock().unwrap() =
                    Some(format!("正在接收 {} ({}%)", clean_name, pct));
                (ctx.on_progress_updated)();
            }
        }
    }

    let _ = file.flush().await;
    drop(file);
    *ctx.active_upload_status.lock().unwrap() = None;
    (ctx.on_progress_updated)();

    if content_len > 0 && received != content_len {
        let _ = tokio::fs::remove_file(&temp_path).await;
        return (StatusCode::BAD_REQUEST, "Incomplete upload").into_response();
    }

    let _ = tokio::fs::remove_file(&final_path).await;
    if tokio::fs::rename(&temp_path, &final_path).await.is_err() {
        let _ = tokio::fs::remove_file(&temp_path).await;
        return (StatusCode::INTERNAL_SERVER_ERROR, "Rename failed").into_response();
    }

    (ctx.on_upload_completed)();
    Json(serde_json::json!({ "ok": true })).into_response()
}

async fn handle_api_save_zip(
    State(ctx): State<ServerSharedCtx>,
    Query(q): Query<IdQuery>,
) -> Response {
    let Some(raw_id) = q.id else {
        return (StatusCode::BAD_REQUEST, "Missing id").into_response();
    };
    let safe_id = Path::new(&raw_id)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    if safe_id.is_empty() {
        return (StatusCode::BAD_REQUEST, "Invalid id").into_response();
    }

    let target_save_dir = ctx.paths.saves_dir().join(safe_id);
    if !target_save_dir.is_dir() {
        return (StatusCode::NOT_FOUND, "Save not found").into_response();
    }

    let tmp_zip = ctx
        .paths
        .run_dir()
        .join(format!("save_{}_{}.zip", safe_id, Uuid::new_v4()));
    let sevenz = ctx.paths.seven_zip_bin();
    let tmp_zip_cl = tmp_zip.clone();
    let save_dir_cl = target_save_dir.clone();

    let ok = tokio::task::spawn_blocking(move || {
        Command::new(sevenz)
            .args(["a", "-tzip", "-y"])
            .arg(&tmp_zip_cl)
            .arg(&save_dir_cl)
            .creation_flags(CREATE_NO_WINDOW_FLAG)
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    })
    .await
    .unwrap_or(false);

    if !ok {
        let _ = tokio::fs::remove_file(&tmp_zip).await;
        return (StatusCode::INTERNAL_SERVER_ERROR, "Zip failed").into_response();
    }

    let data = tokio::fs::read(&tmp_zip).await.unwrap_or_default();
    let _ = tokio::fs::remove_file(&tmp_zip).await;
    let enc_name = urlencoding::encode(&format!("{}_saves.zip", safe_id)).into_owned();

    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "application/zip")
        .header(
            header::CONTENT_DISPOSITION,
            format!("attachment; filename*=UTF-8''{}", enc_name),
        )
        .body(Body::from(data))
        .unwrap()
}

// ============================================================================
// LAN Zero-Download Remote Play & Bidirectional Snapshot Sync Endpoints
// ============================================================================

fn lookup_playable_game(ctx: &ServerSharedCtx, id: &str) -> Option<GameEntry> {
    (ctx.games_provider)()
        .into_iter()
        .find(|g| g.id == id && g.source_exists)
}

async fn handle_remote_games(State(ctx): State<ServerSharedCtx>) -> impl IntoResponse {
    let items: Vec<RemoteGameItem> = (ctx.games_provider)()
        .into_iter()
        .filter(|g| g.source_exists)
        .map(|g| RemoteGameItem {
            id: g.id,
            title: g.display_title,
            engine_raw: g.effective_engine.as_str().to_string(),
            game_bytes: g.game_bytes,
            has_snapshot: g.has_snapshot,
            has_icon: g.icon_file_path.is_some(),
        })
        .collect();
    Json(items)
}

async fn handle_remote_icon(
    State(ctx): State<ServerSharedCtx>,
    Query(q): Query<IdQuery>,
) -> Response {
    let gid = q.id.unwrap_or_default();
    if let Some(g) = lookup_playable_game(&ctx, &gid) {
        if let Some(icon_p) = g.icon_file_path {
            if let Ok(bytes) = tokio::fs::read(&icon_p).await {
                return Response::builder()
                    .status(StatusCode::OK)
                    .header(header::CONTENT_TYPE, "image/png")
                    .body(Body::from(bytes))
                    .unwrap();
            }
        }
    }
    (StatusCode::NOT_FOUND, "").into_response()
}

async fn handle_remote_manifest(
    State(ctx): State<ServerSharedCtx>,
    Query(q): Query<IdQuery>,
) -> Response {
    let gid = q.id.unwrap_or_default();
    let Some(g) = lookup_playable_game(&ctx, &gid) else {
        return (StatusCode::NOT_FOUND, "Not found").into_response();
    };

    let game_dir = PathBuf::from(&g.game_dir_path);
    let root_dir = PathBuf::from(&g.root_path);

    let files = tokio::task::spawn_blocking(move || {
        let mut list = Vec::new();
        for entry in walkdir::WalkDir::new(&game_dir).into_iter().flatten() {
            if !entry.file_type().is_file() {
                continue;
            }
            if let Ok(rel) = entry.path().strip_prefix(&game_dir) {
                let rel_str = rel.to_string_lossy().replace('\\', "/");
                if rel_str.starts_with('.') {
                    continue;
                }
                let sz = entry.metadata().map(|m| m.len()).unwrap_or(0);
                list.push(serde_json::json!({
                    "path": rel_str,
                    "size": sz,
                }));
            }
        }

        let sdk_fonts = root_dir.join("sdk-fonts");
        if sdk_fonts.is_dir() {
            for entry in walkdir::WalkDir::new(&sdk_fonts).into_iter().flatten() {
                if !entry.file_type().is_file() {
                    continue;
                }
                if let Ok(rel) = entry.path().strip_prefix(&sdk_fonts) {
                    let rel_str = format!("@sdk-fonts/{}", rel.to_string_lossy().replace('\\', "/"));
                    let sz = entry.metadata().map(|m| m.len()).unwrap_or(0);
                    list.push(serde_json::json!({
                        "path": rel_str,
                        "size": sz,
                    }));
                }
            }
        }
        list
    })
    .await
    .unwrap_or_default();

    Json(serde_json::json!({ "files": files })).into_response()
}

async fn handle_remote_file_stream(
    State(ctx): State<ServerSharedCtx>,
    Query(q): Query<RemoteFileQuery>,
    headers: HeaderMap,
) -> Response {
    let gid = q.id.unwrap_or_default();
    let rel_path = q.path.unwrap_or_default();
    if rel_path.is_empty() || rel_path.contains("..") {
        return (StatusCode::FORBIDDEN, "Forbidden").into_response();
    }
    let Some(g) = lookup_playable_game(&ctx, &gid) else {
        return (StatusCode::NOT_FOUND, "Game not found").into_response();
    };

    let (allowed_base, target_path) = if let Some(sub) = rel_path.strip_prefix("@sdk-fonts/") {
        let sdk_dir = PathBuf::from(&g.root_path).join("sdk-fonts");
        let target = sdk_dir.join(sub.replace('/', std::path::MAIN_SEPARATOR_STR));
        (sdk_dir, target)
    } else {
        let g_dir = PathBuf::from(&g.game_dir_path);
        let target = g_dir.join(rel_path.replace('/', std::path::MAIN_SEPARATOR_STR));
        (g_dir, target)
    };

    let (Ok(canon_base), Ok(canon_target)) =
        (fs::canonicalize(&allowed_base), fs::canonicalize(&target_path))
    else {
        return (StatusCode::NOT_FOUND, "File not found").into_response();
    };
    if !canon_target.starts_with(&canon_base) {
        return (StatusCode::FORBIDDEN, "Forbidden").into_response();
    }

    let Ok(mut file) = tokio::fs::File::open(&canon_target).await else {
        return (StatusCode::NOT_FOUND, "File not found").into_response();
    };
    let Ok(meta) = file.metadata().await else {
        return (StatusCode::NOT_FOUND, "Metadata error").into_response();
    };

    let total_size = meta.len();
    let mut start_byte: u64 = 0;
    let mut end_byte: u64 = total_size.saturating_sub(1);
    let mut is_partial = false;

    if let Some(rh) = headers
        .get(header::RANGE)
        .and_then(|v| v.to_str().ok())
        .map(|s| s.trim())
    {
        if let Some(spec) = rh.strip_prefix("bytes=").or_else(|| rh.strip_prefix("BYTES=")) {
            let parts: Vec<&str> = spec.splitn(2, '-').collect();
            if parts.len() == 2 {
                if let Ok(s) = parts[0].parse::<u64>() {
                    start_byte = s;
                }
                if !parts[1].is_empty() {
                    if let Ok(e) = parts[1].parse::<u64>() {
                        end_byte = e.min(total_size.saturating_sub(1));
                    }
                }
                if start_byte <= end_byte && start_byte < total_size {
                    is_partial = true;
                }
            }
        }
    }

    let send_len = if total_size == 0 {
        0
    } else {
        end_byte - start_byte + 1
    };

    if start_byte > 0 {
        if file.seek(SeekFrom::Start(start_byte)).await.is_err() {
            return (StatusCode::RANGE_NOT_SATISFIABLE, "Invalid range").into_response();
        }
    }

    let limited = file.take(send_len);
    let stream = ReaderStream::with_capacity(limited, 262_144);
    let body = Body::from_stream(stream);

    if is_partial {
        Response::builder()
            .status(StatusCode::PARTIAL_CONTENT)
            .header(header::CONTENT_TYPE, "application/octet-stream")
            .header(header::ACCEPT_RANGES, "bytes")
            .header(
                header::CONTENT_RANGE,
                format!("bytes {}-{}/{}", start_byte, end_byte, total_size),
            )
            .header(header::CONTENT_LENGTH, send_len.to_string())
            .body(body)
            .unwrap()
    } else {
        Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, "application/octet-stream")
            .header(header::ACCEPT_RANGES, "bytes")
            .header(header::CONTENT_LENGTH, send_len.to_string())
            .body(body)
            .unwrap()
    }
}

async fn handle_remote_saves_list(
    State(ctx): State<ServerSharedCtx>,
    Query(q): Query<IdQuery>,
) -> impl IntoResponse {
    let gid = q.id.unwrap_or_default();
    let safe_id = Path::new(&gid)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let save_dir = ctx.paths.saves_dir().join(safe_id);
    let mut list = Vec::new();

    if let Ok(entries) = fs::read_dir(&save_dir) {
        for e in entries.flatten() {
            let p = e.path();
            if !p.is_file() {
                continue;
            }
            let fn_str = p
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string();
            if fn_str.ends_with(".save") || fn_str == "persistent" {
                let mtime = p
                    .metadata()
                    .ok()
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_secs_f64())
                    .unwrap_or(0.0);
                list.push(serde_json::json!({
                    "name": fn_str,
                    "mtime": mtime,
                }));
            }
        }
    }

    Json(serde_json::json!({ "files": list }))
}

async fn handle_remote_save_get(
    State(ctx): State<ServerSharedCtx>,
    Query(q): Query<RemoteSaveQuery>,
) -> Response {
    let gid = q.id.unwrap_or_default();
    let fname = q.name.unwrap_or_default();
    let safe_id = Path::new(&gid)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let safe_name = Path::new(&fname)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    if safe_id.is_empty() || safe_name.is_empty() {
        return (StatusCode::BAD_REQUEST, "").into_response();
    }

    let file_path = ctx.paths.saves_dir().join(safe_id).join(safe_name);
    match tokio::fs::read(&file_path).await {
        Ok(bytes) => Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, "application/octet-stream")
            .body(Body::from(bytes))
            .unwrap(),
        Err(_) => (StatusCode::NOT_FOUND, "").into_response(),
    }
}

async fn handle_remote_save_put(
    State(ctx): State<ServerSharedCtx>,
    Query(q): Query<RemoteSaveQuery>,
    body: Body,
) -> Response {
    let gid = q.id.unwrap_or_default();
    let fname = q.name.unwrap_or_default();
    let safe_id = Path::new(&gid)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let safe_name = Path::new(&fname)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    if safe_id.is_empty() || safe_name.is_empty() {
        return (StatusCode::BAD_REQUEST, "").into_response();
    }

    let Ok(bytes) = axum::body::to_bytes(body, 64 * 1024 * 1024).await else {
        return (StatusCode::BAD_REQUEST, "Payload too large").into_response();
    };

    let save_dir = ctx.paths.saves_dir().join(safe_id);
    let _ = fs::create_dir_all(&save_dir);

    if safe_name.starts_with(SNAPSHOT_SLOT_PREFIX) && safe_name.ends_with(".save") {
        for old in snapshot_files_in(&save_dir) {
            let _ = fs::remove_file(old);
        }
    }

    let dst = save_dir.join(safe_name);
    let tmp = save_dir.join(format!(".tmp_{}_{}", Uuid::new_v4(), safe_name));
    if tokio::fs::write(&tmp, &bytes).await.is_ok() {
        let _ = tokio::fs::rename(&tmp, &dst).await;
    }

    (ctx.on_remote_snapshot_updated)();
    Json(serde_json::json!({ "ok": true })).into_response()
}

// ============================================================================
// LAN Client Helpers: Catalog Fetch, Save Sync, 4-Way Concurrent Fast Transfer
// ============================================================================

pub async fn fetch_remote_catalog(server_url: &str) -> Result<Vec<RemoteGameItem>, String> {
    let client = build_direct_http_client(12);
    let url = format!("{}/api/remote/games", server_url.trim_end_matches('/'));
    let resp = client
        .get(&url)
        .send()
        .await
        .map_err(|e| format!("连接局域网主机失败：{}", e))?;
    if !resp.status().is_success() {
        return Err(format!("远端主机返回异常状态码：{}", resp.status()));
    }
    resp.json::<Vec<RemoteGameItem>>()
        .await
        .map_err(|e| format!("解析远端主机书架列表失败：{}", e))
}

pub async fn pull_remote_saves(
    server_url: &str,
    game_id: &str,
    dest_save_dir: &Path,
    client: &reqwest::Client,
) -> Result<usize, String> {
    let base = server_url.trim_end_matches('/');
    let enc_id = urlencoding::encode(game_id);
    let list_url = format!("{}/api/remote/saves-list?id={}", base, enc_id);
    let resp = client
        .get(&list_url)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Ok(0);
    }
    let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    let Some(files) = val.get("files").and_then(|v| v.as_array()) else {
        return Ok(0);
    };

    let _ = fs::create_dir_all(dest_save_dir);
    let mut pulled = 0usize;

    for item in files {
        let Some(sname) = item.get("name").and_then(|v| v.as_str()) else {
            continue;
        };
        let remote_mtime = item.get("mtime").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let safe_name = Path::new(sname)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        if safe_name.is_empty() {
            continue;
        }
        let local_file = dest_save_dir.join(safe_name);
        let local_mtime = local_file
            .metadata()
            .ok()
            .and_then(|m| m.modified().ok())
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0);

        if !local_file.exists() || remote_mtime > local_mtime + 1.0 {
            let dl_url = format!(
                "{}/api/remote/save-file?id={}&name={}",
                base,
                enc_id,
                urlencoding::encode(safe_name)
            );
            if let Ok(r) = client.get(&dl_url).send().await {
                if r.status().is_success() {
                    if let Ok(bytes) = r.bytes().await {
                        if safe_name.starts_with(SNAPSHOT_SLOT_PREFIX)
                            && safe_name.ends_with(".save")
                        {
                            for old in snapshot_files_in(dest_save_dir) {
                                let _ = fs::remove_file(old);
                            }
                        }
                        if tokio::fs::write(&local_file, &bytes).await.is_ok() {
                            pulled += 1;
                        }
                    }
                }
            }
        }
    }

    Ok(pulled)
}

pub async fn fast_transfer_remote_game<F>(
    server_url: &str,
    item: &RemoteGameItem,
    target_lib_dir: &Path,
    save_dir: &Path,
    token: Arc<ExtractionCancelToken>,
    on_progress: F,
) -> Result<PathBuf, String>
where
    F: Fn(f64, String) + Send + Sync + 'static,
{
    let base = server_url.trim_end_matches('/').to_string();
    let _ = fs::create_dir_all(target_lib_dir);

    if let Some(avail) = disk_free_bytes(target_lib_dir) {
        if avail < item.game_bytes + 200 * 1024 * 1024 {
            return Err(format!(
                "磁盘可用空间不足：快传《{}》需约 {}，当前仅剩 {}。",
                item.title,
                format_bytes(item.game_bytes),
                format_bytes(avail)
            ));
        }
    }

    let _sleep_guard = PreventSleepGuard::acquire();

    let safe_folder = sanitize_windows_folder_name(&item.id);
    let staging_root = target_lib_dir.join(format!(
        ".fastxfer_{}_{}",
        &Uuid::new_v4().to_string()[..8],
        safe_folder
    ));
    let final_root = target_lib_dir.join(&safe_folder);

    let client = reqwest::Client::builder()
        .no_proxy()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(7200))
        .build()
        .map_err(|e| e.to_string())?;

    let enc_id = urlencoding::encode(&item.id).into_owned();
    let manifest_url = format!("{}/api/remote/manifest?id={}", base, enc_id);
    let m_resp = client
        .get(&manifest_url)
        .send()
        .await
        .map_err(|e| format!("获取快传清单失败：{}", e))?;
    let m_json: serde_json::Value = m_resp
        .json()
        .await
        .map_err(|e| format!("解析远端清单失败：{}", e))?;
    let raw_files = m_json
        .get("files")
        .and_then(|v| v.as_array())
        .ok_or_else(|| "远端清单格式无效".to_string())?;

    #[derive(Clone)]
    struct FileSpec {
        rel_path: String,
    }

    let mut specs = Vec::new();
    let mut total_bytes: u64 = 0;
    for entry in raw_files {
        let Some(p) = entry.get("path").and_then(|v| v.as_str()) else {
            continue;
        };
        let low = p.to_lowercase();
        if low.starts_with("cache/") && low.ends_with(".rpyb") {
            continue;
        }
        let sz = entry.get("size").and_then(|v| v.as_u64()).unwrap_or(0);
        specs.push(FileSpec {
            rel_path: p.to_string(),
        });
        total_bytes += sz;
    }
    let expected_total = total_bytes.max(1);

    let staging_game_dir = staging_root.join("game");
    let staging_sdk_fonts = staging_root.join("sdk-fonts");
    fs::create_dir_all(&staging_game_dir).map_err(|e| e.to_string())?;

    let done_bytes = Arc::new(Mutex::new((0u64, SystemTime::UNIX_EPOCH)));
    let on_prog = Arc::new(on_progress);
    let title_cl = item.title.clone();

    let sem = Arc::new(tokio::sync::Semaphore::new(4));
    let mut tasks = Vec::with_capacity(specs.len());

    for spec in specs {
        let permit_sem = sem.clone();
        let client_cl = client.clone();
        let base_cl = base.clone();
        let enc_id_cl = enc_id.clone();
        let sg_dir = staging_game_dir.clone();
        let sf_dir = staging_sdk_fonts.clone();
        let tok_cl = token.clone();
        let counter_cl = done_bytes.clone();
        let prog_cb = on_prog.clone();
        let title_str = title_cl.clone();

        tasks.push(tokio::spawn(async move {
            let _permit = permit_sem.acquire().await.map_err(|e| e.to_string())?;
            if tok_cl.is_cancelled() {
                return Err("CANCELLED".to_string());
            }

            let enc_path = urlencoding::encode(&spec.rel_path);
            let f_url = format!(
                "{}/api/remote/file?id={}&path={}",
                base_cl, enc_id_cl, enc_path
            );
            let resp = client_cl
                .get(&f_url)
                .send()
                .await
                .map_err(|e| format!("拉取文件失败 ({}): {}", spec.rel_path, e))?;
            if !resp.status().is_success() {
                return Err(format!(
                    "拉取文件失败 ({}): HTTP {}",
                    spec.rel_path,
                    resp.status()
                ));
            }

            let dst_file = if let Some(sub) = spec.rel_path.strip_prefix("@sdk-fonts/") {
                sf_dir.join(sub.replace('/', std::path::MAIN_SEPARATOR_STR))
            } else {
                sg_dir.join(spec.rel_path.replace('/', std::path::MAIN_SEPARATOR_STR))
            };
            if let Some(parent) = dst_file.parent() {
                tokio::fs::create_dir_all(parent)
                    .await
                    .map_err(|e| e.to_string())?;
            }

            let mut out_f = tokio::fs::File::create(&dst_file)
                .await
                .map_err(|e| e.to_string())?;
            let mut byte_stream = resp.bytes_stream();
            while let Some(chunk_res) = byte_stream.next().await {
                if tok_cl.is_cancelled() {
                    return Err("CANCELLED".to_string());
                }
                let chunk = chunk_res.map_err(|e| e.to_string())?;
                out_f
                    .write_all(&chunk)
                    .await
                    .map_err(|e| e.to_string())?;

                let mut report_opt = None;
                if let Ok(mut guard) = counter_cl.lock() {
                    guard.0 += chunk.len() as u64;
                    let now = SystemTime::now();
                    if now
                        .duration_since(guard.1)
                        .unwrap_or(Duration::from_secs(1))
                        >= Duration::from_millis(120)
                    {
                        guard.1 = now;
                        report_opt = Some(guard.0);
                    }
                }
                if let Some(cur_b) = report_opt {
                    let pct = ((cur_b as f64) / (expected_total as f64)).min(0.98);
                    prog_cb(
                        pct,
                        format!(
                            "正在快传《{}》 ({}% · {} / {})",
                            title_str,
                            (pct * 100.0) as u32,
                            format_bytes(cur_b),
                            format_bytes(expected_total)
                        ),
                    );
                }
            }
            out_f.flush().await.map_err(|e| e.to_string())?;
            Ok::<(), String>(())
        }));
    }

    for t in tasks {
        match t.await {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                let _ = fs::remove_dir_all(&staging_root);
                return Err(e);
            }
            Err(e) => {
                let _ = fs::remove_dir_all(&staging_root);
                return Err(e.to_string());
            }
        }
    }

    let hint = PersistedEngineHint {
        engine: item.engine_version(),
        reason: format!("局域网快传 ({})", item.engine_version().as_str()),
    };
    if let Ok(h_bytes) = serde_json::to_vec_pretty(&hint) {
        let _ = fs::write(staging_root.join(ENGINE_HINT_FILENAME), h_bytes);
    }

    let _ = fs::create_dir_all(save_dir);
    let icon_url = format!("{}/api/remote/icon?id={}", base, enc_id);
    if let Ok(ir) = client.get(&icon_url).send().await {
        if ir.status().is_success() {
            if let Ok(ibytes) = ir.bytes().await {
                if !ibytes.is_empty() {
                    let _ = fs::write(save_dir.join(CACHED_COVER_FILENAME), &ibytes);
                }
            }
        }
    }
    let _ = pull_remote_saves(&base, &item.id, save_dir, &client).await;

    if final_root.exists() {
        let _ = fs::remove_dir_all(&final_root);
    }
    fs::rename(&staging_root, &final_root).map_err(|e| e.to_string())?;
    Ok(final_root)
}

const WEB_PORTAL_HTML: &str = r#"<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>FileBox 局域网中心 (Windows)</title>
<style>
  body { font-family: "Segoe UI", "Microsoft YaHei", -apple-system, sans-serif; background: #111318; color: #e8eaed; max-width: 760px; margin: 36px auto; padding: 0 20px; }
  h1 { font-size: 22px; margin-bottom: 6px; }
  .sub { color: #9aa0a6; font-size: 13px; margin-bottom: 24px; line-height: 1.5; }
  .drop { border: 2px dashed #3c4043; border-radius: 14px; padding: 38px 20px; text-align: center; background: #1a1d24; cursor: pointer; transition: 0.2s; }
  .drop.drag { border-color: #669df6; background: #1f2737; }
  .btn { display: inline-block; background: #4c8bf5; color: #fff; padding: 8px 16px; border-radius: 8px; text-decoration: none; font-size: 13px; margin-top: 10px; }
  .card { background: #1a1d24; border-radius: 12px; padding: 16px; margin-top: 20px; }
  .row { display: flex; justify-content: space-between; align-items: center; padding: 8px 0; border-bottom: 1px solid #282c34; font-size: 14px; }
  .row:last-child { border-bottom: none; }
  progress { width: 100%; height: 10px; margin-top: 8px; }
</style>
</head>
<body>
  <h1>FileBox 局域网直传与流式中心</h1>
  <div class="sub">本服务同时支持：① 浏览器拖拽高速上传分卷压缩包 · ② 同一 Wi-Fi / 热点下 iPhone / iPad / Mac / Windows FileBox 免下载远程流式直玩与跨端快照双向同步。</div>
  <div class="drop" id="dropZone" onclick="document.getElementById('fileInput').click()">
    <div>将压缩包或分卷拖拽到此处，或点击选择文件</div>
    <span class="btn">选择文件上传</span>
    <input type="file" id="fileInput" multiple style="display:none" onchange="uploadFiles(this.files)">
  </div>
  <div class="card" id="progCard" style="display:none">
    <div id="progText">准备上传…</div>
    <progress id="progBar" value="0" max="100"></progress>
  </div>
  <div class="card">
    <h3 style="margin-top:0;font-size:15px">容器待解压目录 (Imports)</h3>
    <div id="importsList">加载中…</div>
  </div>
  <div class="card">
    <h3 style="margin-top:0;font-size:15px">独立存档备份下载 (Saves)</h3>
    <div id="savesList">加载中…</div>
  </div>
<script>
  const dz = document.getElementById('dropZone');
  dz.ondragover = e => { e.preventDefault(); dz.classList.add('drag'); };
  dz.ondragleave = () => dz.classList.remove('drag');
  dz.ondrop = e => { e.preventDefault(); dz.classList.remove('drag'); uploadFiles(e.dataTransfer.files); };

  async function refreshLists() {
    const res = await fetch('/api/list');
    const data = await res.json();
    const imp = document.getElementById('importsList');
    imp.innerHTML = data.imports.length ? data.imports.map(i => `<div class="row"><span>${i.name}</span><span style="color:#9aa0a6">${i.size}</span></div>`).join('') : '<div style="color:#9aa0a6;font-size:13px">暂无待解压文件</div>';
    const sav = document.getElementById('savesList');
    sav.innerHTML = data.saves.length ? data.saves.map(s => `<div class="row"><span>${s.id} (${s.size})</span><a class="btn" style="margin:0;padding:4px 10px" href="/api/save-zip?id=${encodeURIComponent(s.id)}">下载备份 .zip</a></div>`).join('') : '<div style="color:#9aa0a6;font-size:13px">暂无存档数据</div>';
  }

  async function uploadFiles(files) {
    if (!files.length) return;
    const card = document.getElementById('progCard');
    const bar = document.getElementById('progBar');
    const txt = document.getElementById('progText');
    card.style.display = 'block';
    for (let idx = 0; idx < files.length; idx++) {
      const file = files[idx];
      await new Promise((resolve, reject) => {
        const xhr = new XMLHttpRequest();
        xhr.open('PUT', '/api/upload?name=' + encodeURIComponent(file.name));
        xhr.upload.onprogress = e => {
          if (e.lengthComputable) {
            const pct = Math.round((e.loaded / e.total) * 100);
            bar.value = pct;
            txt.textContent = `[${idx+1}/${files.length}] 正在上传 ${file.name} (${pct}%)`;
          }
        };
        xhr.onload = () => resolve();
        xhr.onerror = () => reject();
        xhr.send(file);
      });
    }
    txt.textContent = '上传完成！请回到 FileBox 书架点击解压。';
    setTimeout(() => { card.style.display = 'none'; }, 2500);
    refreshLists();
  }
  refreshLists();
</script>
</body>
</html>"#;
