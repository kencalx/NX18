#!/usr/bin/env python3
from __future__ import annotations
"""Train, export, and embed the Wave 34 Core AI quarter-res optical flow refiner (FgCoreAINet).

Pipeline:
  1. Train FgCoreAINet (FP16 I/O, 6 -> 16 -> 16 (d=2) -> 3 residual flow + confidence CNN)
     deterministically on CUDA (RTX 5080) or CPU:
       python -B dm/gfx/tools/build_fg_coreai.py --train-pt weights.pt --steps 1800
  2. Convert on macOS 27.3 with Core AI (coreai-torch + optional coreai-opt W8):
       uv run --no-project --python /opt/homebrew/bin/python3.13 \\
         --with torch --with coreai-torch --with coreai-opt \\
         dm/gfx/tools/build_fg_coreai.py --export-aimodel model.aimodel --weights weights.pt --quantize w8
  3. Compile .aimodel -> .mtlpackage with Apple's Metal package builder:
       xcrun metal-package-builder -ml -a model.aimodel -o model.mtlpackage --mtargetos ios27.2
  4. Embed the .mtlpackage directory bundle into dm/gfx/nvn/nvn_fg_coreai_pkg.h:
       python -B dm/gfx/tools/build_fg_coreai.py --emit-header model.mtlpackage dm/gfx/nvn/nvn_fg_coreai_pkg.h
"""

import argparse
import hashlib
import json
import math
import os
from pathlib import Path


def make_model_class():
    import torch
    import torch.nn as nn

    class FgCoreAINet(nn.Module):
        """Compact 7x7-receptive-field residual optical-flow micro-CNN on L1 (quarter-res).

        Input x:  [1, 6, H1, W1] FP16
          ch0: cur_l1                          [0, 1]
          ch1: warped_prev_l1 - cur_l1        [-1, 1]
          ch2: central gx = 0.5*(R - L)       [-0.5, 0.5]
          ch3: central gy = 0.5*(D - U)       [-0.5, 0.5]
          ch4: m1.x * (1 / 16)                [-1, 1]
          ch5: m1.y * (1 / 16)                [-1, 1]

        Output y: [1, 3, H1, W1] FP16
          ch0: residual dvx (L1 texels)
          ch1: residual dvy (L1 texels)
          ch2: raw confidence logit (sigmoid -> [0, 1])
        """

        def __init__(self) -> None:
            super().__init__()
            self.c1 = nn.Conv2d(6, 16, kernel_size=3, padding=1, bias=True)
            self.act1 = nn.SiLU()
            self.c2 = nn.Conv2d(16, 16, kernel_size=3, padding=2, dilation=2, bias=True)
            self.act2 = nn.SiLU()
            self.c3 = nn.Conv2d(16, 3, kernel_size=1, padding=0, bias=True)

        def forward(self, x):
            h = self.act1(self.c1(x))
            h = self.act2(self.c2(h))
            return self.c3(h)

    return FgCoreAINet


def _sample_bilinear(img, x_coord, y_coord):
    import torch
    import torch.nn.functional as F

    _, _, h, w = img.shape
    gx = 2.0 * (x_coord + 0.5) / float(w) - 1.0
    gy = 2.0 * (y_coord + 0.5) / float(h) - 1.0
    grid = torch.stack((gx, gy), dim=-1)
    return F.grid_sample(img, grid, mode="bilinear", padding_mode="border", align_corners=False)


