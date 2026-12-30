#!/usr/bin/env bash
# Double-clickable NVGPU rollback & uninstaller for macOS.
set -euo pipefail

echo "============================================================"
echo "  NVGPU macOS Driver — Safe Uninstall & Rollback"
echo "============================================================"
echo ""
echo "This will:"
echo "  1. Verify nv-vm and nvgpu-brokerd are not actively running"
echo "  2. Unload & remove /Library/Extensions/NVGPUDirect.kext"
echo "  3. Rebuild the Apple Silicon Auxiliary Kernel Collection"
echo "  4. Remove /Library/Application Support/NVGPU,"
echo "     /Applications/NVGPU Monitor.app, Vulkan ICD, and /usr/local/bin/nvgpu"
echo ""
read -r -p "Continue with uninstall? [y/N] " reply
if [[ ! "$reply" =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    exit 0
fi

# Quit menu-bar helper cleanly if open
osascript -e 'tell application "NVGPU Monitor" to quit' 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.local.nvgpu.monitor.plist"

if [[ -x /usr/local/bin/nvgpu ]]; then
    sudo /usr/local/bin/nvgpu uninstall
else
    if pgrep -x nv-vm >/dev/null 2>&1 || pgrep -x nvgpu-brokerd >/dev/null 2>&1; then
        echo "ERROR: nv-vm or nvgpu-brokerd is running. Stop GPU apps cleanly first." >&2
        exit 1
    fi
    sudo kmutil unload -b com.local.driver.NVGPUDirect 2>/dev/null || true
    sudo rm -rf /Library/Extensions/NVGPUDirect.kext
    sudo kmutil rebuild || true
    sudo rm -rf "/Library/Application Support/NVGPU"
    sudo rm -f /usr/local/share/vulkan/icd.d/nouveau_icd.json
    sudo rm -f /usr/local/bin/nvgpu
fi

sudo rm -rf "/Applications/NVGPU Monitor.app"

echo ""
echo "Done! Reboot macOS to finish removing NVGPUDirect.kext from the AuxKC."
echo ""
echo "Optional — to restore Full Security & SIP:"
echo "  1. Boot into Recovery OS (hold Power button at startup)"
echo "  2. Utilities -> Terminal -> csrutil enable"
echo "  3. Utilities -> Startup Security Utility -> Full Security"
echo ""
echo "Emergency Recovery (if a kext ever blocks boot):"
echo "  Recovery OS -> Terminal ->"
echo "  kmutil trigger-panic-medic --volume-root \"/Volumes/Macintosh HD\""
echo ""
read -r -p "Press Enter to close..." _
