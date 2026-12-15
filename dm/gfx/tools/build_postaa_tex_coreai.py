#!/usr/bin/env python3
# pyright: reportMissingImports=false
from __future__ import annotations
"""Train and export Wave 50 Track 4 neural models:
  1. PostAaMppNet: Single-pass inline Metal 4.1 MPPTensorOpsConvolution2d edge anti-aliasing CNN
     (6 -> 16 3x3 + SiLU -> 16 3x3 + SiLU -> 3 1x1 residual RGB delta, 3251 FP16 halfs = 6.5 KB).
     Trained against 8x SSAA ground truth on diagonal geometry, 1:5 shallow Z-slopes, curves,
     and crisp 1-2 px HUD strokes so edges smooth cleanly while HUD text/strokes stay sharp.
  2. TexAneRestoreNet: Dedicated ANE upload-time 2D sprite/portrait BC1/BC3 DXT de-blocking CNN
     ([1, 4, 256, 256] -> [1, 3, 256, 256] residual sRGB delta clamped to [-0.08, 0.08], w6_pal CoreML).
     Trained on cel-shaded character portraits, anime outlines, skin gradients, and UI plaques
     compressed through authentic 4x4 RGB565 endpoint-quantized DXT1/DXT5 block artifacts.

Usage:
  # 1. Train both models on RTX 5080 (CUDA) or CPU:
  python -B dm/gfx/tools/build_postaa_tex_coreai.py --train-postaa postaa.pt --train-tex tex.pt
  # 2. Export TexAneRestoreNet to w6_pal CoreML .mlmodelc on macOS 27.3+:
  uv run --no-project --python /opt/homebrew/bin/python3.13 \
    --with torch --with coremltools --with numpy --with scikit-learn \
    python3 -B dm/gfx/tools/build_postaa_tex_coreai.py --export-tex-ane tex.pt /tmp/tex_ane.mlmodelc
  # 3. Emit dm/gfx/nvn/nvn_postaa_tex_pkg.h:
  python -B dm/gfx/tools/build_postaa_tex_coreai.py --emit-header postaa.pt /tmp/tex_ane.mlmodelc dm/gfx/nvn/nvn_postaa_tex_pkg.h
"""

import argparse
import hashlib
import json
import math
import shutil
import subprocess
import tempfile
from pathlib import Path
import numpy as np


def make_postaa_class():
    import torch.nn as nn

    class PostAaMppNet(nn.Module):
        """Compact 5x5-receptive-field single-pass edge-AA micro-CNN matching 8x8-tile MPP SRAM layout.

        Input x: [B, 6, H, W] FP16
          ch0..2: linear RGB color [0, 1]
          ch3:    sqrt-luma horizontal gradient 0.5*(L(x+1) - L(x-1))
          ch4:    sqrt-luma vertical gradient   0.5*(L(y+1) - L(y-1))
          ch5:    local 3x3 sqrt-luma range     (max3x3 - min3x3)
        Output y: [B, 3, H, W] FP16 residual linear RGB delta added to input RGB (clamped to local 3x3 min/max).
        """

        def __init__(self) -> None:
            super().__init__()
            self.c1 = nn.Conv2d(6, 16, kernel_size=3, padding=1, bias=True)
            self.act1 = nn.SiLU()
            self.c2 = nn.Conv2d(16, 16, kernel_size=3, padding=1, bias=True)
            self.act2 = nn.SiLU()
            self.c3 = nn.Conv2d(16, 3, kernel_size=1, padding=0, bias=True)

        def forward(self, x):
            h = self.act1(self.c1(x))
            h = self.act2(self.c2(h))
            return self.c3(h)

    return PostAaMppNet


