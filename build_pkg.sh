#!/usr/bin/env bash
# Build a self-contained, zero-Homebrew macOS .pkg installer for NVGPU (RTX 50-Series Blackwell eGPU).
# Reads compiled artifacts strictly read-only from nvgpu-apple-kext, mesa-nvk-macos, and win-stack.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRATCH_DIR="$(cd "$ROOT/.." && pwd)"

NVGPU_REPO="${NVGPU_REPO:-$SCRATCH_DIR/nvgpu-apple-kext}"
MESA_REPO="${MESA_REPO:-$SCRATCH_DIR/mesa-nvk-macos}"
WINSTACK_REPO="${WINSTACK_REPO:-$SCRATCH_DIR/win-stack}"

VERSION="${NVGPU_PKG_VERSION:-1.2.4}"
OUT_DIR="$ROOT/dist"
OUT_PKG="$OUT_DIR/NVGPU-macOS-${VERSION}-macOS15-arm64.pkg"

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

# Verify all required source artifacts exist before staging
KEXT_SRC="$NVGPU_REPO/build/NVGPUDirect.kext"
LIBNVGPUDIRECT="$NVGPU_REPO/build/libnvgpudirect.dylib"
NVGPU_CTL="$NVGPU_REPO/build/nvgpu-ctl"
LIBNVGPU_COMPUTE="$NVGPU_REPO/compute/build/libnvgpu_compute.dylib"
BROKERD="$NVGPU_REPO/compute/build/nvgpu-brokerd"
LIBVULKAN_NVK="$MESA_REPO/build-macos/src/nouveau/vulkan/libvulkan_nouveau.dylib"
SHADERD="$MESA_REPO/build-macos/src/nouveau/vulkan/nvk-shaderd"
ZSTD_ARM64="${ZSTD_ARM64:-/opt/homebrew/opt/zstd/lib/libzstd.1.dylib}"
ZSTD_X64="${ZSTD_X64:-/usr/local/opt/zstd/lib/libzstd.1.dylib}"
SPIRV_ARM64="${SPIRV_ARM64:-/opt/homebrew/opt/spirv-tools/lib/libSPIRV-Tools.dylib}"

for req in "$LIBNVGPUDIRECT" "$NVGPU_CTL" "$LIBNVGPU_COMPUTE" "$BROKERD" "$LIBVULKAN_NVK" "$SHADERD" "$ZSTD_ARM64" "$ZSTD_X64" "$SPIRV_ARM64"; do
    if [[ ! -f "$req" ]]; then
        echo "ERROR: Missing required build artifact: $req" >&2
        exit 1
    fi
done
if [[ ! -d "$KEXT_SRC" ]]; then
    echo "ERROR: Missing NVGPUDirect.kext at $KEXT_SRC" >&2
    exit 1
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/nvgpu_pkg_stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

echo "==> Staging NVGPU macOS Installer v${VERSION} in $STAGE"
mkdir -p "$OUT_DIR" \
    "$STAGE/kext_root/Library/Extensions" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/bin" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/lib" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/firmware" \
    "$STAGE/runtime_root/Library/Application Support/NVGPU/share" \
    "$STAGE/runtime_root/usr/local/bin" \
    "$STAGE/runtime_root/usr/local/share/vulkan/icd.d" \
    "$STAGE/menubar_root/Applications/NVGPU Monitor.app/Contents/MacOS" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-dlls/x86_64-windows" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-dlls/i386-windows" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/wine-dlls/x86_64-unix" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/bin" \
    "$STAGE/wine_root/Library/Application Support/NVGPU/lib" \
    "$STAGE/components" \
    "$STAGE/kext_scripts" \
    "$STAGE/runtime_scripts"

# 1. Stage NVGPUDirect.kext (copy-only; patch staged Info.plist with RTX 50-series desktop PCI IDs)
echo "==> Staging NVGPUDirect.kext (RTX 50-series Blackwell PCI match table)"
cp -R "$KEXT_SRC" "$STAGE/kext_root/Library/Extensions/NVGPUDirect.kext"
STAGED_KEXT="$STAGE/kext_root/Library/Extensions/NVGPUDirect.kext"
STAGED_PLIST="$STAGED_KEXT/Contents/Info.plist"
# Desktop Blackwell RTX 50-series:
#   0x2b85 RTX 5090 (GB202), 0x2b87 RTX 5090 D (GB202),
#   0x2c02 RTX 5080 (GB203), 0x2c05 RTX 5070 Ti (GB203),
#   0x2f04 RTX 5070 (GB205, silicon-verified),
#   0x2d04 RTX 5060 Ti (GB206), 0x2d05 RTX 5060 (GB206)
/usr/libexec/PlistBuddy -c \
    "Set :IOKitPersonalities:NVGPUDirect_RTX5070:IOPCIPrimaryMatch '0x2b8510de 0x2b8710de 0x2c0210de 0x2c0510de 0x2f0410de 0x2d0410de 0x2d0510de'" \
    "$STAGED_PLIST"
