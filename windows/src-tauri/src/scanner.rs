use crate::models::{
    directory_size, EngineVersion, PersistedEngineHint, ENGINE_HINT_FILENAME,
};
use flate2::read::ZlibDecoder;
use regex::Regex;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

pub fn find_game_roots(root_dir: &Path) -> Vec<PathBuf> {
    if is_valid_game_root(root_dir) {
        return vec![root_dir.to_path_buf()];
    }

    let mut results = Vec::new();
    let Ok(children) = fs::read_dir(root_dir) else {
        return results;
    };

    for child in children.flatten() {
        let path = child.path();
        if !path.is_dir() {
            continue;
        }
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        if name == "renpy" || name == "lib" || name.starts_with(".input_links") || name.starts_with('.') {
            continue;
        }
        if is_valid_game_root(&path) {
            results.push(path);
        } else {
            find_game_roots_depth(&path, 1, 3, &mut results);
        }
    }
    results
}

fn find_game_roots_depth(dir: &Path, depth: usize, max_depth: usize, out: &mut Vec<PathBuf>) {
    if depth > max_depth {
        return;
    }
    let Ok(children) = fs::read_dir(dir) else {
        return;
    };
    for child in children.flatten() {
        let path = child.path();
        if !path.is_dir() {
            continue;
        }
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        if name == "renpy" || name == "lib" || name == "game" || name.starts_with('.') {
            continue;
        }
        if is_valid_game_root(&path) {
            out.push(path);
        } else {
            find_game_roots_depth(&path, depth + 1, max_depth, out);
        }
    }
}

pub fn is_valid_game_root(dir: &Path) -> bool {
    let game_dir = dir.join("game");
    if !game_dir.is_dir() {
        return false;
    }

    let mut count = 0usize;
    for entry in walkdir::WalkDir::new(&game_dir).into_iter().flatten() {
        if !entry.file_type().is_file() {
            continue;
        }
        count += 1;
        if let Some(ext) = entry.path().extension().and_then(|s| s.to_str()) {
            let low = ext.to_lowercase();
            if matches!(low.as_str(), "rpy" | "rpyc" | "rpa" | "rpym" | "rpymc") {
                return true;
            }
        }
        if count > 400 {
            break;
        }
    }
    false
}

// ============================================================================
// 3-Tier Engine Version Detection (+ Persisted Hint Before Shell Stripping)
// ============================================================================

