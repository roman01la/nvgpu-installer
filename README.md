# NVGPU for macOS — Installable Driver Package (RTX 50-Series Blackwell eGPU)

Self-contained macOS `.pkg` installer, unified `nvgpu` CLI, zero-dependency NVIDIA 620.85.02 firmware + Linux VM overlay fetcher, and **NVGPU Monitor** menu-bar app (zero-Terminal launcher with auto-detected Wine Steam wrappers & installed games, automatic IOKit sleep protection, and live MetalFX / Laptop Frame Generation / HUD controls) for external NVIDIA Blackwell PCIe GPUs over USB4/Thunderbolt on Apple Silicon.

## Supported Hardware & macOS Version
- **Mac:** Apple Silicon (`arm64`)
- **macOS:** **macOS 15.x (Sequoia, KPI 24.0)** — enforced by the `.pkg` installer and `preinstall` check so a mismatched kext can never break boot on a major macOS upgrade.
- **GPU:** NVIDIA **GeForce RTX 50-series & RTX PRO Blackwell (GB20x)** in a USB4/Thunderbolt PCIe enclosure:
  - **RTX 5070 (GB205, `0x2f04`)** — silicon-verified
  - **GeForce RTX 50-series PCI IDs:** RTX 5090 (`0x2b85`), RTX 5090 D (`0x2b87`), RTX 5080 (`0x2c02`), RTX 5070 Ti (`0x2c05`), RTX 5060 Ti (`0x2d04`), RTX 5060 (`0x2d05`), RTX 5050 (`0x2d83`)
  - **RTX PRO Blackwell Workstation PCI IDs:** RTX PRO 6000 (`0x2bb1`), RTX PRO 6000 Max-Q (`0x2bb4`), RTX PRO 5000 (`0x2bb3`), RTX PRO 4500 (`0x2c31`), RTX PRO 4000 (`0x2c34`), RTX PRO 2000 (`0x2d30`) *(see [patches/rtx50_series_generalize.md](patches/rtx50_series_generalize.md))*

---

## Quick Start (Zero Terminal After SIP Setup)

### Step 1: Lower Boot Security & Allow Self-Signed Kexts (One-Time, Recovery OS)
Because `NVGPUDirect.kext` is an ad-hoc / self-signed `arm64e` kernel extension, disable SIP's kext-signing check once in Recovery OS (1TR) — **keeping the rest of SIP enabled**:

1. Shut down your Mac completely.
2. Press and **hold the Power button** until *"Loading startup options"* appears.
3. Click **Options → Continue** and authenticate.
4. Open **Utilities → Startup Security Utility**:
   - Select your macOS disk → **Security Policy…**
   - Choose **Reduced Security**
   - Check **"Allow user management of kernel extensions from identified developers"** → **OK**.
5. Open **Utilities → Terminal** and run:
   ```bash
   csrutil enable --without kext
   ```
   *(Keeps SIP Filesystem, Signed System Volume, `task_for_pid`/Debugging, DTrace, and NVRAM protections enabled while allowing self-signed kexts; full `csrutil disable` is also supported.)*
6. Reboot into macOS.

### Step 2: Double-Click the `.pkg`
- Public clean package: `NVGPU-macOS-1.3.0-macOS15-arm64.pkg`
- Local full package: `NVGPU-macOS-1.3.0-macOS15-arm64-full.pkg` (includes GSP firmware + prebuilt `initrd_vkd.cpio`)
- **NVGPU Monitor** launches automatically in your menu bar when installation finishes and **automatically runs initial NVIDIA 620.85.02 runtime & GSP firmware setup** in the background on first launch.
- **First-time install or kext version upgrade (e.g., `v1.2.x → v1.3.0`):** Open **System Settings → Privacy & Security**, click **Allow** (so macOS rebuilds the Auxiliary Kernel Collection), and **Restart** when prompted — or click **Approve in System Settings…** directly from **NVGPU Monitor**. If `NVGPUDirect.kext` v1.3.0 is already loaded, neither approval nor reboot is needed.