def _synth_batch(batch_size, h, w, device, gen):
    """Synthesize L1 luma pairs with sub-pixel pan, cel-shaded flat interiors + outlines,
    moving objects, and static HUD pips, plus noisy block-matcher m1 input."""
    import torch

    yy = torch.arange(h, device=device, dtype=torch.float32).view(1, h, 1).expand(batch_size, h, w)
    xx = torch.arange(w, device=device, dtype=torch.float32).view(1, 1, w).expand(batch_size, h, w)

    # Global sub-pixel pan in L1 space ([-8, 8] px)
    pan_x = (torch.rand((batch_size, 1, 1), device=device, generator=gen) * 16.0 - 8.0)
    pan_y = (torch.rand((batch_size, 1, 1), device=device, generator=gen) * 10.0 - 5.0)
    # 15% of batch is tiny sub-pixel motion ([-1.5, 1.5])
    small_mask = (torch.rand((batch_size, 1, 1), device=device, generator=gen) < 0.25)
    pan_x = torch.where(small_mask, pan_x * 0.18, pan_x)
    pan_y = torch.where(small_mask, pan_y * 0.18, pan_y)

    # Multi-frequency smooth + textured background evaluated at (x, y) and (x + pan_x, y + pan_y)
    f1x = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.22 + 0.06
    f1y = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.22 + 0.06
    f2x = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.45 + 0.18
    f2y = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.45 + 0.18
    p1 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (2.0 * math.pi)
    p2 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (2.0 * math.pi)
    base_lum = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.35 + 0.25
    amp1 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.22 + 0.08
    amp2 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.14 + 0.04

    def eval_bg(ux, uy):
        v = base_lum + amp1 * torch.sin(ux * f1x + uy * f1y + p1) + amp2 * torch.cos(ux * f2x - uy * f2y + p2)
        return v.clamp(0.05, 0.92)

    cur = eval_bg(xx, yy)
    prev = eval_bg(xx - pan_x, yy - pan_y)
    gt_vx = pan_x.expand(batch_size, h, w).clone()
    gt_vy = pan_y.expand(batch_size, h, w).clone()
    cel_interior = torch.zeros((batch_size, h, w), device=device, dtype=torch.bool)

    # Add 2 cel-shaded flat-interior patches with dark outlines (moving independently or with pan)
    for _ in range(2):
        cx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (w - 20) + 10.0
        cy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (h - 20) + 10.0
        rx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 5.0 + 4.0
        ry = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 5.0 + 4.0
        ovx = pan_x + (torch.rand((batch_size, 1, 1), device=device, generator=gen) * 4.0 - 2.0)
        ovy = pan_y + (torch.rand((batch_size, 1, 1), device=device, generator=gen) * 4.0 - 2.0)
        fill = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.55 + 0.28

        # Current frame patch + 1.5-px dark cel outline
        dx_c = (xx - cx).abs()
        dy_c = (yy - cy).abs()
        in_cur = (dx_c <= rx) & (dy_c <= ry)
        out_cur = (dx_c <= rx + 1.6) & (dy_c <= ry + 1.6) & (~in_cur)
        cur = torch.where(in_cur, fill.expand_as(cur), cur)
        cur = torch.where(out_cur, torch.full_like(cur, 0.04), cur)

        # Previous frame patch shifted by -ov
        dx_p = (xx - (cx + ovx)).abs()
        dy_p = (yy - (cy + ovy)).abs()
        in_prev = (dx_p <= rx) & (dy_p <= ry)
        out_prev = (dx_p <= rx + 1.6) & (dy_p <= ry + 1.6) & (~in_prev)
        prev = torch.where(in_prev, fill.expand_as(prev), prev)
        prev = torch.where(out_prev, torch.full_like(prev, 0.04), prev)

        obj_mask = in_cur | out_cur
        gt_vx = torch.where(obj_mask, ovx.expand_as(gt_vx), gt_vx)
        gt_vy = torch.where(obj_mask, ovy.expand_as(gt_vy), gt_vy)
        cel_interior = cel_interior | in_cur

    # Add a small high-contrast static HUD badge (true motion = 0)
    hx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (w - 16) + 6.0
    hy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (h - 16) + 6.0
    hud_core = ((xx - hx).abs() <= 1.5) & ((yy - hy).abs() <= 1.5)
    hud_ring = ((xx - hx).abs() <= 3.0) & ((yy - hy).abs() <= 3.0) & (~hud_core)
    hud_mask = hud_core | hud_ring
    cur = torch.where(hud_ring, torch.full_like(cur, 0.04), cur)
    cur = torch.where(hud_core, torch.full_like(cur, 0.98), cur)
    prev = torch.where(hud_ring, torch.full_like(prev, 0.04), prev)
    prev = torch.where(hud_core, torch.full_like(prev, 0.98), prev)
    gt_vx = torch.where(hud_mask, torch.zeros_like(gt_vx), gt_vx)
    gt_vy = torch.where(hud_mask, torch.zeros_like(gt_vy), gt_vy)

    # Realistic block-matcher L1 output m1:
    #   - quantized to integer or coarse sub-pixel with residual error in [-1.25, 1.25]
    #   - inside flat cel-shaded interiors, block matcher often drops toward 0 or drifts slightly
    q_err_x = (torch.rand((batch_size, h, w), device=device, generator=gen) * 1.4 - 0.7)
    q_err_y = (torch.rand((batch_size, h, w), device=device, generator=gen) * 1.4 - 0.7)
    m1_x = torch.round(gt_vx) + q_err_x * 0.5
    m1_y = torch.round(gt_vy) + q_err_y * 0.5
    # Flat cel interiors: partial drop-off where 3x3 SAD lacks gradient
    cel_drop = cel_interior & (torch.rand((batch_size, h, w), device=device, generator=gen) < 0.75)
    m1_x = torch.where(cel_drop, gt_vx - torch.clamp(gt_vx, -1.2, 1.2) * 0.65, m1_x)
    m1_y = torch.where(cel_drop, gt_vy - torch.clamp(gt_vy, -1.2, 1.2) * 0.65, m1_y)
    # Clamp error between m1 and gt to realistic refinement window ([-1.4, 1.4])
    m1_x = gt_vx + torch.clamp(m1_x - gt_vx, -1.35, 1.35)
    m1_y = gt_vy + torch.clamp(m1_y - gt_vy, -1.35, 1.35)
    # On static HUD, occasionally leak slight background flow into m1 so model learns low conf / zeroing
    hud_leak = hud_mask & (torch.rand((batch_size, h, w), device=device, generator=gen) < 0.5)
    m1_x = torch.where(hud_leak, torch.clamp(pan_x.expand_as(m1_x), -1.2, 1.2), m1_x)
    m1_y = torch.where(hud_leak, torch.clamp(pan_y.expand_as(m1_y), -1.2, 1.2), m1_y)

    # Build 6-channel input matching fg_ml_pack_l1 exactly:
    #   ch0: cur
    #   ch1: warped_prev(p + m1) - cur
    #   ch2: gx = 0.5 * (cur(x+1) - cur(x-1))
    #   ch3: gy = 0.5 * (cur(y+1) - cur(y-1))
    #   ch4: m1_x / 16.0
    #   ch5: m1_y / 16.0
    cur_4 = cur.unsqueeze(1)
    prev_4 = prev.unsqueeze(1)
    warped = _sample_bilinear(prev_4, (xx + m1_x).clamp(0.0, float(w - 1)), (yy + m1_y).clamp(0.0, float(h - 1)))[:, 0]
    warp_diff = warped - cur
    cur_pad = torch.nn.functional.pad(cur_4, (1, 1, 1, 1), mode="replicate")[:, 0]
    gx = 0.5 * (cur_pad[:, 1:-1, 2:] - cur_pad[:, 1:-1, :-2])
    gy = 0.5 * (cur_pad[:, 2:, 1:-1] - cur_pad[:, :-2, 1:-1])

    x_in = torch.stack((cur, warp_diff, gx, gy, m1_x * (1.0 / 16.0), m1_y * (1.0 / 16.0)), dim=1)
    m1_in = torch.stack((m1_x, m1_y), dim=1)
    gt_mv = torch.stack((gt_vx, gt_vy), dim=1)
    return x_in, m1_in, gt_mv, cel_interior, hud_mask


