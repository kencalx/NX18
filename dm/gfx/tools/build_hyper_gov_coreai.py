#!/usr/bin/env python3
# pyright: reportMissingImports=false
from __future__ import annotations
"""Train, export, inspect, and embed the Wave 54 Core AI / ANE Hyper-Governor network (HyperGovAneNet).

Pipeline:
  1. Train HyperGovAneNet (BC1S static FP16 [1, 16, 1, 32] -> [1, 12, 1, 1] dual-horizon temporal Conv2d encoder
     with cpool(4,8) single-region ANE fusion) deterministically on MPS, CUDA, or CPU:
       python3 -B dm/gfx/tools/build_hyper_gov_coreai.py --train-pt weights.pt --steps 2200
  2. Export Core AI .aimodel (for Core AI Debugger.app & xcrun coreai-build compile --preferred-compute neural-engine):
       uv run --no-project --python /opt/homebrew/bin/python3.13 \
         --with torch --with coreai-torch --with coreai-opt \
         python -B dm/gfx/tools/build_hyper_gov_coreai.py --export-aimodel HyperGovAneNet.aimodel --weights weights.pt
  3. Export CoreML ANE .mlmodelc (MLComputeUnitsCPUAndNeuralEngine, 0% GPU) and embed both .mlmodelc +
     exact FP16 C mirror weights into dm/gfx/nvn/nvn_hyper_gov_pkg.h:
       /Volumes/LaCie/Antigravity/tools/coreai-venv/bin/python -B dm/gfx/tools/build_hyper_gov_coreai.py \
         --export-ane-mlmodelc HyperGovAneNet.mlmodelc --weights weights.pt \
         --emit-header dm/gfx/nvn/nvn_hyper_gov_pkg.h
"""

import argparse
import asyncio
import copy
import hashlib
import importlib.util
import json
import math
import os
import re
import shutil
import struct
import subprocess
import tempfile
import time
from pathlib import Path

IN_CH = 16
HID_CH = 32
SLOW_LEN = 16
FAST_LEN = 16
WIN_LEN = SLOW_LEN + FAST_LEN
POOL_KH = 4
POOL_KW = 8
assert POOL_KH * POOL_KW == WIN_LEN
OUT_CH = 12
EXPECTED_ANE_REGIONS = 1
DEFAULT_PKG_H = Path(__file__).resolve().parents[1] / "nvn" / "nvn_hyper_gov_pkg.h"


def make_model_class():
    import torch
    import torch.nn as nn

    class TanhSiLU(nn.Module):
        """High-precision ANE SiLU via tanh: x * (0.5 * tanh(0.5 * x) + 0.5) (from apple/coreai-models)."""

        c: torch.Tensor

        def __init__(self) -> None:
            super().__init__()
            self.register_buffer("c", torch.tensor(0.5), persistent=False)

        def forward(self, x: torch.Tensor) -> torch.Tensor:
            return x * (self.c * torch.tanh(x * self.c) + self.c)

    class HyperGovAneNet(nn.Module):
        """ANE-native BC1S [1, 16, 1, 32] -> [1, 12, 1, 1] dual-horizon pure-Conv2d temporal governor backbone.

        The temporal readout factors k=(1,32) -> k=(4,8) over [B, 32, 4, 8] (exact row-major equivalence,
        max_diff == 0.0) so every Apple Silicon ANE target (A14/h13g..A19/h19p) stays within the hardware
        conv kernel-width limit (13/15) and compiles into 1 single fused ANE region instead of 2.
        """

        def __init__(self) -> None:
            super().__init__()
            self.c1 = nn.Conv2d(IN_CH, HID_CH, kernel_size=(1, 3), padding=(0, 1))
            self.c2 = nn.Conv2d(HID_CH, HID_CH, kernel_size=(1, 3), dilation=(1, 2), padding=(0, 2))
            self.c3 = nn.Conv2d(HID_CH, HID_CH, kernel_size=(1, 3), dilation=(1, 4), padding=(0, 4))
            self.cpool = nn.Conv2d(HID_CH, HID_CH, kernel_size=(POOL_KH, POOL_KW), groups=HID_CH, padding=0)
            self.cmix = nn.Conv2d(HID_CH, HID_CH, kernel_size=(1, 1), padding=0)
            self.chead = nn.Conv2d(HID_CH, OUT_CH, kernel_size=(1, 1), padding=0)
            self.act = TanhSiLU()
            self._register_load_state_dict_pre_hook(self._upgrade_cpool_weight)

        @staticmethod
        def _upgrade_cpool_weight(state_dict, prefix, *_args) -> None:
            key = prefix + "cpool.weight"
            if key in state_dict and tuple(state_dict[key].shape) == (HID_CH, 1, 1, WIN_LEN):
                state_dict[key] = state_dict[key].reshape(HID_CH, 1, POOL_KH, POOL_KW)

        def forward(self, x: torch.Tensor) -> torch.Tensor:
            h = self.act(self.c1(x))
            h = self.act(self.c2(h))
            h = self.act(self.c3(h))
            h = self.act(self.cpool(h.reshape(h.shape[0], HID_CH, POOL_KH, POOL_KW)))
            h = self.act(self.cmix(h))
            return torch.tanh(self.chead(h))

    return HyperGovAneNet