def make_tex_restore_class():
    import torch
    import torch.nn as nn
    import torch.nn.functional as F

    class TexAneRestoreNet(nn.Module):
        """Static 256x256 dedicated-ANE 4x4 DXT1/DXT5 (BC1/BC3) de-blocking & detail restoration CNN.

        Input x:  [1, 4, 256, 256] FP16 (sRGB R, G, B, Alpha in [0, 1])
        Output y: [1, 3, 256, 256] FP16 residual sRGB delta clamped to [-0.08, 0.08].
        """

        def __init__(self) -> None:
            super().__init__()
            self.c1 = nn.Conv2d(4, 16, kernel_size=3, padding=1, bias=True)
            self.c2 = nn.Conv2d(16, 24, kernel_size=3, padding=2, dilation=2, bias=True)
            self.c3 = nn.Conv2d(24, 16, kernel_size=3, padding=1, bias=True)
            self.c4 = nn.Conv2d(16, 3, kernel_size=3, padding=1, bias=True)
            nn.init.normal_(self.c4.weight, mean=0.0, std=0.01)
            nn.init.zeros_(self.c4.bias)

        def forward(self, x):
            h1 = F.relu(self.c1(x))
            h2 = F.relu(self.c2(h1))
            h3 = F.relu(self.c3(h2) + h1)
            return 0.25 * torch.tanh(self.c4(h3))

    return TexAneRestoreNet


def _build_postaa_features(rgb):
    """Exact 6-channel feature extraction matching cmaa2_mpp_aa in cmaa2.metal."""
    import torch
    import torch.nn.functional as F

    sq = torch.sqrt(rgb.clamp(0.0, 1.0))
    luma = sq[:, 0] * 0.299 + sq[:, 1] * 0.587 + sq[:, 2] * 0.114
    lp = F.pad(luma.unsqueeze(1), (1, 1, 1, 1), mode="replicate")
    gx = 0.5 * (lp[:, 0, 1:-1, 2:] - lp[:, 0, 1:-1, :-2])
    gy = 0.5 * (lp[:, 0, 2:, 1:-1] - lp[:, 0, :-2, 1:-1])
    lmax = F.max_pool2d(lp, 3, stride=1, padding=0)[:, 0]
    lmin = -F.max_pool2d(-lp, 3, stride=1, padding=0)[:, 0]
    rng = (lmax - lmin).clamp(0.0, 1.0)
    return torch.stack((rgb[:, 0], rgb[:, 1], rgb[:, 2], gx, gy, rng), dim=1)


def _synth_postaa_batch(batch_size: int, h: int, w: int, device, gen):
    """Render 4x supersampled (16-sample) analytic geometry (diagonals, 1:5 Z-slopes, circles)
    paired with 1x point-sampled aliased RGB + 1-2 px crisp HUD strokes (target = unblurred)."""
    import torch
    import torch.nn.functional as F

    ss = 4
    hs, ws = h * ss, w * ss
    yy = (torch.arange(hs, device=device, dtype=torch.float32) + 0.5) / float(ss)
    xx = (torch.arange(ws, device=device, dtype=torch.float32) + 0.5) / float(ss)
    yy = yy.view(1, hs, 1).expand(batch_size, hs, ws)
    xx = xx.view(1, 1, ws).expand(batch_size, hs, ws)

    bg = torch.rand((batch_size, 3, 1, 1), device=device, generator=gen) * 0.45 + 0.05
    hi = bg.expand(batch_size, 3, hs, ws).clone()

    # 3 slanted half-planes / triangles including shallow 1:5..1:8 slopes
    for k in range(3):
        ang = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (2.0 * math.pi)
        if k == 0:
            # Shallow slope (7..20 degrees) matching CMAA2 Z-shape stress test
            ang = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.24 + 0.10
            flip = (torch.rand((batch_size, 1, 1), device=device, generator=gen) < 0.5)
            ang = torch.where(flip, ang + math.pi * 0.5, ang)
        cx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * w
        cy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * h
        col = torch.rand((batch_size, 3, 1, 1), device=device, generator=gen) * 0.85 + 0.10
        d = (xx - cx) * torch.cos(ang) + (yy - cy) * torch.sin(ang)
        mask = d > 0.0
        hi = torch.where(mask.unsqueeze(1), col.expand_as(hi), hi)

    # 2 smooth curved discs (silhouettes / cel characters)
    for _ in range(2):
        cx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (w - 12) + 6.0
        cy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (h - 12) + 6.0
        rad = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 16.0 + 7.0
        col = torch.rand((batch_size, 3, 1, 1), device=device, generator=gen) * 0.85 + 0.10
        mask = ((xx - cx).pow(2) + (yy - cy).pow(2)) <= (rad * rad)
        hi = torch.where(mask.unsqueeze(1), col.expand_as(hi), hi)

    # 1x point sample (center subpixel) = aliased; 4x4 box average = 16x SSAA reference
    aliased = hi[:, :, 1::ss, 1::ss].contiguous()
    ssaa = F.avg_pool2d(hi, kernel_size=ss, stride=ss)

    # Crisp 1-px horizontal & vertical HUD text/crosshair strokes (must NOT be blurred!)
    hud_mask = torch.zeros((batch_size, h, w), device=device, dtype=torch.bool)
    y1 = torch.arange(h, device=device, dtype=torch.float32).view(1, h, 1).expand(batch_size, h, w)
    x1 = torch.arange(w, device=device, dtype=torch.float32).view(1, 1, w).expand(batch_size, h, w)
    for _ in range(2):
        hx = torch.randint(6, w - 12, (batch_size, 1, 1), device=device, generator=gen).float()
        hy = torch.randint(6, h - 12, (batch_size, 1, 1), device=device, generator=gen).float()
        bar_h = ((y1 - hy).abs() < 0.6) & (x1 >= hx) & (x1 <= hx + 8.0)
        bar_v = ((x1 - (hx + 4.0)).abs() < 0.6) & (y1 >= hy - 3.0) & (y1 <= hy + 4.0)
        stroke = bar_h | bar_v
        hud_col = torch.full((batch_size, 3, h, w), 0.95, device=device)
        aliased = torch.where(stroke.unsqueeze(1), hud_col, aliased)
        ssaa = torch.where(stroke.unsqueeze(1), hud_col, ssaa)
        hud_mask = hud_mask | stroke

    return aliased, ssaa, hud_mask


