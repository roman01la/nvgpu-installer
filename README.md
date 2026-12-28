# NVGPU for macOS — Installable Driver Package (RTX 50-Series Blackwell eGPU)

Self-contained macOS `.pkg` installer, unified `nvgpu` CLI, zero-dependency GSP firmware fetcher, and **NVGPU Monitor** menu-bar app (with automatic IOKit sleep protection) for external NVIDIA Blackwell PCIe GPUs over USB4/Thunderbolt on Apple Silicon.

## Supported Hardware & macOS Version
- **Mac:** Apple Silicon (`arm64`)
- **macOS:** **macOS 15.x (Sequoia, KPI 24.0)** — enforced by the `.pkg` installer and `preinstall` check so a mismatched kext can never break boot on a major macOS upgrade.
- **GPU:** NVIDIA GeForce **RTX 50-series (Blackwell GB20x)** in a USB4/Thunderbolt PCIe enclosure:
  - **RTX 5070 (GB205, `0x2f04`)** — silicon-verified
  - PCI IDs staged for **RTX 5090 (`0x2b85`), RTX 5090 D (`0x2b87`), RTX 5080 (`0x2c02`), RTX 5070 Ti (`0x2c05`), RTX 5060 Ti (`0x2d04`), RTX 5060 (`0x2d05`)** *(see [patches/rtx50_series_generalize.md](patches/rtx50_series_generalize.md) for the matching userspace runtime generalization)*

---

## Quick Start (3 Steps)

### Step 1: Lower Boot Security & Disable SIP (One-Time, Recovery OS)
Because `NVGPUDirect.kext` is an ad-hoc signed `arm64e` kernel extension, Apple Silicon requires disabling SIP once in Recovery OS (1TR):

1. Shut down your Mac completely.
2. Press and **hold the Power button** until *"Loading startup options"* appears.
3. Click **Options → Continue** and authenticate.
4. Open **Utilities → Startup Security Utility**:
   - Select your macOS disk → **Security Policy…**
   - Choose **Reduced Security**
   - Check **"Allow user management of kernel extensions from identified developers"** → **OK**.
5. Open **Utilities → Terminal** and run:
   ```bash
   csrutil disable
   ```
6. Reboot into macOS.

### Step 2: Install `NVGPU-macOS-1.2.4-macOS15-arm64.pkg` & Reboot
1. Double-click `NVGPU-macOS-1.2.4-macOS15-arm64.pkg` and complete the installer.
   - If macOS shows *System Software Blocked*, open **System Settings → Privacy & Security** and click **Allow**.
2. Reboot once so Apple Silicon activates the updated Auxiliary Kernel Collection (AuxKC).

### Step 3: Fetch NVIDIA GSP Firmware & Verify
Plug in your eGPU, open Terminal, and run:
```bash
sudo nvgpu setup
nvgpu doctor
open "/Applications/NVGPU Monitor.app"
```
`nvgpu setup` downloads the official NVIDIA Linux driver & `open-gpu-kernel-modules` bindata directly from NVIDIA/GitHub and extracts the 8 required Blackwell GSP firmware blobs into `/Library/Application Support/NVGPU/firmware/` using the bundled `libzstd.1.dylib` (**no Homebrew, Xcode, Rust, or Meson required**).

---

## Daily Usage
```bash
# Native macOS Vulkan / compute apps
nvgpu run -- ./my_vulkan_app

# Steam / Windows DX11 & DX12 games (via Sikarugir Steam.app)
nvgpu run --steam
nvgpu run --steam-app 1643320

# Check GPU & broker status
nvgpu status
nvgpu doctor
```

Keep **NVGPU Monitor** running in your menu bar (enable *Launch at Login* from its menu):
- **Green dot (`eGPU Ready`)** — Safe to sleep or unplug the USB4 cable.
- **Orange dot (`eGPU Active`)** — `nvgpu-brokerd` is running; do **not** hot-unplug or `kill -9`.
- **Automatic Sleep Protection** — Intercepts macOS sleep via `IORegisterForSystemPower` and sends a DART-safe `SIGTERM` to halt GSP cleanly before allowing sleep.

---

## Easy Rollback & Uninstall
- **One command:** `sudo nvgpu uninstall` (or double-click `/Library/Application Support/NVGPU/Uninstall NVGPU.command`), then reboot.
- **Emergency boot recovery** (if a kext change ever prevents booting):
  Boot into **Recovery OS → Terminal** and run Apple's built-in panic medic:
  ```bash
  kmutil trigger-panic-medic --volume-root "/Volumes/Macintosh HD"
  ```
- **Restore Full Security:** Recovery OS → Terminal → `csrutil enable` → Startup Security Utility → **Full Security**.

---

## Maintainer: Building the `.pkg`
```bash
./build_pkg.sh
# Output: dist/NVGPU-macOS-1.2.4-macOS15-arm64.pkg
```
By default, `build_pkg.sh` excludes proprietary NVIDIA files (`firmware/*.bin`, `_nvngx.dll`, `nvngx.dll`, `ptxas.exe`). Pass `--include-local-proprietary` for a private local-only `.pkg`.
