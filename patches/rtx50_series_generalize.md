# Generalizing the Runtime from RTX 5070 (GB205) to All Desktop & Workstation Blackwell GPUs (GB20x)

All 14 desktop and workstation Blackwell (`GB20x`) PCIe device IDs sharing the `gb202` GSP firmware family are matched across `NVGPUDirect.kext` (`Info.plist` + `NVGPUDriver::probe`), `libnvgpu_compute.dylib` (`nvgpu_gsp_boot` + `nvgpu_vk_probe`), and `build_pkg.sh`:

- **GB202 (`0x01b2`):** `0x2b85` (RTX 5090), `0x2b87` (RTX 5090 D), `0x2bb1` (RTX PRO 6000 Blackwell), `0x2bb4` (RTX PRO 6000 Blackwell Max-Q), `0x2bb3` (RTX PRO 5000 Blackwell)
- **GB203 (`0x01b3`):** `0x2c02` (RTX 5080), `0x2c05` (RTX 5070 Ti), `0x2c31` (RTX PRO 4500 Blackwell), `0x2c34` (RTX PRO 4000 Blackwell)
- **GB205 (`0x01b5`):** `0x2f04` (RTX 5070 — silicon-verified)
- **GB206 (`0x01b6`):** `0x2d04` (RTX 5060 Ti), `0x2d05` (RTX 5060), `0x2d30` (RTX PRO 2000 Blackwell)
- **GB207 (`0x01b7`):** `0x2d83` (RTX 5050)

## Remaining Multi-SKU Hardware Verification Notes
1. **`nvgpu-apple-kext/compute/src/nvgpu_gsp.c` (`gsp_fw_heap`, line ~1622):** Scale `gsp_fw_heap` dynamically by VRAM size read from `NV_PFB_PRI_MMU_LOCAL_MEMORY_RANGE` (matching `kgspCalculateFbTaxSize` in `open-gpu-kernel-modules 620.85.02`, e.g., ~130 MB for 8 GB, 178 MB for 12 GB, 210 MB for 16 GB, 322 MB for 32 GB, and higher for 48–96 GB RTX PRO Blackwell cards) when bringing up non-12 GB SKUs on bare-metal macOS GSP-RM (`nv-vm` Linux guest `nvidia.ko` already scales this automatically).
2. **`nvgpu-apple-kext/compute/src/nvgpu_vk.c` (Async Copy Engine LCE topology):** `GB205` uses `COPY0` (`engineType=9`), `COPY4` (`engineType=13`), and `COPY5` (`engineType=14`); verify populated LCEs via GSP-RM CE caps when testing `GB202`/`GB203`/`GB206`/`GB207` on bare-metal macOS GSP-RM / CUDA 13.
