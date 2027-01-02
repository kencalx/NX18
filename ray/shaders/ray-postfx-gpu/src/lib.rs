//! Rust-GPU (SPIR-V) fullscreen video post-processing shaders for NX18 Ray.
//!
//! Compiled offline via `cargo-gpu` -> SPIR-V (`ray_postfx.spv`) -> `spirv-cross` into:
//! - Desktop OpenGL 3.3 Core (`ray_postfx_gl330.{vert,frag}`) for Windows/Linux `ray-desktop`
//! - OpenGL ES 3.00 (`ray_postfx_gles300.{vert,frag}`) for EGL/Wayland/Android
//! - Metal MSL (`ray_postfx.metal`) for Apple platforms
//!
//! Mode values (`params.p0.x`):
//!   0 = Off (passthrough)
//!   1 = CAS Sharpen (AMD FidelityFX-style contrast-adaptive sharpening)
//!   2 = CRT Scanlines (scanlines + aperture-grille phosphor triad + subtle halation)
//!   3 = Perceptual Vibrance (skin-tone and saturation-guarded color lift)
//!   4 = Edge-Preserving Deband (4-tap IGN gradient smoothing + triangular dither)
//!   5 = Cinema Warm (filmic S-curve + cool/warm split-tone + soft vignette)
//!   6 = Qualcomm SGSR v1 (edge-directed directional 4-tap + cross sharpening)
//!   7 = 5-Tap Catmull-Rom (optimized Jimenez/FilmicWorlds bicubic with anti-ringing)
//!   8 = AMD FSR 1.0 (single-pass EASU edge-adaptive Lanczos2 + RCAS sharpening)
//!   9 = SameBoy OmniScale (pixel-art opt-in 3x3 edge-aware pattern upscaler)

#![cfg_attr(target_arch = "spirv", no_std)]

use spirv_std::glam::{vec2, vec3, vec4, Vec2, Vec3, Vec4};
use spirv_std::image::{Image, SampledImage};
#[cfg(target_arch = "spirv")]
use spirv_std::num_traits::Float;
use spirv_std::spirv;

pub type Texture2D = Image!(2D, type=f32, sampled);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct PostFxParams {
    /// x = mode (0..9), y = frame_idx, z = strength (0..1), w = oversample_alpha (0..0.5)
    pub p0: Vec4,
    /// x = 1/src_width, y = 1/src_height, z = out_width_px, w = out_height_px
    pub p1: Vec4,
}

#[inline]
fn clamp01(x: f32) -> f32 {
    x.clamp(0.0, 1.0)
}

#[inline]
fn clamp01_v3(v: Vec3) -> Vec3 {
    vec3(clamp01(v.x), clamp01(v.y), clamp01(v.z))
}

#[inline]
fn smoothstep(edge0: f32, edge1: f32, x: f32) -> f32 {
    let t = clamp01((x - edge0) / (edge1 - edge0));
    t * t * (3.0 - 2.0 * t)
}

#[inline]
fn fract(x: f32) -> f32 {
    x - x.floor()
}

#[inline]
fn ign(p: Vec2) -> f32 {
    fract(52.9829189 * fract(p.dot(vec2(0.06711056, 0.00583715))))
}

/// Contrast-adaptive sharpening (5-tap cross kernel).
#[inline]
pub fn apply_cas_sharpen(e: Vec3, b: Vec3, d: Vec3, f: Vec3, h: Vec3, strength: f32) -> Vec3 {
    let mn4 = b.min(d).min(f.min(h));
    let mx4 = b.max(d).max(f.max(h));
    let hit_min = mn4.min(e) / (mx4 * 4.0 + Vec3::splat(1e-5));
    let hit_max = (Vec3::ONE - mx4.max(e)) / (mn4 * 4.0 - Vec3::splat(4.0 + 1e-5));
    let lobe3 = (-hit_min).max(hit_max);
    let max_lobe = lobe3.x.max(lobe3.y.max(lobe3.z)).min(0.0);
    let lobe = max_lobe.max(-0.1875) * (0.65 * clamp01(strength));
    let inv_den = 1.0 / (4.0 * lobe + 1.0);
    clamp01_v3(((b + d + f + h) * lobe + e) * inv_den)
}