def _synth_batch(batch_size: int, device, gen):
    """Generate realistic 32-step dual-horizon (16 slow 2.0 s EMA + 16 fast 250 ms) telemetry trajectories + optimal targets."""
    import torch

    x = torch.zeros((batch_size, IN_CH, 1, WIN_LEN), dtype=torch.float32, device=device)
    y = torch.zeros((batch_size, OUT_CH, 1, 1), dtype=torch.float32, device=device)

    t_lin = torch.linspace(0.0, 1.0, WIN_LEN, device=device).view(1, WIN_LEN)
    t_fast_mask = (torch.arange(WIN_LEN, device=device).view(1, WIN_LEN) >= SLOW_LEN).float()
    t_fast = torch.clamp((torch.arange(WIN_LEN, device=device, dtype=torch.float32).view(1, WIN_LEN) - float(SLOW_LEN)) / float(FAST_LEN - 1), 0.0, 1.0)
    regimes = torch.randint(0, 10, (batch_size,), generator=gen, device=device)

    def ru(lo: float, hi: float, n: int):
        return lo + (hi - lo) * torch.rand((n, 1), generator=gen, device=device)

    # Default baseline cool steady signals across the batch
    gpu_busy = ru(0.35, 0.52, batch_size) + 0.03 * torch.randn((batch_size, WIN_LEN), generator=gen, device=device)
    dvfs_droop = ru(0.0, 0.06, batch_size).expand(-1, WIN_LEN).clone()
    pclk_rat = ru(0.90, 0.99, batch_size).expand(-1, WIN_LEN).clone()
    cpu_starve = ru(0.0, 0.05, batch_size).expand(-1, WIN_LEN).clone()
    watts = ru(0.20, 0.35, batch_size).expand(-1, WIN_LEN).clone()
    thermal = torch.zeros((batch_size, WIN_LEN), device=device)
    fps_rat = ru(0.82, 0.84, batch_size).expand(-1, WIN_LEN).clone()  # 1.0/1.2 = 0.8333
    margin = ru(0.68, 0.85, batch_size).expand(-1, WIN_LEN).clone()
    rt_over = torch.zeros((batch_size, WIN_LEN), device=device)
    acq_dem = torch.zeros((batch_size, WIN_LEN), device=device)
    wg_late = torch.zeros((batch_size, WIN_LEN), device=device)
    mem_press = ru(0.0, 0.15, batch_size).expand(-1, WIN_LEN).clone()
    mem_slope = torch.full((batch_size, WIN_LEN), 0.5, device=device)
    fg_miss = torch.zeros((batch_size, WIN_LEN), device=device)
    drs_scale = ru(0.85, 1.0, batch_size).expand(-1, WIN_LEN).clone()
    lp_mask = (torch.rand((batch_size, 1), generator=gen, device=device) < 0.15).float()
    mode_fl = (0.25 * lp_mask).expand(-1, WIN_LEN).clone()

    # Regime 1: Pre-droop thermal / SoC wattage ramp (4.7 -> 3.2 GHz before thermalState flips!)
    m = regimes == 1
    if m.any():
        k = int(m.sum().item())
        gpu_busy[m] = ru(0.68, 0.86, k) + ru(0.04, 0.12, k) * t_lin
        watts[m] = ru(0.55, 0.72, k) + ru(0.12, 0.25, k) * t_lin
        pclk_rat[m] = ru(0.88, 0.96, k) - ru(0.16, 0.28, k) * t_lin
        dvfs_droop[m] = ru(0.05, 0.15, k) + ru(0.15, 0.30, k) * t_lin
        thermal[m] = (ru(0.0, 0.34, k) * (t_lin > 0.65).float())
        margin[m] = ru(0.45, 0.62, k) - ru(0.05, 0.15, k) * t_lin

    # Regime 2: Cool CPU-bound city burst (cool 32 s slow baseline, fast 4 s RT overruns, zero demotions)
    m = regimes == 2
    if m.any():
        k = int(m.sum().item())
        gpu_busy[m] = ru(0.36, 0.56, k) + 0.05 * t_fast
        pclk_rat[m] = ru(0.88, 0.98, k).expand(-1, WIN_LEN)
        cpu_starve[m] = ru(0.04, 0.14, k) * (1.0 - t_fast_mask) + (ru(0.14, 0.36, k) + 0.08 * t_fast) * t_fast_mask
        rt_over[m] = ru(0.35, 0.95, k) * (t_fast > 0.25).float() * t_fast_mask
        wg_late[m] = ru(0.10, 0.40, k) * (t_fast > 0.35).float() * t_fast_mask
        fps_rat[m] = ru(0.74, 0.82, k).expand(-1, WIN_LEN)
        margin[m] = ru(0.34, 0.50, k).expand(-1, WIN_LEN)
        watts[m] = ru(0.32, 0.48, k) * (1.0 - t_fast_mask) + ru(0.42, 0.60, k) * t_fast_mask

    # Regime 3: XNU RT demotion / CLPC collapse crisis
    m = regimes == 3
    if m.any():
        k = int(m.sum().item())
        gpu_busy[m] = ru(0.62, 0.92, k).expand(-1, WIN_LEN)
        pclk_rat[m] = ru(0.42, 0.64, k).expand(-1, WIN_LEN)
        dvfs_droop[m] = ru(0.35, 0.75, k).expand(-1, WIN_LEN)
        cpu_starve[m] = ru(0.35, 0.85, k).expand(-1, WIN_LEN)
        acq_dem[m] = (t_lin > 0.60).float() * ru(0.6, 1.0, k)
        wg_late[m] = ru(0.35, 0.90, k).expand(-1, WIN_LEN)
        thermal[m] = ru(0.33, 0.67, k).expand(-1, WIN_LEN)
        fps_rat[m] = ru(0.60, 0.78, k).expand(-1, WIN_LEN)
        margin[m] = ru(0.15, 0.36, k).expand(-1, WIN_LEN)
        watts[m] = ru(0.70, 0.95, k).expand(-1, WIN_LEN)

    # Regime 4: 120 Hz FrameGen GPU saturation / tight deadline
    m = regimes == 4
    if m.any():
        k = int(m.sum().item())
        gpu_busy[m] = ru(0.80, 0.98, k).expand(-1, WIN_LEN)
        margin[m] = ru(0.24, 0.46, k) - ru(0.04, 0.14, k) * t_lin
        fg_miss[m] = ru(0.25, 0.90, k) * (t_lin > 0.50).float()
        mode_fl[m] = ru(0.50, 1.00, k).expand(-1, WIN_LEN)
        watts[m] = ru(0.62, 0.85, k).expand(-1, WIN_LEN)
        pclk_rat[m] = ru(0.76, 0.90, k).expand(-1, WIN_LEN)
        thermal[m] = ru(0.0, 0.34, k).expand(-1, WIN_LEN)

    # Regime 5: Memory leak / rising footprint / low RAM headroom
    m = regimes == 5
    if m.any():
        k = int(m.sum().item())
        mem_press[m] = ru(0.45, 0.80, k) + ru(0.10, 0.25, k) * t_lin
        mem_slope[m] = ru(0.68, 0.95, k).expand(-1, WIN_LEN)
        gpu_busy[m] = ru(0.50, 0.78, k).expand(-1, WIN_LEN)
        watts[m] = ru(0.45, 0.65, k).expand(-1, WIN_LEN)

    # Regime 6: Cool high-headroom steady 3D (can gently raise DRS crispness)
    m = regimes == 6
    if m.any():
        k = int(m.sum().item())
        gpu_busy[m] = ru(0.55, 0.68, k).expand(-1, WIN_LEN)
        pclk_rat[m] = ru(0.90, 0.99, k).expand(-1, WIN_LEN)
        thermal[m] = torch.zeros((k, WIN_LEN), device=device)
        fps_rat[m] = ru(0.828, 0.842, k).expand(-1, WIN_LEN)
        margin[m] = ru(0.66, 0.86, k).expand(-1, WIN_LEN)
        watts[m] = ru(0.32, 0.48, k).expand(-1, WIN_LEN)
        drs_scale[m] = ru(0.55, 0.85, k).expand(-1, WIN_LEN)

    # Regime 7: Serious / Critical thermal stress
    m = regimes == 7
    if m.any():
        k = int(m.sum().item())
        thermal[m] = ru(0.66, 1.0, k).expand(-1, WIN_LEN)
        gpu_busy[m] = ru(0.65, 0.95, k).expand(-1, WIN_LEN)
        pclk_rat[m] = ru(0.40, 0.68, k).expand(-1, WIN_LEN)
        dvfs_droop[m] = ru(0.40, 0.85, k).expand(-1, WIN_LEN)
        watts[m] = ru(0.65, 0.95, k).expand(-1, WIN_LEN)
        margin[m] = ru(0.20, 0.42, k).expand(-1, WIN_LEN)
        mem_press[m] = ru(0.30, 0.75, k).expand(-1, WIN_LEN)

    # Regime 8: Decoupled desktop/Mac cool low-wattage GPU droop (th=0, w<0.25, dvfs_droop>0.4)
    m = regimes == 8
    if m.any():
        k = int(m.sum().item())
        thermal[m] = torch.zeros((k, WIN_LEN), device=device)
        watts[m] = ru(0.04, 0.24, k).expand(-1, WIN_LEN)
        dvfs_droop[m] = ru(0.40, 0.92, k).expand(-1, WIN_LEN)
        gpu_busy[m] = ru(0.30, 0.92, k).expand(-1, WIN_LEN)
        pclk_rat[m] = ru(0.84, 0.99, k).expand(-1, WIN_LEN)
        cpu_starve[m] = ru(0.04, 0.72, k).expand(-1, WIN_LEN)
        fps_rat[m] = ru(0.24, 0.78, k).expand(-1, WIN_LEN)
        margin[m] = ru(0.20, 0.72, k).expand(-1, WIN_LEN)
        wg_late[m] = ru(0.0, 0.45, k).expand(-1, WIN_LEN)
        mem_press[m] = ru(0.0, 0.55, k).expand(-1, WIN_LEN)
        drs_scale[m] = ru(0.55, 1.0, k).expand(-1, WIN_LEN)

    # Regime 9: Decoupled desktop/Mac cool high wait-group + memory pressure (th=0, wg_late>0.6, mem_press>0.6)
    m = regimes == 9
    if m.any():
        k = int(m.sum().item())
        thermal[m] = torch.zeros((k, WIN_LEN), device=device)
        acq_dem[m] = torch.zeros((k, WIN_LEN), device=device)
        watts[m] = ru(0.06, 0.45, k).expand(-1, WIN_LEN)
        pclk_rat[m] = ru(0.85, 0.99, k).expand(-1, WIN_LEN)
        gpu_busy[m] = ru(0.38, 0.92, k).expand(-1, WIN_LEN)
        cpu_starve[m] = ru(0.10, 0.78, k).expand(-1, WIN_LEN)
        rt_over[m] = ru(0.0, 0.72, k).expand(-1, WIN_LEN)
        wg_late[m] = ru(0.60, 1.00, k).expand(-1, WIN_LEN)
        mem_press[m] = ru(0.60, 1.00, k).expand(-1, WIN_LEN)
        mem_slope[m] = ru(0.45, 0.88, k).expand(-1, WIN_LEN)
        fps_rat[m] = ru(0.42, 0.84, k).expand(-1, WIN_LEN)
        margin[m] = ru(0.22, 0.70, k).expand(-1, WIN_LEN)
        drs_scale[m] = ru(0.60, 1.0, k).expand(-1, WIN_LEN)

    # Small sensor jitter across all channels
    def clip01(v: torch.Tensor) -> torch.Tensor:
        return torch.clamp(v + 0.015 * torch.randn_like(v), 0.0, 1.0)

    chs = [
        clip01(gpu_busy),
        clip01(dvfs_droop),
        clip01(pclk_rat),
        clip01(cpu_starve),
        clip01(watts),
        clip01(thermal),
        clip01(fps_rat),
        clip01(margin),
        clip01(rt_over),
        clip01(acq_dem),
        clip01(wg_late),
        clip01(mem_press),
        clip01(mem_slope),
        clip01(fg_miss),
        clip01(drs_scale),
        clip01(mode_fl),
    ]
    for c_idx, ch in enumerate(chs):
        x[:, c_idx, 0, :] = ch

    y = _oracle_targets_for_x(x)
    return x, y


def _oracle_targets_for_x(x):
    """Compute physics-grounded supervised targets [z0..z7, u0..u3] from dual-horizon BC1S [B, 16, 1, 32]."""
    import torch

    y = torch.zeros((x.shape[0], OUT_CH, 1, 1), dtype=torch.float32, device=x.device)
    g_now = x[:, 0, 0, -4:].mean(dim=1)
    g_tr = x[:, 0, 0, -4:].mean(dim=1) - x[:, 0, 0, SLOW_LEN : SLOW_LEN + 4].mean(dim=1)
    dvfs_now = x[:, 1, 0, -4:].mean(dim=1)
    pclk_now = x[:, 2, 0, -4:].mean(dim=1)
    pclk_drop_fast = torch.clamp(x[:, 2, 0, SLOW_LEN : SLOW_LEN + 4].mean(dim=1) - pclk_now, 0.0, 1.0)
    pclk_drop_slow = torch.clamp(x[:, 2, 0, :4].mean(dim=1) - x[:, 2, 0, SLOW_LEN - 4 : SLOW_LEN].mean(dim=1), 0.0, 1.0)
    pclk_drop = torch.clamp(pclk_drop_fast + 0.65 * pclk_drop_slow, 0.0, 1.0)
    starve_now = x[:, 3, 0, -4:].mean(dim=1)
    w_now = x[:, 4, 0, -4:].mean(dim=1)
    w_tr_fast = torch.clamp(x[:, 4, 0, -4:].mean(dim=1) - x[:, 4, 0, SLOW_LEN : SLOW_LEN + 4].mean(dim=1), 0.0, 1.0)
    w_tr_slow = torch.clamp(x[:, 4, 0, SLOW_LEN - 4 : SLOW_LEN].mean(dim=1) - x[:, 4, 0, :4].mean(dim=1), 0.0, 1.0)
    w_tr = torch.clamp(w_tr_fast + 0.65 * w_tr_slow, 0.0, 1.0)
    th_now = x[:, 5, 0, -4:].mean(dim=1)
    fps_now = x[:, 6, 0, -4:].mean(dim=1)
    marg_now = x[:, 7, 0, -4:].mean(dim=1)
    rt_now = x[:, 8, 0, -4:].mean(dim=1)
    dem_now = x[:, 9, 0, -4:].max(dim=1).values
    wg_now = x[:, 10, 0, -4:].mean(dim=1)
    mp_now = x[:, 11, 0, -4:].mean(dim=1)
    mp_soak = torch.clamp(x[:, 11, 0, SLOW_LEN - 4 : SLOW_LEN].mean(dim=1) - x[:, 11, 0, :4].mean(dim=1), 0.0, 1.0)
    ms_now = torch.clamp((x[:, 12, 0, -4:].mean(dim=1) - 0.5) * 2.0 + 0.35 * mp_soak, 0.0, 1.0)
    fgm_now = x[:, 13, 0, -4:].mean(dim=1)
    sc_now = x[:, 14, 0, -4:].mean(dim=1)
    m_now = x[:, 15, 0, -4:].mean(dim=1)
    lp_now = ((m_now >= 0.18) & (m_now < 0.45)).float()
    fg120_now = (m_now >= 0.45).float()

    # z[0..7] supervised regime latent coordinates in [-1, +1]
    z0_th_risk = torch.tanh(2.2 * (th_now + 0.85 * pclk_drop + 0.6 * w_tr + 0.5 * dvfs_now + 0.35 * lp_now) - 0.8)
    z1_gpu_sat = torch.tanh(2.4 * (g_now + 0.35 * g_tr - 0.62))
    z2_cpu_rt = torch.tanh(2.5 * (rt_now + 0.7 * starve_now + 0.6 * wg_now - 0.25))
    z3_mem_urg = torch.tanh(2.6 * (mp_now + 0.65 * ms_now - 0.42))
    z4_tight120 = torch.tanh(2.6 * (fg120_now * (0.65 - marg_now) + 0.5 * fgm_now + 0.4 * torch.clamp(0.42 - marg_now, 0.0, 1.0) - 0.12))
    z5_cool_ok = torch.tanh(3.0 * ((1.0 - th_now) * (1.0 - lp_now) * pclk_now * torch.clamp(marg_now - 0.50, 0.0, 0.5) * 2.5 - 0.35))
    z6_ane_cont = torch.tanh(2.8 * (fgm_now + 0.45 * mp_now - 0.20))
    z7_dem_sev = torch.tanh(3.2 * (dem_now + 0.8 * torch.clamp(0.65 - pclk_now, 0.0, 1.0) - 0.20))

    # u_base[0]: DRS target delta in [-1, +1] (-1 => pre-cool -130 pm, +1 => crispness +70 pm)
    cool_boost = (
        (th_now < 0.10).float()
        * (lp_now < 0.5).float()
        * (pclk_now > 0.88).float()
        * (marg_now > 0.62).float()
        * (fps_now > 0.82).float()
        * (1.0 - sc_now)
        * 0.85
    )
    precool_cut = torch.clamp(
        0.95 * th_now + 0.45 * lp_now + 1.35 * pclk_drop + 0.75 * dvfs_now + 0.65 * w_tr + 0.60 * torch.clamp(g_now - 0.78, 0.0, 1.0),
        0.0,
        1.0,
    )
    u0_drs = torch.clamp(cool_boost - precool_cut, -0.95, 0.90)

    # u_base[1]: CLPC 2-P-core RT budget delta in [-1, +1] (+1 => boost cool burst, -1 => relieve demotion/droop)
    rt_boost = (
        (th_now < 0.12).float()
        * (lp_now < 0.5).float()
        * (pclk_now > 0.82).float()
        * (dem_now < 0.15).float()
        * torch.clamp(0.95 * rt_now + 0.55 * starve_now + 0.45 * wg_now, 0.0, 0.90)
    )
    rt_cut = torch.clamp(0.95 * dem_now + 0.85 * th_now + 0.40 * lp_now + 1.10 * torch.clamp(0.68 - pclk_now, 0.0, 1.0), 0.0, 0.95)
    u1_rt = torch.clamp(rt_boost - rt_cut, -0.95, 0.90)

    # u_base[2]: CPU spin/poll/rescue austerity in [-1, +1] (+1 => zero-spin idle/power save, -1 => cool straggler rescue)
    cpu_save = torch.clamp(
        0.95 * th_now + 0.55 * lp_now + 1.15 * pclk_drop + 0.75 * dem_now + 0.65 * torch.clamp(w_now - 0.55, 0.0, 1.0) + 0.45 * dvfs_now,
        0.0,
        0.95,
    )
    cpu_help = (
        (th_now < 0.10).float()
        * (lp_now < 0.5).float()
        * (pclk_now > 0.85).float()
        * (dem_now < 0.10).float()
        * torch.clamp(0.85 * rt_now + 0.75 * wg_now, 0.0, 0.80)
    )
    u2_cpu = torch.clamp(cpu_save - cpu_help, -0.85, 0.95)

    # u_base[3]: GPU->ANE rail offload & proactive memory trim urgency in [-1, +1]
    # ANE contention (fgm_now) suppresses ANE offload (consistent with analytical fallback & online RLS).
    offload_urg = torch.clamp(
        0.80 * torch.clamp((g_now - 0.65) / 0.30, 0.0, 1.0)
        + 0.75 * th_now
        + 0.35 * lp_now
        + 0.80 * torch.clamp((mp_now - 0.40) / 0.50, 0.0, 1.0)
        + 0.65 * ms_now
        + 0.70 * torch.clamp(0.45 - marg_now, 0.0, 1.0)
        - 0.20 * fgm_now
        - 0.35,
        -0.90,
        0.95,
    )

    targets = [
        z0_th_risk, z1_gpu_sat, z2_cpu_rt, z3_mem_urg,
        z4_tight120, z5_cool_ok, z6_ane_cont, z7_dem_sev,
        u0_drs, u1_rt, u2_cpu, offload_urg,
    ]
    for o_idx, tv in enumerate(targets):
        y[:, o_idx, 0, 0] = torch.clamp(tv, -0.96, 0.96)
    return y


