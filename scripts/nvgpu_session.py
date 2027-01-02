#!/usr/bin/env python3
"""
Safe NVGPU session supervisor for:
  - Wine/Steam gaming via nvidia-linux-d3d12 (nv-vm ARM64 Linux micro-VM)
  - Linux CUDA 13 / PyTorch / Triton compute via nv-vm --compute
  - Bare-Metal CUDA 13 / hybrid Metal via nvgpu-brokerd

Invariants preserved:
  - Only the launcher that booted nv-vm / nvgpu-brokerd may shut it down, and
    only after all shared client leases have drained.
  - Never runs nv-vm and nvgpu-brokerd concurrently on the same eGPU.
  - Never sends SIGKILL to nv-vm or nvgpu-brokerd; always uses SIGTERM and
    verifies a clean GSP RISC-V halt (CPUCTL=0x00000410) before returning.
"""

from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import socket
import stat
import struct
import subprocess
import sys
import time

PING = struct.pack("<IIIi", 0x4E56424B, 25, 0, 0)          # NVGPU_BOP_PING
VKD_PING = struct.pack("<IIIi", 0x4E565644, 1, 0, 0)       # NVK_VKD_OP_PING
HALT = b"[gsp] GSP RISC-V halted cleanly (CPUCTL=0x00000410 MAILBOX0=0x80000000)"
BROKER_EXIT = b"[broker] Exited cleanly."
VKD_EXIT = b"[nvk-vkd] Exited cleanly."

HELPER_EXES = {
    "steam.exe", "steamwebhelper.exe", "steamservice.exe", "steamerrorreporter.exe",
    "services.exe", "explorer.exe", "plugplay.exe", "svchost.exe", "rpcss.exe",
    "winedevice.exe", "conhost.exe", "rundll32.exe", "reg.exe", "cmd.exe",
    "crashreporter.exe", "redengineerrorreporter.exe", "crs-handler.exe",
    "redprelauncher.exe", "rockstarsteamhelper.exe", "rockstarservice.exe",
    "rockstarerrorhandler.exe", "socialclubhelper.exe", "launcher.exe", "launcherpatcher.exe",
    "playrdr2.exe", "playgtav.exe", "gtavlauncher.exe",
    "ueprereqsetup_x64.exe", "vc_redist.x64.exe",
    "wineboot.exe", "winemenubuilder.exe", "start.exe",
}

interrupted = 0


def _cancel(sig, _frame):
    global interrupted
    interrupted = sig


def _ping_daemon(path: str, ping_pkt: bytes, expected_magic: int, expected_op: int) -> bool:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(1.5)
        try:
            sock.connect(path)
        except FileNotFoundError:
            return False
        except (ConnectionRefusedError, OSError):
            try:
                if not stat.S_ISSOCK(os.lstat(path).st_mode):
                    raise RuntimeError(f"{path} exists and is not a Unix socket")
            except FileNotFoundError:
                pass
            return False
        try:
            sock.sendall(ping_pkt)
            reply = bytearray()
            while len(reply) < len(ping_pkt):
                part = sock.recv(len(ping_pkt) - len(reply))
                if not part:
                    return False
                reply.extend(part)
            magic, op, plen, status = struct.unpack("<IIIi", reply)
            if magic != expected_magic or op != expected_op or status != 0:
                return False
            while plen > 0:
                part = sock.recv(plen)
                if not part:
                    return False
                plen -= len(part)
            return True
        except OSError:
            return False


def broker_ready(path: str) -> bool:
    return _ping_daemon(path, PING, 0x4E56424B, 25)


def vkd_ready(path: str) -> bool:
    return _ping_daemon(path, VKD_PING, 0x4E565644, 1)


def compute_sock_ready(path: str, exec_bin: str = "") -> bool:
    if not path or not os.path.exists(path):
        return False
    try:
        if not stat.S_ISSOCK(os.lstat(path).st_mode):
            return False
    except OSError:
        return False
    if exec_bin and os.access(exec_bin, os.X_OK):
        r = subprocess.run(
            [exec_bin, "--sock", path, "--status"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
            check=False,
        )
        return r.returncode == 0
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(1.0)
        try:
            s.connect(path)
            return True
        except OSError:
            return False


def _pid_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def _proc_pids(exact_name: str) -> list[int]:
    r = subprocess.run(["/usr/bin/pgrep", "-x", exact_name],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                       text=True, check=False)
    if r.returncode != 0:
        return []
    out: list[int] = []
    for line in r.stdout.splitlines():
        line = line.strip()
        if line.isdigit():
            out.append(int(line))
    return out


def _proc_running(exact_name: str) -> bool:
    return bool(_proc_pids(exact_name))


def slugify_cache_name(name: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "_", name.lower()).strip("_")
    return slug[:80].rstrip("_")


def steam_installdir_for_appid(appid: str, wineprefix: str) -> str | None:
    if not wineprefix:
        return None
    manifest = Path(wineprefix) / "drive_c/Program Files (x86)/Steam/steamapps" / f"appmanifest_{appid}.acf"
    try:
        text = manifest.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    m = re.search(r'"installdir"\s+"([^"]+)"', text)
    return m.group(1) if m else None


def derive_glcache_path(wine_args: list[str], env: dict[str, str]) -> tuple[str | None, bool]:
    cache_dir = Path(env.get("HOME") or "/tmp") / ".cache/nvidia-linux-icd"
    wineprefix = env.get("WINEPREFIX", "")
    for i, tok in enumerate(wine_args):
        if tok == "-applaunch" and i + 1 < len(wine_args):
            appid = wine_args[i + 1].strip()
            if appid.isdigit():
                installdir = steam_installdir_for_appid(appid, wineprefix)
                name = installdir if installdir else f"appid_{appid}"
                slug = slugify_cache_name(name)
                if slug:
                    return str(cache_dir / f"glcache_{slug}.pack"), False
    for tok in wine_args:
        norm = tok.replace("\\", "/")
        base = norm.rsplit("/", 1)[-1]
        base_low = base.lower()
        if not base_low.endswith(".exe"):
            continue
        if base_low == "steam.exe":
            return None, True
        if base_low in HELPER_EXES:
            continue
        norm_low = norm.lower()
        name_src = None
        marker = "steamapps/common/"
        idx = norm_low.find(marker)
        if idx >= 0:
            rest = norm[idx + len(marker):]
            seg = rest.split("/", 1)[0]
            if seg:
                name_src = seg
        if not name_src:
            name_src = base[:-4]
        slug = slugify_cache_name(name_src)
        if slug:
            return str(cache_dir / f"glcache_{slug}.pack"), False
    return None, False


@contextlib.contextmanager
def flock_path(path: str, mode: int):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, mode)
        yield
    finally:
        os.close(fd)