/// CRT aperture-grille scanlines + subtle horizontal phosphor halation.
#[inline]
pub fn apply_crt_scanlines(center: Vec3, left_s: Vec3, right_s: Vec3, uv: Vec2, out_size: Vec2) -> Vec3 {
    let col = center * 0.84 + (left_s + right_s) * 0.08;
    let luma = col.dot(vec3(0.2126, 0.7152, 0.0722));
    let scan_y = uv.y * out_size.y.max(240.0) * 0.5 * core::f32::consts::PI;
    let scan_wave = 0.5 + 0.5 * (scan_y * 2.0).cos();
    let scan_depth = 0.28 + (0.10 - 0.28) * clamp01(luma);
    let scan = 1.0 - scan_depth * (1.0 - scan_wave);

    let px = (uv.x * out_size.x.max(320.0)).floor();
    let triad = fract(px / 3.0);
    let mask = if triad < 0.333 {
        vec3(1.06, 0.96, 0.96)
    } else if triad < 0.666 {
        vec3(0.96, 1.06, 0.96)
    } else {
        vec3(0.96, 0.96, 1.06)
    };
    clamp01_v3(col * scan * mask * 1.08)
}

/// Skin-tone and saturation-guarded perceptual vibrance.
#[inline]
pub fn apply_vibrance(c: Vec3) -> Vec3 {
    let luma = c.dot(vec3(0.2126, 0.7152, 0.0722));
    let max_c = c.x.max(c.y.max(c.z));
    let min_c = c.x.min(c.y.min(c.z));
    let sat = max_c - min_c;
    let skin_guard = clamp01((c.x - c.y) * 2.5) * clamp01((c.y - c.z) * 2.5);
    let boost = 0.28 * (1.0 - sat) * (1.0 - 0.55 * skin_guard);
    clamp01_v3(Vec3::splat(luma).lerp(c, 1.0 + boost))
}

/// Edge-preserving 4-tap deband with triangular IGN dither.
#[inline]
pub fn apply_deband(orig: Vec3, s0: Vec3, s1: Vec3, s2: Vec3, s3: Vec3, px: Vec2) -> Vec3 {
    let avg = (s0 + s1 + s2 + s3) * 0.25;
    let d0 = (s0 - orig).abs();
    let d1 = (s1 - orig).abs();
    let d2 = (s2 - orig).abs();
    let d3 = (s3 - orig).abs();
    let max_d = d0.max(d1).max(d2.max(d3));
    let edge_d = max_d.x.max(max_d.y.max(max_d.z));
    let w = 1.0 - smoothstep(0.012, 0.024, edge_d);
    let smoothed = orig.lerp(avg, w * 0.85);
    let dither = (ign(px + vec2(5.5, 5.5)) - ign(px + vec2(19.3, 19.3))) * (0.75 / 255.0);
    clamp01_v3(smoothed + Vec3::splat(dither))
}

/// Filmic S-curve + cool shadow / warm highlight split tone + soft vignette.
#[inline]
pub fn apply_cinema_warm(c: Vec3, uv: Vec2) -> Vec3 {
    let scurve = c * c * (Vec3::splat(3.0) - c * 2.0);
    let mut graded = c.lerp(scurve, 0.22);
    let luma = graded.dot(vec3(0.2126, 0.7152, 0.0722));
    let tint = vec3(0.96, 0.99, 1.04).lerp(vec3(1.04, 1.01, 0.95), smoothstep(0.18, 0.82, luma));
    graded *= tint;
    let p = uv * 2.0 - Vec2::ONE;
    let vig = 1.0 - p.dot(p) * 0.09;
    clamp01_v3(graded * vig)
}

#[inline]
fn luma709(c: Vec3) -> f32 {
    c.dot(vec3(0.2126, 0.7152, 0.0722))
}

#[inline]
fn clamp_uv(uv: Vec2) -> Vec2 {
    vec2(clamp01(uv.x), clamp01(uv.y))
}

