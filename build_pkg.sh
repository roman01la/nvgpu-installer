#!/usr/bin/env bash
# Build a self-contained, zero-Homebrew macOS .pkg installer for NVGPU (RTX 50-Series Blackwell eGPU).
# Reads compiled artifacts strictly read-only from nvgpu-apple-kext, nvidia-linux-icd, and win-stack.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH_DIR="$(cd "$ROOT/.." && pwd)"

NVGPU_REPO="${NVGPU_REPO:-$SCRATCH_DIR/nvgpu-apple-kext}"
NVLINUX_REPO="${NVLINUX_REPO:-$SCRATCH_DIR/nvidia-linux-icd}"
WINSTACK_REPO="${WINSTACK_REPO:-$SCRATCH_DIR/win-stack}"

VERSION="${NVGPU_PKG_VERSION:-1.3.0}"
OUT_DIR="$ROOT/dist"

INCLUDE_PROPRIETARY=0
for arg in "$@"; do
    case "$arg" in
        --include-local-proprietary) INCLUDE_PROPRIETARY=1 ;;
        -h|--help)
            echo "Usage: $0 [--include-local-proprietary]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

if [[ "$INCLUDE_PROPRIETARY" == "1" ]]; then
    OUT_PKG="$OUT_DIR/NVGPU-macOS-${VERSION}-macOS15-arm64-full.pkg"
else
    OUT_PKG="$OUT_DIR/NVGPU-macOS-${VERSION}-macOS15-arm64.pkg"
fi

# Verify all required source artifacts exist before staging
KEXT_SRC="$NVGPU_REPO/build/NVGPUDirect.kext"
LIBNVGPUDIRECT="$NVGPU_REPO/build/libnvgpudirect.dylib"
NVGPU_CTL="$NVGPU_REPO/build/nvgpu-ctl"
LIBNVGPU_COMPUTE="$NVGPU_REPO/compute/build/libnvgpu_compute.dylib"
BROKERD="$NVGPU_REPO/compute/build/nvgpu-brokerd"
NVGPU_DESKTOP="$NVGPU_REPO/compute/build/nvgpu-desktop"
NVGPU_OLD_DISPLAYS="$NVGPU_REPO/compute/build/nvgpu-old-displays"
NVGPU_AUDIOD="$NVGPU_REPO/compute/build/nvgpu-audiod"
NVGPU_AUDIO_HAL="$NVGPU_REPO/compute/build/NVGPUAudio.driver"
LIBCUDART="$NVGPU_REPO/compute/build/cuda/libcudart.dylib"
LIBCUBLAS="$NVGPU_REPO/compute/build/cuda/libcublas.dylib"
LIBCUBLASLT="$NVGPU_REPO/compute/build/cuda/libcublasLt.dylib"

NV_VM_BIN="$NVLINUX_REPO/build/nv-vm"
NVGPU_EXEC_BIN="$NVLINUX_REPO/build/nvgpu-exec"
NVGPU_GUESTD_BIN="$NVLINUX_REPO/build/nvgpu-guestd"
NVIDIA_VKD_BIN="$NVLINUX_REPO/build/nvidia-vkd"
LIBCUDA_UNIVERSAL="$NVLINUX_REPO/build/libcuda.dylib"
LIBVIDEOTOOLBOX_UNIVERSAL="$NVLINUX_REPO/build/libnvgpu_videotoolbox.dylib"
LIBNVENC_UNIVERSAL="$NVLINUX_REPO/build/libnvidia-encode.dylib"
LIBNVCUVID_UNIVERSAL="$NVLINUX_REPO/build/libnvcuvid.dylib"
COMPUTE_BOOTSTRAP="$NVLINUX_REPO/vm/compute_bootstrap.py"
NV_VM_DTB="$NVLINUX_REPO/build/nv_vm_vkd.dtb"
NV_VM_KERNEL="$NVLINUX_REPO/linux-guest/kernel/Image"
NV_VM_ROOTFS="$NVLINUX_REPO/linux-guest/rootfs"
NV_VM_MODULES="$NVLINUX_REPO/linux-guest/modules"

DLL_SRC="$WINSTACK_REPO/d3d12-vm-dlls"
THUNK_DYLIB="$WINSTACK_REPO/vk-arm64-thunk/build/libvulkan_nouveau_thunk.dylib"
HAGS_DYLIB="$WINSTACK_REPO/hags-shim/build/libwine_hags_shim.dylib"
CX26_SRC="$WINSTACK_REPO/wine-cx26-opt"

ZSTD_ARM64="${ZSTD_ARM64:-/opt/homebrew/opt/zstd/lib/libzstd.1.dylib}"
ZSTD_X64="${ZSTD_X64:-/usr/local/opt/zstd/lib/libzstd.1.dylib}"