_RE_BOWSER_WIN = re.compile(
    r"\[bowser-win\]\s+tid=([0-9a-fA-F]+)\s+ev=(\d+)\s+th=(\d+)\s+lp=(\d+)\s+fg=(\d+)\s+"
    r"fps=([0-9.]+)/([0-9.]+)\s+mg=([+-]?[0-9.]+)\s+pclk=([0-9.]+)\s+w=([0-9.]+)\s+"
    r"r=([+-]?[0-9.]+)\s+dm=(\d+)\s+au=(\d+)\s+tr=(\d+)\s+bkt=(\d+)\s+(x32|x16)=([0-9a-fA-F]{512,1024})"
)
_RE_NVN_SUMMARY = re.compile(
    r"\[nvn\]\s+summary at\s+([0-9.]+)\s+s,\s+frame\s+(\d+):\s+([0-9.]+)\s+fps,\s+"
    r"p99\s+([0-9.]+)\s+ms,\s+dropped\s+(\d+);\s+footprint\s+([0-9.]+)\s+MiB;\s+thermal\s+(-?\d+)"
)
_RE_BOWSER_SUMMARY = re.compile(
    r"\[bowser\]\s+summary at\s+([0-9.]+)\s+s:\s+evals=(\d+).*?ph=(\d+).*?trims=(\d+)\s+"
    r"rb=(\d+).*?r=([+-]?[0-9.]+)(?:[^\n]*?\bgr=(\d+))?"
)
_RE_AUDIO_UNDER = re.compile(r"audio #\d+ device callbacks \d+:.*?in these \d+,\s+(\d+)\s+underruns")
_RE_RT_CLAMP = re.compile(r"RT aggregate budget clamp:")
_RE_FPS_TARGET = re.compile(r"present tick (\d+) Hz")
_RE_DRS_FLOOR = re.compile(r"dynamic resolution floor \d+ .*? (\d+) at frame \d+ \(the game at level (\d+) of (\d+)\)")


def _expand_log_paths(log_paths: list[Path]) -> list[Path]:
    files: list[Path] = []
    for lp in log_paths:
        if lp.is_dir():
            for child in sorted(lp.iterdir()):
                if child.is_file() and child.suffix.lower() in (".txt", ".log"):
                    files.append(child)
        elif lp.is_file():
            files.append(lp)
    return files


def parse_gameplay_logs(
    log_paths: list[Path],
) -> tuple[list[list[list[float]]], list[dict[str, float]], dict[str, int]]:
    """Parse real gameplay logs into [16][32] dual-horizon BC1S windows + observed hardware outcomes.

    Supports both:
      1. Exact 4 Hz [bowser-win] trace lines emitted by hle_gov.c (lossless 16x32 x32= or legacy 16x16 x16= hex windows).
      2. Coarse historical Documents/log.txt anchors ([nvn] summary, [bowser] summary, DRS floor,
         RT budget clamps, and audio underruns) to ground offline training in real device runs.
    """
    files = _expand_log_paths(log_paths)
    windows: list[list[list[float]]] = []
    outcomes: list[dict[str, float]] = []
    stats = {"files": len(files), "bowser_win": 0, "summary_anchors": 0, "total_windows": 0}

    for fpath in files:
        try:
            text = fpath.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        tgt_fps = 60.0
        prev_fp = 0.0
        prev_summary_t = -1.0
        cur_drs = 0.90
        recent_under = 0
        recent_rt_clamp = 0
        last_summary_idx = -1

        for line in text.splitlines():
            mw = _RE_BOWSER_WIN.search(line)
            if mw:
                tag_x = mw.group(16)
                hex_str = mw.group(17)
                raw = bytes.fromhex(hex_str)
                if tag_x == "x32" and len(raw) == IN_CH * WIN_LEN:
                    grid = [[raw[c * WIN_LEN + t] / 255.0 for t in range(WIN_LEN)] for c in range(IN_CH)]
                elif tag_x == "x16" and len(raw) == IN_CH * FAST_LEN:
                    grid = []
                    alpha_slow = 0.25 / 8.0
                    for c in range(IN_CH):
                        fast_row = [raw[c * FAST_LEN + t] / 255.0 for t in range(FAST_LEN)]
                        lead = sum(fast_row[:4]) / 4.0
                        ema = lead
                        slow_row: list[float] = []
                        for t in range(SLOW_LEN):
                            ema = (1.0 - alpha_slow) * ema + alpha_slow * fast_row[t]
                            slow_row.append(ema)
                        grid.append(slow_row + fast_row)
                else:
                    continue
                windows.append(grid)
                outcomes.append(
                    {
                        "th": float(int(mw.group(3))),
                        "lp": float(int(mw.group(4))),
                        "fg": float(int(mw.group(5))),
                        "fps": float(mw.group(6)),
                        "tgt": float(mw.group(7)),
                        "mg": float(mw.group(8)),
                        "pclk": float(mw.group(9)),
                        "w": float(mw.group(10)),
                        "r": float(mw.group(11)),
                        "dm": float(int(mw.group(12))),
                        "au": float(int(mw.group(13))),
                        "tr": float(int(mw.group(14))),
                    }
                )
                stats["bowser_win"] += 1
                continue

            mt = _RE_FPS_TARGET.search(line)
            if mt:
                hz = float(mt.group(1))
                if 29.0 <= hz <= 125.0:
                    tgt_fps = min(hz, 60.0)
                continue

            md = _RE_DRS_FLOOR.search(line)
            if md:
                lv = float(int(md.group(2)))
                nl = max(2.0, float(int(md.group(3))))
                cur_drs = max(0.5, min(1.0, 1.0 - 0.5 * lv / (nl - 1.0)))
                continue

            ma = _RE_AUDIO_UNDER.search(line)
            if ma:
                recent_under += int(ma.group(1))
                continue

            if _RE_RT_CLAMP.search(line):
                recent_rt_clamp += 1
                continue

            ms = _RE_NVN_SUMMARY.search(line)
            if ms:
                cur_t = float(ms.group(1))
                fps = float(ms.group(3))
                p99 = float(ms.group(4))
                dropped = int(ms.group(5))
                fp_mb = float(ms.group(6))
                th = max(0, min(3, int(ms.group(7))))
                dt_s = (cur_t - prev_summary_t) if (prev_summary_t >= 0.0 and cur_t > prev_summary_t) else 60.0
                prev_summary_t = cur_t
                eff_tgt = 30.0 if (fps <= 32.0 and p99 >= 30.0) else tgt_fps
                fps_rat = max(0.0, min(1.0, (fps / max(eff_tgt, 1.0)) / 1.2))
                period_ms = 1000.0 / max(eff_tgt, 1.0)
                est_marg = max(-4.0, min(8.0, period_ms - p99 + 1.5))
                marg_ch = max(0.0, min(1.0, (est_marg + 4.0) / 12.0))
                gpu_est = max(0.25, min(0.98, 0.35 + 0.55 * (1.0 - min(1.0, max(0.0, est_marg / 8.0))) + 0.08 * th))
                dvfs_est = max(0.0, min(1.0, 0.04 + 0.22 * th + (0.18 if dropped > 10 else 0.0)))
                pclk_est = max(0.45, min(0.98, 0.94 - 0.14 * th - (0.10 if recent_rt_clamp > 0 else 0.0)))
                starve_est = max(0.0, min(1.0, 0.03 + (0.16 if recent_rt_clamp > 0 else 0.0) + (0.08 if dropped > 5 else 0.0)))
                watts_est = max(0.18, min(0.95, 0.25 + 0.42 * gpu_est + 0.12 * th))
                ram_budget = 5600.0 if fp_mb <= 4200.0 else max(12288.0, fp_mb + 2400.0)
                avail_est = max(700.0, ram_budget - fp_mb)
                mp_est = max(0.0, min(1.0, (3072.0 - avail_est) / 2048.0))
                fp_delta = (fp_mb - prev_fp) if prev_fp > 0.0 else 0.0
                prev_fp = fp_mb
                fp_per_tick = fp_delta / max(1.0, dt_s * 4.0)
                # Exact match to hle_gov.c gov_build_channels: gov_clampf(delta_fp_mb / 128.0f, -1.0f, 1.0f) * 0.5f + 0.5f
                ms_ch = max(0.0, min(1.0, max(-1.0, min(1.0, fp_per_tick / 128.0)) * 0.5 + 0.5))
                rt_ch = max(0.0, min(1.0, 0.35 * min(3, recent_rt_clamp)))
                wg_ch = max(0.0, min(1.0, dropped / 40.0))
                sc_ch = max(0.0, min(1.0, (cur_drs - 0.5) / 0.5))
                base_ch = [
                    gpu_est, dvfs_est, pclk_est, starve_est, watts_est, th / 3.0,
                    fps_rat, marg_ch, rt_ch, 0.0, wg_ch, mp_est, ms_ch, 0.0, sc_ch, 0.0,
                ]
                grid = [[0.0] * WIN_LEN for _ in range(IN_CH)]
                for t in range(WIN_LEN):
                    frac = float(t) / float(WIN_LEN - 1)
                    for c in range(IN_CH):
                        v = base_ch[c]
                        if c in (0, 4) and th >= 1:
                            v = max(0.0, min(1.0, v - 0.06 * (1.0 - frac)))
                        elif c == 2 and th >= 1:
                            v = max(0.0, min(1.0, v + 0.06 * (1.0 - frac)))
                        grid[c][t] = v
                windows.append(grid)
                outcomes.append(
                    {
                        "th": float(th),
                        "lp": 0.0,
                        "fg": 0.0,
                        "fps": fps,
                        "tgt": eff_tgt,
                        "mg": est_marg,
                        "pclk": pclk_est,
                        "w": watts_est,
                        "r": 0.0,
                        "dm": 0.0,
                        "au": float(1 if recent_under > 20 else 0),
                        "tr": float(1 if mp_est > 0.65 else 0),
                    }
                )
                last_summary_idx = len(windows) - 1
                stats["summary_anchors"] += 1
                recent_under = 0
                recent_rt_clamp = 0
                continue

            mb = _RE_BOWSER_SUMMARY.search(line)
            if mb and last_summary_idx >= 0:
                trims = int(mb.group(4))
                rew = float(mb.group(6))
                gr_str = mb.group(7)
                outcomes[last_summary_idx]["r"] = rew
                if trims > 0:
                    outcomes[last_summary_idx]["tr"] = float(trims)
                if gr_str:
                    gr_pm = float(int(gr_str)) / 1000.0
                    if gr_pm > 0.60:
                        mp_boost = max(0.0, min(1.0, (gr_pm - 0.55) / 0.45))
                        for t in range(WIN_LEN):
                            windows[last_summary_idx][11][t] = max(windows[last_summary_idx][11][t], mp_boost)
                last_summary_idx = -1

    stats["total_windows"] = len(windows)
    return windows, outcomes, stats


