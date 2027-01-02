#!/usr/bin/env python3
"""
Automatic GGUF v2/v3 metadata parser and VRAM-aware hybrid CUDA0 + Apple Metal (MTL0)
tensor-split planner for bare-metal llama.cpp on NVGPU (Blackwell GB20x eGPU + Apple Silicon).

Zero third-party dependencies. Reads only GGUF header KV metadata via mmap (never tensor weights).
"""

from __future__ import annotations

import argparse
import json
import mmap
import os
import re
import shlex
import struct
import subprocess
import sys
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

GGUF_MAGIC = b"GGUF"
SUPPORTED_GGUF_VERSIONS = (2, 3)

# GGUF scalar value type -> (struct format char, byte size)
_GGUF_SCALAR_FMT: dict[int, tuple[str, int]] = {
    0: ("B", 1),   # UINT8
    1: ("b", 1),   # INT8
    2: ("H", 2),   # UINT16
    3: ("h", 2),   # INT16
    4: ("I", 4),   # UINT32
    5: ("i", 4),   # INT32
    6: ("f", 4),   # FLOAT32
    7: ("?", 1),   # BOOL
    10: ("Q", 8),  # UINT64
    11: ("q", 8),  # INT64
    12: ("d", 8),  # FLOAT64
}
_GGUF_TYPE_STRING = 8
_GGUF_TYPE_ARRAY = 9

# Bytes per element for llama.cpp KV cache quantization types
KV_BYTES_PER_ELEM: dict[str, float] = {
    "f32": 4.0,
    "f16": 2.0,
    "bf16": 2.0,
    "q8_0": 34.0 / 32.0,   # 1.0625 B/elem (2B fp16 scale + 32x int8)
    "q5_1": 24.0 / 32.0,   # 0.75 B/elem
    "q5_0": 22.0 / 32.0,   # 0.6875 B/elem
    "q4_1": 20.0 / 32.0,   # 0.625 B/elem
    "q4_0": 18.0 / 32.0,   # 0.5625 B/elem (2B fp16 scale + 16B nibbles)
    "iq4_nl": 18.0 / 32.0, # 0.5625 B/elem
}

# Approximate bytes/weight for GGUF general.file_type (used only to refine CPU token_embd estimate)
_FTYPE_BPE_APPROX: dict[int, float] = {
    0: 4.0,    # ALL_F32
    1: 2.0,    # MOSTLY_F16
    2: 0.5625, # MOSTLY_Q4_0
    3: 0.625,  # MOSTLY_Q4_1
    7: 1.0625, # MOSTLY_Q8_0
    8: 0.6875, # MOSTLY_Q5_0
    9: 0.75,   # MOSTLY_Q5_1
    10: 0.35,  # MOSTLY_Q2_K
    11: 0.43,  # MOSTLY_Q3_K_S
    12: 0.46,  # MOSTLY_Q3_K_M
    13: 0.50,  # MOSTLY_Q3_K_L
    14: 0.56,  # MOSTLY_Q4_K_S
    15: 0.60,  # MOSTLY_Q4_K_M (token_embd typically Q6_K/Q4_K)
    16: 0.68,  # MOSTLY_Q5_K_S
    17: 0.71,  # MOSTLY_Q5_K_M
    18: 0.82,  # MOSTLY_Q6_K
    32: 2.0,   # MOSTLY_BF16
}

# Blackwell GB20x PCI device-id (vendor 0x10de) -> (GPU Name, Physical Usable VRAM in MiB)
BLACKWELL_PCI_DEVICES: dict[int, tuple[str, int]] = {
    0x2B85: ("NVIDIA GeForce RTX 5090", 32607),
    0x2B87: ("NVIDIA GeForce RTX 5090 D", 32607),
    0x2BB1: ("NVIDIA RTX PRO 6000 Blackwell", 97871),
    0x2BB4: ("NVIDIA RTX PRO 6000 Blackwell Max-Q", 97871),
    0x2BB3: ("NVIDIA RTX PRO 5000 Blackwell", 49140),
    0x2C02: ("NVIDIA GeForce RTX 5080", 16303),
    0x2C05: ("NVIDIA GeForce RTX 5070 Ti", 16303),
    0x2C31: ("NVIDIA RTX PRO 4500 Blackwell", 32607),
    0x2C34: ("NVIDIA RTX PRO 4000 Blackwell", 24455),
    0x2F04: ("NVIDIA GeForce RTX 5070", 12227),
    0x2D04: ("NVIDIA GeForce RTX 5060 Ti (16GB)", 16303),
    0x2D05: ("NVIDIA GeForce RTX 5060 (8GB)", 8151),
    0x2D30: ("NVIDIA RTX PRO 2000 Blackwell", 16303),
    0x2D83: ("NVIDIA GeForce RTX 5050 (8GB)", 8151),
}

# Named SKU presets (including 16GB vs 8GB RTX 5060 Ti sharing 0x2d04)
BLACKWELL_SKU_VRAM_MIB: dict[str, tuple[str, int]] = {
    "5090": ("NVIDIA GeForce RTX 5090", 32607),
    "5080": ("NVIDIA GeForce RTX 5080", 16303),
    "5070ti": ("NVIDIA GeForce RTX 5070 Ti", 16303),
    "5070": ("NVIDIA GeForce RTX 5070", 12227),
    "5060ti-16g": ("NVIDIA GeForce RTX 5060 Ti (16GB)", 16303),
    "5060ti-8g": ("NVIDIA GeForce RTX 5060 Ti (8GB)", 8151),
    "5060": ("NVIDIA GeForce RTX 5060 (8GB)", 8151),
    "5050": ("NVIDIA GeForce RTX 5050 (8GB)", 8151),
}