/// Qualcomm SGSR v1 edge-directed directional reconstruction + anti-ringing sharpen.
#[inline]
pub fn apply_sgsr1(
    orig: Vec3,
    c00: Vec3,
    c10: Vec3,
    c01: Vec3,
    c11: Vec3,
    n: Vec3,
    s: Vec3,
    w: Vec3,
    e: Vec3,
    f: Vec2,
    strength: f32,
) -> Vec3 {
    let l00 = luma709(c00);
    let l10 = luma709(c10);
    let l01 = luma709(c01);
    let l11 = luma709(c11);
    let ln = luma709(n);
    let ls = luma709(s);
    let lw = luma709(w);
    let le = luma709(e);

    // Subpixel-weighted directional edge anisotropy
    let gx = ((l10 - l00) + (l11 - l01)) * 0.5 + (le - lw) * 0.25;
    let gy = ((l01 - l00) + (l11 - l10)) * 0.5 + (ls - ln) * 0.25;
    let grad_mag = (gx * gx + gy * gy).sqrt();
    let edge_dir = if grad_mag > 1e-4 {
        vec2(gx / grad_mag, gy / grad_mag)
    } else {
        vec2(1.0, 0.0)
    };
    let aniso = clamp01(grad_mag * 3.5);
    let sharp = 0.5 + 1.35 * aniso;

    // 4-tap directional Lanczos-style kernel over the 2x2 neighborhood
    let d00 = vec2(-f.x, -f.y);
    let d10 = vec2(1.0 - f.x, -f.y);
    let d01 = vec2(-f.x, 1.0 - f.y);
    let d11 = vec2(1.0 - f.x, 1.0 - f.y);

    let wt = |d: Vec2| -> f32 {
        let across = d.dot(edge_dir) * sharp;
        let along = d.x * (-edge_dir.y) + d.y * edge_dir.x;
        let r2 = (across * across + along * along).min(1.0);
        let a = 1.0 - r2;
        a * a
    };

    let w00 = wt(d00);
    let w10 = wt(d10);
    let w01 = wt(d01);
    let w11 = wt(d11);
    let wsum = (w00 + w10 + w01 + w11).max(1e-5);
    let l_dir = (l00 * w00 + l10 * w10 + l01 * w01 + l11 * w11) / wsum;

    // Cross-neighborhood adaptive micro-sharpen, strictly clamped to avoid halos
    let l_orig = luma709(orig);
    let l_cross = (ln + ls + lw + le) * 0.25;
    let l_min = l00.min(l10).min(l01.min(l11)).min(l_orig);
    let l_max = l00.max(l10).max(l01.max(l11)).max(l_orig);
    let contrast = clamp01((l_max - l_min) * 3.0);
    let boost = (l_dir - l_cross) * (0.45 * clamp01(strength) * (1.0 - 0.35 * contrast));
    let l_out = (l_dir + boost).clamp(l_min, l_max);

    let delta = l_out - l_orig;
    let mn3 = c00.min(c10).min(c01.min(c11)).min(orig);
    let mx3 = c00.max(c10).max(c01.max(c11)).max(orig);
    clamp01_v3((orig + Vec3::splat(delta)).clamp(mn3, mx3))
}

/// 5-Tap Catmull-Rom bicubic weights and anti-ringing combine.
#[inline]
pub fn apply_catmull_rom5(
    s_top: Vec3,
    s_left: Vec3,
    s_mid: Vec3,
    s_right: Vec3,
    s_bot: Vec3,
    w0: Vec2,
    w12: Vec2,
    w3: Vec2,
) -> Vec3 {
    let wt = w12.x * w0.y;
    let wl = w0.x * w12.y;
    let wm = w12.x * w12.y;
    let wr = w3.x * w12.y;
    let wb = w12.x * w3.y;
    let wsum = (wt + wl + wm + wr + wb).max(1e-5);
    let res = (s_top * wt + s_left * wl + s_mid * wm + s_right * wr + s_bot * wb) / wsum;
    let mn = s_top.min(s_left).min(s_mid.min(s_right.min(s_bot)));
    let mx = s_top.max(s_left).max(s_mid.max(s_right.max(s_bot)));
    clamp01_v3(res.clamp(mn, mx))
}