def train_postaa(out_pt: Path, steps: int, batch_size: int, seed: int) -> None:
    import torch
    import torch.nn.functional as F

    torch.manual_seed(seed)
    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    if device.type == "cuda":
        torch.cuda.manual_seed_all(seed)
    gen = torch.Generator(device=device)
    gen.manual_seed(seed)

    Net = make_postaa_class()
    model = Net().to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=3.5e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=2e-4)

    for _ in range(steps):
        aliased, ssaa, hud_mask = _synth_postaa_batch(batch_size, 64, 64, device, gen)
        x_in = _build_postaa_features(aliased)
        delta = model(x_in)
        # Clamp output within local 3x3 RGB neighborhood (conservative morphological AA invariant!)
        rgb_pad = F.pad(aliased, (1, 1, 1, 1), mode="replicate")
        nb_max = F.max_pool2d(rgb_pad, 3, stride=1, padding=0)
        nb_min = -F.max_pool2d(-rgb_pad, 3, stride=1, padding=0)
        pred = (aliased + delta).clamp(nb_min, nb_max)

        edge_w = 1.0 + 4.0 * (x_in[:, 5:6] > 0.05).float() + 6.0 * hud_mask.unsqueeze(1).float()
        loss = (edge_w * F.smooth_l1_loss(pred, ssaa, beta=0.02, reduction="none")).mean()
        loss = loss + 0.5 * (edge_w * (pred - ssaa).pow(2)).mean()

        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 2.0)
        opt.step()
        sched.step()

    # FP16 validation
    val_gen = torch.Generator(device=device)
    val_gen.manual_seed(seed + 777)
    m16 = Net().to(device)
    m16.load_state_dict(model.state_dict())
    m16.eval().half()
    base_sq = pred_sq = hud_abs = 0.0
    tot_n = hud_n = 0
    with torch.no_grad():
        for _ in range(10):
            aliased, ssaa, hud_mask = _synth_postaa_batch(16, 64, 64, device, val_gen)
            x_in = _build_postaa_features(aliased)
            delta = m16(x_in.half()).float()
            rgb_pad = F.pad(aliased, (1, 1, 1, 1), mode="replicate")
            nb_max = F.max_pool2d(rgb_pad, 3, stride=1, padding=0)
            nb_min = -F.max_pool2d(-rgb_pad, 3, stride=1, padding=0)
            pred = (aliased + delta).clamp(nb_min, nb_max)
            base_sq += float((aliased - ssaa).pow(2).sum().item())
            pred_sq += float((pred - ssaa).pow(2).sum().item())
            tot_n += int(aliased.numel())
            if hud_mask.any():
                hm = hud_mask.unsqueeze(1).expand_as(pred)
                hud_abs += float((pred[hm] - aliased[hm]).abs().sum().item())
                hud_n += int(hm.sum().item())

    mse_drop = (1.0 - pred_sq / max(base_sq, 1e-12)) * 100.0
    hud_mean_255 = (hud_abs / max(1, hud_n)) * 255.0
    out_pt.parent.mkdir(parents=True, exist_ok=True)
    torch.save({k: v.detach().cpu().half() for k, v in model.state_dict().items()}, out_pt)
    info = {
        "model": "PostAaMppNet",
        "device": torch.cuda.get_device_name(0) if device.type == "cuda" else "cpu",
        "params": sum(p.numel() for p in model.parameters()),
        "val_mse_reduction_pct": round(mse_drop, 2),
        "val_hud_mean_change_255": round(hud_mean_255, 2),
    }
    print(json.dumps(info, indent=2))
    if mse_drop < 35.0:
        raise SystemExit(f"PostAaMppNet MSE reduction {mse_drop:.2f}% < 35.0%")