### Step 3: Play Directly from the Menu Bar
- Wait for **NVGPU Monitor**'s automatic first-run NVIDIA runtime setup to show `Runtime: Ready` (or re-run manually anytime via **Install / Update NVIDIA Runtime & Firmware…**).
- Built-in **Automatic Updates** (background GitHub Release download + SHA-256 verification while idle, with cached VM overlay relinking so upgrades don't re-download NVIDIA's `.run`) and manual **Check for Updates…** keep the stack current from the menu bar.
- Click **Launch Steam on eGPU** or pick an installed game directly from **Launch Game on eGPU ▸**.
  - Auto-detects Windows Wine Steam wrappers (`Sikarugir`, `Kegworks`, `Games`, `Wineskin` in `~/Applications` and `/Applications`), skipping native macOS `/Applications/Steam.app`, or choose a custom wrapper via **Steam Installation ▸ Choose Steam / Wine Wrapper (.app)…**. Automatically applies the bundled non-destructive **CrossOver 26 + Proton Wine 11.0 overlay** (native `arm64` `wineserver`, `WINEMSYNC_QLIMIT=1024`, zero-syscall MSync wakeups & zero-RPC IOCP polls, user-space 1 GHz `RDTSC` QPC, 128 B `futex_queue` + zero-lock `SRWLOCK` wakes, per-thread heap magazine, cached `.mrdata` exception table, 60s threadpool timeout, and `win32u`/`kernelbase` rawinput & TZ caches) when a Sikarugir Wine 11.0 wrapper is detected.
  - Also includes **Run Windows .exe on eGPU…**, **Run Diagnostics…**, **Open eGPU Log**, and **Uninstall / Rollback NVGPU…** — all native macOS UI with no Terminal windows.

---

## Live Menu-Bar Controls (`~/.config/nvgpu/settings.conf`, hot-reloaded in ~500 ms)
- **MetalFX Upscaling:** `Automatic (Sub-Native → Retina)` / `Only When DLSS Upscaling Is On` / `Always 2× Supersample` / `Off`, plus **CAS Sharpening** (`Auto`, `0.25`, `0.45`, `0.70`, `Off`).
- **Laptop Frame Generation:** `Automatic (Non-DLSS-FG Games)` / `Always On (Force 2× When DLSS-FG Off)` / `Off`.
- **Performance Overlay (HUD):** `Off` / `Top-Left` / `Top-Right` / `Bottom-Left` / `Bottom-Right`.
- **Automatic & Manual Self-Updates (`auto_update=on|off`):** Background GitHub Releases update checker + Apple CryptoKit SHA-256 verification while idle (plus manual **Check for Updates…**), paired with cached VM overlay relinking (`nvgpu_firmware.py --relink-vm`) so `.pkg` upgrades update `/bin/nvidia-vkd` in `<0.2s` without re-downloading NVIDIA's `.run`.
- **Safe Sleep, Hotplug & Crash-Loop Protection:** **Outline GPU** = idle & safe to sleep/unplug; **Filled GPU with bolt** = `nv-vm` or `nvgpu-brokerd` active (do not hot-unplug); **Warning triangle** = pending kext reboot or session error (click **What Went Wrong…**); **Dimmed GPU** = no eGPU attached. Uses zero-polling `IOServiceAddMatchingNotification` hotplug watchers, open-menu-only live GPU telemetry (`% · °C · W · MHz · VRAM`), active `"In use by …"` app attribution before safe stop, a `kern.bootsessionuuid` panic-loop circuit breaker, `SMAppService` Launch at Login, and `IORegisterForSystemPower` sleep interception.

*(Explicit startup environment variables like `NVGPU_METALFX_UPSCALE`, `NVGPU_METALFX_CAS`/`NVGPU_CAS_SHARPEN`, `NVGPU_MAC_FG`, and `NV_HUD` override the menu-bar setting for that launch.)*

---