def detect_renderer_overrides(dll_root: Path, mode: str) -> str:
    if mode not in ("auto", "native", "builtin"):
        raise RuntimeError("NVGPU_D3D_MODE must be auto, native, or builtin")
    groups: dict[str, list[str]] = {}
    for name in (
        "d3d8", "d3d9", "d3d10core", "d3d11", "d3d12", "d3d12core", "dxgi",
        "nvapi", "nvapi64", "nvofapi64", "nvngx", "_nvngx",
    ):
        order = {"native": "n", "builtin": "b"}.get(mode)
        if name in ("nvapi", "nvapi64", "nvofapi64", "nvngx", "_nvngx"):
            order = None
        if order is None:
            kinds: set[str] = set()
            for arch in ("x86_64-windows", "i386-windows"):
                p = dll_root / arch / f"{name}.dll"
                try:
                    with p.open("rb") as f:
                        f.seek(64)
                        kinds.add("b" if f.read(16) == b"Wine builtin DLL" else "n")
                except FileNotFoundError:
                    continue
            if not kinds:
                continue
            order = "n,b" if len(kinds) > 1 else next(iter(kinds))
        groups.setdefault(order, []).append(name)
    return ";".join(",".join(names) + "=" + order for order, names in groups.items())


def _resolve_wineprefix(wine_bin: str, env: dict[str, str]) -> Path | None:
    wp = env.get("WINEPREFIX")
    if wp:
        return Path(wp)
    try:
        cand = Path(wine_bin).resolve().parents[2] / "prefix"
        if cand.is_dir():
            return cand
    except (IndexError, OSError):
        pass
    return None


def _ngx_reg_ok(system_reg: Path, cert_thumb: str = "") -> bool:
    try:
        text = system_reg.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return False
    checks = (
        (r"\[Software\\\\NVIDIA Corporation\\\\Global\\\\NGXCore\]", r'"FullPath"="C:\\\\ProgramData\\\\NVIDIA\\\\NGX"'),
        (r"\[System\\\\(?:CurrentControlSet|ControlSet001)\\\\Services\\\\nvlddmkm\\\\NGXCore\]", r'"NGXPath"="C:\\\\ProgramData\\\\NVIDIA\\\\NGX"'),
        (r"\[System\\\\(?:CurrentControlSet|ControlSet001)\\\\Services\\\\nvlddmkm\\\\Parameters\\\\NGXCore\]", r'"NGXPath"="C:\\\\ProgramData\\\\NVIDIA\\\\NGX"'),
    )
    for sec_pat, val_pat in checks:
        if not re.search(sec_pat + r"[^\[]*?" + val_pat, text, flags=re.IGNORECASE):
            return False
    if cert_thumb:
        if not re.search(rf"\[Software\\\\Microsoft\\\\SystemCertificates\\\\Root\\\\Certificates\\\\{cert_thumb}\]", text, flags=re.IGNORECASE):
            return False
    return True


