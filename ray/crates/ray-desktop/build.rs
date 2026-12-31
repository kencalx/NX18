use image::imageops::FilterType;
use image::{DynamicImage, GenericImageView, ImageFormat, Rgba, RgbaImage};
use std::env;
use std::fs;
use std::path::PathBuf;

fn build_mark_from_logo(logo: &DynamicImage) -> RgbaImage {
    // Crop the upper iconic ray emblem from the full wordmark logo onto a square dark canvas.
    let (w, h) = logo.dimensions();
    let crop_y0 = (h as f32 * 0.04) as u32;
    let crop_y1 = (h as f32 * 0.60) as u32;
    let crop_x0 = (w as f32 * 0.14) as u32;
    let crop_x1 = (w as f32 * 0.86) as u32;
    let cropped = logo.crop_imm(
        crop_x0,
        crop_y0,
        crop_x1.saturating_sub(crop_x0),
        crop_y1.saturating_sub(crop_y0),
    );
    let mut canvas = RgbaImage::from_pixel(512, 512, Rgba([11, 14, 20, 255]));
    // Composite emblem, turning pure-white background pixels transparent.
    let fitted = cropped.resize(420, 420, FilterType::Lanczos3).to_rgba8();
    let ox = (512 - fitted.width()) / 2;
    let oy = (512 - fitted.height()) / 2;
    for y in 0..fitted.height() {
        for x in 0..fitted.width() {
            let p = *fitted.get_pixel(x, y);
            let lum = (p[0] as u32 + p[1] as u32 + p[2] as u32) / 3;
            let sat = p[0].max(p[1]).max(p[2]) as i32 - p[0].min(p[1]).min(p[2]) as i32;
            let alpha = if p[3] < 16 {
                0.0
            } else if lum > 242 && sat < 18 {
                0.0
            } else if lum > 220 && sat < 28 {
                (242.0 - lum as f32) / 22.0
            } else {
                p[3] as f32 / 255.0
            };
            if alpha <= 0.01 {
                continue;
            }
            let bg = canvas.get_pixel(ox + x, oy + y);
            let inv = 1.0 - alpha;
            let out = Rgba([
                (p[0] as f32 * alpha + bg[0] as f32 * inv) as u8,
                (p[1] as f32 * alpha + bg[1] as f32 * inv) as u8,
                (p[2] as f32 * alpha + bg[2] as f32 * inv) as u8,
                255,
            ]);
            canvas.put_pixel(ox + x, oy + y, out);
        }
    }
    canvas
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let assets_dir = manifest_dir.parent().unwrap().parent().unwrap().join("assets");
    let logo_path = assets_dir.join("nx18-ray-logo.png");
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    println!("cargo:rerun-if-changed={}", logo_path.display());

    if logo_path.is_file() {
        if let Ok(logo) = image::open(&logo_path) {
            let mark = build_mark_from_logo(&logo);
            let mark_out = out_dir.join("nx18-ray-mark.png");
            let _ = DynamicImage::ImageRgba8(mark.clone()).save_with_format(&mark_out, ImageFormat::Png);

            let asset_mark = assets_dir.join("nx18-ray-mark.png");
            if !asset_mark.is_file() {
                let _ = fs::copy(&mark_out, &asset_mark);
            }

            let ico_path = assets_dir.join("nx18-ray.ico");
            if !ico_path.is_file() {
                let icon_256 = DynamicImage::ImageRgba8(mark).resize_exact(256, 256, FilterType::Lanczos3);
                let _ = icon_256.save_with_format(&ico_path, ImageFormat::Ico);
            }
        }
    } else {
        let fallback = RgbaImage::from_pixel(64, 64, Rgba([0, 200, 255, 255]));
        let _ = DynamicImage::ImageRgba8(fallback).save_with_format(out_dir.join("nx18-ray-mark.png"), ImageFormat::Png);
    }
}