pub fn detect_engine(game_root: &Path) -> (EngineVersion, String) {
    let hint_path = game_root.join(ENGINE_HINT_FILENAME);
    if let Ok(data) = fs::read(&hint_path) {
        if let Ok(hint) = serde_json::from_slice::<PersistedEngineHint>(&data) {
            return (hint.engine, hint.reason);
        }
    }

    let game_dir = game_root.join("game");

    // Tier 1A: renpy/vc_version.py
    let vc_file = game_root.join("renpy").join("vc_version.py");
    if let Ok(content) = fs::read_to_string(&vc_file) {
        if let Ok(re) = Regex::new(r#"version\s*=\s*['"]([0-9]+)\.([0-9]+)"#) {
            if let Some(caps) = re.captures(&content) {
                if let (Some(maj_m), Some(min_m)) = (caps.get(1), caps.get(2)) {
                    if let Ok(major) = maj_m.as_str().parse::<u32>() {
                        let ver_str = format!("{}.{}", major, min_m.as_str());
                        let ver = if major <= 7 {
                            EngineVersion::RenPy7
                        } else {
                            EngineVersion::RenPy8
                        };
                        return (ver, format!("随包引擎 vc_version ({})", ver_str));
                    }
                }
            }
        }
    }

    // Tier 1B: lib/ folder structure
    let lib_dir = game_root.join("lib");
    if let Ok(entries) = fs::read_dir(&lib_dir) {
        let lower_libs: Vec<String> = entries
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .map(|s| s.to_lowercase())
            .collect();
        if lower_libs
            .iter()
            .any(|s| s.contains("python3") || s.starts_with("py3-"))
        {
            return (EngineVersion::RenPy8, "随包运行库特征 (Python 3)".to_string());
        }
        if lower_libs.iter().any(|s| {
            s.contains("python2") || s.starts_with("py2-") || s.contains("windows-i686")
        }) {
            return (EngineVersion::RenPy7, "随包运行库特征 (Python 2)".to_string());
        }
    }

    // Tier 2: game/script_version.txt
    let sv_file = game_dir.join("script_version.txt");
    if let Ok(sv_content) = fs::read_to_string(&sv_file) {
        if let Ok(re) = Regex::new(r"\(\s*([0-9]+)\s*,\s*([0-9]+)") {
            if let Some(caps) = re.captures(&sv_content) {
                if let (Some(maj_m), Some(min_m)) = (caps.get(1), caps.get(2)) {
                    if let Ok(major) = maj_m.as_str().parse::<u32>() {
                        let ver_str = format!("{}.{}", major, min_m.as_str());
                        let ver = if major <= 7 {
                            EngineVersion::RenPy7
                        } else {
                            EngineVersion::RenPy8
                        };
                        return (ver, format!("script_version ({})", ver_str));
                    }
                }
            }
        }
    }

    // Tier 3A: Inspect .rpyc binary slot pickle protocol
    for entry in walkdir::WalkDir::new(&game_dir).into_iter().flatten() {
        if entry.file_type().is_file() {
            if entry
                .path()
                .extension()
                .and_then(|s| s.to_str())
                .map(|s| s.eq_ignore_ascii_case("rpyc"))
                .unwrap_or(false)
            {
                if let Some(detected) = inspect_rpyc_version(entry.path()) {
                    return detected;
                }
                break;
            }
        }
    }

    // Tier 3B: Inspect .rpy source syntax for Python 2 traits
    let mut checked = 0usize;
    for entry in walkdir::WalkDir::new(&game_dir).into_iter().flatten() {
        if entry.file_type().is_file() {
            if entry
                .path()
                .extension()
                .and_then(|s| s.to_str())
                .map(|s| s.eq_ignore_ascii_case("rpy"))
                .unwrap_or(false)
            {
                checked += 1;
                if let Ok(text) = fs::read_to_string(entry.path()) {
                    if text.contains("xrange(") || text.contains(".iteritems()") {
                        return (EngineVersion::RenPy7, "源码语法特征 (Python 2)".to_string());
                    }
                }
                if checked >= 8 {
                    break;
                }
            }
        }
    }

    (
        EngineVersion::RenPy8,
        "默认标准引擎 (Ren'Py 8)".to_string(),
    )
}

fn inspect_rpyc_version(path: &Path) -> Option<(EngineVersion, String)> {
    let data = fs::read(path).ok()?;
    if data.len() <= 34 {
        return None;
    }
    if &data[..10] != b"RENPY RPC2" {
        return Some((
            EngineVersion::RenPy7,
            "旧版字节码格式 (RPC1)".to_string(),
        ));
    }

    // Slot table starts at offset 10: uint32 big-endian (slot, start, length)
    let start = u32::from_be_bytes([data[14], data[15], data[16], data[17]]) as usize;
    let length = u32::from_be_bytes([data[18], data[19], data[20], data[21]]) as usize;
    if start == 0 || length <= 4 || start + length.min(4096) > data.len() {
        return None;
    }

    let slice = &data[start..(start + length.min(4096))];
    let mut decoder = ZlibDecoder::new(slice);
    let mut dst = [0u8; 64];
    let n = decoder.read(&mut dst).unwrap_or(0);
    if n < 2 || dst[0] != 0x80 {
        return None;
    }
    let proto = dst[1];
    if proto <= 2 {
        Some((
            EngineVersion::RenPy7,
            format!("字节码协议特征 (Pickle v{} / Py2)", proto),
        ))
    } else {
        Some((
            EngineVersion::RenPy8,
            format!("字节码协议特征 (Pickle v{} / Py3)", proto),
        ))
    }
}

