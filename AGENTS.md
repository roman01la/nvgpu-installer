# AGENTS.md — nvgpu-installer

Self-contained macOS `.pkg` installer (`build_pkg.sh`), unified `/usr/local/bin/nvgpu` CLI, `nvgpu-clang-cuda` compiler wrapper, firmware/VM fetcher (`nvgpu_firmware.py`), safe session supervisor (`nvgpu_session.py`), and **NVGPU Monitor** menu-bar app (`menubar/NVGPUMonitor.swift`).

## Repository Layout

| Path | Description |
| --- | --- |
| `build_pkg.sh` | Stages artifacts read-only from `../nvgpu-apple-kext`, `../nvidia-linux-icd`, and `../win-stack`, verifies zero Homebrew/`/Users/` dylib links and `nv-vm` Hypervisor entitlement, and builds `dist/NVGPU-macOS-*.pkg`. |
| `scripts/nvgpu` | Unified CLI (`doctor`, `setup`, `status`, `detect-steam`, `run`, `compute`, `python`, `uv`, `sh`, `comfyui`, `jupyter`, `vllm`, `llama`, `cuda-env`, `uninstall`). |
| `scripts/nvgpu_session.py` | Enforces exclusive GPU ownership (`nv-vm` vs `nvgpu-brokerd`) and verified `SIGTERM` GSP halt on exit. |
| `scripts/nvgpu_firmware.py` | Downloads/verifies official NVIDIA `620.85.02` ARM64 driver, extracts GSP firmware, and builds/relinks `initrd_vkd.cpio`. |
| `scripts/nvgpu-clang-cuda`, `scripts/nvgpu_llama_plan.py` | Native macOS `arm64` Clang CUDA 13 (`sm_120a`) compiler wrapper and GGUF VRAM/KV-cache hybrid `CUDA0 + MTL0` planner. |
| `menubar/NVGPUMonitor.swift` | Native macOS menu-bar app (first-run setup, Steam/game launcher, live MetalFX/CAS/Mac-FG/HUD controls, sleep guard, hotplug watcher, auto-updater). |
| `pkg/` | `Distribution.xml`, installer HTML pages, license notice, and `preinstall`/`postinstall` scripts. |

## Safety & Packaging Rules

- **Never bundle proprietary NVIDIA blobs** in the default public `.pkg` (`./build_pkg.sh`); only `--include-local-proprietary` may include local firmware/initrd for private testing.
- **Keep macOS 15.x KPI 24.0 guardrails** in `pkg/Distribution.xml` and `pkg/kext_scripts/preinstall`.
- **Never `kill -9` `nv-vm` or `nvgpu-brokerd`** in `scripts/nvgpu`, `scripts/nvgpu_session.py`, or `menubar/NVGPUMonitor.swift`.
- **Verify scripts before packaging:** `bash -n scripts/nvgpu`, `sh -n pkg/runtime_scripts/postinstall`, and `python3 -m py_compile scripts/*.py`.

## Documentation Website (`../nvgpu-docs`)

Keep the public documentation website (`../nvgpu-docs`, deployed to `https://nvgpu.romanliutikov.com`) up to date whenever changes in this repo affect installation steps, macOS/SIP requirements, supported GPUs, `NVGPU Monitor` controls/behavior, `nvgpu` CLI commands/options, `settings.conf`, uninstall/recovery steps, or troubleshooting.

- **Style rules:** No buzzwords or marketing copy. Keep instructions plain and approachable for non-technical users, and place deeper technical details in the dedicated reference/architecture pages (`docs/guide/*`, `docs/gaming/index.md`, `docs/compute/index.md`, `docs/reference/cli.md`, `docs/reference/troubleshooting.md`).
- **Build & deploy after doc updates:**
  ```bash
  cd ../nvgpu-docs && npm run build && npm run deploy
  ```
