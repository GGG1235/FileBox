use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use std::path::Path;
use std::sync::mpsc;
use std::thread;
use tauri::WebviewWindow;

pub const CREATE_NO_WINDOW_FLAG: u32 = 0x0800_0000;

#[cfg(windows)]
use windows::{
    core::HSTRING,
    Security::Credentials::UI::{
        UserConsentVerificationResult, UserConsentVerifier, UserConsentVerifierAvailability,
    },
    Win32::{
        Foundation::{BOOL, HWND, LPARAM, POINT, RECT, WPARAM},
        Storage::FileSystem::GetDiskFreeSpaceExW,
        System::Power::{
            SetThreadExecutionState, ES_CONTINUOUS, ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED,
        },
        UI::{
            Input::KeyboardAndMouse::{
                RegisterHotKey, UnregisterHotKey, HOT_KEY_MODIFIERS, MOD_ALT, MOD_CONTROL,
                MOD_NOREPEAT, MOD_SHIFT, MOD_WIN,
            },
            WindowsAndMessaging::{
                DispatchMessageW, EnumWindows, GetClassNameW, GetCursorPos, GetMessageW,
                GetWindowLongPtrW, GetWindowRect, GetWindowThreadProcessId, IsWindowVisible,
                PeekMessageW, PostThreadMessageW, SetForegroundWindow, SetWindowLongPtrW,
                SetWindowPos, ShowWindow, SystemParametersInfoW, TranslateMessage, GWL_EXSTYLE,
                HWND_TOPMOST, MSG, PM_NOREMOVE, SPI_GETWORKAREA, SWP_FRAMECHANGED, SWP_NOACTIVATE,
                SWP_NOMOVE, SWP_NOSIZE, SW_HIDE, SW_RESTORE, SW_SHOW, SW_SHOWNOACTIVATE,
                SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS, WM_HOTKEY, WM_QUIT, WM_USER, WS_EX_APPWINDOW,
                WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST,
            },
        },
    },
};

/// Extract raw Win32 HWND (as isize) from a Tauri WebviewWindow safely across crate versions.
pub fn extract_hwnd_isize(win: &WebviewWindow) -> Option<isize> {
    if let Ok(handle) = win.window_handle() {
        if let RawWindowHandle::Win32(h) = handle.as_raw() {
            return Some(h.hwnd.get() as isize);
        }
    }
    None
}

/// Apply Win32 WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST to the Floating Ball window
/// so clicking its buttons NEVER steals focus from a running full-screen/windowed Ren'Py game
/// and it never creates a second taskbar / Alt+Tab icon.
pub fn apply_floating_ball_win32_style(win: &WebviewWindow) {
    #[cfg(windows)]
    if let Some(raw) = extract_hwnd_isize(win) {
        unsafe {
            let hwnd = HWND(raw as *mut _);
            let ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as usize;
            let new_ex = (ex
                | (WS_EX_NOACTIVATE.0 as usize)
                | (WS_EX_TOOLWINDOW.0 as usize)
                | (WS_EX_TOPMOST.0 as usize))
                & !(WS_EX_APPWINDOW.0 as usize);
            SetWindowLongPtrW(hwnd, GWL_EXSTYLE, new_ex as isize);
            let _ = SetWindowPos(
                hwnd,
                HWND_TOPMOST,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED,
            );
        }
    }
}

pub fn show_window_no_activate(win: &WebviewWindow) {
    #[cfg(windows)]
    if let Some(raw) = extract_hwnd_isize(win) {
        unsafe {
            let hwnd = HWND(raw as *mut _);
            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            let _ = SetWindowPos(
                hwnd,
                HWND_TOPMOST,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            );
        }
    }
}

pub fn set_window_rect_no_activate(win: &WebviewWindow, x: i32, y: i32, w: i32, h: i32) {
    #[cfg(windows)]
    if let Some(raw) = extract_hwnd_isize(win) {
        unsafe {
            let hwnd = HWND(raw as *mut _);
            let _ = SetWindowPos(hwnd, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE);
        }
    }
}

pub fn get_window_rect(win: &WebviewWindow) -> Option<(i32, i32, i32, i32)> {
    #[cfg(windows)]
    if let Some(raw) = extract_hwnd_isize(win) {
        unsafe {
            let hwnd = HWND(raw as *mut _);
            let mut r = RECT::default();
            if GetWindowRect(hwnd, &mut r).is_ok() {
                return Some((r.left, r.top, r.right - r.left, r.bottom - r.top));
            }
        }
    }
    None
}

pub fn get_cursor_pos() -> (i32, i32) {
    #[cfg(windows)]
    unsafe {
        let mut pt = POINT::default();
        if GetCursorPos(&mut pt).is_ok() {
            return (pt.x, pt.y);
        }
    }
    (0, 0)
}

