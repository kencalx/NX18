//! Hardware GPU post-processing renderer for NX18 Ray Desktop powered by `Rust-GPU` (`spirv-std`)
//! shaders cross-compiled via `spirv-cross` to OpenGL 3.3 Core and OpenGL ES 3.00.
//!
//! Renders decoded stream frames through `eframe::egui_glow::CallbackFn` with zero extra CPU
//! pixel loops, and falls back gracefully to egui's standard textured quad when `Off` or if
//! shader compilation fails on an unsupported GL context.

use eframe::egui;
use eframe::glow::{self, HasContext};
use std::sync::{Arc, Mutex};

const GL330_VERT: &str = include_str!("../../../shaders/gen/ray_postfx_gl330.vert");
const GL330_FRAG: &str = include_str!("../../../shaders/gen/ray_postfx_gl330.frag");
const GLES300_VERT: &str = include_str!("../../../shaders/gen/ray_postfx_gles300.vert");
const GLES300_FRAG: &str = include_str!("../../../shaders/gen/ray_postfx_gles300.frag");

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum RayPostFxMode {
    #[default]
    Off = 0,
    Sharpen = 1,
    Crt = 2,
    Vibrance = 3,
    Deband = 4,
    Cinema = 5,
}

impl RayPostFxMode {
    pub const ALL: [RayPostFxMode; 6] = [
        Self::Off,
        Self::Sharpen,
        Self::Crt,
        Self::Vibrance,
        Self::Deband,
        Self::Cinema,
    ];

    pub fn from_id(s: &str) -> Self {
        match s.trim().to_ascii_lowercase().as_str() {
            "sharpen" | "cas" => Self::Sharpen,
            "crt" => Self::Crt,
            "vibrance" => Self::Vibrance,
            "deband" => Self::Deband,
            "cinema" => Self::Cinema,
            _ => Self::Off,
        }
    }

    pub fn id(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Sharpen => "sharpen",
            Self::Crt => "crt",
            Self::Vibrance => "vibrance",
            Self::Deband => "deband",
            Self::Cinema => "cinema",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Off => "Off",
            Self::Sharpen => "CAS Sharpen",
            Self::Crt => "CRT Scanlines",
            Self::Vibrance => "Vibrance",
            Self::Deband => "Deband",
            Self::Cinema => "Cinema Warm",
        }
    }

    pub fn next(self) -> Self {
        match self {
            Self::Off => Self::Sharpen,
            Self::Sharpen => Self::Crt,
            Self::Crt => Self::Vibrance,
            Self::Vibrance => Self::Deband,
            Self::Deband => Self::Cinema,
            Self::Cinema => Self::Off,
        }
    }
}

struct GlResources {
    program: glow::Program,
    vao: glow::VertexArray,
    texture: glow::Texture,
    ubo: glow::Buffer,
    tex_w: usize,
    tex_h: usize,
}

pub struct GlowPostFxRenderer {
    gl_res: Option<GlResources>,
    init_failed: bool,
    pending_image: Option<egui::ColorImage>,
    staging_rgba: Vec<u8>,
    staging_size: (usize, usize),
    has_pending: bool,
    last_size: (usize, usize),
    frame_seq: u32,
}

impl Default for GlowPostFxRenderer {
    fn default() -> Self {
        Self::new()
    }
}

impl GlowPostFxRenderer {
    pub fn new() -> Self {
        Self {
            gl_res: None,
            init_failed: false,
            pending_image: None,
            staging_rgba: Vec::new(),
            staging_size: (0, 0),
            has_pending: false,
            last_size: (0, 0),
            frame_seq: 0,
        }
    }

    pub fn is_available(&self) -> bool {
        !self.init_failed
    }

    pub fn has_frame(&self) -> bool {
        self.last_size.0 > 0 && self.last_size.1 > 0
    }

    pub fn reset_stream(&mut self) {
        self.pending_image = None;
        self.staging_rgba.clear();
        self.staging_size = (0, 0);
        self.has_pending = false;
        self.last_size = (0, 0);
        self.frame_seq = 0;
    }

    /// Zero-copy staging: transfers ownership of a decoded `egui::ColorImage` directly to the
    /// next GL draw callback (`0` bytes copied on CPU; uploads `image.as_raw()` directly).
    pub fn stage_owned_color_image(&mut self, image: egui::ColorImage) {
        let w = image.size[0];
        let h = image.size[1];
        if w == 0 || h == 0 {
            return;
        }
        self.staging_size = (w, h);
        self.last_size = (w, h);
        self.pending_image = Some(image);
        self.has_pending = true;
    }

    /// Stage borrowed RGBA8 pixels from `egui::ColorImage` using a single vectorized bulk copy.
    #[allow(dead_code)]
    pub fn stage_color_image(&mut self, image: &egui::ColorImage) {
        let w = image.size[0];
        let h = image.size[1];
        if w == 0 || h == 0 {
            return;
        }
        self.pending_image = None;
        let raw = image.as_raw();
        self.staging_rgba.clear();
        self.staging_rgba.extend_from_slice(raw);
        self.staging_size = (w, h);
        self.last_size = (w, h);
        self.has_pending = true;
    }