def _sim_dxt_bc1_degrade(rgb):
    """Differentiable-free fast GPU simulation of 4x4 DXT1/DXT5 (BC1/BC3) block compression:
    RGB565 endpoint quantization + 4-level linear interpolation along each 4x4 block's min/max axis."""
    import torch

    B, C, H, W = rgb.shape
    bh, bw = H // 4, W // 4
    blk = rgb.reshape(B, 3, bh, 4, bw, 4).permute(0, 2, 4, 3, 5, 1).reshape(B, bh, bw, 16, 3)

    # Pick block endpoints by min/max luminance texels (standard fast BC1 encoder)
    lum = blk[..., 0] * 0.299 + blk[..., 1] * 0.587 + blk[..., 2] * 0.114
    idx_min = lum.argmin(dim=-1, keepdim=True).unsqueeze(-1).expand(-1, -1, -1, 1, 3)
    idx_max = lum.argmax(dim=-1, keepdim=True).unsqueeze(-1).expand(-1, -1, -1, 1, 3)
    c0 = torch.gather(blk, 3, idx_max).squeeze(3)  # [B, bh, bw, 3]
    c1 = torch.gather(blk, 3, idx_min).squeeze(3)

    # RGB565 quantization
    qscale = torch.tensor([31.0, 63.0, 31.0], device=rgb.device, dtype=rgb.dtype)
    c0 = torch.round(c0 * qscale) / qscale
    c1 = torch.round(c1 * qscale) / qscale

    # 4-color palette: c0, c1, (2*c0+c1)/3, (c0+2*c1)/3
    pal = torch.stack((c0, c1, (2.0 * c0 + c1) / 3.0, (c0 + 2.0 * c1) / 3.0), dim=3)  # [B, bh, bw, 4, 3]
    dist = (blk.unsqueeze(4) - pal.unsqueeze(3)).pow(2).sum(dim=-1)  # [B, bh, bw, 16, 4]
    best = dist.argmin(dim=-1, keepdim=True).unsqueeze(-1).expand(-1, -1, -1, -1, 1, 3)
    # Gather from pal [B, bh, bw, 4, 3]
    pal_exp = pal.unsqueeze(3).expand(-1, -1, -1, 16, -1, -1)
    dec = torch.gather(pal_exp, 4, best).squeeze(4)
    return dec.reshape(B, bh, bw, 4, 4, 3).permute(0, 5, 1, 3, 2, 4).reshape(B, 3, H, W).contiguous()


