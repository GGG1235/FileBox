use crate::models::{
    format_bytes, normalize_path_str, AppPaths, ArchiveGroup, ArchiveKind, InstalledArchiveBundle,
};
use crate::scanner;
use crate::win_platform::{disk_free_bytes, PreventSleepGuard, CREATE_NO_WINDOW_FLAG};
use encoding_rs::{BIG5, GB18030, SHIFT_JIS};
use regex::Regex;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{
    atomic::{AtomicBool, AtomicU32, Ordering},
    Arc,
};
use uuid::Uuid;

const KNOWN_DISGUISE_EXTS: &[&str] = &[
    "mp4", "mkv", "avi", "mov", "mp3", "wav", "flac", "jpg", "jpeg", "png", "gif", "bmp", "webp",
    "pdf", "txt", "doc", "docx", "dat", "bin", "bak", "delete", "del",
];

pub enum ArchiveProbeResult {
    Ready {
        uncompressed_bytes: u64,
    },
    UnlockedWithSavedPassword {
        password: String,
        uncompressed_bytes: u64,
    },
    RequiresPassword,
    MissingVolumes(Vec<String>),
    Failed(String),
}

pub enum ExtractionOutcome {
    Installed(InstalledArchiveBundle),
    NestedNeedsPassword {
        nested_group: ArchiveGroup,
        staging_dir: PathBuf,
    },
}

pub struct ExtractionCancelToken {
    pub cancelled: AtomicBool,
    pub active_pid: AtomicU32,
}

impl ExtractionCancelToken {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: AtomicBool::new(false),
            active_pid: AtomicU32::new(0),
        })
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        let pid = self.active_pid.load(Ordering::SeqCst);
        if pid > 0 {
            let _ = Command::new("taskkill")
                .args(["/F", "/T", "/PID", &pid.to_string()])
                .creation_flags(CREATE_NO_WINDOW_FLAG)
                .status();
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }
}

// ============================================================================
// Magic Bytes Sniffing (0..32KB including SFX offsets)
// ============================================================================

pub fn sniff_magic_kind(path: &Path) -> Option<ArchiveKind> {
    let mut f = File::open(path).ok()?;
    let mut buf = vec![0u8; 32768];
    let n = f.read(&mut buf).ok()?;
    if n < 4 {
        return None;
    }
    buf.truncate(n);

    let mut offsets = vec![0usize];
    let mut off = 512usize;
    while off + 8 <= buf.len() && off < 32768 {
        offsets.push(off);
        off += 512;
    }

    for o in offsets {
        if o + 8 > buf.len() {
            break;
        }
        // 7z: 37 7A BC AF 27 1C
        if buf[o..o + 6] == [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C] {
            return Some(ArchiveKind::SevenZip);
        }
        // RAR4 / RAR5: 52 61 72 21 1A 07
        if buf[o..o + 6] == [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07] {
            return Some(ArchiveKind::Rar);
        }
        // ZIP: 50 4B 03/05/07
        if o == 0 && buf[0] == 0x50 && buf[1] == 0x4B && matches!(buf[2], 0x03 | 0x05 | 0x07) {
            return Some(ArchiveKind::Zip);
        }
    }

    if buf[0] == 0x1F && buf[1] == 0x8B {
        return Some(ArchiveKind::Generic);
    }
    if buf[0..3] == [0x42, 0x5A, 0x68] {
        return Some(ArchiveKind::Generic);
    }
    if buf.len() >= 6 && buf[0..5] == [0xFD, 0x37, 0x7A, 0x58, 0x5A] {
        return Some(ArchiveKind::Generic);
    }
    None
}

// ============================================================================
// Multi-Volume Grouping & Missing Volume Detection
// ============================================================================

#[derive(Clone)]
enum PatternStyle {
    Single,
    NumericSplit { inner_ext: String },
    PartRar,
    OldRar,
    SplitZip,
}

#[derive(Clone)]
struct ParsedVolume {
    path: PathBuf,
    group_key: String,
    base_title: String,
    kind_hint: Option<ArchiveKind>,
    volume_index: Option<usize>,
    pad_width: usize,
    pattern_style: PatternStyle,
    stripped_disguise: bool,
}