    unsafe fn compile_program(
        gl: &glow::Context,
        vert_src: &str,
        frag_src: &str,
    ) -> Result<glow::Program, String> {
        let vs = gl.create_shader(glow::VERTEX_SHADER).map_err(|e| e.to_string())?;
        gl.shader_source(vs, vert_src);
        gl.compile_shader(vs);
        if !gl.get_shader_compile_status(vs) {
            let log = gl.get_shader_info_log(vs);
            gl.delete_shader(vs);
            return Err(format!("vertex shader: {log}"));
        }

        let fs = gl.create_shader(glow::FRAGMENT_SHADER).map_err(|e| e.to_string())?;
        gl.shader_source(fs, frag_src);
        gl.compile_shader(fs);
        if !gl.get_shader_compile_status(fs) {
            let log = gl.get_shader_info_log(fs);
            gl.delete_shader(vs);
            gl.delete_shader(fs);
            return Err(format!("fragment shader: {log}"));
        }

        let program = gl.create_program().map_err(|e| e.to_string())?;
        gl.attach_shader(program, vs);
        gl.attach_shader(program, fs);
        gl.link_program(program);
        gl.detach_shader(program, vs);
        gl.detach_shader(program, fs);
        gl.delete_shader(vs);
        gl.delete_shader(fs);

        if !gl.get_program_link_status(program) {
            let log = gl.get_program_info_log(program);
            gl.delete_program(program);
            return Err(format!("link program: {log}"));
        }

        gl.use_program(Some(program));
        if let Some(ubo_idx) = gl.get_uniform_block_index(program, "params") {
            gl.uniform_block_binding(program, ubo_idx, 0);
        }
        if let Some(tex_loc) = gl.get_uniform_location(program, "tex") {
            gl.uniform_1_i32(Some(&tex_loc), 0);
        }
        gl.use_program(None);
        Ok(program)
    }

