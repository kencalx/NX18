use image::codecs::ico::{IcoEncoder, IcoFrame};
use image::imageops::FilterType;
use image::{DynamicImage, ExtendedColorType, GenericImageView, ImageFormat, Rgba, RgbaImage};
use std::collections::VecDeque;
use std::env;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

fn is_near_white(p: Rgba<u8>) -> bool {
    if p[3] < 16 {
        return true;
    }
    let max_c = p[0].max(p[1]).max(p[2]);
    let min_c = p[0].min(p[1]).min(p[2]);
    p[0] > 232 && p[1] > 232 && p[2] > 232 && (max_c - min_c) < 26
}

/// Removes exterior white matte via 4-connected BFS + 2 px edge un-matting while keeping
/// interior white glyphs (such as the white "18" inside the coral badge) 100% opaque.
fn dematte_exterior_white(logo: &DynamicImage) -> RgbaImage {
    let rgba = logo.to_rgba8();
    let (w, h) = rgba.dimensions();
    if w > 0
        && h > 0
        && rgba.get_pixel(0, 0)[3] < 16
        && rgba.get_pixel(w - 1, 0)[3] < 16
        && rgba.get_pixel(0, h - 1)[3] < 16
        && rgba.get_pixel(w - 1, h - 1)[3] < 16
    {
        return rgba;
    }
    let total = (w as usize) * (h as usize);
    let mut exterior = vec![false; total];
    let mut q: VecDeque<(u32, u32)> = VecDeque::with_capacity(w as usize * 4);

    let try_seed = |x: u32, y: u32, q: &mut VecDeque<(u32, u32)>, ext: &mut [bool]| {
        let idx = (y as usize) * (w as usize) + (x as usize);
        if !ext[idx] && is_near_white(*rgba.get_pixel(x, y)) {
            ext[idx] = true;
            q.push_back((x, y));
        }
    };

    for x in 0..w {
        try_seed(x, 0, &mut q, &mut exterior);
        try_seed(x, h - 1, &mut q, &mut exterior);
    }
    for y in 0..h {
        try_seed(0, y, &mut q, &mut exterior);
        try_seed(w - 1, y, &mut q, &mut exterior);
    }
    // Also seed enclosed pure-white counters in the lower "RAY" band (y > 78%) without
    // touching the "18" badge band (y ~ 56%..77%).
    let ray_y0 = (h * 78) / 100;
    for y in ray_y0..h {
        for x in 0..w {
            let p = *rgba.get_pixel(x, y);
            if p[0] > 246 && p[1] > 246 && p[2] > 246 && p[3] > 200 {
                try_seed(x, y, &mut q, &mut exterior);
            }
        }
    }

    while let Some((x, y)) = q.pop_front() {
        if x > 0 {
            try_seed(x - 1, y, &mut q, &mut exterior);
        }
        if x + 1 < w {
            try_seed(x + 1, y, &mut q, &mut exterior);
        }
        if y > 0 {
            try_seed(x, y - 1, &mut q, &mut exterior);
        }
        if y + 1 < h {
            try_seed(x, y + 1, &mut q, &mut exterior);
        }
    }

    let mut out = RgbaImage::new(w, h);
    for y in 0..h {
        for x in 0..w {
            let idx = (y as usize) * (w as usize) + (x as usize);
            if exterior[idx] {
                out.put_pixel(x, y, Rgba([0, 0, 0, 0]));
                continue;
            }
            let p = *rgba.get_pixel(x, y);
            let mut near_ext = false;
            let y0 = y.saturating_sub(2);
            let y1 = (y + 2).min(h - 1);
            let x0 = x.saturating_sub(2);
            let x1 = (x + 2).min(w - 1);
            'nb: for ny in y0..=y1 {
                for nx in x0..=x1 {
                    if exterior[(ny as usize) * (w as usize) + (nx as usize)] {
                        near_ext = true;
                        break 'nb;
                    }
                }
            }
            if near_ext {
                let min_c = p[0].min(p[1]).min(p[2]);
                if min_c > 140 {
                    let alpha = ((255.0 - min_c as f32) / 185.0).clamp(0.0, 1.0);
                    if alpha <= 0.02 {
                        out.put_pixel(x, y, Rgba([0, 0, 0, 0]));
                    } else {
                        let unmatte = |c: u8| -> u8 {
                            ((c as f32 - 255.0 * (1.0 - alpha)) / alpha).clamp(0.0, 255.0) as u8
                        };
                        out.put_pixel(
                            x,
                            y,
                            Rgba([
                                unmatte(p[0]),
                                unmatte(p[1]),
                                unmatte(p[2]),
                                (alpha * 255.0) as u8,
                            ]),
                        );
                    }
                    continue;
                }
            }
            out.put_pixel(x, y, p);
        }
    }
    out
}

