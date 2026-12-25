#!/usr/bin/env python3
# pyright: reportMissingImports=false
from __future__ import annotations
"""Train, explore compression, export, and embed the Core AI + MPP optical flow refiner (FgCoreAINet).

Pipeline:
  1. Train FgCoreAINet (FP16 I/O, 6 -> 16 -> 16 (d=2) -> 3 residual flow + confidence CNN)
     deterministically on CUDA (RTX 5080) or CPU:
       python -B dm/gfx/tools/build_fg_coreai.py --train-pt weights.pt --steps 2000
  2. Explore weight compression frontier on macOS 27.3 with coreai-opt:
       uv run --no-project --python /opt/homebrew/bin/python3.13 \\
         --with torch --with coreai-torch --with coreai-opt \\
         python -B dm/gfx/tools/build_fg_coreai.py --explore --weights weights.pt
  3. Convert on macOS 27.3 with Core AI (coreai-torch + coreai-opt):
       uv run --no-project --python /opt/homebrew/bin/python3.13 \\
         --with torch --with coreai-torch --with coreai-opt \\
         python -B dm/gfx/tools/build_fg_coreai.py --export-aimodel model.aimodel --weights weights.pt --quantize w6_pal
  4. Compile .aimodel -> .mtlpackage with Apple's Metal package builder:
       xcrun metal-package-builder -ml -a model.aimodel -o model.mtlpackage --mtargetos ios27.2
  5. Embed both the .mtlpackage directory bundle and FP16 HWIO weights into dm/gfx/nvn/nvn_fg_coreai_pkg.h:
       python -B dm/gfx/tools/build_fg_coreai.py --emit-header model.mtlpackage dm/gfx/nvn/nvn_fg_coreai_pkg.h \\
         --weights weights.pt --compression-tag w6_pal
"""

import argparse
from dataclasses import dataclass
import gc
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Optional


def make_model_class():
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
    # 25% of batch is tiny sub-pixel motion ([-1.5, 1.5])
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
    q_err_x = (torch.rand((batch_size, h, w), device=device, generator=gen) * 1.4 - 0.7)
    q_err_y = (torch.rand((batch_size, h, w), device=device, generator=gen) * 1.4 - 0.7)
    m1_x = torch.round(gt_vx) + q_err_x * 0.5
    m1_y = torch.round(gt_vy) + q_err_y * 0.5
    # Flat cel interiors: partial drop-off where 3x3 SAD lacks gradient
    cel_drop = cel_interior & (torch.rand((batch_size, h, w), device=device, generator=gen) < 0.75)
    m1_x = torch.where(cel_drop, gt_vx - torch.clamp(gt_vx, -1.2, 1.2) * 0.65, m1_x)
    m1_y = torch.where(cel_drop, gt_vy - torch.clamp(gt_vy, -1.2, 1.2) * 0.65, m1_y)
    # Clamp error between m1 and gt to realistic refinement window ([-1.35, 1.35])
    m1_x = gt_vx + torch.clamp(m1_x - gt_vx, -1.35, 1.35)
    m1_y = gt_vy + torch.clamp(m1_y - gt_vy, -1.35, 1.35)
    # On static HUD, occasionally leak slight background flow into m1 so model learns low conf / zeroing
    hud_leak = hud_mask & (torch.rand((batch_size, h, w), device=device, generator=gen) < 0.5)
    m1_x = torch.where(hud_leak, torch.clamp(pan_x.expand_as(m1_x), -1.2, 1.2), m1_x)
    m1_y = torch.where(hud_leak, torch.clamp(pan_y.expand_as(m1_y), -1.2, 1.2), m1_y)

    # Build 6-channel input matching fg_ml_pack_l1 exactly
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