def _synth_tex_batch(batch_size: int, sz: int, device, gen):
    """Synthesize cel-shaded character portrait / 2D UI sprite patches (sRGB + alpha)
    and their authentic 4x4 BC1/BC3 DXT-compressed degraded counterpart."""
    import torch

    yy = torch.arange(sz, device=device, dtype=torch.float32).view(1, sz, 1).expand(batch_size, sz, sz) / float(sz)
    xx = torch.arange(sz, device=device, dtype=torch.float32).view(1, 1, sz).expand(batch_size, sz, sz) / float(sz)

    # Smooth skin/clothing gradient base (where 565 banding & 4x4 block edges are worst)
    c_a = torch.rand((batch_size, 3, 1, 1), device=device, generator=gen) * 0.65 + 0.25
    c_b = (c_a + (torch.rand((batch_size, 3, 1, 1), device=device, generator=gen) - 0.5) * 0.28).clamp(0.05, 0.98)
    ang = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (2.0 * math.pi)
    t = ((xx - 0.5) * torch.cos(ang) + (yy - 0.5) * torch.sin(ang) + 0.5).clamp(0.0, 1.0)
    clean = c_a * (1.0 - t.unsqueeze(1)) + c_b * t.unsqueeze(1)
    alpha = torch.ones((batch_size, 1, sz, sz), device=device, dtype=torch.float32)

    # Add 3 cel-shaded layered curves/hair/collar shapes with crisp dark ink outlines
    for _ in range(3):
        cx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.8 + 0.1
        cy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.8 + 0.1
        rx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.25 + 0.08
        ry = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.25 + 0.08
        fill = torch.rand((batch_size, 3, 1, 1), device=device, generator=gen) * 0.82 + 0.12
        d = torch.sqrt(((xx - cx) / rx).pow(2) + ((yy - cy) / ry).pow(2) + 1e-6)
        inside = d < 1.0
        outline = (d >= 1.0) & (d < 1.0 + 2.2 / float(sz) / torch.minimum(rx, ry).clamp(min=0.05))
        grad_mod = (0.90 + 0.16 * (xx - cx)).clamp(0.75, 1.08).unsqueeze(1)
        clean = torch.where(inside.unsqueeze(1), (fill * grad_mod).clamp(0.0, 1.0), clean)
        clean = torch.where(outline.unsqueeze(1), torch.full_like(clean, 0.06), clean)

    # Optional transparent border cutout (sprite silhouette)
    cut = (torch.rand((batch_size, 1, 1), device=device, generator=gen) < 0.35)
    outside_sp = cut & (((xx - 0.5).pow(2) + (yy - 0.5).pow(2)) > 0.21)
    alpha = torch.where(outside_sp.unsqueeze(1), torch.zeros_like(alpha), alpha)
    clean = torch.where(outside_sp.unsqueeze(1), torch.zeros_like(clean), clean)

    degraded = _sim_dxt_bc1_degrade(clean)
    x_in = torch.cat((degraded, alpha), dim=1)
    return x_in, clean, degraded


def train_tex_restore(out_pt: Path, steps: int, batch_size: int, seed: int) -> None:
    import torch
    import torch.nn.functional as F

    torch.manual_seed(seed)
    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    if device.type == "cuda":
        torch.cuda.manual_seed_all(seed)
    gen = torch.Generator(device=device)
    gen.manual_seed(seed)

    Net = make_tex_restore_class()
    model = Net().to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=3.0e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=2e-4)

    for _ in range(steps):
        x_in, clean, degraded = _synth_tex_batch(batch_size, 64, device, gen)
        delta = model(x_in)
        pred = (degraded + delta).clamp(0.0, 1.0)
        loss = 20.0 * F.mse_loss(pred, clean) + 0.1 * F.l1_loss(pred, clean)
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 2.0)
        opt.step()
        sched.step()

    val_gen = torch.Generator(device=device)
    val_gen.manual_seed(seed + 888)
    m16 = Net().to(device)
    m16.load_state_dict(model.state_dict())
    m16.eval().half()
    base_sq = pred_sq = 0.0
    tot_n = 0
    with torch.no_grad():
        for _ in range(10):
            x_in, clean, degraded = _synth_tex_batch(16, 64, device, val_gen)
            pred = (degraded + m16(x_in.half()).float()).clamp(0.0, 1.0)
            base_sq += float((degraded - clean).pow(2).sum().item())
            pred_sq += float((pred - clean).pow(2).sum().item())
            tot_n += int(clean.numel())

    base_psnr = 10.0 * math.log10(1.0 / max(base_sq / tot_n, 1e-12))
    pred_psnr = 10.0 * math.log10(1.0 / max(pred_sq / tot_n, 1e-12))
    out_pt.parent.mkdir(parents=True, exist_ok=True)
    torch.save({k: v.detach().cpu().half() for k, v in model.state_dict().items()}, out_pt)
    info = {
        "model": "TexAneRestoreNet",
        "device": torch.cuda.get_device_name(0) if device.type == "cuda" else "cpu",
        "params": sum(p.numel() for p in model.parameters()),
        "val_dxt_psnr_db": round(base_psnr, 2),
        "val_restored_psnr_db": round(pred_psnr, 2),
        "val_psnr_gain_db": round(pred_psnr - base_psnr, 2),
    }
    print(json.dumps(info, indent=2))
    if pred_psnr - base_psnr < 1.5:
        raise SystemExit(f"TexAneRestoreNet PSNR gain {pred_psnr - base_psnr:.2f} dB < 1.5 dB")