pub fn scan_archive_groups(paths: &[PathBuf], is_external: bool) -> Vec<ArchiveGroup> {
    let mut candidate_files = Vec::new();
    for p in paths {
        if p.is_dir() {
            if let Ok(entries) = fs::read_dir(p) {
                for e in entries.flatten() {
                    let sub = e.path();
                    if sub.is_file() {
                        let fname = sub.file_name().and_then(|s| s.to_str()).unwrap_or("");
                        if !fname.starts_with('.') {
                            candidate_files.push(sub);
                        }
                    }
                }
            }
        } else if p.is_file() {
            candidate_files.push(p.clone());
        }
    }

    let mut seen = HashSet::new();
    candidate_files.retain(|p| seen.insert(normalize_path_str(p).to_lowercase()));

    let mut grouped: HashMap<String, Vec<ParsedVolume>> = HashMap::new();
    for f in candidate_files {
        if let Some(pv) = parse_candidate_file(&f) {
            grouped.entry(pv.group_key.clone()).or_default().push(pv);
        }
    }

    let mut results = Vec::new();
    for (key, mut members) in grouped {
        members.sort_by_key(|m| m.volume_index.unwrap_or(1));
        let Some(first) = members.first().cloned() else {
            continue;
        };

        let mut missing = Vec::new();
        if members.len() > 1 || first.volume_index.unwrap_or(1) > 1 {
            let indices: HashSet<usize> = members.iter().filter_map(|m| m.volume_index).collect();
            if let Some(&max_idx) = indices.iter().max() {
                for expected in 1..=max_idx {
                    if !indices.contains(&expected) {
                        missing.push(expected_volume_name(&first, expected));
                    }
                }
            }
        }

        let primary = members
            .iter()
            .find(|m| m.volume_index == Some(1))
            .map(|m| m.path.clone())
            .unwrap_or_else(|| first.path.clone());

        let magic = sniff_magic_kind(&primary);
        let resolved_kind = magic.or(first.kind_hint).unwrap_or(ArchiveKind::Generic);

        if members.len() == 1 && first.kind_hint.is_none() && magic.is_none() {
            continue;
        }

        let total_bytes: u64 = members
            .iter()
            .map(|m| m.path.metadata().map(|md| md.len()).unwrap_or(0))
            .sum();

        let is_disguised = members.iter().any(|m| m.stripped_disguise)
            || (first.kind_hint.is_none() && magic.is_some());
        let volume_paths: Vec<String> = members
            .iter()
            .map(|m| normalize_path_str(&m.path))
            .collect();
        let is_multi_volume = volume_paths.len() > 1 || !missing.is_empty();

        results.push(ArchiveGroup {
            id: key,
            base_title: first.base_title,
            kind: resolved_kind,
            primary_path: normalize_path_str(&primary),
            volume_paths,
            missing_volume_names: missing,
            total_bytes,
            is_disguised,
            is_external,
            is_multi_volume,
            formatted_size: format_bytes(total_bytes),
        });
    }

    results.sort_by(|a, b| a.base_title.to_lowercase().cmp(&b.base_title.to_lowercase()));
    results
}