def train_model(out_pt: Path, steps: int, batch_size: int, seed: int, metrics_json: Path | None) -> None:
    import torch
    import torch.nn.functional as F

    torch.manual_seed(seed)
    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    if device.type == "cuda":
        torch.cuda.manual_seed_all(seed)
    gen = torch.Generator(device=device)
    gen.manual_seed(seed)

    FgCoreAINet = make_model_class()
    model = FgCoreAINet().to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=3.5e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=2e-4)

    for step in range(1, steps + 1):
        x_in, m1_in, gt_mv, cel_int, hud_mask = _synth_batch(batch_size, 64, 96, device, gen)
        out = model(x_in)
        dv = torch.clamp(out[:, 0:2], -1.5, 1.5)
        conf = torch.sigmoid(torch.clamp(out[:, 2:3], -8.0, 8.0))
        pred_mv = m1_in + dv * conf

        # Higher weight on cel interiors and static HUD so outline propagation + HUD pinning are sharp
        w_map = torch.ones_like(conf)
        w_map = w_map + 1.5 * cel_int.unsqueeze(1).float() + 2.0 * hud_mask.unsqueeze(1).float()
        loss_mv = (w_map * F.smooth_l1_loss(pred_mv, gt_mv, beta=0.15, reduction="none")).mean()
        loss_mse = (w_map * (pred_mv - gt_mv).pow(2)).mean()
        # Mild confidence regularization toward high confidence when error is small, low when HUD leaks
        loss = loss_mv + 0.5 * loss_mse

        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 2.0)
        opt.step()
        sched.step()

    # Deterministic validation pass in FP16 I/O matching Metal 4 runtime
    val_gen = torch.Generator(device=device)
    val_gen.manual_seed(seed + 99991)
    model_fp16 = FgCoreAINet().to(device)
    model_fp16.load_state_dict(model.state_dict())
    model_fp16.eval().half()

    base_sq = 0.0
    ref_sq = 0.0
    cel_base_sq = 0.0
    cel_ref_sq = 0.0
    cel_cnt = 0
    tot_cnt = 0
    with torch.no_grad():
        for _ in range(12):
            x_in, m1_in, gt_mv, cel_int, _ = _synth_batch(16, 64, 96, device, val_gen)
            out = model_fp16(x_in.half()).float()
            dv = torch.clamp(out[:, 0:2], -1.5, 1.5)
            conf = torch.sigmoid(torch.clamp(out[:, 2:3], -8.0, 8.0))
            pred_mv = m1_in + dv * conf
            eb = (m1_in - gt_mv).pow(2)
            er = (pred_mv - gt_mv).pow(2)
            base_sq += float(eb.sum().item())
            ref_sq += float(er.sum().item())
            tot_cnt += int(eb.numel())
            if cel_int.any():
                cm = cel_int.unsqueeze(1).expand_as(eb)
                cel_base_sq += float(eb[cm].sum().item())
                cel_ref_sq += float(er[cm].sum().item())
                cel_cnt += int(cm.sum().item())

    base_mse = base_sq / max(1, tot_cnt)
    ref_mse = ref_sq / max(1, tot_cnt)
    mse_drop_pct = (1.0 - ref_mse / max(1e-12, base_mse)) * 100.0
    cel_base_mse = cel_base_sq / max(1, cel_cnt)
    cel_ref_mse = cel_ref_sq / max(1, cel_cnt)
    cel_drop_pct = (1.0 - cel_ref_mse / max(1e-12, cel_base_mse)) * 100.0

    param_count = sum(p.numel() for p in model.parameters())
    out_pt.parent.mkdir(parents=True, exist_ok=True)
    cpu_sd = {k: v.detach().cpu().half() for k, v in model.state_dict().items()}
    torch.save(cpu_sd, out_pt)

    info = {
        "device": torch.cuda.get_device_name(0) if device.type == "cuda" else "cpu",
        "steps": steps,
        "batch_size": batch_size,
        "seed": seed,
        "params": param_count,
        "val_base_mse": round(base_mse, 6),
        "val_ref_mse": round(ref_mse, 6),
        "val_mse_reduction_pct": round(mse_drop_pct, 2),
        "cel_base_mse": round(cel_base_mse, 6),
        "cel_ref_mse": round(cel_ref_mse, 6),
        "cel_mse_reduction_pct": round(cel_drop_pct, 2),
    }
    if metrics_json is not None:
        metrics_json.parent.mkdir(parents=True, exist_ok=True)
        metrics_json.write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(info, indent=2))
    if mse_drop_pct < 40.0:
        raise SystemExit(f"Validation MSE reduction {mse_drop_pct:.2f}% < 40.0% target")


