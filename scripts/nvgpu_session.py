#!/usr/bin/env python3
"""
Safe NVGPU session supervisor for native macOS Vulkan/compute apps and Wine/Steam.

Invariants preserved:
  - Only the launcher that booted nvgpu-brokerd may shut it down, and only after
    all shared client leases have drained.
  - Never sends SIGKILL to nvgpu-brokerd; always uses SIGTERM and verifies a clean
    GSP RISC-V halt (CPUCTL=0x00000410) before returning.
"""

from __future__ import annotations

import contextlib
import fcntl
import os
from pathlib import Path
import signal
import socket
import stat
import struct
import subprocess
import sys
import time

PING = struct.pack("<IIIi", 0x4E56424B, 25, 0, 0)          # NVGPU_BOP_PING
SHADERD_PING = struct.pack("<IIIi", 0x4E565344, 1, 0, 0)   # NVK_SD_OP_PING
VKD_PING = struct.pack("<IIIi", 0x4E565644, 1, 0, 0)       # NVK_VKD_OP_PING
HALT = b"[gsp] GSP RISC-V halted cleanly (CPUCTL=0x00000410 MAILBOX0=0x80000000)"
EXIT = b"[broker] Exited cleanly."

interrupted = 0


def _cancel(sig, _frame):
    global interrupted
    interrupted = sig


def _ping_daemon(path: str, ping_pkt: bytes, expected_magic: int, expected_op: int) -> bool:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(2)
        try:
            sock.connect(path)
        except FileNotFoundError:
            return False
        except ConnectionRefusedError:
            if not stat.S_ISSOCK(os.lstat(path).st_mode):
                raise RuntimeError(f"{path} exists and is not a Unix socket")
            return False
        except OSError:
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


def shaderd_ready(path: str) -> bool:
    return _ping_daemon(path, SHADERD_PING, 0x4E565344, 1)


def vkd_ready(path: str) -> bool:
    return _ping_daemon(path, VKD_PING, 0x4E565644, 1)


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


def run_child(argv: list[str], wine_mode: bool) -> int:
    proc = subprocess.Popen(argv)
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