def _build_dkm_palettizer(model, example_input, dkm_bits: int, enable_step: int):
    """Build coreai-opt 0.6.0 Differentiable K-Means (DKM) training-time palettizer."""
    import coreai_opt.palettization as cp
    from coreai_opt.palettization.config.palettization_config import PATSchedule
    from coreai_opt.palettization.kmeans.dkm import DKMTrainingSpec
    from coreai_opt.palettization.spec.granularity import PerGroupedChannelGranularity

    dkm_spec = DKMTrainingSpec(tau=1e-4, kmeans_max_iter=3)
    pat_sched = PATSchedule(enable_fake_palettize=max(0, int(enable_step)))
    g_spec = cp.PalettizationSpec(
        n_bits=dkm_bits,
        granularity=PerGroupedChannelGranularity(axis=0, group_size=16),
        training_strategy_spec=dkm_spec,
    )
    pcfg = cp.KMeansPalettizerConfig(
        global_config=cp.ModuleKMeansPalettizerConfig(
            op_state_spec={"weight": g_spec},
            pat_schedule=pat_sched,
        )
    )
    c1_mod = getattr(model, "c1", None)
    if c1_mod is not None and hasattr(c1_mod, "weight"):
        out_ch, in_ch = int(c1_mod.weight.shape[0]), int(c1_mod.weight.shape[1])
        per_ch_elems = int(c1_mod.weight.numel() // max(1, out_ch))
        if (in_ch % 16 != 0) or (out_ch % 16 != 0):
            gs = 1
            while gs < out_ch and (per_ch_elems * gs) < (2**dkm_bits):
                gs *= 2
            c1_spec = cp.PalettizationSpec(
                n_bits=dkm_bits,
                granularity=PerGroupedChannelGranularity(axis=0, group_size=gs),
                training_strategy_spec=dkm_spec,
            )
            pcfg.set_module_name(
                "c1",
                cp.ModuleKMeansPalettizerConfig(op_state_spec={"weight": c1_spec}, pat_schedule=pat_sched),
            )
    pcfg.set_module_name("c3", None)
    pal = cp.KMeansPalettizer(model, pcfg)
    prepared = pal.prepare((example_input,))
    return pal, prepared


def train_model(
    out_pt: Path,
    steps: int,
    batch_size: int,
    seed: int,
    metrics_json: Path | None,
    dkm_bits: int = 0,
) -> None:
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
    pal = None
    if dkm_bits in (4, 6):
        ex_dkm = torch.zeros((1, 6, 32, 32), dtype=torch.float32, device=device)
        pal, model = _build_dkm_palettizer(model, ex_dkm, dkm_bits, enable_step=steps // 2)

    opt = torch.optim.AdamW(model.parameters(), lr=3.5e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=2e-4)

    def _run_steps() -> None:
        for _step in range(1, steps + 1):
            x_in, m1_in, gt_mv, cel_int, hud_mask = _synth_batch(batch_size, 64, 96, device, gen)
            out = model(x_in)
            dv = torch.clamp(out[:, 0:2], -1.5, 1.5)
            conf = torch.sigmoid(torch.clamp(out[:, 2:3], -8.0, 8.0))
            pred_mv = m1_in + dv * conf

            w_map = torch.ones_like(conf)
            w_map = w_map + 1.5 * cel_int.unsqueeze(1).float() + 2.0 * hud_mask.unsqueeze(1).float()
            loss_mv = (w_map * F.smooth_l1_loss(pred_mv, gt_mv, beta=0.15, reduction="none")).mean()
            loss_mse = (w_map * (pred_mv - gt_mv).pow(2)).mean()
            loss = loss_mv + 0.5 * loss_mse

            opt.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 2.0)
            opt.step()
            sched.step()
            if pal is not None:
                pal.step()

    if pal is not None:
        from coreai_opt.common import ExportBackend

        with pal.training_mode():
            _run_steps()
        model = pal.finalize(backend=ExportBackend.Torch)
    else:
        _run_steps()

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


@dataclass(frozen=True)
class _LayerSpec:
    name: str
    weight_shape: tuple
    n_bits: int
    granularity: str = "per_channel"
    axis: int = 0
    block_size: Optional[int] = None
    group_size: Optional[int] = None
    has_zero_point: bool = False
    has_lut: bool = False
    has_per_channel_scales: bool = False


def _bits_from_dtype(dtype) -> int:
    m = re.search(r"(\d+)", str(dtype))
    if not m:
        raise ValueError(f"Cannot extract bitwidth from dtype {dtype!r}")
    return int(m.group(1))


def _granularity_fields(granularity) -> dict:
    name = type(granularity).__name__
    axis = getattr(granularity, "axis", 0) or 0
    if name == "PerTensorGranularity":
        return {"granularity": "per_tensor"}
    if name == "PerChannelGranularity":
        return {"granularity": "per_channel", "axis": axis}
    if name == "PerBlockGranularity":
        return {"granularity": "per_block", "axis": axis, "block_size": granularity.block_size}
    if name == "PerGroupedChannelGranularity":
        return {"granularity": "per_grouped_channel", "axis": axis, "group_size": granularity.group_size}
    raise ValueError(f"Unknown granularity {name!r}")


def _scale_groups(weight_shape: tuple, spec: _LayerSpec) -> int:
    if spec.granularity == "per_tensor":
        return 1
    if spec.granularity == "per_channel":
        return weight_shape[spec.axis]
    if spec.granularity == "per_block":
        ndim = len(weight_shape)
        axis = spec.axis % ndim
        groups_along = math.ceil(weight_shape[axis] / spec.block_size)
        other = math.prod(d for i, d in enumerate(weight_shape[:2]) if i != axis)
        return groups_along * other
    if spec.granularity == "per_grouped_channel":
        return math.ceil(weight_shape[spec.axis] / spec.group_size)
    raise ValueError(f"Unknown granularity {spec.granularity!r}")


def _extract_layer_specs(prepared, compressor=None) -> list[_LayerSpec]:
    import torch
    import torch.nn.utils.parametrize as P

    if compressor is not None and hasattr(compressor, "_get_fake_quantize_modules"):
        fq_dict = compressor._get_fake_quantize_modules()
        weight_fq = {}
        for module_name, fqs in fq_dict.items():
            for fq in fqs:
                target = getattr(fq, "quantization_target", None)
                if target is None or str(getattr(target, "value", target)) != "weight":
                    continue
                if hasattr(fq, "is_disabled") and fq.is_disabled():
                    continue
                weight_fq[module_name] = fq
        shapes = {}
        for name, mod in prepared.named_modules():
            w = getattr(mod, "weight", None)
            if w is not None and isinstance(w, torch.Tensor):
                shapes[name] = tuple(w.shape)
        missing = [n for n in weight_fq if n not in shapes]
        if missing:
            plookup = dict(prepared.named_parameters())
            for name in missing:
                for suf in (".weight", ""):
                    key = f"{name}{suf}"
                    if key in plookup:
                        shapes[name] = tuple(plookup[key].shape)
                        break
        specs = []
        for name, shape in shapes.items():
            if name in weight_fq:
                fq = weight_fq[name]
                n_bits = getattr(fq, "n_bits", None) or _bits_from_dtype(fq.dtype)
                specs.append(
                    _LayerSpec(
                        name=name,
                        weight_shape=shape,
                        n_bits=n_bits,
                        has_zero_point=str(getattr(fq, "qscheme", "")).lower().endswith("asymmetric"),
                        **_granularity_fields(fq.granularity),
                    )
                )
            else:
                specs.append(_LayerSpec(name=name, weight_shape=shape, n_bits=16))
        return specs

    specs = []
    for name, mod in prepared.named_modules():
        w = getattr(mod, "weight", None)
        if w is None or not isinstance(w, torch.Tensor):
            continue
        if not P.is_parametrized(mod, "weight"):
            specs.append(_LayerSpec(name=name, weight_shape=tuple(w.shape), n_bits=16))
            continue
        param = next(iter(mod.parametrizations.weight))
        if hasattr(param, "qparams_calculator"):
            calc = param.qparams_calculator
            specs.append(
                _LayerSpec(
                    name=name,
                    weight_shape=tuple(w.shape),
                    n_bits=_bits_from_dtype(calc.dtype),
                    has_zero_point=str(getattr(calc, "qscheme", "")).lower().endswith("asymmetric"),
                    **_granularity_fields(calc.granularity),
                )
            )
        elif hasattr(param, "n_bits"):
            specs.append(
                _LayerSpec(
                    name=name,
                    weight_shape=tuple(w.shape),
                    n_bits=param.n_bits,
                    has_lut=True,
                    has_per_channel_scales=bool(getattr(param, "enable_per_channel_scale", False)),
                    **_granularity_fields(param.granularity),
                )
            )
        else:
            specs.append(_LayerSpec(name=name, weight_shape=tuple(w.shape), n_bits=16))
    return specs


def _compression_stats(specs: list[_LayerSpec], extra_fp16_params: int, total_params: int) -> tuple[float, float]:
    total_bits = 0
    total_weighted = 0
    total_weight_numel = 0
    for spec in specs:
        numel = math.prod(spec.weight_shape)
        total_bits += numel * spec.n_bits
        total_weighted += numel * spec.n_bits
        total_weight_numel += numel
        if spec.n_bits == 16:
            continue
        n_groups = _scale_groups(spec.weight_shape, spec)
        total_bits += n_groups * 16
        if spec.has_zero_point:
            total_bits += n_groups * spec.n_bits
        if spec.has_lut:
            total_bits += n_groups * (2**spec.n_bits) * 16
        if spec.has_per_channel_scales:
            total_bits += spec.weight_shape[spec.axis] * 16
    total_bits += extra_fp16_params * 16
    avg_bw = (total_weighted / total_weight_numel) if total_weight_numel else 16.0
    fp16_bits = total_params * 16
    ratio = (fp16_bits / total_bits) if total_bits > 0 else 1.0
    return avg_bw, ratio


def _psnr_db(data, ref) -> float:
    import torch

    d = data.float().flatten()
    r = ref.float().flatten()
    noise_var = torch.sum((d - r) ** 2) / d.numel()
    max_sig = torch.amax(r**2)
    return float(10.0 * torch.log10((max_sig + 1e-10) / (noise_var + 1e-7)))


def _apply_compression(model, example_input, quantize: str, finalize: bool):
    """Apply a coreai-opt weight compression mode to FgCoreAINet.

    Supported modes:
      - none:    uncompressed FP16 baseline
      - w8:      QuantizerConfig.presets.w8() (INT8 symmetric per-channel)
      - w6_pal:  KMeansPalettizerConfig.presets.w6() with Pattern 7 divisibility check
                 (c1 per-channel / group_size=1 when in_channels=6 is indivisible by 16)
                 and Pattern 3 boundary output head skip (c3 -> None)
      - w4_pal:  KMeansPalettizerConfig.presets.w4() with Pattern 7 c1 override + c3 skip
      - w4_clip: Pattern 4b INT4 symmetric_with_clipping per-channel with c3 skip
    """
    import torch

    if quantize == "none":
        return model, None

    if quantize == "w8":
        import coreai_opt.quantization as cq

        qcfg = cq.QuantizerConfig.presets.w8()
        compressor = cq.Quantizer(model, qcfg)
        prepared = compressor.prepare((example_input,))
        return (compressor.finalize() if finalize else prepared), compressor

    if quantize in ("w8_mse", "w4_mse"):
        import coreai_opt.quantization as cq
        from coreai_opt.quantization.spec.granularity import PerChannelGranularity
        from coreai_opt.quantization.spec.qscheme import QuantizationScheme

        q_dtype = torch.int8 if quantize == "w8_mse" else torch.int4
        q_spec = cq.QuantizationSpec(
            dtype=q_dtype,
            qscheme=QuantizationScheme.SYMMETRIC,
            granularity=PerChannelGranularity(),
            qparam_calculator_cls="mse",
        )
        mcfg = cq.ModuleQuantizerConfig(op_state_spec={"weight": q_spec})
        qcfg = cq.QuantizerConfig(global_config=mcfg)
        if quantize == "w4_mse":
            qcfg.set_module_name("c3", None)
        compressor = cq.Quantizer(model, qcfg)
        prepared = compressor.prepare((example_input,))
        return (compressor.finalize() if finalize else prepared), compressor

    if quantize == "w4_clip":
        import coreai_opt.quantization as cq
        from coreai_opt.quantization.spec.granularity import PerChannelGranularity
        from coreai_opt.quantization.spec.qscheme import QuantizationScheme

        w4_spec = cq.QuantizationSpec(
            dtype=torch.int4,
            qscheme=QuantizationScheme.SYMMETRIC_WITH_CLIPPING,
            granularity=PerChannelGranularity(),
        )
        mcfg = cq.ModuleQuantizerConfig(op_state_spec={"weight": w4_spec})
        qcfg = cq.QuantizerConfig(global_config=mcfg)
        # Pattern 3: leave boundary output head c3 (3x16x1x1) uncompressed in FP16
        qcfg.set_module_name("c3", None)
        compressor = cq.Quantizer(model, qcfg)
        prepared = compressor.prepare((example_input,))
        return (compressor.finalize() if finalize else prepared), compressor

    if quantize in ("w6_pal", "w4_pal"):
        import coreai_opt.palettization as cp
        from coreai_opt.palettization.spec.granularity import PerGroupedChannelGranularity

        n_bits = 6 if quantize == "w6_pal" else 4
        pcfg = cp.KMeansPalettizerConfig.presets.w6() if n_bits == 6 else cp.KMeansPalettizerConfig.presets.w4()
        # Pattern 7: pre-check divisibility on c1 (in_channels=6 is indivisible by group_size=16).
        # Use per-channel (group_size=1) when c1's per-channel element count supports 2^n_bits centroids,
        # otherwise use the largest group_size dividing out_channels=16 with enough weights per group.
        c1_mod = getattr(model, "c1", None)
        if c1_mod is not None and hasattr(c1_mod, "weight"):
            out_ch, in_ch = int(c1_mod.weight.shape[0]), int(c1_mod.weight.shape[1])
            per_ch_elems = int(c1_mod.weight.numel() // max(1, out_ch))
            if (in_ch % 16 != 0) or (out_ch % 16 != 0):
                gs = 1
                while gs < out_ch and (per_ch_elems * gs) < (2**n_bits):
                    gs *= 2
                c1_spec = cp.PalettizationSpec(
                    n_bits=n_bits,
                    granularity=PerGroupedChannelGranularity(axis=0, group_size=gs),
                )
                pcfg.set_module_name("c1", cp.ModuleKMeansPalettizerConfig(op_state_spec={"weight": c1_spec}))
        # Pattern 3: skip boundary output head c3 (3x16x1x1)
        pcfg.set_module_name("c3", None)
        compressor = cp.KMeansPalettizer(model, pcfg)
        prepared = compressor.prepare((example_input,))
        return (compressor.finalize() if finalize else prepared), compressor

    raise ValueError(f"Unsupported quantize mode: {quantize}")


def explore_compression(weights_pt: Path, seed: int) -> None:
    """Evaluate {w8, w6_pal, w4_pal, w4_clip} against FP16 baseline on deterministic _synth_batch data."""
    import torch

    FgCoreAINet = make_model_class()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)

    def load_fresh():
        m = FgCoreAINet().eval()
        m.load_state_dict({k: v.float() for k, v in sd.items()})
        return m.eval().half()

    val_gen = torch.Generator(device="cpu")
    val_gen.manual_seed(seed + 99991)
    x_in, m1_in, gt_mv, _, _ = _synth_batch(8, 64, 96, torch.device("cpu"), val_gen)
    x_fp16 = x_in.half()
    ex = x_fp16[:1]

    def eval_epe(out_t):
        out_f = out_t.float()
        dv = torch.clamp(out_f[:, 0:2], -1.5, 1.5)
        conf = torch.sigmoid(torch.clamp(out_f[:, 2:3], -8.0, 8.0))
        pred_mv = m1_in + dv * conf
        diff = pred_mv - gt_mv
        return float(torch.sqrt(diff[:, 0].pow(2) + diff[:, 1].pow(2) + 1e-12).mean().item())

    base_model = load_fresh()
    total_params = sum(p.numel() for p in base_model.parameters())
    weight_params = sum(
        m.weight.numel() for m in base_model.modules() if isinstance(getattr(m, "weight", None), torch.Tensor)
    )
    extra_fp16 = total_params - weight_params
    with torch.no_grad():
        base_out = base_model(x_fp16).detach().clone()
    base_epe = eval_epe(base_out)
    del base_model
    gc.collect()

    print(f"FP16 baseline: params={total_params} ({total_params * 2} B), val EPE={base_epe:.5f} L1 px")
    print(f"{'Config':<10} | {'PSNR (dB)':>10} | {'Avg Bitwidth':>12} | {'Compression Ratio':>17} | {'EPE Delta':>10}")
    print("-" * 71)
    print(f"{'fp16':<10} | {'inf':>10} | {'16.00':>12} | {'1.00x':>17} | {'+0.00000':>10}")

    modes = ["w8", "w8_mse", "w6_pal", "w4_pal", "w4_clip", "w4_mse"]
    bpw_fn = None
    try:
        from coreai_opt.inspection import bits_per_weight as bpw_fn
    except ImportError:
        bpw_fn = None
    for mode in modes:
        model = prepared = compressor = None
        try:
            model = load_fresh()
            prepared, compressor = _apply_compression(model, ex, mode, finalize=False)
            prepared.eval()
            with torch.no_grad():
                out = prepared(x_fp16)
            if bpw_fn is not None:
                res = bpw_fn(prepared)
                avg_bw = float(res.bpw)
                ratio = (total_params * 16.0 / float(res.total_bits)) if res.total_bits > 0 else 1.0
            else:
                specs = _extract_layer_specs(prepared, compressor=compressor)
                avg_bw, ratio = _compression_stats(specs, extra_fp16, total_params)
            psnr_val = _psnr_db(out, base_out)
            epe_delta = eval_epe(out) - base_epe
            print(
                f"{mode:<10} | {psnr_val:>10.2f} | {avg_bw:>12.2f} | {ratio:>16.2f}x | {epe_delta:>+10.5f}"
            )
        except Exception as exc:
            print(f"{mode:<10} | {'ERROR':>10} | {'-':>12} | {'-':>17} | {type(exc).__name__}: {exc}")
        finally:
            model = prepared = compressor = None
            gc.collect()


def _coreai_decomp_table():
    import torch
    import coreai_torch

    decomp = dict(coreai_torch.get_decomp_table())
    decomp.pop(torch.ops.aten.silu.default, None)
    decomp.pop(torch.ops.aten.silu.out, None)
    return decomp


def _build_aimodel_metadata(quant_mode: str):
    try:
        from coreai.runtime import AIModelAssetMetadata
    except ImportError:
        return None
    meta = AIModelAssetMetadata()
    meta.author = "NX 18"
    meta.license = "Proprietary"
    meta.model_description = f"FgCoreAINet L1 optical-flow refiner (6->16->16(d=2)->3, {quant_mode})"
    meta.creation_date = int(time.time())
    return meta


def export_aimodel(weights_pt: Path, out_aimodel: Path, quantize: str, debug_info: bool = False) -> None:
    import shutil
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
    final_model, _ = _apply_compression(model, ex, quantize, finalize=True)
    quant_mode = "fp16" if quantize == "none" else quantize

    h_dim = torch.export.Dim("H", min=8, max=1024)
    w_dim = torch.export.Dim("W", min=8, max=1024)
    ep = torch.export.export(
        final_model,
        (ex,),
        dynamic_shapes={"x": {2: h_dim, 3: w_dim}},
    ).run_decompositions(_coreai_decomp_table())

    if debug_info:
        os.environ.setdefault("ENABLE_DEBUG_INFO", "1")
    conv_mode = coreai_torch.TorchConverter.Mode.DEBUG if debug_info else coreai_torch.TorchConverter.Mode.RELEASE
    prog = (
        coreai_torch.TorchConverter(mode=conv_mode)
        .add_exported_program(ep, input_names=["x"], output_names=["y"], entrypoint_name="main")
        .to_coreai()
    )
    if out_aimodel.exists():
        if out_aimodel.is_dir():
            shutil.rmtree(out_aimodel)
        else:
            out_aimodel.unlink()
    out_aimodel.parent.mkdir(parents=True, exist_ok=True)
    meta = _build_aimodel_metadata(quant_mode)
    if meta is not None:
        prog.save_asset(Path(out_aimodel), meta)
    else:
        prog.save_asset(Path(out_aimodel))
    if _have_coreai_build():
        doctor_aimodel(out_aimodel)
    print(f"Exported {out_aimodel} (quant={quant_mode})")


def _have_coreai_build() -> bool:
    if shutil.which("xcrun") is None:
        return False
    return subprocess.run(["xcrun", "--find", "coreai-build"], capture_output=True, text=True).returncode == 0


def doctor_aimodel(aimodel_path: Path, check_ane_compile: bool = False) -> dict[str, object]:
    ap = aimodel_path.resolve()
    if not ap.exists():
        raise SystemExit(f"[doctor] Missing .aimodel asset: {ap}")
    if not _have_coreai_build():
        raise SystemExit("[doctor] xcrun coreai-build is not available on this host")
    raw = subprocess.check_output(
        ["xcrun", "coreai-build", "inspect", str(ap), "--io", "--metadata", "--storage", "--compute", "--ops", "--json"],
        text=True,
    )
    insp = json.loads(raw)
    meta = insp.get("metadata") or {}
    summary = insp.get("summary") or {}
    storage_types = {e.get("name"): int(e.get("count", 0)) for e in (summary.get("storageTypes") or [])}
    compute_types = list(summary.get("computeTypes") or [])
    ops_dist = {str(e.get("name", "")): int(e.get("count", 0)) for e in (summary.get("operationDistribution") or [])}
    issues: list[str] = []
    producer = str(meta.get("producer") or "").strip()
    if not producer:
        issues.append("IR-040-DEBUG-LOC: metadata.producer is empty")
    fp32_storage = storage_types.get("Float32", 0)
    if fp32_storage > 0 or "Float32" in compute_types:
        issues.append(f"PRECISION-NO-FP32-LEAK: Float32 storage={fp32_storage} compute={compute_types}")
    trap_ops = sorted(op for op in ops_dist if op in ("floor", "trunc", "ceil"))
    if trap_ops:
        issues.append(f"GRAPH-NO-FLOOR-TRAP: found GPU-unsafe rounding ops {trap_ops}")
    ane_regions: dict[str, int] = {}
    if check_ane_compile:
        with tempfile.TemporaryDirectory(prefix="fg_doctor_") as td:
            outc = Path(td).resolve() / "compiled"
            outc.mkdir(parents=True, exist_ok=True)
            r = subprocess.run(
                ["xcrun", "coreai-build", "compile", str(ap), "--platform", "iOS", "--preferred-compute", "neural-engine", "--output", str(outc)],
                capture_output=True,
                text=True,
            )
            if r.returncode != 0:
                issues.append(f"coreai-build compile failed: {r.stderr.strip()}")
            else:
                for archd in sorted(outc.glob("*.aimodelc")):
                    cnt = len(list(archd.rglob("*ANE_region_*.mlir.bc")))
                    ane_regions[archd.name] = cnt
                    if cnt <= 0:
                        issues.append(f"ANE-FALLBACK: {archd.name} has 0 ANE regions")
    report: dict[str, object] = {
        "aimodel": str(ap),
        "producer": producer,
        "fp32_storage": fp32_storage,
        "compute_types": compute_types,
        "trap_ops": trap_ops,
        "ane_regions": ane_regions,
        "issues": issues,
        "ok": len(issues) == 0,
    }
    print(f"[doctor] {ap.name}: producer={producer!r} fp32={fp32_storage} trap_ops={trap_ops} ok={report['ok']}")
    if issues:
        for iss in issues:
            print(f"[doctor] FAIL: {iss}")
        raise SystemExit(1)
    return report


def _load_mpp_weights_from_header(header_path: Path):
    """Extract trained FP16 FgCoreAINet weights from k_fg_mpp_weights_fp16 in nvn_fg_coreai_pkg.h."""
    import numpy as np
    import torch

    text = header_path.read_text(encoding="utf-8")
    m = re.search(r"k_fg_mpp_weights_fp16\[[^\]]*\]\s*=\s*\{([^}]+)\}", text, re.S)
    if not m:
        raise SystemExit(f"k_fg_mpp_weights_fp16 not found in {header_path}")
    vals = [int(x, 16) for x in re.findall(r"0x[0-9a-fA-F]+", m.group(1))]
    assert len(vals) == 3251, f"Expected 3251 halfs, got {len(vals)}"
    arr = np.array(vals, dtype=np.uint16).view(np.float16).astype(np.float32)
    c1w = torch.from_numpy(arr[0:864].reshape(3, 3, 6, 16)).permute(3, 2, 0, 1).contiguous()
    c1b = torch.from_numpy(arr[864:880].copy())
    c2w = torch.from_numpy(arr[880:3184].reshape(3, 3, 16, 16)).permute(3, 2, 0, 1).contiguous()
    c2b = torch.from_numpy(arr[3184:3200].copy())
    c3w = torch.from_numpy(arr[3200:3248].reshape(3, 16, 1, 1).copy())
    c3b = torch.from_numpy(arr[3248:3251].copy())
    return {"c1.weight": c1w, "c1.bias": c1b, "c2.weight": c2w, "c2.bias": c2b, "c3.weight": c3w, "c3.bias": c3b}


def _pack_mpp_weights_fp16(weights_pt: Path) -> list[int]:
    """Pack trained FgCoreAINet weights into the exact 3251-half FP16 HWIO layout for MPPTensorOpsConvolution2d.

    Layout (uint16_t raw IEEE-754 binary16):
      [0..863]:     c1.weight [16, 6, 3, 3] transposed to [KH=3, KW=3, I=6, O=16]
                    element (co, ci, kw, kh) at co + 16 * (ci + 6 * (kw + 3 * kh))
      [864..879]:   c1.bias   [16]
      [880..3183]:  c2.weight [16, 16, 3, 3] transposed to [KH=3, KW=3, I=16, O=16]
                    element (co, ci, kw, kh) at co + 16 * (ci + 16 * (kw + 3 * kh))
      [3184..3199]: c2.bias   [16]
      [3200..3247]: c3.weight [3, 16, 1, 1] laid out as co * 16 + ci
      [3248..3250]: c3.bias   [3]
    """
    import torch

    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    c1w = sd["c1.weight"].detach().cpu().to(torch.float16).permute(2, 3, 1, 0).contiguous()
    c1b = sd["c1.bias"].detach().cpu().to(torch.float16).contiguous()
    c2w = sd["c2.weight"].detach().cpu().to(torch.float16).permute(2, 3, 1, 0).contiguous()
    c2b = sd["c2.bias"].detach().cpu().to(torch.float16).contiguous()
    c3w = sd["c3.weight"].detach().cpu().to(torch.float16).reshape(3, 16).contiguous()
    c3b = sd["c3.bias"].detach().cpu().to(torch.float16).contiguous()

    assert tuple(c1w.shape) == (3, 3, 6, 16), f"Unexpected c1.weight shape {tuple(c1w.shape)}"
    assert tuple(c1b.shape) == (16,), f"Unexpected c1.bias shape {tuple(c1b.shape)}"
    assert tuple(c2w.shape) == (3, 3, 16, 16), f"Unexpected c2.weight shape {tuple(c2w.shape)}"
    assert tuple(c2b.shape) == (16,), f"Unexpected c2.bias shape {tuple(c2b.shape)}"
    assert tuple(c3w.shape) == (3, 16), f"Unexpected c3.weight shape {tuple(c3w.shape)}"
    assert tuple(c3b.shape) == (3,), f"Unexpected c3.bias shape {tuple(c3b.shape)}"

    flat = torch.cat(
        [
            c1w.reshape(-1),
            c1b.reshape(-1),
            c2w.reshape(-1),
            c2b.reshape(-1),
            c3w.reshape(-1),
            c3b.reshape(-1),
        ],
        dim=0,
    ).contiguous()
    assert flat.numel() == 3251, f"Expected 3251 halfs, got {flat.numel()}"
    return [int(v) for v in flat.view(torch.uint16).tolist()]


def emit_header(
    pkg_dir: Path,
    out_h: Path,
    quant_note: str,
    weights_pt: Path | None = None,
    compression_tag: str | None = None,
) -> None:
    if not pkg_dir.is_dir():
        raise SystemExit(f"--emit-header expects an .mtlpackage directory, got: {pkg_dir}")

    files = sorted(p for p in pkg_dir.rglob("*") if p.is_file())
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
    comp_tag = compression_tag or "w8"
    lines = [
        "// Generated by dm/gfx/tools/build_fg_coreai.py from Core AI .mtlpackage: do not edit",
        f"// Model: FgCoreAINet (6->16 3x3 + SiLU -> 16->16 3x3 d=2 + SiLU -> 16->3 1x1, {quant_note})",
        f"// Bundle: {len(entries)} files, {total_bytes} bytes, sha256[:16]={pkg_hash}, compression={comp_tag}",
        "#pragma once",
        "#include <stdint.h>",
        f'#define FG_COREAI_PKG_HASH "{pkg_hash}"',
        f"#define FG_COREAI_PKG_TOTAL_BYTES {total_bytes}u",
        f'#define FG_COREAI_COMPRESSION "{comp_tag}"',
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

    if weights_pt is not None:
        w_u16 = _pack_mpp_weights_fp16(weights_pt)
        lines.append("// Exact trained FP16 HWIO weights + biases for inline MPPTensorOpsConvolution2d (fg_mpp_flow_l1)")
        lines.append("// Layout: [0..863] c1.weight [3,3,6,16], [864..879] c1.bias [16],")
        lines.append("//         [880..3183] c2.weight [3,3,16,16], [3184..3199] c2.bias [16],")
        lines.append("//         [3200..3247] c3.weight [3,16], [3248..3250] c3.bias [3]")
        lines.append(f"#define FG_MPP_WEIGHT_HALFS {len(w_u16)}u")
        lines.append("static const uint16_t k_fg_mpp_weights_fp16[FG_MPP_WEIGHT_HALFS] = {")
        for off in range(0, len(w_u16), 12):
            chunk = w_u16[off : off + 12]
            hex_row = ", ".join(f"0x{v:04x}" for v in chunk)
            lines.append(f"    {hex_row},")
        lines.append("};")
        lines.append("")

    out_h.parent.mkdir(parents=True, exist_ok=True)
    out_h.write_bytes(("\n".join(lines)).encode("utf-8"))
    extra = f", mpp_weights={len(w_u16)} halfs" if weights_pt is not None else ""
    print(f"Wrote {out_h}: {len(entries)} files, {total_bytes} payload bytes, hash={pkg_hash}, compression={comp_tag}{extra}")


def make_ane_flow_class():
    import torch
    import torch.nn as nn
    import torch.nn.functional as F

    class FgAneFlowNet(nn.Module):
        """Static [1, 6, 135, 240] -> [1, 3, 135, 240] dilated multi-scale residual optical-flow +
        disocclusion CNN for dedicated Apple Neural Engine execution.

        Input x: [1, 6, 135, 240] FP16
          ch0..2: cur_l1  (Y, gx, gy)
          ch3..5: prev_l1 (Y, gx, gy)
        Output y: [1, 3, 135, 240] FP16
          ch0: flow_x / 16.0 (240x135 grid units)
          ch1: flow_y / 16.0 (240x135 grid units)
          ch2: disocclusion / confidence logit (sigmoid -> [0, 1])
        Receptive field: 19x19 on 240x135 (76x76 at 1080p) via d=1,2,4,1 dilated pyramid with zero
        odd-height downsample mismatches.
        """

        def __init__(self) -> None:
            super().__init__()
            self.c1 = nn.Conv2d(6, 16, kernel_size=3, padding=1, bias=True)
            self.c2 = nn.Conv2d(16, 24, kernel_size=3, padding=2, dilation=2, bias=True)
            self.c3 = nn.Conv2d(24, 24, kernel_size=3, padding=4, dilation=4, bias=True)
            self.c4 = nn.Conv2d(24 + 16, 16, kernel_size=3, padding=1, bias=True)
            self.c5 = nn.Conv2d(16, 3, kernel_size=1, padding=0, bias=True)

        def forward(self, x):
            h1 = F.silu(self.c1(x))
            h2 = F.silu(self.c2(h1))
            h3 = F.silu(self.c3(h2))
            h4 = F.silu(self.c4(torch.cat((h3, h1), dim=1)))
            return self.c5(h4)

    return FgAneFlowNet


def _synth_ane_flow_batch(batch_size: int, h: int, w: int, device, gen):
    """Synthesize (cur, prev) pairs with multi-object motion, cel-shaded interiors, and static HUD
    at 240x135 scale without needing pre-computed GPU block-matching m1."""
    import torch
    import torch.nn.functional as F

    yy = torch.arange(h, device=device, dtype=torch.float32).view(1, h, 1).expand(batch_size, h, w)
    xx = torch.arange(w, device=device, dtype=torch.float32).view(1, 1, w).expand(batch_size, h, w)

    pan_x = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 14.0 - 7.0
    pan_y = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 8.0 - 4.0
    still = (torch.rand((batch_size, 1, 1), device=device, generator=gen) < 0.15)
    pan_x = torch.where(still, torch.zeros_like(pan_x), pan_x)
    pan_y = torch.where(still, torch.zeros_like(pan_y), pan_y)

    f1x = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.18 + 0.05
    f1y = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.18 + 0.05
    f2x = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.36 + 0.14
    f2y = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.36 + 0.14
    p1 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (2.0 * math.pi)
    p2 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (2.0 * math.pi)
    base = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.35 + 0.25
    a1 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.24 + 0.08
    a2 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.14 + 0.04

    def bg(ux, uy):
        return (base + a1 * torch.sin(ux * f1x + uy * f1y + p1) + a2 * torch.cos(ux * f2x - uy * f2y + p2)).clamp(0.05, 0.92)

    cur = bg(xx, yy)
    prev = bg(xx + pan_x, yy + pan_y)
    gt_vx = pan_x.expand(batch_size, h, w).clone()
    gt_vy = pan_y.expand(batch_size, h, w).clone()
    valid_conf = torch.ones((batch_size, h, w), device=device, dtype=torch.float32)

    for _ in range(2):
        cx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (w - 24) + 12.0
        cy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (h - 24) + 12.0
        rx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 8.0 + 5.0
        ry = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 8.0 + 5.0
        ovx = (pan_x + torch.rand((batch_size, 1, 1), device=device, generator=gen) * 4.0 - 2.0).clamp(-8.0, 8.0)
        ovy = (pan_y + torch.rand((batch_size, 1, 1), device=device, generator=gen) * 4.0 - 2.0).clamp(-5.0, 5.0)
        fill = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.55 + 0.28
        in_c = ((xx - cx).abs() <= rx) & ((yy - cy).abs() <= ry)
        out_c = ((xx - cx).abs() <= rx + 1.5) & ((yy - cy).abs() <= ry + 1.5) & (~in_c)
        in_p = ((xx - (cx - ovx)).abs() <= rx) & ((yy - (cy - ovy)).abs() <= ry)
        out_p = ((xx - (cx - ovx)).abs() <= rx + 1.5) & ((yy - (cy - ovy)).abs() <= ry + 1.5) & (~in_p)
        cur = torch.where(in_c, fill.expand_as(cur), torch.where(out_c, torch.full_like(cur, 0.04), cur))
        prev = torch.where(in_p, fill.expand_as(prev), torch.where(out_p, torch.full_like(prev, 0.04), prev))
        om = in_c | out_c
        gt_vx = torch.where(om, ovx.expand_as(gt_vx), gt_vx)
        gt_vy = torch.where(om, ovy.expand_as(gt_vy), gt_vy)

    # Static HUD badge (gt_v = 0, valid_conf = 1)
    hx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (w - 20) + 8.0
    hy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (h - 20) + 8.0
    hud = ((xx - hx).abs() <= 3.5) & ((yy - hy).abs() <= 2.5)
    cur = torch.where(hud, torch.full_like(cur, 0.96), cur)
    prev = torch.where(hud, torch.full_like(prev, 0.96), prev)
    gt_vx = torch.where(hud, torch.zeros_like(gt_vx), gt_vx)
    gt_vy = torch.where(hud, torch.zeros_like(gt_vy), gt_vy)

    def grads(im):
        p = F.pad(im.unsqueeze(1), (1, 1, 1, 1), mode="replicate")[:, 0]
        return 0.5 * (p[:, 1:-1, 2:] - p[:, 1:-1, :-2]), 0.5 * (p[:, 2:, 1:-1] - p[:, :-2, 1:-1])

    cgx, cgy = grads(cur)
    pgx, pgy = grads(prev)
    x_in = torch.stack((cur, cgx, cgy, prev, pgx, pgy), dim=1)
    gt = torch.stack((gt_vx, gt_vy, valid_conf), dim=1)
    return x_in, gt, hud


def train_ane_flow(out_pt: Path, steps: int, batch_size: int, seed: int) -> None:
    import torch
    import torch.nn.functional as F

    torch.manual_seed(seed)
    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    if device.type == "cuda":
        torch.cuda.manual_seed_all(seed)
    gen = torch.Generator(device=device)
    gen.manual_seed(seed)

    Net = make_ane_flow_class()
    model = Net().to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=3.0e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=2e-4)

    for _ in range(steps):
        x_in, gt, hud = _synth_ane_flow_batch(batch_size, 68, 120, device, gen)
        out = model(x_in)
        pred_v = out[:, 0:2] * 16.0
        gt_v = gt[:, 0:2]
        w_map = 1.0 + 2.5 * hud.unsqueeze(1).float()
        loss_v = (w_map * F.smooth_l1_loss(pred_v, gt_v, beta=0.25, reduction="none")).mean()
        err = (pred_v.detach() - gt_v).pow(2).sum(dim=1, keepdim=True).sqrt()
        target_conf = torch.exp(-0.5 * err).clamp(0.0, 1.0)
        loss_c = F.binary_cross_entropy_with_logits(out[:, 2:3], target_conf)
        loss = loss_v + 0.25 * loss_c
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 2.0)
        opt.step()
        sched.step()

    val_gen = torch.Generator(device=device)
    val_gen.manual_seed(seed + 5050)
    m16 = Net().to(device)
    m16.load_state_dict(model.state_dict())
    m16.eval().half()
    zero_sq = pred_sq = 0.0
    tot = 0
    with torch.no_grad():
        for _ in range(10):
            x_in, gt, _ = _synth_ane_flow_batch(16, 135, 240, device, val_gen)
            pred_v = m16(x_in.half())[:, 0:2].float() * 16.0
            gt_v = gt[:, 0:2]
            zero_sq += float(gt_v.pow(2).sum().item())
            pred_sq += float((pred_v - gt_v).pow(2).sum().item())
            tot += int(gt_v.numel())

    drop = (1.0 - pred_sq / max(zero_sq, 1e-12)) * 100.0
    out_pt.parent.mkdir(parents=True, exist_ok=True)
    torch.save({k: v.detach().cpu().half() for k, v in model.state_dict().items()}, out_pt)
    info = {
        "model": "FgAneFlowNet",
        "device": torch.cuda.get_device_name(0) if device.type == "cuda" else "cpu",
        "params": sum(p.numel() for p in model.parameters()),
        "val_zero_mse": round(zero_sq / max(1, tot), 4),
        "val_pred_mse": round(pred_sq / max(1, tot), 4),
        "val_mse_reduction_pct": round(drop, 2),
    }
    print(json.dumps(info, indent=2))
    if drop < 55.0:
        raise SystemExit(f"FgAneFlowNet MSE reduction {drop:.2f}% < 55.0%")