for req in \
    "$LIBNVGPUDIRECT" "$NVGPU_CTL" "$LIBNVGPU_COMPUTE" "$BROKERD" \
    "$NVGPU_DESKTOP" "$NVGPU_OLD_DISPLAYS" "$NVGPU_AUDIOD" "$NVGPU_AUDIO_HAL/Contents/MacOS/NVGPUAudio" \
    "$LIBCUDART" "$LIBCUBLAS" "$LIBCUBLASLT" \
    "$NV_VM_BIN" "$NVGPU_EXEC_BIN" "$NVGPU_GUESTD_BIN" "$NVIDIA_VKD_BIN" "$LIBCUDA_UNIVERSAL" \
    "$LIBVIDEOTOOLBOX_UNIVERSAL" "$LIBNVENC_UNIVERSAL" "$LIBNVCUVID_UNIVERSAL" "$COMPUTE_BOOTSTRAP" \
    "$NV_VM_DTB" "$NV_VM_KERNEL" \
    "$THUNK_DYLIB" "$HAGS_DYLIB" \
    "$CX26_SRC/bin/wineserver" \
    "$CX26_SRC/lib/wine/x86_64-unix/wine" \
    "$CX26_SRC/lib/wine/x86_64-unix/ntdll.so" \
    "$CX26_SRC/lib/wine/x86_64-windows/ntdll.dll" \
    "$CX26_SRC/lib/wine/i386-windows/ntdll.dll" \
    "$ZSTD_ARM64" "$ZSTD_X64"; do
    if [[ ! -f "$req" ]]; then
        echo "ERROR: Missing required build artifact: $req" >&2
        exit 1
    fi
done
for req_dir in "$KEXT_SRC" "$NV_VM_ROOTFS" "$NV_VM_MODULES" "$DLL_SRC"; do
    if [[ ! -d "$req_dir" ]]; then
        echo "ERROR: Missing required directory: $req_dir" >&2
        exit 1
    fi
done

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/nvgpu_pkg_stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

PKG_FLAVOR="clean"
[[ "$INCLUDE_PROPRIETARY" == "1" ]] && PKG_FLAVOR="local-full"
echo "==> Staging NVGPU macOS Installer v${VERSION} (${PKG_FLAVOR}) -> $OUT_PKG"
mkdir -p "$OUT_DIR" \
    "$STAGE/kext_root/Library/Extensions" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/bin" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/lib" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/vm" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/firmware" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/share" \
    "$STAGE/runtime_root/usr/local/bin" \
    "$STAGE/menubar_root/Applications/NVGPU Monitor.app/Contents/MacOS" \
    "$STAGE/menubar_root/Applications/NVGPU Monitor.app/Contents/Resources" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-dlls/x86_64-windows" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-dlls/i386-windows" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-dlls/x86_64-unix" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-cx26-opt/bin" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-cx26-opt/lib/wine/x86_64-unix" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-cx26-opt/lib/wine/x86_64-windows" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-cx26-opt/lib/wine/i386-windows" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/lib" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/share" \
    "$STAGE/components" \
    "$STAGE/kext_scripts" \
    "$STAGE/runtime_scripts" \
    "$STAGE/menubar_scripts"

# 1. Stage NVGPUDirect.kext (copy-only; patch staged Info.plist with RTX 50-series & RTX PRO Blackwell PCI IDs)
echo "==> Staging NVGPUDirect.kext (RTX 50-series & RTX PRO Blackwell PCI match table)"
cp -R "$KEXT_SRC" "$STAGE/kext_root/Library/Extensions/NVGPUDirect.kext"
STAGED_KEXT="$STAGE/kext_root/Library/Extensions/NVGPUDirect.kext"
STAGED_PLIST="$STAGED_KEXT/Contents/Info.plist"
/usr/libexec/PlistBuddy -c \
    "Set :IOKitPersonalities:NVGPUDirect_RTX5070:IOPCIPrimaryMatch '0x2b8510de 0x2b8710de 0x2bb110de 0x2bb410de 0x2bb310de 0x2c0210de 0x2c0510de 0x2c3110de 0x2c3410de 0x2f0410de 0x2d0410de 0x2d0510de 0x2d3010de 0x2d8310de'" \
    "$STAGED_PLIST"
/usr/libexec/PlistBuddy -c "Print :IOKitPersonalities:NVGPUDirect_HDA:IOClass" "$STAGED_PLIST" >/dev/null
codesign -f -s - "$STAGED_KEXT"

# 2. Stage Runtime binaries, Universal libraries, Linux VM (nv-vm), CUDA 13 compute stack, CLI, and vendored deps
echo "==> Staging GSP-RM + CUDA 13 (libcuda + bare-metal libcudart/cuBLAS) + VideoToolbox/Display/HDA + ARM64 Linux VM Runtime"
RT_HOME="$STAGE/runtime_root/Library/Application Support/NVGPU"
cp "$BROKERD" "$RT_HOME/bin/nvgpu-brokerd"
cp "$NVGPU_DESKTOP" "$RT_HOME/bin/nvgpu-desktop"
cp "$NVGPU_OLD_DISPLAYS" "$RT_HOME/bin/nvgpu-old-displays"
cp "$NVGPU_AUDIOD" "$RT_HOME/bin/nvgpu-audiod"
cp "$NVGPU_CTL" "$RT_HOME/bin/nvgpu-ctl"
cp "$NV_VM_BIN" "$RT_HOME/bin/nv-vm"
cp "$NVGPU_EXEC_BIN" "$RT_HOME/bin/nvgpu-exec"
cp -R "$NVGPU_AUDIO_HAL" "$RT_HOME/share/NVGPUAudio.driver"
cp "$LIBNVGPUDIRECT" "$RT_HOME/lib/libnvgpudirect.dylib"
cp "$LIBNVGPU_COMPUTE" "$RT_HOME/lib/libnvgpu_compute.dylib"
cp "$LIBCUDA_UNIVERSAL" "$RT_HOME/lib/libcuda.dylib"
ln -sfn "libcuda.dylib" "$RT_HOME/lib/libcuda.1.dylib"
cp "$LIBVIDEOTOOLBOX_UNIVERSAL" "$RT_HOME/lib/libnvgpu_videotoolbox.dylib"
cp "$LIBCUDART" "$RT_HOME/lib/libcudart.dylib"
cp "$LIBCUBLAS" "$RT_HOME/lib/libcublas.dylib"
cp "$LIBCUBLASLT" "$RT_HOME/lib/libcublasLt.dylib"

