# -*- coding: utf-8 -*-
# FileBox Dual-Engine Bootstrap (Compatible with Python 2.7 / Ren'Py 7.x and Python 3.12 / Ren'Py 8.x)
# Features:
#   1. Dock-less macOS Accessory child mode
#   2. Automatic Main-Thread Instant Snapshot (_filebox_snap-1) + Bidirectional LAN Snapshot Sync
#   3. Zero-menu Instant Resume via RENPY_AUTO_LOAD
#   4. Missing Windows CJK Font Automatic Fallback
#   5. Zero-Download LAN Streaming VFS (Loose files + HTTP Range RPA byte-slice streaming + Bounded LRU Cache)
#   6. UDP Control Bridge for Floating Assistive Ball

from __future__ import print_function
import os
import io
import sys
import time
import json
import zlib
import struct
import pickle
import socket
import hashlib
import threading

try:
    text_type = unicode
except NameError:
    text_type = str

try:
    from urllib.request import Request, build_opener, ProxyHandler
    from urllib.parse import quote
except ImportError:
    from urllib2 import Request, build_opener, ProxyHandler
    from urllib import quote

_direct_http_opener = build_opener(ProxyHandler({}))


def fs_path(value):
    if sys.version_info[0] == 2 and isinstance(value, bytes):
        return value.decode(sys.getfilesystemencoding() or 'utf-8', 'replace')
    return value


def env_str(value):
    if sys.version_info[0] == 2 and isinstance(value, text_type):
        return value.encode(sys.getfilesystemencoding() or 'utf-8', 'replace')
    return value


def get_env_unicode(key, default=u''):
    if sys.platform == 'win32' and sys.version_info[0] == 2:
        try:
            import ctypes
            k32 = ctypes.windll.kernel32
            wkey = key.decode('utf-8') if isinstance(key, bytes) else key
            req = k32.GetEnvironmentVariableW(wkey, None, 0)
            if req == 0:
                return default
            buf = ctypes.create_unicode_buffer(req + 1)
            got = k32.GetEnvironmentVariableW(wkey, buf, req + 1)
            if got > 0:
                return buf.value
        except Exception:
            pass
    val = os.environ.get(key)
    if val is None:
        return default
    return fs_path(val)


def _get_pygame():
    try:
        import renpy.pygame as pg
        return pg
    except Exception:
        import pygame_sdl2 as pg
        return pg


if sys.platform == 'darwin':
    os.environ['SDL_MAC_BACKGROUND_APP'] = env_str('1')

SNAPSHOT_SLOT = '_filebox_snap-1'

ENGINE_ROOT = get_env_unicode('FILEBOX_ENGINE_ROOT', '')
GAME_BASE = get_env_unicode('FILEBOX_GAME_BASE', '')
GAME_ROOT = get_env_unicode('FILEBOX_GAME_DIR', os.path.join(GAME_BASE, 'game'))
SAVE_ROOT = get_env_unicode('FILEBOX_SAVE_DIR', os.path.join(GAME_BASE, 'saves'))
LOG_ROOT = os.path.join(SAVE_ROOT, 'logs')
SCREENSHOT_ROOT = os.path.join(SAVE_ROOT, 'screenshots')
FALLBACK_FONT = get_env_unicode('FILEBOX_FALLBACK_FONT', '')
CTRL_INFO_FILE = get_env_unicode('FILEBOX_CTRL_FILE', '')
CTRL_TOKEN = os.environ.get('FILEBOX_CTRL_TOKEN', '')
INITIAL_MUTED = os.environ.get('FILEBOX_INITIAL_MUTE', '0') == '1'
RESUME_SNAPSHOT = os.environ.get('FILEBOX_RESUME_SNAPSHOT', '1') == '1'
HIDE_WIN_TASKBAR = os.environ.get('FILEBOX_HIDE_TASKBAR', '0') == '1'
PARENT_PID = int(os.environ.get('FILEBOX_PARENT_PID', '0') or '0')
LAUNCH_SPEC_FILE = get_env_unicode('FILEBOX_LAUNCH_SPEC_FILE', '')
IS_IOS_EMBEDDED = os.environ.get('FILEBOX_IOS_EMBEDDED', '0') == '1'

# Optional LAN Zero-Download Remote Streaming Config
REMOTE_SERVER_URL = os.environ.get('FILEBOX_REMOTE_URL', '').rstrip('/')
REMOTE_GAME_ID = os.environ.get('FILEBOX_REMOTE_GAME_ID', '')
REMOTE_CACHE_DIR = get_env_unicode('FILEBOX_REMOTE_CACHE_DIR', os.path.join(SAVE_ROOT, '_stream_cache'))
REMOTE_CACHE_LIMIT_BYTES = int(os.environ.get('FILEBOX_REMOTE_CACHE_MB', '512') or '512') * 1024 * 1024

_hooks_installed = False
_runtime_hooks_installed = False
_control_server_started = False
_watchdog_started = False
_window_activated_once = False
_local_muted = False
_boss_prev_muted = False
_boss_hidden = False
_snapshot_saved = False
_ios_hard_quit_requested = False

_orig_loader_load = None
_orig_loader_loadable = None
_orig_loader_load_core = None
_orig_dcore_mobile_save = None
_orig_dcore_check_suspend = None
_orig_dcore_set_mode = None
_orig_exports_quit = None
_orig_im_cache_init = None

_ios_task_info_fn = None
_ios_mach_self_port = None
_ios_last_mem_check_ts = 0.0
_ios_last_mem_trim_ts = 0.0

# Remote VFS in-memory index
_remote_loose_files = {}   # lower_norm_path -> exact_rel_path
_remote_rpa_entries = {}   # lower_norm_path -> (rpa_rel_path, offset, dlen, prefix_bytes)
_remote_rpa_exact_names = {}  # lower_norm_path -> original vname in archive
_cache_lock = threading.Lock()


# ============================================================================
# Remote LAN Zero-Download Streaming VFS & Snapshot Sync
# ============================================================================

def _norm_vfs_key(rel_path):
    if isinstance(rel_path, bytes):
        rel_path = rel_path.decode('utf-8', 'replace')
    return rel_path.replace('\\', '/').lstrip('/').lower()


def _http_get_bytes(url, byte_range=None, timeout=15):
    req = Request(url)
    if byte_range is not None:
        req.add_header('Range', 'bytes=%d-%d' % (byte_range[0], byte_range[1]))
    resp = _direct_http_opener.open(req, timeout=timeout)
    try:
        return resp.read()
    finally:
        try:
            resp.close()
        except Exception:
            pass


def _http_put_bytes(url, payload, timeout=15):
    req = Request(url, data=payload)
    req.get_method = lambda: 'PUT'
    req.add_header('Content-Type', 'application/octet-stream')
    req.add_header('Content-Length', str(len(payload)))
    resp = _direct_http_opener.open(req, timeout=timeout)
    try:
        resp.read()
    finally:
        try:
            resp.close()
        except Exception:
            pass


def _remote_file_url(rel_path):
    enc_id = quote(REMOTE_GAME_ID.encode('utf-8') if isinstance(REMOTE_GAME_ID, text_type) else REMOTE_GAME_ID)
    enc_path = quote(rel_path.encode('utf-8') if isinstance(rel_path, text_type) else rel_path)
    return '%s/api/remote/file?id=%s&path=%s' % (REMOTE_SERVER_URL, enc_id, enc_path)


def _enforce_lru_cache_limit():
    if not os.path.isdir(REMOTE_CACHE_DIR):
        return
    entries = []
    total = 0
    for root, _, files in os.walk(REMOTE_CACHE_DIR):
        for fn in files:
            fp = os.path.join(root, fn)
            try:
                st = os.stat(fp)
                total += st.st_size
                entries.append((st.st_mtime, st.st_size, fp))
            except OSError:
                pass
    if total <= REMOTE_CACHE_LIMIT_BYTES:
        return
    entries.sort(key=lambda x: x[0])
    target = int(REMOTE_CACHE_LIMIT_BYTES * 0.82)
    for _, sz, fp in entries:
        if total <= target:
            break
        try:
            os.remove(fp)
            total -= sz
        except OSError:
            pass