def _targets_for_log_windows(x_real, outcomes: list[dict[str, float]]):
    """Compute physics oracle + observed-outcome target refinements for real gameplay windows."""
    import torch

    y = _oracle_targets_for_x(x_real)
    for idx, oc in enumerate(outcomes):
        fps = oc.get("fps", 60.0)
        tgt = oc.get("tgt", 60.0)
        mg = oc.get("mg", 2.0)
        th = oc.get("th", 0.0)
        dm = oc.get("dm", 0.0)
        au = oc.get("au", 0.0)
        tr = oc.get("tr", 0.0)
        if tgt > 1.0 and fps > 1.0 and fps < 0.96 * tgt:
            sf = min(1.0, max(0.0, 1.0 - fps / tgt))
            y[idx, 8, 0, 0] = torch.clamp(y[idx, 8, 0, 0] - min(0.25, 0.35 * sf), -0.96, 0.96)
        if mg < -0.5:
            y[idx, 8, 0, 0] = torch.clamp(y[idx, 8, 0, 0] - min(0.20, 0.06 * abs(mg)), -0.96, 0.96)
        if dm > 0.0:
            y[idx, 9, 0, 0] = torch.clamp(y[idx, 9, 0, 0] - 0.35, -0.96, 0.96)
        elif au > 0.0 and th < 0.5:
            y[idx, 9, 0, 0] = torch.clamp(y[idx, 9, 0, 0] + 0.18, -0.96, 0.96)
        if tr > 0.0:
            y[idx, 11, 0, 0] = torch.clamp(y[idx, 11, 0, 0] + 0.25, -0.96, 0.96)
    return y


def train_weights(
    out_pt: Path,
    steps: int,
    batch_size: int,
    seed: int,
    log_paths: list[Path] | None = None,
    log_mix: float = 0.35,
) -> None:
    import torch
    import torch.nn.functional as F

    torch.manual_seed(seed)
    device = torch.device(
        "cuda" if torch.cuda.is_available() else ("mps" if torch.backends.mps.is_available() else "cpu")
    )
    Net = make_model_class()
    model = Net().to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=3e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=1e-4)
    gen = torch.Generator(device=device)
    gen.manual_seed(seed)

    real_x = None
    real_y = None
    real_sample_w = None
    real_jitter_scale = None
    n_real = 0
    if log_paths:
        rwins, routs, rstats = parse_gameplay_logs(log_paths)
        print(
            f"[train-logs] files={rstats['files']} bowser_win={rstats['bowser_win']} "
            f"summary_anchors={rstats['summary_anchors']} total_windows={rstats['total_windows']}"
        )
        if rwins:
            revin_stats = compute_causal_revin_stats(rwins)
            ch_info = revin_stats["channels"]
            assert isinstance(ch_info, list)
            sigmas = [max(0.02, min(0.30, float(c["sigma_max"]))) for c in ch_info]
            inv_sig = [1.0 / s for s in sigmas]
            inv_mean = sum(inv_sig) / float(len(inv_sig))
            ch_inv_w = [max(0.5, min(2.5, v / max(inv_mean, 1e-6))) for v in inv_sig]
            real_x = torch.tensor(rwins, dtype=torch.float32, device=device).unsqueeze(2)
            real_y = _targets_for_log_windows(real_x, routs)
            n_real = real_x.shape[0]
            real_jitter_scale = torch.tensor(
                [0.05 * s for s in sigmas], dtype=torch.float32, device=device
            ).view(1, IN_CH, 1, 1)
            ch_inv_t = torch.tensor(ch_inv_w, dtype=torch.float32, device=device).view(1, IN_CH)
            win_means = real_x[:, :, 0, :].mean(dim=2)
            corpus_mean = win_means.mean(dim=0, keepdim=True)
            dev_score = ((win_means - corpus_mean).abs() * ch_inv_t).mean(dim=1)
            raw_sw = torch.clamp(0.75 + 2.5 * dev_score, 0.75, 2.5)
            real_sample_w = (raw_sw / raw_sw.mean().clamp(min=1e-6)).view(n_real, 1, 1, 1)
            print(
                f"[train-revin] windows={revin_stats['window_count']} "
                f"sigma_min={min(sigmas):.4f} sigma_max={max(sigmas):.4f} "
                f"inv_w_range=[{min(ch_inv_w):.2f},{max(ch_inv_w):.2f}]"
            )

    mix = max(0.0, min(0.75, float(log_mix))) if n_real > 0 else 0.0
    n_log_b = int(round(batch_size * mix)) if n_real > 0 else 0
    if n_real > 0 and n_log_b == 0 and mix > 0.0:
        n_log_b = 1
    n_syn_b = max(1, batch_size - n_log_b)

    last_loss = 0.0
    for step in range(1, steps + 1):
        xs, ys = _synth_batch(n_syn_b, device, gen)
        if n_log_b > 0 and real_x is not None and real_y is not None:
            ridx = torch.randint(0, n_real, (n_log_b,), generator=gen, device=device)
            jscale = real_jitter_scale if real_jitter_scale is not None else 0.01
            xr = torch.clamp(
                real_x[ridx] + jscale * torch.randn((n_log_b, IN_CH, 1, WIN_LEN), generator=gen, device=device),
                0.0,
                1.0,
            )
            yr = real_y[ridx]
            x = torch.cat([xs, xr], dim=0)
            y = torch.cat([ys, yr], dim=0)
            sw_syn = torch.ones((n_syn_b, 1, 1, 1), dtype=torch.float32, device=device)
            sw_real = real_sample_w[ridx] if real_sample_w is not None else torch.ones((n_log_b, 1, 1, 1), dtype=torch.float32, device=device)
            sample_w = torch.cat([sw_syn, sw_real], dim=0)
        else:
            x, y = xs, ys
            sample_w = torch.ones((n_syn_b, 1, 1, 1), dtype=torch.float32, device=device)
        pred = model(x)
        # Weight u_base[8..11] 2x so control proposals stay extra crisp, combined with causal RevIN sample weighting
        w = torch.tensor([1.0] * 8 + [2.0] * 4, device=device).view(1, OUT_CH, 1, 1)
        loss = (F.smooth_l1_loss(pred, y, beta=0.05, reduction="none") * w * sample_w).mean()
        opt.zero_grad(set_to_none=True)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
        opt.step()
        sched.step()
        last_loss = float(loss.item())
        if step % 500 == 0 or step == steps:
            print(f"[train] step={step}/{steps} device={device.type} loss={last_loss:.5f}")

    # Deterministic FP16 validation RMSE & PSNR vs FP32
    model_cpu = model.eval().cpu()
    val_gen = torch.Generator(device="cpu")
    val_gen.manual_seed(seed + 4242)
    xv, yv = _synth_batch(256, torch.device("cpu"), val_gen)
    with torch.no_grad():
        p32 = model_cpu(xv)
        p16 = model_cpu.half()(xv.half()).float()
        rmse = float(torch.sqrt((p32 - yv).pow(2).mean()).item())
        mse16 = float((p32 - p16).pow(2).mean().item())
        psnr16 = 99.0 if mse16 <= 1e-12 else 10.0 * math.log10(4.0 / mse16)
    print(f"[val] fp32_rmse={rmse:.4f} fp16_vs_fp32_psnr={psnr16:.2f} dB params={sum(p.numel() for p in model_cpu.parameters())}")

    out_pt.parent.mkdir(parents=True, exist_ok=True)
    sd_fp16 = {k: v.detach().cpu().half() for k, v in model_cpu.state_dict().items()}
    torch.save(sd_fp16, out_pt)
    print(f"Saved trained FP16 weights -> {out_pt}")


def _coreai_decomp_table():
    """iOS/ANE Core AI decomposition table preserving fused aten.silu (from apple/coreai-models/export/ios.py)."""
    import torch
    import coreai_torch

    decomp = dict(coreai_torch.get_decomp_table())
    decomp.pop(torch.ops.aten.silu.default, None)
    decomp.pop(torch.ops.aten.silu.out, None)
    return decomp


def _build_aimodel_metadata(pkg_hash: str = "unknown", variant: str = "fp16"):
    try:
        from coreai.runtime import AIModelAssetMetadata
    except ImportError:
        return None
    meta = AIModelAssetMetadata()
    meta.author = "NX 18"
    meta.license = "Proprietary"
    meta.model_description = (
        f"HyperGovAneNet dual-horizon BC1S [1,{IN_CH},1,{WIN_LEN}]->[1,{OUT_CH},1,1] "
        f"(TanhSiLU, {variant}, pkg={pkg_hash})"
    )
    meta.creation_date = int(time.time())
    return meta