fn parse_candidate_file(path: &Path) -> Option<ParsedVolume> {
    let dir_path = path
        .parent()
        .map(normalize_path_str)
        .unwrap_or_default()
        .to_lowercase();
    let mut name = path.file_name()?.to_str()?.to_string();
    let mut stripped_disguise = false;

    if let Some(ext) = Path::new(&name).extension().and_then(|s| s.to_str()) {
        let ext_low = ext.trim().to_lowercase();
        if KNOWN_DISGUISE_EXTS.contains(&ext_low.as_str()) {
            let without_ext = name[..name.len() - ext.len() - 1].to_string();
            let under_ext = Path::new(&without_ext)
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_lowercase();
            if matches!(under_ext.as_str(), "7z" | "rar" | "zip")
                || (!under_ext.is_empty() && under_ext.chars().all(|c| c.is_ascii_digit()))
            {
                name = without_ext;
                stripped_disguise = true;
            } else if sniff_magic_kind(path).is_some() {
                name = without_ext;
                stripped_disguise = true;
            } else {
                return None;
            }
        }
    }

    let lower = name.to_lowercase();

    // 1) .part01.rar / .part1.rar
    if let Ok(re) = Regex::new(r"(?i)^(.+)\.part(0*([0-9]+))\.rar$") {
        if let Some(caps) = re.captures(&name) {
            let base = caps.get(1)?.as_str().to_string();
            let full_digits = caps.get(2)?.as_str();
            let idx = caps.get(3)?.as_str().parse::<usize>().unwrap_or(1);
            return Some(ParsedVolume {
                path: path.to_path_buf(),
                group_key: format!("{}/{}::partrar", dir_path, base.to_lowercase()),
                base_title: base,
                kind_hint: Some(ArchiveKind::Rar),
                volume_index: Some(idx),
                pad_width: full_digits.len(),
                pattern_style: PatternStyle::PartRar,
                stripped_disguise,
            });
        }
    }

    // 2) .7z.001 / .zip.001 / .rar.001 / .tar.001
    if let Ok(re) = Regex::new(r"(?i)^(.+)\.(7z|zip|rar|tar)\.([0-9]{3,4})$") {
        if let Some(caps) = re.captures(&name) {
            let base = caps.get(1)?.as_str().to_string();
            let inner_ext = caps.get(2)?.as_str().to_lowercase();
            let num_str = caps.get(3)?.as_str();
            let idx = num_str.parse::<usize>().unwrap_or(1);
            let kind = match inner_ext.as_str() {
                "7z" => ArchiveKind::SevenZip,
                "rar" => ArchiveKind::Rar,
                "zip" => ArchiveKind::Zip,
                _ => ArchiveKind::Generic,
            };
            return Some(ParsedVolume {
                path: path.to_path_buf(),
                group_key: format!(
                    "{}/{}.{}::numsplit",
                    dir_path,
                    base.to_lowercase(),
                    inner_ext
                ),
                base_title: base,
                kind_hint: Some(kind),
                volume_index: Some(idx),
                pad_width: num_str.len(),
                pattern_style: PatternStyle::NumericSplit { inner_ext },
                stripped_disguise,
            });
        }
    }

    // 3) Old RAR split: .r00, .r01 ... paired with .rar
    if let Ok(re) = Regex::new(r"(?i)^(.+)\.r([0-9]{2,3})$") {
        if let Some(caps) = re.captures(&name) {
            let base = caps.get(1)?.as_str().to_string();
            let num_str = caps.get(2)?.as_str();
            let idx = num_str.parse::<usize>().unwrap_or(0) + 2;
            return Some(ParsedVolume {
                path: path.to_path_buf(),
                group_key: format!("{}/{}::oldrar", dir_path, base.to_lowercase()),
                base_title: base,
                kind_hint: Some(ArchiveKind::Rar),
                volume_index: Some(idx),
                pad_width: num_str.len(),
                pattern_style: PatternStyle::OldRar,
                stripped_disguise,
            });
        }
    }

    // 4) Split ZIP: .z01, .z02 ... paired with .zip
    if let Ok(re) = Regex::new(r"(?i)^(.+)\.z([0-9]{2,3})$") {
        if let Some(caps) = re.captures(&name) {
            let base = caps.get(1)?.as_str().to_string();
            let num_str = caps.get(2)?.as_str();
            let idx = num_str.parse::<usize>().unwrap_or(1);
            return Some(ParsedVolume {
                path: path.to_path_buf(),
                group_key: format!("{}/{}::splitzip", dir_path, base.to_lowercase()),
                base_title: base,
                kind_hint: Some(ArchiveKind::Zip),
                volume_index: Some(idx),
                pad_width: num_str.len(),
                pattern_style: PatternStyle::SplitZip,
                stripped_disguise,
            });
        }
    }

    // 5) Standard single or master volume
    if lower.ends_with(".rar") {
        let base = name[..name.len() - 4].to_string();
        if let Some(parent) = path.parent() {
            if parent.join(format!("{}.r00", base)).exists()
                || parent.join(format!("{}.R00", base)).exists()
            {
                return Some(ParsedVolume {
                    path: path.to_path_buf(),
                    group_key: format!("{}/{}::oldrar", dir_path, base.to_lowercase()),
                    base_title: base,
                    kind_hint: Some(ArchiveKind::Rar),
                    volume_index: Some(1),
                    pad_width: 2,
                    pattern_style: PatternStyle::OldRar,
                    stripped_disguise,
                });
            }
        }
        return Some(ParsedVolume {
            path: path.to_path_buf(),
            group_key: format!("{}/{}", dir_path, lower),
            base_title: base,
            kind_hint: Some(ArchiveKind::Rar),
            volume_index: Some(1),
            pad_width: 1,
            pattern_style: PatternStyle::Single,
            stripped_disguise,
        });
    }

    if lower.ends_with(".zip") {
        let base = name[..name.len() - 4].to_string();
        if let Some(parent) = path.parent() {
            if parent.join(format!("{}.z01", base)).exists()
                || parent.join(format!("{}.Z01", base)).exists()
            {
                let mut z_count = 1usize;
                while parent.join(format!("{}.z{:02}", base, z_count)).exists()
                    || parent.join(format!("{}.Z{:02}", base, z_count)).exists()
                {
                    z_count += 1;
                }
                return Some(ParsedVolume {
                    path: path.to_path_buf(),
                    group_key: format!("{}/{}::splitzip", dir_path, base.to_lowercase()),
                    base_title: base,
                    kind_hint: Some(ArchiveKind::Zip),
                    volume_index: Some(z_count),
                    pad_width: 2,
                    pattern_style: PatternStyle::SplitZip,
                    stripped_disguise,
                });
            }
        }
        return Some(ParsedVolume {
            path: path.to_path_buf(),
            group_key: format!("{}/{}", dir_path, lower),
            base_title: base,
            kind_hint: Some(ArchiveKind::Zip),
            volume_index: Some(1),
            pad_width: 1,
            pattern_style: PatternStyle::Single,
            stripped_disguise,
        });
    }

    if lower.ends_with(".7z") {
        let base = name[..name.len() - 3].to_string();
        return Some(ParsedVolume {
            path: path.to_path_buf(),
            group_key: format!("{}/{}", dir_path, lower),
            base_title: base,
            kind_hint: Some(ArchiveKind::SevenZip),
            volume_index: Some(1),
            pad_width: 1,
            pattern_style: PatternStyle::Single,
            stripped_disguise,
        });
    }

    for suffix in [".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tar.xz", ".txz"] {
        if lower.ends_with(suffix) {
            let base = name[..name.len() - suffix.len()].to_string();
            return Some(ParsedVolume {
                path: path.to_path_buf(),
                group_key: format!("{}/{}", dir_path, lower),
                base_title: base,
                kind_hint: Some(ArchiveKind::Generic),
                volume_index: Some(1),
                pad_width: 1,
                pattern_style: PatternStyle::Single,
                stripped_disguise,
            });
        }
    }

    if let Some(magic) = sniff_magic_kind(path) {
        let stem = Path::new(&name)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or(&name)
            .to_string();
        return Some(ParsedVolume {
            path: path.to_path_buf(),
            group_key: format!("{}/{}", dir_path, lower),
            base_title: if stem.is_empty() { name } else { stem },
            kind_hint: Some(magic),
            volume_index: Some(1),
            pad_width: 1,
            pattern_style: PatternStyle::Single,
            stripped_disguise: true,
        });
    }

    None
}

fn expected_volume_name(sample: &ParsedVolume, index: usize) -> String {
    match &sample.pattern_style {
        PatternStyle::PartRar => format!(
            "{}.part{:0width$}.rar",
            sample.base_title,
            index,
            width = sample.pad_width
        ),
        PatternStyle::NumericSplit { inner_ext } => format!(
            "{}.{}.{:0width$}",
            sample.base_title,
            inner_ext,
            index,
            width = sample.pad_width
        ),
        PatternStyle::OldRar => {
            if index == 1 {
                format!("{}.rar", sample.base_title)
            } else {
                format!(
                    "{}.r{:0width$}",
                    sample.base_title,
                    index.saturating_sub(2),
                    width = sample.pad_width
                )
            }
        }
        PatternStyle::SplitZip => format!(
            "{}.z{:0width$}",
            sample.base_title,
            index,
            width = sample.pad_width
        ),
        PatternStyle::Single => sample
            .path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_string(),
    }
}

// ============================================================================
// ZIP Central Directory Filename Encoding Detection (CP936 / CP932 / CP950)
// ============================================================================