def main(argv: list[str]) -> int:
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, _cancel)

    if not argv:
        raise RuntimeError("Missing command to execute")

    wine_mode = os.environ.get("NVGPU_SESSION_MODE") == "wine"
    fw_dir = Path(os.environ.get("NVGPU_FW_DIR", "/Library/Application Support/NVGPU/firmware"))
    if not (fw_dir / "gsp_ga10x.bin").is_file() or not (fw_dir / "gb202_fmc_image.bin").is_file():
        raise RuntimeError(
            f"NVIDIA GSP firmware not found in {fw_dir}.\n"
            f"Run: sudo nvgpu setup"
        )

    broker_bin = os.environ["NVGPU_BROKER_BIN"]
    broker_sock = os.environ.get("NVGPU_BROKER_SOCK", "/tmp/nvgpu_rtx5070.sock")
    broker_log = os.environ.get("NVGPU_BROKER_LOG", "/tmp/nvgpu_broker.log")
    shaderd_bin = os.environ.get("NVGPU_SHADERD_BIN", "")
    shaderd_sock = os.environ.get("NVK_SHADERD_SOCK", "/tmp/nvk_shaderd.sock")
    shaderd_log = os.environ.get("NVGPU_SHADERD_LOG", "/tmp/nvk_shaderd.log")
    vkd_bin = os.environ.get("NVGPU_VKD_BIN", "")
    vkd_sock = os.environ.get("NVK_VKD_SOCK", "/tmp/nvk_vkd.sock")
    vkd_log = os.environ.get("NVGPU_VKD_LOG", "/tmp/nvk_vkd.log")
    vkd_mock_lib = os.environ.get("NVGPU_VKD_MOCK_LIB", "")

    if wine_mode:
        dll_root = Path(os.environ["NVGPU_DLL_ROOT"])
        overrides = detect_renderer_overrides(dll_root, os.environ.get("NVGPU_D3D_MODE", "auto"))
        if overrides:
            prev = os.environ.get("WINEDLLOVERRIDES", "")
            os.environ["WINEDLLOVERRIDES"] = f"{prev};{overrides}" if prev else overrides

    use_shaderd = (
        bool(shaderd_bin)
        and os.access(shaderd_bin, os.X_OK)
        and os.environ.get("NVK_NO_SHADER_OFFLOAD") != "1"
    )
    use_vkd_dxil = (
        wine_mode
        and bool(vkd_bin)
        and os.access(vkd_bin, os.X_OK)
        and bool(vkd_mock_lib)
        and Path(vkd_mock_lib).is_file()
        and (Path(os.environ.get("NVGPU_DLL_ROOT", "")) / "x86_64-unix" / "vkd3d_arm64_bridge.so").is_file()
    )

    gate = f"/tmp/nvgpu-launch-{os.getuid()}.lock"
    leases = gate + ".clients"
    broker_proc = None
    shaderd_proc = None
    vkd_proc = None
    status = 1

    with contextlib.ExitStack() as session:
        try:
            with flock_path(gate, fcntl.LOCK_EX):
                if interrupted:
                    return 128 + interrupted

                if not broker_ready(broker_sock):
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

                if use_vkd_dxil and not vkd_ready(vkd_sock):
                    vfd = os.open(vkd_log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
                    vkd_env = dict(os.environ)
                    vkd_env["NVK_VKD_BACKEND_LIB"] = vkd_mock_lib
                    vkd_env["NVK_NO_SHADER_OFFLOAD"] = "1"
                    with os.fdopen(vfd, "wb") as stream:
                        vkd_proc = subprocess.Popen(
                            [vkd_bin, vkd_sock],
                            env=vkd_env,
                            stdout=stream,
                            stderr=subprocess.STDOUT,
                            start_new_session=True,
                        )
                    vdeadline = time.monotonic() + 5
                    while not vkd_ready(vkd_sock):
                        if vkd_proc.poll() is not None or time.monotonic() >= vdeadline:
                            print(f"[nvgpu] Warning: nvk-vkd DXIL offload failed (see {vkd_log})", file=sys.stderr)
                            vkd_proc = None
                            break
                        time.sleep(0.05)

                if use_shaderd and not shaderd_ready(shaderd_sock):
                    sfd = os.open(shaderd_log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
                    with os.fdopen(sfd, "wb") as stream:
                        shaderd_proc = subprocess.Popen(
                            [shaderd_bin, shaderd_sock],
                            stdout=stream,
                            stderr=subprocess.STDOUT,
                            start_new_session=True,
                        )
                    sdeadline = time.monotonic() + 5
                    while not shaderd_ready(shaderd_sock):
                        if shaderd_proc.poll() is not None or time.monotonic() >= sdeadline:
                            print(f"[nvgpu] Warning: nvk-shaderd unavailable (see {shaderd_log})", file=sys.stderr)
                            shaderd_proc = None
                            break
                        time.sleep(0.05)

                session.enter_context(flock_path(leases, fcntl.LOCK_SH))

            print(f"[nvgpu] {'Started' if broker_proc else 'Reusing'} nvgpu-brokerd on {broker_sock}", flush=True)
            if not interrupted:
                status = run_child(argv, wine_mode)
        finally:
            session.close()
            if broker_proc is not None or shaderd_proc is not None or vkd_proc is not None:
                with flock_path(gate, fcntl.LOCK_EX), flock_path(leases, fcntl.LOCK_EX):
                    if vkd_proc is not None:
                        if vkd_proc.poll() is None:
                            vkd_proc.terminate()
                        try:
                            vkd_proc.wait(timeout=10)
                        except subprocess.TimeoutExpired:
                            pass
                    if shaderd_proc is not None:
                        if shaderd_proc.poll() is None:
                            shaderd_proc.terminate()
                        try:
                            shaderd_proc.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            pass
                    if broker_proc is not None:
                        if broker_proc.poll() is None:
                            broker_proc.terminate()
                        rc = broker_proc.wait()
                        with open(broker_log, "rb") as stream:
                            stream.seek(max(0, os.fstat(stream.fileno()).st_size - 65536))
                            tail = stream.read()
                        if rc or HALT not in tail or EXIT not in tail.split(HALT)[-1]:
                            raise RuntimeError(
                                f"GSP halt not confirmed on broker exit (rc={rc}); check {broker_log}"
                            )
                        print("[nvgpu] GSP RISC-V halted cleanly — safe to sleep or unplug eGPU.", flush=True)
    return 128 + interrupted if interrupted else status


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (RuntimeError, OSError) as err:
        print(f"[nvgpu] ERROR: {err}", file=sys.stderr)
        sys.exit(1)