DEFAULT_OFFLINE_VRAM_MIB = 12227.0
CUBIN_OVERHEAD_MIB = 300.0
BASE_SCRATCH_OVERHEAD_MIB = 650.0


@dataclass
class GGUFMetadata:
    path: str
    gguf_version: int
    tensor_count: int
    kv_count: int
    file_size_bytes: int
    file_size_mib: float
    arch: str
    name: str
    file_type: int
    vocab_size: int
    block_count: int
    context_length: int
    embedding_length: int
    head_count: int | list[int]
    head_count_kv: int | list[int]
    head_count_kv_per_layer: list[int]
    key_length: int
    value_length: int
    n_swa: int
    swa_mask: list[bool]
    swa_layers: int
    global_layers: int


@dataclass
class SplitPlan:
    model_path: str
    model_name: str
    gguf_version: int
    file_size_bytes: int
    file_size_mib: float
    arch: str
    block_count: int
    context_length: int
    embedding_length: int
    head_count: int | list[int]
    head_count_kv: int | list[int]
    key_length: int
    value_length: int
    n_swa: int
    swa_layers: int
    global_layers: int
    swa_cells: int
    ctx: int
    ubatch: int
    cache_type_k: str
    cache_type_v: str
    global_kv_mib: float
    swa_kv_mib: float
    total_kv_mib: float
    gpu_name: str
    gpu_device_id: str | None
    vram_mib: float
    usable_cuda_mib: float
    overhead_mib: float
    vmm_active: bool
    safety_margin_pct: float
    mtl_mib: float
    usable_mtl_mib: float
    mode: str  # "cuda_only" | "hybrid"
    cuda_pct: int
    mtl_pct: int
    cuda_layers: int
    mtl_layers: int
    cuda_swa_layers: int
    cuda_global_layers: int
    cuda_weights_mib: float
    cuda_kv_mib: float
    cuda_used_mib: float
    mtl_weights_mib: float
    mtl_kv_mib: float
    mtl_used_mib: float
    recommended_args: list[str] = field(default_factory=list)
    tip: str | None = None
    warnings: list[str] = field(default_factory=list)

    @property
    def recommended_cli(self) -> str:
        return " ".join(shlex.quote(a) for a in self.recommended_args)

    def to_dict(self) -> dict[str, Any]:
        d = asdict(self)
        d["recommended_cli"] = self.recommended_cli
        return d


def _normalize_per_layer_ints(raw: Any, block_count: int, field_name: str) -> tuple[int | list[int], list[int]]:
    if isinstance(raw, (list, tuple)):
        if not raw:
            raise ValueError(f"GGUF field '{field_name}' is an empty array")
        vals = [int(x) for x in raw]
        expanded = [vals[i % len(vals)] for i in range(block_count)]
        if len(set(expanded)) == 1:
            return expanded[0], expanded
        return expanded, expanded
    scalar = int(raw)
    return scalar, [scalar] * block_count


def _resolve_swa_mask(sliding_window: int, raw_pattern: Any, block_count: int) -> list[bool]:
    if sliding_window <= 0 or block_count <= 0:
        return [False] * max(0, block_count)
    if isinstance(raw_pattern, (list, tuple)) and len(raw_pattern) > 0:
        return [bool(raw_pattern[i % len(raw_pattern)]) for i in range(block_count)]
    if isinstance(raw_pattern, int) and not isinstance(raw_pattern, bool):
        if raw_pattern <= 1:
            return [False] * block_count
        return [((i + 1) % raw_pattern) != 0 for i in range(block_count)]
    # Positive sliding_window without explicit pattern => pure SWA across all blocks
    return [True] * block_count


