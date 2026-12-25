#!/usr/bin/env python3
# pyright: reportMissingImports=false
from __future__ import annotations
"""Train, explore compression, export, and embed the Core AI + MPP Neural Auto-HDR gain network (AutoHdrGainNet).

Pipeline:
  1. Train AutoHdrGainNet (FP16 I/O, 6 -> 16 -> 16 (d=2) -> 2 emissive-gain + HUD/APL gate CNN)
     deterministically on CUDA (RTX 5080) or CPU:
       python -B dm/gfx/tools/build_autohdr_coreai.py --train-pt weights.pt --steps 2500
  2. Explore weight compression frontier on macOS 27.3 with coreai-opt:
       uv run --no-project --python /opt/homebrew/bin/python3.13 \\
         --with torch --with coreai-torch --with coreai-opt \\
         python -B dm/gfx/tools/build_autohdr_coreai.py --explore --weights weights.pt
  3. Convert on macOS 27.3 with Core AI (coreai-torch + coreai-opt):
       uv run --no-project --python /opt/homebrew/bin/python3.13 \\
         --with torch --with coreai-torch --with coreai-opt \\
         python -B dm/gfx/tools/build_autohdr_coreai.py --export-aimodel model.aimodel --weights weights.pt --quantize w6_pal
  4. Compile .aimodel -> .mtlpackage with Apple's Metal package builder:
       xcrun metal-package-builder -ml -a model.aimodel -o model.mtlpackage --mtargetos ios27.2
  5. Embed both the .mtlpackage directory bundle and FP16 HWIO weights into dm/gfx/nvn/nvn_autohdr_coreai_pkg.h:
       python -B dm/gfx/tools/build_autohdr_coreai.py --emit-header model.mtlpackage dm/gfx/nvn/nvn_autohdr_coreai_pkg.h \\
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

    class AutoHdrGainNet(nn.Module):
        """Compact multi-scale Neural Auto-HDR micro-CNN on 240x135 (or 480x270) grid.

        Input x:  [1, 6, H, W] FP16
          ch0: Y_lin      16-tap (4x4) mean linear P3 luminance of cell       [0, 1]
          ch1: Y_max      16-tap (4x4) max linear P3 luminance of cell        [0, 1]
          ch2: chroma     luma-weighted linear P3 chroma                      [0, 1]
          ch3: sub_range  16-tap within-cell luma range (Y_max - Y_min)       [0, 1]
          ch4: em_ctx     60x34 wide (352x352 px) bloom-halo vs 2D/ink score  [-1, 1]
          ch5: scene_key  global frame mean Y_lin (APL / snowfield detector)  [0, 1]

        Output y: [1, 2, H, W] FP16
          ch0: gain_logit     sigmoid -> normalized boost magnitude [0, 1]
          ch1: emissive_logit sigmoid -> emissive vs 2D/portrait/diffuse gate [0, 1]
          Effective normalized EDR gain: g_norm = sigmoid(ch0) * sigmoid(ch1)
        """

        def __init__(self) -> None:
            super().__init__()
            self.c1 = nn.Conv2d(6, 16, kernel_size=3, padding=1, bias=True)
            self.act1 = nn.SiLU()
            self.c2 = nn.Conv2d(16, 16, kernel_size=3, padding=2, dilation=2, bias=True)
            self.act2 = nn.SiLU()
            self.c3 = nn.Conv2d(16, 2, kernel_size=1, padding=0, bias=True)

        def forward(self, x):
            h = self.act1(self.c1(x))
            h = self.act2(self.c2(h))
            return self.c3(h)

    return AutoHdrGainNet


def _tonemap_aces(x):
    a, b, c, d, e = 2.51, 0.03, 2.43, 0.59, 0.14
    return ((x * (a * x + b)) / (x * (c * x + d) + e)).clamp(0.0, 1.0)


def _tonemap_reinhard(x):
    return (x / (1.0 + x)).clamp(0.0, 1.0)


def _tonemap_filmic(x):
    # Smooth Filmic shoulder curve
    x1 = (x * 1.15).clamp(min=0.0)
    return ((x1 * (6.2 * x1 + 0.5)) / (x1 * (6.2 * x1 + 1.7) + 0.06)).clamp(0.0, 1.0)


def _linear_to_p3_expanded(lin):
    """Match present.metal auto_hdr_p3: max(mix(rec709_to_p3(lin), lin, 0.20), 0)."""
    import torch

    r, g, b = lin[:, 0], lin[:, 1], lin[:, 2]
    pr = 0.8224621 * r + 0.1775380 * g
    pg = 0.0331941 * r + 0.9668058 * g
    pb = 0.0170827 * r + 0.0723974 * g + 0.9105199 * b
    p3 = torch.stack((pr, pg, pb), dim=1)
    return (0.80 * p3 + 0.20 * lin).clamp(min=0.0)


def _p3_luma(p3):
    return p3[:, 0] * 0.2289746 + p3[:, 1] * 0.6917385 + p3[:, 2] * 0.0792869


def _build_features_from_hi(p3_sub4):
    """Exact 4x4 (16-tap) sub-cell + 60x34 coarse multi-scale feature extraction matching
    present.metal autohdr_downsample + autohdr_coarse + autohdr_mpp_gain.

    p3_sub4: [B, 3, 4*H, 4*W] linear P3 expanded image in [0, 1].
    Returns x_in [B, 6, H, W] and Y_lin [B, H, W].
    """
    import torch
    import torch.nn.functional as F

    B, _, H4, W4 = p3_sub4.shape
    H, W = H4 // 4, W4 // 4
    y_sub = _p3_luma(p3_sub4)  # [B, 4H, 4W]
    c_max_sub = p3_sub4.amax(dim=1)
    c_min_sub = p3_sub4.amin(dim=1)
    chr_sub = (c_max_sub - c_min_sub).clamp(0.0, 1.0)

    # 4x4 = 16 taps per cell (matches 16-tap bilinear autohdr_downsample)
    y_blk = y_sub.reshape(B, H, 4, W, 4).permute(0, 1, 3, 2, 4).reshape(B, H, W, 16)
    chr_blk = chr_sub.reshape(B, H, 4, W, 4).permute(0, 1, 3, 2, 4).reshape(B, H, W, 16)
    y_lin = y_blk.mean(dim=-1)
    y_max = y_blk.amax(dim=-1)
    y_min = y_blk.amin(dim=-1)
    w_tap = y_blk + 0.04
    chroma = ((chr_blk * w_tap).sum(dim=-1) / w_tap.sum(dim=-1).clamp(min=1e-4)).clamp(0.0, 1.0)
    sub_range = (y_max - y_min).clamp(0.0, 1.0)

    # Exact 3x3 fine neighborhood with replicate clamping (matches autohdr_coarse fblk[6][6])
    yp = F.pad(y_lin.unsqueeze(1), (1, 1, 1, 1), mode="replicate")[:, 0]
    nb_diff = torch.maximum(
        torch.maximum((y_lin - yp[:, 1:-1, :-2]).abs(), (y_lin - yp[:, 1:-1, 2:]).abs()),
        torch.maximum((y_lin - yp[:, :-2, 1:-1]).abs(), (y_lin - yp[:, 2:, 1:-1]).abs()),
    )
    yp_max = F.max_pool2d(F.pad(y_max.unsqueeze(1), (1, 1, 1, 1), mode="replicate"), 3, stride=1, padding=0)[:, 0]
    yp_min = -F.max_pool2d(-F.pad(y_min.unsqueeze(1), (1, 1, 1, 1), mode="replicate"), 3, stride=1, padding=0)[:, 0]

    ink_cell = ((yp_max > 0.55) & (yp_min < 0.11) & ((yp_max - yp_min) > 0.45)).float()
    flat_cell = ((y_max > 0.50) & (sub_range < 0.05) & (nb_diff < 0.04)).float()
    halo_cell = (
        (y_lin > 0.14) & (y_lin < 0.88)
        & (sub_range < 0.34)
        & ((nb_diff > 0.015) | (sub_range > 0.035))
        & (nb_diff < 0.26)
        & (ink_cell < 0.5)
    ).float()
    chr_b = chroma * (y_max > 0.45).float()

    # Pool 4x4 -> coarse [ch, cw] (60x34 at 240x135) + 11x11 wide average (352x352 px at 1080p)
    raw_c = torch.stack((halo_cell, ink_cell, flat_cell, chr_b), dim=1)
    c4 = F.avg_pool2d(raw_c, kernel_size=4, stride=4, ceil_mode=True)
    c_wide = F.avg_pool2d(c4, kernel_size=11, stride=1, padding=5, count_include_pad=False)
    w_halo, w_ink, w_flat, w_chr = c_wide[:, 0], c_wide[:, 1], c_wide[:, 2], c_wide[:, 3]
    em_ctx_c = (
        2.4 * w_halo + 0.72 * w_chr - 2.0 * w_ink
        - 1.15 * w_flat * (1.0 - 1.8 * w_chr).clamp(0.0, 1.0)
    ).clamp(-1.0, 1.0)
    ch_c, cw_c = em_ctx_c.shape[1], em_ctx_c.shape[2]
    em_ctx = F.interpolate(
        em_ctx_c.unsqueeze(1), size=(ch_c * 4, cw_c * 4), mode="bilinear", align_corners=False
    )[:, 0, :H, :W]

    scene_key = y_lin.mean(dim=(1, 2), keepdim=True).expand_as(y_lin)
    x_in = torch.stack((y_lin, y_max, chroma, sub_range, em_ctx, scene_key), dim=1)
    return x_in, y_lin


def _synth_batch(batch_size: int, h: int, w: int, device, gen):
    """Synthesize physically grounded linear HDR -> SDR scenes at 4x sub-cell resolution [4*h, 4*w]:
      - Normal/low-APL 3D scenes with smooth bloomed emissives (sun, fire, VFX sparks, stained-glass lamps)
        + optional dark foreground occluders, diffuse indoor tables/floors,
        + cel-shaded (P5R) & softly airbrushed/painted (P4G) character portraits + white sleeves/vests,
        + large (160..440 px) white/colored 2D UI plaques with centered dark text & blank wings + crisp HUD.
      - High-APL diffuse bright scenes (snowfields, white walls, overcast sky) -> suppressed gain (<= 1.05x).
      - Sky/horizon + localized sun + dark foreground silhouettes + HUD.
      - Dark / night / cave scenes with either zero highlights or tiny intense emissive sparks + HUD.
    """
    import torch

    h4, w4 = h * 4, w * 4
    yy = torch.arange(h4, device=device, dtype=torch.float32).view(1, h4, 1).expand(batch_size, h4, w4)
    xx = torch.arange(w4, device=device, dtype=torch.float32).view(1, 1, w4).expand(batch_size, h4, w4)
    yn = yy / float(h4)
    xn = xx / float(w4)

    # Assign scene category per batch item
    cat_r = torch.rand((batch_size,), device=device, generator=gen)
    is_snow = (cat_r >= 0.52) & (cat_r < 0.72)
    is_sky = (cat_r >= 0.72) & (cat_r < 0.86)
    is_dark = (cat_r >= 0.86)
    is_norm = (cat_r < 0.52)

    # Multi-frequency smooth textured linear HDR background
    f1x = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 7.0 + 2.0
    f1y = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 5.0 + 1.5
    f2x = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 18.0 + 6.0
    f2y = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 14.0 + 5.0
    p1 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (2.0 * math.pi)
    p2 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (2.0 * math.pi)
    tex = 0.5 + 0.30 * torch.sin(xn * f1x + yn * f1y + p1) + 0.20 * torch.cos(xn * f2x - yn * f2y + p2)
    tex = tex.clamp(0.0, 1.0)

    tint = torch.rand((batch_size, 3, 1, 1), device=device, generator=gen) * 0.55 + 0.45
    bg_lvl = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.24 + 0.05
    bg_lvl = torch.where(is_dark.view(batch_size, 1, 1), bg_lvl * 0.16, bg_lvl)
    hdr = (bg_lvl * (0.45 + 0.90 * tex)).unsqueeze(1) * tint

    # High-APL diffuse snowfield / white wall / overcast sky (75-100% of frame bright diffuse)
    snow_lvl = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.25 + 0.72
    snow_tint = torch.stack(
        (
            torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.08 + 0.92,
            torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.06 + 0.94,
            torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.05 + 0.95,
        ),
        dim=1,
    )
    cov_lo = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.22
    snow_region = yn >= cov_lo
    snow_sdr_rgb = (snow_lvl * (0.90 + 0.14 * tex)).clamp(0.65, 0.98).unsqueeze(1) * snow_tint
    snow_hdr_rgb = torch.where(
        snow_region.unsqueeze(1),
        snow_sdr_rgb,
        (0.06 + 0.10 * tex).unsqueeze(1) * tint,
    )

    # Bright sky horizon + dark foreground silhouette
    horizon = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.30 + 0.40
    sil_wave = 0.06 * torch.sin(xn * 11.0 + p1) + 0.04 * torch.cos(xn * 23.0 + p2)
    in_sky = yn < (horizon + sil_wave)
    sky_grad = (1.0 - (yn / (horizon + 0.15)).clamp(0.0, 1.0)) * 0.35 + 0.45
    sky_col = torch.stack((sky_grad * 0.78, sky_grad * 0.88, sky_grad * 1.05), dim=1)
    sil_col = (0.02 + 0.04 * tex).unsqueeze(1) * tint
    sky_hdr = torch.where(in_sky.unsqueeze(1), sky_col, sil_col)
    hdr = torch.where(is_sky.view(batch_size, 1, 1, 1), sky_hdr, hdr)

    # Emissive light sources (sun, fire, VFX sparks, stained-glass lamps) with smooth optical bloom
    emissive_hdr = torch.zeros((batch_size, 3, h4, w4), device=device, dtype=torch.float32)
    allow_em = is_norm | is_sky | (is_dark & (torch.rand((batch_size,), device=device, generator=gen) < 0.55))
    allow_em = allow_em | (is_snow & (torch.rand((batch_size,), device=device, generator=gen) < 0.15))

    for k_idx in range(4):
        active = allow_em & (torch.rand((batch_size,), device=device, generator=gen) < (0.95 if k_idx == 0 else 0.65))
        cx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * max(w4 - 32.0, 8.0) + 16.0
        cy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * max(h4 - 32.0, 8.0) + 16.0
        cy = torch.where(is_sky.view(batch_size, 1, 1) & (k_idx == 0), cy * 0.45 + 12.0, cy)
        rx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 20.0 + 4.5
        ry = rx * (torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.55 + 0.72)
        rx = torch.where(is_snow.view(batch_size, 1, 1), rx * 0.45 + 3.0, rx)
        ry = torch.where(is_snow.view(batch_size, 1, 1), ry * 0.45 + 3.0, ry)

        peak_i = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 8.5 + 2.8
        peak_i = torch.where(active.view(batch_size, 1, 1), peak_i, torch.zeros_like(peak_i))

        pal_r = torch.rand((batch_size, 1, 1), device=device, generator=gen)
        cr = torch.where(pal_r < 0.65, torch.ones_like(pal_r),
             torch.where(pal_r < 0.85, torch.full_like(pal_r, 0.35), torch.full_like(pal_r, 0.95)))
        cg = torch.where(pal_r < 0.30, torch.full_like(pal_r, 0.98),
             torch.where(pal_r < 0.65, torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.45 + 0.35,
             torch.where(pal_r < 0.85, torch.full_like(pal_r, 0.85), torch.full_like(pal_r, 0.35))))
        cb = torch.where(pal_r < 0.30, torch.full_like(pal_r, 0.94),
             torch.where(pal_r < 0.65, torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.25 + 0.08,
             torch.ones_like(pal_r)))
        ecol = torch.stack((cr, cg, cb), dim=1)

        d2 = ((xx - cx) / rx).pow(2) + ((yy - cy) / ry).pow(2)
        prof = 0.72 * torch.exp(-0.55 * d2) + 0.28 / (1.0 + 0.35 * d2).pow(1.6)
        contrib = peak_i * prof
        if k_idx == 1:
            is_sg = (torch.rand((batch_size, 1, 1), device=device, generator=gen) < 0.35)
            pane = 0.65 + 0.35 * (torch.sin((xx - cx) * 0.22) * torch.cos((yy - cy) * 0.22)).abs()
            hue_shift = torch.stack(
                (
                    0.85 + 0.25 * torch.sin(xx * 0.06 + p1),
                    0.80 + 0.25 * torch.cos(yy * 0.06 + p2),
                    0.65 + 0.35 * torch.sin((xx + yy) * 0.05),
                ),
                dim=1,
            ).clamp(0.3, 1.1)
            contrib = torch.where(is_sg, contrib * pane, contrib)
            ecol = torch.where(is_sg.unsqueeze(1), ecol * hue_shift, ecol)
        emissive_hdr = emissive_hdr + contrib.unsqueeze(1) * ecol

    hdr_total = hdr + emissive_hdr

    tm_pick = torch.rand((batch_size, 1, 1, 1), device=device, generator=gen)
    sdr_aces = _tonemap_aces(hdr_total)
    sdr_film = _tonemap_filmic(hdr_total)
    sdr_rein = _tonemap_reinhard(hdr_total * 1.35)
    sdr_lin = torch.where(tm_pick < 0.50, sdr_aces, torch.where(tm_pick < 0.80, sdr_film, sdr_rein))

    snow_with_em = (snow_hdr_rgb + _tonemap_aces(emissive_hdr) * 0.55).clamp(0.0, 1.0)
    sdr_lin = torch.where(is_snow.view(batch_size, 1, 1, 1), snow_with_em, sdr_lin)

    p3_hi = _linear_to_p3_expanded(sdr_lin)
    y_sdr_hi = _p3_luma(p3_hi)
    y_em_hi = _p3_luma(_linear_to_p3_expanded(emissive_hdr))

    hdr_ratio = ((y_sdr_hi + y_em_hi * 0.65) / (y_sdr_hi + 0.08)).clamp(1.0, 3.0)
    em_gate_hi = ((y_em_hi - 0.45) / 1.45).clamp(0.0, 1.0)
    bright_gate_hi = ((p3_hi.amax(dim=1) - 0.50) / 0.38).clamp(0.0, 1.0)
    g_gt_hi = ((hdr_ratio - 1.0) / 2.0) * em_gate_hi * bright_gate_hi
    g_gt_hi = torch.where(
        is_snow.view(batch_size, 1, 1) & (y_em_hi < 1.8),
        torch.zeros_like(g_gt_hi),
        g_gt_hi,
    )

    # Optional dark foreground occluder silhouette (does not suppress bright emissive side)
    has_occ = is_norm & (torch.rand((batch_size,), device=device, generator=gen) < 0.35)
    ox = torch.rand((batch_size, 1, 1), device=device, generator=gen) * max(w4 - 60.0, 8.0) + 10.0
    oy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * max(h4 - 60.0, 8.0) + 10.0
    in_occ = has_occ.view(batch_size, 1, 1) & (xx >= ox) & (xx < ox + 48.0) & (yy >= oy) & (yy < oy + 56.0)
    p3_hi = torch.where(in_occ.unsqueeze(1), torch.full_like(p3_hi, 0.035), p3_hi)
    g_gt_hi = torch.where(in_occ, torch.zeros_like(g_gt_hi), g_gt_hi)

    hud_mask_hi = torch.zeros((batch_size, h4, w4), device=device, dtype=torch.bool)

    # A) Diffuse bright indoor tables / counters / walls in low-key scenes (STRICTLY g_gt = 0.0!)
    has_tbl = (is_norm | is_dark) & (torch.rand((batch_size,), device=device, generator=gen) < 0.45)
    tx0 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (w4 * 0.40)
    ty0 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (h4 * 0.35) + h4 * 0.45
    tw0 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (w4 * 0.45) + w4 * 0.25
    th0 = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (h4 * 0.25) + h4 * 0.18
    in_tbl = has_tbl.view(batch_size, 1, 1) & (xx >= tx0) & (xx < tx0 + tw0) & (yy >= ty0) & (yy < ty0 + th0)
    tbl_col = torch.stack(
        (
            torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.14 + 0.82,
            torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.14 + 0.80,
            torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.20 + 0.68,
        ),
        dim=1,
    )
    p3_hi = torch.where(in_tbl.unsqueeze(1), tbl_col, p3_hi)
    g_gt_hi = torch.where(in_tbl, torch.zeros_like(g_gt_hi), g_gt_hi)
    hud_mask_hi = hud_mask_hi | in_tbl

    # B) Cel-shaded (P5R Sojiro/Morgana) & softly airbrushed/painted (P4G Nanako) character portraits (STRICTLY g_gt = 0.0!)
    has_char = (is_norm | is_dark) & (torch.rand((batch_size,), device=device, generator=gen) < 0.72)
    pcx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (w4 * 0.55) + w4 * 0.20
    pcy = torch.rand((batch_size, 1, 1), device=device, generator=gen) * (h4 * 0.35) + h4 * 0.42
    prx = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 55.0 + 42.0
    pry = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 65.0 + 48.0
    pd2 = ((xx - pcx) / prx).pow(2) + ((yy - pcy) / pry).pow(2)
    in_char_out = has_char.view(batch_size, 1, 1) & (pd2 <= 1.08)
    in_char_fill = has_char.view(batch_size, 1, 1) & (pd2 <= 0.96)
    is_soft_paint = torch.rand((batch_size, 1, 1), device=device, generator=gen) < 0.50
    c_pick = torch.rand((batch_size, 1, 1), device=device, generator=gen)
    ch_r = torch.where(c_pick < 0.60, torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.10 + 0.88,
           torch.where(c_pick < 0.85, torch.full_like(c_pick, 0.96), torch.full_like(c_pick, 0.95)))
    ch_g = torch.where(c_pick < 0.60, torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.14 + 0.76,
           torch.where(c_pick < 0.85, torch.full_like(c_pick, 0.96), torch.full_like(c_pick, 0.85)))
    ch_b = torch.where(c_pick < 0.60, torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.22 + 0.56,
           torch.where(c_pick < 0.85, torch.full_like(c_pick, 0.98), torch.full_like(c_pick, 0.14)))
    soft_shade = torch.where(is_soft_paint, 1.03 - 0.28 * pd2.clamp(0.0, 1.0), torch.ones_like(pd2))
    char_col = (torch.stack((ch_r, ch_g, ch_b), dim=1) * soft_shade.unsqueeze(1)).clamp(0.0, 1.0)
    hair_cap = in_char_fill & (yy < (pcy - pry * 0.28 + 6.0 * torch.sin(xx * 0.25)))
    eye_l = (((xx - (pcx - prx * 0.34)) / (prx * 0.16)).pow(2) + ((yy - (pcy - pry * 0.04)) / (pry * 0.13)).pow(2)) < 1.0
    eye_r = (((xx - (pcx + prx * 0.34)) / (prx * 0.16)).pow(2) + ((yy - (pcy - pry * 0.04)) / (pry * 0.13)).pow(2)) < 1.0
    mouth = ((yy - (pcy + pry * 0.34)).abs() < 2.0) & ((xx - pcx).abs() < prx * 0.22)
    dark_feat = hair_cap | eye_l | eye_r | mouth
    p3_hi = torch.where(in_char_out.unsqueeze(1), torch.full_like(p3_hi, 0.03), p3_hi)
    p3_hi = torch.where((in_char_fill & (~dark_feat)).unsqueeze(1), char_col, p3_hi)
    p3_hi = torch.where((in_char_fill & dark_feat).unsqueeze(1), torch.full_like(p3_hi, 0.05), p3_hi)
    g_gt_hi = torch.where(in_char_out, torch.zeros_like(g_gt_hi), g_gt_hi)
    hud_mask_hi = hud_mask_hi | in_char_fill

    # C) Small & large post-tonemap 2D HUD boxes, text strips, weather rings, and large white nameplates with blank wings
    for b_idx in range(4):
        has_hud = torch.rand((batch_size,), device=device, generator=gen) < 0.85
        align4 = torch.rand((batch_size, 1, 1), device=device, generator=gen) < 0.50
        if b_idx == 0:
            bw = torch.randint(80, max(84, min(220, w4 - 16)), (batch_size, 1, 1), device=device, generator=gen).float()
            bh = torch.randint(24, max(28, min(64, h4 - 16)), (batch_size, 1, 1), device=device, generator=gen).float()
        elif b_idx == 1:
            bw = torch.randint(16, 72, (batch_size, 1, 1), device=device, generator=gen).float()
            bh = torch.randint(12, 36, (batch_size, 1, 1), device=device, generator=gen).float()
            bw = torch.where(align4, torch.clamp(torch.floor(bw * 0.25) * 4.0, min=4.0), bw)
            bh = torch.where(align4, torch.clamp(torch.floor(bh * 0.25) * 4.0, min=4.0), bh)
        else:
            bw = torch.randint(36, max(40, min(160, w4 - 16)), (batch_size, 1, 1), device=device, generator=gen).float()
            bh = torch.randint(3, 10, (batch_size, 1, 1), device=device, generator=gen).float()
        bx = torch.floor(torch.rand((batch_size, 1, 1), device=device, generator=gen) * max(w4 - 80.0, 8.0) + 4.0)
        by = torch.floor(torch.rand((batch_size, 1, 1), device=device, generator=gen) * max(h4 - 40.0, 8.0) + 4.0)
        if b_idx == 1:
            bx = torch.where(align4, torch.floor(bx * 0.25) * 4.0, bx)
            by = torch.where(align4, torch.floor(by * 0.25) * 4.0, by)

        in_box = (xx >= bx) & (xx < bx + bw) & (yy >= by) & (yy < by + bh) & has_hud.view(batch_size, 1, 1)
        has_outline = torch.rand((batch_size, 1, 1), device=device, generator=gen) < (0.85 if b_idx == 0 else 0.50)
        in_ring = (
            (xx >= bx - 3.0) & (xx < bx + bw + 3.0) & (yy >= by - 3.0) & (yy < by + bh + 3.0)
            & (~in_box) & has_hud.view(batch_size, 1, 1) & has_outline
        )
        if b_idx >= 2:
            glyph = (((xx - bx).long() % 6) < 4)
            in_box = in_box & glyph

        ui_pick = torch.rand((batch_size, 1, 1), device=device, generator=gen)
        hud_v = torch.rand((batch_size, 1, 1), device=device, generator=gen) * 0.08 + 0.92
        ui_r = torch.where(ui_pick < 0.75, hud_v, torch.where(ui_pick < 0.90, torch.full_like(hud_v, 0.98), torch.full_like(hud_v, 0.35)))
        ui_g = torch.where(ui_pick < 0.75, hud_v, torch.where(ui_pick < 0.90, torch.full_like(hud_v, 0.90), torch.full_like(hud_v, 0.42)))
        ui_b = torch.where(ui_pick < 0.75, hud_v, torch.where(ui_pick < 0.90, torch.full_like(hud_v, 0.08), torch.full_like(hud_v, 0.98)))
        hud_rgb = torch.stack((ui_r, ui_g, ui_b), dim=1).expand(batch_size, 3, h4, w4)
        dark_ring = torch.full((batch_size, 3, h4, w4), 0.025, device=device)

        p3_hi = torch.where(in_ring.unsqueeze(1), dark_ring, p3_hi)
        p3_hi = torch.where(in_box.unsqueeze(1), hud_rgb, p3_hi)
        if b_idx == 0:
            in_txt = in_box & (xx >= bx + bw * 0.28) & (xx < bx + bw * 0.68) & (yy >= by + bh * 0.30) & (yy < by + bh * 0.70)
            letters = in_txt & (((xx - bx).long() % 9) < 5)
            p3_hi = torch.where(letters.unsqueeze(1), torch.full_like(p3_hi, 0.03), p3_hi)

        g_gt_hi = torch.where(in_box | in_ring, torch.zeros_like(g_gt_hi), g_gt_hi)
        hud_mask_hi = hud_mask_hi | in_box

    x_in, _y_lin = _build_features_from_hi(p3_hi)
    g_gt = g_gt_hi.reshape(batch_size, h, 4, w, 4).mean(dim=(2, 4))
    hud_mask = hud_mask_hi.reshape(batch_size, h, 4, w, 4).any(dim=(2, 4))
    g_gt = torch.where(hud_mask, torch.zeros_like(g_gt), g_gt)
    em_mask = (g_gt > 0.18) & (~hud_mask)
    snow_mask = is_snow.view(batch_size, 1, 1).expand(batch_size, h, w) & (~em_mask)

    return x_in, g_gt.unsqueeze(1), em_mask, hud_mask, snow_mask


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

    AutoHdrGainNet = make_model_class()
    model = AutoHdrGainNet().to(device)
    pal = None
    if dkm_bits in (4, 6):
        ex_dkm = torch.zeros((1, 6, 68, 120), dtype=torch.float32, device=device)
        pal, model = _build_dkm_palettizer(model, ex_dkm, dkm_bits, enable_step=steps // 2)

    opt = torch.optim.AdamW(model.parameters(), lr=4.5e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=1.5e-4)

    def _run_steps() -> None:
        for _step in range(1, steps + 1):
            x_in, g_gt, em_mask, hud_mask, snow_mask = _synth_batch(batch_size, 68, 120, device, gen)
            out = model(x_in)
            g_mag = torch.sigmoid(torch.clamp(out[:, 0:1], -8.0, 8.0))
            em_prob = torch.sigmoid(torch.clamp(out[:, 1:2], -8.0, 8.0))
            g_pred = g_mag * em_prob

            # Weighted regression + emissive vs 2D/portrait/snow BCE + within-plateau spatial TV smoothness
            w_map = (
                torch.ones_like(g_pred)
                + 4.5 * em_mask.unsqueeze(1).float()
                + 7.5 * hud_mask.unsqueeze(1).float()
                + 3.5 * snow_mask.unsqueeze(1).float()
            )
            loss_l1 = (w_map * F.smooth_l1_loss(g_pred, g_gt, beta=0.04, reduction="none")).mean()
            loss_mse = (w_map * (g_pred - g_gt).pow(2)).mean()
            em_target = em_mask.unsqueeze(1).float()
            loss_bce = (w_map * F.binary_cross_entropy_with_logits(
                torch.clamp(out[:, 1:2], -8.0, 8.0), em_target, reduction="none"
            )).mean()
            y_max = x_in[:, 1]
            chroma = x_in[:, 2]
            wy_x = torch.exp(-(y_max[:, :, 1:] - y_max[:, :, :-1]).abs() * 18.0 - (chroma[:, :, 1:] - chroma[:, :, :-1]).abs() * 10.0)
            wy_y = torch.exp(-(y_max[:, 1:, :] - y_max[:, :-1, :]).abs() * 18.0 - (chroma[:, 1:, :] - chroma[:, :-1, :]).abs() * 10.0)
            loss_tv = (
                (wy_x * (g_pred[:, 0, :, 1:] - g_pred[:, 0, :, :-1]).pow(2)).mean()
                + (wy_y * (g_pred[:, 0, 1:, :] - g_pred[:, 0, :-1, :]).pow(2)).mean()
            )
            loss = loss_l1 + 1.5 * loss_mse + 0.35 * loss_bce + 2.5 * loss_tv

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

    # Deterministic validation pass in FP16 I/O matching Metal 4 runtime (full 240x135 resolution)
    val_gen = torch.Generator(device=device)
    val_gen.manual_seed(seed + 99991)
    model_fp16 = AutoHdrGainNet().to(device)
    model_fp16.load_state_dict(model.state_dict())
    model_fp16.eval().half()

    tot_sq = 0.0
    tot_cnt = 0
    em_sum, em_gt_sum, em_cnt = 0.0, 0.0, 0
    hud_sum, hud_max, hud_cnt = 0.0, 0.0, 0
    snow_sum, snow_cnt = 0.0, 0

    with torch.no_grad():
        for _ in range(10):
            x_in, g_gt, em_mask, hud_mask, snow_mask = _synth_batch(8, 135, 240, device, val_gen)
            out = model_fp16(x_in.half()).float()
            g_pred = torch.sigmoid(torch.clamp(out[:, 0:1], -8.0, 8.0)) * torch.sigmoid(torch.clamp(out[:, 1:2], -8.0, 8.0))
            err = (g_pred - g_gt).pow(2)
            tot_sq += float(err.sum().item())
            tot_cnt += int(err.numel())
            gp = g_pred[:, 0]
            gg = g_gt[:, 0]
            if em_mask.any():
                em_sum += float(gp[em_mask].sum().item())
                em_gt_sum += float(gg[em_mask].sum().item())
                em_cnt += int(em_mask.sum().item())
            if hud_mask.any():
                hud_sum += float(gp[hud_mask].sum().item())
                hud_max = max(hud_max, float(gp[hud_mask].max().item()))
                hud_cnt += int(hud_mask.sum().item())
            if snow_mask.any():
                snow_sum += float(gp[snow_mask].sum().item())
                snow_cnt += int(snow_mask.sum().item())

    val_mse = tot_sq / max(1, tot_cnt)
    val_rmse = math.sqrt(val_mse)
    em_mean_g = em_sum / max(1, em_cnt)
    em_gt_mean = em_gt_sum / max(1, em_cnt)
    hud_mean_g = hud_sum / max(1, hud_cnt)
    snow_mean_g = snow_sum / max(1, snow_cnt)

    # Convert to effective EDR gain at 3.0x headroom (1.0 + 2.0 * g_norm)
    em_edr_3x = 1.0 + 2.0 * em_mean_g
    hud_edr_3x = 1.0 + 2.0 * hud_mean_g
    snow_edr_3x = 1.0 + 2.0 * snow_mean_g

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
        "val_mse": round(val_mse, 6),
        "val_rmse": round(val_rmse, 5),
        "emissive_mean_g": round(em_mean_g, 4),
        "emissive_gt_mean_g": round(em_gt_mean, 4),
        "emissive_edr_at_3x": round(em_edr_3x, 3),
        "hud_mean_g": round(hud_mean_g, 4),
        "hud_max_g": round(hud_max, 4),
        "hud_edr_at_3x": round(hud_edr_3x, 3),
        "snow_mean_g": round(snow_mean_g, 4),
        "snow_edr_at_3x": round(snow_edr_3x, 3),
    }
    if metrics_json is not None:
        metrics_json.parent.mkdir(parents=True, exist_ok=True)
        metrics_json.write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(info, indent=2))
    if em_edr_3x < 1.75 or hud_edr_3x > 1.12 or snow_edr_3x > 1.12:
        raise SystemExit(
            f"Validation gate failed: em_edr_3x={em_edr_3x:.3f}, hud_edr_3x={hud_edr_3x:.3f}, snow_edr_3x={snow_edr_3x:.3f}"
        )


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
    """Apply a coreai-opt weight compression mode to AutoHdrGainNet."""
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
        qcfg.set_module_name("c3", None)
        compressor = cq.Quantizer(model, qcfg)
        prepared = compressor.prepare((example_input,))
        return (compressor.finalize() if finalize else prepared), compressor

    if quantize in ("w6_pal", "w4_pal"):
        import coreai_opt.palettization as cp
        from coreai_opt.palettization.spec.granularity import PerGroupedChannelGranularity

        n_bits = 6 if quantize == "w6_pal" else 4
        pcfg = cp.KMeansPalettizerConfig.presets.w6() if n_bits == 6 else cp.KMeansPalettizerConfig.presets.w4()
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
        pcfg.set_module_name("c3", None)
        compressor = cp.KMeansPalettizer(model, pcfg)
        prepared = compressor.prepare((example_input,))
        return (compressor.finalize() if finalize else prepared), compressor

    raise ValueError(f"Unsupported quantize mode: {quantize}")


def explore_compression(weights_pt: Path, seed: int) -> None:
    """Evaluate {w8, w6_pal, w4_pal, w4_clip} against FP16 baseline on deterministic _synth_batch data."""
    import torch

    AutoHdrGainNet = make_model_class()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)

    def load_fresh():
        m = AutoHdrGainNet().eval()
        m.load_state_dict({k: v.float() for k, v in sd.items()})
        return m.eval().half()

    val_gen = torch.Generator(device="cpu")
    val_gen.manual_seed(seed + 99991)
    x_in, g_gt, _, _, _ = _synth_batch(8, 68, 120, torch.device("cpu"), val_gen)
    x_fp16 = x_in.half()
    ex = x_fp16[:1]

    def eval_rmse(out_t):
        out_f = out_t.float()
        g_pred = torch.sigmoid(torch.clamp(out_f[:, 0:1], -8.0, 8.0)) * torch.sigmoid(torch.clamp(out_f[:, 1:2], -8.0, 8.0))
        return float(torch.sqrt((g_pred - g_gt).pow(2).mean()).item())

    base_model = load_fresh()
    total_params = sum(p.numel() for p in base_model.parameters())
    weight_params = sum(
        m.weight.numel() for m in base_model.modules() if isinstance(getattr(m, "weight", None), torch.Tensor)
    )
    extra_fp16 = total_params - weight_params
    with torch.no_grad():
        base_out = base_model(x_fp16).detach().clone()
    base_rmse = eval_rmse(base_out)
    del base_model
    gc.collect()

    print(f"FP16 baseline: params={total_params} ({total_params * 2} B), val RMSE={base_rmse:.5f}")
    print(f"{'Config':<10} | {'PSNR (dB)':>10} | {'Avg Bitwidth':>12} | {'Compression Ratio':>17} | {'RMSE Delta':>10}")
    print("-" * 71)
    print(f"{'fp16':<10} | {'inf':>10} | {'16.00':>12} | {'1.00x':>17} | {'+0.00000':>10}")

    bpw_fn = None
    try:
        from coreai_opt.inspection import bits_per_weight as bpw_fn
    except ImportError:
        bpw_fn = None

    for mode in ("w8", "w8_mse", "w6_pal", "w4_pal", "w4_clip", "w4_mse"):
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
            rmse_delta = eval_rmse(out) - base_rmse
            print(
                f"{mode:<10} | {psnr_val:>10.2f} | {avg_bw:>12.2f} | {ratio:>16.2f}x | {rmse_delta:>+10.5f}"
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
    meta.model_description = f"AutoHdrGainNet Neural Auto-HDR gain CNN (6->16->16(d=2)->2, {quant_mode})"
    meta.creation_date = int(time.time())
    return meta


def export_aimodel(weights_pt: Path, out_aimodel: Path, quantize: str, debug_info: bool = False) -> None:
    import shutil
    import torch
    import coreai_torch

    if out_aimodel.suffix != ".aimodel":
        raise SystemExit(f"--export-aimodel path must end in .aimodel, got: {out_aimodel}")

    AutoHdrGainNet = make_model_class()
    model = AutoHdrGainNet().eval()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    model.load_state_dict({k: v.float() for k, v in sd.items()})
    model = model.eval().half()

    ex = torch.zeros((1, 6, 135, 240), dtype=torch.float16)
    final_model, _ = _apply_compression(model, ex, quantize, finalize=True)
    quant_mode = "fp16" if quantize == "none" else quantize

    h_dim = torch.export.Dim("H", min=16, max=540)
    w_dim = torch.export.Dim("W", min=16, max=960)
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
        with tempfile.TemporaryDirectory(prefix="autohdr_doctor_") as td:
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


def _pack_mpp_weights_fp16(weights_pt: Path) -> list[int]:
    """Pack trained AutoHdrGainNet weights into exact 3234-half FP16 HWIO layout for MPPTensorOpsConvolution2d.

    Layout (uint16_t raw IEEE-754 binary16):
      [0..863]:     c1.weight [16, 6, 3, 3] transposed to [KH=3, KW=3, I=6, O=16]
                    element (co, ci, kw, kh) at co + 16 * (ci + 6 * (kw + 3 * kh))
      [864..879]:   c1.bias   [16]
      [880..3183]:  c2.weight [16, 16, 3, 3] transposed to [KH=3, KW=3, I=16, O=16]
                    element (co, ci, kw, kh) at co + 16 * (ci + 16 * (kw + 3 * kh))
      [3184..3199]: c2.bias   [16]
      [3200..3231]: c3.weight [2, 16, 1, 1] laid out as co * 16 + ci
      [3232..3233]: c3.bias   [2]
    """
    import torch

    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    c1w = sd["c1.weight"].detach().cpu().to(torch.float16).permute(2, 3, 1, 0).contiguous()
    c1b = sd["c1.bias"].detach().cpu().to(torch.float16).contiguous()
    c2w = sd["c2.weight"].detach().cpu().to(torch.float16).permute(2, 3, 1, 0).contiguous()
    c2b = sd["c2.bias"].detach().cpu().to(torch.float16).contiguous()
    c3w = sd["c3.weight"].detach().cpu().to(torch.float16).reshape(2, 16).contiguous()
    c3b = sd["c3.bias"].detach().cpu().to(torch.float16).contiguous()

    assert tuple(c1w.shape) == (3, 3, 6, 16), f"Unexpected c1.weight shape {tuple(c1w.shape)}"
    assert tuple(c1b.shape) == (16,), f"Unexpected c1.bias shape {tuple(c1b.shape)}"
    assert tuple(c2w.shape) == (3, 3, 16, 16), f"Unexpected c2.weight shape {tuple(c2w.shape)}"
    assert tuple(c2b.shape) == (16,), f"Unexpected c2.bias shape {tuple(c2b.shape)}"
    assert tuple(c3w.shape) == (2, 16), f"Unexpected c3.weight shape {tuple(c3w.shape)}"
    assert tuple(c3b.shape) == (2,), f"Unexpected c3.bias shape {tuple(c3b.shape)}"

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
    assert flat.numel() == 3234, f"Expected 3234 halfs, got {flat.numel()}"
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
    comp_tag = compression_tag or "w6_pal"
    lines = [
        "// Generated by dm/gfx/tools/build_autohdr_coreai.py from Core AI .mtlpackage: do not edit",
        f"// Model: AutoHdrGainNet (6->16 3x3 + SiLU -> 16->16 3x3 d=2 + SiLU -> 16->2 1x1, {quant_note})",
        f"// Bundle: {len(entries)} files, {total_bytes} bytes, sha256[:16]={pkg_hash}, compression={comp_tag}",
        "#pragma once",
        "#include <stdint.h>",
        f'#define AUTOHDR_COREAI_PKG_HASH "{pkg_hash}"',
        f"#define AUTOHDR_COREAI_PKG_TOTAL_BYTES {total_bytes}u",
        f'#define AUTOHDR_COREAI_COMPRESSION "{comp_tag}"',
        "",
    ]

    for idx, rel, data in entries:
        lines.append(f"// {rel} ({len(data)} bytes)")
        lines.append(f"static const unsigned char k_autohdr_coreai_file_{idx}[] = {{")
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
    lines.append("} autohdr_coreai_pkg_file;")
    lines.append("")
    lines.append("static const autohdr_coreai_pkg_file k_autohdr_coreai_files[] = {")
    for idx, rel, data in entries:
        lines.append(f'    {{"{rel}", k_autohdr_coreai_file_{idx}, {len(data)}u}},')
    lines.append("};")
    lines.append(f"#define AUTOHDR_COREAI_PKG_FILE_COUNT {len(entries)}u")
    lines.append("")

    w_u16: list[int] = []
    if weights_pt is not None:
        w_u16 = _pack_mpp_weights_fp16(weights_pt)
        lines.append("// Exact trained FP16 HWIO weights + biases for inline MPPTensorOpsConvolution2d (autohdr_mpp_gain)")
        lines.append("// Layout: [0..863] c1.weight [3,3,6,16], [864..879] c1.bias [16],")
        lines.append("//         [880..3183] c2.weight [3,3,16,16], [3184..3199] c2.bias [16],")
        lines.append("//         [3200..3231] c3.weight [2,16], [3232..3233] c3.bias [2]")
        lines.append(f"#define AUTOHDR_MPP_WEIGHT_HALFS {len(w_u16)}u")
        lines.append("static const uint16_t k_autohdr_mpp_weights_fp16[AUTOHDR_MPP_WEIGHT_HALFS] = {")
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


def _load_mpp_weights_from_header(header_path: Path):
    """Extract the exact Wave 49 FP16 AutoHdrGainNet weights from k_autohdr_mpp_weights_fp16 in nvn_autohdr_coreai_pkg.h."""
    import numpy as np
    import torch

    text = header_path.read_text(encoding="utf-8")
    m = re.search(r"k_autohdr_mpp_weights_fp16\[[^\]]*\]\s*=\s*\{([^}]+)\}", text, re.S)
    if not m:
        raise SystemExit(f"k_autohdr_mpp_weights_fp16 not found in {header_path}")
    vals = [int(x, 16) for x in re.findall(r"0x[0-9a-fA-F]+", m.group(1))]
    assert len(vals) == 3234, f"Expected 3234 halfs, got {len(vals)}"
    arr = np.array(vals, dtype=np.uint16).view(np.float16).astype(np.float32)
    c1w = torch.from_numpy(arr[0:864].reshape(3, 3, 6, 16)).permute(3, 2, 0, 1).contiguous()
    c1b = torch.from_numpy(arr[864:880].copy())
    c2w = torch.from_numpy(arr[880:3184].reshape(3, 3, 16, 16)).permute(3, 2, 0, 1).contiguous()
    c2b = torch.from_numpy(arr[3184:3200].copy())
    c3w = torch.from_numpy(arr[3200:3232].reshape(2, 16, 1, 1).copy())
    c3b = torch.from_numpy(arr[3232:3234].copy())
    return {"c1.weight": c1w, "c1.bias": c1b, "c2.weight": c2w, "c2.bias": c2b, "c3.weight": c3w, "c3.bias": c3b}


def export_ane_mlmodelc_from_header(in_h: Path, out_mlmodelc: Path) -> None:
    import shutil
    import subprocess
    import tempfile
    import numpy as np
    import torch
    import coremltools as ct
    import coremltools.optimize.coreml as cto

    sd = _load_mpp_weights_from_header(in_h)
    Net = make_model_class()
    m = Net().eval()
    m.load_state_dict(sd)
    x_ex = torch.rand(1, 6, 135, 240, dtype=torch.float32)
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
    with tempfile.TemporaryDirectory(prefix="autohdr_ane_") as td:
        pkg = Path(td) / "AutoHdrAne.mlpackage"
        ml_pal.save(str(pkg))
        comp_out = Path(td) / "compiled"
        comp_out.mkdir()
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(pkg), str(comp_out)], check=True)
        src_c = comp_out / "AutoHdrAne.mlmodelc"
        if out_mlmodelc.exists():
            shutil.rmtree(out_mlmodelc)
        out_mlmodelc.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(src_c, out_mlmodelc)
    print(f"Exported Wave 49 AutoHdrGainNet w6_pal ANE -> {out_mlmodelc}")


def append_ane_header(mlmodelc_dir: Path, out_h: Path) -> None:
    files = sorted(p for p in mlmodelc_dir.rglob("*") if p.is_file())
    if not files:
        raise SystemExit(f"No files found inside {mlmodelc_dir}")
    text = out_h.read_text(encoding="utf-8")
    marker = "// --- Wave 50 AutoHdrGainNet CoreML ANE bundle ---"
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
        f'#define AUTOHDR_ANE_PKG_HASH "{pkg_hash}"',
        f"#define AUTOHDR_ANE_PKG_TOTAL_BYTES {total_bytes}u",
        '#define AUTOHDR_ANE_COMPRESSION "w6_pal"',
        "",
    ]
    for idx, rel, data in entries:
        lines.append(f"// {rel} ({len(data)} bytes)")
        lines.append(f"static const unsigned char k_autohdr_ane_file_{idx}[] = {{")
        for off in range(0, len(data), 16):
            row = ", ".join(f"0x{b:02x}" for b in data[off : off + 16])
            lines.append(f"    {row},")
        lines.append("};")
        lines.append("")
    lines.append("static const nvn_ane_file_t k_autohdr_ane_files[] = {")
    for idx, rel, data in entries:
        lines.append(f'    {{"{rel}", k_autohdr_ane_file_{idx}, {len(data)}u}},')
    lines.append("};")
    lines.append(f"#define AUTOHDR_ANE_PKG_FILE_COUNT {len(entries)}u")
    lines.append("")

    out_h.write_bytes((text + "\n".join(lines)).encode("utf-8"))
    print(f"Appended AutoHdrGainNet ANE bundle to {out_h}: {len(entries)} files, {total_bytes} B, hash={pkg_hash}")


def main() -> None:
    ap = argparse.ArgumentParser(description="Core AI + MPP + ANE Neural Auto-HDR gain network builder")
    ap.add_argument("--train-pt", type=Path, help="Train AutoHdrGainNet and save FP16 state_dict (.pt)")
    ap.add_argument("--steps", type=int, default=2500, help="Training optimizer steps (default: 2500)")
    ap.add_argument("--batch-size", type=int, default=24, help="Training batch size (default: 24)")
    ap.add_argument("--seed", type=int, default=4802, help="Deterministic RNG seed (default: 4802)")
    ap.add_argument("--dkm-bits", type=int, choices=[0, 4, 6], default=0, help="Differentiable K-Means training-time palettization bits (default: 0=off)")
    ap.add_argument("--metrics-json", type=Path, help="Optional JSON path for training metrics")

    ap.add_argument("--explore", action="store_true", help="Explore coreai-opt compression frontier vs FP16 baseline")
    ap.add_argument("--export-aimodel", type=Path, help="Export trained weights to Core AI .aimodel")
    ap.add_argument("--doctor", type=Path, help="Inspect .aimodel via coreai-build for producer, FP32 leaks, and rounding traps")
    ap.add_argument("--debug-info", action="store_true", help="Include Core AI Debugger source attribution in exported .aimodel")
    ap.add_argument("--extract-header-weights", nargs=2, metavar=("IN_H", "OUT_PT"), help="Extract k_autohdr_mpp_weights_fp16 from header into a .pt checkpoint")
    ap.add_argument("--export-ane-from-header", nargs=2, metavar=("IN_H", "OUT_MLMODELC"), help="Export Wave 49 AutoHdrGainNet weights from header to w6_pal CoreML .mlmodelc")
    ap.add_argument("--append-ane-header", nargs=2, metavar=("MLMODELC_DIR", "OUT_H"), help="Append AutoHdrGainNet .mlmodelc bundle to header")
    ap.add_argument("--weights", type=Path, help="Trained weights .pt path for --explore / --export-aimodel / --emit-header")
    ap.add_argument(
        "--quantize",
        choices=["none", "w8", "w8_mse", "w6_pal", "w4_pal", "w4_clip", "w4_mse"],
        default="w6_pal",
        help="coreai-opt compression preset (default: w6_pal)",
    )

    ap.add_argument("--emit-header", nargs=2, metavar=("PKG_DIR", "OUT_H"), help="Embed .mtlpackage (+ optional FP16 weights) into C header")
    ap.add_argument("--quant-note", default="FP16 I/O, w6_pal Core AI", help="Header comment note for compression mode")
    ap.add_argument("--compression-tag", default=None, help="Short compression identifier emitted as AUTOHDR_COREAI_COMPRESSION")

    args = ap.parse_args()
    ran = False
    if args.extract_header_weights:
        import torch

        sd_h = _load_mpp_weights_from_header(Path(args.extract_header_weights[0]))
        out_pt = Path(args.extract_header_weights[1])
        out_pt.parent.mkdir(parents=True, exist_ok=True)
        torch.save({k: v.half() for k, v in sd_h.items()}, out_pt)
        print(f"Extracted AutoHdrGainNet header weights -> {out_pt}")
        ran = True
    if args.train_pt:
        train_model(args.train_pt, args.steps, args.batch_size, args.seed, args.metrics_json, dkm_bits=args.dkm_bits)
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
    if args.export_ane_from_header:
        export_ane_mlmodelc_from_header(Path(args.export_ane_from_header[0]), Path(args.export_ane_from_header[1]))
        ran = True
    if args.emit_header:
        pkg_dir, out_h = Path(args.emit_header[0]), Path(args.emit_header[1])
        emit_header(pkg_dir, out_h, args.quant_note, args.weights, args.compression_tag)
        ran = True
    if args.append_ane_header:
        append_ane_header(Path(args.append_ane_header[0]), Path(args.append_ane_header[1]))
        ran = True
    if not ran:
        ap.print_help()


if __name__ == "__main__":
    main()