def export_ane_mlmodelc(weights_pt: Path, out_mlmodelc: Path) -> None:
    import shutil
    import subprocess
    import tempfile
    import numpy as np
    import torch
    import coremltools as ct
    import coremltools.optimize.coreml as cto

    Net = make_ane_flow_class()
    m = Net().eval()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    m.load_state_dict({k: v.float() for k, v in sd.items()})
    x_ex = torch.randn(1, 6, 135, 240, dtype=torch.float32) * 0.25
    with torch.no_grad():
        traced = (
            torch.jit.trace(m, x_ex)
            if hasattr(torch.jit, "trace")
            else torch.export.export(m, (x_ex,)).run_decompositions({})
        )
    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="x", shape=(1, 6, 135, 240), dtype=np.float16)],
        outputs=[ct.TensorType(name="y", dtype=np.float16)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS18,
    )
    cfg = cto.OptimizationConfig(
        global_config=cto.OpPalettizerConfig(mode="kmeans", nbits=6, weight_threshold=64)
    )
    ml_pal = cto.palettize_weights(ml, cfg)
    with tempfile.TemporaryDirectory(prefix="fg_ane_") as td:
        pkg = Path(td) / "FgAneFlow.mlpackage"
        ml_pal.save(str(pkg))
        comp_out = Path(td) / "compiled"
        comp_out.mkdir()
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(pkg), str(comp_out)], check=True)
        src_c = comp_out / "FgAneFlow.mlmodelc"
        if out_mlmodelc.exists():
            shutil.rmtree(out_mlmodelc)
        out_mlmodelc.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(src_c, out_mlmodelc)
    print(f"Exported w6_pal FgAneFlowNet -> {out_mlmodelc}")