pub fn detect_zip_code_page(path: &Path) -> Option<u32> {
    let mut fh = File::open(path).ok()?;
    let file_size = fh.metadata().ok()?.len();
    if file_size <= 22 {
        return None;
    }

    let tail_size = file_size.min(65557);
    fh.seek(SeekFrom::Start(file_size - tail_size)).ok()?;
    let mut tail = Vec::with_capacity(tail_size as usize);
    fh.read_to_end(&mut tail).ok()?;

    let mut eocd_off: Option<usize> = None;
    if tail.len() >= 22 {
        for i in (0..=tail.len() - 22).rev() {
            if tail[i..i + 4] == [0x50, 0x4B, 0x05, 0x06] {
                eocd_off = Some(i);
                break;
            }
        }
    }
    let eocd = eocd_off?;
    if eocd + 20 > tail.len() {
        return None;
    }

    let cd_size = u32::from_le_bytes([
        tail[eocd + 12],
        tail[eocd + 13],
        tail[eocd + 14],
        tail[eocd + 15],
    ]) as usize;
    let cd_offset = u32::from_le_bytes([
        tail[eocd + 16],
        tail[eocd + 17],
        tail[eocd + 18],
        tail[eocd + 19],
    ]) as u64;
    if cd_size == 0 || cd_offset >= file_size {
        return None;
    }

    fh.seek(SeekFrom::Start(cd_offset)).ok()?;
    let mut cd = vec![0u8; cd_size.min(131072)];
    let n = fh.read(&mut cd).ok()?;
    cd.truncate(n);

    let mut pos = 0usize;
    let mut samples: Vec<Vec<u8>> = Vec::new();
    while pos + 46 <= cd.len() && samples.len() < 40 {
        if cd[pos..pos + 4] != [0x50, 0x4B, 0x01, 0x02] {
            break;
        }
        let flags = u16::from_le_bytes([cd[pos + 8], cd[pos + 9]]);
        let name_len = u16::from_le_bytes([cd[pos + 28], cd[pos + 29]]) as usize;
        let extra_len = u16::from_le_bytes([cd[pos + 30], cd[pos + 31]]) as usize;
        let comment_len = u16::from_le_bytes([cd[pos + 32], cd[pos + 33]]) as usize;
        if pos + 46 + name_len > cd.len() {
            break;
        }
        let is_utf8 = (flags & (1 << 11)) != 0;
        if !is_utf8 && name_len > 0 {
            let raw = &cd[pos + 46..pos + 46 + name_len];
            if raw.iter().any(|&b| b >= 0x80) && std::str::from_utf8(raw).is_err() {
                samples.push(raw.to_vec());
            }
        }
        pos += 46 + name_len + extra_len + comment_len;
    }

    if samples.is_empty() {
        return None;
    }

    let candidates = [(936u32, GB18030), (932u32, SHIFT_JIS), (950u32, BIG5)];
    let mut best_cp = 936u32;
    let mut best_score = i64::MIN;

    for (cp, enc) in candidates {
        let mut score: i64 = 0;
        for sample in &samples {
            let (cow, _, had_errors) = enc.decode(sample);
            if had_errors {
                score -= 20;
            } else {
                score += 10;
                for ch in cow.chars() {
                    let v = ch as u32;
                    if (0x4E00..=0x9FFF).contains(&v) {
                        score += 3;
                    } else if (0x3040..=0x30FF).contains(&v) && cp == 932 {
                        score += 5;
                    } else if v == 0xFFFD || v < 0x20 {
                        score -= 8;
                    }
                }
            }
        }
        if score > best_score {
            best_score = score;
            best_cp = cp;
        }
    }

    Some(best_cp)
}

// ============================================================================
// Normalized Hard-Link / Symlink Workspace for Disguised Volumes (Zero Admin!)
// ============================================================================

struct PreparedArchiveInput {
    target_path: PathBuf,
    cleanup_dir: Option<PathBuf>,
}

impl Drop for PreparedArchiveInput {
    fn drop(&mut self) {
        if let Some(ref d) = self.cleanup_dir {
            let _ = fs::remove_dir_all(d);
        }
    }
}