## Compute & CUDA 13 Usage (PyTorch / Triton / ComfyUI / vLLM / Bare-Metal)
```bash
# One-time persistent ext4 compute runtime setup (uv, zig C compiler, Python 3.12, PyTorch CUDA 13, Triton)
nvgpu compute init

# Run PyTorch / Triton / Python in your current macOS working directory (virtio-fs zero-copy path parity)
nvgpu python -c "import torch; print(torch.cuda.get_device_name(0), torch.__version__)"
nvgpu uv pip install jupyterlab
nvgpu jupyter          # forwards http://127.0.0.1:8888
nvgpu comfyui          # forwards http://127.0.0.1:8188
nvgpu vllm serve ...   # forwards http://127.0.0.1:8000
nvgpu sh               # interactive Linux CUDA 13 shell

# Persistent warm Compute VM (sub-10 ms exec + serves universal libcuda.dylib on /tmp/nvk_vkd.sock)
nvgpu compute start --ram-mb 8192 --port 8188:8188
nvgpu compute status
nvgpu compute stop

# Native macOS CUDA 13 environment exports (Pillar 3 universal libcuda.dylib or Pillar 2 bare-metal libcudart/cuBLAS)
eval "$(nvgpu cuda-env)"
eval "$(nvgpu cuda-env --bare-metal)"
nvgpu llama -m model.gguf -ngl 99
```

## VideoToolbox (`NVENC`/`NVDEC`), External Monitor Scanout & HDMI/DP Audio
```bash
# Hardware H.264 / HEVC (8-bit & 10-bit Main10) decode + encode on Blackwell via VideoToolbox
nvgpu video ffmpeg -hwaccel videotoolbox -i input.mp4 -c:v hevc_videotoolbox -b:v 8M output.mp4

# Probe physical HDMI/DP outputs or extend macOS desktop onto an eGPU-attached monitor (up to 4K60 / 144 Hz+)
nvgpu desktop --list
nvgpu desktop                  # extend macOS desktop (--only, --left, --mode WxH@Hz, --hw-cursor)
nvgpu clean-displays           # inspect / clean (--forget) stale ColorSync virtual-display entries

# 48 kHz stereo PCM CoreAudio output over DisplayPort / HDMI (NVGPUHDADriver + NVGPUAudio.driver)
nvgpu sound status
nvgpu sound on
nvgpu sound off
```

## Optional Gaming & System CLI Usage
```bash
nvgpu doctor
nvgpu detect-steam
nvgpu status
nvgpu run --steam
nvgpu run --steam-app 1643320
nvgpu run --wine /path/to/game.exe
nvgpu run -- ./my_cuda_app
sudo nvgpu uninstall
```

## Maintainer: Building the `.pkg`
```bash
# Public clean redistributable .pkg (zero proprietary NVIDIA binaries)
./build_pkg.sh
# Output: dist/NVGPU-macOS-1.3.0-macOS15-arm64.pkg

# Local full .pkg (includes GSP firmware + prebuilt initrd_vkd.cpio)
./build_pkg.sh --include-local-proprietary
# Output: dist/NVGPU-macOS-1.3.0-macOS15-arm64-full.pkg
```

---

## Related Repositories (Four-Repo NVGPU Stack)
- **[`nvgpu-apple-kext`](https://github.com/roman01la/nvgpu-apple-kext)** — `NVGPUDirect.kext` (`arm64e`), GSP-RM firmware/compute runtime, bare-metal CUDA 13 (`libcudart` / `libcublas` / `cuBLASLt`), and `nvgpu-brokerd`.
- **[`nvidia-linux-icd`](https://github.com/roman01la/nvidia-linux-icd)** — Hypervisor.framework ARM64 Linux micro-VM (`nv-vm`) running official NVIDIA `620.85.02` ARM64 Vulkan + native ARM64 VKD3D-Proton 3.2 + Linux CUDA 13 / PyTorch compute mode + universal `libcuda.dylib`.
- **[`win-stack`](https://github.com/roman01la/win-stack)** — Non-destructive Wine/Sikarugir launchers, `d3d12-vm-proxy`, `vk-arm64-thunk`, `hags-shim`, Authenticode `nvngx`, and `nvcuda` shim.
- **`nvgpu-installer`** *(this repo)* — Self-contained macOS `.pkg` installer, `nvgpu` CLI, and zero-Terminal **NVGPU Monitor** menu-bar app.