# Optional companion macOS Pro/Media proxy dylibs (OptiX, NVENC, NVDEC/CUVID) if built in nvidia-linux-icd
for opt_base in libnvoptix libnvidia-encode libnvcuvid; do
    if [[ -f "$NVLINUX_REPO/build/${opt_base}.dylib" ]]; then
        echo "    + Staging optional companion ${opt_base}.dylib"
        cp "$NVLINUX_REPO/build/${opt_base}.dylib" "$RT_HOME/lib/${opt_base}.dylib"
        ln -sfn "${opt_base}.dylib" "$RT_HOME/lib/${opt_base}.1.dylib"
    fi
done

# Build universal libzstd.1.dylib
lipo -create "$ZSTD_ARM64" "$ZSTD_X64" -output "$RT_HOME/lib/libzstd.1.dylib"

# Rewrite install names and rpaths so zero Homebrew/build-tree paths remain
chmod u+w "$RT_HOME/lib/"*.dylib "$RT_HOME/bin/"*

install_name_tool -id "@rpath/libzstd.1.dylib" "$RT_HOME/lib/libzstd.1.dylib"
install_name_tool -id "@rpath/libnvgpudirect.dylib" "$RT_HOME/lib/libnvgpudirect.dylib"
install_name_tool -id "@rpath/libnvgpu_compute.dylib" "$RT_HOME/lib/libnvgpu_compute.dylib"
install_name_tool -id "@rpath/libcuda.dylib" "$RT_HOME/lib/libcuda.dylib"
install_name_tool -id "@rpath/libnvgpu_videotoolbox.dylib" "$RT_HOME/lib/libnvgpu_videotoolbox.dylib"
install_name_tool -id "@rpath/libcudart.dylib" "$RT_HOME/lib/libcudart.dylib"
install_name_tool -id "@rpath/libcublas.dylib" "$RT_HOME/lib/libcublas.dylib"
install_name_tool -id "@rpath/libcublasLt.dylib" "$RT_HOME/lib/libcublasLt.dylib"
for opt_base in libnvoptix libnvidia-encode libnvcuvid; do
    if [[ -f "$RT_HOME/lib/${opt_base}.dylib" && ! -L "$RT_HOME/lib/${opt_base}.dylib" ]]; then
        install_name_tool -id "@rpath/${opt_base}.dylib" "$RT_HOME/lib/${opt_base}.dylib"
    fi
done

install_name_tool \
    -change "@rpath/libnvgpudirect.dylib" "@loader_path/libnvgpudirect.dylib" \
    "$RT_HOME/lib/libnvgpu_compute.dylib"

install_name_tool \
    -change "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib" "@loader_path/libzstd.1.dylib" \
    -change "/usr/local/opt/zstd/lib/libzstd.1.dylib" "@loader_path/libzstd.1.dylib" \
    -change "@rpath/libnvgpu_compute.dylib" "@loader_path/libnvgpu_compute.dylib" \
    "$RT_HOME/lib/libcudart.dylib"

install_name_tool \
    -change "@rpath/libcudart.dylib" "@loader_path/libcudart.dylib" \
    "$RT_HOME/lib/libcublas.dylib"

install_name_tool \
    -change "@rpath/libcublas.dylib" "@loader_path/libcublas.dylib" \
    -change "@rpath/libcudart.dylib" "@loader_path/libcudart.dylib" \
    "$RT_HOME/lib/libcublasLt.dylib"

install_name_tool \
    -change "@rpath/libnvgpu_compute.dylib" "@executable_path/../lib/libnvgpu_compute.dylib" \
    -change "@rpath/libnvgpudirect.dylib" "@executable_path/../lib/libnvgpudirect.dylib" \
    "$RT_HOME/bin/nvgpu-brokerd"

install_name_tool \
    -change "@rpath/libnvgpu_compute.dylib" "@executable_path/../lib/libnvgpu_compute.dylib" \
    -change "@rpath/libnvgpudirect.dylib" "@executable_path/../lib/libnvgpudirect.dylib" \
    "$RT_HOME/bin/nvgpu-desktop"

# Re-sign modified Mach-O files; nv-vm MUST preserve com.apple.security.hypervisor!
for bin in "$RT_HOME/lib/"*.dylib "$RT_HOME/bin/nvgpu-brokerd" "$RT_HOME/bin/nvgpu-desktop" \
           "$RT_HOME/bin/nvgpu-old-displays" "$RT_HOME/bin/nvgpu-audiod" \
           "$RT_HOME/bin/nvgpu-ctl" "$RT_HOME/bin/nvgpu-exec"; do
    [[ -L "$bin" ]] && continue
    codesign -f -s - "$bin"
