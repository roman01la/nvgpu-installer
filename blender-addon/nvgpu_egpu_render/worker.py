"""Headless eGPU render worker executed inside Windows x64 Blender via `nvgpu blender`.

Supports both persistent localhost daemon mode (`--daemon <state.json>`) so
repeated F12 renders and multi-frame animations reuse the warm Cycles OptiX/CUDA
and EEVEE Vulkan contexts with zero startup overhead, and single-shot mode
(`--once <job.json>`).
"""

from __future__ import annotations

import json
import os
import re
import secrets
import socket
import sys
import time
import traceback

import bpy
import gpu


_ACTIVE_CONN: socket.socket | None = None
_SAMPLE_RE = re.compile(r"(?:Sample|Rendering)\s+(\d+)\s*/\s*(\d+)", re.IGNORECASE)


def _send_json(conn: socket.socket | None, payload: dict) -> None:
    if conn is None:
        return
    try:
        line = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
        conn.sendall(line)
    except OSError:
        pass


def _on_render_stats(stats_text: str) -> None:
    if _ACTIVE_CONN is None or not stats_text:
        return
    frac = None
    m = _SAMPLE_RE.search(stats_text)
    if m:
        cur = int(m.group(1))
        tot = max(1, int(m.group(2)))
        frac = min(0.99, max(0.0, cur / tot))
    _send_json(
        _ACTIVE_CONN,
        {
            "type": "progress",
            "status": stats_text.strip(),
            "frac": frac,
        },
    )


def _posix_to_wine_z(path: str) -> str:
    if not path:
        return path
    if len(path) >= 2 and path[1] == ":":
        return path
    if path.startswith("/"):
        return "Z:" + path
    return path


def _remap_macos_datablock_paths() -> None:
    """Ensure any absolute macOS POSIX paths inside datablocks resolve via Wine Z:."""
    macos_prefixes = ("/Users/", "/Volumes/", "/private/", "/tmp/", "/var/", "/Library/", "/opt/")
    collections = (
        getattr(bpy.data, "images", ()),
        getattr(bpy.data, "libraries", ()),
        getattr(bpy.data, "cache_files", ()),
        getattr(bpy.data, "volumes", ()),
        getattr(bpy.data, "movieclips", ()),
        getattr(bpy.data, "sounds", ()),
        getattr(bpy.data, "fonts", ()),
    )
    for coll in collections:
        for item in coll:
            fp = getattr(item, "filepath", "")
            if isinstance(fp, str) and fp.startswith(macos_prefixes):
                try:
                    item.filepath = "Z:" + fp
                except Exception:
                    pass


def _configure_engine(scene: bpy.types.Scene, job: dict) -> str:
    backend = str(job.get("backend", "OPTIX")).upper()
    samples = int(job.get("samples", 0) or 0)
    use_denoising = bool(job.get("use_denoising", True))

    if backend == "EEVEE":
        eevee_ids = [it.identifier for it in scene.render.bl_rna.properties["engine"].enum_items]
        if "BLENDER_EEVEE" in eevee_ids:
            scene.render.engine = "BLENDER_EEVEE"
        elif "BLENDER_EEVEE_NEXT" in eevee_ids:
            scene.render.engine = "BLENDER_EEVEE_NEXT"
        else:
            raise RuntimeError(f"EEVEE engine unavailable in worker ({eevee_ids})")
        if samples > 0 and hasattr(scene, "eevee"):
            if hasattr(scene.eevee, "taa_render_samples"):
                scene.eevee.taa_render_samples = samples
        return "NVIDIA eGPU (Vulkan EEVEE)"

    scene.render.engine = "CYCLES"
    ctype = "OPTIX" if backend == "OPTIX" else "CUDA"
    prefs = bpy.context.preferences.addons["cycles"].preferences
    prefs.compute_device_type = ctype
    prefs.get_devices()

    use_cpu = bool(job.get("use_cpu", False))
    active_gpus: list[str] = []
    all_devs: list[tuple[str, str, bool]] = []
    for dev in prefs.devices:
        if dev.type == ctype:
            dev.use = True
            active_gpus.append(dev.name)
        elif dev.type == "CPU":
            dev.use = use_cpu
        else:
            dev.use = False
        all_devs.append((dev.name, dev.type, bool(dev.use)))

    if not active_gpus:
        raise RuntimeError(f"No {ctype} eGPU device detected in worker. Devices: {all_devs}")
    if not any(k in n.upper() for n in active_gpus for k in ("NVIDIA", "RTX", "GEFORCE", "QUADRO")):
        raise RuntimeError(f"Active {ctype} device is not an NVIDIA GPU: {active_gpus}")

    scene.cycles.device = "GPU"
    if samples > 0:
        scene.cycles.samples = samples

    scene.cycles.use_denoising = use_denoising
    if use_denoising:
        denoise_items = {
            it.identifier for it in scene.cycles.bl_rna.properties["denoiser"].enum_items
        }
        req_denoiser = str(job.get("denoiser", "OPTIX")).upper()
        if req_denoiser in denoise_items:
            scene.cycles.denoiser = req_denoiser
        elif "OPTIX" in denoise_items:
            scene.cycles.denoiser = "OPTIX"
        elif "OPENIMAGEDENOISE" in denoise_items:
            scene.cycles.denoiser = "OPENIMAGEDENOISE"

    return f"{active_gpus[0]} ({ctype})"