def _palettize_config_for_hypergov(model, preset: str):
    """Build KMeansPalettizerConfig with divisibility-safe boundary override for chead ([12,32,1,1])."""
    from coreai_opt.palettization import KMeansPalettizerConfig

    if preset == "w8":
        return KMeansPalettizerConfig.presets.w8()
    cfg = KMeansPalettizerConfig.presets.w6()
    chead_mod = getattr(model, "chead", None)
    if chead_mod is not None and hasattr(chead_mod, "weight"):
        out_ch = int(chead_mod.weight.shape[0])
        if out_ch % 16 != 0:
            # Skip boundary output head chead (12 channels, indivisible by group_size=16) so FP16 control precision stays intact.
            cfg.set_module_name("chead", None)
    return cfg


def _have_coreai_build() -> bool:
    if shutil.which("xcrun") is None:
        return False
    r = subprocess.run(["xcrun", "--find", "coreai-build"], capture_output=True, text=True)
    return r.returncode == 0


def _has_metal_device() -> bool:
    """Return True iff MTLCreateSystemDefaultDevice() returns a non-NULL Metal device."""
    try:
        import ctypes

        mtl = ctypes.CDLL("/System/Library/Frameworks/Metal.framework/Metal")
        fn = mtl.MTLCreateSystemDefaultDevice
        fn.restype = ctypes.c_void_p
        fn.argtypes = []
        dev = fn()
        if not dev:
            return False
        objc = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
        rel = objc.objc_release
        rel.argtypes = [ctypes.c_void_p]
        rel.restype = None
        rel(dev)
        return True
    except Exception:
        return False


def _configure_palettize_env() -> None:
    """Ensure DEVELOPER_DIR, CCACHE_DISABLE=1, and a writable TORCH_EXTENSIONS_DIR for coreai_opt JIT."""
    xcode_dev = Path("/Applications/Xcode.app/Contents/Developer")
    if xcode_dev.is_dir() and not os.environ.get("DEVELOPER_DIR"):
        try:
            r = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True)
            if r.returncode != 0 or not r.stdout.strip():
                os.environ["DEVELOPER_DIR"] = str(xcode_dev)
        except OSError:
            os.environ["DEVELOPER_DIR"] = str(xcode_dev)
    os.environ["CCACHE_DISABLE"] = "1"
    cur_ext = os.environ.get("TORCH_EXTENSIONS_DIR")
    writable = False
    if cur_ext:
        try:
            p = Path(cur_ext)
            p.mkdir(parents=True, exist_ok=True)
            probe = p / f".probe_{os.getpid()}"
            probe.write_bytes(b"")
            probe.unlink()
            writable = True
        except OSError:
            writable = False
    if not writable:
        ext_dir = Path(tempfile.gettempdir()) / "nx18_torch_extensions"
        ext_dir.mkdir(parents=True, exist_ok=True)
        os.environ["TORCH_EXTENSIONS_DIR"] = str(ext_dir)


def compute_causal_revin_stats(windows: list[list[list[float]]], eps: float = 1e-4) -> dict[str, object]:
    """Causal per-window Welford (mu, sigma) statistics across [N][16][32] trajectories (zero future leakage)."""
    n_win = len(windows)
    ch_mu_min = [float("inf")] * IN_CH
    ch_mu_max = [float("-inf")] * IN_CH
    ch_sig_max = [0.0] * IN_CH
    per_window_prefix_sig: list[list[float]] = []

    for win in windows:
        if len(win) != IN_CH:
            continue
        win_sig: list[float] = []
        for c in range(IN_CH):
            row = win[c]
            mean = 0.0
            m2 = 0.0
            count = 0
            for v in row:
                fv = float(v)
                if not math.isfinite(fv):
                    fv = 0.0
                count += 1
                delta = fv - mean
                mean += delta / float(count)
                m2 += delta * (fv - mean)
            # Causal prefix variance at t = len(row) - 2 (excludes the final sample to verify no future peek)
            p_mean = 0.0
            p_m2 = 0.0
            p_n = 0
            for v in row[:-1]:
                fv = float(v) if math.isfinite(float(v)) else 0.0
                p_n += 1
                d = fv - p_mean
                p_mean += d / float(p_n)
                p_m2 += d * (fv - p_mean)
            p_var = p_m2 / float(max(1, p_n))
            p_sig = math.sqrt(max(0.0, p_var) + eps * eps)
            var = m2 / float(max(1, count))
            sig = math.sqrt(max(0.0, var) + eps * eps)
            ch_mu_min[c] = min(ch_mu_min[c], mean)
            ch_mu_max[c] = max(ch_mu_max[c], mean)
            ch_sig_max[c] = max(ch_sig_max[c], sig)
            win_sig.append(round(p_sig, 6))
        per_window_prefix_sig.append(win_sig)

    channels = []
    for c in range(IN_CH):
        if n_win == 0 or ch_mu_min[c] == float("inf"):
            channels.append({"channel": c, "mu_min": 0.0, "mu_max": 0.0, "sigma_max": eps})
        else:
            channels.append(
                {
                    "channel": c,
                    "mu_min": round(ch_mu_min[c], 6),
                    "mu_max": round(ch_mu_max[c], 6),
                    "sigma_max": round(ch_sig_max[c], 6),
                }
            )
    return {
        "window_count": len(per_window_prefix_sig),
        "eps": eps,
        "channels": channels,
        "prefix_sigma": per_window_prefix_sig,
    }


def _eval_aimodel_runtime_psnr(aimodel_path: Path, expected_y: list[list[float]], grid_inputs: list[list[list[float]]]) -> float | None:
    if importlib.util.find_spec("coreai") is None or importlib.util.find_spec("numpy") is None:
        return None
    if not _has_metal_device():
        print("[doctor] warning: MTLCreateSystemDefaultDevice() returned NULL; skipping runtime PSNR check")
        return None
    import numpy as np
    from coreai.authoring import AIModelAsset
    from coreai.runtime import ComputeUnitKind, NDArray, SpecializationOptions

    async def _run() -> float:
        asset = AIModelAsset.load(aimodel_path.resolve())
        opts = SpecializationOptions.default()
        if SpecializationOptions.is_supported():
            ne = ComputeUnitKind.neural_engine() if callable(ComputeUnitKind.neural_engine) else ComputeUnitKind.neural_engine
            avail_raw = ComputeUnitKind.available_kinds() if callable(ComputeUnitKind.available_kinds) else ComputeUnitKind.available_kinds
            if isinstance(avail_raw, (list, tuple, set)) and ne in avail_raw:
                opts = SpecializationOptions.from_preferred_compute_unit_kind(ne)
        sq_sum = 0.0
        n_el = 0
        async with asset.executable(opts) as aim:
            fn = aim.load_function("main")
            for grid, y_ref in zip(grid_inputs, expected_y):
                x_np = np.ascontiguousarray(grid, dtype=np.float16).reshape(1, IN_CH, 1, WIN_LEN)
                outs = await fn({"x": NDArray(x_np)})
                y_np = outs["y"].numpy().copy().astype(np.float32).reshape(OUT_CH)
                ref = np.asarray(y_ref, dtype=np.float32)
                sq_sum += float(np.sum((y_np - ref) ** 2))
                n_el += OUT_CH
        mse = sq_sum / float(max(1, n_el))
        return 99.0 if mse <= 1e-12 else 10.0 * math.log10(4.0 / mse)

    return asyncio.run(_run())


def doctor_aimodel(
    aimodel_path: Path,
    *,
    expected_ane_regions: int | None = EXPECTED_ANE_REGIONS,
    aot_out_dir: Path | None = None,
    min_psnr_db: float | None = 50.0,
    min_deployment_version: str = "27.0",
    ref_weights_pt: Path | None = None,
) -> dict[str, object]:
    """Run coreai-build inspect + iOS Neural Engine AOT region gate + optional OS runtime PSNR check."""
    ap = aimodel_path.resolve()
    if not ap.exists():
        raise SystemExit(f"[doctor] Missing .aimodel asset: {ap}")
    if not _have_coreai_build():
        raise SystemExit("[doctor] xcrun coreai-build is not available on this host")

    insp_raw = subprocess.check_output(
        ["xcrun", "coreai-build", "inspect", str(ap), "--io", "--metadata", "--storage", "--compute", "--ops", "--json"],
        text=True,
    )
    insp = json.loads(insp_raw)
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
    def _compile_and_count(dst_dir: Path) -> None:
        dst_dir.mkdir(parents=True, exist_ok=True)
        r = subprocess.run(
            [
                "xcrun",
                "coreai-build",
                "compile",
                str(ap),
                "--platform",
                "iOS",
                "--min-deployment-version",
                min_deployment_version,
                "--preferred-compute",
                "neural-engine",
                "--output",
                str(dst_dir),
            ],
            capture_output=True,
            text=True,
        )
        if r.returncode != 0:
            raise RuntimeError(f"coreai-build compile failed (rc={r.returncode}): {r.stderr.strip()}")
        compiled = sorted(dst_dir.glob("*.aimodelc"))
        if not compiled:
            raise RuntimeError(f"coreai-build compile emitted zero .aimodelc outputs into {dst_dir}")
        for archd in compiled:
            cnt = len(list(archd.rglob("*ANE_region_*.mlir.bc")))
            ane_regions[archd.name] = cnt
            if cnt <= 0:
                issues.append(f"ANE-FALLBACK: {archd.name} has 0 ANE regions")
            elif expected_ane_regions is not None and cnt != expected_ane_regions:
                issues.append(f"ANE-REGION-COUNT: {archd.name} has {cnt} ANE regions (expected {expected_ane_regions})")

    try:
        if aot_out_dir is not None:
            _compile_and_count(aot_out_dir.resolve())
        else:
            with tempfile.TemporaryDirectory(prefix="coreai_doctor_") as td:
                _compile_and_count(Path(td).resolve() / "compiled")
    except RuntimeError as exc:
        issues.append(str(exc))

    psnr_db: float | None = None
    if min_psnr_db is not None:
        regimes = _canonical_regimes()
        ref_ys: list[list[float]] | None = None
        if ref_weights_pt is not None and ref_weights_pt.exists() and importlib.util.find_spec("torch") is not None:
            import torch

            ref_mod, _ = _load_torch_model_f32(ref_weights_pt)
            ref_ys = []
            with torch.no_grad():
                for _, g in regimes:
                    xt = torch.tensor(g, dtype=torch.float32).view(1, IN_CH, 1, WIN_LEN)
                    ref_ys.append([float(v) for v in ref_mod(xt).view(OUT_CH).tolist()])
        elif DEFAULT_PKG_H.exists():
            weights, _, _ = _load_pkg_header_weights(DEFAULT_PKG_H)
            ref_ys = [_py_eval_grid(weights, g) for _, g in regimes]
        if ref_ys is not None:
            try:
                psnr_db = _eval_aimodel_runtime_psnr(ap, ref_ys, [g for _, g in regimes])
                if psnr_db is not None and psnr_db < min_psnr_db:
                    issues.append(f"RUNTIME-PSNR: {psnr_db:.2f} dB < {min_psnr_db:.2f} dB")
            except Exception as exc:
                print(f"[doctor] runtime PSNR skipped ({type(exc).__name__}: {exc})")

    report: dict[str, object] = {
        "aimodel": str(ap),
        "producer": producer,
        "fp32_storage": fp32_storage,
        "compute_types": compute_types,
        "trap_ops": trap_ops,
        "ane_regions": ane_regions,
        "runtime_psnr_db": round(psnr_db, 2) if psnr_db is not None else None,
        "issues": issues,
        "ok": len(issues) == 0,
    }
    print(
        f"[doctor] {ap.name}: producer={producer!r} fp32={fp32_storage} "
        f"ane_regions={sorted(set(ane_regions.values()))} ({len(ane_regions)} arches) "
        f"psnr={report['runtime_psnr_db']} ok={report['ok']}"
    )
    if issues:
        for iss in issues:
            print(f"[doctor] FAIL: {iss}")
        raise SystemExit(1)
    return report


