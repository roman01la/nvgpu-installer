"""NVGPU eGPU Renderer Add-on for native macOS Blender (4.2 LTS – 5.0+).

Lets you model, shade, and composite natively in official macOS Blender.app
while offloading F12 (Render Image) and Ctrl+F12 (Render Animation) to an
NVIDIA Blackwell / RTX eGPU over `nv-vm` with hardware OptiX RT cores,
OptiX Tensor-Core AI Denoiser, CUDA 13.5, or Vulkan 1.4 EEVEE.
"""

from __future__ import annotations

import atexit
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import threading
import time
import uuid

import bpy
from bpy.app.handlers import persistent
from bpy.props import BoolProperty, EnumProperty, IntProperty, PointerProperty, StringProperty

bl_info = {
    "name": "NVGPU eGPU Renderer (OptiX / CUDA / Vulkan EEVEE)",
    "author": "NVGPU macOS Project",
    "version": (1, 3, 0),
    "blender": (4, 2, 0),
    "location": "Properties > Render > Render Engine > NVGPU eGPU",
    "description": "Offload Cycles (OptiX RT / CUDA) & EEVEE (Vulkan 1.4) renders from native macOS Blender.app to an NVIDIA RTX eGPU via nv-vm",
    "category": "Render",
}

ENGINE_ID = "NVGPU_EGPU"


def _default_nvgpu_cli() -> str:
    env_cli = os.environ.get("NVGPU_CLI", "").strip()
    if env_cli and os.path.isfile(env_cli):
        return env_cli
    for cand in ("/usr/local/bin/nvgpu", "/opt/homebrew/bin/nvgpu"):
        if os.path.isfile(cand):
            return cand
    found = shutil.which("nvgpu")
    return found or "/usr/local/bin/nvgpu"


def _bridge_cache_dir() -> Path:
    # Always resolve symlinks so macOS /tmp (/private/tmp) never creates relative_remap depth mismatches in Wine Z:\
    base = Path(os.path.expanduser("~/.cache/nvgpu/blender-bridge")).resolve()
    base.mkdir(parents=True, exist_ok=True)
    return base