done
codesign -f -s - "$RT_HOME/share/NVGPUAudio.driver"

cat > "$STAGE/nv-vm.entitlements" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.hypervisor</key>
    <true/>
</dict>
</plist>
EOF
codesign -f -s - --entitlements "$STAGE/nv-vm.entitlements" "$RT_HOME/bin/nv-vm"

# Stage Linux VM kernel, DTB, and open-source initrd_base.cpio.zst (zero proprietary NVIDIA .so / firmware blobs!)
echo "==> Building open-source VM base initramfs (initrd_base.cpio.zst)"
cp "$NV_VM_KERNEL" "$RT_HOME/vm/Image"
cp "$NV_VM_DTB" "$RT_HOME/vm/nv_vm_vkd.dtb"
python3 - "$NVLINUX_REPO" "$RT_HOME/vm/initrd_base.cpio.zst" <<'PY'
import importlib.util
import subprocess
import sys
from pathlib import Path

proj = Path(sys.argv[1])
out_zst = Path(sys.argv[2])
raw_cpio = out_zst.with_suffix("")

spec = importlib.util.spec_from_file_location("build_initrd", proj / "vm" / "build_initrd.py")
bi = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bi)

rootfs = proj / "linux-guest" / "rootfs"
vendor = proj / "vendor" / "nv620"
modules = proj / "linux-guest" / "modules"
guest_vkd = proj / "build" / "nvidia-vkd"
guest_computed = proj / "build" / "nvgpu-guestd"

cb = bi.CpioBuilder(raw_cpio)
for d in ("bin", "sbin", "dev", "proc", "sys", "tmp", "lib", "lib/aarch64-linux-gnu",
          "lib/modules", "lib/modules/deps", "lib/modules/compute",
          "lib/firmware/nvidia/620.85.02",
          "usr", "usr/bin", "usr/lib", "usr/lib/aarch64-linux-gnu",
          "usr/share/glvnd/egl_vendor.d", "etc"):
    cb.add_dir(d)

cb.add_file("etc/hosts", b"127.0.0.1 localhost nvgpu-vm\n::1 localhost\n", 0o644)
cb.add_file("etc/passwd", b"root:x:0:0:root:/root:/bin/sh\n", 0o644)
cb.add_file("etc/group", b"root:x:0:\n", 0o644)
cb.add_file("etc/nsswitch.conf", b"passwd: files\ngroup: files\nhosts: files dns\n", 0o644)
cb.add_file("sbin/ldconfig", b"""#!/bin/sh
if [ "$1" = "-p" ]; then
    echo "libs in cache:"
    for d in /usr/lib/aarch64-linux-gnu /lib/aarch64-linux-gnu /opt/nvgpu/lib; do
        [ -d "$d" ] || continue
        for f in "$d"/*.so*; do
            [ -e "$f" ] || continue
            b=$(/bin/busybox basename "$f")
            printf '\\t%s (libc6,AArch64) => %s\\n' "$b" "$f"
        done
    done
fi
exit 0
""", 0o755)

cb.add_tree(rootfs)

if (rootfs / "bin" / "busybox").exists():
    cb.add_symlink("bin/sh", "busybox")
elif (rootfs / "usr" / "bin" / "busybox").exists():
    cb.add_symlink("bin/busybox", "/usr/bin/busybox")
    cb.add_symlink("bin/sh", "/usr/bin/busybox")

if (rootfs / "lib" / "aarch64-linux-gnu" / "ld-linux-aarch64.so.1").exists():
    cb.add_symlink("lib/ld-linux-aarch64.so.1", "aarch64-linux-gnu/ld-linux-aarch64.so.1")
elif (rootfs / "usr" / "lib" / "aarch64-linux-gnu" / "ld-linux-aarch64.so.1").exists():
    cb.add_symlink("lib/ld-linux-aarch64.so.1", "/usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1")

# Include only open-source libglvnd dispatchers (never proprietary libnvidia-* / libcuda / libGLX_nvidia!)
for oss_so in ("libEGL.so.1.1.0", "libGLdispatch.so.0"):
    p = vendor / oss_so
    if p.is_file():
        cb.add_file(f"usr/lib/aarch64-linux-gnu/{oss_so}", p.read_bytes(), 0o755)
if (vendor / "libEGL.so.1.1.0").is_file():
    cb.add_symlink("usr/lib/aarch64-linux-gnu/libEGL.so.1", "libEGL.so.1.1.0")

# Open-source / dual-licensed kernel modules (base + compute ext4/virtio_blk)
for ko in ("nvbridge.ko", "nvidia.ko", "nvidia-uvm.ko", "nvidia-modeset.ko"):
    p = modules / ko
    if p.is_file():
        cb.add_file(f"lib/modules/{ko}", p.read_bytes(), 0o644)
deps_dir = modules / "deps"
if deps_dir.is_dir():
    for dep in sorted(deps_dir.glob("*.ko")):
        cb.add_file(f"lib/modules/deps/{dep.name}", dep.read_bytes(), 0o644)