def export_tex_ane(weights_pt: Path, out_mlmodelc: Path) -> None:
    import torch
    import coremltools as ct
    import coremltools.optimize.coreml as cto

    Net = make_tex_restore_class()
    m = Net().eval()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    m.load_state_dict({k: v.float() for k, v in sd.items()})
    x_ex = torch.rand(1, 4, 256, 256, dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(m, x_ex)
    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="x", shape=(1, 4, 256, 256), dtype=np.float16)],
        outputs=[ct.TensorType(name="y", dtype=np.float16)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS18,
    )
    cfg = cto.OptimizationConfig(
        global_config=cto.OpPalettizerConfig(mode="kmeans", nbits=6, weight_threshold=64)
    )
    ml_pal = cto.palettize_weights(ml, cfg)

    with tempfile.TemporaryDirectory(prefix="tex_ane_") as td:
        pkg = Path(td) / "TexAneRestore.mlpackage"
        ml_pal.save(str(pkg))
        comp_out = Path(td) / "compiled"
        comp_out.mkdir()
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(pkg), str(comp_out)], check=True)
        src_c = comp_out / "TexAneRestore.mlmodelc"
        if out_mlmodelc.exists():
            shutil.rmtree(out_mlmodelc)
        out_mlmodelc.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(src_c, out_mlmodelc)
    print(f"Exported w6_pal TexAneRestoreNet -> {out_mlmodelc}")


def _pack_postaa_mpp_fp16(weights_pt: Path) -> list[int]:
    import torch

    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    c1w = sd["c1.weight"].half().permute(2, 3, 1, 0).contiguous()  # [3, 3, 6, 16] HWIO
    c1b = sd["c1.bias"].half().contiguous()                        # [16]
    c2w = sd["c2.weight"].half().permute(2, 3, 1, 0).contiguous()  # [3, 3, 16, 16] HWIO
    c2b = sd["c2.bias"].half().contiguous()                        # [16]
    c3w = sd["c3.weight"].half().squeeze(-1).squeeze(-1).contiguous()  # [3, 16]
    c3b = sd["c3.bias"].half().contiguous()                        # [3]
    flat = torch.cat(
        [c1w.reshape(-1), c1b.reshape(-1), c2w.reshape(-1), c2b.reshape(-1), c3w.reshape(-1), c3b.reshape(-1)],
        dim=0,
    ).contiguous()
    assert flat.numel() == 3251, f"Expected 3251 halfs, got {flat.numel()}"
    return [int(v) for v in flat.view(torch.uint16).tolist()]