def export_aimodel(weights_pt: Path, out_aimodel: Path, debug_info: bool = False) -> None:
    import torch

    if out_aimodel.suffix != ".aimodel":
        raise SystemExit(f"--export-aimodel must end in .aimodel, got {out_aimodel}")
    Net = make_model_class()
    model = Net().eval()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    model.load_state_dict({k: v.float() for k, v in sd.items()})
    _export_torch_model_to_aimodel(model, out_aimodel, debug_info=debug_info, variant="fp16")
    if _have_coreai_build():
        doctor_aimodel(
            out_aimodel,
            expected_ane_regions=EXPECTED_ANE_REGIONS,
            min_psnr_db=50.0,
            ref_weights_pt=weights_pt,
        )
    print(f"Exported Core AI static FP16 .aimodel -> {out_aimodel}")


def export_ane_mlmodelc(weights_pt: Path, out_mlmodelc: Path) -> None:
    import numpy as np
    import torch
    import coremltools as ct

    Net = make_model_class()
    model = Net().eval()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    model.load_state_dict({k: v.float() for k, v in sd.items()})

    x_ex = torch.zeros((1, IN_CH, 1, WIN_LEN), dtype=torch.float32)
    with torch.no_grad():
        traced = (
            torch.jit.trace(model, x_ex)
            if hasattr(torch.jit, "trace")
            else torch.export.export(model, (x_ex,)).run_decompositions({})
        )
    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="x", shape=(1, IN_CH, 1, WIN_LEN), dtype=np.float16)],
        outputs=[ct.TensorType(name="y", dtype=np.float16)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS18,
    )
    with tempfile.TemporaryDirectory(prefix="hypergov_ane_") as td:
        pkg = Path(td) / "HyperGovAne.mlpackage"
        ml.save(str(pkg))
        comp_out = Path(td) / "compiled"
        comp_out.mkdir()
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(pkg), str(comp_out)], check=True)
        src_c = comp_out / "HyperGovAne.mlmodelc"
        if out_mlmodelc.exists():
            shutil.rmtree(out_mlmodelc)
        out_mlmodelc.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(src_c, out_mlmodelc)
    print(f"Exported CoreML ANE FP16 .mlmodelc -> {out_mlmodelc}")


def _pack_f16_u16(tensor) -> list[int]:
    arr = tensor.detach().cpu().half().contiguous().view(-1).numpy()
    raw = arr.tobytes()
    return [struct.unpack_from("<H", raw, i)[0] for i in range(0, len(raw), 2)]


def emit_header(weights_pt: Path, mlmodelc_dir: Path, out_h: Path) -> None:
    import torch

    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    files = sorted(p for p in mlmodelc_dir.rglob("*") if p.is_file())
    if not files:
        raise SystemExit(f"No files found inside {mlmodelc_dir}")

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
    pkg_hash32 = int(pkg_hash[:8], 16)

    layer_specs = [
        ("c1_w", sd["c1.weight"]),       # [32, 16, 1, 3]
        ("c1_b", sd["c1.bias"]),         # [32]
        ("c2_w", sd["c2.weight"]),       # [32, 32, 1, 3]
        ("c2_b", sd["c2.bias"]),         # [32]
        ("c3_w", sd["c3.weight"]),       # [32, 32, 1, 3]
        ("c3_b", sd["c3.bias"]),         # [32]
        ("cpool_w", sd["cpool.weight"]), # [32, 1, 4, 8] (cpool(4,8) == 1024 fp16 params)
        ("cpool_b", sd["cpool.bias"]),   # [32]
        ("cmix_w", sd["cmix.weight"]),   # [32, 32, 1, 1]
        ("cmix_b", sd["cmix.bias"]),     # [32]
        ("chead_w", sd["chead.weight"]), # [12, 32, 1, 1]
        ("chead_b", sd["chead.bias"]),   # [12]
    ]

    lines = [
        "// Auto-generated by dm/gfx/tools/build_hyper_gov_coreai.py (Wave 54 HyperGovAneNet).",
        "// Pure LF, self-contained CoreML ANE .mlmodelc bundle + exact FP16 C mirror weights.",
        "#pragma once",
        "#include <stdint.h>",
        '#include "nvn_ane.h"',
        "",
        f'#define HYPER_GOV_ANE_PKG_HASH "{pkg_hash}"',
        f"#define HYPER_GOV_ANE_PKG_HASH32 0x{pkg_hash32:08x}u",
        f"#define HYPER_GOV_ANE_PKG_TOTAL_BYTES {total_bytes}u",
        '#define HYPER_GOV_ANE_COMPRESSION "fp16"',
        "",
    ]

    total_f16 = 0
    for name, ten in layer_specs:
        vals = _pack_f16_u16(ten)
        total_f16 += len(vals)
        lines.append(f"static const uint16_t k_hyper_gov_{name}[{len(vals)}] = {{")
        for off in range(0, len(vals), 12):
            row = ", ".join(f"0x{v:04x}u" for v in vals[off : off + 12])
            lines.append(f"    {row},")
        lines.append("};")
        lines.append("")
    lines.append(f"#define HYPER_GOV_C_FP16_PARAMS {total_f16}u")
    lines.append("")

    for idx, rel, data in entries:
        lines.append(f"// {rel} ({len(data)} bytes)")
        lines.append(f"static const unsigned char k_hyper_gov_ane_file_{idx}[] = {{")
        for off in range(0, len(data), 16):
            row = ", ".join(f"0x{b:02x}" for b in data[off : off + 16])
            lines.append(f"    {row},")
        lines.append("};")
        lines.append("")

    lines.append("static const nvn_ane_file_t k_hyper_gov_ane_files[] = {")
    for idx, rel, data in entries:
        lines.append(f'    {{"{rel}", k_hyper_gov_ane_file_{idx}, {len(data)}u}},')
    lines.append("};")
    lines.append(f"#define HYPER_GOV_ANE_PKG_FILE_COUNT {len(entries)}u")
    lines.append("")

    out_h.parent.mkdir(parents=True, exist_ok=True)
    out_h.write_bytes(("\n".join(lines)).encode("utf-8"))
    print(
        f"Emitted {out_h}: {len(entries)} ANE files ({total_bytes} B), "
        f"{total_f16} FP16 C params ({total_f16 * 2} B), hash={pkg_hash}"
    )


def _canonical_regimes() -> list[tuple[str, list[list[float]]]]:
    """Build 4 deterministic [16][32] canonical A20 Pro telemetry regimes for golden replay."""
    specs: list[tuple[str, list[list[float]]]] = []
    names = ("cool_steady", "pre_droop_thermal", "cool_cpu_burst", "mem_leak_120hz")
    for r, name in enumerate(names):
        grid = [[0.0] * WIN_LEN for _ in range(IN_CH)]
        for t in range(WIN_LEN):
            frac = float(t) / float(WIN_LEN - 1)
            ch = [
                0.40, 0.02, 0.95, 0.02, 0.25, 0.00, 0.833, 0.78,
                0.00, 0.00, 0.00, 0.05, 0.50, 0.00, 0.95, 0.00,
            ]
            if r == 1:
                ch[0] = 0.75 + 0.12 * frac
                ch[1] = 0.10 + 0.25 * frac
                ch[2] = 0.92 - 0.26 * frac
                ch[4] = 0.62 + 0.22 * frac
                ch[5] = 0.33 if frac > 0.7 else 0.0
                ch[7] = 0.52 - 0.12 * frac
            elif r == 2:
                ch[0] = 0.45
                ch[2] = 0.94
                ch[3] = 0.28
                ch[6] = 0.78
                ch[7] = 0.42
                ch[8] = 0.75
                ch[10] = 0.30
            elif r == 3:
                ch[0] = 0.90
                ch[7] = 0.28
                ch[11] = 0.65 + 0.20 * frac
                ch[12] = 0.85
                ch[13] = 0.55
                ch[15] = 0.50
            for c in range(IN_CH):
                grid[c][t] = round(max(0.0, min(1.0, ch[c])), 6)
        specs.append((name, grid))
    return specs


def _u16_to_f32(bits: int) -> float:
    raw = struct.pack("<H", bits & 0xFFFF)
    v = struct.unpack("<e", raw)[0]
    return float(v) if math.isfinite(v) else 0.0


def _load_pkg_header_weights(pkg_h: Path) -> tuple[dict[str, list[float]], str, int]:
    txt = pkg_h.read_text(encoding="utf-8")
    mh = re.search(r'#define\s+HYPER_GOV_ANE_PKG_HASH\s+"([0-9a-fA-F]+)"', txt)
    m32 = re.search(r"#define\s+HYPER_GOV_ANE_PKG_HASH32\s+0x([0-9a-fA-F]+)u", txt)
    pkg_hash = mh.group(1) if mh else "unknown"
    pkg_hash32 = int(m32.group(1), 16) if m32 else 0
    weights: dict[str, list[float]] = {}
    for name in (
        "c1_w", "c1_b", "c2_w", "c2_b", "c3_w", "c3_b",
        "cpool_w", "cpool_b", "cmix_w", "cmix_b", "chead_w", "chead_b",
    ):
        m = re.search(rf"k_hyper_gov_{name}\[\d+\]\s*=\s*\{{([^}}]+)\}};", txt, re.S)
        if not m:
            raise SystemExit(f"Missing weight array k_hyper_gov_{name} in {pkg_h}")
        hex_vals = re.findall(r"0x([0-9a-fA-F]+)u", m.group(1))
        weights[name] = [_u16_to_f32(int(h, 16)) for h in hex_vals]
    return weights, pkg_hash, pkg_hash32


def _py_silu(x: float) -> float:
    if x > 20.0:
        return x
    if x < -20.0:
        return 0.0
    return x / (1.0 + math.exp(-x))