compute_dir = modules / "compute"
if compute_dir.is_dir():
    for cm in sorted(compute_dir.glob("*.ko")):
        cb.add_file(f"lib/modules/compute/{cm.name}", cm.read_bytes(), 0o644)

cb.add_file("bin/nvidia-vkd", guest_vkd.read_bytes(), 0o755)
if guest_computed.is_file():
    cb.add_file("bin/nvgpu-guestd", guest_computed.read_bytes(), 0o755)
cb.add_file("init", bi.INIT_VKD_DAEMON, 0o755)
cb.finish()

raw_sz = raw_cpio.stat().st_size
subprocess.run(["zstd", "-1", "-f", "-q", "-T0", str(raw_cpio), "-o", str(out_zst)], check=True)
raw_cpio.unlink()
print(f"    wrote initrd_base.cpio.zst ({out_zst.stat().st_size / (1024*1024):.2f} MiB zstd, raw={raw_sz / (1024*1024):.2f} MiB)")
PY

# CLI, sm_120a Clang+CUDA wrapper, hybrid GGUF split planner, firmware+VM fetcher, session supervisor, compute bootstrapper, and rollback script
cp "$ROOT/scripts/nvgpu" "$STAGE/runtime_root/usr/local/bin/nvgpu"
cp "$ROOT/scripts/nvgpu-clang-cuda" "$STAGE/runtime_root/usr/local/bin/nvgpu-clang-cuda"
cp "$ROOT/scripts/nvgpu-clang-cuda" "$RT_HOME/bin/nvgpu-clang-cuda"
cp "$ROOT/scripts/nvgpu_llama_plan.py" "$RT_HOME/share/nvgpu_llama_plan.py"
cp "$ROOT/scripts/nvgpu_firmware.py" "$RT_HOME/share/nvgpu_firmware.py"
cp "$ROOT/scripts/nvgpu_session.py" "$RT_HOME/share/nvgpu_session.py"
cp "$COMPUTE_BOOTSTRAP" "$RT_HOME/share/compute_bootstrap.py"
cp "$ROOT/scripts/Uninstall NVGPU.command" "$RT_HOME/Uninstall NVGPU.command"
cp "$ROOT/README.md" "$RT_HOME/share/README.md"
python3 - "$ROOT/blender-addon/nvgpu_egpu_render" "$RT_HOME/share/nvgpu_egpu_render.zip" <<'PY'
import sys, zipfile
from pathlib import Path

src = Path(sys.argv[1]).resolve()
out = Path(sys.argv[2]).resolve()
with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for p in sorted(src.glob("*.py")):
        zf.write(p, f"nvgpu_egpu_render/{p.name}")
PY
chmod 755 "$STAGE/runtime_root/usr/local/bin/nvgpu" \
          "$STAGE/runtime_root/usr/local/bin/nvgpu-clang-cuda" \
          "$RT_HOME/bin/nvgpu-clang-cuda" \
          "$RT_HOME/share/nvgpu_llama_plan.py" \
          "$RT_HOME/share/nvgpu_firmware.py" \
          "$RT_HOME/share/nvgpu_session.py" \
          "$RT_HOME/share/compute_bootstrap.py" \
          "$RT_HOME/Uninstall NVGPU.command"

# Optional prebuilt hybrid llama.cpp binaries (disabled by default to keep .pkg compact & zero-Homebrew)
if [[ "${NVGPU_BUNDLE_LLAMA:-0}" == "1" ]]; then
    LLAMA_SRC_BIN="${NVGPU_LLAMA_BUILD_BIN:-$SCRATCH_DIR/llama.cpp/build-hybrid/bin}"
    echo "==> Bundling optional prebuilt hybrid llama.cpp binaries from $LLAMA_SRC_BIN (NVGPU_BUNDLE_LLAMA=1)"
    for lbin in llama-cli llama-server llama-bench; do
        if [[ -x "$LLAMA_SRC_BIN/$lbin" ]]; then
            cp "$LLAMA_SRC_BIN/$lbin" "$RT_HOME/bin/$lbin"
            chmod 755 "$RT_HOME/bin/$lbin"
            # Relocate any external Homebrew dylibs (e.g. OpenSSL) and build-tree rpaths so binary is self-contained
            while IFS= read -r ext_dep; do
                [[ -z "$ext_dep" ]] && continue
                dep_base="$(basename "$ext_dep")"
                if [[ ! -f "$RT_HOME/lib/$dep_base" && -f "$ext_dep" ]]; then
                    cp -L "$ext_dep" "$RT_HOME/lib/$dep_base"
                    chmod u+w "$RT_HOME/lib/$dep_base"
                    install_name_tool -id "@rpath/$dep_base" "$RT_HOME/lib/$dep_base"
                fi
                install_name_tool -change "$ext_dep" "@executable_path/../lib/$dep_base" "$RT_HOME/bin/$lbin"
            done < <(otool -L "$RT_HOME/bin/$lbin" | awk 'NR>1 {print $1}' | grep -E '^(/opt/homebrew|/usr/local/opt|/Users/)' || true)
            while IFS= read -r bad_rpath; do
                [[ -z "$bad_rpath" ]] && continue
                install_name_tool -delete_rpath "$bad_rpath" "$RT_HOME/bin/$lbin" 2>/dev/null || true
            done < <(otool -l "$RT_HOME/bin/$lbin" | awk '/LC_RPATH/{getline; getline; if ($2 ~ /^(\/opt\/homebrew|\/usr\/local\/opt|\/Users\/)/) print $2}' || true)
            install_name_tool -add_rpath "@executable_path/../lib" "$RT_HOME/bin/$lbin" 2>/dev/null || true
            codesign -f -s - "$RT_HOME/bin/$lbin"
        fi
    done
    for vend_dylib in "$RT_HOME/lib/"*.dylib; do
        [[ -L "$vend_dylib" ]] && continue
        while IFS= read -r ext_dep; do
            [[ -z "$ext_dep" ]] && continue
            dep_base="$(basename "$ext_dep")"
            if [[ -f "$RT_HOME/lib/$dep_base" ]]; then
                install_name_tool -change "$ext_dep" "@loader_path/$dep_base" "$vend_dylib"
            fi
        done < <(otool -L "$vend_dylib" | awk 'NR>1 {print $1}' | grep -E '^(/opt/homebrew|/usr/local/opt|/Users/)' || true)
        codesign -f -s - "$vend_dylib"
    done