class _RuntimeManager:
    """Manages optional persistent `nv-vm` + headless GPU worker lifecycle."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.started_vm = False
        self.worker_proc: subprocess.Popen | None = None
        self.state_file: Path | None = None
        self.worker_info: dict | None = None
        self.active_snapshot_dir: Path | None = None
        self.active_snapshot_blend: Path | None = None
        self.active_snapshot_id: str = ""
        self.snapshot_frames_rendered: int = 0
        self.last_gpu_summary: str = ""

    def _build_env(self) -> dict[str, str]:
        env = dict(os.environ)
        env["PATH"] = f"/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:{env.get('PATH', '')}"
        return env

    def ensure_vm(self, nvgpu_cli: str, report_cb=None) -> None:
        if os.path.exists("/tmp/nvk_vkd.sock"):
            return
        if report_cb:
            report_cb("Starting NVGPU eGPU Linux Micro-VM (nv-vm)...")
        res = subprocess.run(
            [nvgpu_cli, "compute", "start"],
            env=self._build_env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=90,
            check=False,
        )
        if res.returncode != 0 and not os.path.exists("/tmp/nvk_vkd.sock"):
            raise RuntimeError(f"Failed to start nv-vm via '{nvgpu_cli} compute start':\n{res.stdout.strip()}")
        self.started_vm = True

    def _ping_worker_locked(self) -> bool:
        if not self.worker_info or not self.worker_proc or self.worker_proc.poll() is not None:
            return False
        try:
            with socket.create_connection(("127.0.0.1", int(self.worker_info["port"])), timeout=2.0) as s:
                msg = json.dumps({"cmd": "ping", "token": self.worker_info["token"]}) + "\n"
                s.sendall(msg.encode("utf-8"))
                resp = s.makefile("r", encoding="utf-8").readline()
                if not resp:
                    return False
                data = json.loads(resp)
                return data.get("type") == "pong"
        except OSError:
            return False

    def ensure_worker(self, nvgpu_cli: str, report_cb=None) -> dict:
        with self.lock:
            if self._ping_worker_locked():
                return dict(self.worker_info)

            self._kill_worker_locked()
            self.ensure_vm(nvgpu_cli, report_cb=report_cb)

            if report_cb:
                report_cb("Starting warm eGPU Blender worker (OptiX / CUDA / Vulkan)...")

            worker_py = Path(__file__).resolve().parent / "worker.py"
            cdir = _bridge_cache_dir()
            state_path = cdir / f"worker_state_{os.getpid()}.json"
            state_path.unlink(missing_ok=True)
            log_path = cdir / f"worker_{os.getpid()}.log"

            cmd = [
                nvgpu_cli,
                "blender",
                "-b",
                "--factory-startup",
                "--python",
                f"Z:{worker_py}",
                "--",
                "--daemon",
                f"Z:{state_path}",
            ]
            log_fp = open(log_path, "w", encoding="utf-8")
            proc = subprocess.Popen(
                cmd,
                cwd=str(cdir),
                env=self._build_env(),
                stdout=log_fp,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            log_fp.close()
            self.worker_proc = proc
            self.state_file = state_path

            deadline = time.monotonic() + 60.0
            while time.monotonic() < deadline:
                if state_path.is_file():
                    try:
                        info = json.loads(state_path.read_text(encoding="utf-8"))
                        self.worker_info = info
                        devs = info.get("devices") or []
                        if devs:
                            self.last_gpu_summary = ", ".join(devs)
                        return dict(info)
                    except Exception:
                        pass
                if proc.poll() is not None:
                    tail = ""
                    try:
                        tail = "\n".join(log_path.read_text(encoding="utf-8", errors="replace").splitlines()[-30:])
                    except OSError:
                        pass
                    raise RuntimeError(f"eGPU worker exited unexpectedly (rc={proc.returncode}):\n{tail}")
                time.sleep(0.1)

            self._kill_worker_locked()
            raise RuntimeError(f"Timed out waiting for eGPU worker startup; check {log_path}")

    def _kill_worker_locked(self) -> None:
        info = self.worker_info
        proc = self.worker_proc
        self.worker_info = None
        self.worker_proc = None
        if info:
            try:
                with socket.create_connection(("127.0.0.1", int(info["port"])), timeout=1.0) as s:
                    s.sendall((json.dumps({"cmd": "quit", "token": info["token"]}) + "\n").encode("utf-8"))
            except OSError:
                pass
        if proc is not None and proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                proc.terminate()
            try:
                proc.wait(timeout=8.0)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    proc.kill()
        if self.state_file is not None:
            self.state_file.unlink(missing_ok=True)
            self.state_file = None

    def abort_current_worker(self) -> None:
        with self.lock:
            self._kill_worker_locked()

    def stop_all(self, nvgpu_cli: str | None = None, force_stop_vm: bool = False) -> None:
        with self.lock:
            self._kill_worker_locked()
            self.cleanup_snapshot_locked()
            should_stop_vm = force_stop_vm or self.started_vm
            self.started_vm = False
        if should_stop_vm:
            cli = nvgpu_cli or _default_nvgpu_cli()
            if os.path.isfile(cli):
                subprocess.run(
                    [cli, "compute", "stop"],
                    env=self._build_env(),
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=45,
                    check=False,
                )

    def create_snapshot(self) -> tuple[Path, str]:
        with self.lock:
            self.cleanup_snapshot_locked()
            snap_id = uuid.uuid4().hex[:12]
            sdir = _bridge_cache_dir() / f"job_{os.getpid()}_{snap_id}"
            sdir.mkdir(parents=True, exist_ok=True)
            sblend = sdir / "snapshot.blend"
            bpy.ops.wm.save_as_mainfile(
                filepath=str(sblend),
                copy=True,
                relative_remap=True,
                compress=False,
            )
            self.active_snapshot_dir = sdir
            self.active_snapshot_blend = sblend
            self.active_snapshot_id = snap_id
            self.snapshot_frames_rendered = 0
            return sblend, snap_id

    def cleanup_snapshot_locked(self) -> None:
        if self.active_snapshot_dir and self.active_snapshot_dir.exists():
            shutil.rmtree(self.active_snapshot_dir, ignore_errors=True)
        self.active_snapshot_dir = None
        self.active_snapshot_blend = None
        self.active_snapshot_id = ""
        self.snapshot_frames_rendered = 0

    def cleanup_snapshot(self) -> None:
        with self.lock:
            self.cleanup_snapshot_locked()


_RUNTIME = _RuntimeManager()
atexit.register(_RUNTIME.stop_all)


@persistent
def _on_render_init(scene: bpy.types.Scene) -> None:
    if getattr(scene.render, "engine", "") == ENGINE_ID:
        try:
            _RUNTIME.create_snapshot()
        except Exception as exc:
            print(f"[nvgpu-addon] WARN: render_init snapshot failed: {exc}", flush=True)


@persistent
def _on_render_done(scene: bpy.types.Scene) -> None:
    if getattr(scene.render, "engine", "") == ENGINE_ID:
        _RUNTIME.cleanup_snapshot()


class NVGPUAddonPreferences(bpy.types.AddonPreferences):
    bl_idname = __name__

    nvgpu_cli: StringProperty(
        name="nvgpu CLI Path",
        subtype="FILE_PATH",
        default=_default_nvgpu_cli(),
        description="Path to the installed `nvgpu` command-line tool",
    )
    keep_vm_warm: BoolProperty(
        name="Keep eGPU VM & Worker Warm Between Renders",
        default=True,
        description="Keep nv-vm and a warm headless Blender GPU worker running across renders for instant subsequent F12 / animation frames",
    )

    def draw(self, context: bpy.types.Context) -> None:
        layout = self.layout
        layout.prop(self, "nvgpu_cli")
        layout.prop(self, "keep_vm_warm")
        row = layout.row(align=True)
        row.operator("nvgpu.stop_runtime", icon="CANCEL")


class NVGPUSceneSettings(bpy.types.PropertyGroup):
    backend: EnumProperty(
        name="eGPU Backend",
        items=[
            ("OPTIX", "Cycles — OptiX (Hardware RT)", "Hardware ray tracing on NVIDIA Blackwell RT Cores (fastest)"),
            ("CUDA", "Cycles — CUDA", "CUDA compute ray tracing on NVIDIA SMs"),
            ("EEVEE", "EEVEE — Vulkan 1.4", "Real-time rasterization & ray-traced screen-space GI via Vulkan 1.4"),
        ],
        default="OPTIX",
    )
    use_denoising: BoolProperty(
        name="AI Denoising",
        default=True,
        description="Denoise Cycles renders on the eGPU using the OptiX Tensor-Core AI Denoiser",
    )
    denoiser: EnumProperty(
        name="Denoiser",
        items=[
            ("OPTIX", "OptiX AI Denoiser (Tensor Cores)", "Hardware-accelerated NVIDIA Tensor-Core AI Denoiser"),
            ("OPENIMAGEDENOISE", "OpenImageDenoise (CUDA)", "Intel OpenImageDenoise running on CUDA"),
        ],
        default="OPTIX",
    )
    override_samples: BoolProperty(
        name="Override Scene Samples",
        default=False,
        description="Override the scene's Cycles / EEVEE sample count when rendering on the eGPU",
    )
    samples: IntProperty(
        name="Samples",
        default=64,
        min=1,
        max=65536,
    )
    use_cpu_hybrid: BoolProperty(
        name="Include Guest CPU with GPU",
        default=False,
        description="Keep unchecked so 100% of Cycles tiles run on the NVIDIA eGPU",
    )


def _get_prefs() -> tuple[str, bool]:
    env_cli = os.environ.get("NVGPU_CLI", "").strip()
    addon = bpy.context.preferences.addons.get(__name__)
    if addon and addon.preferences:
        cli = env_cli or addon.preferences.nvgpu_cli.strip() or _default_nvgpu_cli()
        return cli, bool(addon.preferences.keep_vm_warm)
    return (env_cli or _default_nvgpu_cli()), True


class NVGPURenderEngine(bpy.types.RenderEngine):
    bl_idname = ENGINE_ID
    bl_label = "NVGPU eGPU (OptiX / CUDA / EEVEE)"
    bl_use_preview = False
    bl_use_postprocess = True
    bl_use_eevee_viewport = True
    bl_use_shading_nodes_custom = False
    bl_use_gpu_context = False

    def render(self, depsgraph: bpy.types.Depsgraph) -> None:
        scene = depsgraph.scene
        cfg = scene.nvgpu
        nvgpu_cli, keep_warm = _get_prefs()
        if not os.path.isfile(nvgpu_cli):
            self.error_set(f"nvgpu CLI not found at '{nvgpu_cli}'. Check Edit > Preferences > Add-ons > NVGPU eGPU.")
            return

        scale = scene.render.resolution_percentage / 100.0
        size_x = max(1, int(scene.render.resolution_x * scale))
        size_y = max(1, int(scene.render.resolution_y * scale))

        own_snap = False
        snap_blend = _RUNTIME.active_snapshot_blend
        snap_id = _RUNTIME.active_snapshot_id
        if snap_blend is None or not snap_blend.is_file():
            try:
                snap_blend, snap_id = _RUNTIME.create_snapshot()
                own_snap = True
            except Exception as exc:
                self.error_set(f"Failed to snapshot scene for eGPU render: {exc}")
                return

        out_exr = snap_blend.parent / f"frame_{scene.frame_current:05d}_{uuid.uuid4().hex[:6]}.exr"
        samples = int(cfg.samples) if cfg.override_samples else 0
        view_layer_name = depsgraph.view_layer_eval.name if hasattr(depsgraph, "view_layer_eval") else ""
        reuse_loaded = bool(getattr(self, "is_animation", False) and _RUNTIME.snapshot_frames_rendered > 0)

        job = {
            "cmd": "render",
            "blend_path": str(snap_blend),
            "snapshot_id": snap_id,
            "reuse_loaded": reuse_loaded,
            "scene_name": scene.name,
            "view_layer_name": view_layer_name,
            "use_single_layer": bool(scene.render.use_single_layer),
            "frame": int(scene.frame_current),
            "subframe": float(scene.frame_subframe),
            "res_x": size_x,
            "res_y": size_y,
            "backend": cfg.backend,
            "use_denoising": bool(cfg.use_denoising),
            "denoiser": cfg.denoiser,
            "samples": samples,
            "use_cpu": bool(cfg.use_cpu_hybrid),
            "out_exr": str(out_exr),
        }

        try:
            if keep_warm:
                res_meta = self._render_via_daemon(nvgpu_cli, job)
            else:
                res_meta = self._render_once(nvgpu_cli, job)
            if res_meta is None:
                return

            _RUNTIME.snapshot_frames_rendered += 1
            gpu_used = res_meta.get("gpu", cfg.backend)
            _RUNTIME.last_gpu_summary = gpu_used
            render_s = res_meta.get("render_s", 0.0)
            self.update_stats("NVGPU eGPU", f"Finished on {gpu_used} in {render_s:.2f}s — loading HDR passes...")
            self.update_progress(0.99)

            result = self.begin_result(0, 0, size_x, size_y)
            try:
                result.load_from_file(str(out_exr))
            except RuntimeError:
                result.layers[0].load_from_file(str(out_exr))
            self.end_result(result)
            self.update_progress(1.0)
        except Exception as exc:
            print(f"[nvgpu-addon] ERROR: {exc}", flush=True)
            self.error_set(f"NVGPU eGPU render failed: {exc}")
        finally:
            out_exr.unlink(missing_ok=True)
            if own_snap:
                _RUNTIME.cleanup_snapshot()

    def _render_via_daemon(self, nvgpu_cli: str, job: dict) -> dict | None:
        info = _RUNTIME.ensure_worker(
            nvgpu_cli,
            report_cb=lambda msg: self.update_stats("NVGPU eGPU", msg),
        )
        req = dict(job)
        req["token"] = info["token"]

        with socket.create_connection(("127.0.0.1", int(info["port"])), timeout=10.0) as sock:
            sock.sendall((json.dumps(req, separators=(",", ":")) + "\n").encode("utf-8"))
            sock.settimeout(0.25)
            buf = b""
            while True:
                if self.test_break():
                    self.update_stats("NVGPU eGPU", "Cancelling eGPU render...")
                    _RUNTIME.abort_current_worker()
                    return None
                try:
                    chunk = sock.recv(65536)
                except socket.timeout:
                    continue
                if not chunk:
                    raise RuntimeError("eGPU worker connection closed before render finished")
                buf += chunk
                while b"\n" in buf:
                    raw_line, buf = buf.split(b"\n", 1)
                    if not raw_line.strip():
                        continue
                    msg = json.loads(raw_line.decode("utf-8"))
                    mtype = msg.get("type")
                    if mtype == "progress":
                        st = msg.get("status")
                        if st:
                            self.update_stats("NVGPU eGPU", st)
                        frac = msg.get("frac")
                        if isinstance(frac, (int, float)):
                            self.update_progress(float(frac))
                    elif mtype == "done":
                        return msg
                    elif mtype == "error":
                        raise RuntimeError(msg.get("error", "Unknown eGPU worker error"))

    def _render_once(self, nvgpu_cli: str, job: dict) -> dict | None:
        worker_py = Path(__file__).resolve().parent / "worker.py"
        job_dir = Path(job["out_exr"]).parent
        job_file = job_dir / "job_once.json"
        resp_file = job_dir / "resp_once.json"
        one_job = dict(job)
        one_job["resp_file"] = str(resp_file)
        job_file.write_text(json.dumps(one_job), encoding="utf-8")

        self.update_stats("NVGPU eGPU", f"Launching one-shot {job['backend']} render via nvgpu...")
        proc = subprocess.Popen(
            [
                nvgpu_cli,
                "blender",
                "-b",
                "--factory-startup",
                "--python",
                f"Z:{worker_py}",
                "--",
                "--once",
                f"Z:{job_file}",
            ],
            cwd=str(job_dir),
            env=_RUNTIME._build_env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        out_lines: list[str] = []
        while proc.poll() is None:
            if self.test_break():
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except OSError:
                    proc.terminate()
                return None
            time.sleep(0.15)
        rem = proc.stdout.read() if proc.stdout else ""
        if rem:
            out_lines.extend(rem.splitlines())
        if proc.returncode != 0 or not resp_file.is_file():
            tail = "\n".join(out_lines[-25:])
            raise RuntimeError(f"One-shot eGPU worker failed (rc={proc.returncode}):\n{tail}")
        return json.loads(resp_file.read_text(encoding="utf-8"))


class NVGPU_OT_render_on_egpu(bpy.types.Operator):
    """Switch scene to NVGPU eGPU (or keep it) and start an eGPU F12 render"""

    bl_idname = "nvgpu.render_now"
    bl_label = "Render Image on NVIDIA eGPU"

    animation: BoolProperty(name="Animation", default=False)

    def execute(self, context: bpy.types.Context) -> set[str]:
        scene = context.scene
        prev_engine = scene.render.engine
        if prev_engine != ENGINE_ID:
            if "EEVEE" in prev_engine:
                scene.nvgpu.backend = "EEVEE"
            scene.render.engine = ENGINE_ID
        if bpy.app.background:
            bpy.ops.render.render(animation=self.animation, write_still=not self.animation)
        else:
            bpy.ops.render.render("INVOKE_DEFAULT", animation=self.animation)
        return {"FINISHED"}


class NVGPU_OT_stop_runtime(bpy.types.Operator):
    """Cleanly stop the warm eGPU worker and halt nv-vm so the eGPU returns to Idle"""

    bl_idname = "nvgpu.stop_runtime"
    bl_label = "Stop eGPU Worker & VM"

    def execute(self, context: bpy.types.Context) -> set[str]:
        cli, _ = _get_prefs()
        _RUNTIME.stop_all(nvgpu_cli=cli, force_stop_vm=True)
        self.report({"INFO"}, "NVGPU eGPU worker and nv-vm stopped cleanly.")
        return {"FINISHED"}


class RENDER_PT_nvgpu_settings(bpy.types.Panel):
    bl_label = "NVGPU eGPU Acceleration"
    bl_space_type = "PROPERTIES"
    bl_region_type = "WINDOW"
    bl_context = "render"
    COMPAT_ENGINES = {ENGINE_ID, "CYCLES", "BLENDER_EEVEE", "BLENDER_EEVEE_NEXT"}

    @classmethod
    def poll(cls, context: bpy.types.Context) -> bool:
        return context.scene is not None and context.engine in cls.COMPAT_ENGINES

    def draw(self, context: bpy.types.Context) -> None:
        layout = self.layout
        scene = context.scene
        cfg = scene.nvgpu

        layout.use_property_split = True
        layout.use_property_decorate = False

        layout.prop(cfg, "backend")
        if cfg.backend in {"OPTIX", "CUDA"}:
            layout.prop(cfg, "use_denoising")
            if cfg.use_denoising:
                layout.prop(cfg, "denoiser")

        layout.prop(cfg, "override_samples")
        if cfg.override_samples:
            layout.prop(cfg, "samples")

        if _RUNTIME.last_gpu_summary:
            box = layout.box()
            box.label(text=f"Active eGPU: {_RUNTIME.last_gpu_summary}", icon="PREFERENCES")

        col = layout.column(align=True)
        if context.engine != ENGINE_ID:
            op = col.operator("nvgpu.render_now", text="Switch & Render Image on eGPU", icon="RENDER_STILL")
            op.animation = False
        else:
            op = col.operator("nvgpu.render_now", text="Render Image on eGPU (F12)", icon="RENDER_STILL")
            op.animation = False
            op_a = col.operator("nvgpu.render_now", text="Render Animation on eGPU", icon="RENDER_ANIMATION")
            op_a.animation = True
        layout.operator("nvgpu.stop_runtime", icon="CANCEL")


def _draw_top_render_menu(self, context: bpy.types.Context) -> None:
    layout = self.layout
    layout.separator()
    op = layout.operator("nvgpu.render_now", text="Render Image on NVIDIA eGPU", icon="RENDER_STILL")
    op.animation = False
    op_a = layout.operator("nvgpu.render_now", text="Render Animation on NVIDIA eGPU", icon="RENDER_ANIMATION")
    op_a.animation = True


def _compatible_panels() -> list[type]:
    panels = []
    for panel in bpy.types.Panel.__subclasses__():
        compat = getattr(panel, "COMPAT_ENGINES", None)
        if compat is None:
            continue
        name = panel.__name__
        # Keep standard Material/Light/Camera/World/Output/ViewLayer panels visible under NVGPU_EGPU
        if "CYCLES" in compat and not name.startswith("CYCLES_RENDER_PT_performance"):
            panels.append(panel)
        elif "BLENDER_RENDER" in compat:
            panels.append(panel)
    return panels


_CLASSES = (
    NVGPUAddonPreferences,
    NVGPUSceneSettings,
    NVGPURenderEngine,
    NVGPU_OT_render_on_egpu,
    NVGPU_OT_stop_runtime,
    RENDER_PT_nvgpu_settings,
)


def register() -> None:
    for cls in _CLASSES:
        bpy.utils.register_class(cls)
    bpy.types.Scene.nvgpu = PointerProperty(type=NVGPUSceneSettings)

    for panel in _compatible_panels():
        panel.COMPAT_ENGINES.add(ENGINE_ID)

    if _on_render_init not in bpy.app.handlers.render_init:
        bpy.app.handlers.render_init.append(_on_render_init)
    if _on_render_done not in bpy.app.handlers.render_complete:
        bpy.app.handlers.render_complete.append(_on_render_done)
    if _on_render_done not in bpy.app.handlers.render_cancel:
        bpy.app.handlers.render_cancel.append(_on_render_done)

    if hasattr(bpy.types, "TOPBAR_MT_render"):
        bpy.types.TOPBAR_MT_render.append(_draw_top_render_menu)


def unregister() -> None:
    if hasattr(bpy.types, "TOPBAR_MT_render"):
        try:
            bpy.types.TOPBAR_MT_render.remove(_draw_top_render_menu)
        except ValueError:
            pass

    for hlist, fn in (
        (bpy.app.handlers.render_init, _on_render_init),
        (bpy.app.handlers.render_complete, _on_render_done),
        (bpy.app.handlers.render_cancel, _on_render_done),
    ):
        if fn in hlist:
            hlist.remove(fn)

    for panel in _compatible_panels():
        panel.COMPAT_ENGINES.discard(ENGINE_ID)

    if hasattr(bpy.types.Scene, "nvgpu"):
        del bpy.types.Scene.nvgpu

    _RUNTIME.stop_all()

    for cls in reversed(_CLASSES):
        bpy.utils.unregister_class(cls)