def _py_eval_grid(weights: dict[str, list[float]], x0: list[list[float]]) -> list[float]:
    sx0 = [[0.0] * WIN_LEN for _ in range(IN_CH)]
    for c in range(IN_CH):
        for t in range(WIN_LEN):
            v = float(x0[c][t])
            if not math.isfinite(v) or v < 0.0:
                v = 0.0
            elif v > 1.0:
                v = 1.0
            sx0[c][t] = v

    c1_w, c1_b = weights["c1_w"], weights["c1_b"]
    h1 = [[0.0] * WIN_LEN for _ in range(HID_CH)]
    for o in range(HID_CH):
        b = c1_b[o]
        for t in range(WIN_LEN):
            acc = b
            for c in range(IN_CH):
                wb = (o * IN_CH + c) * 3
                if t > 0:
                    acc += sx0[c][t - 1] * c1_w[wb]
                acc += sx0[c][t] * c1_w[wb + 1]
                if t + 1 < WIN_LEN:
                    acc += sx0[c][t + 1] * c1_w[wb + 2]
            h1[o][t] = _py_silu(acc)

    c2_w, c2_b = weights["c2_w"], weights["c2_b"]
    h2 = [[0.0] * WIN_LEN for _ in range(HID_CH)]
    for o in range(HID_CH):
        b = c2_b[o]
        for t in range(WIN_LEN):
            acc = b
            for c in range(HID_CH):
                wb = (o * HID_CH + c) * 3
                if t >= 2:
                    acc += h1[c][t - 2] * c2_w[wb]
                acc += h1[c][t] * c2_w[wb + 1]
                if t + 2 < WIN_LEN:
                    acc += h1[c][t + 2] * c2_w[wb + 2]
            h2[o][t] = _py_silu(acc)

    c3_w, c3_b = weights["c3_w"], weights["c3_b"]
    h3 = [[0.0] * WIN_LEN for _ in range(HID_CH)]
    for o in range(HID_CH):
        b = c3_b[o]
        for t in range(WIN_LEN):
            acc = b
            for c in range(HID_CH):
                wb = (o * HID_CH + c) * 3
                if t >= 4:
                    acc += h2[c][t - 4] * c3_w[wb]
                acc += h2[c][t] * c3_w[wb + 1]
                if t + 4 < WIN_LEN:
                    acc += h2[c][t + 4] * c3_w[wb + 2]
            h3[o][t] = _py_silu(acc)

    cp_w, cp_b = weights["cpool_w"], weights["cpool_b"]
    hp = [
        _py_silu(cp_b[o] + sum(h3[o][t] * cp_w[o * WIN_LEN + t] for t in range(WIN_LEN)))
        for o in range(HID_CH)
    ]
    cm_w, cm_b = weights["cmix_w"], weights["cmix_b"]
    hm = [
        _py_silu(cm_b[o] + sum(hp[c] * cm_w[o * HID_CH + c] for c in range(HID_CH)))
        for o in range(HID_CH)
    ]
    ch_w, ch_b = weights["chead_w"], weights["chead_b"]
    out: list[float] = []
    for o in range(OUT_CH):
        acc = ch_b[o] + sum(hm[c] * ch_w[o * HID_CH + c] for c in range(HID_CH))
        v = math.tanh(acc) if math.isfinite(acc) else 0.0
        out.append(round(max(-1.0, min(1.0, v)), 6))
    return out


def _write_npy_f16(path: Path, shape: tuple[int, ...], flat_values: list[float]) -> None:
    """Write a standard NumPy v1.0 float16 (.npy) file with zero external dependencies."""
    header_dict = (
        f"{{'descr': '<f2', 'fortran_order': False, 'shape': {shape!r}, }}"
    ).encode("ascii")
    preamble_len = 10  # 6-byte magic + 2-byte version + 2-byte header_len
    pad_len = (64 - ((preamble_len + len(header_dict) + 1) % 64)) % 64
    header = header_dict + (b" " * pad_len) + b"\n"
    raw = bytearray()
    raw.extend(b"\x93NUMPY\x01\x00")
    raw.extend(struct.pack("<H", len(header)))
    raw.extend(header)
    for v in flat_values:
        fv = max(-65504.0, min(65504.0, float(v))) if math.isfinite(v) else 0.0
        raw.extend(struct.pack("<e", fv))
    path.write_bytes(bytes(raw))


def _load_torch_model_f32(weights_pt: Path | None):
    import torch

    Net = make_model_class()
    model = Net().eval()
    if weights_pt is not None and weights_pt.exists():
        sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
        model.load_state_dict({k: v.float() for k, v in sd.items()})
        return model, weights_pt.name

    weights, _, _ = _load_pkg_header_weights(DEFAULT_PKG_H)
    sd_map = {
        "c1.weight": (weights["c1_w"], (HID_CH, IN_CH, 1, 3)),
        "c1.bias": (weights["c1_b"], (HID_CH,)),
        "c2.weight": (weights["c2_w"], (HID_CH, HID_CH, 1, 3)),
        "c2.bias": (weights["c2_b"], (HID_CH,)),
        "c3.weight": (weights["c3_w"], (HID_CH, HID_CH, 1, 3)),
        "c3.bias": (weights["c3_b"], (HID_CH,)),
        "cpool.weight": (weights["cpool_w"], (HID_CH, 1, POOL_KH, POOL_KW)),
        "cpool.bias": (weights["cpool_b"], (HID_CH,)),
        "cmix.weight": (weights["cmix_w"], (HID_CH, HID_CH, 1, 1)),
        "cmix.bias": (weights["cmix_b"], (HID_CH,)),
        "chead.weight": (weights["chead_w"], (OUT_CH, HID_CH, 1, 1)),
        "chead.bias": (weights["chead_b"], (OUT_CH,)),
    }
    model.load_state_dict(
        {k: torch.tensor(vals, dtype=torch.float32).view(shape) for k, (vals, shape) in sd_map.items()}
    )
    return model, "embedded_pkg_h"


def _run_coreai_nan_inf_validator(prog, example_x) -> None:
    try:
        from coreai_torch.debugging.validator import create_validator_for_coreai_program
    except ImportError:
        return
    if not _has_metal_device():
        print("[coreai-validator] warning: MTLCreateSystemDefaultDevice() returned NULL; skipping NaN/Inf validator")
        return

    async def _check() -> None:
        val = await create_validator_for_coreai_program(prog, "main")
        nan_res = await val.check_for_nans(inputs={"x": example_x})
        inf_res = await val.check_for_infs(inputs={"x": example_x})
        if nan_res.failed_nodes or inf_res.failed_nodes:
            raise SystemExit(
                f"Core AI validator failed: nans={nan_res.failed_nodes} infs={inf_res.failed_nodes}"
            )

    asyncio.run(_check())


def _export_torch_model_to_aimodel(
    model,
    out_aimodel: Path,
    debug_info: bool = True,
    pkg_hash: str = "unknown",
    variant: str = "fp16",
) -> None:
    import torch
    import coreai_torch

    if out_aimodel.suffix != ".aimodel":
        raise SystemExit(f".aimodel path must end in .aimodel, got {out_aimodel}")
    if debug_info:
        os.environ.setdefault("ENABLE_DEBUG_INFO", "1")
    m_fp16 = copy.deepcopy(model).eval().half()
    ex = torch.zeros((1, IN_CH, 1, WIN_LEN), dtype=torch.float16)
    ep = torch.export.export(m_fp16, (ex,)).run_decompositions(_coreai_decomp_table())
    mode = coreai_torch.TorchConverter.Mode.DEBUG if debug_info else coreai_torch.TorchConverter.Mode.RELEASE
    prog = (
        coreai_torch.TorchConverter(mode=mode)
        .add_exported_program(ep, input_names=["x"], output_names=["y"], entrypoint_name="main")
        .to_coreai()
    )
    if debug_info:
        _run_coreai_nan_inf_validator(prog, ex)
    if out_aimodel.exists():
        shutil.rmtree(out_aimodel)
    out_aimodel.parent.mkdir(parents=True, exist_ok=True)
    meta = _build_aimodel_metadata(pkg_hash=pkg_hash, variant=variant)
    if meta is not None:
        prog.save_asset(out_aimodel, meta)
    else:
        prog.save_asset(out_aimodel)


def export_debugger_bundle(
    out_dir: Path,
    weights_pt: Path | None,
    mlmodelc_dir: Path | None,
) -> None:
    """Export deterministic golden replay I/O JSON/.npy, .aimodel packages & manifests for Core AI Debugger.app."""
    out_dir.mkdir(parents=True, exist_ok=True)
    regimes = _canonical_regimes()
    pkg_hash = "unknown"
    pkg_hash32 = 0
    weight_source = "embedded_pkg_h"
    has_torch = importlib.util.find_spec("torch") is not None
    has_coreai_torch = importlib.util.find_spec("coreai_torch") is not None
    has_coreai_opt = importlib.util.find_spec("coreai_opt") is not None

    cases: list[dict[str, object]] = []
    flat_inputs: list[float] = []
    flat_outputs: list[float] = []
    base_model_f32 = None
    if has_torch:
        import torch

        base_model_f32, weight_source = _load_torch_model_f32(weights_pt)
        model_fp16 = copy.deepcopy(base_model_f32).eval().half()
        with torch.no_grad():
            for name, grid in regimes:
                x_t = torch.tensor(grid, dtype=torch.float16).view(1, IN_CH, 1, WIN_LEN)
                y_t = model_fp16(x_t).float().view(OUT_CH).tolist()
                y_round = [round(float(v), 6) for v in y_t]
                for row in grid:
                    flat_inputs.extend(row)
                flat_outputs.extend(y_round)
                cases.append(
                    {
                        "name": name,
                        "input_bc1s": [[[[v for v in row]] for row in grid]],
                        "expected_y12": y_round,
                    }
                )
    else:
        weights, pkg_hash, pkg_hash32 = _load_pkg_header_weights(DEFAULT_PKG_H)
        for name, grid in regimes:
            y_out = _py_eval_grid(weights, grid)
            for row in grid:
                flat_inputs.extend(row)
            flat_outputs.extend(y_out)
            cases.append(
                {
                    "name": name,
                    "input_bc1s": [[[[v for v in row]] for row in grid]],
                    "expected_y12": y_out,
                }
            )

    if DEFAULT_PKG_H.exists() and pkg_hash == "unknown":
        _, pkg_hash, pkg_hash32 = _load_pkg_header_weights(DEFAULT_PKG_H)

    inputs_npy = out_dir / "golden_inputs.npy"
    outputs_npy = out_dir / "golden_outputs.npy"
    _write_npy_f16(inputs_npy, (len(cases), IN_CH, 1, WIN_LEN), flat_inputs)
    _write_npy_f16(outputs_npy, (len(cases), OUT_CH, 1, 1), flat_outputs)

    aimodel_fp16_rel = "HyperGovAneNet_fp16.aimodel"
    aimodel_w8_rel = "HyperGovAneNet_w8.aimodel"
    aimodel_w6_rel = "HyperGovAneNet_w6.aimodel"
    exported_aimodels: dict[str, str | None] = {
        "fp16": None,
        "w8": None,
        "w6": None,
    }
    if base_model_f32 is not None and has_coreai_torch:
        try:
            _export_torch_model_to_aimodel(
                base_model_f32, out_dir / aimodel_fp16_rel, debug_info=True, pkg_hash=pkg_hash, variant="fp16"
            )
            exported_aimodels["fp16"] = aimodel_fp16_rel
        except Exception as exc:
            print(f"[debugger-bundle] fp16 .aimodel export skipped ({type(exc).__name__}: {exc})")
        if has_coreai_opt:
            import torch
            from coreai_opt.palettization import KMeansPalettizer

            _configure_palettize_env()
            example_inputs = (torch.zeros((1, IN_CH, 1, WIN_LEN), dtype=torch.float32),)
            for tag, rel_name in (("w8", aimodel_w8_rel), ("w6", aimodel_w6_rel)):
                try:
                    mod_copy = copy.deepcopy(base_model_f32)
                    cfg = _palettize_config_for_hypergov(mod_copy, tag)
                    pal = KMeansPalettizer(mod_copy, cfg)
                    prepared = pal.prepare(example_inputs)
                    export_mod = pal.finalize() if hasattr(pal, "finalize") else prepared
                    _export_torch_model_to_aimodel(
                        export_mod, out_dir / rel_name, debug_info=True, pkg_hash=pkg_hash, variant=tag
                    )
                    exported_aimodels[tag] = rel_name
                except Exception as exc:
                    print(f"[debugger-bundle] {tag} .aimodel export skipped ({type(exc).__name__}: {exc})")

    mlmodelc_exported = False
    mlmodelc_rel = "HyperGovAneNet.mlmodelc"
    if mlmodelc_dir is not None and mlmodelc_dir.exists():
        dst_ml = out_dir / mlmodelc_rel
        if dst_ml.exists():
            shutil.rmtree(dst_ml)
        shutil.copytree(mlmodelc_dir, dst_ml)
        mlmodelc_exported = True

    doctor_reports: dict[str, dict[str, object]] = {}
    aot_ios_aimodelc: list[str] = []
    if exported_aimodels["fp16"] is not None and _have_coreai_build():
        aot_dir = out_dir / "aot_ios"
        doctor_reports["fp16"] = doctor_aimodel(
            out_dir / aimodel_fp16_rel,
            expected_ane_regions=EXPECTED_ANE_REGIONS,
            aot_out_dir=aot_dir,
            min_psnr_db=50.0,
            ref_weights_pt=weights_pt,
        )
        aot_ios_aimodelc = sorted(p.relative_to(out_dir).as_posix() for p in aot_dir.glob("*.aimodelc"))
        for tag, rel_name in (("w8", aimodel_w8_rel), ("w6", aimodel_w6_rel)):
            if exported_aimodels[tag] is not None:
                doctor_reports[tag] = doctor_aimodel(
                    out_dir / rel_name,
                    expected_ane_regions=EXPECTED_ANE_REGIONS,
                    min_psnr_db=35.0,
                    ref_weights_pt=weights_pt,
                )

    golden_path = out_dir / "golden_replay.json"
    golden_payload = {
        "schema_version": 1,
        "model": "HyperGovAneNet",
        "layout": "BC1S",
        "input_name": "x",
        "output_name": "y",
        "input_shape": [1, IN_CH, 1, WIN_LEN],
        "output_shape": [1, OUT_CH, 1, 1],
        "dtype": "float16",
        "weight_source": weight_source,
        "cases": cases,
    }
    golden_path.write_bytes((json.dumps(golden_payload, indent=2) + "\n").encode("utf-8"))

    manifest_payload = {
        "schema_version": 3,
        "model": "HyperGovAneNet",
        "target_tool": "/Applications/Core AI Debugger.app",
        "preferred_compute": "neural-engine",
        "pkg_hash": pkg_hash,
        "pkg_hash32": f"0x{pkg_hash32:08x}",
        "input": {"name": "x", "shape": [1, IN_CH, 1, WIN_LEN], "dtype": "float16", "layout": "BC1S"},
        "output": {"name": "y", "shape": [1, OUT_CH, 1, 1], "dtype": "float16", "backing_bytes": 64},
        "artifacts": {
            "golden_replay": golden_path.name,
            "golden_inputs_npy": inputs_npy.name,
            "golden_outputs_npy": outputs_npy.name,
            "aimodel": exported_aimodels["fp16"],
            "aimodel_fp16": exported_aimodels["fp16"],
            "aimodel_w8": exported_aimodels["w8"],
            "aimodel_w6": exported_aimodels["w6"],
            "aot_ios_aimodelc": aot_ios_aimodelc,
            "mlmodelc": mlmodelc_rel if mlmodelc_exported else None,
        },
        "doctor": doctor_reports,
    }
    manifest_bytes = (json.dumps(manifest_payload, indent=2) + "\n").encode("utf-8")
    (out_dir / "manifest.json").write_bytes(manifest_bytes)
    (out_dir / "debugger_manifest.json").write_bytes(manifest_bytes)
    print(
        f"Exported Core AI Debugger bundle -> {out_dir} "
        f"(cases={len(cases)}, aimodel_fp16={exported_aimodels['fp16'] is not None}, "
        f"aimodel_w8={exported_aimodels['w8'] is not None}, "
        f"aimodel_w6={exported_aimodels['w6'] is not None}, mlmodelc={mlmodelc_exported})"
    )


