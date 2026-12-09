# -*- coding: utf-8 -*-
"""
FileBox Cross-Platform Visual-Lossless Space Slimmer
(Runs on bundled Ren'Py 8 Python 3.12 + native libwebp + pygame_sdl2 on Windows & macOS)
- Transcodes large .png / .bmp images (>= 32 KB) to high-quality WebP (Q=85) while keeping original filenames/paths
  so Ren'Py scripts require zero modifications (SDL_image / Ren'Py detects WebP by magic header 'RIFF....WEBP').
- Supports BOTH loose images inside `game/` AND images packed inside `RPA-3.0` / `RPA-2.0` `.rpa` archives!
"""

import os
import io
import sys
import json
import zlib
import pickle
import ctypes
import ctypes.util
import tempfile
import subprocess
import threading
from concurrent.futures import ThreadPoolExecutor, as_completed

os.environ.setdefault('SDL_VIDEODRIVER', 'dummy')
os.environ.setdefault('SDL_AUDIODRIVER', 'dummy')

_eng_root = os.environ.get('FILEBOX_ENGINE_ROOT', '')
if _eng_root and _eng_root not in sys.path:
    sys.path.insert(0, _eng_root)

_cwebp_bin = None
_lib = None
_WebPEncodeRGBA = None
_WebPFree = None


def _locate_cwebp_binary():
    env_bin = os.environ.get('FILEBOX_CWEBP_BIN', '')
    if env_bin and os.path.isfile(env_bin):
        return env_bin
    script_dir = os.path.dirname(os.path.abspath(__file__))
    for cand in (
        os.path.join(script_dir, 'bin', 'cwebp.exe'),
        os.path.join(script_dir, 'bin', 'cwebp'),
        os.path.join(os.path.dirname(script_dir), 'resources', 'bin', 'cwebp.exe'),
    ):
        if os.path.isfile(cand):
            return cand
    return None


def _init_webp_backend():
    global _cwebp_bin, _lib, _WebPEncodeRGBA, _WebPFree
    if sys.platform == 'win32':
        _cwebp_bin = _locate_cwebp_binary()
        if _cwebp_bin:
            return

    # Try in-process shared library (macOS / Linux / custom libwebp.dll)
    candidate_libs = []
    if sys.platform == 'win32':
        custom_dll = os.environ.get('FILEBOX_WEBP_DLL', '')
        if custom_dll and os.path.isfile(custom_dll):
            candidate_libs.append(custom_dll)
    else:
        candidate_libs.append(None)
        found = ctypes.util.find_library('webp')
        if found:
            candidate_libs.append(found)

    for cand in candidate_libs:
        try:
            lib = ctypes.CDLL(cand)
            if hasattr(lib, 'WebPEncodeRGBA') and hasattr(lib, 'WebPFree'):
                _lib = lib
                _WebPEncodeRGBA = _lib.WebPEncodeRGBA
                _WebPEncodeRGBA.argtypes = [
                    ctypes.c_char_p,
                    ctypes.c_int,
                    ctypes.c_int,
                    ctypes.c_int,
                    ctypes.c_float,
                    ctypes.POINTER(ctypes.c_void_p)
                ]
                _WebPEncodeRGBA.restype = ctypes.c_size_t
                _WebPFree = _lib.WebPFree
                _WebPFree.argtypes = [ctypes.c_void_p]
                _WebPFree.restype = None
                return
        except Exception:
            continue

    _cwebp_bin = _locate_cwebp_binary()
    if not _cwebp_bin and _WebPEncodeRGBA is None:
        raise RuntimeError('Unable to locate cwebp binary or libwebp shared library')


_init_webp_backend()

pygame = None
if _WebPEncodeRGBA is not None:
    try:
        import renpy
        renpy.import_all()
        import renpy.pygame as pygame
    except Exception:
        import pygame_sdl2
        pygame_sdl2.import_as_pygame()
        import pygame
    try:
        pygame.display.init()
    except Exception:
        pass

MIN_BYTES_TO_SLIM = 32 * 1024
IMAGE_EXTS = ('.png', '.bmp')


def is_already_webp(data):
    return len(data) >= 12 and data[:4] == b'RIFF' and data[8:12] == b'WEBP'