def _fetch_remote_asset_to_cache(name):
    key = _norm_vfs_key(name)
    # Build deterministic cache path keeping original extension for SDL/FFmpeg compatibility
    ext = os.path.splitext(key)[1]
    digest = hashlib.sha1(key.encode('utf-8')).hexdigest()
    cached_path = os.path.join(REMOTE_CACHE_DIR, digest[:2], digest + ext)

    if os.path.isfile(cached_path):
        try:
            os.utime(cached_path, None)
        except OSError:
            pass
        return cached_path

    raw_data = None
    if key in _remote_loose_files:
        exact_rel = _remote_loose_files[key]
        raw_data = _http_get_bytes(_remote_file_url(exact_rel), timeout=30)
    elif key in _remote_rpa_entries:
        rpa_rel, off, dlen, prefix = _remote_rpa_entries[key]
        rem = dlen - len(prefix)
        if rem > 0:
            slice_bytes = _http_get_bytes(_remote_file_url(rpa_rel), byte_range=(off, off + rem - 1), timeout=30)
            raw_data = prefix + slice_bytes
        else:
            raw_data = prefix
    else:
        return None

    if raw_data is None:
        return None

    with _cache_lock:
        parent = os.path.dirname(cached_path)
        if not os.path.isdir(parent):
            try:
                os.makedirs(parent)
            except OSError:
                pass
        tmp_p = cached_path + '.tmp_%d' % threading.current_thread().ident
        with open(tmp_p, 'wb') as f:
            f.write(raw_data)
        try:
            os.replace(tmp_p, cached_path)
        except AttributeError:
            if os.path.exists(cached_path):
                os.remove(cached_path)
            os.rename(tmp_p, cached_path)
        _enforce_lru_cache_limit()

    return cached_path


def _parse_remote_rpa_tail(rpa_rel, rpa_size):
    if rpa_size < 40:
        return
    head = _http_get_bytes(_remote_file_url(rpa_rel), byte_range=(0, 63), timeout=10)
    first_line = head.splitlines()[0] if head else b''
    if first_line.startswith(b'RPA-3.0 '):
        parts = first_line.strip().split()
        idx_off = int(parts[1], 16)
        key = int(parts[2], 16)
    elif first_line.startswith(b'RPA-2.0 '):
        parts = first_line.strip().split()
        idx_off = int(parts[1], 16)
        key = 0
    else:
        return

    comp_idx = _http_get_bytes(_remote_file_url(rpa_rel), byte_range=(idx_off, rpa_size - 1), timeout=20)
    raw_idx = zlib.decompress(comp_idx)
    if sys.version_info[0] >= 3:
        idx = pickle.loads(raw_idx, encoding='latin1')
    else:
        idx = pickle.loads(raw_idx)

    for vname, items in idx.items():
        if not items:
            continue
        item = items[0]
        if len(item) == 2:
            off, dlen = item
            prefix = b''
        else:
            off, dlen, prefix = item
            if sys.version_info[0] >= 3 and isinstance(prefix, str):
                prefix = prefix.encode('latin1')
        norm_k = _norm_vfs_key(vname)
        if isinstance(vname, bytes):
            exact_vname = vname.decode('utf-8', 'replace')
        else:
            exact_vname = vname
        exact_vname = exact_vname.replace('\\', '/').lstrip('/')
        _remote_rpa_entries[norm_k] = (rpa_rel, off ^ key, dlen ^ key, prefix)
        _remote_rpa_exact_names[norm_k] = exact_vname


def _bootstrap_remote_vfs_and_snapshots():
    if not REMOTE_SERVER_URL or not REMOTE_GAME_ID:
        return

    if not os.path.isdir(GAME_ROOT):
        os.makedirs(GAME_ROOT)
    if not os.path.isdir(REMOTE_CACHE_DIR):
        os.makedirs(REMOTE_CACHE_DIR)

    enc_id = quote(REMOTE_GAME_ID.encode('utf-8') if isinstance(REMOTE_GAME_ID, text_type) else REMOTE_GAME_ID)

    # 1. Fetch remote game manifest
    manifest_url = '%s/api/remote/manifest?id=%s' % (REMOTE_SERVER_URL, enc_id)
    raw_manifest = _http_get_bytes(manifest_url, timeout=15)
    manifest = json.loads(raw_manifest.decode('utf-8'))

    eager_exts = ('.rpy', '.rpyc', '.rpym', '.rpymc', '.py', '.json', '.txt', '.ttf', '.otf', '.ttc', '.woff2')
    sdk_fonts_local = os.path.join(GAME_BASE, 'sdk-fonts')
    for entry in manifest.get('files', []):
        rel = entry['path']
        sz = int(entry.get('size', 0))
        lower = rel.lower()

        if rel.startswith('@sdk-fonts/'):
            sub_fn = rel[len('@sdk-fonts/'):]
            local_dst = os.path.join(sdk_fonts_local, sub_fn.replace('/', os.sep))
            if not os.path.isfile(local_dst) or os.path.getsize(local_dst) != sz:
                parent = os.path.dirname(local_dst)
                if not os.path.isdir(parent):
                    os.makedirs(parent)
                data = _http_get_bytes(_remote_file_url(rel), timeout=25)
                with open(local_dst, 'wb') as f:
                    f.write(data)
            continue

        # Never copy host's precompiled screens.rpyb/bytecode across platforms (macOS vs iOS variant mismatch!)
        if lower.startswith('cache/') and lower.endswith('.rpyb'):
            continue

        if lower.endswith('.rpa'):
            try:
                _parse_remote_rpa_tail(rel, sz)
            except Exception as e:
                sys.stderr.write('[FileBox Remote] RPA index warning (%s): %s\n' % (rel, e))
        elif lower.endswith(eager_exts) and sz < 32 * 1024 * 1024:
            # Eagerly sync scripts, Python helpers, configs, and bundled CJK fonts into local stub GAME_ROOT!
            local_dst = os.path.join(GAME_ROOT, rel.replace('/', os.sep))
            if not os.path.isfile(local_dst) or os.path.getsize(local_dst) != sz:
                parent = os.path.dirname(local_dst)
                if not os.path.isdir(parent):
                    os.makedirs(parent)
                data = _http_get_bytes(_remote_file_url(rel), timeout=25)
                with open(local_dst, 'wb') as f:
                    f.write(data)
        else:
            _remote_loose_files[_norm_vfs_key(rel)] = rel

    # 2. Pull latest snapshot & persistent from host server if newer
    try:
        saves_meta_url = '%s/api/remote/saves-list?id=%s' % (REMOTE_SERVER_URL, enc_id)
        saves_info = json.loads(_http_get_bytes(saves_meta_url, timeout=8).decode('utf-8'))
        for sitem in saves_info.get('files', []):
            sname = sitem['name']
            remote_mtime = float(sitem.get('mtime', 0))
            local_sfile = os.path.join(SAVE_ROOT, sname)
            local_mtime = os.path.getmtime(local_sfile) if os.path.isfile(local_sfile) else 0.0
            if remote_mtime > local_mtime + 1.0:
                surl = '%s/api/remote/save-file?id=%s&name=%s' % (
                    REMOTE_SERVER_URL, enc_id, quote(sname.encode('utf-8') if isinstance(sname, text_type) else sname)
                )
                sbytes = _http_get_bytes(surl, timeout=15)
                with open(local_sfile, 'wb') as sf:
                    sf.write(sbytes)
    except Exception as e:
        sys.stderr.write('[FileBox Remote] Snapshot pull note: %s\n' % (e,))