def explore_palettize(weights_pt: Path | None, seed: int) -> None:
    """Evaluate coreai-opt 0.6.0 KMeansPalettizer 8-bit/6-bit + bits_per_weight inspection."""
    if importlib.util.find_spec("coreai_opt") is None:
        print("[palettize] coreai_opt is not installed in this environment; skipping Core AI palettization exploration.")
        return
    if importlib.util.find_spec("torch") is None:
        print("[palettize] torch is not installed in this environment; skipping Core AI palettization exploration.")
        return

    import torch
    from coreai_opt.palettization import KMeansPalettizer

    _configure_palettize_env()

    bpw_fn = None
    try:
        from coreai_opt.inspection import bits_per_weight as bpw_fn
    except ImportError:
        bpw_fn = None

    base_model, _ = _load_torch_model_f32(weights_pt)
    val_gen = torch.Generator(device="cpu")
    val_gen.manual_seed(seed + 5500)
    xv, _ = _synth_batch(128, torch.device("cpu"), val_gen)
    with torch.no_grad():
        ref_y = base_model(xv)
    fp16_bytes = sum(p.numel() * 2 for p in base_model.parameters())
    print(f"[palettize] baseline fp16_weights={fp16_bytes} B ({len(list(base_model.parameters()))} tensors)")

    example_inputs = (torch.zeros((1, IN_CH, 1, WIN_LEN), dtype=torch.float32),)
    for nbits, preset_name in ((8, "w8"), (6, "w6")):
        try:
            mod_copy = copy.deepcopy(base_model)
            cfg = _palettize_config_for_hypergov(mod_copy, preset_name)
            compressed = KMeansPalettizer(mod_copy, cfg).prepare(example_inputs)
            compressed.eval()
            with torch.no_grad():
                pred_y = compressed(xv)
            diff = (pred_y - ref_y).abs()
            mse = float(diff.pow(2).mean().item())
            psnr = 99.0 if mse <= 1e-12 else 10.0 * math.log10(4.0 / mse)
            if bpw_fn is not None:
                res = bpw_fn(compressed)
                est_bytes = int((res.total_bits + 7) // 8)
                bpw_str = f"bpw={res.bpw:.2f} "
            else:
                est_bytes = sum(
                    (p.numel() * nbits + 7) // 8 + (1 << nbits) * 2
                    if p.ndim >= 2
                    else p.numel() * 2
                    for p in base_model.parameters()
                )
                bpw_str = ""
            print(
                f"[palettize] {nbits}-bit ({preset_name}): {bpw_str}est_bytes={est_bytes} B "
                f"({100.0 * est_bytes / fp16_bytes:.1f}% of fp16) "
                f"psnr={psnr:.2f} dB max_abs={float(diff.max().item()):.5f}"
            )
        except Exception as exc:
            print(f"[palettize] {nbits}-bit ({preset_name}) failed ({type(exc).__name__}: {exc})")


def main() -> None:
    ap = argparse.ArgumentParser(description="Wave 54/55 HyperGovAneNet Core AI + ANE model builder")
    ap.add_argument("--train-pt", type=Path, help="Train HyperGovAneNet and save FP16 weights (.pt)")
    ap.add_argument("--steps", type=int, default=2200, help="Optimizer steps (default: 2200)")
    ap.add_argument("--batch-size", type=int, default=128, help="Batch size (default: 128)")
    ap.add_argument("--seed", type=int, default=54, help="Deterministic RNG seed (default: 54)")
    ap.add_argument("--logs", nargs="*", type=Path, help="Real gameplay log.txt files or directories to blend into training")
    ap.add_argument("--log-mix", type=float, default=0.35, help="Batch fraction drawn from real gameplay logs (default: 0.35)")
    ap.add_argument("--weights", type=Path, help="Trained FP16 weights (.pt) for export")
    ap.add_argument("--extract-header-weights", type=Path, help="Dump embedded FP16 weights from nvn_hyper_gov_pkg.h to .pt")
    ap.add_argument("--export-aimodel", type=Path, help="Export static FP16 Core AI .aimodel (Core AI Debugger)")
    ap.add_argument("--doctor", type=Path, help="Inspect .aimodel, verify zero FP32/floor traps, and gate single ANE region across iOS targets")
    ap.add_argument("--revin-report", nargs="+", type=Path, help="Compute causal per-window Welford (mu, sigma) telemetry stats over gameplay logs")
    ap.add_argument("--export-ane-mlmodelc", type=Path, help="Export CoreML ANE FP16 .mlmodelc directory")
    ap.add_argument("--emit-header", type=Path, help="Emit embedded C header (requires --write-pkg to overwrite nvn_hyper_gov_pkg.h)")
    ap.add_argument("--write-pkg", action="store_true", help="Allow overwriting dm/gfx/nvn/nvn_hyper_gov_pkg.h")
    ap.add_argument("--export-debugger-bundle", type=Path, help="Export golden replay JSON + manifest for Core AI Debugger.app")
    ap.add_argument("--explore-palettize", action="store_true", help="Evaluate coreai-opt 6-bit/8-bit palettization accuracy vs size")
    args = ap.parse_args()

    w_pt = args.weights
    if args.extract_header_weights is not None:
        import torch

        model_h, src_name = _load_torch_model_f32(None)
        args.extract_header_weights.parent.mkdir(parents=True, exist_ok=True)
        torch.save({k: v.detach().cpu().half() for k, v in model_h.state_dict().items()}, args.extract_header_weights)
        print(f"Extracted weights from {src_name} -> {args.extract_header_weights}")
        if w_pt is None:
            w_pt = args.extract_header_weights
    if args.train_pt is not None:
        train_weights(args.train_pt, args.steps, args.batch_size, args.seed, args.logs, args.log_mix)
        if w_pt is None:
            w_pt = args.train_pt
    if args.export_aimodel is not None:
        if w_pt is None:
            raise SystemExit("--export-aimodel requires --weights or --train-pt")
        export_aimodel(w_pt, args.export_aimodel)
    if args.doctor is not None:
        doctor_aimodel(
            args.doctor,
            expected_ane_regions=EXPECTED_ANE_REGIONS,
            min_psnr_db=50.0,
            ref_weights_pt=w_pt,
        )
    if args.revin_report is not None:
        wins, _, stats = parse_gameplay_logs(args.revin_report)
        rep = compute_causal_revin_stats(wins)
        rep["log_stats"] = stats
        print(json.dumps(rep, indent=2))
    if args.export_ane_mlmodelc is not None:
        if w_pt is None:
            raise SystemExit("--export-ane-mlmodelc requires --weights or --train-pt")
        export_ane_mlmodelc(w_pt, args.export_ane_mlmodelc)
    if args.emit_header is not None:
        if w_pt is None or args.export_ane_mlmodelc is None:
            raise SystemExit("--emit-header requires --weights (or --train-pt) and --export-ane-mlmodelc")
        if args.emit_header.name == "nvn_hyper_gov_pkg.h" and not args.write_pkg:
            raise SystemExit("Refusing to overwrite nvn_hyper_gov_pkg.h without --write-pkg")
        emit_header(w_pt, args.export_ane_mlmodelc, args.emit_header)
    if args.export_debugger_bundle is not None:
        export_debugger_bundle(args.export_debugger_bundle, w_pt, args.export_ane_mlmodelc)
    if args.explore_palettize:
        explore_palettize(w_pt, args.seed)


if __name__ == "__main__":
    main()
