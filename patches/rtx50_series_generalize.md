# Generalizing the Runtime from RTX 5070 (GB205) to All RTX 50-Series (Blackwell GB20x)

The `.pkg` builder already adds all desktop RTX 50-series PCI IDs (`0x2b85` RTX 5090, `0x2b87` RTX 5090 D, `0x2c02` RTX 5080, `0x2c05` RTX 5070 Ti, `0x2f04` RTX 5070, `0x2d04` RTX 5060 Ti, `0x2d05` RTX 5060) to the staged `NVGPUDirect.kext/Contents/Info.plist`.

Because the main thread was actively editing and benchmarking `nvgpu-apple-kext` and `mesa-nvk-macos`, the C runtime changes below are kept here as a clean checklist to apply once the current benchmark pass finishes (then rebuild + run RTX 5070 silicon gates):

## 1. `nvgpu-apple-kext/kext/Info.plist`
Update `IOPCIPrimaryMatch` from `0x2f0410de` to:
```xml
<string>0x2b8510de 0x2b8710de 0x2c0210de 0x2c0510de 0x2f0410de 0x2d0410de 0x2d0510de</string>
```

## 2. `nvgpu-apple-kext/compute/src/nvgpu_gsp.c`
1. **Line ~1415 (`nvgpu_gsp_boot`):** Replace the `client->info.device_id != 0x2f04` gate with an allowlist helper `is_supported_blackwell_gb20x(uint16_t device_id)` covering `0x2b85`, `0x2b87`, `0x2c02`, `0x2c05`, `0x2f04`, `0x2d04`, `0x2d05` (or verify `NV_PMC_BOOT_42` architecture == `0x1b` / Blackwell GB20x after mapping BAR0).
2. **Line ~1622 (`gsp_fw_heap`):** Scale `gsp_fw_heap` by actual VRAM size read from `NV_PFB_PRI_MMU_LOCAL_MEMORY_RANGE` (matching `kgspCalculateFbTaxSize` in `open-gpu-kernel-modules 620.85.02`, e.g., ~130 MB for 8 GB, 178 MB for 12 GB, 210 MB for 16 GB, 322 MB for 32 GB) so 8 GB RTX 5060 and 32 GB RTX 5090 both allocate the exact right WPR2 heap.

## 3. `nvgpu-apple-kext/compute/src/nvgpu_vk.c`
1. **Lines ~364–390 (`vk_fill_device_info`):**
   - Derive `out->chipset` from `NV_PMC_BOOT_42` (GB202=`0x01b2`, GB203=`0x01b3`, GB205=`0x01b5`, GB206=`0x01b6`, GB207=`0x01b7`) instead of hardcoding `0x01b5U`.
   - Map `c->info.device_id` to the exact `out->device_name` (`RTX 5090`, `RTX 5080`, `RTX 5070 Ti`, `RTX 5070`, `RTX 5060 Ti`, `RTX 5060`, fallback `NVIDIA Blackwell (GB20x)`).
   - Keep `props->vram_size_bytes`, `props->num_gpcs`, `props->total_sms` dynamic from GSP-RM (already queried dynamically!).

## 4. `mesa-nvk-macos/src/nouveau/vulkan/nvkmd/nvgpu/nvkmd_nvgpu_pdev.c`
- **Line ~41:** Format `info->chipset_name` from `hw.chipset` (`GB202`, `GB203`, `GB205`, `GB206`, `GB207`) instead of hardcoding `"GB205"`.