def ensure_ngx_setup(wine_bin: str, prefix: Path | None, dll_root: Path | None, env: dict[str, str]) -> None:
    if not prefix or not prefix.is_dir():
        return
    for sub in ("drive_c/windows/system32", "drive_c/windows/syswow64"):
        for fn in ("_nvngx.dll", "nvngx.dll"):
            stale = prefix / sub / fn
            if stale.is_file() or stale.is_symlink():
                try:
                    stale.unlink()
                except OSError:
                    pass
    ngx_dir = prefix / "drive_c/ProgramData/NVIDIA/NGX"
    cert_thumb = ""
    cert_blob_hex = ""
    if dll_root:
        sys32_dir = prefix / "drive_c/windows/system32"
        optix_src = dll_root / "x86_64-windows/nvoptix.dll"
        if sys32_dir.is_dir() and optix_src.is_file():
            optix_dst = sys32_dir / "nvoptix.dll"
            try:
                optix_bytes = optix_src.read_bytes()
                if optix_dst.is_symlink() or not optix_dst.is_file() or optix_dst.read_bytes() != optix_bytes:
                    tmp = sys32_dir / f".nvoptix.dll.tmp.{os.getpid()}"
                    tmp.write_bytes(optix_bytes)
                    os.replace(tmp, optix_dst)
            except OSError:
                pass
        ngx_dir.mkdir(parents=True, exist_ok=True)
        for fn in ("_nvngx.dll", "nvngx.dll"):
            src = dll_root / "x86_64-windows" / fn
            if not src.is_file():
                continue
            dst = ngx_dir / fn
            src_data = None
            need_copy = False
            try:
                if dst.is_symlink() or not dst.is_file() or dst.stat().st_size != src.stat().st_size:
                    need_copy = True
                else:
                    src_data = src.read_bytes()
                    if dst.read_bytes() != src_data:
                        need_copy = True
            except OSError:
                need_copy = True
            if need_copy:
                if src_data is None:
                    src_data = src.read_bytes()
                tmp = ngx_dir / f".{fn}.tmp.{os.getpid()}"
                tmp.write_bytes(src_data)
                os.replace(tmp, dst)
        cer_path = dll_root / "x86_64-windows/ngx_root.cer"
        if cer_path.is_file():
            cer_bytes = cer_path.read_bytes()
            sha1 = hashlib.sha1(cer_bytes).digest()
            cert_thumb = sha1.hex().upper()
            cert_blob_hex = (struct.pack("<III", 3, 1, 20) + sha1 + struct.pack("<III", 32, 1, len(cer_bytes)) + cer_bytes).hex()
    if _ngx_reg_ok(prefix / "system.reg", cert_thumb):
        return
    reg_env = dict(env)
    reg_env["WINEPREFIX"] = str(prefix)
    for key, name in (
        (r"HKLM\Software\NVIDIA Corporation\Global\NGXCore", "FullPath"),
        (r"HKLM\System\CurrentControlSet\Services\nvlddmkm\NGXCore", "NGXPath"),
        (r"HKLM\System\CurrentControlSet\Services\nvlddmkm\Parameters\NGXCore", "NGXPath"),
    ):
        subprocess.run(
            [str(wine_bin), "reg", "add", key, "/v", name, "/t", "REG_SZ", "/d", r"C:\ProgramData\NVIDIA\NGX", "/f"],
            env=reg_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=20, check=False,
        )
    if cert_thumb and cert_blob_hex:
        subprocess.run(
            [str(wine_bin), "reg", "add", rf"HKLM\Software\Microsoft\SystemCertificates\Root\Certificates\{cert_thumb}", "/v", "Blob", "/t", "REG_BINARY", "/d", cert_blob_hex, "/f"],
            env=reg_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=20, check=False,
        )


def run_child(argv: list[str], wine_mode: bool, child_env: dict[str, str] | None = None) -> int:
    proc = subprocess.Popen(argv, env=child_env)
    try:
        while proc.poll() is None and not interrupted:
            time.sleep(0.1)
    finally:
        if wine_mode:
            wineserver = os.environ.get("WINESERVER_BIN", "")
            if interrupted or proc.poll() is None:
                if wineserver:
                    subprocess.run([wineserver, "-k"], check=False)
                else:
                    proc.terminate()
            if wineserver:
                with subprocess.Popen([wineserver, "-w"]) as drain:
                    stopped = bool(interrupted)
                    while drain.poll() is None:
                        if interrupted and not stopped:
                            subprocess.run([wineserver, "-k"], check=False)
                            stopped = True
                        time.sleep(0.1)
            proc.wait()
        else:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
    return 128 + interrupted if interrupted else (proc.returncode or 0)