def _push_snapshots_to_remote():
    if not REMOTE_SERVER_URL or not REMOTE_GAME_ID or not os.path.isdir(SAVE_ROOT):
        return
    enc_id = quote(REMOTE_GAME_ID.encode('utf-8') if isinstance(REMOTE_GAME_ID, text_type) else REMOTE_GAME_ID)
    for fn in os.listdir(SAVE_ROOT):
        if (fn.startswith(SNAPSHOT_SLOT) and fn.endswith('.save')) or fn == 'persistent' or fn.endswith('.save'):
            fp = os.path.join(SAVE_ROOT, fn)
            if os.path.isfile(fp):
                try:
                    with open(fp, 'rb') as f:
                        payload = f.read()
                    enc_fn = quote(fn.encode('utf-8') if isinstance(fn, text_type) else fn)
                    url = '%s/api/remote/save-file?id=%s&name=%s' % (REMOTE_SERVER_URL, enc_id, enc_fn)
                    _http_put_bytes(url, payload, timeout=12)
                except Exception:
                    pass


# ============================================================================
# macOS Accessory Window & Instant Snapshot Hooks
# ============================================================================

def _win_find_process_hwnds():
    if sys.platform != 'win32':
        return []
    hwnds = []
    try:
        import ctypes
        from ctypes import wintypes
        user32 = ctypes.windll.user32
        my_pid = os.getpid()

        WNDENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)

        def _cb(hwnd, lparam):
            pid = wintypes.DWORD()
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
            if pid.value == my_pid:
                # Filter out dummy/message-only invisible helper windows unless already hidden by boss key
                cls_buf = ctypes.create_unicode_buffer(64)
                user32.GetClassNameW(hwnd, cls_buf, 64)
                cname = cls_buf.value
                if 'SDL' in cname or user32.IsWindowVisible(hwnd):
                    hwnds.append(hwnd)
            return True

        user32.EnumWindows(WNDENUMPROC(_cb), 0)
    except Exception:
        pass
    return hwnds


def _win_apply_taskbar_stealth_if_needed():
    if sys.platform != 'win32' or not HIDE_WIN_TASKBAR:
        return
    try:
        import ctypes
        user32 = ctypes.windll.user32
        GWL_EXSTYLE = -20
        WS_EX_TOOLWINDOW = 0x00000080
        WS_EX_APPWINDOW = 0x00040000
        for hwnd in _win_find_process_hwnds():
            ex = user32.GetWindowLongW(hwnd, GWL_EXSTYLE)
            new_ex = (ex | WS_EX_TOOLWINDOW) & (~WS_EX_APPWINDOW)
            if new_ex != ex:
                user32.SetWindowLongW(hwnd, GWL_EXSTYLE, new_ex)
    except Exception:
        pass


def _win_activate_window():
    if sys.platform != 'win32':
        return
    try:
        import ctypes
        user32 = ctypes.windll.user32
        SW_RESTORE = 9
        SW_SHOW = 5
        for hwnd in _win_find_process_hwnds():
            if user32.IsIconic(hwnd):
                user32.ShowWindow(hwnd, SW_RESTORE)
            else:
                user32.ShowWindow(hwnd, SW_SHOW)
            user32.SetForegroundWindow(hwnd)
    except Exception:
        pass


def _win_set_boss_stealth(hide):
    global _boss_hidden, _boss_prev_muted
    if sys.platform != 'win32':
        return
    try:
        import ctypes
        user32 = ctypes.windll.user32
        SW_HIDE = 0
        SW_SHOW = 5
        if hide:
            if not _boss_hidden:
                _boss_prev_muted = _local_muted
                _boss_hidden = True
            _toggle_mute(True)
            for hwnd in _win_find_process_hwnds():
                user32.ShowWindow(hwnd, SW_HIDE)
        else:
            was_hidden = _boss_hidden
            _boss_hidden = False
            for hwnd in _win_find_process_hwnds():
                user32.ShowWindow(hwnd, SW_SHOW)
                user32.SetForegroundWindow(hwnd)
            if was_hidden:
                _toggle_mute(_boss_prev_muted)
    except Exception:
        pass
def _mac_set_accessory_and_activate(bring_to_front=True):
    if sys.platform == 'win32':
        _win_apply_taskbar_stealth_if_needed()
        if bring_to_front and not _boss_hidden:
            _win_activate_window()
        return
    if sys.platform != 'darwin' or IS_IOS_EMBEDDED or os.environ.get('RENPY_IOS') == '1':
        return
    try:
        import ctypes
        import ctypes.util
        objc = None
        for cand in ('/usr/lib/libobjc.A.dylib', '/usr/lib/libobjc.dylib'):
            try:
                objc = ctypes.cdll.LoadLibrary(cand)
                if objc is not None:
                    break
            except Exception:
                pass
        if objc is None:
            objc_path = ctypes.util.find_library('objc')
            if not objc_path:
                return
            objc = ctypes.cdll.LoadLibrary(objc_path)

        objc.objc_getClass.restype = ctypes.c_void_p
        objc.objc_getClass.argtypes = [ctypes.c_char_p]
        objc.sel_registerName.restype = ctypes.c_void_p
        objc.sel_registerName.argtypes = [ctypes.c_char_p]

        msg_obj = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(('objc_msgSend', objc))
        ns_app = msg_obj(objc.objc_getClass(b'NSApplication'), objc.sel_registerName(b'sharedApplication'))
        if not ns_app:
            return

        msg_policy = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_long)(('objc_msgSend', objc))
        msg_policy(ns_app, objc.sel_registerName(b'setActivationPolicy:'), 1)

        if bring_to_front:
            msg_act = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_bool)(('objc_msgSend', objc))
            msg_act(ns_app, objc.sel_registerName(b'activateIgnoringOtherApps:'), True)
    except Exception:
        pass