def _verify_eevee_gpu() -> str:
    try:
        vendor = gpu.platform.vendor_get()
        renderer = gpu.platform.renderer_get()
        label = renderer or vendor
        if label and not any(k in (vendor + " " + renderer).upper() for k in ("NVIDIA", "RTX", "5070", "5080", "5090")):
            raise RuntimeError(f"EEVEE did not bind to NVIDIA eGPU (got vendor={vendor!r}, renderer={renderer!r})")
        return f"{renderer} (VULKAN)" if renderer else "NVIDIA eGPU (VULKAN)"
    except RuntimeError:
        raise
    except Exception:
        return "NVIDIA eGPU (VULKAN)"


def _execute_job(job: dict, loaded_state: dict, conn: socket.socket | None) -> dict:
    global _ACTIVE_CONN
    blend_posix = str(job["blend_path"])
    blend_win = _posix_to_wine_z(blend_posix)
    out_exr_posix = str(job["out_exr"])
    out_exr_win = _posix_to_wine_z(out_exr_posix)
    snapshot_id = str(job.get("snapshot_id", ""))
    reuse_loaded = bool(job.get("reuse_loaded", False))

    t0 = time.perf_counter()
    if not (reuse_loaded and snapshot_id and loaded_state.get("snapshot_id") == snapshot_id):
        _send_json(conn, {"type": "progress", "status": "Loading scene snapshot on eGPU worker...", "frac": 0.02})
        # Ensure current drive in Win32 is Z: so drive-less POSIX paths (/Users/...) resolve to Z:\Users\...
        snap_dir = os.path.dirname(blend_win)
        if snap_dir:
            try:
                os.chdir(snap_dir)
            except OSError:
                pass
        bpy.ops.wm.open_mainfile(filepath=blend_win, load_ui=False)
        _remap_macos_datablock_paths()
        loaded_state["snapshot_id"] = snapshot_id

    scene_name = str(job.get("scene_name", ""))
    scene = bpy.data.scenes.get(scene_name) if scene_name else None
    if scene is None:
        scene = bpy.context.scene

    frame = int(job.get("frame", scene.frame_current))
    subframe = float(job.get("subframe", 0.0))
    scene.frame_set(frame, subframe=subframe)

    res_x = int(job["res_x"])
    res_y = int(job["res_y"])
    scene.render.resolution_x = res_x
    scene.render.resolution_y = res_y
    scene.render.resolution_percentage = 100

    # Keep full-frame dimensions even if render border is enabled so RenderResult dimensions match
    if scene.render.use_border:
        scene.render.use_crop_to_border = False

    # Let native macOS Blender run its own Compositor and Color Management on the linear EXR passes
    scene.render.use_compositing = False
    scene.render.use_sequencer = False
    img_set = scene.render.image_settings
    if hasattr(img_set, "media_type"):
        for mt_cand in ("MULTI_LAYER_IMAGE", "IMAGE"):
            try:
                img_set.media_type = mt_cand
                break
            except TypeError:
                continue
    try:
        img_set.file_format = "OPEN_EXR_MULTILAYER"
    except TypeError:
        if hasattr(img_set, "media_type"):
            try:
                img_set.media_type = "IMAGE"
            except TypeError:
                pass
        img_set.file_format = "OPEN_EXR"
    if hasattr(img_set, "color_mode"):
        try:
            img_set.color_mode = "RGBA"
        except TypeError:
            pass
    img_set.color_depth = "32"
    if hasattr(img_set, "exr_codec"):
        img_set.exr_codec = "ZIP"
    scene.render.filepath = out_exr_win

    view_layer_name = str(job.get("view_layer_name", ""))
    only_single = bool(job.get("use_single_layer", False))
    if only_single and view_layer_name:
        for vl in scene.view_layers:
            vl.use = (vl.name == view_layer_name)

    gpu_label = _configure_engine(scene, job)
    _send_json(conn, {"type": "progress", "status": f"Rendering on {gpu_label}...", "frac": 0.05})

    os.makedirs(os.path.dirname(out_exr_win), exist_ok=True)
    try:
        if os.path.exists(out_exr_win):
            os.remove(out_exr_win)
    except OSError:
        pass

    _ACTIVE_CONN = conn
    if _on_render_stats not in bpy.app.handlers.render_stats:
        bpy.app.handlers.render_stats.append(_on_render_stats)
    try:
        t_render = time.perf_counter()
        bpy.ops.render.render(write_still=True, scene=scene.name)
        render_s = time.perf_counter() - t_render
    finally:
        _ACTIVE_CONN = None
        if _on_render_stats in bpy.app.handlers.render_stats:
            bpy.app.handlers.render_stats.remove(_on_render_stats)

    if str(job.get("backend", "")).upper() == "EEVEE":
        gpu_label = _verify_eevee_gpu()

    if not os.path.isfile(out_exr_win) or os.path.getsize(out_exr_win) < 256:
        raise RuntimeError(f"Worker did not produce valid multilayer EXR at {out_exr_win}")

    total_s = time.perf_counter() - t0
    return {
        "type": "done",
        "exr": out_exr_posix,
        "gpu": gpu_label,
        "render_s": round(render_s, 3),
        "total_s": round(total_s, 3),
    }