fn prepare_input_path(group: &ArchiveGroup, fallback_temp_root: &Path) -> Result<PreparedArchiveInput, String> {
    if !group.is_disguised {
        if group.kind == ArchiveKind::Zip {
            if let Some(zmaster) = group
                .volume_paths
                .iter()
                .find(|p| p.to_lowercase().ends_with(".zip"))
            {
                return Ok(PreparedArchiveInput {
                    target_path: PathBuf::from(zmaster),
                    cleanup_dir: None,
                });
            }
        }
        return Ok(PreparedArchiveInput {
            target_path: PathBuf::from(&group.primary_path),
            cleanup_dir: None,
        });
    }

    // Create link workspace on the SAME volume as primary_path first so NTFS hard_link works in 0ms without Admin rights!
    let primary_pb = PathBuf::from(&group.primary_path);
    let same_vol_links = primary_pb
        .parent()
        .map(|p| p.join(format!(".fb_links_{}", &Uuid::new_v4().to_string()[..8])));

    let links_dir = if let Some(ref cand) = same_vol_links {
        if fs::create_dir_all(cand).is_ok() {
            cand.clone()
        } else {
            let fb = fallback_temp_root.join(".input_links");
            fs::create_dir_all(&fb).map_err(|e| format!("无法创建临时链接目录: {}", e))?;
            fb
        }
    } else {
        let fb = fallback_temp_root.join(".input_links");
        fs::create_dir_all(&fb).map_err(|e| format!("无法创建临时链接目录: {}", e))?;
        fb
    };

    let mut mapped_primary: Option<PathBuf> = None;

    for vol_str in &group.volume_paths {
        let vol_pb = PathBuf::from(vol_str);
        let mut clean_name = vol_pb
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("archive")
            .to_string();

        if let Some(ext) = Path::new(&clean_name).extension().and_then(|s| s.to_str()) {
            if KNOWN_DISGUISE_EXTS.contains(&ext.trim().to_lowercase().as_str()) {
                clean_name = clean_name[..clean_name.len() - ext.len() - 1].to_string();
            }
        }

        if group.volume_paths.len() == 1 {
            let cur_ext = Path::new(&clean_name)
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_lowercase();
            let desired_ext = match group.kind {
                ArchiveKind::SevenZip => "7z",
                ArchiveKind::Rar => "rar",
                ArchiveKind::Zip => "zip",
                ArchiveKind::Generic => {
                    if cur_ext.is_empty() {
                        "tar"
                    } else {
                        cur_ext.as_str()
                    }
                }
            };
            if cur_ext != desired_ext {
                clean_name.push('.');
                clean_name.push_str(desired_ext);
            }
        }

        let link_path = links_dir.join(&clean_name);
        let _ = fs::remove_file(&link_path);
        if fs::hard_link(&vol_pb, &link_path).is_err() {
            #[cfg(windows)]
            if std::os::windows::fs::symlink_file(&vol_pb, &link_path).is_err() {
                fs::copy(&vol_pb, &link_path)
                    .map_err(|e| format!("无法建立伪装压缩包映射 ({}): {}", clean_name, e))?;
            }
        }

        if normalize_path_str(&vol_pb).eq_ignore_ascii_case(&group.primary_path) {
            mapped_primary = Some(link_path);
        }
    }

    Ok(PreparedArchiveInput {
        target_path: mapped_primary.unwrap_or(primary_pb),
        cleanup_dir: Some(links_dir),
    })
}

// ============================================================================
// Probe & Silent Password Auto-Trial
// ============================================================================

enum PasswordCheckStatus {
    Ok(u64),
    WrongPassword,
    Error(String),
}

pub fn probe_archive(
    paths: &AppPaths,
    group: &ArchiveGroup,
    saved_passwords: &[String],
) -> ArchiveProbeResult {
    if !group.missing_volume_names.is_empty() {
        return ArchiveProbeResult::MissingVolumes(group.missing_volume_names.clone());
    }

    let probe_tmp = paths.run_dir().join(format!("probe_{}", Uuid::new_v4()));
    let _ = fs::create_dir_all(&probe_tmp);
    let prepared = match prepare_input_path(group, &probe_tmp) {
        Ok(p) => p,
        Err(e) => {
            let _ = fs::remove_dir_all(&probe_tmp);
            return ArchiveProbeResult::Failed(e);
        }
    };

    let res = match test_password(paths, group.kind, &prepared.target_path, None) {
        PasswordCheckStatus::Ok(total) => ArchiveProbeResult::Ready {
            uncompressed_bytes: total,
        },
        PasswordCheckStatus::WrongPassword => {
            let mut unlocked = None;
            for pw in saved_passwords.iter().filter(|s| !s.is_empty()) {
                if let PasswordCheckStatus::Ok(sz) =
                    test_password(paths, group.kind, &prepared.target_path, Some(pw))
                {
                    unlocked = Some((pw.clone(), sz));
                    break;
                }
            }
            if let Some((pw, sz)) = unlocked {
                ArchiveProbeResult::UnlockedWithSavedPassword {
                    password: pw,
                    uncompressed_bytes: sz,
                }
            } else {
                ArchiveProbeResult::RequiresPassword
            }
        }
        PasswordCheckStatus::Error(msg) => ArchiveProbeResult::Failed(msg),
    };

    drop(prepared);
    let _ = fs::remove_dir_all(&probe_tmp);
    res
}

fn run_quick_process(exe: &Path, args: &[String]) -> Result<(i32, String), String> {
    let out = Command::new(exe)
        .args(args)
        .stdin(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW_FLAG)
        .output()
        .map_err(|e| format!("无法执行解压组件 ({}): {}", exe.display(), e))?;
    let code = out.status.code().unwrap_or(-1);
    let mut combined = String::from_utf8_lossy(&out.stdout).to_string();
    if !out.stderr.is_empty() {
        combined.push('\n');
        combined.push_str(&String::from_utf8_lossy(&out.stderr));
    }
    Ok((code, combined))
}

