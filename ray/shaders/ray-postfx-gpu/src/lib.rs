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
    /// x = mode (0..5), y = frame_idx, z = strength (0..1), w = reserved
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
    out_color: &mut Vec4,
) {
    let uv = vec2(clamp01(in_uv.x), clamp01(in_uv.y));
    let center: Vec4 = tex.sample(uv);
    let orig = center.truncate();
    let mode = params.p0.x;
    let strength = if params.p0.z >= 0.0 { clamp01(params.p0.z) } else { 1.0 };
    let inv_size = vec2(params.p1.x.max(1.0 / 3840.0), params.p1.y.max(1.0 / 2160.0));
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
        let s0: Vec4 = tex.sample(vec2(clamp01(uv.x + dir.x), clamp01(uv.y + dir.y)));
        let s1: Vec4 = tex.sample(vec2(clamp01(uv.x - dir.x), clamp01(uv.y - dir.y)));
        let s2: Vec4 = tex.sample(vec2(clamp01(uv.x + orth.x), clamp01(uv.y + orth.y)));
        let s3: Vec4 = tex.sample(vec2(clamp01(uv.x - orth.x), clamp01(uv.y - orth.y)));
        apply_deband(orig, s0.truncate(), s1.truncate(), s2.truncate(), s3.truncate(), px)
    } else {
        // Mode 5: Cinema Warm
        apply_cinema_warm(orig, uv)
    };

    let blended = if mode < 1.5 { filtered } else { orig.lerp(filtered, strength) };
    *out_color = vec4(blended.x, blended.y, blended.z, center.w);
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
}
