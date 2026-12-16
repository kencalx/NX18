#!/usr/bin/env python3
# pyright: reportMissingImports=false
from __future__ import annotations
"""Train, export, inspect, and embed the Wave 54 Core AI / ANE Hyper-Governor network (HyperGovAneNet).

Pipeline:
  1. Train HyperGovAneNet (BC1S static FP16 [1, 16, 1, 16] -> [1, 12, 1, 1] temporal Conv2d encoder)
     deterministically on MPS, CUDA, or CPU:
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
import hashlib
import math
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

IN_CH = 16
HID_CH = 32
WIN_LEN = 16
OUT_CH = 12


def make_model_class():
    import torch
    import torch.nn as nn

    class HyperGovAneNet(nn.Module):
        """ANE-native BC1S [1, 16, 1, 16] -> [1, 12, 1, 1] pure-Conv2d temporal governor backbone."""

        def __init__(self) -> None:
            super().__init__()
            self.c1 = nn.Conv2d(IN_CH, HID_CH, kernel_size=(1, 3), padding=(0, 1))
            self.c2 = nn.Conv2d(HID_CH, HID_CH, kernel_size=(1, 3), dilation=(1, 2), padding=(0, 2))
            self.c3 = nn.Conv2d(HID_CH, HID_CH, kernel_size=(1, 3), dilation=(1, 4), padding=(0, 4))
            self.cpool = nn.Conv2d(HID_CH, HID_CH, kernel_size=(1, WIN_LEN), groups=HID_CH, padding=0)
            self.cmix = nn.Conv2d(HID_CH, HID_CH, kernel_size=(1, 1), padding=0)
            self.chead = nn.Conv2d(HID_CH, OUT_CH, kernel_size=(1, 1), padding=0)
            self.act = nn.SiLU()

        def forward(self, x: torch.Tensor) -> torch.Tensor:
            h = self.act(self.c1(x))
            h = self.act(self.c2(h))
            h = self.act(self.c3(h))
            h = self.act(self.cpool(h))
            h = self.act(self.cmix(h))
            return torch.tanh(self.chead(h))

    return HyperGovAneNet


def _synth_batch(batch_size: int, device, gen):
    """Generate realistic 16-step (4.0 s @ 250 ms) A20 Pro physical telemetry trajectories + optimal targets."""
    import torch

    x = torch.zeros((batch_size, IN_CH, 1, WIN_LEN), dtype=torch.float32, device=device)
    y = torch.zeros((batch_size, OUT_CH, 1, 1), dtype=torch.float32, device=device)

    t_lin = torch.linspace(0.0, 1.0, WIN_LEN, device=device).view(1, WIN_LEN)
    regimes = torch.randint(0, 8, (batch_size,), generator=gen, device=device)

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
    mode_fl = ru(0.0, 0.5, batch_size).expand(-1, WIN_LEN).clone()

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

    # Regime 2: Cool CPU-bound city burst (moderate GPU, RT overruns, zero demotions)
    m = regimes == 2
    if m.any():
        k = int(m.sum().item())
        gpu_busy[m] = ru(0.38, 0.58, k) + 0.04 * t_lin
        pclk_rat[m] = ru(0.86, 0.98, k).expand(-1, WIN_LEN)
        cpu_starve[m] = ru(0.12, 0.35, k) + 0.08 * t_lin
        rt_over[m] = ru(0.35, 0.95, k) * (t_lin > 0.35).float()
        wg_late[m] = ru(0.10, 0.40, k) * (t_lin > 0.45).float()
        fps_rat[m] = ru(0.74, 0.82, k).expand(-1, WIN_LEN)
        margin[m] = ru(0.34, 0.50, k).expand(-1, WIN_LEN)
        watts[m] = ru(0.42, 0.60, k).expand(-1, WIN_LEN)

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
        mode_fl[m] = ru(0.50, 0.60, k).expand(-1, WIN_LEN)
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

    # Analytical physics-grounded oracle labels (z[0..7] + u_base[0..3]) from recent & trend window
    g_now = x[:, 0, 0, -4:].mean(dim=1)
    g_tr = x[:, 0, 0, -4:].mean(dim=1) - x[:, 0, 0, :4].mean(dim=1)
    dvfs_now = x[:, 1, 0, -4:].mean(dim=1)
    pclk_now = x[:, 2, 0, -4:].mean(dim=1)
    pclk_drop = torch.clamp(x[:, 2, 0, :4].mean(dim=1) - pclk_now, 0.0, 1.0)
    starve_now = x[:, 3, 0, -4:].mean(dim=1)
    w_now = x[:, 4, 0, -4:].mean(dim=1)
    w_tr = torch.clamp(x[:, 4, 0, -4:].mean(dim=1) - x[:, 4, 0, :4].mean(dim=1), 0.0, 1.0)
    th_now = x[:, 5, 0, -4:].mean(dim=1)
    fps_now = x[:, 6, 0, -4:].mean(dim=1)
    marg_now = x[:, 7, 0, -4:].mean(dim=1)
    rt_now = x[:, 8, 0, -4:].mean(dim=1)
    dem_now = x[:, 9, 0, -4:].max(dim=1).values
    wg_now = x[:, 10, 0, -4:].mean(dim=1)
    mp_now = x[:, 11, 0, -4:].mean(dim=1)
    ms_now = torch.clamp((x[:, 12, 0, -4:].mean(dim=1) - 0.5) * 2.0, 0.0, 1.0)
    fgm_now = x[:, 13, 0, -4:].mean(dim=1)
    sc_now = x[:, 14, 0, -4:].mean(dim=1)
    fg120_now = (x[:, 15, 0, -4:].mean(dim=1) >= 0.45).float()

    # z[0..7] supervised regime latent coordinates in [-1, +1]
    z0_th_risk = torch.tanh(2.2 * (th_now + 0.85 * pclk_drop + 0.6 * w_tr + 0.5 * dvfs_now) - 0.8)
    z1_gpu_sat = torch.tanh(2.4 * (g_now + 0.35 * g_tr - 0.62))
    z2_cpu_rt = torch.tanh(2.5 * (rt_now + 0.7 * starve_now + 0.6 * wg_now - 0.25))
    z3_mem_urg = torch.tanh(2.6 * (mp_now + 0.65 * ms_now - 0.42))
    z4_tight120 = torch.tanh(2.6 * (fg120_now * (0.65 - marg_now) + 0.5 * fgm_now + 0.4 * torch.clamp(0.42 - marg_now, 0.0, 1.0) - 0.12))
    z5_cool_ok = torch.tanh(3.0 * ((1.0 - th_now) * pclk_now * torch.clamp(marg_now - 0.50, 0.0, 0.5) * 2.5 - 0.35))
    z6_ane_cont = torch.tanh(2.8 * (fgm_now + 0.45 * mp_now - 0.20))
    z7_dem_sev = torch.tanh(3.2 * (dem_now + 0.8 * torch.clamp(0.65 - pclk_now, 0.0, 1.0) - 0.20))

    # u_base[0]: DRS target delta in [-1, +1] (-1 => pre-cool -130 pm, +1 => crispness +70 pm)
    cool_boost = (
        (th_now < 0.10).float()
        * (pclk_now > 0.88).float()
        * (marg_now > 0.62).float()
        * (fps_now > 0.82).float()
        * (1.0 - sc_now)
        * 0.85
    )
    precool_cut = torch.clamp(
        0.95 * th_now + 1.35 * pclk_drop + 0.75 * dvfs_droop[:, -4:].mean(dim=1) + 0.65 * w_tr + 0.60 * torch.clamp(g_now - 0.78, 0.0, 1.0),
        0.0,
        1.0,
    )
    u0_drs = torch.clamp(cool_boost - precool_cut, -0.95, 0.90)

    # u_base[1]: CLPC 2-P-core RT budget delta in [-1, +1] (+1 => boost cool burst, -1 => relieve demotion/droop)
    rt_boost = (
        (th_now < 0.12).float()
        * (pclk_now > 0.82).float()
        * (dem_now < 0.15).float()
        * torch.clamp(0.95 * rt_now + 0.55 * starve_now + 0.45 * wg_now, 0.0, 0.90)
    )
    rt_cut = torch.clamp(0.95 * dem_now + 0.85 * th_now + 1.10 * torch.clamp(0.68 - pclk_now, 0.0, 1.0), 0.0, 0.95)
    u1_rt = torch.clamp(rt_boost - rt_cut, -0.95, 0.90)

    # u_base[2]: CPU spin/poll/rescue austerity in [-1, +1] (+1 => zero-spin idle/power save, -1 => cool straggler rescue)
    cpu_save = torch.clamp(
        0.95 * th_now + 1.15 * pclk_drop + 0.75 * dem_now + 0.65 * torch.clamp(w_now - 0.55, 0.0, 1.0) + 0.45 * dvfs_now,
        0.0,
        0.95,
    )
    cpu_help = (
        (th_now < 0.10).float()
        * (pclk_now > 0.85).float()
        * (dem_now < 0.10).float()
        * torch.clamp(0.85 * rt_now + 0.75 * wg_now, 0.0, 0.80)
    )
    u2_cpu = torch.clamp(cpu_save - cpu_help, -0.85, 0.95)

    # u_base[3]: GPU->ANE rail offload & proactive memory trim urgency in [-1, +1]
    offload_urg = torch.clamp(
        0.80 * torch.clamp((g_now - 0.65) / 0.30, 0.0, 1.0)
        + 0.75 * th_now
        + 0.80 * torch.clamp((mp_now - 0.40) / 0.50, 0.0, 1.0)
        + 0.65 * ms_now
        + 0.70 * torch.clamp(0.45 - marg_now, 0.0, 1.0)
        + 0.45 * fgm_now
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
    return x, y


def train_weights(out_pt: Path, steps: int, batch_size: int, seed: int) -> None:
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

    last_loss = 0.0
    for step in range(1, steps + 1):
        x, y = _synth_batch(batch_size, device, gen)
        pred = model(x)
        # Weight u_base[8..11] 2x so control proposals stay extra crisp
        w = torch.tensor([1.0] * 8 + [2.0] * 4, device=device).view(1, OUT_CH, 1, 1)
        loss = (F.smooth_l1_loss(pred, y, beta=0.05, reduction="none") * w).mean()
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


def export_aimodel(weights_pt: Path, out_aimodel: Path) -> None:
    import torch
    import coreai_torch

    if out_aimodel.suffix != ".aimodel":
        raise SystemExit(f"--export-aimodel must end in .aimodel, got {out_aimodel}")
    Net = make_model_class()
    model = Net().eval()
    sd = torch.load(weights_pt, map_location="cpu", weights_only=True)
    model.load_state_dict({k: v.float() for k, v in sd.items()})
    model = model.eval().half()

    ex = torch.zeros((1, IN_CH, 1, WIN_LEN), dtype=torch.float16)
    # Static shape export (no dynamic_shapes) -> compiles to 1 single fused ANE region on iOS!
    ep = torch.export.export(model, (ex,)).run_decompositions(coreai_torch.get_decomp_table())
    prog = (
        coreai_torch.TorchConverter()
        .add_exported_program(ep, input_names=["x"], output_names=["y"], entrypoint_name="main")
        .to_coreai()
    )
    if out_aimodel.exists():
        shutil.rmtree(out_aimodel)
    out_aimodel.parent.mkdir(parents=True, exist_ok=True)
    prog.save_asset(out_aimodel)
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
        traced = torch.jit.trace(model, x_ex)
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
        ("cpool_w", sd["cpool.weight"]), # [32, 1, 1, 16]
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


def main() -> None:
    ap = argparse.ArgumentParser(description="Wave 54 HyperGovAneNet Core AI + ANE model builder")
    ap.add_argument("--train-pt", type=Path, help="Train HyperGovAneNet and save FP16 weights (.pt)")
    ap.add_argument("--steps", type=int, default=2200, help="Optimizer steps (default: 2200)")
    ap.add_argument("--batch-size", type=int, default=128, help="Batch size (default: 128)")
    ap.add_argument("--seed", type=int, default=54, help="Deterministic RNG seed (default: 54)")
    ap.add_argument("--weights", type=Path, help="Trained FP16 weights (.pt) for export")
    ap.add_argument("--export-aimodel", type=Path, help="Export static FP16 Core AI .aimodel (Core AI Debugger)")
    ap.add_argument("--export-ane-mlmodelc", type=Path, help="Export CoreML ANE FP16 .mlmodelc directory")
    ap.add_argument("--emit-header", type=Path, help="Emit dm/gfx/nvn/nvn_hyper_gov_pkg.h")
    args = ap.parse_args()

    w_pt = args.weights
    if args.train_pt is not None:
        train_weights(args.train_pt, args.steps, args.batch_size, args.seed)
        if w_pt is None:
            w_pt = args.train_pt
    if args.export_aimodel is not None:
        if w_pt is None:
            raise SystemExit("--export-aimodel requires --weights or --train-pt")
        export_aimodel(w_pt, args.export_aimodel)
    if args.export_ane_mlmodelc is not None:
        if w_pt is None:
            raise SystemExit("--export-ane-mlmodelc requires --weights or --train-pt")
        export_ane_mlmodelc(w_pt, args.export_ane_mlmodelc)
    if args.emit_header is not None:
        if w_pt is None or args.export_ane_mlmodelc is None:
            raise SystemExit("--emit-header requires --weights (or --train-pt) and --export-ane-mlmodelc")
        emit_header(w_pt, args.export_ane_mlmodelc, args.emit_header)


if __name__ == "__main__":
    main()
