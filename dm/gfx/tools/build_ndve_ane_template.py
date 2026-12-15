#!/usr/bin/env python3
# pyright: reportMissingImports=false
from __future__ import annotations
"""Generate the zero-weight CoreML MIL .mlpackage template header (dm/gfx/nvn/nvn_ndve_ane_tpl.h)
for Nintendo's 12-layer nn::ndve movie U-Net (960x540x16 -> 480x270x32 -> 240x135x64).

Zero Nintendo weights are ever embedded in the repository:
  1. Constructs the exact 12-layer topology matching dm/gfx/nvn/nvn_ndve.inc k_ndve_l[1..12].
  2. Temporarily fills each of the 24 parameter tensors with unique deterministic sentinel patterns
     to locate their exact byte offsets in Data/com.apple.CoreML/weights/weight.bin.
  3. Zeroes all 24 tensor payloads inside weight.bin before emitting C arrays (storing only the
     non-zero blob metadata chunks of weight.bin so the header stays ~15 KB instead of ~260 KB).
  4. At runtime, nvn_ane_compile_ndve() reconstructs the template, transposes the game's bound
     0x3c320 FP16 weight buffer into the 24 exact offsets, compiles via [MLModel compileModelAtURL:],
     and caches the resulting .mlmodelc on disk by SHA-256 of the 0x3c320 weights.

Usage on macOS 27.3+:
  uv run --no-project --python /opt/homebrew/bin/python3.13 \
    --with torch --with coremltools --with numpy \
    python3 -B dm/gfx/tools/build_ndve_ane_template.py dm/gfx/nvn/nvn_ndve_ane_tpl.h
"""

import argparse
import hashlib
import tempfile
from pathlib import Path
import numpy as np