fi

if [[ "$INCLUDE_PROPRIETARY" == "1" ]]; then
    echo "==> Including local proprietary GSP firmware & prebuilt initrd_vkd.cpio (--include-local-proprietary)"
    if [[ -d "$NVGPU_REPO/compute/firmware" ]]; then
        for f in gb202_fmc_image.bin gb202_fmc_hash.bin gb202_fmc_sig.bin gb202_fmc_pkey.bin \
                 gb202_boot_image.bin gb202_boot_desc.bin gsp_ga10x.bin ucodes_ga10x.bin; do
            [[ -f "$NVGPU_REPO/compute/firmware/$f" ]] && cp "$NVGPU_REPO/compute/firmware/$f" "$RT_HOME/firmware/$f"
        done
    fi
    if [[ -f "$NVLINUX_REPO/build/initrd_vkd.cpio" ]]; then
        cp "$NVLINUX_REPO/build/initrd_vkd.cpio" "$RT_HOME/vm/initrd_vkd.cpio"
        chmod 644 "$RT_HOME/vm/initrd_vkd.cpio"
    else
        echo "ERROR: Missing $NVLINUX_REPO/build/initrd_vkd.cpio for --include-local-proprietary" >&2
        exit 1
    fi
fi

# 3. Compile & stage NVGPU Monitor.app (native Swift menu-bar app with sleep guard + live controls)
echo "==> Compiling NVGPU Monitor.app (arm64, macOS 15.0+)"
APP_BUNDLE="$STAGE/menubar_root/Applications/NVGPU Monitor.app"
swiftc -O -target arm64-apple-macosx15.0 \
    -framework Cocoa -framework IOKit -framework ServiceManagement \
    "$ROOT/menubar/NVGPUMonitor.swift" \
    -o "$APP_BUNDLE/Contents/MacOS/NVGPU Monitor"
cp "$ROOT/menubar/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT/menubar/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
codesign -f -s - "$APP_BUNDLE"

# 4. Stage Windows Gaming Layer (d3d12-vm-proxy, DXVK 3.2.1, DXVK-NVAPI, open-source nvngx, nvcuda, HAGS shim, thunk ICD)
echo "==> Staging Windows Gaming Layer (d3d12-vm-proxy, DXVK 3.2.1, NVAPI, open-source NGX, MetalFX/Mac-FG)"
WINE_HOME="$STAGE/wine_root/Library/Application Support/NVGPU"

# Real DXVK DLLs (prefer d3d12-vm-dlls Wine-builtin macOS DXVK3; fallback to dxvk-3.2.1)
for dll in d3d8.dll d3d9.dll d3d10core.dll d3d11.dll dxgi.dll; do
    if [[ -e "$DLL_SRC/x86_64-windows/$dll" ]]; then
        cp -L "$DLL_SRC/x86_64-windows/$dll" "$WINE_HOME/wine-dlls/x86_64-windows/$dll"
    elif [[ -f "$WINSTACK_REPO/dxvk-3.2.1/x64/$dll" ]]; then
        cp "$WINSTACK_REPO/dxvk-3.2.1/x64/$dll" "$WINE_HOME/wine-dlls/x86_64-windows/$dll"
    fi
    if [[ -e "$DLL_SRC/i386-windows/$dll" ]]; then
        cp -L "$DLL_SRC/i386-windows/$dll" "$WINE_HOME/wine-dlls/i386-windows/$dll"
    elif [[ -f "$WINSTACK_REPO/dxvk-3.2.1/x32/$dll" ]]; then
        cp "$WINSTACK_REPO/dxvk-3.2.1/x32/$dll" "$WINE_HOME/wine-dlls/i386-windows/$dll"
    fi
done

# d3d12-vm-proxy, DXVK-NVAPI, open-source MIT nvngx core loader, and nvcuda/nvoptix shims
for dll in d3d12.dll d3d12core.dll nvapi64.dll nvofapi64.dll nvcuda.dll nvoptix.dll nvngx.dll _nvngx.dll; do
    if [[ -e "$DLL_SRC/x86_64-windows/$dll" ]]; then
        cp -L "$DLL_SRC/x86_64-windows/$dll" "$WINE_HOME/wine-dlls/x86_64-windows/$dll"
    fi