def export_aimodel(weights_pt: Path, out_aimodel: Path, quantize: str) -> None:
    import torch
    import coreai_torch

    if out_aimodel.suffix != ".aimodel":
        raise SystemExit(f"--export-aimodel path must end in .aimodel, got: {out_aimodel}")

    FgCoreAINet = make_model_class()
    model = FgCoreAINet().eval()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    model.load_state_dict({k: v.float() for k, v in sd.items()})
    model = model.eval().half()

    ex = torch.zeros((1, 6, 32, 32), dtype=torch.float16)
    final_model = model
    quant_mode = "fp16"
    if quantize == "w8":
        import coreai_opt.quantization as cq

        q = cq.Quantizer(model, cq.QuantizerConfig.presets.w8())
        q.prepare((ex,))
        final_model = q.finalize()
        quant_mode = "w8"

    h_dim = torch.export.Dim("H", min=8, max=1024)
    w_dim = torch.export.Dim("W", min=8, max=1024)
    ep = torch.export.export(
        final_model,
        (ex,),
        dynamic_shapes={"x": {2: h_dim, 3: w_dim}},
    ).run_decompositions(coreai_torch.get_decomp_table())

    prog = (
        coreai_torch.TorchConverter()
        .add_exported_program(ep, input_names=["x"], output_names=["y"], entrypoint_name="main")
        .to_coreai()
    )
    out_aimodel.parent.mkdir(parents=True, exist_ok=True)
    prog.save_asset(Path(out_aimodel))
    print(f"Exported {out_aimodel} (quant={quant_mode})")