fn test_password(
    paths: &AppPaths,
    kind: ArchiveKind,
    archive_path: &Path,
    password: Option<&str>,
) -> PasswordCheckStatus {
    let pw_arg = match password {
        Some(p) if !p.is_empty() => format!("-p{}", p),
        _ => "-p-".to_string(),
    };

    let unrar_exe = paths.unrar_bin();
    let sevenz_exe = paths.seven_zip_bin();

    if kind == ArchiveKind::Rar && unrar_exe.is_file() {
        let args = vec![
            "lt".to_string(),
            "-y".to_string(),
            pw_arg.clone(),
            archive_path.to_string_lossy().to_string(),
        ];
        let (code, out) = match run_quick_process(&unrar_exe, &args) {
            Ok(v) => v,
            Err(e) => return PasswordCheckStatus::Error(e),
        };
        let lower = out.to_lowercase();
        if code != 0 {
            if lower.contains("password") || lower.contains("encrypted") || code == 11 || code == 3 {
                return PasswordCheckStatus::WrongPassword;
            }
            return PasswordCheckStatus::Error(format!("RAR 校验失败 (code {})", code));
        }

        let mut total_bytes: u64 = 0;
        let mut has_encrypted_data = false;
        let mut smallest_entry: Option<String> = None;
        let mut smallest_size = u64::MAX;
        let mut current_name: Option<String> = None;

        for line in out.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("Name: ") {
                current_name = Some(rest.to_string());
            } else if let Some(rest) = trimmed.strip_prefix("Size: ") {
                if let Ok(sz) = rest.trim().parse::<u64>() {
                    total_bytes += sz;
                    if sz > 0 && sz < smallest_size {
                        if let Some(ref cn) = current_name {
                            smallest_size = sz;
                            smallest_entry = Some(cn.clone());
                        }
                    }
                }
            } else if trimmed.starts_with("Flags: ") && trimmed.to_lowercase().contains("encrypted") {
                has_encrypted_data = true;
            }
        }

        if has_encrypted_data {
            if password.is_none() {
                return PasswordCheckStatus::WrongPassword;
            }
            let mut t_args = vec![
                "t".to_string(),
                "-y".to_string(),
                pw_arg,
                archive_path.to_string_lossy().to_string(),
            ];
            if let Some(se) = smallest_entry {
                t_args.push(se);
            }
            return match run_quick_process(&unrar_exe, &t_args) {
                Ok((0, _)) => PasswordCheckStatus::Ok(total_bytes),
                _ => PasswordCheckStatus::WrongPassword,
            };
        }
        PasswordCheckStatus::Ok(total_bytes)
    } else {
        if !sevenz_exe.is_file() {
            return PasswordCheckStatus::Error(format!(
                "未找到局部 7z.exe 组件 ({})，请先运行 setup.bat 初始化环境",
                sevenz_exe.display()
            ));
        }
        let args = vec![
            "l".to_string(),
            "-slt".to_string(),
            "-y".to_string(),
            pw_arg.clone(),
            archive_path.to_string_lossy().to_string(),
        ];
        let (code, out) = match run_quick_process(&sevenz_exe, &args) {
            Ok(v) => v,
            Err(e) => return PasswordCheckStatus::Error(e),
        };
        let lower = out.to_lowercase();
        if code != 0 {
            if lower.contains("wrong password")
                || lower.contains("can not open encrypted archive")
                || lower.contains("encrypted")
            {
                return PasswordCheckStatus::WrongPassword;
            }
            return PasswordCheckStatus::Error(format!("压缩包读取失败 (code {})", code));
        }

        let mut total_bytes: u64 = 0;
        let mut has_encrypted_entry = false;
        let mut smallest_path: Option<String> = None;
        let mut smallest_size = u64::MAX;
        let mut cur_path: Option<String> = None;
        let mut cur_is_folder = false;

        for line in out.lines() {
            let trimmed = line.trim_end_matches('\r');
            if let Some(rest) = trimmed.strip_prefix("Path = ") {
                cur_path = Some(rest.to_string());
                cur_is_folder = false;
            } else if trimmed.starts_with("Folder = +") {
                cur_is_folder = true;
            } else if let Some(rest) = trimmed.strip_prefix("Size = ") {
                if !cur_is_folder {
                    if let Ok(sz) = rest.trim().parse::<u64>() {
                        total_bytes += sz;
                        if sz > 0 && sz < smallest_size {
                            if let Some(ref cp) = cur_path {
                                smallest_size = sz;
                                smallest_path = Some(cp.clone());
                            }
                        }
                    }
                }
            } else if trimmed.starts_with("Encrypted = +") {
                has_encrypted_entry = true;
            }
        }

        if has_encrypted_entry {
            if password.is_none() {
                return PasswordCheckStatus::WrongPassword;
            }
            let mut t_args = vec![
                "t".to_string(),
                "-y".to_string(),
                pw_arg,
                archive_path.to_string_lossy().to_string(),
            ];
            if let Some(sp) = smallest_path {
                t_args.push(sp);
            }
            return match run_quick_process(&sevenz_exe, &t_args) {
                Ok((0, t_out)) if !t_out.to_lowercase().contains("wrong password") => {
                    PasswordCheckStatus::Ok(total_bytes)
                }
                _ => PasswordCheckStatus::WrongPassword,
            };
        }
        PasswordCheckStatus::Ok(total_bytes)
    }
}

// ============================================================================
// Streaming Extraction + Free Space Pre-check + Sleep Guard + 3-Layer Nested Relay
// ============================================================================

#[derive(Debug)]
pub enum ExtractError {
    WrongPassword,
    Cancelled,
    Other(String),
}