done
if [[ -f "$DLL_SRC/x86_64-windows/ngx_root.cer" ]]; then
    cp -L "$DLL_SRC/x86_64-windows/ngx_root.cer" "$WINE_HOME/wine-dlls/x86_64-windows/ngx_root.cer"
fi
for dll in nvapi.dll; do
    if [[ -e "$DLL_SRC/i386-windows/$dll" ]]; then
        cp -L "$DLL_SRC/i386-windows/$dll" "$WINE_HOME/wine-dlls/i386-windows/$dll"
    fi
done

# Ensure every staged PE DLL carries the "Wine builtin DLL" signature at 0x40
# so Wine's ntdll loader resolves it via WINEDLLPATH across Steam child processes
# (even after steam.exe sanitizes Windows PATH).
python3 - "$WINE_HOME/wine-dlls" <<'PY'
import struct, sys
from pathlib import Path

root = Path(sys.argv[1])
sig = b"Wine builtin DLL\x00"
native_skip = {"nvngx.dll", "_nvngx.dll", "nvapi.dll"}
count = 0
native_count = 0
for arch in ("x86_64-windows", "i386-windows"):
    for p in sorted((root / arch).glob("*.dll")):
        data = bytearray(p.read_bytes())
        lfa = struct.unpack_from("<I", data, 0x3c)[0]
        if p.name.lower() in native_skip:
            if p.name.lower() in ("nvngx.dll", "_nvngx.dll"):
                assert data[0x40:0x50] != b"Wine builtin DLL", f"Unexpected builtin stamp in {p}"
                sec_va, sec_sz = struct.unpack_from("<II", data, lfa + 24 + 112 + 4 * 8)
                assert sec_va > 0 and sec_sz > 0, f"Missing Authenticode SECURITY dir in {p}: va=0x{sec_va:x} sz={sec_sz}"
            native_count += 1
            continue
        if data[0x40:0x50] != b"Wine builtin DLL":
            if lfa < 0x40 + len(sig):
                raise SystemExit(f"ERROR: {p} has e_lfanew=0x{lfa:x} (< 0x51), cannot stamp Wine builtin DLL signature")
            data[0x40:lfa] = b"\x00" * (lfa - 0x40)
            data[0x40:0x40 + len(sig)] = sig
            p.write_bytes(data)
        assert p.read_bytes()[0x40:0x50] == b"Wine builtin DLL", f"Missing Wine builtin signature in {p}"
        count += 1
print(f"    PASS: Verified 'Wine builtin DLL' signature on {count} builtin PE DLLs and preserved {native_count} native signed PE DLLs")
PY
for so in d3d12core.so nvcuda.so nvoptix.so; do
    if [[ -f "$DLL_SRC/x86_64-unix/$so" ]]; then
        cp "$DLL_SRC/x86_64-unix/$so" "$WINE_HOME/wine-dlls/x86_64-unix/$so"
        chmod u+w "$WINE_HOME/wine-dlls/x86_64-unix/$so"
        codesign -f -s - "$WINE_HOME/wine-dlls/x86_64-unix/$so"
    fi
done

# CrossOver 26 Wine 11.0 performance overlay (native arm64 wineserver + MSync/futex/Proton ntdll/win32u/kernelbase)
cp "$CX26_SRC/bin/wineserver" "$WINE_HOME/wine-cx26-opt/bin/wineserver"
cp "$CX26_SRC/lib/wine/x86_64-unix/wine" "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/wine"
ln -sfn "../lib/wine/x86_64-unix/wine" "$WINE_HOME/wine-cx26-opt/bin/wine"
cp "$CX26_SRC/lib/wine/x86_64-unix/ntdll.so" "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/ntdll.so"
if [[ -f "$CX26_SRC/lib/wine/x86_64-unix/win32u.so" ]]; then
    cp "$CX26_SRC/lib/wine/x86_64-unix/win32u.so" "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/win32u.so"
    chmod 755 "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/win32u.so"
    codesign -f -s - "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/win32u.so"
fi
for mod in ntdll.dll win32u.dll kernelbase.dll; do
    if [[ -f "$CX26_SRC/lib/wine/x86_64-windows/$mod" && ! -L "$CX26_SRC/lib/wine/x86_64-windows/$mod" ]]; then
        cp "$CX26_SRC/lib/wine/x86_64-windows/$mod" "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-windows/$mod"
    fi
    if [[ -f "$CX26_SRC/lib/wine/i386-windows/$mod" && ! -L "$CX26_SRC/lib/wine/i386-windows/$mod" ]]; then
        cp "$CX26_SRC/lib/wine/i386-windows/$mod" "$WINE_HOME/wine-cx26-opt/lib/wine/i386-windows/$mod"
    fi
done
chmod 755 "$WINE_HOME/wine-cx26-opt/bin/wineserver" \
          "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/wine" \
          "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/ntdll.so"
codesign -f -s - "$WINE_HOME/wine-cx26-opt/bin/wineserver"
codesign -f -s - "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/wine"
codesign -f -s - "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/ntdll.so"