def parse_gguf_metadata(model_path: str | Path) -> GGUFMetadata:
    """Fast GGUF v2/v3 header KV parser. Reads only header KV pairs via mmap; never touches tensor weights."""
    p = Path(model_path)
    if not p.is_file():
        raise FileNotFoundError(f"GGUF model file not found: {p}")
    file_size = p.stat().st_size
    if file_size < 24:
        raise ValueError(f"File too small to be a valid GGUF archive ({file_size} bytes): {p}")

    with p.open("rb") as f:
        mm = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        try:
            if mm[:4] != GGUF_MAGIC:
                raise ValueError(f"Invalid GGUF magic {bytes(mm[:4])!r} in {p}")

            ver_le = struct.unpack_from("<I", mm, 4)[0]
            endian = "<"
            version = ver_le
            if (ver_le & 0xFFFF) == 0 and ver_le != 0:
                endian = ">"
                version = struct.unpack_from(">I", mm, 4)[0]
            if version not in SUPPORTED_GGUF_VERSIONS:
                raise ValueError(f"Unsupported GGUF version {version} (expected 2 or 3) in {p}")

            u32 = struct.Struct(f"{endian}I").unpack_from
            u64 = struct.Struct(f"{endian}Q").unpack_from
            iq = struct.Struct(f"{endian}IQ").unpack_from
            iqq = struct.Struct(f"{endian}QQ").unpack_from

            tensor_count, kv_count = iqq(mm, 8)
            pos = 24
            kv: dict[str, Any] = {}
            vocab_size = 0

            def skip_val(vt: int) -> None:
                nonlocal pos
                if vt == _GGUF_TYPE_STRING:
                    slen = u64(mm, pos)[0]
                    pos += 8 + slen
                elif vt == _GGUF_TYPE_ARRAY:
                    et, cnt = iq(mm, pos)
                    pos += 12
                    if et in _GGUF_SCALAR_FMT:
                        pos += _GGUF_SCALAR_FMT[et][1] * cnt
                    elif et == _GGUF_TYPE_STRING:
                        cur = pos
                        for _ in range(cnt):
                            cur += 8 + u64(mm, cur)[0]
                        pos = cur
                    else:
                        for _ in range(cnt):
                            skip_val(et)
                elif vt in _GGUF_SCALAR_FMT:
                    pos += _GGUF_SCALAR_FMT[vt][1]
                else:
                    raise ValueError(f"Unknown GGUF value type {vt} at offset {pos}")

            def read_val(vt: int) -> Any:
                nonlocal pos
                if vt == _GGUF_TYPE_STRING:
                    slen = u64(mm, pos)[0]
                    pos += 8
                    s = mm[pos : pos + slen].decode("utf-8", errors="replace")
                    pos += slen
                    return s
                if vt == _GGUF_TYPE_ARRAY:
                    et, cnt = iq(mm, pos)
                    pos += 12
                    if et in _GGUF_SCALAR_FMT:
                        ch, sz = _GGUF_SCALAR_FMT[et]
                        vals = list(struct.unpack_from(f"{endian}{cnt}{ch}", mm, pos))
                        pos += sz * cnt
                        return vals
                    return [read_val(et) for _ in range(cnt)]
                if vt in _GGUF_SCALAR_FMT:
                    ch, sz = _GGUF_SCALAR_FMT[vt]
                    val = struct.unpack_from(f"{endian}{ch}", mm, pos)[0]
                    pos += sz
                    return val
                raise ValueError(f"Unknown GGUF value type {vt} at offset {pos}")

            for _ in range(kv_count):
                klen = u64(mm, pos)[0]
                pos += 8
                raw_key = mm[pos : pos + klen]
                pos += klen
                vt = u32(mm, pos)[0]
                pos += 4

                if raw_key.startswith(b"tokenizer."):
                    if raw_key == b"tokenizer.ggml.tokens" and vt == _GGUF_TYPE_ARRAY:
                        vocab_size = iq(mm, pos)[1]
                    skip_val(vt)
                    continue
                if raw_key.startswith(b"general.license"):
                    skip_val(vt)
                    continue

                key = raw_key.decode("utf-8", errors="replace")
                kv[key] = read_val(vt)
        finally:
            mm.close()

    arch = str(kv.get("general.architecture", "")).strip()
    if not arch:
        raise ValueError(f"Missing 'general.architecture' in GGUF metadata: {p}")

    name = str(kv.get("general.name", "")).strip() or p.stem
    file_type = int(kv.get("general.file_type", -1))

    if f"{arch}.block_count" not in kv:
        raise ValueError(f"Missing '{arch}.block_count' in GGUF metadata: {p}")
    if f"{arch}.embedding_length" not in kv:
        raise ValueError(f"Missing '{arch}.embedding_length' in GGUF metadata: {p}")
    if f"{arch}.attention.head_count" not in kv:
        raise ValueError(f"Missing '{arch}.attention.head_count' in GGUF metadata: {p}")

    block_count = int(kv[f"{arch}.block_count"])
    if block_count <= 0:
        raise ValueError(f"Invalid block_count={block_count} in {p}")
    context_length = int(kv.get(f"{arch}.context_length", 8192))
    embedding_length = int(kv[f"{arch}.embedding_length"])

    hc_repr, hc_layers = _normalize_per_layer_ints(
        kv[f"{arch}.attention.head_count"], block_count, f"{arch}.attention.head_count"
    )
    raw_hkv = kv.get(f"{arch}.attention.head_count_kv", hc_repr)
    hkv_repr, hkv_layers = _normalize_per_layer_ints(
        raw_hkv, block_count, f"{arch}.attention.head_count_kv"
    )

    max_hc = max(hc_layers) if hc_layers else 1
    default_head_dim = (embedding_length // max_hc) if max_hc > 0 else 128
    key_length = int(kv.get(f"{arch}.attention.key_length", default_head_dim))
    value_length = int(kv.get(f"{arch}.attention.value_length", key_length))

    if vocab_size <= 0 and f"{arch}.vocab_size" in kv:
        vocab_size = int(kv[f"{arch}.vocab_size"])

    n_swa = int(kv.get(f"{arch}.attention.sliding_window", 0) or 0)
    raw_swa_pat = kv.get(f"{arch}.attention.sliding_window_pattern")
    swa_mask = _resolve_swa_mask(n_swa, raw_swa_pat, block_count)
    swa_layers = sum(1 for is_s in swa_mask if is_s)
    global_layers = block_count - swa_layers

    return GGUFMetadata(
        path=str(p),
        gguf_version=version,
        tensor_count=int(tensor_count),
        kv_count=int(kv_count),
        file_size_bytes=file_size,
        file_size_mib=file_size / (1024.0 * 1024.0),
        arch=arch,
        name=name,
        file_type=file_type,
        vocab_size=vocab_size,
        block_count=block_count,
        context_length=context_length,
        embedding_length=embedding_length,
        head_count=hc_repr,
        head_count_kv=hkv_repr,
        head_count_kv_per_layer=hkv_layers,
        key_length=key_length,
        value_length=value_length,
        n_swa=n_swa if swa_layers > 0 else 0,
        swa_mask=swa_mask,
        swa_layers=swa_layers,
        global_layers=global_layers,
    )


def detect_apple_unified_mib(override_mib: float | None = None) -> float:
    if override_mib is not None and override_mib > 0:
        return float(override_mib)
    env_val = os.environ.get("NVGPU_MTL_MIB", "").strip()
    if env_val:
        return float(env_val)
    try:
        out = subprocess.check_output(["/usr/sbin/sysctl", "-n", "hw.memsize"], text=True, timeout=2.0).strip()
        return int(out) / (1024.0 * 1024.0)
    except Exception:
        return 16384.0


def parse_ioreg_blackwell_device(ioreg_text: str) -> tuple[int, str, int] | None:
    """Extract NVIDIA (vendor 0x10de) Blackwell PCI device-id from macOS ioreg IOPCIDevice output."""
    # IOPCIDevice blocks emit 4-byte little-endian data blobs, e.g.:
    #   "vendor-id" = <de100000>
    #   "device-id" = <042f0000>
    blocks = re.split(r"\+-o\s+", ioreg_text)
    found_unknown_nv: int | None = None
    for blk in blocks:
        m_vid = re.search(r'"vendor-id"\s*=\s*<([0-9a-fA-F]{8})>', blk)
        m_did = re.search(r'"device-id"\s*=\s*<([0-9a-fA-F]{8})>', blk)
        if not (m_vid and m_did):
            continue
        vid = struct.unpack("<I", bytes.fromhex(m_vid.group(1)))[0]
        if vid != 0x10DE:
            continue
        did = struct.unpack("<I", bytes.fromhex(m_did.group(1)))[0]
        if did in BLACKWELL_PCI_DEVICES:
            name, mib = BLACKWELL_PCI_DEVICES[did]
            return did, name, mib
        found_unknown_nv = did
    if found_unknown_nv is not None:
        return found_unknown_nv, f"NVIDIA Blackwell GPU (0x{found_unknown_nv:04x})", int(DEFAULT_OFFLINE_VRAM_MIB)
    return None


def detect_blackwell_vram(
    override_mib: float | None = None,
    sku_override: str | None = None,
) -> tuple[float, str, str | None]:
    """Return (vram_mib, gpu_name, hex_device_id_or_none) without touching brokerd or nv-vm."""
    if override_mib is not None and override_mib > 0:
        return float(override_mib), "Blackwell eGPU (override)", None

    if sku_override:
        key = sku_override.strip().lower().replace(" ", "").replace("_", "-")
        if key in BLACKWELL_SKU_VRAM_MIB:
            name, mib = BLACKWELL_SKU_VRAM_MIB[key]
            return float(mib), name, None

    env_val = os.environ.get("NVGPU_VRAM_MIB", "").strip()
    if env_val:
        mib_f = float(env_val)
        return mib_f, "Blackwell eGPU (env)", None

    try:
        out = subprocess.check_output(
            ["/usr/sbin/ioreg", "-r", "-c", "IOPCIDevice", "-l"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=2.5,
        )
        parsed = parse_ioreg_blackwell_device(out)
        if parsed is not None:
            did, name, mib = parsed
            return float(mib), name, f"0x{did:04x}"
    except Exception:
        pass

    return DEFAULT_OFFLINE_VRAM_MIB, "NVIDIA GeForce RTX 5070 (offline default)", None


def compute_swa_cells(ctx: int, n_swa: int, ubatch: int) -> int:
    if n_swa <= 0:
        return ctx
    padded = ((n_swa + ubatch + 255) // 256) * 256
    return min(ctx, padded)


def _estimate_repeating_weights_mib(meta: GGUFMetadata) -> float:
    """
    Estimate repeating transformer block weights in MiB.
    In llama.cpp (-sm layer), token_embd.weight always stays on CPU (Unified Memory)
    and output.weight lands on the final GPU device (MTL0 in hybrid CUDA0,MTL0 mode).
    """
    total = meta.file_size_mib
    n = meta.block_count
    if meta.vocab_size > 0 and meta.embedding_length > 0:
        bpe = _FTYPE_BPE_APPROX.get(meta.file_type, 0.60)
        embd_mib = min(total * 0.15, (meta.vocab_size * meta.embedding_length * bpe) / (1024.0 * 1024.0))
        return max(total * 0.50, (total - embd_mib) * (n / (n + 1.0)))
    return total * (n / (n + 2.0))


def _solve_for_kv_types(
    meta: GGUFMetadata,
    *,
    ctx: int,
    ubatch: int,
    ctk: str,
    ctv: str,
    vram_mib: float,
    gpu_name: str,
    gpu_device_id: str | None,
    mtl_mib: float,
    vmm: bool,
) -> SplitPlan:
    ctk_low = ctk.lower()
    ctv_low = ctv.lower()
    if ctk_low not in KV_BYTES_PER_ELEM:
        raise ValueError(f"Unsupported --cache-type-k '{ctk}'. Supported: {', '.join(KV_BYTES_PER_ELEM)}")
    if ctv_low not in KV_BYTES_PER_ELEM:
        raise ValueError(f"Unsupported --cache-type-v '{ctv}'. Supported: {', '.join(KV_BYTES_PER_ELEM)}")

    bpe_k = KV_BYTES_PER_ELEM[ctk_low]
    bpe_v = KV_BYTES_PER_ELEM[ctv_low]
    swa_cells = compute_swa_cells(ctx, meta.n_swa, ubatch)

    layer_kv_mib: list[float] = []
    global_kv_bytes = 0.0
    swa_kv_bytes = 0.0
    for il in range(meta.block_count):
        is_swa = meta.swa_mask[il]
        cells = swa_cells if is_swa else ctx
        h_kv = meta.head_count_kv_per_layer[il]
        row_bytes = h_kv * (meta.key_length * bpe_k + meta.value_length * bpe_v)
        l_bytes = cells * row_bytes
        layer_kv_mib.append(l_bytes / (1024.0 * 1024.0))
        if is_swa:
            swa_kv_bytes += l_bytes
        else:
            global_kv_bytes += l_bytes

    global_kv_mib = global_kv_bytes / (1024.0 * 1024.0)
    swa_kv_mib = swa_kv_bytes / (1024.0 * 1024.0)
    total_kv_mib = global_kv_mib + swa_kv_mib

    scratch_mib = BASE_SCRATCH_OVERHEAD_MIB * max(1.0, ubatch / 512.0)
    overhead_mib = CUBIN_OVERHEAD_MIB + scratch_mib
    safety_margin = 0.05 if vmm else 0.08
    usable_cuda_mib = vram_mib * (1.0 - safety_margin)
    usable_mtl_mib = mtl_mib * 0.75

    warnings: list[str] = []

    # Case A: Fits 100% on CUDA0 (fastest possible, zero cross-bus handoff)
    full_cuda_used = meta.file_size_mib + total_kv_mib + overhead_mib
    if full_cuda_used <= usable_cuda_mib:
        args = ["-dev", "CUDA0", "-ngl", "99", "-fa", "on"]
        return SplitPlan(
            model_path=meta.path,
            model_name=meta.name,
            gguf_version=meta.gguf_version,
            file_size_bytes=meta.file_size_bytes,
            file_size_mib=meta.file_size_mib,
            arch=meta.arch,
            block_count=meta.block_count,
            context_length=meta.context_length,
            embedding_length=meta.embedding_length,
            head_count=meta.head_count,
            head_count_kv=meta.head_count_kv,
            key_length=meta.key_length,
            value_length=meta.value_length,
            n_swa=meta.n_swa,
            swa_layers=meta.swa_layers,
            global_layers=meta.global_layers,
            swa_cells=swa_cells,
            ctx=ctx,
            ubatch=ubatch,
            cache_type_k=ctk_low,
            cache_type_v=ctv_low,
            global_kv_mib=global_kv_mib,
            swa_kv_mib=swa_kv_mib,
            total_kv_mib=total_kv_mib,
            gpu_name=gpu_name,
            gpu_device_id=gpu_device_id,
            vram_mib=vram_mib,
            usable_cuda_mib=usable_cuda_mib,
            overhead_mib=overhead_mib,
            vmm_active=vmm,
            safety_margin_pct=safety_margin * 100.0,
            mtl_mib=mtl_mib,
            usable_mtl_mib=usable_mtl_mib,
            mode="cuda_only",
            cuda_pct=100,
            mtl_pct=0,
            cuda_layers=meta.block_count,
            mtl_layers=0,
            cuda_swa_layers=meta.swa_layers,
            cuda_global_layers=meta.global_layers,
            cuda_weights_mib=meta.file_size_mib,
            cuda_kv_mib=total_kv_mib,
            cuda_used_mib=full_cuda_used,
            mtl_weights_mib=0.0,
            mtl_kv_mib=0.0,
            mtl_used_mib=0.0,
            recommended_args=args,
            warnings=warnings,
        )

    # Case B: Hybrid CUDA0 + MTL0 layer split
    repeating_weights_mib = _estimate_repeating_weights_mib(meta)
    n_blocks = meta.block_count

    best_both: tuple[int, list[int], float, float] | None = None
    best_cuda_only: tuple[int, list[int], float, float] | None = None
    fallback_p10: tuple[int, list[int], float, float] | None = None

    for p in range(10, 96):
        # Exact llama.cpp std::upper_bound layer assignment for -ngl 99 -sm layer -ts p,(100-p)
        cuda_idxs = [il for il in range(n_blocks) if (il / float(n_blocks + 1)) < (p / 100.0)]
        k_cuda = len(cuda_idxs)
        cuda_w = repeating_weights_mib * (k_cuda / float(n_blocks))
        cuda_kv = sum(layer_kv_mib[il] for il in cuda_idxs)
        cuda_used = cuda_w + cuda_kv + overhead_mib

        mtl_w = meta.file_size_mib - cuda_w
        mtl_kv = total_kv_mib - cuda_kv
        mtl_used = mtl_w + mtl_kv

        cand = (p, cuda_idxs, cuda_w, cuda_kv)
        if p == 10:
            fallback_p10 = cand
        if cuda_used <= usable_cuda_mib:
            best_cuda_only = cand
            if mtl_used <= usable_mtl_mib:
                best_both = cand

    if best_both is not None:
        chosen = best_both
    elif best_cuda_only is not None:
        chosen = best_cuda_only
        p_c, _, cw_c, ckv_c = chosen
        mtl_need = (meta.file_size_mib - cw_c) + (total_kv_mib - ckv_c)
        warnings.append(
            f"MTL0 share ({mtl_need:.0f} MiB) exceeds 75% Apple Unified Memory cap ({usable_mtl_mib:.0f} MiB); "
            f"consider reducing --ctx or using -ctk q8_0 -ctv q8_0."
        )
    else:
        assert fallback_p10 is not None
        chosen = fallback_p10
        warnings.append(
            f"Minimum 10% CUDA0 split exceeds usable eGPU VRAM ({usable_cuda_mib:.0f} MiB); "
            f"reduce --ctx or use a smaller quantization."
        )

    p_cuda, cuda_idxs, cuda_w, cuda_kv = chosen
    p_mtl = 100 - p_cuda
    k_cuda = len(cuda_idxs)
    k_mtl = n_blocks - k_cuda
    cuda_swa = sum(1 for il in cuda_idxs if meta.swa_mask[il])
    cuda_glb = k_cuda - cuda_swa
    cuda_used = cuda_w + cuda_kv + overhead_mib
    mtl_w = meta.file_size_mib - cuda_w
    mtl_kv = total_kv_mib - cuda_kv
    mtl_used = mtl_w + mtl_kv

    args = [
        "-dev",
        "CUDA0,MTL0",
        "-ngl",
        "99",
        "-sm",
        "layer",
        "-ts",
        f"{p_cuda},{p_mtl}",
        "-fa",
        "on",
    ]

    return SplitPlan(
        model_path=meta.path,
        model_name=meta.name,
        gguf_version=meta.gguf_version,
        file_size_bytes=meta.file_size_bytes,
        file_size_mib=meta.file_size_mib,
        arch=meta.arch,
        block_count=meta.block_count,
        context_length=meta.context_length,
        embedding_length=meta.embedding_length,
        head_count=meta.head_count,
        head_count_kv=meta.head_count_kv,
        key_length=meta.key_length,
        value_length=meta.value_length,
        n_swa=meta.n_swa,
        swa_layers=meta.swa_layers,
        global_layers=meta.global_layers,
        swa_cells=swa_cells,
        ctx=ctx,
        ubatch=ubatch,
        cache_type_k=ctk_low,
        cache_type_v=ctv_low,
        global_kv_mib=global_kv_mib,
        swa_kv_mib=swa_kv_mib,
        total_kv_mib=total_kv_mib,
        gpu_name=gpu_name,
        gpu_device_id=gpu_device_id,
        vram_mib=vram_mib,
        usable_cuda_mib=usable_cuda_mib,
        overhead_mib=overhead_mib,
        vmm_active=vmm,
        safety_margin_pct=safety_margin * 100.0,
        mtl_mib=mtl_mib,
        usable_mtl_mib=usable_mtl_mib,
        mode="hybrid",
        cuda_pct=p_cuda,
        mtl_pct=p_mtl,
        cuda_layers=k_cuda,
        mtl_layers=k_mtl,
        cuda_swa_layers=cuda_swa,
        cuda_global_layers=cuda_glb,
        cuda_weights_mib=cuda_w,
        cuda_kv_mib=cuda_kv,
        cuda_used_mib=cuda_used,
        mtl_weights_mib=mtl_w,
        mtl_kv_mib=mtl_kv,
        mtl_used_mib=mtl_used,
        recommended_args=args,
        warnings=warnings,
    )


def plan_llama_split(
    model_path: str | Path,
    *,
    ctx: int = 8192,
    cache_type_k: str = "f16",
    cache_type_v: str = "f16",
    ubatch: int = 512,
    vram_mib: float | None = None,
    mtl_mib: float | None = None,
    sku: str | None = None,
    vmm: bool = False,
    auto_kv: bool = False,
    user_forced_kv: bool = False,
) -> SplitPlan:
    if ctx <= 0:
        raise ValueError(f"--ctx must be positive (got {ctx})")
    if ubatch <= 0:
        raise ValueError(f"--ubatch must be positive (got {ubatch})")

    meta = parse_gguf_metadata(model_path)
    resolved_vram, gpu_name, gpu_did = detect_blackwell_vram(override_mib=vram_mib, sku_override=sku)
    resolved_mtl = detect_apple_unified_mib(override_mib=mtl_mib)

    base_plan = _solve_for_kv_types(
        meta,
        ctx=ctx,
        ubatch=ubatch,
        ctk=cache_type_k,
        ctv=cache_type_v,
        vram_mib=resolved_vram,
        gpu_name=gpu_name,
        gpu_device_id=gpu_did,
        mtl_mib=resolved_mtl,
        vmm=vmm,
    )

    # Check whether q8_0 KV quantization unlocks >= 5% more CUDA0 share (or rescues < 35% CUDA0) at ctx >= 65536
    if (
        ctx >= 65536
        and not user_forced_kv
        and base_plan.mode == "hybrid"
        and base_plan.cache_type_k in ("f16", "bf16")
        and base_plan.cache_type_v in ("f16", "bf16")
    ):
        q8_plan = _solve_for_kv_types(
            meta,
            ctx=ctx,
            ubatch=ubatch,
            ctk="q8_0",
            ctv="q8_0",
            vram_mib=resolved_vram,
            gpu_name=gpu_name,
            gpu_device_id=gpu_did,
            mtl_mib=resolved_mtl,
            vmm=vmm,
        )
        gain_pct = q8_plan.cuda_pct - base_plan.cuda_pct
        rel_layer_gain = (
            (q8_plan.cuda_layers - base_plan.cuda_layers) / float(base_plan.cuda_layers)
            if base_plan.cuda_layers > 0
            else 0.0
        )
        rescues_low = base_plan.cuda_pct < 35 and q8_plan.cuda_pct > base_plan.cuda_pct
        becomes_single = q8_plan.mode == "cuda_only"
        if gain_pct >= 5 or rel_layer_gain >= 0.05 or rescues_low or becomes_single:
            if auto_kv:
                q8_plan.recommended_args = list(q8_plan.recommended_args) + ["-ctk", "q8_0", "-ctv", "q8_0"]
                q8_plan.tip = (
                    f"Auto-enabled -ctk q8_0 -ctv q8_0 (KV {base_plan.total_kv_mib:.1f} -> {q8_plan.total_kv_mib:.1f} MiB, "
                    f"CUDA0 {base_plan.cuda_pct}% -> {q8_plan.cuda_pct}%)."
                )
                return q8_plan
            base_plan.tip = (
                f"Tip: pass -ctk q8_0 -ctv q8_0 (or --auto-kv) at ctx={ctx} to shrink KV from "
                f"{base_plan.total_kv_mib:.1f} to {q8_plan.total_kv_mib:.1f} MiB and boost CUDA0 share "
                f"from {base_plan.cuda_pct}% to {q8_plan.cuda_pct}%."
            )

    return base_plan


def filter_injected_args(recommended_args: list[str], existing_args: list[str]) -> list[str]:
    """Omit flags from recommended_args that the caller already specified in existing_args."""
    if not existing_args:
        return list(recommended_args)

    has_dev = False
    has_ngl = False
    has_sm = False
    has_ts = False
    has_fa = False
    has_ctk = False
    has_ctv = False

    for a in existing_args:
        if a in ("-dev", "--device") or a.startswith("--device="):
            has_dev = True
        elif a in ("-ngl", "--gpu-layers", "--n-gpu-layers") or a.startswith(("--gpu-layers=", "--n-gpu-layers=")):
            has_ngl = True
        elif a in ("-sm", "--split-mode") or a.startswith("--split-mode="):
            has_sm = True
        elif a in ("-ts", "--tensor-split") or a.startswith("--tensor-split="):
            has_ts = True
        elif a in ("-fa", "--flash-attn") or a.startswith("--flash-attn="):
            has_fa = True
        elif a in ("-ctk", "--cache-type-k") or a.startswith("--cache-type-k="):
            has_ctk = True
        elif a in ("-ctv", "--cache-type-v") or a.startswith("--cache-type-v="):
            has_ctv = True

    # If caller explicitly chose device or tensor split, never override their placement topology
    if has_dev or has_ts:
        return []

    filtered: list[str] = []
    i = 0
    while i < len(recommended_args):
        flag = recommended_args[i]
        val = recommended_args[i + 1] if (i + 1 < len(recommended_args)) else None
        skip = (
            (flag == "-dev" and has_dev)
            or (flag == "-ngl" and has_ngl)
            or (flag == "-sm" and has_sm)
            or (flag == "-ts" and has_ts)
            or (flag == "-fa" and has_fa)
            or (flag == "-ctk" and has_ctk)
            or (flag == "-ctv" and has_ctv)
        )
        if not skip:
            filtered.append(flag)
            if val is not None:
                filtered.append(val)
        i += 2
    return filtered


def format_human_summary(plan: SplitPlan) -> str:
    if plan.swa_layers > 0:
        layer_desc = (
            f"{plan.block_count} layers ({plan.global_layers} Global + {plan.swa_layers} iSWA "
            f"@ window={plan.n_swa}, swa_cells={plan.swa_cells})"
        )
        kv_desc = (
            f"{plan.total_kv_mib:.1f} MiB @ ctx={plan.ctx} (K={plan.cache_type_k}, V={plan.cache_type_v} | "
            f"Global {plan.global_kv_mib:.1f} MiB + SWA {plan.swa_kv_mib:.1f} MiB)"
        )
    else:
        layer_desc = f"{plan.block_count} layers (all Global attention)"
        kv_desc = f"{plan.total_kv_mib:.1f} MiB @ ctx={plan.ctx} (K={plan.cache_type_k}, V={plan.cache_type_v})"

    if plan.mode == "cuda_only":
        placement = f"100% CUDA0 Single-GPU ({plan.cuda_layers}/{plan.block_count} layers — zero cross-bus handoff)"
    else:
        placement = (
            f"Hybrid CUDA0 + MTL0 — {plan.cuda_pct}% CUDA0 ({plan.cuda_layers}/{plan.block_count} layers) / "
            f"{plan.mtl_pct}% MTL0 ({plan.mtl_layers}/{plan.block_count} layers + output)"
        )

    lines = [
        f"Model:        {plan.model_name} ({plan.file_size_mib:.1f} MiB, GGUF v{plan.gguf_version})",
        f"Architecture: {plan.arch} | {layer_desc}",
        f"KV Cache:     {kv_desc}",
        f"Hardware:     CUDA0: {plan.gpu_name} ({plan.vram_mib:.0f} MiB, usable {plan.usable_cuda_mib:.0f} MiB) | "
        f"MTL0: {plan.mtl_mib:.0f} MiB (75% cap {plan.usable_mtl_mib:.0f} MiB)",
        f"Placement:    {placement}",
        f"CUDA0 Budget: {plan.cuda_used_mib:.1f} / {plan.usable_cuda_mib:.1f} MiB "
        f"(weights {plan.cuda_weights_mib:.1f} + KV {plan.cuda_kv_mib:.1f} + overhead {plan.overhead_mib:.1f} MiB)",
        f"MTL0 Budget:  {plan.mtl_used_mib:.1f} / {plan.usable_mtl_mib:.1f} MiB "
        f"(weights {plan.mtl_weights_mib:.1f} + KV {plan.mtl_kv_mib:.1f} MiB)",
        f"Recommended:  {plan.recommended_cli}",
    ]
    if plan.tip:
        lines.append(f"Note:         {plan.tip}")
    for w in plan.warnings:
        lines.append(f"Warning:      {w}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    existing_args: list[str] = []
    if "--" in raw_argv:
        sep = raw_argv.index("--")
        existing_args = raw_argv[sep + 1 :]
        raw_argv = raw_argv[:sep]

    user_forced_kv = any(
        a in ("-ctk", "--cache-type-k", "-ctv", "--cache-type-v")
        or a.startswith(("--cache-type-k=", "--cache-type-v="))
        for a in (raw_argv + existing_args)
    )

    ap = argparse.ArgumentParser(
        description="GGUF v2/v3 metadata & VRAM-aware hybrid CUDA0 + Metal tensor-split planner for NVGPU."
    )
    ap.add_argument("-m", "--model", required=True, help="Path to .gguf model file")
    ap.add_argument("-c", "--ctx", "--ctx-size", dest="ctx", type=int, default=8192, help="Context size (default: 8192)")
    ap.add_argument(
        "-ctk",
        "--cache-type-k",
        default="f16",
        help="K cache type: f16|bf16|q8_0|q4_0|... (default: f16)",
    )
    ap.add_argument(
        "-ctv",
        "--cache-type-v",
        default="f16",
        help="V cache type: f16|bf16|q8_0|q4_0|... (default: f16)",
    )
    ap.add_argument("-ub", "--ubatch", "--ubatch-size", dest="ubatch", type=int, default=512, help="Physical ubatch size (default: 512)")
    ap.add_argument("--vram-mib", type=float, default=None, help="Override eGPU VRAM in MiB")
    ap.add_argument("--mtl-mib", type=float, default=None, help="Override Apple Unified Memory in MiB")
    ap.add_argument("--sku", default=None, help="Simulate Blackwell SKU (5090, 5080, 5070ti, 5070, 5060ti-16g, 5060ti-8g)")
    ap.add_argument(
        "--vmm",
        action="store_true",
        default=(os.environ.get("NVGPU_CUDA_VMM", "0") == "1"),
        help="Use tighter 5%% safety margin when CUDA VMM is active (default: 8%%)",
    )
    ap.add_argument(
        "--auto-kv",
        action="store_true",
        help="Automatically switch f16 KV to q8_0 at ctx >= 65536 when it boosts CUDA0 share by >= 5%%",
    )
    ap.add_argument("--human", dest="out_mode", action="store_const", const="human", default="human", help="Print human summary table (default)")
    ap.add_argument("--args", dest="out_mode", action="store_const", const="args", help="Print injected CLI flags, one per line")
    ap.add_argument("--json", dest="out_mode", action="store_const", const="json", help="Print structured JSON plan")

    args = ap.parse_args(raw_argv)

    plan = plan_llama_split(
        args.model,
        ctx=args.ctx,
        cache_type_k=args.cache_type_k,
        cache_type_v=args.cache_type_v,
        ubatch=args.ubatch,
        vram_mib=args.vram_mib,
        mtl_mib=args.mtl_mib,
        sku=args.sku,
        vmm=args.vmm,
        auto_kv=args.auto_kv,
        user_forced_kv=user_forced_kv,
    )

    if args.out_mode == "json":
        print(json.dumps(plan.to_dict(), indent=2))
    elif args.out_mode == "args":
        to_emit = filter_injected_args(plan.recommended_args, existing_args)
        for token in to_emit:
            print(token)
    else:
        print(format_human_summary(plan))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"[nvgpu-llama-plan] ERROR: {exc}", file=sys.stderr)
        raise SystemExit(1)