def _save_instant_snapshot(update_cover=False):
    global _snapshot_saved
    if _snapshot_saved:
        return
    _snapshot_saved = True

    try:
        import renpy
        in_main_menu = getattr(renpy.store, 'main_menu', True)
        in_replay = getattr(renpy.store, '_in_replay', False)
        if not in_main_menu and not in_replay:
            if update_cover and os.path.isdir(SAVE_ROOT):
                try:
                    cover_fp = os.path.join(SAVE_ROOT, '.filebox_cover.png')
                    draw = getattr(renpy.display, 'draw', None)
                    if draw is not None and hasattr(draw, 'screenshot'):
                        surf = draw.screenshot(None)
                        if surf is not None:
                            w, h = surf.get_size()
                            if w > 384:
                                nh = max(1, int(h * 384 // w))
                                surf = renpy.display.scale.smoothscale(surf, (384, nh))
                            pg = _get_pygame()
                            pg.image.save(surf, cover_fp)
                except Exception:
                    pass
            # Remove older snapshot variants before writing fresh one
            if os.path.isdir(SAVE_ROOT):
                for fn in os.listdir(SAVE_ROOT):
                    if fn.startswith(SNAPSHOT_SLOT) and fn.endswith('.save'):
                        try:
                            os.remove(os.path.join(SAVE_ROOT, fn))
                        except OSError:
                            pass
            try:
                renpy.loadsave.save(
                    SNAPSHOT_SLOT,
                    extra_info='FileBox Instant Snapshot',
                    mutate_flag=False,
                    include_screenshot=False
                )
            except TypeError:
                renpy.loadsave.save(SNAPSHOT_SLOT, 'FileBox Instant Snapshot')

            try:
                renpy.persistent.update(True)
                if hasattr(renpy.persistent, 'save_on_quit_MP'):
                    renpy.persistent.save_on_quit_MP()
            except Exception:
                pass
    except Exception as e:
        try:
            sys.stderr.write('[FileBox] Snapshot save warning: %s\n' % (e,))
        except Exception:
            pass

    _push_snapshots_to_remote()


def _find_fallback_font():
    candidates = []
    if FALLBACK_FONT:
        candidates.append(FALLBACK_FONT)
    sdk_fonts_dir = os.path.join(GAME_BASE, 'sdk-fonts')
    if os.path.isdir(sdk_fonts_dir):
        try:
            for fn in os.listdir(sdk_fonts_dir):
                if fn.lower().endswith(('.ttf', '.otf', '.ttc')):
                    candidates.append(os.path.join(sdk_fonts_dir, fn))
        except Exception:
            pass
    try:
        bundled_cjk = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'FileBoxCJKFallback.ttf')
        candidates.append(bundled_cjk)
    except Exception:
        pass
    if sys.platform == 'win32':
        windir = get_env_unicode('WINDIR', r'C:\Windows')
        fonts_dir = os.path.join(windir, 'Fonts')
        for fn in ('msyh.ttc', 'msyh.ttf', 'simhei.ttf', 'simsun.ttc', 'Deng.ttf', 'YuGothM.ttc', 'malgun.ttf'):
            candidates.append(os.path.join(fonts_dir, fn))
    else:
        candidates.extend([
            '/System/Library/Fonts/STHeiti Medium.ttc',
            '/System/Library/Fonts/PingFang.ttc',
            '/System/Library/Fonts/CoreUI/PingFangUI.ttc',
            '/System/Library/Fonts/CoreUI/PingFang.ttc',
            '/System/Library/Fonts/Core/PingFangUI.ttc',
            '/System/Library/Fonts/Core/PingFang.ttc',
            '/System/Library/Fonts/LanguageSupport/PingFang.ttc',
            '/System/Library/Fonts/Supplemental/Songti.ttc',
            '/System/Library/Fonts/Hiragino Sans GB.ttc',
        ])
    for path in candidates:
        try:
            if path and os.path.isfile(path):
                return path
        except Exception:
            pass
    try:
        if os.path.isdir('/System/Library/Fonts'):
            for root, _, files in os.walk('/System/Library/Fonts'):
                for fn in files:
                    low = fn.lower()
                    if ('pingfang' in low or 'stheit' in low) and low.endswith(('.ttc', '.ttf', '.otf')):
                        return os.path.join(root, fn)
    except Exception:
        pass
    if ENGINE_ROOT and sys.version_info[0] >= 3:
        wqy = os.path.join(ENGINE_ROOT, 'renpy', 'common', '_WenQuanYiMicroHei.woff2')
        if os.path.isfile(wqy):
            return wqy
    return None


def _contains_cjk_char(s):
    if not s:
        return False
    try:
        if not isinstance(s, text_type):
            s = s.decode('utf-8', 'ignore')
        for ch in s:
            cp = ord(ch)
            if (0x3040 <= cp <= 0x30FF) or (0x3400 <= cp <= 0x9FFF) or (0xAC00 <= cp <= 0xD7AF):
                return True
    except Exception:
        pass
    return False


def _game_uses_cjk():
    if _contains_cjk_char(GAME_BASE) or _contains_cjk_char(GAME_ROOT):
        return True
    if os.path.isdir(os.path.join(GAME_BASE, 'sdk-fonts')):
        return True
    for rel in (
        'zzz_local_recovery_translations.rpy',
        'zzz_local_recovery_translations.rpyc',
        'local_recovery_translations.json',
        'tl/chinese',
        'tl/schinese',
        'tl/tchinese',
        'tl/japanese',
        'tl/korean',
    ):
        if os.path.exists(os.path.join(GAME_ROOT, rel)):
            return True
    return False


def _ttf_cmap_has_codepoint(data, target_cp):
    if len(data) < 64:
        return False
    tag0 = data[:4]
    if tag0 == b'ttcf':
        return True
    if tag0 not in (b'\x00\x01\x00\x00', b'OTTO', b'true'):
        return False
    try:
        num_tables = struct.unpack('>H', data[4:6])[0]
        cmap_off = 0
        for i in range(num_tables):
            off = 12 + i * 16
            if off + 16 > len(data):
                break
            if data[off:off+4] == b'cmap':
                cmap_off = struct.unpack('>I', data[off+8:off+12])[0]
                break
        if not cmap_off or cmap_off + 4 > len(data):
            return False
        nsub = struct.unpack('>H', data[cmap_off+2:cmap_off+4])[0]
        for i in range(nsub):
            rec = cmap_off + 4 + i * 8
            if rec + 8 > len(data):
                break
            sub_rel = struct.unpack('>I', data[rec+4:rec+8])[0]
            so = cmap_off + sub_rel
            if so + 4 > len(data):
                continue
            fmt = struct.unpack('>H', data[so:so+2])[0]
            if fmt == 4 and so + 14 <= len(data):
                seg_count = struct.unpack('>H', data[so+6:so+8])[0] // 2
                end_codes = so + 14
                start_codes = end_codes + 2 * seg_count + 2
                if start_codes + 2 * seg_count > len(data):
                    continue
                for s in range(seg_count):
                    ec = struct.unpack('>H', data[end_codes+2*s:end_codes+2*s+2])[0]
                    if ec >= target_cp:
                        sc = struct.unpack('>H', data[start_codes+2*s:start_codes+2*s+2])[0]
                        if sc <= target_cp:
                            return True
                        break
            elif fmt == 12 and so + 16 <= len(data):
                ngroups = struct.unpack('>I', data[so+12:so+16])[0]
                goff = so + 16
                for _ in range(min(ngroups, 100000)):
                    if goff + 12 > len(data):
                        break
                    sc, ec, _ = struct.unpack('>III', data[goff:goff+12])
                    if ec >= target_cp:
                        if sc <= target_cp:
                            return True
                        break
                    goff += 12
    except Exception:
        return True
    return False


def _is_icon_or_emoji_font_name(lower_name):
    base = os.path.basename(lower_name)
    for tok in ('emoji', 'icon', 'awesome', 'symbol', 'glyph', 'dingbat', 'wingding', 'material'):
        if tok in base:
            return True
    return False


def _install_python2_texture_release_fix():
    # Official Ren'Py 7.8.7 (compiled with Cython 3 on Python 2.7) lost GLTexture.__del__
    # and TextureCore.__del__ because Cython 3 emits PEP 442 tp_finalize (#if PY_VERSION_HEX >= 0x03040000),
    # which compiles to nothing on Python 2.7! Without restoring __del__ on the Python Texture subclasses,
    # NO OpenGL / MetalANGLE texture or video frame is ever freed, hitting iOS Jetsam ~2.1 GB in minutes.
    if sys.version_info[0] != 2:
        return
    try:
        import gc
        get_refs = gc.get_referents

        try:
            import renpy.gl2.gl2texture as gl2
            if '__del__' not in vars(gl2.GLTexture) and '__del__' not in vars(gl2.Texture):
                loader_cls = gl2.TextureLoader
                plain_lists = [f for f in get_refs(loader_cls(None)) if type(f) is list]
                if len(plain_lists) == 1:
                    def _release_gl2_texture(
                        self,
                        _get_refs=get_refs,
                        _loader_t=loader_cls,
                        _list_t=list,
                        _type=type,
                        _exc=Exception
                    ):
                        try:
                            if not self.loaded:
                                return
                            for ref in _get_refs(self):
                                if _type(ref) is _loader_t:
                                    for field in _get_refs(ref):
                                        if _type(field) is _list_t:
                                            field.append(self.number)
                                            return
                                    return
                        except _exc:
                            pass

                    gl2.Texture.__del__ = _release_gl2_texture
        except Exception as e:
            try:
                sys.stderr.write('[FileBox] GL2 texture release patch warning: %s\n' % (e,))
            except Exception:
                pass

        try:
            import renpy.gl.gltexture as gl
            if '__del__' not in vars(gl.TextureCore) and '__del__' not in vars(gl.Texture):
                def _release_gl1_texture(self, _exc=Exception):
                    try:
                        fl = self.free_list
                        if fl is not None:
                            fl.append(self)
                            self.free_list = None
                    except _exc:
                        pass

                gl.Texture.__del__ = _release_gl1_texture
        except Exception:
            pass
    except Exception:
        pass


def _get_ios_phys_footprint_bytes():
    global _ios_task_info_fn, _ios_mach_self_port
    if not IS_IOS_EMBEDDED:
        return 0
    try:
        import ctypes
        if _ios_task_info_fn is None:
            libc = ctypes.CDLL(None)
            mach_self = libc.mach_task_self
            mach_self.argtypes = []
            mach_self.restype = ctypes.c_uint32
            _ios_mach_self_port = mach_self()

            tinfo = libc.task_info
            tinfo.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
            tinfo.restype = ctypes.c_int
            _ios_task_info_fn = tinfo

        # TASK_VM_INFO = 22, TASK_VM_INFO_COUNT = 93 (372 bytes), offsetof(phys_footprint) = 144 on arm64 Darwin
        buf = ctypes.create_string_buffer(384)
        cnt = ctypes.c_uint32(93)
        kr = _ios_task_info_fn(_ios_mach_self_port, 22, buf, ctypes.byref(cnt))
        if kr == 0 and cnt.value * 4 >= 152:
            return struct.unpack_from('<Q', buf.raw, 144)[0]
    except Exception:
        pass
    return 0


def _flush_ios_memory_pressure(aggressive=False):
    try:
        import gc
        import renpy
        if aggressive:
            try:
                renpy.exports.free_memory()
            except Exception:
                pass
        else:
            try:
                import renpy.display.im as rim
                rim.cache.clear()
            except Exception:
                pass
            try:
                import renpy.display.render as rrender
                rrender.free_memory()
            except Exception:
                pass
            try:
                import renpy.text.font as rfont
                rfont.free_memory()
            except Exception:
                pass
            iface = getattr(renpy.display, 'interface', None)
            if iface is not None:
                iface.force_redraw = True

        gc.collect(2)
        if gc.garbage:
            del gc.garbage[:]

        draw = getattr(renpy.display, 'draw', None)
        if draw is not None and hasattr(draw, 'kill_textures'):
            draw.kill_textures()
    except Exception:
        pass


def _ios_periodic_memory_guard():
    global _ios_last_mem_check_ts, _ios_last_mem_trim_ts
    now = time.time()
    if now - _ios_last_mem_check_ts < 2.5:
        return
    _ios_last_mem_check_ts = now

    fp = _get_ios_phys_footprint_bytes()
    if fp <= 0:
        return
    # iOS 6 GB devices enforce ~2097 MB per-process Jetsam ceiling; trim cached surfaces/textures softly well before it!
    soft_limit = 1300 * 1024 * 1024
    hard_limit = 1580 * 1024 * 1024
    if fp >= hard_limit and (now - _ios_last_mem_trim_ts >= 2.5):
        _ios_last_mem_trim_ts = now
        _flush_ios_memory_pressure(aggressive=True)
    elif fp >= soft_limit and (now - _ios_last_mem_trim_ts >= 6.0):
        _ios_last_mem_trim_ts = now
        _flush_ios_memory_pressure(aggressive=False)


def _install_late_engine_hooks():
    global _runtime_hooks_installed
    global _orig_dcore_mobile_save, _orig_dcore_check_suspend, _orig_dcore_set_mode
    global _orig_exports_quit, _orig_im_cache_init
    if _runtime_hooks_installed:
        return
    _runtime_hooks_installed = True

    _install_python2_texture_release_fix()

    try:
        import gc
        import renpy
        import renpy.display.core as dcore
        is_ios_runtime = bool(IS_IOS_EMBEDDED or getattr(renpy, 'ios', False))

        def filebox_quit_event(self):
            if IS_IOS_EMBEDDED and not _ios_hard_quit_requested:
                _enter_ios_shelf_suspend()
                return
            _save_instant_snapshot()
            renpy.exports.quit(save=False)

        dcore.Interface.quit_event = filebox_quit_event

        if hasattr(dcore.Interface, 'mobile_save'):
            if _orig_dcore_mobile_save is None:
                _orig_dcore_mobile_save = dcore.Interface.mobile_save
            orig_mobile_save = _orig_dcore_mobile_save
            def filebox_mobile_save(self):
                global _snapshot_saved
                _snapshot_saved = False
                _save_instant_snapshot()
                _snapshot_saved = False
                return orig_mobile_save(self)
            dcore.Interface.mobile_save = filebox_mobile_save

        if hasattr(dcore.Interface, 'check_suspend'):
            if _orig_dcore_check_suspend is None:
                _orig_dcore_check_suspend = dcore.Interface.check_suspend
            orig_check_suspend = _orig_dcore_check_suspend
            pg = _get_pygame()
            low_mem_type = getattr(pg, 'APP_LOWMEMORY', None)
            def filebox_check_suspend(self, ev):
                if low_mem_type is not None and getattr(ev, 'type', None) == low_mem_type:
                    _flush_ios_memory_pressure(aggressive=True)
                    return True
                return orig_check_suspend(self, ev)
            dcore.Interface.check_suspend = filebox_check_suspend

        if _orig_exports_quit is None:
            _orig_exports_quit = renpy.exports.quit
        orig_exports_quit = _orig_exports_quit

        def filebox_exports_quit(*args, **kwargs):
            if IS_IOS_EMBEDDED and not _ios_hard_quit_requested:
                _enter_ios_shelf_suspend()
                return None
            _save_instant_snapshot()
            return orig_exports_quit(*args, **kwargs)

        renpy.exports.quit = filebox_exports_quit
        try:
            import renpy.exports.restartexports as rexports
            rexports.quit = filebox_exports_quit
        except Exception:
            pass

        if is_ios_runtime:
            try:
                import renpy.display.im as rim
                if _orig_im_cache_init is None:
                    _orig_im_cache_init = rim.cache.init
                orig_cache_init = _orig_im_cache_init
                def filebox_ios_cache_init():
                    rv = orig_cache_init()
                    # Cap CPU surface cache to <= 140 MB on iOS unified memory (PC default 400 MB+ wastes unified RAM!)
                    max_ios_pixels = (140 * 1024 * 1024) // 4
                    if getattr(rim.cache, 'cache_limit', 0) > max_ios_pixels:
                        rim.cache.cache_limit = max_ios_pixels
                    # Collect cyclic Render/Texture graphs faster during movies & fast scene transitions
                    cur_th = getattr(renpy.config, 'gc_thresholds', None)
                    if isinstance(cur_th, tuple) and len(cur_th) == 3 and cur_th[0] > 4000:
                        renpy.config.gc_thresholds = (4000, 8, 8)
                        gc.set_threshold(4000, 8, 8)
                    if getattr(renpy.config, 'idle_gc_count', 2500) > 900:
                        renpy.config.idle_gc_count = 900
                    return rv
                rim.cache.init = filebox_ios_cache_init
            except Exception:
                pass

            if hasattr(renpy.config, 'periodic_callbacks') and _ios_periodic_memory_guard not in renpy.config.periodic_callbacks:
                renpy.config.periodic_callbacks.append(_ios_periodic_memory_guard)

        if sys.platform == 'win32':
            if hasattr(dcore.Interface, 'set_mode'):
                if _orig_dcore_set_mode is None:
                    _orig_dcore_set_mode = dcore.Interface.set_mode
                orig_win_set_mode = _orig_dcore_set_mode
                def filebox_win_set_mode(self, *args, **kwargs):
                    rv = orig_win_set_mode(self, *args, **kwargs)
                    _win_apply_taskbar_stealth_if_needed()
                    return rv
                dcore.Interface.set_mode = filebox_win_set_mode

        if sys.platform == 'darwin' and not is_ios_runtime:
            if hasattr(dcore.Interface, 'set_mode'):
                if _orig_dcore_set_mode is None:
                    _orig_dcore_set_mode = dcore.Interface.set_mode
                orig_set_mode = _orig_dcore_set_mode
                def filebox_mac_set_mode(self, *args, **kwargs):
                    rv = orig_set_mode(self, *args, **kwargs)
                    _mac_set_accessory_and_activate(bring_to_front=True)
                    return rv
                dcore.Interface.set_mode = filebox_mac_set_mode

            if hasattr(dcore.Interface, 'set_icon'):
                dcore.Interface.set_icon = lambda self: None

        def _on_interact():
            global _window_activated_once
            if not _window_activated_once:
                _window_activated_once = True
                _mac_set_accessory_and_activate(bring_to_front=True)

        if hasattr(renpy.config, 'interact_callbacks') and _on_interact not in renpy.config.interact_callbacks:
            renpy.config.interact_callbacks.append(_on_interact)
    except Exception as e:
        try:
            sys.stderr.write('[FileBox] Runtime hook warning: %s\n' % (e,))
        except Exception:
            pass


def _install_font_and_runtime_hooks():
    global _hooks_installed
    global _orig_loader_load, _orig_loader_loadable, _orig_loader_load_core
    if _hooks_installed:
        return
    _hooks_installed = True

    try:
        import renpy
        import renpy.loader

        # On iOS/iPadOS, PC Ren'Py games almost never customize Ren'Py's boilerplate `variant "small"` / `"phone"`
        # styles (`gui/phone/overlay/main_menu.png` left shadow + 510px offset), causing broken left overlays and clipped menus!
        # Strip 'small' and 'phone' while keeping 'large', 'touch', 'ios', 'mobile' so desktop UI + touch input both work 100%!
        if getattr(renpy, 'ios', False):
            vlist = getattr(renpy.config, 'variants', None)
            if isinstance(vlist, list):
                for bad_v in ('small', 'phone'):
                    while bad_v in vlist:
                        vlist.remove(bad_v)
                if 'large' not in vlist and 'medium' not in vlist:
                    vlist.insert(0, 'large')
            # Clear any previously cached screen bytecode compiled under 'small' variant once
            marker = os.path.join(SAVE_ROOT, '.filebox_desktop_variant_v1')
            if not os.path.exists(marker):
                stale_rpyb = os.path.join(GAME_ROOT, 'cache', 'screens.rpyb')
                if os.path.isfile(stale_rpyb):
                    try:
                        os.remove(stale_rpyb)
                    except Exception:
                        pass
                if os.path.isdir(SAVE_ROOT):
                    for fn in os.listdir(SAVE_ROOT):
                        if fn.startswith(SNAPSHOT_SLOT):
                            try:
                                os.remove(os.path.join(SAVE_ROOT, fn))
                            except Exception:
                                pass
                    os.environ.pop('RENPY_AUTO_LOAD', None)
                    os.environ.pop('RENPY_SKIP_SPLASHSCREEN', None)
                try:
                    with open(marker, 'w') as mf:
                        mf.write('1')
                except Exception:
                    pass

        if _orig_loader_load is None:
            _orig_loader_load = renpy.loader.load
        if _orig_loader_loadable is None:
            _orig_loader_loadable = renpy.loader.loadable
        orig_load = _orig_loader_load
        orig_loadable = _orig_loader_loadable
        fallback_path = _find_fallback_font()
        cjk_game = _game_uses_cjk()
        font_upgrade_cache = {}
        is_remote = bool(REMOTE_SERVER_URL and REMOTE_GAME_ID)

        def _open_loader_file(path):
            open_fn = getattr(renpy.loader, 'open_file', None)
            if callable(open_fn):
                try:
                    return open_fn(path, 'rb')
                except Exception:
                    pass
            return open(path, 'rb')

        # Fix Ren'Py 8.6+ renamed_files hijacking game-bundled DejaVuSans.ttf / DejaVuSans-Bold.ttf -> common/DejaVuSans.woff2!
        if _orig_loader_load_core is None:
            _orig_loader_load_core = getattr(renpy.loader, 'load_core', None)
        orig_load_core = _orig_loader_load_core
        if orig_load_core is not None and hasattr(renpy.config, 'renamed_files'):
            def game_first_load_core(name):
                low = name.lower() if isinstance(name, (bytes, text_type)) else ''
                rf = getattr(renpy.config, 'renamed_files', None)
                if isinstance(rf, dict) and low in rf:
                    saved_target = rf.pop(low)
                    try:
                        rv = orig_load_core(name)
                        if rv is not None:
                            return rv
                    finally:
                        rf[low] = saved_target
                return orig_load_core(name)
            renpy.loader.load_core = game_first_load_core

        if is_remote:
            def _to_uni(val):
                if isinstance(val, bytes):
                    return val.decode('utf-8', 'replace')
                return val

            scb = getattr(renpy.loader, 'scandirfiles_callbacks', None)
            if isinstance(scb, list):
                def scandirfiles_from_filebox_remote(add, seen):
                    gf = getattr(renpy.loader, 'game_files', None)
                    if not isinstance(gf, list):
                        return
                    for exact_rel in _remote_loose_files.values():
                        add(None, _to_uni(exact_rel), gf, seen)
                    for exact_vname in _remote_rpa_exact_names.values():
                        add(None, _to_uni(exact_vname), gf, seen)

                if scandirfiles_from_filebox_remote not in scb:
                    scb.append(scandirfiles_from_filebox_remote)

            focb = getattr(renpy.loader, 'file_open_callbacks', None)
            if isinstance(focb, list):
                def load_from_filebox_remote(name):
                    # Let local GAME_ROOT files take priority if already eagerly synced
                    local_cand = os.path.join(GAME_ROOT, name.replace('/', os.sep))
                    if os.path.isfile(local_cand):
                        return None
                    k = _norm_vfs_key(name)
                    if (k in _remote_loose_files) or (k in _remote_rpa_entries):
                        cached = _fetch_remote_asset_to_cache(name)
                        if cached and os.path.isfile(cached):
                            return _open_loader_file(cached)
                    return None

                if load_from_filebox_remote not in focb:
                    ins_idx = 1 if len(focb) >= 1 else 0
                    focb.insert(ins_idx, load_from_filebox_remote)

            def remote_aware_loadable(name, *args, **kwargs):
                if orig_loadable(name, *args, **kwargs):
                    return True
                k = _norm_vfs_key(name)
                if (k in _remote_loose_files) or (k in _remote_rpa_entries):
                    return True
                directory = args[0] if args else kwargs.get('directory')
                if directory:
                    dk = _norm_vfs_key(directory + '/' + name)
                    if (dk in _remote_loose_files) or (dk in _remote_rpa_entries):
                        return True
                return False

            renpy.loader.loadable = remote_aware_loadable

        def safe_load(name, *args, **kwargs):
            lower_name = name.lower() if isinstance(name, (bytes, text_type)) else ''
            try:
                rv = orig_load(name, *args, **kwargs)
            except Exception:
                if is_remote:
                    cached = _fetch_remote_asset_to_cache(name)
                    directory = args[0] if args else kwargs.get('directory')
                    if not cached and directory:
                        cached = _fetch_remote_asset_to_cache(directory + '/' + name)
                    if cached and os.path.isfile(cached):
                        return _open_loader_file(cached)
                if fallback_path and lower_name.endswith(('.ttf', '.ttc', '.otf', '.woff2')):
                    return _open_loader_file(fallback_path)
                raise

            # If this is a CJK game and the loaded font is a Latin-only text font (lacks CJK glyphs), upgrade cleanly to fallback CJK font!
            if cjk_game and fallback_path and lower_name.endswith(('.ttf', '.otf', '.woff2')) and not _is_icon_or_emoji_font_name(lower_name):
                need_upgrade = font_upgrade_cache.get(lower_name)
                if need_upgrade is None:
                    base_fn = os.path.basename(lower_name)
                    if base_fn in ('dejavusans.woff2', 'dejavusans-bold.woff2', '_opendyslexic3-regular.woff2'):
                        need_upgrade = True
                    elif lower_name.endswith(('.ttf', '.otf', '.woff2')):
                        try:
                            pos = rv.tell()
                            raw = rv.read()
                            rv.seek(pos)
                            if raw[:4] == b'wOF2':
                                need_upgrade = ('_wenquanyi' not in base_fn)
                            else:
                                has_latin = _ttf_cmap_has_codepoint(raw, 0x0041) and _ttf_cmap_has_codepoint(raw, 0x0061)
                                has_cjk = _ttf_cmap_has_codepoint(raw, 0x4E00) or _ttf_cmap_has_codepoint(raw, 0x5F00)
                                need_upgrade = bool(has_latin and not has_cjk)
                        except Exception:
                            need_upgrade = False
                    else:
                        need_upgrade = False
                    font_upgrade_cache[lower_name] = need_upgrade

                if need_upgrade:
                    try:
                        rv.close()
                    except Exception:
                        pass
                    return _open_loader_file(fallback_path)

            return rv

        renpy.loader.load = safe_load
    except Exception as e:
        try:
            sys.stderr.write('[FileBox] Loader hook warning: %s\n' % (e,))
        except Exception:
            pass

    _install_late_engine_hooks()

    global _control_server_started, _watchdog_started
    if CTRL_INFO_FILE and not _control_server_started:
        _control_server_started = True
        t = threading.Thread(target=_control_server_loop)
        t.daemon = True
        t.start()

    if PARENT_PID > 0 and not _watchdog_started:
        _watchdog_started = True
        wt = threading.Thread(target=_parent_watchdog_loop)
        wt.daemon = True
        wt.start()


def _parent_watchdog_loop():
    if sys.platform == 'win32' and PARENT_PID > 0:
        try:
            import ctypes
            k32 = ctypes.windll.kernel32
            SYNCHRONIZE = 0x00100000
            h_proc = k32.OpenProcess(SYNCHRONIZE, False, PARENT_PID)
            if not h_proc:
                _request_quit()
                time.sleep(2.0)
                os._exit(0)
            while True:
                res = k32.WaitForSingleObject(h_proc, 1500)
                if res != 0x00000102:  # Not WAIT_TIMEOUT -> parent exited or invalid
                    k32.CloseHandle(h_proc)
                    _request_quit()
                    time.sleep(2.0)
                    os._exit(0)
        except Exception:
            return
        return

    while True:
        time.sleep(1.5)
        try:
            cur_ppid = os.getppid()
            if cur_ppid == 1 or (PARENT_PID > 0 and cur_ppid != PARENT_PID):
                _request_quit()
                time.sleep(2.0)
                os._exit(0)
        except Exception:
            pass


def _invoke_on_main_thread(fn):
    try:
        import renpy
        iface = getattr(renpy.display, 'interface', None)
        if iface is not None and hasattr(iface, 'invoke_queue'):
            iface.invoke_queue.append((fn, (), {}))
            if hasattr(iface, 'post_time_event'):
                iface.post_time_event()
            return True
    except Exception:
        pass
    return False


def _post_key(key_attr):
    try:
        pg = _get_pygame()
        key_code = getattr(pg, key_attr, None)
        if key_code is None:
            return False
        down = pg.event.Event(pg.KEYDOWN, key=key_code, mod=0, unicode=u'', repeat=False, scancode=0, window=None)
        up = pg.event.Event(pg.KEYUP, key=key_code, mod=0, unicode=u'', repeat=False, scancode=0, window=None)
        pg.event.post(down)
        pg.event.post(up)
        return True
    except Exception:
        return False


def _queue_renpy_event(event_name, fallback_key_attr=None):
    try:
        import renpy
        beh = getattr(renpy.display, 'behavior', None)
        iface = getattr(renpy.display, 'interface', None)
        if beh is not None and iface is not None and hasattr(beh, 'queue_event'):
            beh.queue_event(event_name, up=False)
            beh.queue_event(event_name, up=True)
            return True
    except Exception:
        pass
    if fallback_key_attr:
        return _post_key(fallback_key_attr)
    return False


def _trigger_menu_action():
    def _on_main():
        import renpy
        ctrl_excs = getattr(renpy.game, 'CONTROL_EXCEPTIONS', ())
        try:
            ctx = renpy.game.context()
            if getattr(ctx, '_menu', False) and getattr(renpy.store, 'main_menu', False) and renpy.exports.get_screen('main_menu') is not None:
                show_menu = getattr(renpy.store, 'ShowMenu', None)
                if show_menu is not None:
                    for target in ('preferences', 'load'):
                        if renpy.exports.has_screen(target):
                            renpy.exports.run(show_menu(target))
                            return
        except ctrl_excs:
            raise
        except Exception:
            pass
        _queue_renpy_event('game_menu', 'K_ESCAPE')

    if not _invoke_on_main_thread(_on_main):
        _queue_renpy_event('game_menu', 'K_ESCAPE')


def _toggle_mute(force_val=None):
    global _local_muted
    if force_val is not None:
        _local_muted = bool(force_val)
    else:
        _local_muted = not _local_muted
    target_val = _local_muted

    def _apply_mute_on_main():
        try:
            import renpy
            prefs = getattr(renpy.game, 'preferences', None)
            if prefs is None:
                return
            if hasattr(prefs, 'mute') and isinstance(prefs.mute, dict):
                for k in list(prefs.mute.keys()):
                    prefs.mute[k] = target_val
                for k in ('main', 'music', 'sfx', 'voice'):
                    prefs.mute[k] = target_val
            try:
                import renpy.audio.audio as raudio
                raudio.periodic()
            except Exception:
                pass
            try:
                renpy.exports.restart_interaction()
            except Exception:
                pass
        except Exception:
            pass

    if not _invoke_on_main_thread(_apply_mute_on_main):
        _apply_mute_on_main()
    return target_val


def _prepare_runtime_directories_and_env():
    for folder in (SAVE_ROOT, LOG_ROOT, SCREENSHOT_ROOT):
        if not os.path.isdir(folder):
            try:
                os.makedirs(folder)
            except OSError:
                pass

    _bootstrap_remote_vfs_and_snapshots()

    os.environ['RENPY_LOG_BASE'] = env_str(LOG_ROOT)
    os.environ['RENPY_MULTIPERSISTENT'] = env_str(os.path.join(SAVE_ROOT, 'multipersistent'))
    os.environ['RENPY_SCREENSHOT_PATTERN'] = env_str(SCREENSHOT_ROOT.replace('%', '%%') + '/screenshot%04d.png')
    os.environ.pop('RENEW_LAUNCH_SPEC', None)
    os.environ.pop('RENEW_NATIVE_PATCHES', None)

    has_snap = False
    if os.path.isdir(SAVE_ROOT):
        for fn in os.listdir(SAVE_ROOT):
            if fn.startswith(SNAPSHOT_SLOT) and fn.endswith('.save'):
                has_snap = True
                break
    if RESUME_SNAPSHOT and has_snap:
        os.environ['RENPY_AUTO_LOAD'] = env_str(SNAPSHOT_SLOT)
        os.environ['RENPY_SKIP_SPLASHSCREEN'] = env_str('1')
    else:
        os.environ.pop('RENPY_AUTO_LOAD', None)
        os.environ.pop('RENPY_SKIP_SPLASHSCREEN', None)

    try:
        os.chdir(GAME_BASE)
    except Exception:
        pass
    if ENGINE_ROOT and ENGINE_ROOT not in sys.path:
        sys.path.insert(0, ENGINE_ROOT)
    if GAME_BASE and GAME_BASE not in sys.path:
        sys.path.insert(0, GAME_BASE)
    sys.argv[0] = env_str(os.path.join(GAME_BASE, 'FileBoxGame.py'))


def _reload_from_launch_spec_file(only_control_tokens=False):
    global GAME_BASE, GAME_ROOT, SAVE_ROOT, LOG_ROOT, SCREENSHOT_ROOT
    global CTRL_TOKEN, INITIAL_MUTED, RESUME_SNAPSHOT
    global REMOTE_SERVER_URL, REMOTE_GAME_ID, REMOTE_CACHE_DIR, REMOTE_CACHE_LIMIT_BYTES
    global _hooks_installed, _runtime_hooks_installed, _window_activated_once, _snapshot_saved

    if not LAUNCH_SPEC_FILE or not os.path.isfile(LAUNCH_SPEC_FILE):
        return True

    try:
        with open(LAUNCH_SPEC_FILE, 'rb') as f:
            spec = json.loads(f.read().decode('utf-8'))
    except Exception:
        return True

    new_token = spec.get('ctrlToken')
    if new_token is not None:
        CTRL_TOKEN = str(new_token)
    INITIAL_MUTED = bool(spec.get('initialMute', False))

    if only_control_tokens:
        return True

    old_base = GAME_BASE
    GAME_BASE = spec.get('gameBase') or GAME_BASE
    GAME_ROOT = spec.get('gameDir') or os.path.join(GAME_BASE, 'game')
    SAVE_ROOT = spec.get('saveDir') or os.path.join(GAME_BASE, 'saves')
    LOG_ROOT = os.path.join(SAVE_ROOT, 'logs')
    SCREENSHOT_ROOT = os.path.join(SAVE_ROOT, 'screenshots')
    RESUME_SNAPSHOT = bool(spec.get('resumeSnapshot', True))

    REMOTE_SERVER_URL = (spec.get('remoteURL') or '').rstrip('/')
    REMOTE_GAME_ID = spec.get('remoteGameID') or ''
    REMOTE_CACHE_DIR = spec.get('remoteCacheDir') or os.path.join(SAVE_ROOT, '_stream_cache')
    REMOTE_CACHE_LIMIT_BYTES = int(spec.get('remoteCacheMB') or 512) * 1024 * 1024

    _hooks_installed = False
    _runtime_hooks_installed = False
    _window_activated_once = False
    _snapshot_saved = False
    _remote_loose_files.clear()
    _remote_rpa_entries.clear()
    _remote_rpa_exact_names.clear()

    _prepare_runtime_directories_and_env()
    return (GAME_BASE == old_base)


def _enter_ios_shelf_suspend():
    global _snapshot_saved, _ios_hard_quit_requested
    import renpy
    ctrl_excs = getattr(renpy.game, 'CONTROL_EXCEPTIONS', ())

    # 1. Save live snapshot + updated cover screenshot before hiding game window
    _snapshot_saved = False
    _save_instant_snapshot(update_cover=True)
    _snapshot_saved = False

    # 2. Pause all playback channels and trim cached surfaces/textures before suspending on shelf
    try:
        import renpy.audio.audio as raudio
        if hasattr(raudio, 'pause_all'):
            raudio.pause_all()
    except Exception:
        pass

    _flush_ios_memory_pressure(aggressive=False)

    # 3. Switch iOS UIWindow back to Bookshelf and spin native NSRunLoop at 0% GPU/CPU
    action = 1
    try:
        import ctypes
        host_lib = ctypes.CDLL(None)
        switch_fn = getattr(host_lib, 'FBSwitchIOSWindowToBookshelf', None)
        wait_fn = getattr(host_lib, 'FBWaitIOSSuspendedLoop', None)
        if switch_fn is not None and wait_fn is not None:
            switch_fn.argtypes = []
            switch_fn.restype = None
            wait_fn.argtypes = []
            wait_fn.restype = ctypes.c_int
            switch_fn()
            action = int(wait_fn())
    except Exception as e:
        try:
            sys.stderr.write('[FileBox iOS] Suspend bridge warning: %s\n' % (e,))
        except Exception:
            pass

    # 4. Handle wake action: 1 = instant resume, 2 = restart/hot-switch game, 3 = clean quit
    if action == 3:
        _ios_hard_quit_requested = True
        _snapshot_saved = True
        raise renpy.game.QuitException(relaunch=False, status=0)

    try:
        import renpy.audio.audio as raudio
        if hasattr(raudio, 'unpause_all'):
            raudio.unpause_all()
    except Exception:
        pass

    if action == 2:
        same_game = _reload_from_launch_spec_file(only_control_tokens=False)
        if INITIAL_MUTED:
            _toggle_mute(True)
        try:
            renpy.exports.utter_restart(keep_renderer=bool(same_game))
        except TypeError:
            renpy.exports.utter_restart()
        return

    # action == 1: Instant 0s resume in exact same frame & dialogue!
    _reload_from_launch_spec_file(only_control_tokens=True)
    try:
        iface = getattr(renpy.display, 'interface', None)
        if iface is not None:
            iface.force_redraw = True
        renpy.exports.restart_interaction()
    except ctrl_excs:
        raise
    except Exception:
        pass


def _request_quit():
    try:
        pg = _get_pygame()
        ev = pg.event.Event(pg.QUIT)
        pg.event.post(ev)
    except Exception:
        os._exit(0)


def _control_server_loop():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]
    try:
        with open(CTRL_INFO_FILE, 'w') as f:
            f.write('%d\n' % port)
    except Exception:
        return

    if INITIAL_MUTED:
        def _apply_initial_mute():
            for _ in range(30):
                time.sleep(0.2)
                try:
                    import renpy
                    if getattr(renpy.game, 'preferences', None) is not None and getattr(renpy.display, 'interface', None) is not None:
                        _toggle_mute(True)
                        break
                except Exception:
                    pass
        mt = threading.Thread(target=_apply_initial_mute)
        mt.daemon = True
        mt.start()

    while True:
        try:
            data, addr = sock.recvfrom(1024)
            msg = data.decode('utf-8', 'replace').strip()
            parts = msg.split(':', 1)
            if len(parts) != 2:
                continue
            token, cmd = parts[0], parts[1]
            if CTRL_TOKEN and token != CTRL_TOKEN:
                continue
            reply = 'OK'
            if cmd == 'MENU':
                _trigger_menu_action()
            elif cmd == 'HIDE':
                _queue_renpy_event('hide_windows', 'K_h')
            elif cmd == 'SKIP':
                _queue_renpy_event('toggle_skip', 'K_TAB')
            elif cmd == 'ROLLBACK':
                _queue_renpy_event('rollback', 'K_PAGEUP')
            elif cmd == 'SCREENSHOT':
                _queue_renpy_event('screenshot', 'K_s')
            elif cmd == 'MUTE_TOGGLE':
                state = _toggle_mute()
                reply = 'MUTED:1' if state else 'MUTED:0'
            elif cmd == 'MUTE_ON':
                state = _toggle_mute(True)
                reply = 'MUTED:1'
            elif cmd == 'MUTE_OFF':
                state = _toggle_mute(False)
                reply = 'MUTED:0'
            elif cmd == 'BOSS_HIDE':
                _win_set_boss_stealth(True)
                reply = 'HIDDEN:1'
            elif cmd == 'BOSS_SHOW':
                _win_set_boss_stealth(False)
                reply = 'HIDDEN:0'
            elif cmd == 'ACTIVATE':
                if not _invoke_on_main_thread(lambda: _mac_set_accessory_and_activate(bring_to_front=True)):
                    _mac_set_accessory_and_activate(bring_to_front=True)
            elif cmd == 'SUSPEND' and IS_IOS_EMBEDDED:
                _invoke_on_main_thread(_enter_ios_shelf_suspend)
            elif cmd in ('QUIT', 'SNAPSHOT_QUIT', 'SUSPEND'):
                _request_quit()
            elif cmd == 'PING':
                reply = 'PONG'
            sock.sendto(reply.encode('utf-8'), addr)
        except Exception:
            pass