def emit_header(pkg_dir: Path, out_h: Path, quant_note: str) -> None:
    if not pkg_dir.is_dir():
        raise SystemExit(f"--emit-header expects an .mtlpackage directory, got: {pkg_dir}")

    files = sorted(
        p for p in pkg_dir.rglob("*") if p.is_file()
    )
    if not files:
        raise SystemExit(f"No files found inside {pkg_dir}")

    hasher = hashlib.sha256()
    entries = []
    total_bytes = 0
    for idx, fpath in enumerate(files):
        rel = fpath.relative_to(pkg_dir).as_posix()
        data = fpath.read_bytes()
        hasher.update(rel.encode("utf-8"))
        hasher.update(b"\0")
        hasher.update(data)
        total_bytes += len(data)
        entries.append((idx, rel, data))

    pkg_hash = hasher.hexdigest()[:16]
    lines = [
        "// Generated by dm/gfx/tools/build_fg_coreai.py from Core AI .mtlpackage: do not edit",
        f"// Model: FgCoreAINet (6->16 3x3 + SiLU -> 16->16 3x3 d=2 + SiLU -> 16->3 1x1, {quant_note})",
        f"// Bundle: {len(entries)} files, {total_bytes} bytes, sha256[:16]={pkg_hash}",
        "#pragma once",
        f'#define FG_COREAI_PKG_HASH "{pkg_hash}"',
        f"#define FG_COREAI_PKG_TOTAL_BYTES {total_bytes}u",
        "",
    ]

    for idx, rel, data in entries:
        lines.append(f"// {rel} ({len(data)} bytes)")
        lines.append(f"static const unsigned char k_fg_coreai_file_{idx}[] = {{")
        for off in range(0, len(data), 16):
            chunk = data[off : off + 16]
            hex_row = ", ".join(f"0x{b:02x}" for b in chunk)
            lines.append(f"    {hex_row},")
        lines.append("};")
        lines.append("")

    lines.append("typedef struct {")
    lines.append("    const char *rel_path;")
    lines.append("    const unsigned char *data;")
    lines.append("    unsigned int len;")
    lines.append("} fg_coreai_pkg_file;")
    lines.append("")
    lines.append("static const fg_coreai_pkg_file k_fg_coreai_files[] = {")
    for idx, rel, data in entries:
        lines.append(f'    {{"{rel}", k_fg_coreai_file_{idx}, {len(data)}u}},')
    lines.append("};")
    lines.append(f"#define FG_COREAI_PKG_FILE_COUNT {len(entries)}u")
    lines.append("")

    out_h.parent.mkdir(parents=True, exist_ok=True)
    out_h.write_bytes(("\n".join(lines)).encode("utf-8"))
    print(f"Wrote {out_h}: {len(entries)} files, {total_bytes} payload bytes, hash={pkg_hash}")


def main() -> None:
    ap = argparse.ArgumentParser(description="Wave 34 Core AI FrameGen optical flow refiner builder")
    ap.add_argument("--train-pt", type=Path, help="Train FgCoreAINet and save FP16 state_dict (.pt)")
    ap.add_argument("--steps", type=int, default=1800, help="Training optimizer steps (default: 1800)")
    ap.add_argument("--batch-size", type=int, default=24, help="Training batch size (default: 24)")
    ap.add_argument("--seed", type=int, default=3401, help="Deterministic RNG seed (default: 3401)")
    ap.add_argument("--metrics-json", type=Path, help="Optional JSON path for training metrics")

    ap.add_argument("--export-aimodel", type=Path, help="Export trained weights to Core AI .aimodel")
    ap.add_argument("--weights", type=Path, help="Trained weights .pt path for --export-aimodel")
    ap.add_argument("--quantize", choices=["w8", "none"], default="w8", help="coreai-opt quantization preset")

    ap.add_argument("--emit-header", nargs=2, metavar=("PKG_DIR", "OUT_H"), help="Embed .mtlpackage into C header")
    ap.add_argument("--quant-note", default="FP16 I/O", help="Header comment note for quantization mode")

    args = ap.parse_args()
    ran = False
    if args.train_pt:
        train_model(args.train_pt, args.steps, args.batch_size, args.seed, args.metrics_json)
        ran = True
    if args.export_aimodel:
        if not args.weights:
            raise SystemExit("--export-aimodel requires --weights <weights.pt>")
        export_aimodel(args.weights, args.export_aimodel, args.quantize)
        ran = True
    if args.emit_header:
        emit_header(Path(args.emit_header[0]), Path(args.emit_header[1]), args.quant_note)
        ran = True
    if not ran:
        ap.print_help()
        raise SystemExit(2)


if __name__ == "__main__":
    main()