# Host Vulkan thunk ICD + HAGS shim
cp "$THUNK_DYLIB" "$WINE_HOME/lib/libvulkan_nouveau_thunk.dylib"
cp "$HAGS_DYLIB" "$WINE_HOME/lib/libwine_hags_shim.dylib"
chmod u+w "$WINE_HOME/lib/libvulkan_nouveau_thunk.dylib" "$WINE_HOME/lib/libwine_hags_shim.dylib"
install_name_tool -id "@rpath/libvulkan_nouveau_thunk.dylib" "$WINE_HOME/lib/libvulkan_nouveau_thunk.dylib"
install_name_tool -id "@rpath/libwine_hags_shim.dylib" "$WINE_HOME/lib/libwine_hags_shim.dylib"
codesign -f -s - "$WINE_HOME/lib/libvulkan_nouveau_thunk.dylib" "$WINE_HOME/lib/libwine_hags_shim.dylib"

cat > "$WINE_HOME/share/nouveau_thunk_icd.x86_64.json" <<'EOF'
{
    "file_format_version": "1.0.1",
    "ICD": {
        "library_path": "/Library/Application Support/NVGPU/lib/libvulkan_nouveau_thunk.dylib",
        "api_version": "1.4.370",
        "library_arch": "64"
    }
}
EOF
chmod 644 "$WINE_HOME/share/nouveau_thunk_icd.x86_64.json"

# 5. Audit zero external Homebrew / build-tree dynamic library links!
echo "==> Auditing staged Mach-O binaries for zero Homebrew/build-tree dependencies..."
BAD_LINKS="$(otool -L \
    "$RT_HOME/lib/"*.dylib \
    "$RT_HOME/bin/"* \
    "$RT_HOME/share/NVGPUAudio.driver/Contents/MacOS/NVGPUAudio" \
    "$APP_BUNDLE/Contents/MacOS/NVGPU Monitor" \
    "$WINE_HOME/wine-dlls/x86_64-unix/"*.so \
    "$WINE_HOME/wine-cx26-opt/bin/wineserver" \
    "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/wine" \
    "$WINE_HOME/wine-cx26-opt/lib/wine/x86_64-unix/"*.so \
    "$WINE_HOME/lib/"*.dylib 2>/dev/null | grep -v ': is not an object file$' | grep -E '/opt/homebrew|/usr/local/opt|/Users/' || true)"
if [[ -n "$BAD_LINKS" ]]; then
    echo "ERROR: Found non-portable dynamic library references:" >&2
    echo "$BAD_LINKS" >&2
    exit 1
fi
echo "    PASS: Zero Homebrew or /Users/ dylib references!"

# Verify nv-vm kept com.apple.security.hypervisor entitlement
if ! codesign -d --entitlements - "$RT_HOME/bin/nv-vm" 2>&1 | grep -q "com.apple.security.hypervisor"; then
    echo "ERROR: staged nv-vm is missing com.apple.security.hypervisor entitlement!" >&2
    exit 1
fi
echo "    PASS: nv-vm retains com.apple.security.hypervisor entitlement!"

# 6. Copy & chmod pkg scripts
cp "$ROOT/pkg/kext_scripts/preinstall" "$STAGE/kext_scripts/preinstall"
cp "$ROOT/pkg/kext_scripts/postinstall" "$STAGE/kext_scripts/postinstall"
cp "$ROOT/pkg/runtime_scripts/postinstall" "$STAGE/runtime_scripts/postinstall"
cp "$ROOT/pkg/menubar_scripts/postinstall" "$STAGE/menubar_scripts/postinstall"
chmod 755 "$STAGE/kext_scripts/preinstall" "$STAGE/kext_scripts/postinstall" "$STAGE/runtime_scripts/postinstall" "$STAGE/menubar_scripts/postinstall"

# 7. Build component packages + final Distribution .pkg
echo "==> Building component packages..."
pkgbuild --root "$STAGE/kext_root" \
    --scripts "$STAGE/kext_scripts" \
    --identifier "com.local.nvgpu.kext" \
    --version "$VERSION" \
    --install-location "/" \
    "$STAGE/components/nvgpu-kext.pkg"

pkgbuild --root "$STAGE/runtime_root" \
    --scripts "$STAGE/runtime_scripts" \
    --identifier "com.local.nvgpu.runtime" \
    --version "$VERSION" \
    --install-location "/" \
    "$STAGE/components/nvgpu-runtime.pkg"

pkgbuild --root "$STAGE/menubar_root" \
    --scripts "$STAGE/menubar_scripts" \
    --identifier "com.local.nvgpu.menubar" \
    --version "$VERSION" \
    --install-location "/" \
    "$STAGE/components/nvgpu-menubar.pkg"

pkgbuild --root "$STAGE/wine_root" \
    --identifier "com.local.nvgpu.wine" \
    --version "$VERSION" \
    --install-location "/" \
    "$STAGE/components/nvgpu-wine.pkg"

echo "==> Assembling product archive -> $OUT_PKG"
productbuild \
    --distribution "$ROOT/pkg/Distribution.xml" \
    --resources "$ROOT/pkg" \
    --package-path "$STAGE/components" \
    --version "$VERSION" \
    "$OUT_PKG"

echo ""
echo "SUCCESS: Built $OUT_PKG ($(du -h "$OUT_PKG" | awk '{print $1}'))"