pub fn extract_group<F>(
    paths: &AppPaths,
    group: &ArchiveGroup,
    password: Option<&str>,
    saved_passwords: &[String],
    uncompressed_estimate: u64,
    target_library_dir: &Path,
    strip_redundant_shell: bool,
    token: &Arc<ExtractionCancelToken>,
    mut on_progress: F,
) -> Result<ExtractionOutcome, ExtractError>
where
    F: FnMut(f64, String),
{
    let _ = fs::create_dir_all(target_library_dir);

    // 1. Disk free space pre-check
    if uncompressed_estimate > 0 {
        if let Some(free_bytes) = disk_free_bytes(target_library_dir) {
            let required = ((uncompressed_estimate as f64) * 1.05) as u64;
            if free_bytes < required {
                return Err(ExtractError::Other(format!(
                    "目标游戏库磁盘剩余空间不足：解压约需 {}，当前可用 {}。",
                    format_bytes(required),
                    format_bytes(free_bytes)
                )));
            }
        }
    }

    // 2. Prevent Windows sleep during extraction
    let _sleep_guard = PreventSleepGuard::acquire();

    let staging_dir = target_library_dir.join(format!(".extract_{}", Uuid::new_v4()));
    fs::create_dir_all(&staging_dir)
        .map_err(|e| ExtractError::Other(format!("无法创建解压暂存目录: {}", e)))?;

    if let Err(e) = run_single_layer_extraction(
        paths,
        group,
        password,
        &staging_dir,
        token,
        &mut on_progress,
    ) {
        let _ = fs::remove_dir_all(&staging_dir);
        return Err(e);
    }

    let _ = fs::remove_dir_all(staging_dir.join(".input_links"));

    // 3. Check for Ren'Py games OR nested ("套娃") archives up to 3 layers
    let mut current_dir = staging_dir.clone();
    let mut candidate_passwords: Vec<String> = Vec::new();
    if let Some(pw) = password {
        if !pw.is_empty() {
            candidate_passwords.push(pw.to_string());
        }
    }
    for sp in saved_passwords {
        if !sp.is_empty() && !candidate_passwords.contains(sp) {
            candidate_passwords.push(sp.clone());
        }
    }

    for layer in 1..=3usize {
        let found_games = scanner::find_game_roots(&current_dir);
        if !found_games.is_empty() {
            let primary_name = Path::new(&group.primary_path)
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or(&group.base_title);
            let archive_label = if group.is_multi_volume {
                format!("{} (共{}卷)", primary_name, group.volume_paths.len())
            } else {
                primary_name.to_string()
            };

            let bundle = match finalize_extracted_directory(
                &current_dir,
                &group.base_title,
                &archive_label,
                target_library_dir,
                strip_redundant_shell,
            ) {
                Ok(b) => b,
                Err(e) => {
                    let _ = fs::remove_dir_all(&staging_dir);
                    return Err(ExtractError::Other(e));
                }
            };
            let _ = fs::remove_dir_all(&staging_dir);
            return Ok(ExtractionOutcome::Installed(bundle));
        }

        let inner_files: Vec<PathBuf> = walkdir::WalkDir::new(&current_dir)
            .into_iter()
            .flatten()
            .filter(|e| e.file_type().is_file())
            .map(|e| e.path().to_path_buf())
            .collect();
        let inner_groups = scan_archive_groups(&inner_files, false);
        let Some(first_inner) = inner_groups.into_iter().next() else {
            break;
        };

        on_progress(
            0.02,
            format!(
                "检测到第 {} 层嵌套压缩包：{}，正在接力解压…",
                layer + 1,
                first_inner.base_title
            ),
        );

        let inner_probe = probe_archive(paths, &first_inner, &candidate_passwords);
        let next_layer_dir = staging_dir.join(format!("_layer_{}", layer));
        let _ = fs::create_dir_all(&next_layer_dir);

        match inner_probe {
            ArchiveProbeResult::Ready { .. } => {
                if let Err(e) = run_single_layer_extraction(
                    paths,
                    &first_inner,
                    None,
                    &next_layer_dir,
                    token,
                    &mut on_progress,
                ) {
                    let _ = fs::remove_dir_all(&staging_dir);
                    return Err(e);
                }
                for vp in &first_inner.volume_paths {
                    let _ = fs::remove_file(vp);
                }
                current_dir = next_layer_dir;
            }
            ArchiveProbeResult::UnlockedWithSavedPassword {
                password: matched_pw,
                ..
            } => {
                if let Err(e) = run_single_layer_extraction(
                    paths,
                    &first_inner,
                    Some(&matched_pw),
                    &next_layer_dir,
                    token,
                    &mut on_progress,
                ) {
                    let _ = fs::remove_dir_all(&staging_dir);
                    return Err(e);
                }
                for vp in &first_inner.volume_paths {
                    let _ = fs::remove_file(vp);
                }
                current_dir = next_layer_dir;
            }
            ArchiveProbeResult::RequiresPassword => {
                return Ok(ExtractionOutcome::NestedNeedsPassword {
                    nested_group: first_inner,
                    staging_dir,
                });
            }
            ArchiveProbeResult::MissingVolumes(missing) => {
                let _ = fs::remove_dir_all(&staging_dir);
                return Err(ExtractError::Other(format!(
                    "内层分卷压缩包缺少分卷：{}",
                    missing.join(", ")
                )));
            }
            ArchiveProbeResult::Failed(msg) => {
                let _ = fs::remove_dir_all(&staging_dir);
                return Err(ExtractError::Other(msg));
            }
        }
    }

    let _ = fs::remove_dir_all(&staging_dir);
    Err(ExtractError::Other(
        "解压完成，但未在包内找到标准 Ren'Py 游戏目录（含 game/ 文件夹）。".to_string(),
    ))
}