def encode_image_bytes_to_webp(raw_bytes, hint_name='img.png', quality=85.0):
    if len(raw_bytes) < MIN_BYTES_TO_SLIM or is_already_webp(raw_bytes):
        return None
    if _cwebp_bin:
        ext = os.path.splitext(hint_name)[1].lower() or '.png'
        fd_in, tmp_in = tempfile.mkstemp(prefix='fb_in_', suffix=ext)
        fd_out, tmp_out = tempfile.mkstemp(prefix='fb_out_', suffix='.webp')
        os.close(fd_out)
        try:
            with os.fdopen(fd_in, 'wb') as f:
                f.write(raw_bytes)
            creationflags = 0x08000000 if sys.platform == 'win32' else 0
            res = subprocess.run(
                [_cwebp_bin, '-quiet', '-q', str(int(quality)), tmp_in, '-o', tmp_out],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                creationflags=creationflags
            )
            if res.returncode == 0 and os.path.isfile(tmp_out):
                with open(tmp_out, 'rb') as wf:
                    webp_bytes = wf.read()
                if len(webp_bytes) >= 12 and len(webp_bytes) < int(len(raw_bytes) * 0.88):
                    return webp_bytes
            return None
        except Exception:
            return None
        finally:
            for p in (tmp_in, tmp_out):
                try:
                    if os.path.exists(p):
                        os.remove(p)
                except OSError:
                    pass
    try:
        bio = io.BytesIO(raw_bytes)
        surf = pygame.image.load(bio, hint_name)
        w, h = surf.get_size()
        if w <= 0 or h <= 0 or w > 16383 or h > 16383:
            return None
        rgba_surf = pygame.Surface((w, h), pygame.SRCALPHA, 32, (0xff, 0xff00, 0xff0000, 0xff000000))
        rgba_surf.blit(surf, (0, 0))
        rgba_bytes = bytes(memoryview(rgba_surf))
        out_ptr = ctypes.c_void_p()
        size = _WebPEncodeRGBA(rgba_bytes, w, h, rgba_surf.get_pitch(), float(quality), ctypes.byref(out_ptr))
        if size == 0 or not out_ptr.value:
            return None
        try:
            webp_bytes = ctypes.string_at(out_ptr.value, size)
        finally:
            _WebPFree(out_ptr)
        # Only keep if it saves at least 12%
        if len(webp_bytes) < int(len(raw_bytes) * 0.88):
            return webp_bytes
        return None
    except Exception:
        return None


def emit_progress(pct, msg):
    out = 'PROGRESS:%d:%s\n' % (int(pct), msg)
    if hasattr(sys.stdout, 'buffer'):
        sys.stdout.buffer.write(out.encode('utf-8', 'replace'))
        sys.stdout.buffer.flush()
    else:
        sys.stdout.write(out)
        sys.stdout.flush()


def slim_loose_file(fpath, quality):
    try:
        orig_size = os.path.getsize(fpath)
        if orig_size < MIN_BYTES_TO_SLIM:
            return (0, 0, False)
        with open(fpath, 'rb') as f:
            head = f.read(16)
            if is_already_webp(head):
                return (orig_size, orig_size, False)
            raw = head + f.read()
        webp = encode_image_bytes_to_webp(raw, os.path.basename(fpath), quality)
        if webp is not None:
            tmp_path = fpath + '.fbwebp_tmp'
            with open(tmp_path, 'wb') as out:
                out.write(webp)
            os.replace(tmp_path, fpath)
            return (orig_size, len(webp), True)
        return (orig_size, orig_size, False)
    except Exception:
        return (0, 0, False)


def parse_rpa_index(rpa_path):
    with open(rpa_path, 'rb') as f:
        header = f.readline()
        if header.startswith(b'RPA-3.0 '):
            parts = header.strip().split()
            offset = int(parts[1], 16)
            key = int(parts[2], 16)
        elif header.startswith(b'RPA-2.0 '):
            parts = header.strip().split()
            offset = int(parts[1], 16)
            key = 0
        else:
            return None, None
        f.seek(offset)
        comp_index = f.read()
    raw_idx = zlib.decompress(comp_index)
    idx = pickle.loads(raw_idx, encoding='latin1')
    decoded = {}
    for name, entries in idx.items():
        norm_entries = []
        for item in entries:
            if len(item) == 2:
                off, dlen = item
                prefix = b''
            else:
                off, dlen, prefix = item
                if isinstance(prefix, str):
                    prefix = prefix.encode('latin1')
            norm_entries.append((off ^ key, dlen ^ key, prefix))
        decoded[name] = norm_entries
    return decoded, key