pub fn get_primary_work_area() -> (i32, i32, i32, i32) {
    #[cfg(windows)]
    unsafe {
        let mut rc = RECT::default();
        if SystemParametersInfoW(
            SPI_GETWORKAREA,
            0,
            Some((&mut rc as *mut RECT).cast()),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        )
        .is_ok()
        {
            return (rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top);
        }
    }
    (0, 0, 1920, 1040)
}

/// Immediately hide or restore all top-level SDL/visible windows belonging to a child game PID.
pub fn set_process_windows_visible(target_pid: u32, visible: bool) {
    #[cfg(windows)]
    unsafe {
        struct Ctx {
            pid: u32,
            visible: bool,
        }
        unsafe extern "system" fn enum_cb(hwnd: HWND, lparam: LPARAM) -> BOOL {
            let ctx = &*(lparam.0 as *const Ctx);
            let mut wnd_pid: u32 = 0;
            GetWindowThreadProcessId(hwnd, Some(&mut wnd_pid));
            if wnd_pid == ctx.pid {
                let mut cls = [0u16; 64];
                let len = GetClassNameW(hwnd, &mut cls);
                let cname = String::from_utf16_lossy(&cls[..len as usize]);
                if cname.contains("SDL") || IsWindowVisible(hwnd).as_bool() || ctx.visible {
                    if cname.contains("SDL") || !ctx.visible {
                        let _ = ShowWindow(hwnd, if ctx.visible { SW_SHOW } else { SW_HIDE });
                        if ctx.visible {
                            let _ = SetForegroundWindow(hwnd);
                        }
                    }
                }
            }
            BOOL(1)
        }
        let ctx = Ctx {
            pid: target_pid,
            visible,
        };
        let _ = EnumWindows(Some(enum_cb), LPARAM((&ctx as *const Ctx) as isize));
    }
}

pub fn show_and_focus_window(win: &WebviewWindow) {
    #[cfg(windows)]
    if let Some(raw) = extract_hwnd_isize(win) {
        unsafe {
            let hwnd = HWND(raw as *mut _);
            let _ = ShowWindow(hwnd, SW_RESTORE);
            let _ = ShowWindow(hwnd, SW_SHOW);
            let _ = SetForegroundWindow(hwnd);
        }
    }
}

/// Query available free bytes on the disk volume containing `dir`.
pub fn disk_free_bytes(dir: &Path) -> Option<u64> {
    #[cfg(windows)]
    unsafe {
        let _ = std::fs::create_dir_all(dir);
        let wide = HSTRING::from(dir.as_os_str());
        let mut free_avail: u64 = 0;
        if GetDiskFreeSpaceExW(&wide, Some(&mut free_avail), None, None).is_ok() {
            return Some(free_avail);
        }
    }
    None
}

/// RAII Guard preventing Windows idle sleep during large archive extraction or LAN transfer.
pub struct PreventSleepGuard;

impl PreventSleepGuard {
    pub fn acquire() -> Self {
        #[cfg(windows)]
        unsafe {
            SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);
        }
        Self
    }
}

impl Drop for PreventSleepGuard {
    fn drop(&mut self) {
        #[cfg(windows)]
        unsafe {
            SetThreadExecutionState(ES_CONTINUOUS);
        }
    }
}

/// Prompt Windows Hello (Fingerprint / Face / System PIN) verification.
pub async fn verify_windows_hello(reason: &str) -> Result<bool, String> {
    #[cfg(windows)]
    {
        let reason_str = reason.to_string();
        return tokio::task::spawn_blocking(move || -> Result<bool, String> {
            let avail_op = UserConsentVerifier::CheckAvailabilityAsync()
                .map_err(|e| format!("Windows Hello 状态检查失败: {}", e))?;
            let avail = avail_op
                .get()
                .map_err(|e| format!("Windows Hello 读取状态失败: {}", e))?;
            if avail != UserConsentVerifierAvailability::Available {
                return Err("当前电脑未配置 Windows Hello 或系统 PIN（可在设置中配置应用自定义 PIN 码解锁）".to_string());
            }
            let req_op = UserConsentVerifier::RequestVerificationAsync(&HSTRING::from(reason_str))
                .map_err(|e| format!("拉起 Windows Hello 失败: {}", e))?;
            let res = req_op
                .get()
                .map_err(|e| format!("Windows Hello 验证异常: {}", e))?;
            Ok(res == UserConsentVerificationResult::Verified)
        })
        .await
        .map_err(|e| e.to_string())?;
    }
    #[cfg(not(windows))]
    {
        let _ = reason;
        Ok(true)
    }
}

// ============================================================================
// Global Boss Key Manager (Win32 RegisterHotKey dedicated message thread)
// ============================================================================