/// Persists detected engine version into `.filebox_engine.json` and strips redundant Windows/Linux/macOS shell files.
pub fn persist_engine_hint_and_strip_shell(game_root: &Path) -> u64 {
    let (ver, reason) = detect_engine(game_root);
    let hint = PersistedEngineHint {
        engine: ver,
        reason,
    };
    if let Ok(json_bytes) = serde_json::to_vec_pretty(&hint) {
        let _ = fs::write(game_root.join(ENGINE_HINT_FILENAME), json_bytes);
    }

    let mut freed: u64 = 0;
    for dir_name in ["lib", "renpy", "recovery-metadata"] {
        let d = game_root.join(dir_name);
        if d.exists() {
            let sz = directory_size(&d);
            if fs::remove_dir_all(&d).is_ok() {
                freed += sz;
            }
        }
    }

    if let Ok(entries) = fs::read_dir(game_root) {
        for entry in entries.flatten() {
            let p = entry.path();
            let ext = p
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_lowercase();
            if p.is_dir() && ext == "app" {
                let sz = directory_size(&p);
                if fs::remove_dir_all(&p).is_ok() {
                    freed += sz;
                }
            } else if p.is_file()
                && matches!(
                    ext.as_str(),
                    "exe" | "dll" | "bat" | "sh" | "so" | "pyd" | "py"
                )
            {
                // Keep FileBox markers, remove launcher .py/.exe/.sh wrappers
                let fname = p
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_lowercase();
                if ext == "py" && !fname.ends_with(".py") {
                    continue;
                }
                let sz = p.metadata().map(|m| m.len()).unwrap_or(0);
                if fs::remove_file(&p).is_ok() {
                    freed += sz;
                }
            }
        }
    }

    freed
}

pub fn parse_title_and_icon(game_root: &Path) -> (String, Option<PathBuf>) {
    let game_dir = game_root.join("game");
    let mut detected_title: Option<String> = None;
    let mut icon_rel_path: Option<String> = None;

    // 1. Check recovery-report.json
    let report_path = game_root.join("recovery-report.json");
    if let Ok(bytes) = fs::read(&report_path) {
        let head = String::from_utf8_lossy(&bytes[..bytes.len().min(2048)]);
        if let Ok(re) = Regex::new(r#""title"\s*:\s*"([^"]+)""#) {
            if let Some(caps) = re.captures(&head) {
                if let Some(m) = caps.get(1) {
                    let s = m.as_str().trim();
                    if !s.is_empty() {
                        detected_title = Some(s.to_string());
                    }
                }
            }
        }
    }

    // 2. Check Chinese translation options.rpy first, then base options.rpy
    let option_candidates = [
        (true, game_dir.join("tl").join("chinese").join("options.rpy")),
        (true, game_dir.join("tl").join("schinese").join("options.rpy")),
        (false, game_dir.join("options.rpy")),
    ];

    let re_tl_new = Regex::new(r#"new\s+"([^"]+)""#).ok();
    let re_cfg_name = Regex::new(r#"config\.name\s*=\s*(?:_\(\s*)?['"]([^'"]+)['"]"#).ok();
    let re_cfg_icon = Regex::new(r#"config\.window_icon\s*=\s*['"]([^'"]+)['"]"#).ok();

    for (is_tl, opt_file) in option_candidates {
        let Ok(text) = fs::read_to_string(&opt_file) else {
            continue;
        };
        if detected_title.is_none() {
            if is_tl {
                if let Some(ref re) = re_tl_new {
                    if let Some(caps) = re.captures(&text) {
                        if let Some(m) = caps.get(1) {
                            let s = m.as_str().trim();
                            if !s.is_empty() {
                                detected_title = Some(s.to_string());
                            }
                        }
                    }
                }
            }
            if detected_title.is_none() {
                if let Some(ref re) = re_cfg_name {
                    if let Some(caps) = re.captures(&text) {
                        if let Some(m) = caps.get(1) {
                            let s = m.as_str().trim();
                            if !s.is_empty() {
                                detected_title = Some(s.to_string());
                            }
                        }
                    }
                }
            }
        }
        if icon_rel_path.is_none() {
            if let Some(ref re) = re_cfg_icon {
                if let Some(caps) = re.captures(&text) {
                    if let Some(m) = caps.get(1) {
                        icon_rel_path = Some(m.as_str().to_string());
                    }
                }
            }
        }
    }

    let fallback_title = game_root
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("Unknown Game")
        .to_string();
    let final_title = detected_title
        .filter(|s| !s.is_empty())
        .unwrap_or(fallback_title);

    let mut icon_candidates = Vec::new();
    if let Some(rel) = icon_rel_path {
        let normalized = rel.replace('/', std::path::MAIN_SEPARATOR_STR);
        icon_candidates.push(game_dir.join(normalized));
    }
    icon_candidates.push(game_dir.join("gui").join("window_icon.png"));
    icon_candidates.push(game_dir.join("gui").join("icon.png"));
    icon_candidates.push(game_root.join("icon.png"));
    icon_candidates.push(game_dir.join("gui").join("main_menu.png"));

    let resolved_icon = icon_candidates.into_iter().find(|p| p.is_file());
    (final_title, resolved_icon)
}