fn run_single_layer_extraction<F>(
    paths: &AppPaths,
    group: &ArchiveGroup,
    password: Option<&str>,
    destination: &Path,
    token: &Arc<ExtractionCancelToken>,
    on_progress: &mut F,
) -> Result<(), ExtractError>
where
    F: FnMut(f64, String),
{
    let prepared = prepare_input_path(group, destination).map_err(ExtractError::Other)?;
    let pw_arg = match password {
        Some(p) if !p.is_empty() => format!("-p{}", p),
        _ => "-p-".to_string(),
    };

    let unrar_exe = paths.unrar_bin();
    let sevenz_exe = paths.seven_zip_bin();

    let mut cmd = if group.kind == ArchiveKind::Rar && unrar_exe.is_file() {
        let mut c = Command::new(&unrar_exe);
        let mut dst_slash = destination.to_string_lossy().to_string();
        if !dst_slash.ends_with('\\') && !dst_slash.ends_with('/') {
            dst_slash.push(std::path::MAIN_SEPARATOR);
        }
        c.args([
            "x",
            "-y",
            "-o+",
            &pw_arg,
            &prepared.target_path.to_string_lossy(),
            &dst_slash,
        ]);
        c
    } else {
        let mut c = Command::new(&sevenz_exe);
        c.args([
            "x",
            "-y",
            "-bsp1",
            &pw_arg,
            &format!("-o{}", destination.display()),
        ]);
        if group.kind == ArchiveKind::Zip {
            if let Some(cp) = detect_zip_code_page(&prepared.target_path) {
                c.arg(format!("-mcp={}", cp));
            }
        }
        c.arg(&prepared.target_path);
        c
    };

    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .creation_flags(CREATE_NO_WINDOW_FLAG);

    let mut child = cmd
        .spawn()
        .map_err(|e| ExtractError::Other(format!("启动解压进程失败: {}", e)))?;
    token.active_pid.store(child.id(), Ordering::SeqCst);

    let mut stdout = child.stdout.take();
    let mut stderr = child.stderr.take();

    let stderr_handle = std::thread::spawn(move || {
        let mut s = String::new();
        if let Some(ref mut err_pipe) = stderr {
            let mut buf = [0u8; 2048];
            while let Ok(n) = err_pipe.read(&mut buf) {
                if n == 0 {
                    break;
                }
                s.push_str(&String::from_utf8_lossy(&buf[..n]));
                if s.len() > 8000 {
                    s = s[s.len() - 4000..].to_string();
                }
            }
        }
        s
    });

    let re_pct = Regex::new(r"([0-9]{1,3})%").ok();
    let mut tail = String::new();
    if let Some(ref mut out_pipe) = stdout {
        let mut buf = [0u8; 1024];
        while let Ok(n) = out_pipe.read(&mut buf) {
            if n == 0 {
                break;
            }
            let chunk = String::from_utf8_lossy(&buf[..n]);
            tail.push_str(&chunk);
            if tail.len() > 8000 {
                let keep_from = tail.char_indices().rev().nth(2000).map(|(i, _)| i).unwrap_or(0);
                tail = tail[keep_from..].to_string();
            }
            if let Some(ref re) = re_pct {
                if let Some(last_m) = re.captures_iter(&chunk).last() {
                    if let Some(m) = last_m.get(1) {
                        if let Ok(pct) = m.as_str().parse::<f64>() {
                            let norm = (pct / 100.0).clamp(0.01, 0.99);
                            on_progress(
                                norm,
                                format!("正在解压 {}… {}%", group.base_title, pct as u32),
                            );
                        }
                    }
                }
            }
        }
    }

    let status = child
        .wait()
        .map_err(|e| ExtractError::Other(format!("等待解压进程结束失败: {}", e)))?;
    token.active_pid.store(0, Ordering::SeqCst);
    let err_tail = stderr_handle.join().unwrap_or_default();

    if token.is_cancelled() {
        return Err(ExtractError::Cancelled);
    }

    let exit_code = status.code().unwrap_or(-1);
    if exit_code != 0 {
        let combined = format!("{}\n{}", tail, err_tail).to_lowercase();
        if combined.contains("wrong password")
            || combined.contains("password")
            || combined.contains("encrypted")
            || exit_code == 11
        {
            return Err(ExtractError::WrongPassword);
        }
        return Err(ExtractError::Other(format!(
            "解压过程中出错（退出码 {}）。",
            exit_code
        )));
    }

    on_progress(1.0, "解压校验完成".to_string());
    Ok(())
}

fn finalize_extracted_directory(
    extracted_layer_dir: &Path,
    fallback_title: &str,
    source_archive_name: &str,
    target_library_dir: &Path,
    strip_redundant_shell: bool,
) -> Result<InstalledArchiveBundle, String> {
    let top_items: Vec<PathBuf> = fs::read_dir(extracted_layer_dir)
        .map_err(|e| e.to_string())?
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            !p.file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .starts_with('.')
        })
        .collect();

    let (source_folder_to_move, desired_folder_name) =
        if top_items.len() == 1 && top_items[0].is_dir() {
            let only = top_items[0].clone();
            let name = only
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or(fallback_title)
                .to_string();
            (only, name)
        } else {
            (
                extracted_layer_dir.to_path_buf(),
                fallback_title.to_string(),
            )
        };

    let safe_name = sanitize_windows_folder_name(&desired_folder_name);
    let mut target_root = target_library_dir.join(&safe_name);
    let mut suffix = 2usize;
    while target_root.exists() {
        target_root = target_library_dir.join(format!("{}_{}", safe_name, suffix));
        suffix += 1;
    }

    fs::rename(&source_folder_to_move, &target_root)
        .map_err(|e| format!("移动已解压游戏目录失败: {}", e))?;

    let relocated_roots = scanner::find_game_roots(&target_root);
    let mut stripped_bytes: u64 = 0;
    if strip_redundant_shell {
        for g_root in &relocated_roots {
            stripped_bytes += scanner::persist_engine_hint_and_strip_shell(g_root);
        }
    }

    Ok(InstalledArchiveBundle {
        extracted_root: target_root,
        game_roots: relocated_roots,
        source_archive_name: source_archive_name.to_string(),
        stripped_shell_bytes: stripped_bytes,
    })
}

pub fn sanitize_windows_folder_name(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .map(|c| {
            if matches!(c, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*') {
                '_'
            } else {
                c
            }
        })
        .collect();
    let trimmed = cleaned.trim().trim_end_matches('.');
    if trimmed.is_empty() {
        "RenPy_Game".to_string()
    } else {
        trimmed.to_string()
    }
}
