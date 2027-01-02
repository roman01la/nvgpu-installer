#!/usr/bin/env python3
"""
Zero-dependency Blackwell GSP firmware fetcher and extractor for NVGPU on macOS.

Populates /Library/Application Support/NVGPU/firmware (or --out / NVGPU_FW_DIR) with:
  - gb202_fmc_image.bin, gb202_fmc_hash.bin, gb202_fmc_sig.bin, gb202_fmc_pkey.bin
  - gb202_boot_image.bin, gb202_boot_desc.bin
  - gsp_ga10x.bin, ucodes_ga10x.bin

Decompresses zstd-compressed NVIDIA .run installers via the bundled libzstd.1.dylib
through ctypes so users do not need Homebrew or any third-party CLI tools installed.
"""

from __future__ import annotations

import argparse
import ctypes
import io
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request
import zlib
from pathlib import Path

DEFAULT_NV_VER = "620.85.02"
DEFAULT_FW_DIR = Path("/Library/Application Support/NVGPU/firmware")
BUNDLED_ZSTD_CANDIDATES = (
    Path("/Library/Application Support/NVGPU/lib/libzstd.1.dylib"),
    Path(__file__).resolve().parent.parent / "lib" / "libzstd.1.dylib",
    Path("/opt/homebrew/opt/zstd/lib/libzstd.1.dylib"),
    Path("/usr/local/opt/zstd/lib/libzstd.1.dylib"),
)

REQUIRED_FILES = (
    "gb202_fmc_image.bin",
    "gb202_fmc_hash.bin",
    "gb202_fmc_sig.bin",
    "gb202_fmc_pkey.bin",
    "gb202_boot_image.bin",
    "gb202_boot_desc.bin",
    "gsp_ga10x.bin",
    "ucodes_ga10x.bin",
)

# Core + optional Pro/Media ARM64 NVIDIA libraries extracted into nvidia_overlay.cpio.zst when present in .run
VM_CORE_LIB_STEMS = (
    "libGLX_nvidia",
    "libEGL_nvidia",
    "libEGL",
    "libcuda",
    "libnvidia-eglcore",
    "libnvidia-glcore",
    "libnvidia-glsi",
    "libnvidia-glvkspirv",
    "libnvidia-gpucomp",
    "libnvidia-ml",
    "libnvidia-ptxjitcompiler",
    "libnvidia-rmapi-tegra",
    "libnvidia-rtcore",
    "libnvidia-tls",
)

# Optional Pro / Media libraries (OptiX raytracing, NVENC, NVDEC/CUVID, Optical Flow);
# absent files in stripped .run archives never fail firmware or overlay extraction.
VM_OPTIONAL_LIB_STEMS = (
    "libnvoptix",
    "libnvidia-encode",
    "libnvcuvid",
    "libnvidia-opticalflow",
)

VM_LIBS = VM_CORE_LIB_STEMS + VM_OPTIONAL_LIB_STEMS

# Top-level (non-32-bit) GLVND frontend libraries captured from .run when present
VM_EXTRA_GLVND_LIBS = (
    "libOpenGL.so.0",
    "libGLX.so.0",
    "libGL.so.1.7.0",
)

BINDATA_FILES = (
    (
        "src/nvidia/generated/g_bindata_kgspGetBinArchiveGspRmFmcGfwProdSigned_GB202.c",
        {
            "BINDATA_LABEL_UCODE_IMAGE": "gb202_fmc_image.bin",
            "BINDATA_LABEL_UCODE_HASH": "gb202_fmc_hash.bin",
            "BINDATA_LABEL_UCODE_SIG": "gb202_fmc_sig.bin",
            "BINDATA_LABEL_UCODE_PKEY": "gb202_fmc_pkey.bin",
        },
    ),
    (
        "src/nvidia/generated/g_bindata_kgspGetBinArchiveGspRmBoot_GB202.c",
        {
            "BINDATA_LABEL_UCODE_IMAGE_PROD": "gb202_boot_image.bin",
            "BINDATA_LABEL_UCODE_DESC_PROD": "gb202_boot_desc.bin",
        },
    ),
)


class _ZstdInBuffer(ctypes.Structure):
    _fields_ = [
        ("src", ctypes.c_void_p),
        ("size", ctypes.c_size_t),
        ("pos", ctypes.c_size_t),
    ]


class _ZstdOutBuffer(ctypes.Structure):
    _fields_ = [
        ("dst", ctypes.c_void_p),
        ("size", ctypes.c_size_t),
        ("pos", ctypes.c_size_t),
    ]