def append_ane_header(mlmodelc_dir: Path, out_h: Path) -> None:
    files = sorted(p for p in mlmodelc_dir.rglob("*") if p.is_file())
    if not files:
        raise SystemExit(f"No files found inside {mlmodelc_dir}")
    text = out_h.read_text(encoding="utf-8")
    marker = "// --- Wave 50 FgAneFlowNet CoreML ANE bundle ---"
    if marker in text:
        text = text[: text.index(marker)].rstrip("\r\n") + "\n"
    text = text.replace("\r\n", "\n")

    hasher = hashlib.sha256()
    entries = []
    total_bytes = 0
    for idx, fpath in enumerate(files):
        rel = fpath.relative_to(mlmodelc_dir).as_posix()
        data = fpath.read_bytes()
        hasher.update(rel.encode("utf-8") + b"\0" + data)
        total_bytes += len(data)
        entries.append((idx, rel, data))
    pkg_hash = hasher.hexdigest()[:16]

    lines = [
        "",
        marker,
        '#include "nvn_ane.h"',
        f'#define FG_ANE_PKG_HASH "{pkg_hash}"',
        f"#define FG_ANE_PKG_TOTAL_BYTES {total_bytes}u",
        '#define FG_ANE_COMPRESSION "w6_pal"',
        "",
    ]
    for idx, rel, data in entries:
        lines.append(f"// {rel} ({len(data)} bytes)")
        lines.append(f"static const unsigned char k_fg_ane_file_{idx}[] = {{")
        for off in range(0, len(data), 16):
            row = ", ".join(f"0x{b:02x}" for b in data[off : off + 16])
            lines.append(f"    {row},")
        lines.append("};")
        lines.append("")
    lines.append("static const nvn_ane_file_t k_fg_ane_files[] = {")
    for idx, rel, data in entries:
        lines.append(f'    {{"{rel}", k_fg_ane_file_{idx}, {len(data)}u}},')
    lines.append("};")
    lines.append(f"#define FG_ANE_PKG_FILE_COUNT {len(entries)}u")
    lines.append("")

    out_h.write_bytes((text + "\n".join(lines)).encode("utf-8"))
    print(f"Appended FgAneFlowNet ANE bundle to {out_h}: {len(entries)} files, {total_bytes} B, hash={pkg_hash}")