codesign -f -s - "$STAGED_KEXT"

# 2. Stage Runtime binaries, Universal libraries, vendored Homebrew dylibs, ICD, and CLI
echo "==> Staging Universal NVK + GSP-RM Runtime & vendoring libzstd / libSPIRV-Tools"
RT_HOME="$STAGE/runtime_root/Library/Application Support/NVGPU"
cp "$BROKERD" "$RT_HOME/bin/nvgpu-brokerd"
cp "$NVGPU_CTL" "$RT_HOME/bin/nvgpu-ctl"
cp "$SHADERD" "$RT_HOME/bin/nvk-shaderd"
cp "$LIBNVGPUDIRECT" "$RT_HOME/lib/libnvgpudirect.dylib"
cp "$LIBNVGPU_COMPUTE" "$RT_HOME/lib/libnvgpu_compute.dylib"
cp "$LIBVULKAN_NVK" "$RT_HOME/lib/libvulkan_nouveau.dylib"

# Build universal libzstd.1.dylib and vendor libSPIRV-Tools.dylib
lipo -create "$ZSTD_ARM64" "$ZSTD_X64" -output "$RT_HOME/lib/libzstd.1.dylib"
cp "$SPIRV_ARM64" "$RT_HOME/lib/libSPIRV-Tools.dylib"

# Rewrite install names and rpaths so zero Homebrew/build-tree paths remain
chmod u+w "$RT_HOME/lib/"*.dylib "$RT_HOME/bin/"*

install_name_tool -id "@rpath/libzstd.1.dylib" "$RT_HOME/lib/libzstd.1.dylib"
install_name_tool -id "@rpath/libSPIRV-Tools.dylib" "$RT_HOME/lib/libSPIRV-Tools.dylib"
install_name_tool -id "@rpath/libnvgpudirect.dylib" "$RT_HOME/lib/libnvgpudirect.dylib"
install_name_tool -id "@rpath/libnvgpu_compute.dylib" "$RT_HOME/lib/libnvgpu_compute.dylib"
install_name_tool -id "@rpath/libvulkan_nouveau.dylib" "$RT_HOME/lib/libvulkan_nouveau.dylib"

# Rewrite libvulkan_nouveau.dylib deps (both arm64 + x86_64 slices)
install_name_tool \
    -change "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib" "@loader_path/libzstd.1.dylib" \
    -change "/usr/local/opt/zstd/lib/libzstd.1.dylib" "@loader_path/libzstd.1.dylib" \
    -change "/opt/homebrew/opt/spirv-tools/lib/libSPIRV-Tools.dylib" "@loader_path/libSPIRV-Tools.dylib" \
    -change "@rpath/libnvgpu_compute.dylib" "@loader_path/libnvgpu_compute.dylib" \
    "$RT_HOME/lib/libvulkan_nouveau.dylib"

install_name_tool \
    -change "@rpath/libnvgpudirect.dylib" "@loader_path/libnvgpudirect.dylib" \
    "$RT_HOME/lib/libnvgpu_compute.dylib"

# Rewrite nvk-shaderd & nvgpu-brokerd rpaths
install_name_tool \
    -change "/opt/homebrew/opt/spirv-tools/lib/libSPIRV-Tools.dylib" "@executable_path/../lib/libSPIRV-Tools.dylib" \
    "$RT_HOME/bin/nvk-shaderd"

install_name_tool \
    -change "@rpath/libnvgpu_compute.dylib" "@executable_path/../lib/libnvgpu_compute.dylib" \
    -change "@rpath/libnvgpudirect.dylib" "@executable_path/../lib/libnvgpudirect.dylib" \
    "$RT_HOME/bin/nvgpu-brokerd"

# Re-sign all modified Mach-O files (required on Apple Silicon after install_name_tool)
for bin in "$RT_HOME/lib/"*.dylib "$RT_HOME/bin/"*; do
    codesign -f -s - "$bin"
done