/// AMD FSR 1.0 EASU elliptical Lanczos2-approx + RCAS micro-sharpen (single-pass).
#[inline]
#[allow(clippy::too_many_arguments)]
pub fn apply_fsr1(
    b: Vec3,
    c: Vec3,
    e: Vec3,
    f: Vec3,
    g: Vec3,
    h: Vec3,
    i: Vec3,
    j: Vec3,
    k: Vec3,
    l: Vec3,
    n: Vec3,
    o: Vec3,
    pp: Vec2,
    strength: f32,
) -> Vec3 {
    let lb = luma709(b);
    let lc = luma709(c);
    let le = luma709(e);
    let lf = luma709(f);
    let lg = luma709(g);
    let lh = luma709(h);
    let li = luma709(i);
    let lj = luma709(j);
    let lk = luma709(k);
    let ll = luma709(l);
    let ln = luma709(n);
    let lo = luma709(o);

    // Accumulate bilinearly weighted edge direction & strength across the 4 center texels
    let mut dir = Vec2::ZERO;
    let mut len = 0.0f32;
    let accum_grad = |dir: &mut Vec2, len: &mut f32, biw: f32, t: f32, lft: f32, c0: f32, rgt: f32, bot: f32| {
        let dc = (rgt - lft).abs().max((rgt - c0).abs().max((c0 - lft).abs()));
        let len_x = if dc > 1e-5 {
            clamp01(((rgt + lft) * 0.5 - c0).abs() / dc)
        } else {
            0.0
        };
        let dcy = (bot - t).abs().max((bot - c0).abs().max((c0 - t).abs()));
        let len_y = if dcy > 1e-5 {
            clamp01(((bot + t) * 0.5 - c0).abs() / dcy)
        } else {
            0.0
        };
        dir.x += (rgt - lft) * biw;
        dir.y += (bot - t) * biw;
        *len += (len_x * len_x + len_y * len_y) * biw;
    };

    let w_f = (1.0 - pp.x) * (1.0 - pp.y);
    let w_g = pp.x * (1.0 - pp.y);
    let w_j = (1.0 - pp.x) * pp.y;
    let w_k = pp.x * pp.y;
    accum_grad(&mut dir, &mut len, w_f, lb, le, lf, lg, lj);
    accum_grad(&mut dir, &mut len, w_g, lc, lf, lg, lh, lk);
    accum_grad(&mut dir, &mut len, w_j, lf, li, lj, lk, ln);
    accum_grad(&mut dir, &mut len, w_k, lg, lj, lk, ll, lo);

    let dir_r2 = dir.dot(dir);
    let dir_n = if dir_r2 > 1e-6 {
        dir / dir_r2.sqrt()
    } else {
        vec2(1.0, 0.0)
    };
    let len2 = (len * 0.5).clamp(0.0, 1.0);
    let stretch = 1.0 / dir_n.x.abs().max(dir_n.y.abs()).max(1e-4);
    let len_xy = vec2(1.0 + (stretch - 1.0) * len2, 1.0 - 0.5 * len2);
    let lob = 0.5 + ((1.0 / 4.0 - 0.04) - 0.5) * len2;
    let clp = 1.0 / lob;

    let tap_w = |off: Vec2| -> f32 {
        let v = off - pp;
        let rx = v.x * dir_n.x + v.y * dir_n.y;
        let ry = v.x * (-dir_n.y) + v.y * dir_n.x;
        let sx = rx * len_xy.x;
        let sy = ry * len_xy.y;
        let d2 = (sx * sx + sy * sy).min(clp);
        let wb = 0.4 * d2 - 1.0;
        let wa = lob * d2 - 1.0;
        (1.5625 * wb * wb - 0.5625) * (wa * wa)
    };

    let mut acc = Vec3::ZERO;
    let mut wtot = 0.0f32;
    let mut add_tap = |col: Vec3, ox: f32, oy: f32| {
        let tw = tap_w(vec2(ox, oy));
        acc += col * tw;
        wtot += tw;
    };
    add_tap(b, 0.0, -1.0);
    add_tap(c, 1.0, -1.0);
    add_tap(e, -1.0, 0.0);
    add_tap(f, 0.0, 0.0);
    add_tap(g, 1.0, 0.0);
    add_tap(h, 2.0, 0.0);
    add_tap(i, -1.0, 1.0);
    add_tap(j, 0.0, 1.0);
    add_tap(k, 1.0, 1.0);
    add_tap(l, 2.0, 1.0);
    add_tap(n, 0.0, 2.0);
    add_tap(o, 1.0, 2.0);

    let easu = if wtot.abs() > 1e-5 { acc / wtot } else { f };
    let mn4 = f.min(g).min(j.min(k));
    let mx4 = f.max(g).max(j.max(k));
    let clamped = easu.clamp(mn4, mx4);

    // Lightweight RCAS pass using the 4 core neighbors (clamped to prevent halos)
    apply_cas_sharpen(clamped, f, j, g, k, strength * 0.85)
}