def slim_rpa_archive(rpa_path, quality, progress_base, progress_span):
    decoded_idx, orig_key = parse_rpa_index(rpa_path)
    if decoded_idx is None:
        return (0, 0, 0)

    orig_rpa_size = os.path.getsize(rpa_path)
    names = sorted(decoded_idx.keys())
    total_items = max(1, len(names))
    new_key = orig_key if orig_key else 0x42424242

    tmp_rpa = rpa_path + '.fbslim_tmp'
    converted_count = 0
    new_index = {}

    try:
        with open(rpa_path, 'rb') as src_f, open(tmp_rpa, 'wb') as dst_f:
            # Reserve 34-byte RPA-3.0 header placeholder
            placeholder = b'RPA-3.0 %016x %08x\n' % (0, new_key)
            dst_f.write(placeholder)

            for i, name in enumerate(names):
                parts = decoded_idx[name]
                chunks = []
                for (off, dlen, prefix) in parts:
                    src_f.seek(off)
                    rem = dlen - len(prefix)
                    chunks.append(prefix + (src_f.read(rem) if rem > 0 else b''))
                raw_data = b''.join(chunks)

                lower_name = name.lower() if isinstance(name, str) else name.decode('utf-8', 'replace').lower()
                base_hint = os.path.basename(name if isinstance(name, str) else name.decode('utf-8', 'replace'))
                if lower_name.endswith(IMAGE_EXTS) and len(raw_data) >= MIN_BYTES_TO_SLIM:
                    webp = encode_image_bytes_to_webp(raw_data, base_hint, quality)
                    if webp is not None:
                        raw_data = webp
                        converted_count += 1

                cur_offset = dst_f.tell()
                dst_f.write(raw_data)
                new_index[name] = [(cur_offset ^ new_key, len(raw_data) ^ new_key, b'')]

                if i % 25 == 0 or i == total_items - 1:
                    pct = progress_base + progress_span * (float(i + 1) / float(total_items))
                    emit_progress(pct, '正在瘦身归档 %s (%d/%d)…' % (os.path.basename(rpa_path), i + 1, total_items))

            index_offset = dst_f.tell()
            # Use protocol 2 so both Ren'Py 7 (Py2) and Ren'Py 8 (Py3) can read the repacked RPA!
            comp_idx = zlib.compress(pickle.dumps(new_index, protocol=2), 6)
            dst_f.write(comp_idx)

            dst_f.seek(0)
            dst_f.write(b'RPA-3.0 %016x %08x\n' % (index_offset, new_key))

        new_rpa_size = os.path.getsize(tmp_rpa)
        if converted_count > 0 and new_rpa_size < orig_rpa_size:
            os.replace(tmp_rpa, rpa_path)
            return (orig_rpa_size, new_rpa_size, converted_count)
        else:
            os.remove(tmp_rpa)
            return (orig_rpa_size, orig_rpa_size, 0)
    except Exception:
        if os.path.exists(tmp_rpa):
            try:
                os.remove(tmp_rpa)
            except OSError:
                pass
        return (orig_rpa_size, orig_rpa_size, 0)


def main():
    if len(sys.argv) < 2:
        print('Usage: filebox_slimmer.py <game_dir> [quality]')
        sys.exit(1)

    game_dir = sys.argv[1]
    quality = float(sys.argv[2]) if len(sys.argv) >= 3 else 85.0

    loose_images = []
    rpa_files = []

    for root, _, files in os.walk(game_dir):
        for fn in files:
            lower = fn.lower()
            full = os.path.join(root, fn)
            if lower.endswith(IMAGE_EXTS):
                loose_images.append(full)
            elif lower.endswith('.rpa'):
                rpa_files.append(full)

    total_before = 0
    total_after = 0
    total_converted = 0

    emit_progress(2, '扫描到 %d 张散装图片与 %d 个 RPA 资源包…' % (len(loose_images), len(rpa_files)))

    loose_span = 50.0 if rpa_files else 95.0
    if loose_images:
        workers = min(8, max(2, (os.cpu_count() or 4)))
        done = 0
        total_loose = len(loose_images)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futures = {pool.submit(slim_loose_file, p, quality): p for p in loose_images}
            for fut in as_completed(futures):
                b_sz, a_sz, changed = fut.result()
                total_before += b_sz
                total_after += a_sz
                if changed:
                    total_converted += 1
                done += 1
                if done % 20 == 0 or done == total_loose:
                    pct = 3.0 + loose_span * (float(done) / float(total_loose))
                    saved_mb = max(0.0, float(total_before - total_after) / 1048576.0)
                    emit_progress(pct, '已重编码散装图片 %d/%d（已节省 %.1f MB）' % (done, total_loose, saved_mb))

    if rpa_files:
        base_pct = 3.0 + (loose_span if loose_images else 0.0)
        per_rpa_span = (98.0 - base_pct) / float(len(rpa_files))
        for idx, rpa in enumerate(rpa_files):
            b_sz, a_sz, cnt = slim_rpa_archive(rpa, quality, base_pct + idx * per_rpa_span, per_rpa_span)
            total_before += b_sz
            total_after += a_sz
            total_converted += cnt

    saved_bytes = max(0, total_before - total_after)
    result = {
        'converted': total_converted,
        'savedBytes': saved_bytes
    }
    emit_progress(100, '瘦身完成')
    out_line = 'RESULT:' + json.dumps(result) + '\n'
    if hasattr(sys.stdout, 'buffer'):
        sys.stdout.buffer.write(out_line.encode('utf-8'))
        sys.stdout.buffer.flush()
    else:
        sys.stdout.write(out_line)
        sys.stdout.flush()


if __name__ == '__main__':
    main()