def main() -> None:
    ap = argparse.ArgumentParser(description="Core AI + MPP + ANE FrameGen optical flow builder")
    ap.add_argument("--train-pt", type=Path, help="Train FgCoreAINet and save FP16 state_dict (.pt)")
    ap.add_argument("--train-ane-pt", type=Path, help="Train FgAneFlowNet (dedicated ANE) and save FP16 state_dict (.pt)")
    ap.add_argument("--steps", type=int, default=1800, help="Training optimizer steps (default: 1800)")
    ap.add_argument("--batch-size", type=int, default=24, help="Training batch size (default: 24)")
    ap.add_argument("--seed", type=int, default=3401, help="Deterministic RNG seed (default: 3401)")
    ap.add_argument("--dkm-bits", type=int, choices=[0, 4, 6], default=0, help="Differentiable K-Means training-time palettization bits (default: 0=off)")
    ap.add_argument("--metrics-json", type=Path, help="Optional JSON path for training metrics")

    ap.add_argument("--explore", action="store_true", help="Explore coreai-opt compression frontier vs FP16 baseline")
    ap.add_argument("--export-aimodel", type=Path, help="Export trained weights to Core AI .aimodel")
    ap.add_argument("--doctor", type=Path, help="Inspect .aimodel via coreai-build for producer, FP32 leaks, and rounding traps")
    ap.add_argument("--debug-info", action="store_true", help="Include Core AI Debugger source attribution in exported .aimodel")
    ap.add_argument("--extract-header-weights", nargs=2, metavar=("IN_H", "OUT_PT"), help="Extract k_fg_mpp_weights_fp16 from header into a .pt checkpoint")
    ap.add_argument("--export-ane-mlmodelc", nargs=2, metavar=("WEIGHTS_PT", "OUT_MLMODELC"), help="Export FgAneFlowNet w6_pal CoreML .mlmodelc")
    ap.add_argument("--append-ane-header", nargs=2, metavar=("MLMODELC_DIR", "OUT_H"), help="Append FgAneFlowNet .mlmodelc bundle to header")
    ap.add_argument("--weights", type=Path, help="Trained weights .pt path for --explore / --export-aimodel / --emit-header")
    ap.add_argument(
        "--quantize",
        choices=["none", "w8", "w8_mse", "w6_pal", "w4_pal", "w4_clip", "w4_mse"],
        default="w8",
        help="coreai-opt compression preset",
    )

    ap.add_argument("--emit-header", nargs=2, metavar=("PKG_DIR", "OUT_H"), help="Embed .mtlpackage (+ optional FP16 weights) into C header")
    ap.add_argument("--quant-note", default="FP16 I/O", help="Header comment note for compression mode")
    ap.add_argument("--compression-tag", default=None, help="Short compression identifier emitted as FG_COREAI_COMPRESSION")

    args = ap.parse_args()
    ran = False
    if args.extract_header_weights:
        import torch

        sd_h = _load_mpp_weights_from_header(Path(args.extract_header_weights[0]))
        out_pt = Path(args.extract_header_weights[1])
        out_pt.parent.mkdir(parents=True, exist_ok=True)
        torch.save({k: v.half() for k, v in sd_h.items()}, out_pt)
        print(f"Extracted FgCoreAINet header weights -> {out_pt}")
        ran = True
    if args.train_pt:
        train_model(args.train_pt, args.steps, args.batch_size, args.seed, args.metrics_json, dkm_bits=args.dkm_bits)
        ran = True
    if args.train_ane_pt:
        train_ane_flow(args.train_ane_pt, args.steps, args.batch_size, args.seed + 5002)
        ran = True
    if args.explore:
        if not args.weights:
            raise SystemExit("--explore requires --weights <weights.pt>")
        explore_compression(args.weights, args.seed)
        ran = True
    if args.export_aimodel:
        if not args.weights:
            raise SystemExit("--export-aimodel requires --weights <weights.pt>")
        export_aimodel(args.weights, args.export_aimodel, args.quantize, debug_info=args.debug_info)
        ran = True
    if args.doctor:
        doctor_aimodel(args.doctor)
        ran = True
    if args.export_ane_mlmodelc:
        export_ane_mlmodelc(Path(args.export_ane_mlmodelc[0]), Path(args.export_ane_mlmodelc[1]))
        ran = True
    if args.emit_header:
        emit_header(
            Path(args.emit_header[0]),
            Path(args.emit_header[1]),
            args.quant_note,
            weights_pt=args.weights,
            compression_tag=args.compression_tag,
        )
        ran = True
    if args.append_ane_header:
        append_ane_header(Path(args.append_ane_header[0]), Path(args.append_ane_header[1]))
        ran = True
    if not ran:
        ap.print_help()
        raise SystemExit(2)


if __name__ == "__main__":
    main()