def _run_wine_vm(argv: list[str]) -> int:
    vm_bin = os.environ["NV_VM_BIN"]
    vm_kernel = os.environ["NV_VM_KERNEL"]
    vm_dtb = os.environ["NV_VM_DTB"]
    vm_initrd = os.environ["NV_VM_INITRD"]
    vkd_sock = os.environ.get("NVK_VKD_SOCK", "/tmp/nvk_vkd.sock")
    vkd_log = os.environ.get("NV_VM_LOG", "/tmp/nvvm_vkd.log")

    for req in (vm_bin, vm_kernel, vm_dtb, vm_initrd):
        if not Path(req).is_file():
            raise RuntimeError(
                f"Linux VM runtime asset missing: {req}\n"
                f"Run: sudo nvgpu setup"
            )

    dll_root = Path(os.environ["NVGPU_DLL_ROOT"])
    overrides = detect_renderer_overrides(dll_root, os.environ.get("NVGPU_D3D_MODE", "auto"))
    if overrides:
        prev = os.environ.get("WINEDLLOVERRIDES", "")
        os.environ["WINEDLLOVERRIDES"] = f"{prev};{overrides}" if prev else overrides

    if not os.environ.get("NV_GLCACHE_FILE"):
        cache_path, auto_mode = derive_glcache_path(argv[1:], dict(os.environ))
        if cache_path:
            Path(cache_path).parent.mkdir(parents=True, exist_ok=True)
            os.environ["NV_GLCACHE_FILE"] = cache_path
            os.environ.pop("NV_GLCACHE_AUTO", None)
            print(f"[nvgpu] Shader cache: {cache_path}", flush=True)
        elif auto_mode:
            os.environ["NV_GLCACHE_AUTO"] = "1"
            print("[nvgpu] Shader cache: auto per-game (Steam GUI mode)", flush=True)

    gate = f"/tmp/nvgpu-launch-{os.getuid()}.lock"
    leases = gate + ".clients"
    vkd_proc = None
    status = 1

    with contextlib.ExitStack() as session:
        try:
            with flock_path(gate, fcntl.LOCK_EX):
                if interrupted:
                    return 128 + interrupted
                if not vkd_ready(vkd_sock):
                    if _proc_running("nvgpu-brokerd"):
                        raise RuntimeError(
                            "nvgpu-brokerd is currently active on the eGPU. "
                            "Stop bare-metal CUDA apps cleanly before launching Wine/Steam."
                        )
                    with flock_path(leases, fcntl.LOCK_EX | fcntl.LOCK_NB):
                        vfd = os.open(vkd_log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
                        vkd_cmd = [vm_bin, vm_kernel, vm_dtb, vm_initrd, "--daemon", vkd_sock]
                        with os.fdopen(vfd, "wb") as stream:
                            vkd_proc = subprocess.Popen(
                                vkd_cmd,
                                env=dict(os.environ),
                                stdout=stream,
                                stderr=subprocess.STDOUT,
                                start_new_session=True,
                            )
                        deadline = time.monotonic() + 60
                        while not vkd_ready(vkd_sock):
                            if interrupted:
                                return 128 + interrupted
                            if vkd_proc.poll() is not None or time.monotonic() >= deadline:
                                raise RuntimeError(f"nv-vm failed to start; see {vkd_log}")
                            time.sleep(0.05)
                session.enter_context(flock_path(leases, fcntl.LOCK_SH))

            print(f"[nvgpu] {'Started' if vkd_proc else 'Reusing'} nv-vm on {vkd_sock}", flush=True)
            if not interrupted:
                child_env = None
                hags_lib = os.environ.get("NVGPU_HAGS_LIB", "")
                if os.environ.get("RTX5070_HAGS_SHIM") != "0" and hags_lib and Path(hags_lib).is_file():
                    child_env = dict(os.environ)
                    prev = child_env.get("DYLD_INSERT_LIBRARIES", "")
                    child_env["DYLD_INSERT_LIBRARIES"] = f"{hags_lib}:{prev}" if prev else hags_lib
                ensure_ngx_setup(argv[0], _resolve_wineprefix(argv[0], dict(os.environ)), dll_root, child_env or dict(os.environ))
                status = run_child(argv, wine_mode=True, child_env=child_env)
        finally:
            session.close()
            if vkd_proc is not None:
                with flock_path(gate, fcntl.LOCK_EX), flock_path(leases, fcntl.LOCK_EX):
                    if vkd_proc.poll() is None:
                        vkd_proc.terminate()
                    rc = vkd_proc.wait(timeout=40)
                    with open(vkd_log, "rb") as stream:
                        stream.seek(max(0, os.fstat(stream.fileno()).st_size - 65536))
                        tail = stream.read()
                    if rc or HALT not in tail or VKD_EXIT not in tail.split(HALT)[-1]:
                        raise RuntimeError(
                            f"nv-vm shutdown unconfirmed (rc={rc}); check {vkd_log}"
                        )
                    print("[nvgpu] GSP RISC-V halted cleanly — safe to sleep or unplug eGPU.", flush=True)
    return 128 + interrupted if interrupted else status


def _run_host_vm(argv: list[str]) -> int:
    vm_bin = os.environ["NV_VM_BIN"]
    vm_kernel = os.environ["NV_VM_KERNEL"]
    vm_dtb = os.environ["NV_VM_DTB"]
    vm_initrd = os.environ["NV_VM_INITRD"]
    vkd_sock = os.environ.get("NVK_VKD_SOCK", "/tmp/nvk_vkd.sock")
    vkd_log = os.environ.get("NV_VM_LOG", "/tmp/nvvm_vkd.log")

    for req in (vm_bin, vm_kernel, vm_dtb, vm_initrd):
        if not Path(req).is_file():
            raise RuntimeError(
                f"Linux VM runtime asset missing: {req}\n"
                f"Run: sudo nvgpu setup"
            )

    gate = f"/tmp/nvgpu-launch-{os.getuid()}.lock"
    leases = gate + ".clients"
    vkd_proc = None
    status = 1

    with contextlib.ExitStack() as session:
        try:
            with flock_path(gate, fcntl.LOCK_EX):
                if interrupted:
                    return 128 + interrupted
                if not vkd_ready(vkd_sock):
                    if _proc_running("nvgpu-brokerd"):
                        raise RuntimeError(
                            "nvgpu-brokerd is currently active on the eGPU. "
                            "Stop bare-metal CUDA or nvgpu desktop cleanly before running VM video/CUDA workloads."
                        )
                    with flock_path(leases, fcntl.LOCK_EX | fcntl.LOCK_NB):
                        vfd = os.open(vkd_log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
                        vkd_cmd = [vm_bin, vm_kernel, vm_dtb, vm_initrd, "--daemon", vkd_sock]
                        with os.fdopen(vfd, "wb") as stream:
                            vkd_proc = subprocess.Popen(
                                vkd_cmd,
                                env=dict(os.environ),
                                stdout=stream,
                                stderr=subprocess.STDOUT,
                                start_new_session=True,
                            )
                        deadline = time.monotonic() + 60
                        while not vkd_ready(vkd_sock):
                            if interrupted:
                                return 128 + interrupted
                            if vkd_proc.poll() is not None or time.monotonic() >= deadline:
                                raise RuntimeError(f"nv-vm failed to start; see {vkd_log}")
                            time.sleep(0.05)
                session.enter_context(flock_path(leases, fcntl.LOCK_SH))

            print(f"[nvgpu] {'Started' if vkd_proc else 'Reusing'} nv-vm on {vkd_sock}", flush=True)
            if not interrupted:
                child_env = None
                vt_lib = os.environ.get("NVGPU_VT_LIB", "")
                if vt_lib and Path(vt_lib).is_file():
                    child_env = dict(os.environ)
                    prev = child_env.get("DYLD_INSERT_LIBRARIES", "")
                    child_env["DYLD_INSERT_LIBRARIES"] = f"{vt_lib}:{prev}" if prev else vt_lib
                status = run_child(argv, wine_mode=False, child_env=child_env)
        finally:
            session.close()
            if vkd_proc is not None:
                with flock_path(gate, fcntl.LOCK_EX), flock_path(leases, fcntl.LOCK_EX):
                    if vkd_proc.poll() is None:
                        vkd_proc.terminate()
                    rc = vkd_proc.wait(timeout=40)
                    with open(vkd_log, "rb") as stream:
                        stream.seek(max(0, os.fstat(stream.fileno()).st_size - 65536))
                        tail = stream.read()
                    if rc or HALT not in tail or VKD_EXIT not in tail.split(HALT)[-1]:
                        raise RuntimeError(
                            f"nv-vm shutdown unconfirmed (rc={rc}); check {vkd_log}"
                        )
                    print("[nvgpu] GSP RISC-V halted cleanly — safe to sleep or unplug eGPU.", flush=True)
    return 128 + interrupted if interrupted else status


def _run_native_broker(argv: list[str]) -> int:
    fw_dir = Path(os.environ.get("NVGPU_FW_DIR", "/Library/Application Support/NVGPU/firmware"))
    if not (fw_dir / "gsp_ga10x.bin").is_file() or not (fw_dir / "gb202_fmc_image.bin").is_file():
        raise RuntimeError(
            f"NVIDIA GSP firmware not found in {fw_dir}.\n"
            f"Run: sudo nvgpu setup"
        )

    broker_bin = os.environ["NVGPU_BROKER_BIN"]
    broker_sock = os.environ.get("NVGPU_BROKER_SOCK", "/tmp/nvgpu_rtx5070.sock")
    broker_log = os.environ.get("NVGPU_BROKER_LOG", "/tmp/nvgpu_broker.log")

    gate = f"/tmp/nvgpu-launch-{os.getuid()}.lock"
    leases = gate + ".clients"
    broker_proc = None
    status = 1

    with contextlib.ExitStack() as session:
        try:
            with flock_path(gate, fcntl.LOCK_EX):
                if interrupted:
                    return 128 + interrupted

                if not broker_ready(broker_sock):
                    if _proc_running("nv-vm"):
                        raise RuntimeError(
                            "nv-vm is currently active on the eGPU. "
                            "Run 'nvgpu compute stop' or stop Steam/Wine cleanly before launching bare-metal CUDA apps."
                        )
                    with flock_path(leases, fcntl.LOCK_EX | fcntl.LOCK_NB):
                        fd = os.open(broker_log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
                        with os.fdopen(fd, "wb") as stream:
                            broker_proc = subprocess.Popen(
                                [broker_bin, "--socket", broker_sock],
                                stdout=stream,
                                stderr=subprocess.STDOUT,
                                start_new_session=True,
                            )
                        deadline = time.monotonic() + 45
                        while not broker_ready(broker_sock):
                            if interrupted:
                                return 128 + interrupted
                            if broker_proc.poll() is not None or time.monotonic() >= deadline:
                                raise RuntimeError(f"nvgpu-brokerd failed to start; see {broker_log}")
                            time.sleep(0.1)

                session.enter_context(flock_path(leases, fcntl.LOCK_SH))

            print(f"[nvgpu] {'Started' if broker_proc else 'Reusing'} nvgpu-brokerd on {broker_sock}", flush=True)
            if not interrupted:
                status = run_child(argv, wine_mode=False)
        finally:
            session.close()
            if broker_proc is not None:
                with flock_path(gate, fcntl.LOCK_EX), flock_path(leases, fcntl.LOCK_EX):
                    if broker_proc.poll() is None:
                        broker_proc.terminate()
                    rc = broker_proc.wait()
                    with open(broker_log, "rb") as stream:
                        stream.seek(max(0, os.fstat(stream.fileno()).st_size - 65536))
                        tail = stream.read()
                    if rc or HALT not in tail or BROKER_EXIT not in tail.split(HALT)[-1]:
                        raise RuntimeError(
                            f"GSP halt not confirmed on broker exit (rc={rc}); check {broker_log}"
                        )
                    print("[nvgpu] GSP RISC-V halted cleanly — safe to sleep or unplug eGPU.", flush=True)
    return 128 + interrupted if interrupted else status


def _compute_meta_path() -> Path:
    return Path(f"/tmp/nvgpu_compute_{os.getuid()}.meta.json")


def _default_compute_disk() -> str:
    return os.environ.get(
        "NVGPU_COMPUTE_DISK",
        str(Path.home() / "Library/Application Support/NVGPU/compute-rootfs.ext4"),
    )


def _default_compute_share() -> str:
    return os.environ.get("NVGPU_COMPUTE_SHARE", str(Path.home()))


def _build_compute_vm_cmd(
    disk: str,
    share: str,
    ram_mb: int,
    ports: list[str],
    compute_sock: str,
    vkd_sock: str,
) -> list[str]:
    vm_bin = os.environ["NV_VM_BIN"]
    vm_kernel = os.environ["NV_VM_KERNEL"]
    vm_dtb = os.environ["NV_VM_DTB"]
    vm_initrd = os.environ["NV_VM_INITRD"]
    for req in (vm_bin, vm_kernel, vm_dtb, vm_initrd):
        if not Path(req).is_file():
            raise RuntimeError(
                f"Linux VM runtime asset missing: {req}\n"
                f"Run: sudo nvgpu setup"
            )
    cmd = [vm_bin, vm_kernel, vm_dtb, vm_initrd, "--gpu", "--compute",
           "--compute-sock", compute_sock, "--daemon", vkd_sock]
    if disk and Path(disk).is_file():
        cmd += ["--disk", disk]
    if share and Path(share).is_dir():
        cmd += ["--share", share]
    if ram_mb > 0:
        cmd += ["--ram-mb", str(ram_mb)]
    for p in ports:
        if p:
            cmd += ["--port", p]
    return cmd


def _wait_compute_halt(pid: int, log_path: str, timeout_s: float = 45.0) -> None:
    if _pid_alive(pid):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + timeout_s
    while _pid_alive(pid) and time.monotonic() < deadline:
        time.sleep(0.1)
    if _pid_alive(pid):
        raise RuntimeError(
            f"Compute nv-vm (pid {pid}) did not exit within {timeout_s:.0f}s after SIGTERM; see {log_path}"
        )
    if Path(log_path).is_file():
        with open(log_path, "rb") as stream:
            stream.seek(max(0, os.fstat(stream.fileno()).st_size - 65536))
            tail = stream.read()
        if HALT not in tail:
            raise RuntimeError(f"nv-vm shutdown unconfirmed (missing GSP halt); check {log_path}")


def _compute_start(argv: list[str]) -> int:
    compute_sock = os.environ.get("NVGPU_COMPUTE_SOCK", "/tmp/nvgpu_compute.sock")
    vkd_sock = os.environ.get("NVK_VKD_SOCK", "/tmp/nvk_vkd.sock")
    log_path = os.environ.get("NV_VM_COMPUTE_LOG", "/tmp/nvvm_compute.log")
    exec_bin = os.environ.get("NVGPU_EXEC_BIN", "/Library/Application Support/NVGPU/bin/nvgpu-exec")
    disk = _default_compute_disk()
    share = _default_compute_share()
    ram_mb = int(os.environ.get("NVGPU_COMPUTE_RAM_MB", "0") or "0")
    ports: list[str] = []

    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok == "--ram-mb" and i + 1 < len(argv):
            ram_mb = int(argv[i + 1]); i += 2
        elif tok == "--disk" and i + 1 < len(argv):
            disk = argv[i + 1]; i += 2
        elif tok == "--share" and i + 1 < len(argv):
            share = argv[i + 1]; i += 2
        elif tok == "--port" and i + 1 < len(argv):
            ports.append(argv[i + 1]); i += 2
        else:
            raise RuntimeError(f"Unknown compute start option: {tok}")

    gate = f"/tmp/nvgpu-launch-{os.getuid()}.lock"
    with flock_path(gate, fcntl.LOCK_EX):
        if compute_sock_ready(compute_sock, exec_bin):
            print(f"[nvgpu] Compute nv-vm is already running on {compute_sock} (CUDA/Vulkan on {vkd_sock})", flush=True)
            return 0
        if _proc_running("nvgpu-brokerd"):
            raise RuntimeError(
                "nvgpu-brokerd (Bare-Metal CUDA) is active on the eGPU. "
                "Stop bare-metal CUDA apps cleanly before starting Compute VM."
            )
        if _proc_running("nv-vm"):
            raise RuntimeError(
                "Gaming nv-vm is currently active without compute virtio devices. "
                "Stop Steam/Wine cleanly first, then run 'nvgpu compute start'."
            )

        cmd = _build_compute_vm_cmd(disk, share, ram_mb, ports, compute_sock, vkd_sock)
        for sock_p in (compute_sock, vkd_sock):
            try:
                if os.path.exists(sock_p) and stat.S_ISSOCK(os.lstat(sock_p).st_mode):
                    os.unlink(sock_p)
            except OSError:
                pass
        vfd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(vfd, "wb") as stream:
            proc = subprocess.Popen(
                cmd,
                env=dict(os.environ),
                stdout=stream,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        deadline = time.monotonic() + 60.0
        while not (compute_sock_ready(compute_sock, exec_bin) and vkd_ready(vkd_sock)):
            if interrupted:
                _wait_compute_halt(proc.pid, log_path)
                return 128 + interrupted
            if proc.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError(f"Compute nv-vm failed to start; see {log_path}")
            time.sleep(0.1)

        meta = {
            "pid": proc.pid,
            "compute_sock": compute_sock,
            "vkd_sock": vkd_sock,
            "disk": disk if Path(disk).is_file() else "",
            "share": share if Path(share).is_dir() else "",
            "ram_mb": ram_mb,
            "ports": ports,
            "log": log_path,
            "started_at": int(time.time()),
        }
        _compute_meta_path().write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
        print(
            f"[nvgpu] Started Compute nv-vm (pid {proc.pid}) on {compute_sock} + {vkd_sock}\n"
            f"[nvgpu] Share: {meta['share'] or '(none)'}  Disk: {meta['disk'] or '(ramfs only — run nvgpu compute init)'}",
            flush=True,
        )
    return 0


def _compute_stop() -> int:
    compute_sock = os.environ.get("NVGPU_COMPUTE_SOCK", "/tmp/nvgpu_compute.sock")
    vkd_sock = os.environ.get("NVK_VKD_SOCK", "/tmp/nvk_vkd.sock")
    log_path = os.environ.get("NV_VM_COMPUTE_LOG", "/tmp/nvvm_compute.log")
    meta_path = _compute_meta_path()
    meta: dict = {}
    if meta_path.is_file():
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
        except Exception:
            meta = {}
    if meta.get("log"):
        log_path = str(meta["log"])

    gate = f"/tmp/nvgpu-launch-{os.getuid()}.lock"
    with flock_path(gate, fcntl.LOCK_EX):
        pids: list[int] = []
        mpid = int(meta.get("pid") or 0)
        if mpid > 1 and _pid_alive(mpid):
            pids.append(mpid)
        else:
            for p in _proc_pids("nv-vm"):
                if os.path.exists(compute_sock):
                    pids.append(p)
        if not pids:
            print("[nvgpu] Compute nv-vm is already stopped.", flush=True)
            meta_path.unlink(missing_ok=True)
            return 0
        for p in pids:
            print(f"[nvgpu] Stopping Compute nv-vm (pid {p}) cleanly via SIGTERM...", flush=True)
            _wait_compute_halt(p, log_path)
        meta_path.unlink(missing_ok=True)
        for sock_p in (compute_sock, vkd_sock):
            try:
                if os.path.exists(sock_p) and stat.S_ISSOCK(os.lstat(sock_p).st_mode):
                    os.unlink(sock_p)
            except OSError:
                pass
        print("[nvgpu] Compute VM stopped, /opt/nvgpu ext4 unmounted, and GSP RISC-V halted cleanly.", flush=True)
    return 0


def _compute_status() -> int:
    compute_sock = os.environ.get("NVGPU_COMPUTE_SOCK", "/tmp/nvgpu_compute.sock")
    vkd_sock = os.environ.get("NVK_VKD_SOCK", "/tmp/nvk_vkd.sock")
    exec_bin = os.environ.get("NVGPU_EXEC_BIN", "/Library/Application Support/NVGPU/bin/nvgpu-exec")
    disk = Path(_default_compute_disk())
    meta_path = _compute_meta_path()
    meta: dict = {}
    if meta_path.is_file():
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
        except Exception:
            meta = {}

    vm_pids = _proc_pids("nv-vm")
    broker_pids = _proc_pids("nvgpu-brokerd")
    comp_up = compute_sock_ready(compute_sock, exec_bin)

    if vm_pids and comp_up:
        mode = f"Compute (nv-vm, pid {','.join(map(str, vm_pids))})"
    elif vm_pids:
        mode = f"Gaming (nv-vm, pid {','.join(map(str, vm_pids))})"
    elif broker_pids:
        mode = f"Bare-Metal CUDA (nvgpu-brokerd, pid {','.join(map(str, broker_pids))})"
    else:
        mode = "Idle (safe to sleep or unplug eGPU)"

    print(f"GPU Mode:      {mode}")
    print(f"Compute Sock:  {compute_sock} ({'READY' if comp_up else 'inactive'})")
    print(f"CUDA/VK Sock:  {vkd_sock} ({'READY' if vkd_ready(vkd_sock) else 'inactive'})")
    if disk.is_file():
        st = disk.stat()
        logical_gb = st.st_size / (1024 ** 3)
        alloc_gb = (st.st_blocks * 512) / (1024 ** 3)
        print(f"Compute Disk:  {disk} ({alloc_gb:.2f} GiB used / {logical_gb:.0f} GiB sparse ext4)")
    else:
        print(f"Compute Disk:  NOT INITIALIZED ({disk}) -> run: nvgpu compute init")
    if meta and vm_pids:
        ram = f"{meta['ram_mb']} MiB" if meta.get("ram_mb") else "auto (40% host RAM)"
        ports = ", ".join(meta.get("ports") or []) or "(none)"
        print(f"VM Config:     RAM={ram}  Share={meta.get('share') or _default_compute_share()}  Ports={ports}")
    return 0


def _compute_exec(argv: list[str]) -> int:
    compute_sock = os.environ.get("NVGPU_COMPUTE_SOCK", "/tmp/nvgpu_compute.sock")
    vkd_sock = os.environ.get("NVK_VKD_SOCK", "/tmp/nvk_vkd.sock")
    log_path = os.environ.get("NV_VM_COMPUTE_LOG", "/tmp/nvvm_compute.log")
    exec_bin = os.environ.get("NVGPU_EXEC_BIN", "/Library/Application Support/NVGPU/bin/nvgpu-exec")
    disk = _default_compute_disk()
    share = _default_compute_share()
    ram_mb = int(os.environ.get("NVGPU_COMPUTE_RAM_MB", "0") or "0")
    ports: list[str] = []
    no_tty = False
    cwd_override = ""

    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok == "--":
            i += 1
            break
        if tok == "--port" and i + 1 < len(argv):
            ports.append(argv[i + 1]); i += 2
        elif tok == "--ram-mb" and i + 1 < len(argv):
            ram_mb = int(argv[i + 1]); i += 2
        elif tok == "--disk" and i + 1 < len(argv):
            disk = argv[i + 1]; i += 2
        elif tok == "--share" and i + 1 < len(argv):
            share = argv[i + 1]; i += 2
        elif tok == "--cwd" and i + 1 < len(argv):
            cwd_override = argv[i + 1]; i += 2
        elif tok == "-T":
            no_tty = True; i += 1
        else:
            break
    cmd_args = argv[i:]
    if not cmd_args:
        raise RuntimeError("Missing guest command for compute exec")
    if not os.access(exec_bin, os.X_OK):
        raise RuntimeError(f"nvgpu-exec not found at {exec_bin}")

    gate = f"/tmp/nvgpu-launch-{os.getuid()}.lock"
    leases = gate + ".clients"
    vm_proc = None
    status = 1

    with contextlib.ExitStack() as session:
        try:
            with flock_path(gate, fcntl.LOCK_EX):
                if interrupted:
                    return 128 + interrupted
                if not compute_sock_ready(compute_sock, exec_bin):
                    if _proc_running("nvgpu-brokerd"):
                        raise RuntimeError(
                            "nvgpu-brokerd (Bare-Metal CUDA) is active on the eGPU. "
                            "Stop bare-metal CUDA apps cleanly before running Compute VM commands."
                        )
                    if _proc_running("nv-vm"):
                        raise RuntimeError(
                            "Gaming nv-vm is currently active without compute virtio devices. "
                            "Stop Steam/Wine cleanly first before running Compute VM commands."
                        )
                    with flock_path(leases, fcntl.LOCK_EX | fcntl.LOCK_NB):
                        vm_cmd = _build_compute_vm_cmd(disk, share, ram_mb, ports, compute_sock, vkd_sock)
                        vfd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
                        with os.fdopen(vfd, "wb") as stream:
                            vm_proc = subprocess.Popen(
                                vm_cmd,
                                env=dict(os.environ),
                                stdout=stream,
                                stderr=subprocess.STDOUT,
                                start_new_session=True,
                            )
                        deadline = time.monotonic() + 60.0
                        while not compute_sock_ready(compute_sock, exec_bin):
                            if interrupted:
                                return 128 + interrupted
                            if vm_proc.poll() is not None or time.monotonic() >= deadline:
                                raise RuntimeError(f"Compute nv-vm failed to start; see {log_path}")
                            time.sleep(0.1)
                session.enter_context(flock_path(leases, fcntl.LOCK_SH))

            exec_cmd = [exec_bin, "--sock", compute_sock]
            if no_tty:
                exec_cmd.append("-T")
            if cwd_override:
                exec_cmd += ["--cwd", cwd_override]
            exec_cmd.append("--")
            exec_cmd.extend(cmd_args)
            status = run_child(exec_cmd, wine_mode=False)
        finally:
            session.close()
            if vm_proc is not None:
                with flock_path(gate, fcntl.LOCK_EX), flock_path(leases, fcntl.LOCK_EX):
                    _wait_compute_halt(vm_proc.pid, log_path)
                    print("[nvgpu] Compute VM stopped cleanly — safe to sleep or unplug eGPU.", flush=True)
    return 128 + interrupted if interrupted else status


def main(argv: list[str]) -> int:
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, _cancel)

    if not argv:
        raise RuntimeError("Missing command to execute")

    if argv[0] == "--compute-start":
        return _compute_start(argv[1:])
    if argv[0] == "--compute-stop":
        return _compute_stop()
    if argv[0] == "--compute-status":
        return _compute_status()
    if argv[0] == "--compute-exec":
        return _compute_exec(argv[1:])

    if os.environ.get("NVGPU_SESSION_MODE") == "wine":
        return _run_wine_vm(argv)
    if os.environ.get("NVGPU_SESSION_MODE") == "vm":
        return _run_host_vm(argv)
    return _run_native_broker(argv)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (RuntimeError, OSError) as err:
        print(f"[nvgpu] ERROR: {err}", file=sys.stderr)
        sys.exit(1)
