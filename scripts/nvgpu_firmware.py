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


def download_file(url: str, dst: Path, label: str) -> None:
    print(f"[nvgpu-fw] Downloading {label}\n           {url}", flush=True)
    # Prefer macOS built-in curl for reliable TLS, redirects, and progress bar
    if shutil.which("curl"):
        rc = subprocess.run(
            ["curl", "-fL", "--retry", "3", "--progress-bar", "-o", str(dst), url],
            check=False,
        ).returncode
        if rc == 0 and dst.is_file() and dst.stat().st_size > 0:
            return
        raise RuntimeError(f"curl failed (exit {rc}) downloading {url}")

    req = urllib.request.Request(url, headers={"User-Agent": "nvgpu-macos-setup/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp, dst.open("wb") as out:
            shutil.copyfileobj(resp, out, length=256 * 1024)
    except urllib.error.URLError as e:
        raise RuntimeError(f"Failed downloading {url}: {e}") from e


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
            (fw_dir / out_name).write_bytes(blob)
            print(f"[nvgpu-fw]   wrote {out_name:24s} ({sz:,} bytes)")

    desc = (fw_dir / "gb202_boot_desc.bin").read_bytes()
    fields = struct.unpack("<24I", desc[:96])
    print(
        f"[nvgpu-fw]   RM_RISCV_UCODE_DESC ver={fields[0]} appVer=0x{fields[7]:x} "
        f"manifest=0x{fields[8]:x}+0x{fields[9]:x}"
    )


def find_run_payload_offset(run_path: Path) -> tuple[int, bytes]:
    with run_path.open("rb") as f:
        head = f.read(65536)
    hdr = head.decode("latin1", errors="ignore")
    skip_lines = None
    for line in hdr.splitlines():
        if line.startswith("skip="):
            skip_lines = int(line.split("=", 1)[1].strip().strip('"'))
            break
    offset = 0
    if skip_lines is not None:
        pos = 0
        for _ in range(skip_lines):
            pos = head.index(b"\n", pos) + 1
        offset = pos
    else:
        for magic in (b"\x28\xb5\x2f\xfd", b"\xfd\x37\x7a\x58\x5a\x00", b"\x1f\x8b\x08"):
            idx = head.find(magic, 1024)
            if idx > 0:
                offset = idx
                break
    with run_path.open("rb") as f:
        f.seek(offset)
        magic = f.read(6)
    return offset, magic


def extract_gsp_from_run(run_path: Path, fw_dir: Path) -> None:
    offset, magic = find_run_payload_offset(run_path)
    targets = {"firmware/gsp_ga10x.bin": "gsp_ga10x.bin", "firmware/ucodes_ga10x.bin": "ucodes_ga10x.bin"}
    extracted: set[str] = set()

    def _pull_tar_stream(stream_obj) -> None:
        with tarfile.open(fileobj=stream_obj, mode="r|*") as tf:
            for member in tf:
                norm = member.name.lstrip("./")
                if norm in targets and member.isfile():
                    out_name = targets[norm]
                    src = tf.extractfile(member)
                    if src is None:
                        continue
                    dst = fw_dir / out_name
                    with dst.open("wb") as out_f:
                        shutil.copyfileobj(src, out_f, length=512 * 1024)
                    print(f"[nvgpu-fw]   wrote {out_name:24s} ({dst.stat().st_size:,} bytes)")
                    extracted.add(out_name)
                    if len(extracted) == len(targets):
                        break

    print(f"[nvgpu-fw] Extracting GSP blobs from {run_path.name} (offset={offset}, magic={magic.hex()})...", flush=True)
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
    args = ap.parse_args(argv)

    fw_dir: Path = args.out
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
            shutil.copy2(src, fw_dir / name)
            print(f"[nvgpu-fw]   copied {name:24s} ({src.stat().st_size:,} bytes)")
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
            extract_gsp_from_run(run_path, fw_dir)

    missing = verify_firmware_dir(fw_dir)
    if missing:
        raise RuntimeError(f"Firmware extraction incomplete, missing: {', '.join(missing)}")

    # Ensure world-readable permissions so non-root users running nvgpu-brokerd can read firmware
    for name in REQUIRED_FILES:
        os.chmod(fw_dir / name, 0o644)
    print(f"[nvgpu-fw] OK: Installed {len(REQUIRED_FILES)} firmware files to {fw_dir}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as exc:
        print(f"[nvgpu-fw] ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