def _serve_daemon(state_file_arg: str) -> None:
    state_win = _posix_to_wine_z(state_file_arg)
    token = secrets.token_hex(16)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)

    # Pre-warm Cycles OptiX + CUDA device enumeration once at daemon startup
    devices_summary = []
    try:
        prefs = bpy.context.preferences.addons["cycles"].preferences
        for ctype in ("OPTIX", "CUDA"):
            prefs.compute_device_type = ctype
            prefs.get_devices()
            for d in prefs.devices:
                if d.type == ctype:
                    devices_summary.append(f"{d.name} [{ctype}]")
    except Exception:
        pass

    os.makedirs(os.path.dirname(state_win), exist_ok=True)
    tmp_state = state_win + f".tmp.{os.getpid()}"
    with open(tmp_state, "w", encoding="utf-8") as fp:
        json.dump(
            {
                "port": port,
                "token": token,
                "pid": os.getpid(),
                "blender_version": bpy.app.version_string,
                "devices": devices_summary,
            },
            fp,
        )
    os.replace(tmp_state, state_win)
    print(f"[nvgpu-worker] Ready on 127.0.0.1:{port} devices={devices_summary}", flush=True)

    loaded_state: dict = {}
    try:
        while True:
            conn, _ = srv.accept()
            with conn:
                buf = b""
                while b"\n" not in buf:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    buf += chunk
                if not buf:
                    continue
                req = json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))
                if req.get("token") != token:
                    _send_json(conn, {"type": "error", "error": "Invalid worker auth token"})
                    continue
                cmd = req.get("cmd", "render")
                if cmd == "ping":
                    _send_json(conn, {"type": "pong", "devices": devices_summary})
                    continue
                if cmd == "quit":
                    _send_json(conn, {"type": "bye"})
                    break
                try:
                    res = _execute_job(req, loaded_state, conn)
                    _send_json(conn, res)
                except Exception as exc:
                    traceback.print_exc()
                    _send_json(conn, {"type": "error", "error": str(exc)})
    finally:
        srv.close()
        try:
            if os.path.exists(state_win):
                os.remove(state_win)
        except OSError:
            pass


def _run_once(job_file_arg: str) -> None:
    job_win = _posix_to_wine_z(job_file_arg)
    with open(job_win, "r", encoding="utf-8") as fp:
        job = json.load(fp)
    res = _execute_job(job, {}, None)
    resp_win = _posix_to_wine_z(str(job["resp_file"]))
    with open(resp_win, "w", encoding="utf-8") as fp:
        json.dump(res, fp)
    print(f"[nvgpu-worker] DONE {json.dumps(res)}", flush=True)


def main() -> None:
    argv = sys.argv
    if "--" not in argv:
        raise SystemExit("Usage: blender -b --factory-startup --python worker.py -- <--daemon state.json | --once job.json>")
    args = argv[argv.index("--") + 1 :]
    if len(args) >= 2 and args[0] == "--daemon":
        _serve_daemon(args[1])
    elif len(args) >= 2 and args[0] == "--once":
        _run_once(args[1])
    else:
        raise SystemExit(f"Unknown worker arguments: {args}")


if __name__ == "__main__":
    main()