def path_to_gamedir(basedir, name):
    return GAME_ROOT


def path_to_common(renpy_base):
    _install_font_and_runtime_hooks()
    common = os.path.join(ENGINE_ROOT, 'renpy', 'common')
    try:
        import renpy
        if hasattr(renpy, 'config'):
            renpy.config.basedir = GAME_BASE
            renpy.config.gamedir = GAME_ROOT
            renpy.config.searchpath = predefined_searchpath(common)
            renpy.config.logdir = LOG_ROOT
    except Exception:
        pass
    return common


def path_to_renpy_base():
    return ENGINE_ROOT


def path_to_logdir(basedir):
    return LOG_ROOT


def path_to_saves(gamedir, save_directory=None):
    if save_directory == 'backups':
        bdir = os.path.join(SAVE_ROOT, 'backups')
        if not os.path.isdir(bdir):
            try:
                os.makedirs(bdir)
            except OSError:
                pass
        return bdir
    return SAVE_ROOT


def predefined_searchpath(commondir):
    paths = [GAME_ROOT, commondir]
    sdk_fonts_dir = os.path.join(GAME_BASE, 'sdk-fonts')
    if os.path.isdir(sdk_fonts_dir):
        paths.append(sdk_fonts_dir)
    return paths


def main():
    _prepare_runtime_directories_and_env()

    import renpy.bootstrap
    entry = sys.modules[__name__]
    renpy.__main__ = entry
    host_main = sys.modules.get('__main__')
    if host_main is not None and host_main is not entry:
        for attr in ('path_to_common', 'path_to_saves', 'path_to_gamedir',
                     'path_to_logdir', 'path_to_renpy_base', 'predefined_searchpath'):
            setattr(host_main, attr, getattr(entry, attr))

    renpy.bootstrap.bootstrap(ENGINE_ROOT)


if __name__ == '__main__':
    main()
