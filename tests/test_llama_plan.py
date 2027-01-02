#!/usr/bin/env python3
"""
Offline unit test suite for:
  1. scripts/nvgpu_llama_plan.py (GGUF v2/v3 header parser + VRAM/iSWA hybrid split solver)
  2. scripts/nvgpu (`llama plan|serve|bench` auto-split & `compute init --profile`)
  3. scripts/nvgpu-clang-cuda (macOS arm64 sm_120a Clang+CUDA 13 flag translation)
  4. scripts/nvgpu_firmware.py (optional Pro/Media library extraction into VM overlay)

Strictly offline: never starts nv-vm or nvgpu-brokerd and never touches /tmp/nvgpu_*.sock.
"""

from __future__ import annotations

import gzip
import io
import json
import os
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))

import nvgpu_firmware  # noqa: E402
import nvgpu_llama_plan as planner  # noqa: E402

REAL_MUSE_GGUF = Path("/Users/romanliutikov/Downloads/Muse-Glimmer-1.5-30B-Uncensored-Q4_K_M.gguf")


def _pack_gguf_str(s: str) -> bytes:
    raw = s.encode("utf-8")
    return struct.pack("<Q", len(raw)) + raw


def write_synthetic_gguf(
    dst: Path,
    *,
    kv_entries: list[tuple[str, int, object]],
    total_size_bytes: int,
    version: int = 3,
) -> None:
    """Write a minimal valid GGUF v2/v3 header and sparse-truncate to total_size_bytes."""
    buf = bytearray()
    buf += b"GGUF"
    buf += struct.pack("<IQQ", version, 0, len(kv_entries))

    scalar_fmt = {
        4: "<I",
        5: "<i",
        6: "<f",
        7: "<?",
        10: "<Q",
    }
    for key, vtype, val in kv_entries:
        buf += _pack_gguf_str(key)
        buf += struct.pack("<I", vtype)
        if vtype == 8:
            assert isinstance(val, str)
            buf += _pack_gguf_str(val)
        elif vtype == 9:
            assert isinstance(val, tuple) and len(val) == 2
            elem_type, items = val
            buf += struct.pack("<IQ", elem_type, len(items))
            efmt = scalar_fmt[elem_type]
            for it in items:
                buf += struct.pack(efmt, it)
        else:
            buf += struct.pack(scalar_fmt[vtype], val)

    with dst.open("wb") as f:
        f.write(buf)
        if total_size_bytes > len(buf):
            f.truncate(total_size_bytes)