# Vulkan ICD JSON
cat > "$STAGE/runtime_root/usr/local/share/vulkan/icd.d/nouveau_icd.json" <<'EOF'
{
    "file_format_version": "1.0.1",
    "ICD": {
        "library_path": "/Library/Application Support/NVGPU/lib/libvulkan_nouveau.dylib",
        "api_version": "1.4.370",
        "library_arch": "64"
    }
}
EOF
cp "$STAGE/runtime_root/usr/local/share/vulkan/icd.d/nouveau_icd.json" "$RT_HOME/share/nouveau_icd.json"

# CLI, firmware fetcher, session supervisor, and double-clickable rollback script
cp "$ROOT/scripts/nvgpu" "$STAGE/runtime_root/usr/local/bin/nvgpu"
cp "$ROOT/scripts/nvgpu_firmware.py" "$RT_HOME/share/nvgpu_firmware.py"
cp "$ROOT/scripts/nvgpu_session.py" "$RT_HOME/share/nvgpu_session.py"
cp "$ROOT/scripts/Uninstall NVGPU.command" "$RT_HOME/Uninstall NVGPU.command"
cp "$ROOT/README.md" "$RT_HOME/share/README.md"
chmod 755 "$STAGE/runtime_root/usr/local/bin/nvgpu" \
          "$RT_HOME/share/nvgpu_firmware.py" \
          "$RT_HOME/share/nvgpu_session.py" \
          "$RT_HOME/Uninstall NVGPU.command"

if [[ "$INCLUDE_PROPRIETARY" == "1" && -d "$NVGPU_REPO/compute/firmware" ]]; then
    echo "==> Including local proprietary firmware (--include-local-proprietary)"
    for f in gb202_fmc_image.bin gb202_fmc_hash.bin gb202_fmc_sig.bin gb202_fmc_pkey.bin \
             gb202_boot_image.bin gb202_boot_desc.bin gsp_ga10x.bin ucodes_ga10x.bin; do
        [[ -f "$NVGPU_REPO/compute/firmware/$f" ]] && cp "$NVGPU_REPO/compute/firmware/$f" "$RT_HOME/firmware/$f"
    done
fi

# 3. Compile & stage NVGPU Monitor.app (native Swift menu-bar app with IOKit sleep guard)
echo "==> Compiling NVGPU Monitor.app (arm64, macOS 15.0+)"
APP_BUNDLE="$STAGE/menubar_root/Applications/NVGPU Monitor.app"
swiftc -O -target arm64-apple-macosx15.0 \
    -framework Cocoa -framework IOKit \
    "$ROOT/menubar/NVGPUMonitor.swift" \
    -o "$APP_BUNDLE/Contents/MacOS/NVGPU Monitor"
cp "$ROOT/menubar/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
codesign -f -s - "$APP_BUNDLE"

# 4. Stage optional open-source Windows gaming layer (DXVK, VKD3D-Proton, DXVK-NVAPI, CUDA/DXIL bridges)
echo "==> Staging Windows Gaming Layer (open-source DXVK / VKD3D-Proton / NVAPI / arm64 DXIL offload)"
WINE_HOME="$STAGE/wine_root/Library/Application Support/NVGPU"
DLL_SRC="$WINSTACK_REPO/sikarugir-rtx5070-dlls"

# Real DXVK DLLs (not Sikarugir symlinks)
for dll in d3d8.dll d3d9.dll d3d10core.dll d3d11.dll dxgi.dll; do
    [[ -f "$WINSTACK_REPO/dxvk-3.2.1/x64/$dll" ]] && cp "$WINSTACK_REPO/dxvk-3.2.1/x64/$dll" "$WINE_HOME/wine-dlls/x86_64-windows/$dll"
    [[ -f "$WINSTACK_REPO/dxvk-3.2.1/x32/$dll" ]] && cp "$WINSTACK_REPO/dxvk-3.2.1/x32/$dll" "$WINE_HOME/wine-dlls/i386-windows/$dll"
done
# Open-source VKD3D-Proton, DXVK-NVAPI, CUDA shim, and arm64 DXIL bridge
for dll in d3d12.dll d3d12core.dll nvapi64.dll nvofapi64.dll nvcuda.dll vkd3d_arm64_bridge.dll; do
    [[ -f "$DLL_SRC/x86_64-windows/$dll" ]] && cp "$DLL_SRC/x86_64-windows/$dll" "$WINE_HOME/wine-dlls/x86_64-windows/$dll"
done
for dll in d3d12.dll d3d12core.dll nvapi.dll; do
    [[ -f "$DLL_SRC/i386-windows/$dll" ]] && cp "$DLL_SRC/i386-windows/$dll" "$WINE_HOME/wine-dlls/i386-windows/$dll"