fn fit_centered_transparent_rect(
    src: &DynamicImage,
    canvas_w: u32,
    canvas_h: u32,
    max_w: u32,
    max_h: u32,
) -> RgbaImage {
    let fitted = src.resize(max_w, max_h, FilterType::Lanczos3).to_rgba8();
    let mut canvas = RgbaImage::from_pixel(canvas_w, canvas_h, Rgba([0, 0, 0, 0]));
    let ox = (canvas_w.saturating_sub(fitted.width())) / 2;
    let oy = (canvas_h.saturating_sub(fitted.height())) / 2;
    for y in 0..fitted.height() {
        for x in 0..fitted.width() {
            canvas.put_pixel(ox + x, oy + y, *fitted.get_pixel(x, y));
        }
    }
    canvas
}

fn alpha_blend(dst: Rgba<u8>, src: Rgba<u8>) -> Rgba<u8> {
    let sa = src[3] as f32 / 255.0;
    if sa <= 0.001 {
        return dst;
    }
    let da = dst[3] as f32 / 255.0;
    let out_a = sa + da * (1.0 - sa);
    if out_a <= 0.001 {
        return Rgba([0, 0, 0, 0]);
    }
    let blend = |sc: u8, dc: u8| -> u8 {
        ((sc as f32 * sa + dc as f32 * da * (1.0 - sa)) / out_a).clamp(0.0, 255.0) as u8
    };
    Rgba([
        blend(src[0], dst[0]),
        blend(src[1], dst[1]),
        blend(src[2], dst[2]),
        (out_a * 255.0).clamp(0.0, 255.0) as u8,
    ])
}

/// Builds a bold 256x256 dark-obsidian rounded squircle app icon with a soft cyan-to-coral
/// rim glow and the transparent Ray emblem composited large enough to read crisply at 16x16.
fn build_squircle_icon(emblem_rgba: &RgbaImage) -> RgbaImage {
    let size = 256u32;
    let mut canvas = RgbaImage::from_pixel(size, size, Rgba([0, 0, 0, 0]));
    let center = (size as f32 - 1.0) * 0.5;
    let half_ext = 120.0f32;
    let radius = 54.0f32;

    for y in 0..size {
        for x in 0..size {
            let px = x as f32 - center;
            let py = y as f32 - center;
            let qx = px.abs() - (half_ext - radius);
            let qy = py.abs() - (half_ext - radius);
            let outside = (qx.max(0.0).hypot(qy.max(0.0))) + qx.max(qy).min(0.0) - radius;
            let cov = (0.5 - outside).clamp(0.0, 1.0);
            if cov <= 0.001 {
                continue;
            }
            let ty = y as f32 / size as f32;
            let tx = x as f32 / size as f32;
            let mut r = 18.0 - ty * 7.0 + tx * 4.0;
            let mut g = 24.0 - ty * 9.0;
            let mut b = 38.0 - ty * 14.0;

            if outside > -3.0 && outside < 0.6 {
                let t = ((x as f32 + (size as f32 - y as f32)) / (2.0 * size as f32)).clamp(0.0, 1.0);
                let rim_r = 0.0 * (1.0 - t) + 255.0 * t;
                let rim_g = 200.0 * (1.0 - t) + 75.0 * t;
                let rim_b = 255.0 * (1.0 - t) + 99.0 * t;
                let rim_a = 0.55 * (1.0 - ((outside + 1.2).abs() / 1.8).clamp(0.0, 1.0));
                r = r * (1.0 - rim_a) + rim_r * rim_a;
                g = g * (1.0 - rim_a) + rim_g * rim_a;
                b = b * (1.0 - rim_a) + rim_b * rim_a;
            }
            canvas.put_pixel(
                x,
                y,
                Rgba([
                    r.clamp(0.0, 255.0) as u8,
                    g.clamp(0.0, 255.0) as u8,
                    b.clamp(0.0, 255.0) as u8,
                    (cov * 255.0) as u8,
                ]),
            );
        }
    }

    let fitted = DynamicImage::ImageRgba8(emblem_rgba.clone())
        .resize(214, 214, FilterType::Lanczos3)
        .to_rgba8();
    let ox = (size.saturating_sub(fitted.width())) / 2;
    let oy = (size.saturating_sub(fitted.height())) / 2;
    for y in 0..fitted.height() {
        for x in 0..fitted.width() {
            let dst = *canvas.get_pixel(ox + x, oy + y);
            let src = *fitted.get_pixel(x, y);
            canvas.put_pixel(ox + x, oy + y, alpha_blend(dst, src));
        }
    }
    canvas
}