/// Perceptual color-difference test used by SameBoy OmniScale.
#[inline]
fn omni_diff(a: Vec3, b: Vec3) -> bool {
    let d = a - b;
    let dy = d.dot(vec3(0.299, 0.587, 0.114)).abs();
    let du = d.dot(vec3(-0.169, -0.331, 0.500)).abs();
    let dv = d.dot(vec3(0.500, -0.419, -0.081)).abs();
    dy > (48.0 / 255.0) || du > (7.0 / 255.0) || dv > (6.0 / 255.0)
}

/// SameBoy OmniScale (pixel-art opt-in) 3x3 edge-aware pattern upscaler.
#[inline]
#[allow(clippy::too_many_arguments)]
pub fn apply_omniscale(
    tl: Vec3,
    t: Vec3,
    tr: Vec3,
    l: Vec3,
    c: Vec3,
    r: Vec3,
    bl: Vec3,
    b: Vec3,
    br: Vec3,
    p: Vec2,
) -> Vec3 {
    // Fold into top-left quadrant by mirroring axes when p.x > 0.5 or p.y > 0.5
    let flip_x = p.x > 0.5;
    let flip_y = p.y > 0.5;
    let q = vec2(
        if flip_x { 1.0 - p.x } else { p.x },
        if flip_y { 1.0 - p.y } else { p.y },
    );

    let (w0, w1, w2, w3, w4, w5, w6, w7, _w8) = match (flip_x, flip_y) {
        (false, false) => (tl, t, tr, l, c, r, bl, b, br),
        (true, false) => (tr, t, tl, r, c, l, br, b, bl),
        (false, true) => (bl, b, br, l, c, r, tl, t, tr),
        (true, true) => (br, b, bl, r, c, l, tr, t, tl),
    };

    let d_t = omni_diff(w1, w4);
    let d_l = omni_diff(w3, w4);
    let d_r = omni_diff(w5, w4);
    let d_b = omni_diff(w7, w4);
    let same_tl = !omni_diff(w1, w3);

    // Classic 45-degree diagonal corner bevel with anti-aliased transition
    if same_tl && d_t && d_l {
        let diag = q.x + q.y;
        // Steep vs shallow slope disambiguation using outer neighbors
        let shallow = !omni_diff(w1, w0) && omni_diff(w3, w6);
        let steep = !omni_diff(w3, w0) && omni_diff(w1, w2);
        let edge = if shallow && !steep {
            q.x * 0.5 + q.y
        } else if steep && !shallow {
            q.x + q.y * 0.5
        } else {
            diag
        };
        let blend = smoothstep(0.42, 0.58, edge);
        let corner_col = (w1 + w3) * 0.5;
        return clamp01_v3(corner_col.lerp(w4, blend));
    }

    // 2:1 shallow pixel-art slope smoothing along top or left edge
    if d_t && !d_l && !omni_diff(w1, w2) && omni_diff(w4, w0) && d_b {
        let blend = smoothstep(0.20, 0.36, q.y + q.x * 0.25);
        return clamp01_v3(w1.lerp(w4, blend));
    }
    if d_l && !d_t && !omni_diff(w3, w6) && omni_diff(w4, w0) && d_r {
        let blend = smoothstep(0.20, 0.36, q.x + q.y * 0.25);
        return clamp01_v3(w3.lerp(w4, blend));
    }

    clamp01_v3(w4)
}

/// Static-HUD and scene-cut guarded fractional temporal oversample blend.
#[inline]
pub fn apply_temporal_oversample(curr: Vec3, prev: Vec3, alpha: f32) -> Vec3 {
    if alpha <= 0.001 {
        return curr;
    }
    let delta = (curr - prev).abs();
    let d = delta.x.max(delta.y.max(delta.z));
    // Static HUD/text lock (diff < 0.008 -> 0 blend) and scene-cut rejection (diff > 0.35 -> 0 blend)
    let hud_guard = smoothstep(0.008, 0.032, d);
    let cut_guard = 1.0 - smoothstep(0.18, 0.36, d);
    let w = clamp01(alpha) * 0.45 * hud_guard * cut_guard;
    clamp01_v3(curr.lerp(prev, w))
}

/// Fullscreen triangle vertex shader (3 vertices, no VBO required).
#[spirv(vertex)]
pub fn main_vs(
    #[spirv(vertex_index)] vert_id: i32,
    #[spirv(position)] out_pos: &mut Vec4,
    out_uv: &mut Vec2,
) {
    let u = ((vert_id << 1) & 2) as f32;
    let v = (vert_id & 2) as f32;
    *out_uv = vec2(u, v);
    *out_pos = vec4(u * 2.0 - 1.0, 1.0 - v * 2.0, 0.0, 1.0);
}