    fn ensure_gl(&mut self, gl: &glow::Context) -> bool {
        if self.gl_res.is_some() {
            return true;
        }
        if self.init_failed {
            return false;
        }
        unsafe {
            let program = match Self::compile_program(gl, GL330_VERT, GL330_FRAG)
                .or_else(|_| Self::compile_program(gl, GLES300_VERT, GLES300_FRAG))
            {
                Ok(p) => p,
                Err(err) => {
                    eprintln!("nx18-ray: Rust-GPU post-FX GL shader init failed ({err}); falling back to standard quad");
                    self.init_failed = true;
                    return false;
                }
            };
            let Ok(vao) = gl.create_vertex_array() else {
                gl.delete_program(program);
                self.init_failed = true;
                return false;
            };
            let Ok(texture) = gl.create_texture() else {
                gl.delete_vertex_array(vao);
                gl.delete_program(program);
                self.init_failed = true;
                return false;
            };
            let Ok(ubo) = gl.create_buffer() else {
                gl.delete_texture(texture);
                gl.delete_vertex_array(vao);
                gl.delete_program(program);
                self.init_failed = true;
                return false;
            };

            gl.bind_texture(glow::TEXTURE_2D, Some(texture));
            gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_MIN_FILTER, glow::LINEAR as i32);
            gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_MAG_FILTER, glow::LINEAR as i32);
            gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_WRAP_S, glow::CLAMP_TO_EDGE as i32);
            gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_WRAP_T, glow::CLAMP_TO_EDGE as i32);
            gl.bind_texture(glow::TEXTURE_2D, None);

            gl.bind_buffer(glow::UNIFORM_BUFFER, Some(ubo));
            let zeros = [0u8; 32];
            gl.buffer_data_u8_slice(glow::UNIFORM_BUFFER, &zeros, glow::DYNAMIC_DRAW);
            gl.bind_buffer(glow::UNIFORM_BUFFER, None);

            self.gl_res = Some(GlResources {
                program,
                vao,
                texture,
                ubo,
                tex_w: 0,
                tex_h: 0,
            });
            true
        }
    }

    pub fn paint(&mut self, gl: &glow::Context, info: egui::PaintCallbackInfo, mode: RayPostFxMode) {
        if !self.ensure_gl(gl) {
            return;
        }
        let upload = self.has_pending;
        self.has_pending = false;
        let owned_img = if upload { self.pending_image.take() } else { None };
        let (uw, uh) = self.staging_size;
        let frame_idx = self.frame_seq;
        self.frame_seq = self.frame_seq.wrapping_add(1);

        let Some(res) = self.gl_res.as_mut() else {
            return;
        };

        let upload_slice: Option<&[u8]> = if upload && uw > 0 && uh > 0 {
            let expected = uw * uh * 4;
            owned_img
                .as_ref()
                .map(|img| img.as_raw())
                .filter(|b| b.len() == expected)
                .or_else(|| (self.staging_rgba.len() == expected).then_some(self.staging_rgba.as_slice()))
        } else {
            None
        };

        unsafe {
            let prev_unpack_align = gl.get_parameter_i32(glow::UNPACK_ALIGNMENT);
            let prev_ubo_id = gl.get_parameter_indexed_i32(glow::UNIFORM_BUFFER_BINDING, 0);
            let prev_blend = gl.is_enabled(glow::BLEND);

            gl.active_texture(glow::TEXTURE0);
            gl.bind_texture(glow::TEXTURE_2D, Some(res.texture));
            if let Some(pixels) = upload_slice {
                gl.pixel_store_i32(glow::UNPACK_ALIGNMENT, 1);
                if res.tex_w != uw || res.tex_h != uh {
                    gl.tex_image_2d(
                        glow::TEXTURE_2D,
                        0,
                        glow::RGBA8 as i32,
                        uw as i32,
                        uh as i32,
                        0,
                        glow::RGBA,
                        glow::UNSIGNED_BYTE,
                        glow::PixelUnpackData::Slice(Some(pixels)),
                    );
                    res.tex_w = uw;
                    res.tex_h = uh;
                } else {
                    gl.tex_sub_image_2d(
                        glow::TEXTURE_2D,
                        0,
                        0,
                        0,
                        uw as i32,
                        uh as i32,
                        glow::RGBA,
                        glow::UNSIGNED_BYTE,
                        glow::PixelUnpackData::Slice(Some(pixels)),
                    );
                }
                gl.pixel_store_i32(glow::UNPACK_ALIGNMENT, prev_unpack_align);
            }
            if res.tex_w == 0 || res.tex_h == 0 {
                gl.bind_texture(glow::TEXTURE_2D, None);
                return;
            }

            let vp = info.viewport_in_pixels();
            let params: [f32; 8] = [
                (mode as u32) as f32,
                (frame_idx & 0xFFFF) as f32,
                1.0,
                0.0,
                1.0 / (res.tex_w as f32).max(1.0),
                1.0 / (res.tex_h as f32).max(1.0),
                (vp.width_px as f32).max(1.0),
                (vp.height_px as f32).max(1.0),
            ];
            let mut param_bytes = [0u8; 32];
            for (i, val) in params.iter().enumerate() {
                param_bytes[i * 4..(i + 1) * 4].copy_from_slice(&val.to_ne_bytes());
            }

            gl.bind_buffer(glow::UNIFORM_BUFFER, Some(res.ubo));
            gl.buffer_sub_data_u8_slice(glow::UNIFORM_BUFFER, 0, &param_bytes);
            gl.bind_buffer_base(glow::UNIFORM_BUFFER, 0, Some(res.ubo));

            gl.use_program(Some(res.program));
            gl.bind_vertex_array(Some(res.vao));
            gl.disable(glow::BLEND);
            gl.draw_arrays(glow::TRIANGLES, 0, 3);
            if prev_blend {
                gl.enable(glow::BLEND);
            }
            gl.bind_vertex_array(None);
            gl.use_program(None);
            let prev_ubo = (prev_ubo_id > 0)
                .then(|| std::num::NonZeroU32::new(prev_ubo_id as u32))
                .flatten()
                .map(glow::NativeBuffer);
            gl.bind_buffer_base(glow::UNIFORM_BUFFER, 0, prev_ubo);
            gl.bind_buffer(glow::UNIFORM_BUFFER, None);
            gl.bind_texture(glow::TEXTURE_2D, None);
        }
    }

    pub fn destroy(&mut self, gl: &glow::Context) {
        if let Some(res) = self.gl_res.take() {
            unsafe {
                gl.delete_buffer(res.ubo);
                gl.delete_texture(res.texture);
                gl.delete_vertex_array(res.vao);
                gl.delete_program(res.program);
            }
        }
    }
}

pub fn make_paint_callback(
    renderer: Arc<Mutex<GlowPostFxRenderer>>,
    draw_rect: egui::Rect,
    mode: RayPostFxMode,
) -> egui::PaintCallback {
    egui::PaintCallback {
        rect: draw_rect,
        callback: Arc::new(eframe::egui_glow::CallbackFn::new(move |info, painter| {
            if let Ok(mut guard) = renderer.lock() {
                guard.paint(painter.gl(), info, mode);
            }
        })),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn post_fx_mode_roundtrip_and_cycle() {
        for mode in RayPostFxMode::ALL {
            assert_eq!(RayPostFxMode::from_id(mode.id()), mode);
            assert!(!mode.label().is_empty());
        }
        assert_eq!(RayPostFxMode::from_id("cas"), RayPostFxMode::Sharpen);
        assert_eq!(RayPostFxMode::from_id("unknown"), RayPostFxMode::Off);
        assert_eq!(RayPostFxMode::Cinema.next(), RayPostFxMode::Off);
        assert!(GL330_VERT.contains("out vec2 v_uv;"));
        assert!(GL330_FRAG.contains("in vec2 v_uv;"));
        assert!(GL330_FRAG.contains("uniform sampler2D tex;"));
    }
}