class _ZstdStreamReader(io.RawIOBase):
    """Streaming zstd decompressor backed by bundled libzstd.1.dylib via ctypes."""

    def __init__(self, raw_fp, lib_path: Path):
        self._fp = raw_fp
        self._lib = ctypes.CDLL(str(lib_path))
        self._lib.ZSTD_createDStream.restype = ctypes.c_void_p
        self._lib.ZSTD_freeDStream.argtypes = [ctypes.c_void_p]
        self._lib.ZSTD_freeDStream.restype = ctypes.c_size_t
        self._lib.ZSTD_initDStream.argtypes = [ctypes.c_void_p]
        self._lib.ZSTD_initDStream.restype = ctypes.c_size_t
        self._lib.ZSTD_decompressStream.argtypes = [
            ctypes.c_void_p,
            ctypes.POINTER(_ZstdOutBuffer),
            ctypes.POINTER(_ZstdInBuffer),
        ]
        self._lib.ZSTD_decompressStream.restype = ctypes.c_size_t
        self._lib.ZSTD_isError.argtypes = [ctypes.c_size_t]
        self._lib.ZSTD_isError.restype = ctypes.c_uint
        self._lib.ZSTD_getErrorName.argtypes = [ctypes.c_size_t]
        self._lib.ZSTD_getErrorName.restype = ctypes.c_char_p

        self._dstream = self._lib.ZSTD_createDStream()
        if not self._dstream:
            raise RuntimeError("ZSTD_createDStream failed")
        rc = self._lib.ZSTD_initDStream(self._dstream)
        if self._lib.ZSTD_isError(rc):
            raise RuntimeError(self._lib.ZSTD_getErrorName(rc).decode())
        self._in_data = b""
        self._in_buf = _ZstdInBuffer(None, 0, 0)
        self._eof = False

    def readable(self) -> bool:
        return True

    def readinto(self, b) -> int:
        if self._eof:
            return 0
        out_arr = (ctypes.c_char * len(b)).from_buffer(b)
        out_buf = _ZstdOutBuffer(ctypes.addressof(out_arr), len(b), 0)
        while out_buf.pos == 0:
            if self._in_buf.pos >= self._in_buf.size:
                chunk = self._fp.read(256 * 1024)
                if not chunk:
                    self._eof = True
                    return 0
                self._in_data = chunk
                self._in_buf = _ZstdInBuffer(
                    ctypes.cast(ctypes.c_char_p(self._in_data), ctypes.c_void_p),
                    len(self._in_data),
                    0,
                )
            ret = self._lib.ZSTD_decompressStream(
                self._dstream, ctypes.byref(out_buf), ctypes.byref(self._in_buf)
            )
            if self._lib.ZSTD_isError(ret):
                msg = self._lib.ZSTD_getErrorName(ret).decode(errors="replace")
                raise RuntimeError(f"libzstd decompress error: {msg}")
            if ret == 0 and out_buf.pos == 0 and self._in_buf.pos >= self._in_buf.size:
                # Re-init in case of concatenated zstd frames; exit cleanly on real EOF
                self._lib.ZSTD_initDStream(self._dstream)
        return out_buf.pos

    def close(self) -> None:
        if getattr(self, "_dstream", None):
            self._lib.ZSTD_freeDStream(self._dstream)
            self._dstream = None
        super().close()


def find_zstd_lib() -> Path | None:
    for cand in BUNDLED_ZSTD_CANDIDATES:
        if cand.is_file():
            return cand
    return None


def _atomic_write_bytes(dst: Path, data: bytes, mode: int = 0o664) -> None:
    tmp_path = dst.parent / f".{dst.name}.tmp.{os.getpid()}"
    try:
        tmp_path.write_bytes(data)
        try:
            os.chmod(tmp_path, mode)
        except OSError:
            pass
        os.replace(tmp_path, dst)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def _atomic_write_stream(dst: Path, src_stream, mode: int = 0o664) -> int:
    tmp_path = dst.parent / f".{dst.name}.tmp.{os.getpid()}"
    try:
        with tmp_path.open("wb") as out_f:
            shutil.copyfileobj(src_stream, out_f, length=512 * 1024)
        try:
            os.chmod(tmp_path, mode)
        except OSError:
            pass
        os.replace(tmp_path, dst)
        return dst.stat().st_size
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def _parse_final_content_length(hdr_path: Path) -> int:
    try:
        raw = hdr_path.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return 0
    blocks = [b for b in re.split(r"\r?\n\r?\n", raw) if b.strip()]
    http_blocks = [b for b in blocks if b.lstrip().startswith("HTTP/")]
    if not http_blocks:
        return 0
    matches = re.findall(r"(?im)^content-length:\s*(\d+)\s*$", http_blocks[-1])
    if not matches:
        return 0
    try:
        return int(matches[-1])
    except ValueError:
        return 0