class TestMuseGlimmerRealGGUF(unittest.TestCase):
    @unittest.skipUnless(REAL_MUSE_GGUF.is_file(), f"Real GGUF fixture not present at {REAL_MUSE_GGUF}")
    def test_muse_glimmer_metadata_and_splits(self) -> None:
        meta = planner.parse_gguf_metadata(REAL_MUSE_GGUF)
        self.assertEqual(meta.arch, "muse-glimmer")
        self.assertEqual(meta.block_count, 52)
        self.assertEqual(meta.swa_layers, 39)
        self.assertEqual(meta.global_layers, 13)
        self.assertEqual(meta.n_swa, 2048)
        self.assertEqual(meta.head_count, 32)
        self.assertEqual(meta.head_count_kv, 2)
        self.assertEqual(meta.key_length, 128)
        self.assertEqual(meta.value_length, 128)

        # 1. ctx = 4096 (f16, 12227 MiB RTX 5070 + 48 GiB Mac) -> hybrid CUDA0,MTL0 in 64..71%
        p_4k = planner.plan_llama_split(
            REAL_MUSE_GGUF,
            ctx=4096,
            cache_type_k="f16",
            cache_type_v="f16",
            vram_mib=12227,
            mtl_mib=49152,
        )
        self.assertEqual(p_4k.mode, "hybrid")
        self.assertGreaterEqual(p_4k.cuda_pct, 64)
        self.assertLessEqual(p_4k.cuda_pct, 71)
        self.assertIn("CUDA0,MTL0", p_4k.recommended_args)
        self.assertIn(f"{p_4k.cuda_pct},{100 - p_4k.cuda_pct}", p_4k.recommended_args)

        # 2. ctx = 262144 (f16, 12227 MiB RTX 5070) -> global KV == 3328.0 MiB, CUDA0 share in 50..57%
        p_256k_f16 = planner.plan_llama_split(
            REAL_MUSE_GGUF,
            ctx=262144,
            cache_type_k="f16",
            cache_type_v="f16",
            vram_mib=12227,
            mtl_mib=49152,
        )
        self.assertAlmostEqual(p_256k_f16.global_kv_mib, 3328.0, places=3)
        self.assertAlmostEqual(p_256k_f16.swa_kv_mib, 97.5, places=3)
        self.assertEqual(p_256k_f16.swa_cells, 2560)
        self.assertEqual(p_256k_f16.mode, "hybrid")
        self.assertGreaterEqual(p_256k_f16.cuda_pct, 50)
        self.assertLessEqual(p_256k_f16.cuda_pct, 57)

        # 3. ctx = 262144 (q8_0, 12227 MiB RTX 5070) -> global KV == 1768.0 MiB, higher CUDA0 share in 57..64%
        p_256k_q8 = planner.plan_llama_split(
            REAL_MUSE_GGUF,
            ctx=262144,
            cache_type_k="q8_0",
            cache_type_v="q8_0",
            vram_mib=12227,
            mtl_mib=49152,
            user_forced_kv=True,
        )
        self.assertAlmostEqual(p_256k_q8.global_kv_mib, 1768.0, places=3)
        self.assertEqual(p_256k_q8.mode, "hybrid")
        self.assertGreaterEqual(p_256k_q8.cuda_pct, 57)
        self.assertLessEqual(p_256k_q8.cuda_pct, 64)
        self.assertGreater(p_256k_q8.cuda_pct, p_256k_f16.cuda_pct)

        # 4. --auto-kv at ctx = 262144 promotes f16 -> q8_0 automatically
        p_auto_kv = planner.plan_llama_split(
            REAL_MUSE_GGUF,
            ctx=262144,
            vram_mib=12227,
            mtl_mib=49152,
            auto_kv=True,
        )
        self.assertEqual(p_auto_kv.cache_type_k, "q8_0")
        self.assertEqual(p_auto_kv.cache_type_v, "q8_0")
        self.assertIn("-ctk", p_auto_kv.recommended_args)
        self.assertIn("q8_0", p_auto_kv.recommended_args)

        # 5. ctx = 8192 on simulated 32607 MiB RTX 5090 -> 100% single-GPU CUDA0
        p_5090 = planner.plan_llama_split(
            REAL_MUSE_GGUF,
            ctx=8192,
            vram_mib=32607,
            mtl_mib=49152,
        )
        self.assertEqual(p_5090.mode, "cuda_only")
        self.assertEqual(p_5090.cuda_pct, 100)
        self.assertEqual(p_5090.mtl_pct, 0)
        self.assertEqual(p_5090.recommended_args, ["-dev", "CUDA0", "-ngl", "99", "-fa", "on"])