const WM_UPDATE_BOSS_HOTKEY: u32 = WM_USER + 101;
const BOSS_HOTKEY_ID: i32 = 0xFB01;

pub struct BossKeyManager {
    thread_id: u32,
    tx: mpsc::Sender<Option<(u32, u32)>>,
}

impl BossKeyManager {
    pub fn spawn<F>(on_triggered: F) -> Self
    where
        F: Fn() + Send + 'static,
    {
        let (tx, rx) = mpsc::channel::<Option<(u32, u32)>>();
        let (tid_tx, tid_rx) = mpsc::channel::<u32>();

        thread::spawn(move || {
            #[cfg(windows)]
            unsafe {
                // Force creation of thread message queue before sending thread ID
                let mut msg = MSG::default();
                let _ = PeekMessageW(&mut msg, HWND::default(), 0, 0, PM_NOREMOVE);
                let tid = windows::Win32::System::Threading::GetCurrentThreadId();
                let _ = tid_tx.send(tid);

                let mut registered = false;

                while GetMessageW(&mut msg, HWND::default(), 0, 0).0 > 0 {
                    if msg.message == WM_UPDATE_BOSS_HOTKEY {
                        while let Ok(spec) = rx.try_recv() {
                            if registered {
                                let _ = UnregisterHotKey(HWND::default(), BOSS_HOTKEY_ID);
                                registered = false;
                            }
                            if let Some((mods, vk)) = spec {
                                if RegisterHotKey(
                                    HWND::default(),
                                    BOSS_HOTKEY_ID,
                                    HOT_KEY_MODIFIERS(mods | MOD_NOREPEAT.0),
                                    vk,
                                )
                                .is_ok()
                                {
                                    registered = true;
                                }
                            }
                        }
                    } else if msg.message == WM_HOTKEY && msg.wParam.0 as i32 == BOSS_HOTKEY_ID {
                        on_triggered();
                    } else {
                        let _ = TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                    }
                }

                if registered {
                    let _ = UnregisterHotKey(HWND::default(), BOSS_HOTKEY_ID);
                }
            }
        });

        let thread_id = tid_rx.recv().unwrap_or(0);
        Self { thread_id, tx }
    }

    pub fn update_shortcut(&self, enabled: bool, shortcut: &str) {
        let parsed = if enabled {
            parse_hotkey_string(shortcut)
        } else {
            None
        };
        let _ = self.tx.send(parsed);
        #[cfg(windows)]
        if self.thread_id != 0 {
            unsafe {
                let _ = PostThreadMessageW(
                    self.thread_id,
                    WM_UPDATE_BOSS_HOTKEY,
                    WPARAM(0),
                    LPARAM(0),
                );
            }
        }
    }
}

impl Drop for BossKeyManager {
    fn drop(&mut self) {
        #[cfg(windows)]
        if self.thread_id != 0 {
            unsafe {
                let _ = PostThreadMessageW(self.thread_id, WM_QUIT, WPARAM(0), LPARAM(0));
            }
        }
    }
}

pub fn parse_hotkey_string(s: &str) -> Option<(u32, u32)> {
    #[cfg(windows)]
    {
        let mut mods: u32 = 0;
        let mut vk: Option<u32> = None;

        for raw_part in s.split('+').map(|p| p.trim()).filter(|p| !p.is_empty()) {
            let up = raw_part.to_uppercase();
            match up.as_str() {
                "CTRL" | "CONTROL" => mods |= MOD_CONTROL.0,
                "ALT" => mods |= MOD_ALT.0,
                "SHIFT" => mods |= MOD_SHIFT.0,
                "WIN" | "SUPER" | "META" => mods |= MOD_WIN.0,
                "SPACE" => vk = Some(0x20),
                "TAB" => vk = Some(0x09),
                "ESC" | "ESCAPE" => vk = Some(0x1B),
                "`" | "TILDE" | "BACKQUOTE" => vk = Some(0xC0),
                _ if up.starts_with('F') && up.len() <= 3 => {
                    if let Ok(n) = up[1..].parse::<u32>() {
                        if (1..=12).contains(&n) {
                            vk = Some(0x70 + (n - 1));
                        }
                    }
                }
                _ if up.len() == 1 => {
                    let b = up.as_bytes()[0];
                    if b.is_ascii_uppercase() || b.is_ascii_digit() {
                        vk = Some(b as u32);
                    }
                }
                _ => {}
            }
        }

        // Allow bare F1-F12, or modifier + key
        if let Some(code) = vk {
            if mods != 0 || (0x70..=0x7B).contains(&code) {
                return Some((mods, code));
            }
        }
        None
    }
    #[cfg(not(windows))]
    {
        let _ = s;
        None
    }
}