def download_file(url: str, dst: Path, label: str) -> None:
    print(f"[nvgpu-fw] Downloading {label}\n           {url}", flush=True)
    tmp_dst = dst.parent / f".{dst.name}.part.{os.getpid()}"
    hdr_path = dst.parent / f".{dst.name}.hdr.{os.getpid()}"
    is_tty = sys.stdout.isatty()
    try:
        # Prefer macOS built-in curl for reliable TLS and redirects, streaming clean % progress
        if shutil.which("curl"):
            proc = subprocess.Popen(
                ["curl", "-fsSL", "--retry", "3", "-D", str(hdr_path), url],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            assert proc.stdout is not None
            total = 0
            downloaded = 0
            last_pct = -1
            last_mb_bucket = -1
            try:
                with tmp_dst.open("wb") as out:
                    while True:
                        chunk = proc.stdout.read(256 * 1024)
                        if not chunk:
                            break
                        out.write(chunk)
                        downloaded += len(chunk)
                        if total <= 0:
                            total = _parse_final_content_length(hdr_path)
                        if total > 0:
                            pct = min(100, (downloaded * 100) // total)
                            if pct > last_pct:
                                if is_tty:
                                    sys.stdout.write(f"\r[nvgpu-fw] Downloading {label}: {pct}%")
                                    sys.stdout.flush()
                                else:
                                    print(f"[nvgpu-fw] Downloading {label}: {pct}%", flush=True)
                                last_pct = pct
                        else:
                            mb_bucket = downloaded // (5 * 1024 * 1024)
                            if mb_bucket > last_mb_bucket and mb_bucket > 0:
                                mb = downloaded // (1024 * 1024)
                                if is_tty:
                                    sys.stdout.write(f"\r[nvgpu-fw] Downloading {label}: {mb} MB")
                                    sys.stdout.flush()
                                else:
                                    print(f"[nvgpu-fw] Downloading {label}: {mb} MB", flush=True)
                                last_mb_bucket = mb_bucket
            finally:
                if is_tty and (last_pct >= 0 or last_mb_bucket > 0):
                    sys.stdout.write("\n")
                    sys.stdout.flush()
                proc.stdout.close()
                stderr_data = proc.stderr.read() if proc.stderr is not None else b""
                if proc.stderr is not None:
                    proc.stderr.close()
                rc = proc.wait()
            if rc == 0 and tmp_dst.is_file() and tmp_dst.stat().st_size > 0:
                if total > 0 and last_pct < 100:
                    print(f"[nvgpu-fw] Downloading {label}: 100%", flush=True)
                os.replace(tmp_dst, dst)
                return
            err_tail = stderr_data.decode("utf-8", errors="replace").strip()
            detail = f": {err_tail}" if err_tail else ""
            raise RuntimeError(f"curl failed (exit {rc}) downloading {url}{detail}")

        req = urllib.request.Request(url, headers={"User-Agent": "nvgpu-macos-setup/1.0"})
        try:
            with urllib.request.urlopen(req, timeout=60) as resp, tmp_dst.open("wb") as out:
                cl_hdr = resp.headers.get("Content-Length") or ""
                total = int(cl_hdr) if cl_hdr.isdigit() else 0
                downloaded = 0
                last_pct = -1
                last_mb_bucket = -1
                try:
                    while True:
                        chunk = resp.read(256 * 1024)
                        if not chunk:
                            break
                        out.write(chunk)
                        downloaded += len(chunk)
                        if total > 0:
                            pct = min(100, (downloaded * 100) // total)
                            if pct > last_pct:
                                if is_tty:
                                    sys.stdout.write(f"\r[nvgpu-fw] Downloading {label}: {pct}%")
                                    sys.stdout.flush()
                                else:
                                    print(f"[nvgpu-fw] Downloading {label}: {pct}%", flush=True)
                                last_pct = pct
                        else:
                            mb_bucket = downloaded // (5 * 1024 * 1024)
                            if mb_bucket > last_mb_bucket and mb_bucket > 0:
                                mb = downloaded // (1024 * 1024)
                                if is_tty:
                                    sys.stdout.write(f"\r[nvgpu-fw] Downloading {label}: {mb} MB")
                                    sys.stdout.flush()
                                else:
                                    print(f"[nvgpu-fw] Downloading {label}: {mb} MB", flush=True)
                                last_mb_bucket = mb_bucket
                finally:
                    if is_tty and (last_pct >= 0 or last_mb_bucket > 0):
                        sys.stdout.write("\n")
                        sys.stdout.flush()
            if total > 0 and last_pct < 100 and tmp_dst.is_file() and tmp_dst.stat().st_size > 0:
                print(f"[nvgpu-fw] Downloading {label}: 100%", flush=True)
            os.replace(tmp_dst, dst)
        except urllib.error.URLError as e:
            raise RuntimeError(f"Failed downloading {url}: {e}") from e
    finally:
        tmp_dst.unlink(missing_ok=True)
        hdr_path.unlink(missing_ok=True)


def extract_c_bindata_arrays(c_text: str) -> dict[str, tuple[int, bytes]]:
    results: dict[str, tuple[int, bytes]] = {}
    for blk in c_text.split("// FUNCTION: ")[1:]:
        m_label = re.search(r'\("([^"]+)"\)', blk)
        m_size = re.search(r"// DATA SIZE \(bytes\):\s*(\d+)", blk)
        m_comp = re.search(r"// COMPRESSION:\s*(YES|NO)", blk)
        m_csize = re.search(r"// COMPRESSED SIZE \(bytes\):\s*(\d+)", blk)
        m_arr = re.search(r"static BINDATA_CONST.*?=\s*\{(.*?)\};", blk, re.S)
        if not (m_label and m_size and m_arr):
            continue
        label = m_label.group(1)
        data_size = int(m_size.group(1))
        compressed = bool(m_comp and m_comp.group(1) == "YES")
        comp_size = int(m_csize.group(1)) if m_csize else data_size
        decl_head = blk[max(0, m_arr.start() - 120) : m_arr.start() + 80]
        vals = re.findall(r"0x([0-9a-fA-F]+)(?:ULL|UL|U)?", m_arr.group(1))
        if "NvU64" in decl_head:
            raw = b"".join(struct.pack("<Q", int(v, 16)) for v in vals)
        elif "NvU32" in decl_head:
            raw = b"".join(struct.pack("<I", int(v, 16)) for v in vals)
        else:
            raw = bytes(int(v, 16) for v in vals)
        raw = zlib.decompress(raw[:comp_size], -15) if compressed else raw[:data_size]
        if len(raw) != data_size:
            raise RuntimeError(f"{label}: expected {data_size} bytes, got {len(raw)}")
        results[label] = (data_size, raw)
    return results


def install_bindata(fw_dir: Path, nv_ver: str, open_gpu_dir: Path | None, tmp: Path) -> None:
    for rel_path, label_map in BINDATA_FILES:
        if open_gpu_dir is not None:
            c_path = open_gpu_dir / rel_path
            if not c_path.is_file():
                raise RuntimeError(f"Missing bindata file in --open-gpu-dir: {c_path}")
        else:
            url = f"https://raw.githubusercontent.com/NVIDIA/open-gpu-kernel-modules/{nv_ver}/{rel_path}"
            c_path = tmp / Path(rel_path).name
            download_file(url, c_path, Path(rel_path).name)

        parsed = extract_c_bindata_arrays(c_path.read_text(encoding="utf-8", errors="ignore"))
        for label, out_name in label_map.items():
            if label not in parsed:
                raise RuntimeError(f"Label {label} not found in {c_path.name}")
            sz, blob = parsed[label]
            _atomic_write_bytes(fw_dir / out_name, blob)
            print(f"[nvgpu-fw]   wrote {out_name:24s} ({sz:,} bytes)")

    desc = (fw_dir / "gb202_boot_desc.bin").read_bytes()
    fields = struct.unpack("<24I", desc[:96])
    print(
        f"[nvgpu-fw]   RM_RISCV_UCODE_DESC ver={fields[0]} appVer=0x{fields[7]:x} "
        f"manifest=0x{fields[8]:x}+0x{fields[9]:x}"
    )


def _has_archive_magic(magic: bytes) -> bool:
    return (
        magic[:4] == b"\x28\xb5\x2f\xfd"
        or magic[:6] == b"\xfd\x37\x7a\x58\x5a\x00"
        or magic[:3] == b"\x1f\x8b\x08"
    )


def find_run_payload_offset(run_path: Path) -> tuple[int, bytes]:
    with run_path.open("rb") as f:
        skip_lines: int | None = None
        for _ in range(500):
            raw_line = f.readline()
            if not raw_line:
                break
            if raw_line.startswith(b"skip="):
                val = raw_line.split(b"=", 1)[1].strip().strip(b'"\'')
                try:
                    skip_lines = int(val)
                except ValueError:
                    skip_lines = None
                break

        if skip_lines is not None and skip_lines >= 1:
            # Makeself / NVIDIA .run uses `tail -n +$skip`, which skips `skip - 1` lines
            f.seek(0)
            for _ in range(skip_lines - 1):
                if not f.readline():
                    break
            offset = f.tell()
            magic = f.read(6)
            if _has_archive_magic(magic):
                return offset, magic

            # Check one additional line (`skip_lines`) in case of 0-indexed skip headers
            f.seek(offset)
            f.readline()
            offset2 = f.tell()
            magic2 = f.read(6)
            if _has_archive_magic(magic2):
                return offset2, magic2

        # Fallback: scan the first 512 KiB for zstd / xz / gzip magic
        f.seek(0)
        head = f.read(512 * 1024)
        for sig in (b"\x28\xb5\x2f\xfd", b"\xfd\x37\x7a\x58\x5a\x00", b"\x1f\x8b\x08"):
            idx = head.find(sig, 1024)
            if idx > 0:
                f.seek(idx)
                return idx, f.read(6)

        f.seek(0)
        return 0, f.read(6)


def _pad4(n: int) -> int:
    return (4 - (n % 4)) % 4


class _CpioWriter:
    def __init__(self, out_path: Path):
        self.f = out_path.open("wb")
        self.ino = 100000
        self.seen: set[str] = set()

    def _entry(self, name: str, mode: int, data: bytes = b""):
        name = name.lstrip("/")
        if not name or name in self.seen:
            return
        self.seen.add(name)
        name_b = name.encode("utf-8") + b"\x00"
        nlink = 2 if stat.S_ISDIR(mode) else 1
        hdr = (
            f"070701{self.ino:08x}{mode:08x}{0:08x}{0:08x}{nlink:08x}{0:08x}"
            f"{len(data):08x}{0:08x}{0:08x}{0:08x}{0:08x}{len(name_b):08x}{0:08x}"
        ).encode("ascii")
        self.ino += 1
        self.f.write(hdr)
        self.f.write(name_b)
        self.f.write(b"\x00" * _pad4(len(hdr) + len(name_b)))
        if data:
            self.f.write(data)
            self.f.write(b"\x00" * _pad4(len(data)))

    def ensure_dirs(self, path: str):
        cur = ""
        for p in path.strip("/").split("/"):
            if not p:
                continue
            cur = f"{cur}/{p}" if cur else p
            self._entry(cur, stat.S_IFDIR | 0o755)

    def add_file(self, path: str, data: bytes, mode: int = 0o644):
        parent = str(Path(path).parent)
        if parent not in (".", "/"):
            self.ensure_dirs(parent)
        self._entry(path, stat.S_IFREG | mode, data)

    def add_symlink(self, path: str, target: str):
        parent = str(Path(path).parent)
        if parent not in (".", "/"):
            self.ensure_dirs(parent)
        self._entry(path, stat.S_IFLNK | 0o777, target.encode("utf-8"))

    def finish(self):
        self._entry("TRAILER!!!", 0)
        self.f.close()


def _zstd_compress_file(src_path: Path, dst_path: Path, level: int = 1) -> None:
    zstd_lib = find_zstd_lib()
    if zstd_lib is not None:
        lib = ctypes.CDLL(str(zstd_lib))
        lib.ZSTD_compressBound.argtypes = [ctypes.c_size_t]
        lib.ZSTD_compressBound.restype = ctypes.c_size_t
        lib.ZSTD_compress.argtypes = [
            ctypes.c_void_p, ctypes.c_size_t,
            ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
        ]
        lib.ZSTD_compress.restype = ctypes.c_size_t
        lib.ZSTD_isError.argtypes = [ctypes.c_size_t]
        lib.ZSTD_isError.restype = ctypes.c_uint
        lib.ZSTD_getErrorName.argtypes = [ctypes.c_size_t]
        lib.ZSTD_getErrorName.restype = ctypes.c_char_p

        raw = src_path.read_bytes()
        bound = lib.ZSTD_compressBound(len(raw))
        out_buf = ctypes.create_string_buffer(bound)
        csize = lib.ZSTD_compress(out_buf, bound, raw, len(raw), level)
        if lib.ZSTD_isError(csize):
            raise RuntimeError(f"ZSTD_compress failed: {lib.ZSTD_getErrorName(csize).decode(errors='replace')}")
        dst_path.write_bytes(out_buf.raw[:csize])
        return
    if shutil.which("zstd"):
        subprocess.run(["zstd", f"-{level}", "-f", "-q", str(src_path), "-o", str(dst_path)], check=True)
        return
    raise RuntimeError("Neither bundled libzstd.1.dylib nor zstd CLI was found for VM overlay compression")


def extract_gsp_from_run(run_path: Path, fw_dir: Path, vm_dir: Path | None = None, nv_ver: str = DEFAULT_NV_VER) -> None:
    offset, magic = find_run_payload_offset(run_path)
    base_initrd = (vm_dir / "initrd_base.cpio.zst") if vm_dir is not None else None
    build_vm_overlay = bool(base_initrd is not None and base_initrd.is_file())
    targets = {"firmware/gsp_ga10x.bin": "gsp_ga10x.bin", "firmware/ucodes_ga10x.bin": "ucodes_ga10x.bin"}
    vm_lib_names = {f"{stem}.so.{nv_ver}" for stem in VM_LIBS}
    extracted: set[str] = set()
    vm_extracted: dict[str, bytes] = {}
    vm_json_extracted: dict[str, bytes] = {}
    vm_data_extracted: dict[str, bytes] = {}

    def _pull_tar_stream(stream_obj) -> None:
        with tarfile.open(fileobj=stream_obj, mode="r|*") as tf:
            for member in tf:
                if not member.isfile():
                    continue
                norm = member.name.lstrip("./")
                parts = Path(norm).parts
                base = parts[-1] if parts else ""
                is_32bit_or_aux = any(
                    p in ("32", "lib32", "libglvnd_install_checker") for p in parts[:-1]
                )
                is_top_level = (len(parts) == 1) or (len(parts) == 2 and parts[0] == "lib")
                if norm in targets:
                    out_name = targets[norm]
                    src = tf.extractfile(member)
                    if src is None:
                        continue
                    dst = fw_dir / out_name
                    written = _atomic_write_stream(dst, src)
                    print(f"[nvgpu-fw]   wrote {out_name:24s} ({written:,} bytes)")
                    extracted.add(out_name)
                    if not build_vm_overlay and len(extracted) == len(targets):
                        break
                elif build_vm_overlay and not is_32bit_or_aux and base in vm_lib_names and base not in vm_extracted:
                    # Skip 32-bit/compat dirs if any; NVIDIA ARM64 .run stores libs at top level or lib/
                    src = tf.extractfile(member)
                    if src is not None:
                        vm_extracted[base] = src.read()
                elif (
                    build_vm_overlay
                    and is_top_level
                    and not is_32bit_or_aux
                    and base in VM_EXTRA_GLVND_LIBS
                    and base not in vm_extracted
                ):
                    src = tf.extractfile(member)
                    if src is not None:
                        vm_extracted[base] = src.read()
                elif (
                    build_vm_overlay
                    and not is_32bit_or_aux
                    and base in ("10_nvidia.json", "nvidia_icd.json")
                    and base not in vm_json_extracted
                ):
                    src = tf.extractfile(member)
                    if src is not None:
                        vm_json_extracted[base] = src.read()
                elif (
                    build_vm_overlay
                    and not is_32bit_or_aux
                    and base == "nvoptix.bin"
                    and "nvoptix.bin" not in vm_data_extracted
                ):
                    src = tf.extractfile(member)
                    if src is not None:
                        vm_data_extracted["nvoptix.bin"] = src.read()

    print(f"[nvgpu-fw] Extracting GSP blobs{' + VM overlay' if build_vm_overlay else ''} from {run_path.name} (offset={offset}, magic={magic.hex()})...", flush=True)
    if magic[:4] == b"\x28\xb5\x2f\xfd":
        zstd_lib = find_zstd_lib()
        if zstd_lib is not None:
            with run_path.open("rb") as raw_f:
                raw_f.seek(offset)
                with _ZstdStreamReader(raw_f, zstd_lib) as zr:
                    _pull_tar_stream(io.BufferedReader(zr, buffer_size=512 * 1024))
        elif shutil.which("zstd"):
            with run_path.open("rb") as raw_f:
                raw_f.seek(offset)
                p = subprocess.Popen(["zstd", "-d", "-c"], stdin=raw_f, stdout=subprocess.PIPE)
                assert p.stdout is not None
                try:
                    _pull_tar_stream(p.stdout)
                finally:
                    p.stdout.close()
                    p.terminate()
                    p.wait()
        else:
            raise RuntimeError("zstd payload detected, but neither bundled libzstd.1.dylib nor zstd CLI was found")
    elif magic[:6] == b"\xfd\x37\x7a\x58\x5a\x00":
        import lzma

        with run_path.open("rb") as raw_f:
            raw_f.seek(offset)
            with lzma.open(raw_f, "rb") as xzr:
                _pull_tar_stream(xzr)
    elif magic[:3] == b"\x1f\x8b\x08":
        import gzip

        with run_path.open("rb") as raw_f:
            raw_f.seek(offset)
            with gzip.GzipFile(fileobj=raw_f, mode="rb") as gzr:
                _pull_tar_stream(gzr)
    else:
        raise RuntimeError(f"Unrecognized compression magic {magic.hex()} in {run_path}")

    missing = set(targets.values()) - extracted
    if missing:
        raise RuntimeError(f"Could not find {sorted(missing)} inside {run_path}")

    if build_vm_overlay and base_initrd is not None and vm_dir is not None:
        with tempfile.TemporaryDirectory(prefix="nvgpu_vm_ov_") as ov_tmp_s:
            ov_tmp = Path(ov_tmp_s)
            ov_cpio = ov_tmp / "overlay.cpio"
            ov_zst = ov_tmp / "overlay.cpio.zst"
            cw = _CpioWriter(ov_cpio)
            for lib_name in sorted(vm_extracted):
                cw.add_file(f"usr/lib/aarch64-linux-gnu/{lib_name}", vm_extracted[lib_name], 0o755)
            # Standard SONAME symlinks expected by nvidia-vkd / dynamic loader
            if f"libGLX_nvidia.so.{nv_ver}" in vm_extracted:
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libGLX_nvidia.so.0", f"libGLX_nvidia.so.{nv_ver}")
            if f"libEGL_nvidia.so.{nv_ver}" in vm_extracted:
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libEGL_nvidia.so.0", f"libEGL_nvidia.so.{nv_ver}")
            if f"libcuda.so.{nv_ver}" in vm_extracted:
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libcuda.so.1", f"libcuda.so.{nv_ver}")
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libcuda.so", "libcuda.so.1")
            if f"libnvidia-ptxjitcompiler.so.{nv_ver}" in vm_extracted:
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libnvidia-ptxjitcompiler.so.1", f"libnvidia-ptxjitcompiler.so.{nv_ver}")
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libnvidia-ptxjitcompiler.so", "libnvidia-ptxjitcompiler.so.1")
            if f"libnvidia-ml.so.{nv_ver}" in vm_extracted:
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libnvidia-ml.so.1", f"libnvidia-ml.so.{nv_ver}")
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libnvidia-ml.so", "libnvidia-ml.so.1")
            for opt_stem in VM_OPTIONAL_LIB_STEMS:
                opt_ver_name = f"{opt_stem}.so.{nv_ver}"
                if opt_ver_name in vm_extracted:
                    cw.add_symlink(f"usr/lib/aarch64-linux-gnu/{opt_stem}.so.1", opt_ver_name)
                    cw.add_symlink(f"usr/lib/aarch64-linux-gnu/{opt_stem}.so", f"{opt_stem}.so.1")
            if "libOpenGL.so.0" in vm_extracted:
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libOpenGL.so", "libOpenGL.so.0")
            if "libGLX.so.0" in vm_extracted:
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libGLX.so", "libGLX.so.0")
            if "libGL.so.1.7.0" in vm_extracted:
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libGL.so.1", "libGL.so.1.7.0")
                cw.add_symlink("usr/lib/aarch64-linux-gnu/libGL.so", "libGL.so.1")
            if "10_nvidia.json" in vm_json_extracted:
                cw.add_file("usr/share/glvnd/egl_vendor.d/10_nvidia.json", vm_json_extracted["10_nvidia.json"], 0o644)
            if "nvidia_icd.json" in vm_json_extracted:
                cw.add_file("etc/vulkan/icd.d/nvidia_icd.json", vm_json_extracted["nvidia_icd.json"], 0o644)
                cw.add_file("usr/share/vulkan/icd.d/nvidia_icd.json", vm_json_extracted["nvidia_icd.json"], 0o644)
            if "nvoptix.bin" in vm_data_extracted:
                cw.add_file("usr/share/nvidia/nvoptix.bin", vm_data_extracted["nvoptix.bin"], 0o644)
            for fw_name in ("gsp_ga10x.bin", "ucodes_ga10x.bin"):
                cw.add_file(f"lib/firmware/nvidia/{nv_ver}/{fw_name}", (fw_dir / fw_name).read_bytes(), 0o644)
            cw.finish()
            _zstd_compress_file(ov_cpio, ov_zst, level=1)

            saved_ov = vm_dir / "nvidia_overlay.cpio.zst"
            saved_ov_tmp = vm_dir / ".nvidia_overlay.cpio.zst.tmp"
            shutil.copyfile(ov_zst, saved_ov_tmp)
            os.chmod(saved_ov_tmp, 0o664)
            saved_ov_tmp.replace(saved_ov)

            out_initrd = vm_dir / "initrd_vkd.cpio"
            out_tmp = vm_dir / ".initrd_vkd.cpio.tmp"
            with out_tmp.open("wb") as out_f:
                with base_initrd.open("rb") as bf:
                    shutil.copyfileobj(bf, out_f, length=1024 * 1024)
                with saved_ov.open("rb") as of:
                    shutil.copyfileobj(of, out_f, length=1024 * 1024)
            os.chmod(out_tmp, 0o664)
            out_tmp.replace(out_initrd)
            print(
                f"[nvgpu-fw]   wrote initrd_vkd.cpio          ({out_initrd.stat().st_size:,} bytes, "
                f"{len(vm_extracted)} NVIDIA ARM64 libs + GSP overlay)"
            )


def relink_vm_initrd(vm_dir: Path) -> bool:
    """Re-concatenate updated initrd_base.cpio.zst with cached nvidia_overlay.cpio.zst on .pkg upgrade."""
    import mmap

    base_zst = vm_dir / "initrd_base.cpio.zst"
    saved_ov = vm_dir / "nvidia_overlay.cpio.zst"
    out_initrd = vm_dir / "initrd_vkd.cpio"
    if not base_zst.is_file():
        return False

    # Recover Frame 2 (NVIDIA overlay) from an existing v1.2.4/v1.2.5 2-frame initrd_vkd.cpio if needed
    if not saved_ov.is_file() and out_initrd.is_file() and out_initrd.stat().st_size > 16:
        zlib_p = find_zstd_lib()
        if zlib_p is not None:
            lib = ctypes.CDLL(str(zlib_p))
            lib.ZSTD_findFrameCompressedSize.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
            lib.ZSTD_findFrameCompressedSize.restype = ctypes.c_size_t
            lib.ZSTD_isError.argtypes = [ctypes.c_size_t]
            lib.ZSTD_isError.restype = ctypes.c_uint
            # Stream-safe mmap pointer via copy-on-write ACCESS_COPY (never modifies the file on disk)
            with out_initrd.open("rb") as f:
                total = out_initrd.stat().st_size
                mm_cw = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_COPY)
                try:
                    c_arr = (ctypes.c_char * total).from_buffer(mm_cw)
                    f1_sz = lib.ZSTD_findFrameCompressedSize(ctypes.addressof(c_arr), total)
                    if not lib.ZSTD_isError(f1_sz) and 0 < f1_sz < total:
                        ov_tmp = vm_dir / ".nvidia_overlay.cpio.zst.tmp"
                        f.seek(f1_sz)
                        with ov_tmp.open("wb") as ov_f:
                            shutil.copyfileobj(f, ov_f, length=1024 * 1024)
                        os.chmod(ov_tmp, 0o664)
                        ov_tmp.replace(saved_ov)
                finally:
                    del c_arr
                    mm_cw.close()

    if not saved_ov.is_file():
        return False

    out_tmp = vm_dir / ".initrd_vkd.cpio.tmp"
    with out_tmp.open("wb") as out_f:
        with base_zst.open("rb") as bf:
            shutil.copyfileobj(bf, out_f, length=1024 * 1024)
        with saved_ov.open("rb") as of:
            shutil.copyfileobj(of, out_f, length=1024 * 1024)
    os.chmod(out_tmp, 0o664)
    out_tmp.replace(out_initrd)
    print(f"[nvgpu-fw] Relinked {out_initrd} ({out_initrd.stat().st_size:,} bytes) from updated initrd_base.cpio.zst")
    return True


def verify_firmware_dir(fw_dir: Path) -> list[str]:
    missing = []
    for name in REQUIRED_FILES:
        p = fw_dir / name
        if not p.is_file() or p.stat().st_size == 0:
            missing.append(name)
    return missing


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="Fetch and extract NVIDIA Blackwell GSP firmware for NVGPU on macOS.")
    ap.add_argument("--out", type=Path, default=Path(os.environ.get("NVGPU_FW_DIR", str(DEFAULT_FW_DIR))),
                    help=f"Output firmware directory (default: {DEFAULT_FW_DIR})")
    ap.add_argument("--vm-dir", type=Path, default=None,
                    help="Linux VM directory containing initrd_base.cpio.zst (default: <out>/../vm)")
    ap.add_argument("--version", default=DEFAULT_NV_VER,
                    help=f"NVIDIA driver / open-gpu-kernel-modules version (default: {DEFAULT_NV_VER})")
    ap.add_argument("--driver-run", type=Path, default=None,
                    help="Use an already-downloaded NVIDIA-Linux-*.run installer instead of downloading")
    ap.add_argument("--driver-url", default=None,
                    help="Override download URL for the NVIDIA Linux .run installer")
    ap.add_argument("--open-gpu-dir", type=Path, default=None,
                    help="Use a local NVIDIA open-gpu-kernel-modules checkout instead of downloading bindata C files")
    ap.add_argument("--copy-from", type=Path, default=None,
                    help="Copy already-extracted firmware/*.bin blobs from an existing directory")
    ap.add_argument("--check", action="store_true",
                    help="Only check whether all required firmware blobs are present")
    ap.add_argument("--relink-vm", action="store_true",
                    help="Relink initrd_vkd.cpio from updated initrd_base.cpio.zst and cached nvidia_overlay.cpio.zst")
    args = ap.parse_args(argv)

    fw_dir: Path = args.out
    vm_dir_arg: Path = args.vm_dir if args.vm_dir is not None else (fw_dir.parent / "vm")
    if args.relink_vm:
        relink_vm_initrd(vm_dir_arg)
        return 0
    if args.check:
        missing = verify_firmware_dir(fw_dir)
        if missing:
            print(f"[nvgpu-fw] Missing firmware in {fw_dir}: {', '.join(missing)}", file=sys.stderr)
            return 1
        print(f"[nvgpu-fw] All {len(REQUIRED_FILES)} Blackwell GSP firmware blobs present in {fw_dir}")
        return 0

    fw_dir.mkdir(parents=True, exist_ok=True)

    if args.copy_from is not None:
        src_dir = args.copy_from
        for name in REQUIRED_FILES:
            src = src_dir / name
            if not src.is_file():
                raise RuntimeError(f"Missing {src}")
            with src.open("rb") as src_f:
                written = _atomic_write_stream(fw_dir / name, src_f)
            print(f"[nvgpu-fw]   copied {name:24s} ({written:,} bytes)")
    else:
        with tempfile.TemporaryDirectory(prefix="nvgpu_fw_") as tmp_s:
            tmp = Path(tmp_s)
            install_bindata(fw_dir, args.version, args.open_gpu_dir, tmp)
            if args.driver_run is not None:
                run_path = args.driver_run
                if not run_path.is_file():
                    raise RuntimeError(f"--driver-run file not found: {run_path}")
            else:
                run_name = f"NVIDIA-Linux-aarch64-{args.version}.run"
                url = args.driver_url or f"https://us.download.nvidia.com/XFree86/aarch64/{args.version}/{run_name}"
                run_path = tmp / run_name
                try:
                    download_file(url, run_path, run_name)
                except RuntimeError:
                    # Fallback to NVIDIA's developer/tesla mirror path for newer/beta branches
                    alt_url = f"https://download.nvidia.com/XFree86/aarch64/{args.version}/{run_name}"
                    if args.driver_url or alt_url == url:
                        raise
                    download_file(alt_url, run_path, run_name)
            vm_dir = args.vm_dir if args.vm_dir is not None else (fw_dir.parent / "vm")
            extract_gsp_from_run(run_path, fw_dir, vm_dir=vm_dir, nv_ver=args.version)

    missing = verify_firmware_dir(fw_dir)
    if missing:
        raise RuntimeError(f"Firmware extraction incomplete, missing: {', '.join(missing)}")

    # Ensure world-readable and group-writable permissions so non-root admin users can read and update firmware
    for name in REQUIRED_FILES:
        try:
            os.chmod(fw_dir / name, 0o664)
        except OSError:
            pass
    print(f"[nvgpu-fw] OK: Installed {len(REQUIRED_FILES)} firmware files to {fw_dir}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as exc:
        print(f"[nvgpu-fw] ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