class TestSyntheticGGUFFixtures(unittest.TestCase):
    def test_7b_fits_100pct_on_5070_and_70b_selects_hybrid(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nvgpu_gguf_test_") as tmp_s:
            tmp = Path(tmp_s)

            # Standard non-SWA 7B Q4_K_M (~4350 MiB, 32 layers, GQA 32/8)
            m7b = tmp / "llama-7b-q4_k_m.gguf"
            write_synthetic_gguf(
                m7b,
                kv_entries=[
                    ("general.architecture", 8, "llama"),
                    ("general.name", 8, "Llama-3-8B-Q4_K_M"),
                    ("general.file_type", 4, 15),
                    ("llama.block_count", 4, 32),
                    ("llama.context_length", 4, 8192),
                    ("llama.embedding_length", 4, 4096),
                    ("llama.attention.head_count", 4, 32),
                    ("llama.attention.head_count_kv", 4, 8),
                ],
                total_size_bytes=int(4350 * 1024 * 1024),
                version=3,
            )
            plan_7b = planner.plan_llama_split(m7b, ctx=8192, vram_mib=12227, mtl_mib=32768)
            self.assertEqual(plan_7b.mode, "cuda_only")
            self.assertEqual(plan_7b.swa_layers, 0)
            self.assertEqual(plan_7b.global_layers, 32)
            self.assertAlmostEqual(plan_7b.total_kv_mib, 1024.0, places=3)
            self.assertEqual(plan_7b.recommended_args, ["-dev", "CUDA0", "-ngl", "99", "-fa", "on"])

            # Standard non-SWA 70B Q4_K_M (~40500 MiB, 80 layers, GQA 64/8)
            m70b = tmp / "llama-70b-q4_k_m.gguf"
            write_synthetic_gguf(
                m70b,
                kv_entries=[
                    ("general.architecture", 8, "llama"),
                    ("general.name", 8, "Llama-3-70B-Q4_K_M"),
                    ("general.file_type", 4, 15),
                    ("llama.block_count", 4, 80),
                    ("llama.context_length", 4, 131072),
                    ("llama.embedding_length", 4, 8192),
                    ("llama.attention.head_count", 4, 64),
                    ("llama.attention.head_count_kv", 4, 8),
                ],
                total_size_bytes=int(40500 * 1024 * 1024),
                version=3,
            )
            plan_70b = planner.plan_llama_split(m70b, ctx=8192, vram_mib=12227, mtl_mib=65536)
            self.assertEqual(plan_70b.mode, "hybrid")
            self.assertIn("-dev", plan_70b.recommended_args)
            self.assertEqual(plan_70b.recommended_args[1], "CUDA0,MTL0")
            self.assertIn("-ts", plan_70b.recommended_args)
            self.assertGreaterEqual(plan_70b.cuda_pct, 20)
            self.assertLessEqual(plan_70b.cuda_pct, 30)
            self.assertLessEqual(plan_70b.cuda_used_mib, plan_70b.usable_cuda_mib)
            self.assertLessEqual(plan_70b.mtl_used_mib, plan_70b.usable_mtl_mib)

    def test_gguf_v2_and_per_layer_head_count_kv_array(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nvgpu_gguf_v2_") as tmp_s:
            m_v2 = Path(tmp_s) / "nemotron-hybrid-v2.gguf"
            # 4 layers with heterogeneous head_count_kv = [8, 4, 0, 8]
            write_synthetic_gguf(
                m_v2,
                kv_entries=[
                    ("general.architecture", 8, "llama"),
                    ("general.name", 8, "Hybrid-GQA-v2"),
                    ("llama.block_count", 4, 4),
                    ("llama.context_length", 4, 16384),
                    ("llama.embedding_length", 4, 4096),
                    ("llama.attention.head_count", 4, 32),
                    ("llama.attention.head_count_kv", 9, (4, [8, 4, 0, 8])),
                ],
                total_size_bytes=512 * 1024 * 1024,
                version=2,
            )
            meta = planner.parse_gguf_metadata(m_v2)
            self.assertEqual(meta.gguf_version, 2)
            self.assertEqual(meta.head_count_kv_per_layer, [8, 4, 0, 8])
            plan = planner.plan_llama_split(m_v2, ctx=4096, vram_mib=12227, mtl_mib=32768)
            # Sum of KV heads across 4 layers = 20; per head per token K+V f16 = 128*2*2 = 512 B
            # 20 * 512 B * 4096 tokens = 40 MiB
            self.assertAlmostEqual(plan.total_kv_mib, 40.0, places=4)

    def test_ioreg_blackwell_pci_parser(self) -> None:
        sample_ioreg = """
        +-o IOPCIDevice@0
          |   "vendor-id" = <6b100000>
          |   "device-id" = <0c100000>
        +-o display@0
          |   "vendor-id" = <de100000>
          |   "device-id" = <852b0000>
        """
        parsed = planner.parse_ioreg_blackwell_device(sample_ioreg)
        self.assertIsNotNone(parsed)
        assert parsed is not None
        did, name, mib = parsed
        self.assertEqual(did, 0x2B85)
        self.assertIn("5090", name)
        self.assertEqual(mib, 32607)


class TestCLIIntegrationAndWrappers(unittest.TestCase):
    def test_cli_modes_and_nvgpu_llama_dry_run(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nvgpu_cli_test_") as tmp_s:
            tmp = Path(tmp_s)
            fake_bin_dir = tmp / "bin"
            fake_bin_dir.mkdir()
            for bname in ("llama-cli", "llama-server", "llama-bench"):
                bp = fake_bin_dir / bname
                bp.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                bp.chmod(0o755)

            m_big = tmp / "big-24g.gguf"
            write_synthetic_gguf(
                m_big,
                kv_entries=[
                    ("general.architecture", 8, "llama"),
                    ("general.name", 8, "Big-24G"),
                    ("llama.block_count", 4, 48),
                    ("llama.context_length", 4, 32768),
                    ("llama.embedding_length", 4, 5120),
                    ("llama.attention.head_count", 4, 40),
                    ("llama.attention.head_count_kv", 4, 8),
                ],
                total_size_bytes=20 * 1024 * 1024 * 1024,
                version=3,
            )

            # 1. --json CLI test
            res_json = subprocess.run(
                [sys.executable, str(SCRIPTS_DIR / "nvgpu_llama_plan.py"), "--json", "-m", str(m_big), "--vram-mib", "12227", "--mtl-mib", "49152"],
                check=True,
                capture_output=True,
                text=True,
            )
            payload = json.loads(res_json.stdout)
            self.assertEqual(payload["mode"], "hybrid")
            self.assertIn("-ts", payload["recommended_args"])

            # 2. `nvgpu llama serve` auto-split + default --host 127.0.0.1 --port 8080 (offline dry-run)
            env = dict(os.environ)
            env["NVGPU_LLAMA_BIN"] = str(fake_bin_dir)
            env["NVGPU_VRAM_MIB"] = "12227"
            env["NVGPU_MTL_MIB"] = "49152"
            env["NVGPU_LLAMA_DRY_RUN"] = "1"

            res_serve = subprocess.run(
                [str(SCRIPTS_DIR / "nvgpu"), "llama", "serve", "-m", str(m_big), "-c", "16384"],
                env=env,
                check=True,
                capture_output=True,
                text=True,
            )
            argv_lines = res_serve.stdout.strip().splitlines()
            self.assertEqual(argv_lines[0], str(fake_bin_dir / "llama-server"))
            self.assertIn("--host", argv_lines)
            self.assertIn("127.0.0.1", argv_lines)
            self.assertIn("--port", argv_lines)
            self.assertIn("8080", argv_lines)
            self.assertIn("-dev", argv_lines)
            self.assertIn("CUDA0,MTL0", argv_lines)
            self.assertIn("-ts", argv_lines)
            self.assertIn("[nvgpu] Auto-split plan", res_serve.stderr)

            # 3. User-specified -ts suppresses auto-split override
            res_explicit = subprocess.run(
                [str(SCRIPTS_DIR / "nvgpu"), "llama", "-m", str(m_big), "-dev", "CUDA0,MTL0", "-ts", "40,60"],
                env=env,
                check=True,
                capture_output=True,
                text=True,
            )
            exp_lines = res_explicit.stdout.strip().splitlines()
            self.assertEqual(exp_lines.count("-ts"), 1)
            self.assertIn("40,60", exp_lines)
            self.assertNotIn("[nvgpu] Auto-split plan", res_explicit.stderr)

    def test_nvgpu_clang_cuda_flag_translation(self) -> None:
        env = dict(os.environ)
        env["CLANG_CUDA_CXX"] = "/opt/homebrew/opt/llvm/bin/clang++"
        env["NVGPU_CUDA_ROOT"] = "/tmp"
        env["NVGPU_LIB"] = "/Library/Application Support/NVGPU/lib"
        res = subprocess.run(
            [
                sys.executable,
                str(SCRIPTS_DIR / "nvgpu-clang-cuda"),
                "--nvgpu-dry-run",
                "-use_fast_math",
                "-extended-lambda",
                "--offload-link",
                "-Xcompiler",
                "-Wall,-Wextra",
                "-lcudart_static",
                "-x",
                "cuda",
                "-c",
                "kernel.cu",
                "-o",
                "kernel.o",
            ],
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        cmd = json.loads(res.stdout)
        self.assertEqual(cmd[0], "/opt/homebrew/opt/llvm/bin/clang++")
        self.assertIn("--cuda-gpu-arch=sm_120a", cmd)
        self.assertIn("-fcuda-flush-denormals-to-zero", cmd)
        self.assertIn("-fcuda-approx-transcendentals", cmd)
        self.assertIn("-Wall", cmd)
        self.assertIn("-Wextra", cmd)
        self.assertIn("-lcudart", cmd)
        self.assertNotIn("-lcudart_static", cmd)
        self.assertNotIn("--offload-link", cmd)
        self.assertNotIn("-extended-lambda", cmd)

    def test_firmware_optional_pro_media_libs_extraction(self) -> None:
        ver = "620.85.02"

        def make_fake_run(path: Path, include_optional: bool) -> None:
            tar_buf = io.BytesIO()
            with tarfile.open(fileobj=tar_buf, mode="w") as tf:
                files = {
                    "firmware/gsp_ga10x.bin": b"GSP_BIN",
                    "firmware/ucodes_ga10x.bin": b"UCODES_BIN",
                    f"libcuda.so.{ver}": b"LIBCUDA",
                }
                if include_optional:
                    files[f"libnvoptix.so.{ver}"] = b"OPTIX"
                    files[f"libnvidia-encode.so.{ver}"] = b"NVENC"
                    files[f"libnvcuvid.so.{ver}"] = b"CUVID"
                    files[f"libnvidia-opticalflow.so.{ver}"] = b"OPTFLOW"
                for name, data in files.items():
                    ti = tarfile.TarInfo(name=name)
                    ti.size = len(data)
                    tf.addfile(ti, io.BytesIO(data))
            gz_payload = gzip.compress(tar_buf.getvalue())
            header = b"#!/bin/sh\nskip=3\nexit 0\n"
            path.write_bytes(header + gz_payload)

        for include_opt in (True, False):
            with tempfile.TemporaryDirectory(prefix="nvgpu_fw_opt_") as tmp_s:
                tmp = Path(tmp_s)
                fw_dir = tmp / "fw"
                vm_dir = tmp / "vm"
                fw_dir.mkdir()
                vm_dir.mkdir()
                # Create a tiny valid zstd frame for initrd_base.cpio.zst
                raw_base = tmp / "base.cpio"
                cw = nvgpu_firmware._CpioWriter(raw_base)
                cw.finish()
                nvgpu_firmware._zstd_compress_file(raw_base, vm_dir / "initrd_base.cpio.zst")

                run_file = tmp / f"NVIDIA-Linux-aarch64-{ver}.run"
                make_fake_run(run_file, include_optional=include_opt)
                nvgpu_firmware.extract_gsp_from_run(run_file, fw_dir, vm_dir=vm_dir, nv_ver=ver)

                self.assertTrue((fw_dir / "gsp_ga10x.bin").is_file())
                self.assertTrue((vm_dir / "nvidia_overlay.cpio.zst").is_file())
                self.assertTrue((vm_dir / "initrd_vkd.cpio").is_file())

                # Inspect overlay cpio text headers to confirm optional libs & symlinks when included
                zstd_lib = nvgpu_firmware.find_zstd_lib()
                if zstd_lib is not None:
                    with (vm_dir / "nvidia_overlay.cpio.zst").open("rb") as rf:
                        with nvgpu_firmware._ZstdStreamReader(rf, zstd_lib) as zr:
                            decompressed = io.BufferedReader(zr).read()
                    if include_opt:
                        self.assertIn(f"usr/lib/aarch64-linux-gnu/libnvoptix.so.{ver}".encode(), decompressed)
                        self.assertIn(b"usr/lib/aarch64-linux-gnu/libnvoptix.so.1", decompressed)
                        self.assertIn(b"usr/lib/aarch64-linux-gnu/libnvidia-encode.so.1", decompressed)
                        self.assertIn(b"usr/lib/aarch64-linux-gnu/libnvcuvid.so.1", decompressed)
                        self.assertIn(b"usr/lib/aarch64-linux-gnu/libnvidia-opticalflow.so.1", decompressed)
                    else:
                        self.assertNotIn(b"libnvoptix.so.1", decompressed)


if __name__ == "__main__":
    unittest.main(verbosity=2)