done
for so in nvcuda.so vkd3d_arm64_bridge.so; do
    if [[ -f "$DLL_SRC/x86_64-unix/$so" ]]; then
        cp "$DLL_SRC/x86_64-unix/$so" "$WINE_HOME/wine-dlls/x86_64-unix/$so"
        chmod u+w "$WINE_HOME/wine-dlls/x86_64-unix/$so"
    fi
done
if [[ -f "$WINE_HOME/wine-dlls/x86_64-unix/nvcuda.so" ]]; then
    install_name_tool \
        -change "@rpath/libnvgpu_compute.dylib" "/Library/Application Support/NVGPU/lib/libnvgpu_compute.dylib" \
        "$WINE_HOME/wine-dlls/x86_64-unix/nvcuda.so"
    codesign -f -s - "$WINE_HOME/wine-dlls/x86_64-unix/nvcuda.so"
fi

# arm64 DXIL offload daemon + libs
if [[ -f "$WINSTACK_REPO/vk-arm64-thunk/build/nvk-vkd" && \
      -f "$WINSTACK_REPO/vk-arm64-thunk/build/libvulkan_mock_arm64.dylib" && \
      -f "$WINSTACK_REPO/vkd3d-arm64-offload/build/libvkd3d_shader_arm64.dylib" ]]; then
    cp "$WINSTACK_REPO/vk-arm64-thunk/build/nvk-vkd" "$WINE_HOME/bin/nvk-vkd"
    cp "$WINSTACK_REPO/vk-arm64-thunk/build/libvulkan_mock_arm64.dylib" "$WINE_HOME/lib/libvulkan_mock_arm64.dylib"
    cp "$WINSTACK_REPO/vkd3d-arm64-offload/build/libvkd3d_shader_arm64.dylib" "$WINE_HOME/lib/libvkd3d_shader_arm64.dylib"
    codesign -f -s - "$WINE_HOME/bin/nvk-vkd" "$WINE_HOME/lib/libvulkan_mock_arm64.dylib" "$WINE_HOME/lib/libvkd3d_shader_arm64.dylib"
fi

if [[ "$INCLUDE_PROPRIETARY" == "1" ]]; then
    for dll in _nvngx.dll nvngx.dll; do
        [[ -f "$DLL_SRC/x86_64-windows/$dll" ]] && cp "$DLL_SRC/x86_64-windows/$dll" "$WINE_HOME/wine-dlls/x86_64-windows/$dll"
    done
    if [[ -f "$WINSTACK_REPO/ptxjit/nvk-ptxjit" && -f "$WINSTACK_REPO/ptxjit/bin/ptxas.exe" ]]; then
        mkdir -p "$WINE_HOME/bin/bin"
        cp "$WINSTACK_REPO/ptxjit/nvk-ptxjit" "$WINE_HOME/bin/nvk-ptxjit"
        cp "$WINSTACK_REPO/ptxjit/bin/ptxas.exe" "$WINE_HOME/bin/bin/ptxas.exe"
        chmod 755 "$WINE_HOME/bin/nvk-ptxjit"
    fi
fi

# 5. Audit zero external Homebrew / build-tree dynamic library links!
echo "==> Auditing staged Mach-O binaries for zero Homebrew/build-tree dependencies..."
BAD_LINKS="$(otool -L \
    "$RT_HOME/lib/"*.dylib \
    "$RT_HOME/bin/"* \
    "$APP_BUNDLE/Contents/MacOS/NVGPU Monitor" \
    "$WINE_HOME/wine-dlls/x86_64-unix/"*.so \
    "$WINE_HOME/bin/nvk-vkd" \
    "$WINE_HOME/lib/"*.dylib 2>/dev/null | grep -E '/opt/homebrew|/usr/local/opt|/Users/' || true)"
if [[ -n "$BAD_LINKS" ]]; then
    echo "ERROR: Found non-portable dynamic library references:" >&2
    echo "$BAD_LINKS" >&2
    exit 1
fi
echo "    PASS: Zero Homebrew or /Users/ dylib references!"

# 6. Copy & chmod pkg scripts
cp "$ROOT/pkg/kext_scripts/preinstall" "$STAGE/kext_scripts/preinstall"
cp "$ROOT/pkg/kext_scripts/postinstall" "$STAGE/kext_scripts/postinstall"
cp "$ROOT/pkg/runtime_scripts/postinstall" "$STAGE/runtime_scripts/postinstall"
chmod 755 "$STAGE/kext_scripts/preinstall" "$STAGE/kext_scripts/postinstall" "$STAGE/runtime_scripts/postinstall"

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