def build_template(out_h: Path) -> None:
    import torch
    import torch.nn as nn
    import torch.nn.functional as F
    import coremltools as ct

    class NdveUNet(nn.Module):
        def __init__(self) -> None:
            super().__init__()
            self.l1 = nn.Conv2d(16, 16, 3, padding=1, bias=True)
            self.l2 = nn.Conv2d(16, 16, 3, padding=1, bias=True)
            self.l3 = nn.Conv2d(16, 32, 2, stride=2, padding=0, bias=True)
            self.l4 = nn.Conv2d(32, 32, 3, padding=1, bias=True)
            self.l5 = nn.Conv2d(32, 64, 2, stride=2, padding=0, bias=True)
            self.l6 = nn.Conv2d(64, 64, 3, padding=1, bias=True)
            self.l7 = nn.Conv2d(64, 64, 3, padding=1, bias=True)
            self.l8 = nn.ConvTranspose2d(64, 32, 2, stride=2, padding=0, bias=True)
            self.l9 = nn.Conv2d(32, 32, 3, padding=1, bias=True)
            self.l10 = nn.ConvTranspose2d(32, 16, 2, stride=2, padding=0, bias=True)
            self.l11 = nn.Conv2d(16, 16, 3, padding=1, bias=True)
            self.l12 = nn.Conv2d(16, 16, 3, padding=1, bias=True)

        def forward(self, x):
            a = F.relu(self.l1(x))
            s16 = F.relu(self.l2(a))
            b32 = F.relu(self.l3(s16))
            s32 = F.relu(self.l4(b32))
            c64 = F.relu(self.l5(s32))
            d64 = F.relu(self.l6(c64))
            c64_2 = F.relu(self.l7(d64))
            u32 = F.relu(self.l8(c64_2) + s32)
            e32 = F.relu(self.l9(u32))
            u16 = F.relu(self.l10(e32) + s16)
            x0 = F.relu(self.l11(u16))
            return self.l12(x0)

    # kind: 0 = Conv2d (OIHW), 1 = ConvTranspose2d (IOHW), 2 = bias (1D)
    net = NdveUNet().eval()
    layer_defs = [
        (1, 0, 16, 16, 3, net.l1),
        (2, 0, 16, 16, 3, net.l2),
        (3, 0, 16, 32, 2, net.l3),
        (4, 0, 32, 32, 3, net.l4),
        (5, 0, 32, 64, 2, net.l5),
        (6, 0, 64, 64, 3, net.l6),
        (7, 0, 64, 64, 3, net.l7),
        (8, 1, 64, 32, 2, net.l8),
        (9, 0, 32, 32, 3, net.l9),
        (10, 1, 32, 16, 2, net.l10),
        (11, 0, 16, 16, 3, net.l11),
        (12, 0, 16, 16, 3, net.l12),
    ]

    sentinels = {}
    with torch.no_grad():
        for li, kind, k_in, n_out, ks, mod in layer_defs:
            for is_b, p in ((0, mod.weight), (1, mod.bias)):
                rng = np.random.default_rng(50000 + li * 100 + is_b)
                arr = rng.uniform(-0.35, 0.35, size=p.shape).astype(np.float16)
                for j in range(min(16, arr.size)):
                    arr.flat[j] = np.float16((li * 19 + is_b * 11 + j * 0.0625) * 0.01 + 0.125)
                p.copy_(torch.from_numpy(arr.astype(np.float32)))
                sentinels[(li, is_b)] = arr.tobytes()

    with tempfile.TemporaryDirectory(prefix="ndve_tpl_") as td:
        pkg = Path(td) / "NdveTpl.mlpackage"
        x_ex = torch.zeros(1, 16, 540, 960, dtype=torch.float32)
        with torch.no_grad():
            traced = torch.jit.trace(net, x_ex)
        ml = ct.convert(
            traced,
            convert_to="mlprogram",
            inputs=[ct.TensorType(name="x", shape=(1, 16, 540, 960), dtype=np.float16)],
            outputs=[ct.TensorType(name="y", dtype=np.float16)],
            compute_precision=ct.precision.FLOAT16,
            minimum_deployment_target=ct.target.iOS18,
        )
        ml.save(str(pkg))

        wbin_rel = "Data/com.apple.CoreML/weights/weight.bin"
        wbin_path = pkg / wbin_rel
        wbin = bytearray(wbin_path.read_bytes())

        patches = []
        for li, kind, k_in, n_out, ks, mod in layer_defs:
            for is_b in (0, 1):
                pat = sentinels[(li, is_b)]
                pos = wbin.find(pat)
                if pos < 0:
                    raise SystemExit(f"Sentinel not found for layer {li} is_bias={is_b}")
                if wbin.find(pat, pos + 1) >= 0:
                    raise SystemExit(f"Duplicate sentinel match for layer {li} is_bias={is_b}")
                wbin[pos : pos + len(pat)] = b"\x00" * len(pat)
                patches.append((li, 2 if is_b else kind, k_in, n_out, ks, pos, len(pat)))

        # Extract compact non-zero metadata chunks from zeroed weight.bin
        chunks: list[tuple[int, bytes]] = []
        i = 0
        n = len(wbin)
        while i < n:
            if wbin[i] == 0:
                i += 1
                continue
            start = i
            while i < n:
                if wbin[i] == 0:
                    z = i
                    while z < n and wbin[z] == 0 and (z - i) < 16:
                        z += 1
                    if (z - i) >= 16 or z == n:
                        break
                    i = z
                else:
                    i += 1
            chunks.append((start, bytes(wbin[start:i])))

        # Collect all other template files in the .mlpackage (Manifest.json, model.mlmodel, etc.)
        other_files = []
        hasher = hashlib.sha256()
        for fpath in sorted(p for p in pkg.rglob("*") if p.is_file()):
            rel = fpath.relative_to(pkg).as_posix()
            if rel == wbin_rel:
                continue
            data = fpath.read_bytes()
            hasher.update(rel.encode("utf-8") + b"\0" + data)
            other_files.append((rel, data))
        hasher.update(bytes(wbin))
        tpl_hash = hasher.hexdigest()[:16]

    chunk_bytes = sum(len(d) for _, d in chunks)
    other_bytes = sum(len(d) for _, d in other_files)

    lines = [
        "// Generated by dm/gfx/tools/build_ndve_ane_template.py: do not edit",
        "// Zero-weight CoreML MIL .mlpackage template for nn::ndve 12-layer movie U-Net (960x540x16).",
        "// Contains ZERO Nintendo weights; runtime patches the game's bound 0x3c320 FP16 buffer into weight.bin.",
        f"// Template hash={tpl_hash}, static files={other_bytes} B, weight.bin={len(wbin)} B ({len(chunks)} metadata chunks, {chunk_bytes} B stored)",
        "#pragma once",
        "#include <stdint.h>",
        f'#define NDVE_ANE_TPL_HASH "{tpl_hash}"',
        f"#define NDVE_ANE_WBIN_SIZE {len(wbin)}u",
        f'#define NDVE_ANE_WBIN_REL "{wbin_rel}"',
        "",
    ]

    for idx, (rel, data) in enumerate(other_files):
        lines.append(f"// {rel} ({len(data)} bytes)")
        lines.append(f"static const unsigned char k_ndve_ane_tpl_file_{idx}[] = {{")
        for off in range(0, len(data), 16):
            row = ", ".join(f"0x{b:02x}" for b in data[off : off + 16])
            lines.append(f"    {row},")
        lines.append("};")
        lines.append("")

    lines.append("typedef struct {")
    lines.append("    const char *rel_path;")
    lines.append("    const unsigned char *data;")
    lines.append("    unsigned int len;")
    lines.append("} ndve_ane_tpl_file_t;")
    lines.append("")
    lines.append("static const ndve_ane_tpl_file_t k_ndve_ane_tpl_files[] = {")
    for idx, (rel, data) in enumerate(other_files):
        lines.append(f'    {{"{rel}", k_ndve_ane_tpl_file_{idx}, {len(data)}u}},')
    lines.append("};")
    lines.append(f"#define NDVE_ANE_TPL_FILE_COUNT {len(other_files)}u")
    lines.append("")

    for idx, (off, data) in enumerate(chunks):
        lines.append(f"// weight.bin metadata chunk {idx}: offset={off}, len={len(data)}")
        lines.append(f"static const unsigned char k_ndve_ane_wmeta_{idx}[] = {{")
        for p in range(0, len(data), 16):
            row = ", ".join(f"0x{b:02x}" for b in data[p : p + 16])
            lines.append(f"    {row},")
        lines.append("};")
    lines.append("")
    lines.append("typedef struct {")
    lines.append("    unsigned int offset;")
    lines.append("    const unsigned char *data;")
    lines.append("    unsigned int len;")
    lines.append("} ndve_ane_wmeta_t;")
    lines.append("")
    lines.append("static const ndve_ane_wmeta_t k_ndve_ane_wmeta[] = {")
    for idx, (off, data) in enumerate(chunks):
        lines.append(f"    {{{off}u, k_ndve_ane_wmeta_{idx}, {len(data)}u}},")
    lines.append("};")
    lines.append(f"#define NDVE_ANE_WMETA_COUNT {len(chunks)}u")
    lines.append("")
    lines.append("// Patch entries: layer (1..12), kind (0=Conv2d OIHW, 1=ConvTranspose2d IOHW, 2=bias), K_in, N_out, ks, weight.bin offset, byte len")
    lines.append("typedef struct {")
    lines.append("    unsigned char layer;")
    lines.append("    unsigned char kind;")
    lines.append("    unsigned short k_in;")
    lines.append("    unsigned short n_out;")
    lines.append("    unsigned short ks;")
    lines.append("    unsigned int wbin_off;")
    lines.append("    unsigned int nbytes;")
    lines.append("} ndve_ane_patch_t;")
    lines.append("")
    lines.append("static const ndve_ane_patch_t k_ndve_ane_patches[] = {")
    for li, kind, k_in, n_out, ks, pos, nbytes in patches:
        lines.append(f"    {{{li}u, {kind}u, {k_in}u, {n_out}u, {ks}u, {pos}u, {nbytes}u}},")
    lines.append("};")
    lines.append(f"#define NDVE_ANE_PATCH_COUNT {len(patches)}u")
    lines.append("")

    out_h.parent.mkdir(parents=True, exist_ok=True)
    out_h.write_bytes(("\n".join(lines)).encode("utf-8"))
    print(f"Wrote {out_h}: hash={tpl_hash}, files={len(other_files)} ({other_bytes} B), wmeta={len(chunks)} ({chunk_bytes} B), patches={len(patches)}")


def main() -> None:
    ap = argparse.ArgumentParser(description="Build zero-weight CoreML MIL template header for nn::ndve ANE U-Net")
    ap.add_argument("out_h", type=Path, help="Output C header path (e.g. dm/gfx/nvn/nvn_ndve_ane_tpl.h)")
    args = ap.parse_args()
    build_template(args.out_h)


if __name__ == "__main__":
    main()