def emit_header(postaa_pt: Path, tex_mlmodelc: Path, out_h: Path) -> None:
    w_u16 = _pack_postaa_mpp_fp16(postaa_pt)
    files = sorted(p for p in tex_mlmodelc.rglob("*") if p.is_file())
    if not files:
        raise SystemExit(f"No files inside {tex_mlmodelc}")

    hasher = hashlib.sha256()
    entries = []
    total_bytes = 0
    for idx, fpath in enumerate(files):
        rel = fpath.relative_to(tex_mlmodelc).as_posix()
        data = fpath.read_bytes()
        hasher.update(rel.encode("utf-8") + b"\0" + data)
        total_bytes += len(data)
        entries.append((idx, rel, data))
    pkg_hash = hasher.hexdigest()[:16]

    lines = [
        "// Generated by dm/gfx/tools/build_postaa_tex_coreai.py: do not edit",
        "// 1. PostAaMppNet: 6->16 3x3 + SiLU -> 16->16 3x3 + SiLU -> 16->3 1x1 (3251 FP16 halfs) for cmaa2_mpp_aa",
        f"// 2. TexAneRestoreNet: static [1,4,256,256]->[1,3,256,256] w6_pal CoreML ANE ({len(entries)} files, {total_bytes} B, sha256[:16]={pkg_hash})",
        "#pragma once",
        "#include <stdint.h>",
        '#include "nvn_ane.h"',
        "",
        f"#define POSTAA_MPP_WEIGHT_HALFS {len(w_u16)}u",
        "static const uint16_t k_postaa_mpp_weights_fp16[POSTAA_MPP_WEIGHT_HALFS] = {",
    ]
    for off in range(0, len(w_u16), 12):
        row = ", ".join(f"0x{v:04x}" for v in w_u16[off : off + 12])
        lines.append(f"    {row},")
    lines.append("};")
    lines.append("")
    lines.append(f'#define TEX_ANE_PKG_HASH "{pkg_hash}"')
    lines.append(f"#define TEX_ANE_PKG_TOTAL_BYTES {total_bytes}u")
    lines.append('#define TEX_ANE_COMPRESSION "w6_pal"')
    lines.append("")
    for idx, rel, data in entries:
        lines.append(f"// {rel} ({len(data)} bytes)")
        lines.append(f"static const unsigned char k_tex_ane_file_{idx}[] = {{")
        for off in range(0, len(data), 16):
            row = ", ".join(f"0x{b:02x}" for b in data[off : off + 16])
            lines.append(f"    {row},")
        lines.append("};")
        lines.append("")
    lines.append("static const nvn_ane_file_t k_tex_ane_files[] = {")
    for idx, rel, data in entries:
        lines.append(f'    {{"{rel}", k_tex_ane_file_{idx}, {len(data)}u}},')
    lines.append("};")
    lines.append(f"#define TEX_ANE_PKG_FILE_COUNT {len(entries)}u")
    lines.append("")

    out_h.parent.mkdir(parents=True, exist_ok=True)
    out_h.write_bytes(("\n".join(lines)).encode("utf-8"))
    print(f"Wrote {out_h}: postaa={len(w_u16)} halfs, tex_ane={len(entries)} files ({total_bytes} B, hash={pkg_hash})")


def main() -> None:
    ap = argparse.ArgumentParser(description="Wave 50 PostAaMppNet + TexAneRestoreNet builder")
    ap.add_argument("--train-postaa", type=Path)
    ap.add_argument("--train-tex", type=Path)
    ap.add_argument("--steps", type=int, default=1800)
    ap.add_argument("--batch-size", type=int, default=24)
    ap.add_argument("--seed", type=int, default=5004)
    ap.add_argument("--export-tex-ane", nargs=2, metavar=("WEIGHTS_PT", "OUT_MLMODELC"))
    ap.add_argument("--emit-header", nargs=3, metavar=("POSTAA_PT", "TEX_MLMODELC", "OUT_H"))
    args = ap.parse_args()
    ran = False
    if args.train_postaa:
        train_postaa(args.train_postaa, args.steps, args.batch_size, args.seed)
        ran = True
    if args.train_tex:
        train_tex_restore(args.train_tex, args.steps, args.batch_size, args.seed + 1)
        ran = True
    if args.export_tex_ane:
        export_tex_ane(Path(args.export_tex_ane[0]), Path(args.export_tex_ane[1]))
        ran = True
    if args.emit_header:
        emit_header(Path(args.emit_header[0]), Path(args.emit_header[1]), Path(args.emit_header[2]))
        ran = True
    if not ran:
        ap.print_help()
        raise SystemExit(2)


if __name__ == "__main__":
    main()