fn save_multi_size_ico(icon_256: &RgbaImage, ico_path: &Path) {
    let dyn_icon = DynamicImage::ImageRgba8(icon_256.clone());
    let mut frames = Vec::new();
    for sz in [16u32, 24, 32, 48, 64, 256] {
        let resized = if sz == 256 {
            icon_256.clone()
        } else {
            dyn_icon.resize_exact(sz, sz, FilterType::Lanczos3).to_rgba8()
        };
        if let Ok(frame) = IcoFrame::as_png(resized.as_raw(), sz, sz, ExtendedColorType::Rgba8) {
            frames.push(frame);
        }
    }
    if let Ok(file) = File::create(ico_path) {
        let encoder = IcoEncoder::new(file);
        if encoder.encode_images(&frames).is_ok() {
            return;
        }
    }
    let _ = dyn_icon.save_with_format(ico_path, ImageFormat::Ico);
}

fn find_windows_rc_exe() -> Option<PathBuf> {
    if Command::new("rc.exe")
        .arg("/?")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok()
    {
        return Some(PathBuf::from("rc.exe"));
    }
    let kits_bin = Path::new(r"C:\Program Files (x86)\Windows Kits\10\bin");
    if let Ok(entries) = fs::read_dir(kits_bin) {
        let mut versions: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.is_dir())
            .collect();
        versions.sort();
        versions.reverse();
        for ver in versions {
            let cand = ver.join("x64").join("rc.exe");
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    None
}

fn embed_windows_icon_resource(out_dir: &Path, ico_path: &Path) {
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let Some(rc_exe) = find_windows_rc_exe() else {
        println!("cargo:warning=rc.exe not found; Windows PE app icon will not be embedded");
        return;
    };
    let rc_path = out_dir.join("nx18-ray.rc");
    let res_path = out_dir.join("nx18-ray.res");
    let escaped_ico = ico_path.to_string_lossy().replace('\\', "\\\\");
    let rc_content = format!("1 ICON \"{escaped_ico}\"\n");
    if fs::write(&rc_path, rc_content).is_err() {
        return;
    }
    let ok = Command::new(&rc_exe)
        .arg("/nologo")
        .arg("/fo")
        .arg(&res_path)
        .arg(&rc_path)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if ok && res_path.is_file() {
        println!("cargo:rustc-link-arg-bins={}", res_path.display());
    } else {
        println!("cargo:warning=rc.exe failed to compile Windows icon resource");
    }
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let assets_dir = manifest_dir.parent().unwrap().parent().unwrap().join("assets");
    let logo_path = assets_dir.join("nx18-ray-logo.png");
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    println!("cargo:rerun-if-changed={}", logo_path.display());

    let ico_out = out_dir.join("nx18-ray.ico");

    if logo_path.is_file() {
        if let Ok(logo) = image::open(&logo_path) {
            let dematted = dematte_exterior_white(&logo);
            let dematted_dyn = DynamicImage::ImageRgba8(dematted);
            let (w, h) = dematted_dyn.dimensions();

            // 1. Transparent 256x256 Ray 7-beam emblem
            let em_x0 = (w * 26) / 100;
            let em_x1 = (w * 77) / 100;
            let em_y0 = (h * 7) / 100;
            let em_y1 = (h * 56) / 100;
            let em_crop = dematted_dyn.crop_imm(em_x0, em_y0, em_x1 - em_x0, em_y1 - em_y0);
            let emblem = fit_centered_transparent_rect(&em_crop, 256, 256, 232, 232);
            let _ = DynamicImage::ImageRgba8(emblem.clone())
                .save_with_format(out_dir.join("nx18-ray-emblem.png"), ImageFormat::Png);

            // 2. Transparent 332x180 NX [18] / RAY horizontal title lockup (replaces plain text)
            let tt_x0 = (w * 19) / 100;
            let tt_x1 = (w * 81) / 100;
            let tt_y0 = (h * 59) / 100;
            let tt_y1 = (h * 93) / 100;
            let tt_crop = dematted_dyn.crop_imm(tt_x0, tt_y0, tt_x1 - tt_x0, tt_y1 - tt_y0);
            let title_logo = fit_centered_transparent_rect(&tt_crop, 332, 180, 324, 172);
            let _ = DynamicImage::ImageRgba8(title_logo)
                .save_with_format(out_dir.join("nx18-ray-title.png"), ImageFormat::Png);

            // 3. Transparent 512x512 full emblem + NX [18] RAY wordmark
            let wm_x0 = (w * 10) / 100;
            let wm_x1 = (w * 90) / 100;
            let wm_y0 = (h * 4) / 100;
            let wm_y1 = (h * 95) / 100;
            let wm_crop = dematted_dyn.crop_imm(wm_x0, wm_y0, wm_x1 - wm_x0, wm_y1 - wm_y0);
            let wordmark = fit_centered_transparent_rect(&wm_crop, 512, 512, 472, 472);
            let _ = DynamicImage::ImageRgba8(wordmark)
                .save_with_format(out_dir.join("nx18-ray-wordmark.png"), ImageFormat::Png);

            // 4. Rounded dark-squircle 256x256 icon (full NX18 RAY lockup), crisp 64x64 live window icon, & multi-size .ico
            let full_icon = fit_centered_transparent_rect(&wm_crop, 256, 256, 216, 216);
            let squircle = build_squircle_icon(&full_icon);
            let _ = DynamicImage::ImageRgba8(squircle.clone())
                .save_with_format(out_dir.join("nx18-ray-mark.png"), ImageFormat::Png);
            let winicon = DynamicImage::ImageRgba8(squircle.clone())
                .resize_exact(64, 64, FilterType::Lanczos3);
            let _ = winicon.save_with_format(out_dir.join("nx18-ray-winicon.png"), ImageFormat::Png);
            save_multi_size_ico(&squircle, &ico_out);
            embed_windows_icon_resource(&out_dir, &ico_out);
            return;
        }
    }

    let fallback = RgbaImage::from_pixel(64, 64, Rgba([0, 200, 255, 255]));
    for name in [
        "nx18-ray-emblem.png",
        "nx18-ray-title.png",
        "nx18-ray-wordmark.png",
        "nx18-ray-mark.png",
        "nx18-ray-winicon.png",
    ] {
        let _ = DynamicImage::ImageRgba8(fallback.clone())
            .save_with_format(out_dir.join(name), ImageFormat::Png);
    }
    let _ = DynamicImage::ImageRgba8(fallback).save_with_format(&ico_out, ImageFormat::Ico);
    embed_windows_icon_resource(&out_dir, &ico_out);
}