#[spirv(fragment)]
pub fn main_fs(
    in_uv: Vec2,
    #[spirv(descriptor_set = 0, binding = 0)] tex: &SampledImage<Texture2D>,
    #[spirv(uniform, descriptor_set = 0, binding = 1)] params: &PostFxParams,
    #[spirv(descriptor_set = 0, binding = 2)] prev_tex: &SampledImage<Texture2D>,
    out_color: &mut Vec4,
) {
    let uv = clamp_uv(in_uv);
    let center: Vec4 = tex.sample(uv);
    let orig = center.truncate();
    let mode = params.p0.x;
    let strength = if params.p0.z >= 0.0 { clamp01(params.p0.z) } else { 1.0 };
    let oversample_alpha = params.p0.w;
    let inv_size = vec2(params.p1.x.max(1.0 / 3840.0), params.p1.y.max(1.0 / 2160.0));
    let src_size = vec2(1.0 / inv_size.x, 1.0 / inv_size.y);
    let out_size = vec2(params.p1.z.max(320.0), params.p1.w.max(240.0));

    let filtered = if mode < 0.5 {
        orig
    } else if mode < 1.5 {
        // Mode 1: CAS Sharpen
        let b: Vec4 = tex.sample(vec2(uv.x, clamp01(uv.y - inv_size.y)));
        let h: Vec4 = tex.sample(vec2(uv.x, clamp01(uv.y + inv_size.y)));
        let d: Vec4 = tex.sample(vec2(clamp01(uv.x - inv_size.x), uv.y));
        let f: Vec4 = tex.sample(vec2(clamp01(uv.x + inv_size.x), uv.y));
        apply_cas_sharpen(orig, b.truncate(), d.truncate(), f.truncate(), h.truncate(), strength)
    } else if mode < 2.5 {
        // Mode 2: CRT Scanlines
        let l: Vec4 = tex.sample(vec2(clamp01(uv.x - inv_size.x), uv.y));
        let r: Vec4 = tex.sample(vec2(clamp01(uv.x + inv_size.x), uv.y));
        apply_crt_scanlines(orig, l.truncate(), r.truncate(), uv, out_size)
    } else if mode < 3.5 {
        // Mode 3: Perceptual Vibrance
        apply_vibrance(orig)
    } else if mode < 4.5 {
        // Mode 4: Edge-Preserving Deband
        let px = uv * out_size;
        let phase = fract(params.p0.y * 0.61803398875);
        let ang = ign(px + Vec2::splat(phase * 17.0)) * 6.2831853;
        let radius = 2.0 + 10.0 * ign(vec2(px.y, px.x) + Vec2::splat(31.7 + phase * 13.0));
        let dir = vec2(ang.cos(), ang.sin()) * radius * inv_size;
        let orth = vec2(-dir.y, dir.x);
        let s0: Vec4 = tex.sample(clamp_uv(uv + dir));
        let s1: Vec4 = tex.sample(clamp_uv(uv - dir));
        let s2: Vec4 = tex.sample(clamp_uv(uv + orth));
        let s3: Vec4 = tex.sample(clamp_uv(uv - orth));
        apply_deband(orig, s0.truncate(), s1.truncate(), s2.truncate(), s3.truncate(), px)
    } else if mode < 5.5 {
        // Mode 5: Cinema Warm
        apply_cinema_warm(orig, uv)
    } else if mode < 6.5 {
        // Mode 6: Qualcomm SGSR v1
        let pos = uv * src_size - Vec2::splat(0.5);
        let base = pos.floor();
        let f = pos - base;
        let p00 = (base + Vec2::splat(0.5)) * inv_size;
        let c00: Vec4 = tex.sample(clamp_uv(p00));
        let c10: Vec4 = tex.sample(clamp_uv(p00 + vec2(inv_size.x, 0.0)));
        let c01: Vec4 = tex.sample(clamp_uv(p00 + vec2(0.0, inv_size.y)));
        let c11: Vec4 = tex.sample(clamp_uv(p00 + inv_size));
        let n: Vec4 = tex.sample(clamp_uv(uv - vec2(0.0, inv_size.y)));
        let s: Vec4 = tex.sample(clamp_uv(uv + vec2(0.0, inv_size.y)));
        let w: Vec4 = tex.sample(clamp_uv(uv - vec2(inv_size.x, 0.0)));
        let e: Vec4 = tex.sample(clamp_uv(uv + vec2(inv_size.x, 0.0)));
        apply_sgsr1(
            orig,
            c00.truncate(),
            c10.truncate(),
            c01.truncate(),
            c11.truncate(),
            n.truncate(),
            s.truncate(),
            w.truncate(),
            e.truncate(),
            f,
            strength,
        )
    } else if mode < 7.5 {
        // Mode 7: 5-Tap Catmull-Rom
        let sample_pos = uv * src_size;
        let tc1 = (sample_pos - Vec2::splat(0.5)).floor() + Vec2::splat(0.5);
        let f = sample_pos - tc1;
        let f2 = f * f;
        let f3 = f2 * f;
        let w0 = f2 - (f3 + f) * 0.5;
        let w1 = f3 * 1.5 - f2 * 2.5 + Vec2::ONE;
        let w3 = (f3 - f2) * 0.5;
        let w2 = Vec2::ONE - w0 - w1 - w3;
        let w12 = w1 + w2;
        let off12 = vec2(w2.x / w12.x.max(1e-5), w2.y / w12.y.max(1e-5));
        let tc0 = (tc1 - Vec2::ONE) * inv_size;
        let tc3 = (tc1 + Vec2::splat(2.0)) * inv_size;
        let tc12 = (tc1 + off12) * inv_size;
        let s_top: Vec4 = tex.sample(clamp_uv(vec2(tc12.x, tc0.y)));
        let s_left: Vec4 = tex.sample(clamp_uv(vec2(tc0.x, tc12.y)));
        let s_mid: Vec4 = tex.sample(clamp_uv(tc12));
        let s_right: Vec4 = tex.sample(clamp_uv(vec2(tc3.x, tc12.y)));
        let s_bot: Vec4 = tex.sample(clamp_uv(vec2(tc12.x, tc3.y)));
        apply_catmull_rom5(
            s_top.truncate(),
            s_left.truncate(),
            s_mid.truncate(),
            s_right.truncate(),
            s_bot.truncate(),
            w0,
            w12,
            w3,
        )
    } else if mode < 8.5 {
        // Mode 8: AMD FSR 1.0 (EASU + RCAS)
        let pos = uv * src_size - Vec2::splat(0.5);
        let base = pos.floor();
        let pp = pos - base;
        let p0 = (base + Vec2::splat(0.5)) * inv_size;
        let sample_off = |ox: f32, oy: f32| -> Vec3 {
            let s: Vec4 = tex.sample(clamp_uv(p0 + vec2(ox * inv_size.x, oy * inv_size.y)));
            s.truncate()
        };
        let b = sample_off(0.0, -1.0);
        let c = sample_off(1.0, -1.0);
        let e = sample_off(-1.0, 0.0);
        let f = sample_off(0.0, 0.0);
        let g = sample_off(1.0, 0.0);
        let h = sample_off(2.0, 0.0);
        let i = sample_off(-1.0, 1.0);
        let j = sample_off(0.0, 1.0);
        let k = sample_off(1.0, 1.0);
        let l = sample_off(2.0, 1.0);
        let n = sample_off(0.0, 2.0);
        let o = sample_off(1.0, 2.0);
        apply_fsr1(b, c, e, f, g, h, i, j, k, l, n, o, pp, strength)
    } else {
        // Mode 9: SameBoy OmniScale (pixel-art opt-in)
        let pos = uv * src_size;
        let cell = pos.floor();
        let p = pos - cell;
        let tc = (cell + Vec2::splat(0.5)) * inv_size;
        let sample_off = |ox: f32, oy: f32| -> Vec3 {
            let s: Vec4 = tex.sample(clamp_uv(tc + vec2(ox * inv_size.x, oy * inv_size.y)));
            s.truncate()
        };
        apply_omniscale(
            sample_off(-1.0, -1.0),
            sample_off(0.0, -1.0),
            sample_off(1.0, -1.0),
            sample_off(-1.0, 0.0),
            sample_off(0.0, 0.0),
            sample_off(1.0, 0.0),
            sample_off(-1.0, 1.0),
            sample_off(0.0, 1.0),
            sample_off(1.0, 1.0),
            p,
        )
    };

    let blended = if mode < 1.5 || mode >= 5.5 {
        filtered
    } else {
        orig.lerp(filtered, strength)
    };
    let final_col = if oversample_alpha > 0.001 {
        let prev_c: Vec4 = prev_tex.sample(uv);
        apply_temporal_oversample(blended, prev_c.truncate(), oversample_alpha)
    } else {
        blended
    };
    *out_color = vec4(final_col.x, final_col.y, final_col.z, center.w);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filters_preserve_bounds_and_differentiate_inputs() {
        let mid = vec3(0.42, 0.55, 0.38);
        let cas = apply_cas_sharpen(mid, vec3(0.4, 0.5, 0.35), vec3(0.4, 0.5, 0.35), vec3(0.45, 0.6, 0.4), vec3(0.45, 0.6, 0.4), 1.0);
        assert!(cas.min_element() >= 0.0 && cas.max_element() <= 1.0);

        let crt = apply_crt_scanlines(mid, mid, mid, vec2(0.5, 0.5), vec2(1920.0, 1080.0));
        assert!(crt.min_element() >= 0.0 && crt.max_element() <= 1.0);

        let vib = apply_vibrance(vec3(0.3, 0.5, 0.6));
        assert!(vib.z - vib.x > 0.3, "vibrance should increase muted saturation");

        let db = apply_deband(mid, mid + Vec3::splat(0.004), mid - Vec3::splat(0.004), mid, mid, vec2(100.0, 200.0));
        assert!((db - mid).length() < 0.02);

        let cin = apply_cinema_warm(vec3(0.8, 0.8, 0.8), vec2(0.5, 0.5));
        assert!(cin.x > cin.z, "cinema warm should warm bright highlights");
    }

    #[test]
    fn spatial_upscalers_preserve_bounds_and_constant_fields() {
        let flat = vec3(0.35, 0.52, 0.71);
        let sgsr = apply_sgsr1(flat, flat, flat, flat, flat, flat, flat, flat, flat, vec2(0.25, 0.75), 1.0);
        assert!((sgsr - flat).length() < 1e-4, "SGSR v1 must preserve flat colors");

        let cr = apply_catmull_rom5(flat, flat, flat, flat, flat, vec2(-0.06, -0.06), vec2(1.12, 1.12), vec2(-0.06, -0.06));
        assert!((cr - flat).length() < 1e-4, "Catmull-Rom 5-tap must preserve flat colors");

        let fsr = apply_fsr1(flat, flat, flat, flat, flat, flat, flat, flat, flat, flat, flat, flat, vec2(0.3, 0.6), 1.0);
        assert!((fsr - flat).length() < 1e-4, "FSR 1.0 must preserve flat colors");

        // OmniScale diagonal corner bevel: top & left match (white), center is black
        let blk = vec3(0.05, 0.05, 0.05);
        let wht = vec3(0.95, 0.95, 0.95);
        let omni_corner = apply_omniscale(wht, wht, blk, wht, blk, blk, blk, blk, blk, vec2(0.1, 0.1));
        assert!(omni_corner.x > 0.7, "OmniScale should bevel diagonal corner toward neighbor");
        let omni_center = apply_omniscale(wht, wht, blk, wht, blk, blk, blk, blk, blk, vec2(0.45, 0.45));
        assert!(omni_center.x < 0.25, "OmniScale should preserve interior pixel");
    }

    #[test]
    fn temporal_oversample_locks_static_hud_and_rejects_scene_cuts() {
        let a = vec3(0.5, 0.5, 0.5);
        // Static HUD pixel (tiny delta) must remain untouched
        let hud = apply_temporal_oversample(a, a + Vec3::splat(0.002), 0.5);
        assert!((hud - a).length() < 1e-5, "static HUD must not blur");

        // Smooth motion delta blends cleanly
        let mot = apply_temporal_oversample(vec3(0.5, 0.5, 0.5), vec3(0.42, 0.42, 0.42), 0.5);
        assert!(mot.x < 0.495 && mot.x > 0.45, "moderate motion should blend smoothly");

        // Scene cut (huge delta) rejects previous frame
        let cut = apply_temporal_oversample(vec3(0.9, 0.9, 0.9), vec3(0.1, 0.1, 0.1), 0.5);
        assert!((cut - vec3(0.9, 0.9, 0.9)).length() < 1e-5, "scene cut must not ghost");
    }
}
