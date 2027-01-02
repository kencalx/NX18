//! Hardware GPU post-processing and spatial/neural upscaling renderer for NX18 Ray Desktop.
//!
//! - Modes `0..=9` run `Rust-GPU` (`spirv-std`) shaders cross-compiled via `spirv-cross` to
//!   OpenGL 3.3 Core and OpenGL ES 3.00 (including Qualcomm SGSR v1, 5-Tap Catmull-Rom,
//!   AMD FSR 1.0 EASU+RCAS, SameBoy OmniScale pixel-art opt-in, and static-HUD-locked dual-frame
//!   fractional oversample).
//! - Mode `10` (`NeuralAcnet`) runs the trained 6-pass `ACNet F8B4` neural luma super-resolution
//!   pipeline (`11,008 B` FP32 weights, 2-attachment `RGBA16F` MRT ping-pong in GL 3.3 Core),
//!   **strictly gated to discrete GPUs** (automatically falling back to `Sgsr1` on iGPUs/APUs/GLES).

use eframe::egui;
use eframe::glow::{self, HasContext};
use std::sync::{Arc, Mutex};

const GL330_VERT: &str = include_str!("../../../shaders/gen/ray_postfx_gl330.vert");
const GL330_FRAG: &str = include_str!("../../../shaders/gen/ray_postfx_gl330.frag");
const GLES300_VERT: &str = include_str!("../../../shaders/gen/ray_postfx_gles300.vert");
const GLES300_FRAG: &str = include_str!("../../../shaders/gen/ray_postfx_gles300.frag");
const ACNET_WEIGHTS_BYTES: &[u8] = include_bytes!("acnet_weights.bin");

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum RayPostFxMode {
    #[default]
    Off = 0,
    Sharpen = 1,
    Crt = 2,
    Vibrance = 3,
    Deband = 4,
    Cinema = 5,
    Sgsr1 = 6,
    CatmullRom = 7,
    Fsr1 = 8,
    OmniScale = 9,
    NeuralAcnet = 10,
}

impl RayPostFxMode {
    pub const ALL: [RayPostFxMode; 11] = [
        Self::Off,
        Self::Sgsr1,
        Self::CatmullRom,
        Self::Fsr1,
        Self::OmniScale,
        Self::NeuralAcnet,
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
            "sgsr1" | "sgsr" => Self::Sgsr1,
            "catmull" | "catmull5" | "catmullrom" => Self::CatmullRom,
            "fsr1" | "fsr" => Self::Fsr1,
            "omniscale" | "pixelart" => Self::OmniScale,
            "acnet" | "neural" | "neural_acnet" => Self::NeuralAcnet,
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
            Self::Sgsr1 => "sgsr1",
            Self::CatmullRom => "catmull5",
            Self::Fsr1 => "fsr1",
            Self::OmniScale => "omniscale",
            Self::NeuralAcnet => "acnet",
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
            Self::Sgsr1 => "SGSR v1",
            Self::CatmullRom => "Catmull-Rom 5-Tap",
            Self::Fsr1 => "FSR 1.0",
            Self::OmniScale => "OmniScale (Pixel Art)",
            Self::NeuralAcnet => "Neural ACNet (dGPU)",
        }
    }

    pub fn next(self) -> Self {
        let idx = Self::ALL.iter().position(|&m| m == self).unwrap_or(0);
        Self::ALL[(idx + 1) % Self::ALL.len()]
    }
}

/// Returns `true` only for discrete desktop GPUs that can comfortably run neural SR (`ACNet F8B4`)
/// inside a 60/120 Hz frame budget. Integrated GPUs, handheld APUs (Steam Deck / Van Gogh /
/// 680M / 780M / 890M / 2-CU Raphael), mobile GPUs, and software rasterizers return `false`
/// and automatically fall back to `SGSR v1`.
pub fn is_discrete_gpu(vendor: &str, renderer: &str) -> bool {
    let v = vendor.to_ascii_lowercase();
    let r = renderer.to_ascii_lowercase();
    let combined = format!("{v} {r}");

    for deny in [
        "llvmpipe",
        "swiftshader",
        "softpipe",
        "microsoft basic",
        "virgl",
        "svga3d",
        "apple",
        "mali",
        "adreno",
        "powervr",
        "videocore",
        "tegra",
        "jetson",
        "vangogh",
        "van gogh",
        "steam",
        "custom gpu 0405",
        "radeon(tm) graphics",
        "amd radeon graphics",
        "raphael",
        "phoenix",
        "rembrandt",
        "hawk point",
        "strix",
        "cezanne",
        "renoir",
        "picasso",
        "raven",
        "610m",
        "660m",
        "680m",
        "740m",
        "760m",
        "780m",
        "880m",
        "890m",
        "vega 3",
        "vega 6",
        "vega 7",
        "vega 8",
        "vega 10",
        "vega 11",
    ] {
        if combined.contains(deny) {
            return false;
        }
    }

    if combined.contains("nvidia")
        || combined.contains("geforce")
        || combined.contains("rtx")
        || combined.contains("gtx")
        || combined.contains("quadro")
        || combined.contains("titan")
    {
        return true;
    }

    if combined.contains("intel") {
        return combined.contains("arc a")
            || combined.contains("arc b")
            || combined.contains("arc pro")
            || combined.contains("arc(tm) a")
            || combined.contains("arc(tm) b")
            || combined.contains("dg2")
            || combined.contains("alchemist")
            || combined.contains("battlemage");
    }

    if combined.contains("amd") || combined.contains("radeon") || combined.contains("ati") {
        return combined.contains("rx ")
            || combined.contains("rx4")
            || combined.contains("rx5")
            || combined.contains("rx6")
            || combined.contains("rx7")
            || combined.contains("rx8")
            || combined.contains("rx9")
            || combined.contains("radeon pro w")
            || combined.contains("radeon vii")
            || combined.contains("vega 56")
            || combined.contains("vega 64")
            || combined.contains("fury");
    }

    false
}

// ---------------------------------------------------------------------------
// ACNet F8B4 (GL 3.3 Core, dGPU-only) Weight Packing & Multi-Pass MRT Pipeline
// ---------------------------------------------------------------------------

struct AcnetUboData {
    head: [f32; 88],          // 18 vec4 weights + 2 vec4 bias + 2 vec4 prelu
    bodies: [[f32; 592]; 4],  // 4x (36 mat4 weights + 2 vec4 bias + 2 vec4 prelu)
    tail: [f32; 292],         // 18 mat4 weights + 1 vec4 bias
}

#[inline]
fn idx_hwio(ky: usize, kx: usize, ic: usize, oc: usize, cin: usize, cout: usize) -> usize {
    ((ky * 3 + kx) * cin + ic) * cout + oc
}

fn pack_acnet_ubos(bytes: &[u8]) -> Result<AcnetUboData, String> {
    if bytes.len() != 2752 * 4 {
        return Err(format!(
            "unexpected acnet_weights.bin length: {} (expected {})",
            bytes.len(),
            2752 * 4
        ));
    }
    let mut f = Vec::with_capacity(2752);
    for chunk in bytes.chunks_exact(4) {
        f.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
    }

    let mut head = [0.0f32; 88];
    let w0 = &f[0..72];
    let b0 = &f[72..80];
    let a0 = &f[80..88];
    for k in 0..9 {
        let ky = k / 3;
        let kx = k % 3;
        for og in 0..2 {
            let base = (k * 2 + og) * 4;
            for oc_l in 0..4 {
                head[base + oc_l] = w0[idx_hwio(ky, kx, 0, og * 4 + oc_l, 1, 8)];
            }
        }
    }
    head[72..80].copy_from_slice(b0);
    head[80..88].copy_from_slice(a0);

    let mut bodies = [[0.0f32; 592]; 4];
    for bi in 0..4 {
        let off = 88 + bi * 592;
        let wb = &f[off..off + 576];
        let bb = &f[off + 576..off + 584];
        let ab = &f[off + 584..off + 592];
        let dst = &mut bodies[bi];
        for k in 0..9 {
            let ky = k / 3;
            let kx = k % 3;
            for og in 0..2 {
                for ig in 0..2 {
                    let mat_idx = (k * 4 + og * 2 + ig) * 16;
                    // Column-major mat4: column ic_l, row oc_l
                    for ic_l in 0..4 {
                        for oc_l in 0..4 {
                            dst[mat_idx + ic_l * 4 + oc_l] =
                                wb[idx_hwio(ky, kx, ig * 4 + ic_l, og * 4 + oc_l, 8, 8)];
                        }
                    }
                }
            }
        }
        dst[576..584].copy_from_slice(bb);
        dst[584..592].copy_from_slice(ab);
    }

    let mut tail = [0.0f32; 292];
    let toff = 88 + 4 * 592; // 2456
    let wu = &f[toff..toff + 288];
    let bu = &f[toff + 288..toff + 292];
    for k in 0..9 {
        let ky = k / 3;
        let kx = k % 3;
        for ig in 0..2 {
            let mat_idx = (k * 2 + ig) * 16;
            for ic_l in 0..4 {
                for oc_l in 0..4 {
                    tail[mat_idx + ic_l * 4 + oc_l] =
                        wu[idx_hwio(ky, kx, ig * 4 + ic_l, oc_l, 8, 4)];
                }
            }
        }
    }
    tail[288..292].copy_from_slice(bu);

    Ok(AcnetUboData { head, bodies, tail })
}

fn f32_slice_to_bytes(data: &[f32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() * 4);
    for &v in data {
        out.extend_from_slice(&v.to_ne_bytes());
    }
    out
}

const ACNET_OFFSCREEN_VERT: &str = r#"#version 330 core
out vec2 v_uv;
void main() {
    float u = float((gl_VertexID << 1) & 2);
    float v = float(gl_VertexID & 2);
    v_uv = vec2(u, v);
    gl_Position = vec4(u * 2.0 - 1.0, v * 2.0 - 1.0, 0.0, 1.0);
}
"#;

const ACNET_SCREEN_VERT: &str = r#"#version 330 core
out vec2 v_uv;
void main() {
    float u = float((gl_VertexID << 1) & 2);
    float v = float(gl_VertexID & 2);
    v_uv = vec2(u, v);
    gl_Position = vec4(u * 2.0 - 1.0, 1.0 - v * 2.0, 0.0, 1.0);
}
"#;

const ACNET_HEAD_FRAG: &str = r#"#version 330 core
in vec2 v_uv;
uniform sampler2D u_src;
uniform vec2 u_inv_size;
layout(std140) uniform HeadUbo {
    vec4 w[18];
    vec4 b[2];
    vec4 a[2];
};
layout(location = 0) out vec4 o0;
layout(location = 1) out vec4 o1;
float luma(vec2 uv) {
    vec3 c = texture(u_src, clamp(uv, vec2(0.0), vec2(1.0))).rgb;
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}
void main() {
    vec4 r0 = b[0];
    vec4 r1 = b[1];
    int k = 0;
    for (int oy = -1; oy <= 1; ++oy) {
        for (int ox = -1; ox <= 1; ++ox) {
            float y = luma(v_uv + vec2(float(ox), float(oy)) * u_inv_size);
            r0 += w[k * 2] * y;
            r1 += w[k * 2 + 1] * y;
            k++;
        }
    }
    o0 = max(r0, vec4(0.0)) + a[0] * min(r0, vec4(0.0));
    o1 = max(r1, vec4(0.0)) + a[1] * min(r1, vec4(0.0));
}
"#;

const ACNET_BODY_FRAG: &str = r#"#version 330 core
in vec2 v_uv;
uniform sampler2D u_f0;
uniform sampler2D u_f1;
uniform vec2 u_inv_size;
layout(std140) uniform BodyUbo {
    mat4 w[36];
    vec4 b[2];
    vec4 a[2];
};
layout(location = 0) out vec4 o0;
layout(location = 1) out vec4 o1;
void main() {
    vec4 r0 = b[0];
    vec4 r1 = b[1];
    int k = 0;
    for (int oy = -1; oy <= 1; ++oy) {
        for (int ox = -1; ox <= 1; ++ox) {
            vec2 uv = clamp(v_uv + vec2(float(ox), float(oy)) * u_inv_size, vec2(0.0), vec2(1.0));
            vec4 x0 = texture(u_f0, uv);
            vec4 x1 = texture(u_f1, uv);
            int base = k * 4;
            r0 += w[base] * x0 + w[base + 1] * x1;
            r1 += w[base + 2] * x0 + w[base + 3] * x1;
            k++;
        }
    }
    o0 = max(r0, vec4(0.0)) + a[0] * min(r0, vec4(0.0));
    o1 = max(r1, vec4(0.0)) + a[1] * min(r1, vec4(0.0));
}
"#;

const ACNET_TAIL_FRAG: &str = r#"#version 330 core
in vec2 v_uv;
uniform sampler2D u_f0;
uniform sampler2D u_f1;
uniform vec2 u_inv_size;
layout(std140) uniform TailUbo {
    mat4 w[18];
    vec4 b;
};
layout(location = 0) out vec4 o_delta;
void main() {
    vec4 r = b;
    int k = 0;
    for (int oy = -1; oy <= 1; ++oy) {
        for (int ox = -1; ox <= 1; ++ox) {
            vec2 uv = clamp(v_uv + vec2(float(ox), float(oy)) * u_inv_size, vec2(0.0), vec2(1.0));
            vec4 x0 = texture(u_f0, uv);
            vec4 x1 = texture(u_f1, uv);
            r += w[k * 2] * x0 + w[k * 2 + 1] * x1;
            k++;
        }
    }
    o_delta = r;
}
"#;

const ACNET_FUSE_FRAG: &str = r#"#version 330 core
in vec2 v_uv;
uniform sampler2D u_src;
uniform sampler2D u_delta;
uniform sampler2D u_prev;
uniform vec2 u_src_size;
uniform float u_oversample_alpha;
out vec4 frag_color;

float sample_subpixel_delta(vec2 p2) {
    vec2 clamped = clamp(p2, vec2(0.0), u_src_size * 2.0 - vec2(1.0));
    ivec2 ip = ivec2(floor(clamped));
    ivec2 src_xy = ip >> 1;
    vec4 d = texelFetch(u_delta, clamp(src_xy, ivec2(0), ivec2(u_src_size) - ivec2(1)), 0);
    int sub = ((ip.y & 1) << 1) | (ip.x & 1);
    if (sub == 0) return d.r;
    if (sub == 1) return d.g;
    if (sub == 2) return d.b;
    return d.a;
}

void main() {
    vec2 uv = clamp(v_uv, vec2(0.0), vec2(1.0));
    vec4 base = texture(u_src, uv);
    // Bilinear sample over the 2x subpixel residual lattice produced by ACNet F8B4
    vec2 p2 = uv * (u_src_size * 2.0) - vec2(0.5);
    vec2 p0 = floor(p2);
    vec2 frac = clamp(p2 - p0, vec2(0.0), vec2(1.0));
    float d00 = sample_subpixel_delta(p0);
    float d10 = sample_subpixel_delta(p0 + vec2(1.0, 0.0));
    float d01 = sample_subpixel_delta(p0 + vec2(0.0, 1.0));
    float d11 = sample_subpixel_delta(p0 + vec2(1.0, 1.0));
    float delta_y = mix(mix(d00, d10, frac.x), mix(d01, d11, frac.x), frac.y);

    // Reconstruct BT.709 RGB by adding neural luma residual onto bilinear base
    vec3 col = clamp(base.rgb + vec3(delta_y), vec3(0.0), vec3(1.0));

    if (u_oversample_alpha > 0.001) {
        vec3 prev = texture(u_prev, uv).rgb;
        vec3 diff = abs(col - prev);
        float d = max(diff.r, max(diff.g, diff.b));
        float hud_guard = smoothstep(0.008, 0.032, d);
        float cut_guard = 1.0 - smoothstep(0.18, 0.36, d);
        float w = clamp(u_oversample_alpha, 0.0, 1.0) * 0.45 * hud_guard * cut_guard;
        col = mix(col, prev, w);
    }
    frag_color = vec4(col, base.a);
}
"#;

struct AcnetGlPipeline {
    prog_head: glow::Program,
    prog_body: glow::Program,
    prog_tail: glow::Program,
    prog_fuse: glow::Program,
    ubo_head: glow::Buffer,
    ubo_bodies: [glow::Buffer; 4],
    ubo_tail: glow::Buffer,
    feat_a: [glow::Texture; 2],
    feat_b: [glow::Texture; 2],
    delta_tex: glow::Texture,
    fbo_a: glow::Framebuffer,
    fbo_b: glow::Framebuffer,
    fbo_delta: glow::Framebuffer,
    alloc_w: usize,
    alloc_h: usize,
}

impl AcnetGlPipeline {
    unsafe fn compile_simple(gl: &glow::Context, vs_src: &str, fs_src: &str) -> Result<glow::Program, String> {
        let vs = gl.create_shader(glow::VERTEX_SHADER).map_err(|e| e.to_string())?;
        gl.shader_source(vs, vs_src);
        gl.compile_shader(vs);
        if !gl.get_shader_compile_status(vs) {
            let log = gl.get_shader_info_log(vs);
            gl.delete_shader(vs);
            return Err(format!("acnet vs: {log}"));
        }
        let fs = gl.create_shader(glow::FRAGMENT_SHADER).map_err(|e| e.to_string())?;
        gl.shader_source(fs, fs_src);
        gl.compile_shader(fs);
        if !gl.get_shader_compile_status(fs) {
            let log = gl.get_shader_info_log(fs);
            gl.delete_shader(vs);
            gl.delete_shader(fs);
            return Err(format!("acnet fs: {log}"));
        }
        let prog = gl.create_program().map_err(|e| e.to_string())?;
        gl.attach_shader(prog, vs);
        gl.attach_shader(prog, fs);
        gl.link_program(prog);
        gl.detach_shader(prog, vs);
        gl.detach_shader(prog, fs);
        gl.delete_shader(vs);
        gl.delete_shader(fs);
        if !gl.get_program_link_status(prog) {
            let log = gl.get_program_info_log(prog);
            gl.delete_program(prog);
            return Err(format!("acnet link: {log}"));
        }
        Ok(prog)
    }

    unsafe fn make_static_ubo(gl: &glow::Context, floats: &[f32]) -> Result<glow::Buffer, String> {
        let buf = gl.create_buffer().map_err(|e| e.to_string())?;
        gl.bind_buffer(glow::UNIFORM_BUFFER, Some(buf));
        let bytes = f32_slice_to_bytes(floats);
        gl.buffer_data_u8_slice(glow::UNIFORM_BUFFER, &bytes, glow::STATIC_DRAW);
        gl.bind_buffer(glow::UNIFORM_BUFFER, None);
        Ok(buf)
    }

    unsafe fn make_feature_tex(gl: &glow::Context) -> Result<glow::Texture, String> {
        let tex = gl.create_texture().map_err(|e| e.to_string())?;
        gl.bind_texture(glow::TEXTURE_2D, Some(tex));
        gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_MIN_FILTER, glow::NEAREST as i32);
        gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_MAG_FILTER, glow::NEAREST as i32);
        gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_WRAP_S, glow::CLAMP_TO_EDGE as i32);
        gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_WRAP_T, glow::CLAMP_TO_EDGE as i32);
        gl.bind_texture(glow::TEXTURE_2D, None);
        Ok(tex)
    }

    unsafe fn init(gl: &glow::Context) -> Result<Self, String> {
        let packed = pack_acnet_ubos(ACNET_WEIGHTS_BYTES)?;
        let prog_head = Self::compile_simple(gl, ACNET_OFFSCREEN_VERT, ACNET_HEAD_FRAG)?;
        let prog_body = Self::compile_simple(gl, ACNET_OFFSCREEN_VERT, ACNET_BODY_FRAG)?;
        let prog_tail = Self::compile_simple(gl, ACNET_OFFSCREEN_VERT, ACNET_TAIL_FRAG)?;
        let prog_fuse = Self::compile_simple(gl, ACNET_SCREEN_VERT, ACNET_FUSE_FRAG)?;

        gl.use_program(Some(prog_head));
        if let Some(i) = gl.get_uniform_block_index(prog_head, "HeadUbo") {
            gl.uniform_block_binding(prog_head, i, 0);
        }
        if let Some(l) = gl.get_uniform_location(prog_head, "u_src") {
            gl.uniform_1_i32(Some(&l), 0);
        }

        gl.use_program(Some(prog_body));
        if let Some(i) = gl.get_uniform_block_index(prog_body, "BodyUbo") {
            gl.uniform_block_binding(prog_body, i, 0);
        }
        if let Some(l) = gl.get_uniform_location(prog_body, "u_f0") {
            gl.uniform_1_i32(Some(&l), 0);
        }
        if let Some(l) = gl.get_uniform_location(prog_body, "u_f1") {
            gl.uniform_1_i32(Some(&l), 1);
        }

        gl.use_program(Some(prog_tail));
        if let Some(i) = gl.get_uniform_block_index(prog_tail, "TailUbo") {
            gl.uniform_block_binding(prog_tail, i, 0);
        }
        if let Some(l) = gl.get_uniform_location(prog_tail, "u_f0") {
            gl.uniform_1_i32(Some(&l), 0);
        }
        if let Some(l) = gl.get_uniform_location(prog_tail, "u_f1") {
            gl.uniform_1_i32(Some(&l), 1);
        }

        gl.use_program(Some(prog_fuse));
        if let Some(l) = gl.get_uniform_location(prog_fuse, "u_src") {
            gl.uniform_1_i32(Some(&l), 0);
        }
        if let Some(l) = gl.get_uniform_location(prog_fuse, "u_delta") {
            gl.uniform_1_i32(Some(&l), 1);
        }
        if let Some(l) = gl.get_uniform_location(prog_fuse, "u_prev") {
            gl.uniform_1_i32(Some(&l), 2);
        }
        gl.use_program(None);

        let ubo_head = Self::make_static_ubo(gl, &packed.head)?;
        let ubo_bodies = [
            Self::make_static_ubo(gl, &packed.bodies[0])?,
            Self::make_static_ubo(gl, &packed.bodies[1])?,
            Self::make_static_ubo(gl, &packed.bodies[2])?,
            Self::make_static_ubo(gl, &packed.bodies[3])?,
        ];
        let ubo_tail = Self::make_static_ubo(gl, &packed.tail)?;

        let feat_a = [Self::make_feature_tex(gl)?, Self::make_feature_tex(gl)?];
        let feat_b = [Self::make_feature_tex(gl)?, Self::make_feature_tex(gl)?];
        let delta_tex = Self::make_feature_tex(gl)?;

        let fbo_a = gl.create_framebuffer().map_err(|e| e.to_string())?;
        let fbo_b = gl.create_framebuffer().map_err(|e| e.to_string())?;
        let fbo_delta = gl.create_framebuffer().map_err(|e| e.to_string())?;

        Ok(Self {
            prog_head,
            prog_body,
            prog_tail,
            prog_fuse,
            ubo_head,
            ubo_bodies,
            ubo_tail,
            feat_a,
            feat_b,
            delta_tex,
            fbo_a,
            fbo_b,
            fbo_delta,
            alloc_w: 0,
            alloc_h: 0,
        })
    }

    unsafe fn ensure_targets(&mut self, gl: &glow::Context, w: usize, h: usize) -> bool {
        if self.alloc_w == w && self.alloc_h == h {
            return true;
        }
        gl.active_texture(glow::TEXTURE0);
        for tex in [
            self.feat_a[0],
            self.feat_a[1],
            self.feat_b[0],
            self.feat_b[1],
            self.delta_tex,
        ] {
            gl.bind_texture(glow::TEXTURE_2D, Some(tex));
            gl.tex_image_2d(
                glow::TEXTURE_2D,
                0,
                glow::RGBA16F as i32,
                w as i32,
                h as i32,
                0,
                glow::RGBA,
                glow::HALF_FLOAT,
                glow::PixelUnpackData::Slice(None),
            );
        }
        gl.bind_texture(glow::TEXTURE_2D, None);

        for (fbo, pair) in [(self.fbo_a, self.feat_a), (self.fbo_b, self.feat_b)] {
            gl.bind_framebuffer(glow::FRAMEBUFFER, Some(fbo));
            gl.framebuffer_texture_2d(
                glow::FRAMEBUFFER,
                glow::COLOR_ATTACHMENT0,
                glow::TEXTURE_2D,
                Some(pair[0]),
                0,
            );
            gl.framebuffer_texture_2d(
                glow::FRAMEBUFFER,
                glow::COLOR_ATTACHMENT1,
                glow::TEXTURE_2D,
                Some(pair[1]),
                0,
            );
            gl.draw_buffers(&[glow::COLOR_ATTACHMENT0, glow::COLOR_ATTACHMENT1]);
            if gl.check_framebuffer_status(glow::FRAMEBUFFER) != glow::FRAMEBUFFER_COMPLETE {
                return false;
            }
        }

        gl.bind_framebuffer(glow::FRAMEBUFFER, Some(self.fbo_delta));
        gl.framebuffer_texture_2d(
            glow::FRAMEBUFFER,
            glow::COLOR_ATTACHMENT0,
            glow::TEXTURE_2D,
            Some(self.delta_tex),
            0,
        );
        gl.draw_buffers(&[glow::COLOR_ATTACHMENT0]);
        if gl.check_framebuffer_status(glow::FRAMEBUFFER) != glow::FRAMEBUFFER_COMPLETE {
            return false;
        }

        self.alloc_w = w;
        self.alloc_h = h;
        true
    }

    unsafe fn run(
        &mut self,
        gl: &glow::Context,
        vao: glow::VertexArray,
        src_tex: glow::Texture,
        prev_tex: glow::Texture,
        src_w: usize,
        src_h: usize,
        oversample_alpha: f32,
    ) -> bool {
        let prev_fbo_id = gl.get_parameter_i32(glow::DRAW_FRAMEBUFFER_BINDING);
        let prev_fbo = (prev_fbo_id > 0)
            .then(|| std::num::NonZeroU32::new(prev_fbo_id as u32))
            .flatten()
            .map(glow::NativeFramebuffer);
        let mut prev_vp = [0i32; 4];
        gl.get_parameter_i32_slice(glow::VIEWPORT, &mut prev_vp);
        let prev_scissor = gl.is_enabled(glow::SCISSOR_TEST);

        if !self.ensure_targets(gl, src_w, src_h) {
            gl.bind_framebuffer(glow::FRAMEBUFFER, prev_fbo);
            gl.viewport(prev_vp[0], prev_vp[1], prev_vp[2], prev_vp[3]);
            if prev_scissor {
                gl.enable(glow::SCISSOR_TEST);
            }
            return false;
        }

        let inv_w = 1.0 / (src_w as f32).max(1.0);
        let inv_h = 1.0 / (src_h as f32).max(1.0);

        gl.disable(glow::SCISSOR_TEST);
        gl.disable(glow::BLEND);
        gl.bind_vertex_array(Some(vao));
        gl.viewport(0, 0, src_w as i32, src_h as i32);

        // Pass 0: Head (1 -> 8) -> fbo_a
        gl.bind_framebuffer(glow::FRAMEBUFFER, Some(self.fbo_a));
        gl.use_program(Some(self.prog_head));
        if let Some(loc) = gl.get_uniform_location(self.prog_head, "u_inv_size") {
            gl.uniform_2_f32(Some(&loc), inv_w, inv_h);
        }
        gl.bind_buffer_base(glow::UNIFORM_BUFFER, 0, Some(self.ubo_head));
        gl.active_texture(glow::TEXTURE0);
        gl.bind_texture(glow::TEXTURE_2D, Some(src_tex));
        gl.draw_arrays(glow::TRIANGLES, 0, 3);

        // Passes 1..4: 4 Body blocks (8 -> 8) ping-ponging fbo_a <-> fbo_b
        gl.use_program(Some(self.prog_body));
        if let Some(loc) = gl.get_uniform_location(self.prog_body, "u_inv_size") {
            gl.uniform_2_f32(Some(&loc), inv_w, inv_h);
        }
        let mut read_a = true;
        for bi in 0..4 {
            let (in_pair, out_fbo) = if read_a {
                (self.feat_a, self.fbo_b)
            } else {
                (self.feat_b, self.fbo_a)
            };
            gl.bind_framebuffer(glow::FRAMEBUFFER, Some(out_fbo));
            gl.bind_buffer_base(glow::UNIFORM_BUFFER, 0, Some(self.ubo_bodies[bi]));
            gl.active_texture(glow::TEXTURE0);
            gl.bind_texture(glow::TEXTURE_2D, Some(in_pair[0]));
            gl.active_texture(glow::TEXTURE1);
            gl.bind_texture(glow::TEXTURE_2D, Some(in_pair[1]));
            gl.draw_arrays(glow::TRIANGLES, 0, 3);
            read_a = !read_a;
        }

        // Pass 5: Tail (8 -> 4 subpixel luma residuals) -> fbo_delta
        let final_in = if read_a { self.feat_a } else { self.feat_b };
        gl.bind_framebuffer(glow::FRAMEBUFFER, Some(self.fbo_delta));
        gl.use_program(Some(self.prog_tail));
        if let Some(loc) = gl.get_uniform_location(self.prog_tail, "u_inv_size") {
            gl.uniform_2_f32(Some(&loc), inv_w, inv_h);
        }
        gl.bind_buffer_base(glow::UNIFORM_BUFFER, 0, Some(self.ubo_tail));
        gl.active_texture(glow::TEXTURE0);
        gl.bind_texture(glow::TEXTURE_2D, Some(final_in[0]));
        gl.active_texture(glow::TEXTURE1);
        gl.bind_texture(glow::TEXTURE_2D, Some(final_in[1]));
        gl.draw_arrays(glow::TRIANGLES, 0, 3);

        // Pass 6: Restore egui framebuffer + viewport + scissor and fuse 2x luma + chroma
        gl.bind_framebuffer(glow::FRAMEBUFFER, prev_fbo);
        gl.viewport(prev_vp[0], prev_vp[1], prev_vp[2], prev_vp[3]);
        if prev_scissor {
            gl.enable(glow::SCISSOR_TEST);
        }
        gl.use_program(Some(self.prog_fuse));
        if let Some(loc) = gl.get_uniform_location(self.prog_fuse, "u_src_size") {
            gl.uniform_2_f32(Some(&loc), src_w as f32, src_h as f32);
        }
        if let Some(loc) = gl.get_uniform_location(self.prog_fuse, "u_oversample_alpha") {
            gl.uniform_1_f32(Some(&loc), oversample_alpha);
        }
        gl.active_texture(glow::TEXTURE0);
        gl.bind_texture(glow::TEXTURE_2D, Some(src_tex));
        gl.active_texture(glow::TEXTURE1);
        gl.bind_texture(glow::TEXTURE_2D, Some(self.delta_tex));
        gl.active_texture(glow::TEXTURE2);
        gl.bind_texture(glow::TEXTURE_2D, Some(prev_tex));
        gl.draw_arrays(glow::TRIANGLES, 0, 3);

        gl.active_texture(glow::TEXTURE2);
        gl.bind_texture(glow::TEXTURE_2D, None);
        gl.active_texture(glow::TEXTURE1);
        gl.bind_texture(glow::TEXTURE_2D, None);
        gl.active_texture(glow::TEXTURE0);
        gl.bind_texture(glow::TEXTURE_2D, None);
        true
    }

    unsafe fn destroy(self, gl: &glow::Context) {
        gl.delete_framebuffer(self.fbo_a);
        gl.delete_framebuffer(self.fbo_b);
        gl.delete_framebuffer(self.fbo_delta);
        gl.delete_texture(self.feat_a[0]);
        gl.delete_texture(self.feat_a[1]);
        gl.delete_texture(self.feat_b[0]);
        gl.delete_texture(self.feat_b[1]);
        gl.delete_texture(self.delta_tex);
        gl.delete_buffer(self.ubo_head);
        for b in self.ubo_bodies {
            gl.delete_buffer(b);
        }
        gl.delete_buffer(self.ubo_tail);
        gl.delete_program(self.prog_head);
        gl.delete_program(self.prog_body);
        gl.delete_program(self.prog_tail);
        gl.delete_program(self.prog_fuse);
    }
}

struct GlResources {
    program: glow::Program,
    vao: glow::VertexArray,
    texture: glow::Texture,
    prev_texture: glow::Texture,
    ubo: glow::Buffer,
    tex_w: usize,
    tex_h: usize,
    has_prev_frame: bool,
    is_gles: bool,
    is_dgpu: bool,
    acnet: Option<AcnetGlPipeline>,
    acnet_failed: bool,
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

    pub fn is_discrete_gpu_active(&self) -> Option<bool> {
        self.gl_res.as_ref().map(|r| r.is_dgpu && !r.is_gles && !r.acnet_failed)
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
        if let Some(res) = self.gl_res.as_mut() {
            res.has_prev_frame = false;
            res.tex_w = 0;
            res.tex_h = 0;
        }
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
        if let Some(prev_loc) = gl.get_uniform_location(program, "prev_tex") {
            gl.uniform_1_i32(Some(&prev_loc), 1);
        }
        gl.use_program(None);
        Ok(program)
    }

    unsafe fn configure_linear_tex(gl: &glow::Context, tex: glow::Texture) {
        gl.bind_texture(glow::TEXTURE_2D, Some(tex));
        gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_MIN_FILTER, glow::LINEAR as i32);
        gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_MAG_FILTER, glow::LINEAR as i32);
        gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_WRAP_S, glow::CLAMP_TO_EDGE as i32);
        gl.tex_parameter_i32(glow::TEXTURE_2D, glow::TEXTURE_WRAP_T, glow::CLAMP_TO_EDGE as i32);
        gl.bind_texture(glow::TEXTURE_2D, None);
    }

    fn ensure_gl(&mut self, gl: &glow::Context) -> bool {
        if self.gl_res.is_some() {
            return true;
        }
        if self.init_failed {
            return false;
        }
        unsafe {
            let (program, is_gles) = match Self::compile_program(gl, GL330_VERT, GL330_FRAG) {
                Ok(p) => (p, false),
                Err(_) => match Self::compile_program(gl, GLES300_VERT, GLES300_FRAG) {
                    Ok(p) => (p, true),
                    Err(err) => {
                        eprintln!("nx18-ray: Rust-GPU post-FX GL shader init failed ({err}); falling back to standard quad");
                        self.init_failed = true;
                        return false;
                    }
                },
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
            let Ok(prev_texture) = gl.create_texture() else {
                gl.delete_texture(texture);
                gl.delete_vertex_array(vao);
                gl.delete_program(program);
                self.init_failed = true;
                return false;
            };
            let Ok(ubo) = gl.create_buffer() else {
                gl.delete_texture(prev_texture);
                gl.delete_texture(texture);
                gl.delete_vertex_array(vao);
                gl.delete_program(program);
                self.init_failed = true;
                return false;
            };

            Self::configure_linear_tex(gl, texture);
            Self::configure_linear_tex(gl, prev_texture);

            gl.bind_buffer(glow::UNIFORM_BUFFER, Some(ubo));
            let zeros = [0u8; 32];
            gl.buffer_data_u8_slice(glow::UNIFORM_BUFFER, &zeros, glow::DYNAMIC_DRAW);
            gl.bind_buffer(glow::UNIFORM_BUFFER, None);

            let vendor = gl.get_parameter_string(glow::VENDOR);
            let renderer = gl.get_parameter_string(glow::RENDERER);
            let is_dgpu = !is_gles && is_discrete_gpu(&vendor, &renderer);

            self.gl_res = Some(GlResources {
                program,
                vao,
                texture,
                prev_texture,
                ubo,
                tex_w: 0,
                tex_h: 0,
                has_prev_frame: false,
                is_gles,
                is_dgpu,
                acnet: None,
                acnet_failed: false,
            });
            true
        }
    }

    pub fn paint(
        &mut self,
        gl: &glow::Context,
        info: egui::PaintCallbackInfo,
        mode: RayPostFxMode,
        oversample_alpha: f32,
    ) {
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

            if let Some(pixels) = upload_slice {
                gl.pixel_store_i32(glow::UNPACK_ALIGNMENT, 1);
                if res.tex_w == uw && res.tex_h == uh && res.tex_w > 0 {
                    // Zero-copy dual-frame ping-pong: previous texture keeps last frame!
                    std::mem::swap(&mut res.texture, &mut res.prev_texture);
                    res.has_prev_frame = true;
                    gl.active_texture(glow::TEXTURE0);
                    gl.bind_texture(glow::TEXTURE_2D, Some(res.texture));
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
                } else {
                    res.has_prev_frame = false;
                    gl.active_texture(glow::TEXTURE0);
                    for tex in [res.texture, res.prev_texture] {
                        gl.bind_texture(glow::TEXTURE_2D, Some(tex));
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
                    }
                    res.tex_w = uw;
                    res.tex_h = uh;
                }
                gl.pixel_store_i32(glow::UNPACK_ALIGNMENT, prev_unpack_align);
            }
            if res.tex_w == 0 || res.tex_h == 0 {
                gl.bind_texture(glow::TEXTURE_2D, None);
                return;
            }

            let effective_alpha = effective_oversample_alpha(mode, res.has_prev_frame, oversample_alpha);
            let prev_bind = if res.has_prev_frame {
                res.prev_texture
            } else {
                res.texture
            };

            // dGPU-gated ACNet F8B4 neural super-resolution path (auto-fallback to SGSR v1 on iGPUs)
            let mut effective_mode = mode;
            if mode == RayPostFxMode::NeuralAcnet {
                if res.is_dgpu && !res.acnet_failed {
                    if res.acnet.is_none() {
                        match AcnetGlPipeline::init(gl) {
                            Ok(pipe) => res.acnet = Some(pipe),
                            Err(err) => {
                                eprintln!("nx18-ray: ACNet GL init failed ({err}); falling back to SGSR v1");
                                res.acnet_failed = true;
                            }
                        }
                    }
                    if let Some(acnet) = res.acnet.as_mut() {
                        if acnet.run(
                            gl,
                            res.vao,
                            res.texture,
                            prev_bind,
                            res.tex_w,
                            res.tex_h,
                            effective_alpha,
                        ) {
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
                            return;
                        }
                        res.acnet_failed = true;
                    }
                }
                effective_mode = RayPostFxMode::Sgsr1;
            }

            gl.active_texture(glow::TEXTURE0);
            gl.bind_texture(glow::TEXTURE_2D, Some(res.texture));
            gl.active_texture(glow::TEXTURE1);
            gl.bind_texture(glow::TEXTURE_2D, Some(prev_bind));

            let vp = info.viewport_in_pixels();
            let params: [f32; 8] = [
                (effective_mode as u32) as f32,
                (frame_idx & 0xFFFF) as f32,
                1.0,
                effective_alpha,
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
            gl.active_texture(glow::TEXTURE1);
            gl.bind_texture(glow::TEXTURE_2D, None);
            gl.active_texture(glow::TEXTURE0);
            gl.bind_texture(glow::TEXTURE_2D, None);
        }
    }

    pub fn destroy(&mut self, gl: &glow::Context) {
        if let Some(res) = self.gl_res.take() {
            unsafe {
                if let Some(acnet) = res.acnet {
                    acnet.destroy(gl);
                }
                gl.delete_buffer(res.ubo);
                gl.delete_texture(res.prev_texture);
                gl.delete_texture(res.texture);
                gl.delete_vertex_array(res.vao);
                gl.delete_program(res.program);
            }
        }
    }
}

/// Gates temporal oversampling off whenever any stylistic or upscaling filter is active:
/// `prev_tex` stores raw pre-FX / un-upscaled pixels, so blending it against post-FX `curr`
/// would flicker toward unfiltered pixels on intermediate display refreshes.
pub(crate) fn effective_oversample_alpha(
    mode: RayPostFxMode,
    has_prev_frame: bool,
    oversample_alpha: f32,
) -> f32 {
    if mode == RayPostFxMode::Off && has_prev_frame {
        oversample_alpha.clamp(0.0, 0.5)
    } else {
        0.0
    }
}

pub fn make_paint_callback(
    renderer: Arc<Mutex<GlowPostFxRenderer>>,
    draw_rect: egui::Rect,
    mode: RayPostFxMode,
    oversample_alpha: f32,
) -> egui::PaintCallback {
    egui::PaintCallback {
        rect: draw_rect,
        callback: Arc::new(eframe::egui_glow::CallbackFn::new(move |info, painter| {
            if let Ok(mut guard) = renderer.lock() {
                guard.paint(painter.gl(), info, mode, oversample_alpha);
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
        assert_eq!(RayPostFxMode::from_id("sgsr"), RayPostFxMode::Sgsr1);
        assert_eq!(RayPostFxMode::from_id("catmull"), RayPostFxMode::CatmullRom);
        assert_eq!(RayPostFxMode::from_id("fsr"), RayPostFxMode::Fsr1);
        assert_eq!(RayPostFxMode::from_id("pixelart"), RayPostFxMode::OmniScale);
        assert_eq!(RayPostFxMode::from_id("neural"), RayPostFxMode::NeuralAcnet);
        assert_eq!(RayPostFxMode::from_id("unknown"), RayPostFxMode::Off);
        assert_eq!(RayPostFxMode::Cinema.next(), RayPostFxMode::Off);
        assert!(GL330_VERT.contains("out vec2 v_uv;"));
        assert!(GL330_FRAG.contains("in vec2 v_uv;"));
        assert!(GL330_FRAG.contains("uniform sampler2D tex;"));
        assert!(GL330_FRAG.contains("uniform sampler2D prev_tex;"));
    }

    #[test]
    fn oversample_alpha_disabled_for_all_stylistic_and_upscaling_modes() {
        for mode in RayPostFxMode::ALL {
            let alpha = effective_oversample_alpha(mode, true, 0.35);
            if mode == RayPostFxMode::Off {
                assert!((alpha - 0.35).abs() < 1e-6);
            } else {
                assert_eq!(
                    alpha, 0.0,
                    "mode {mode:?} must disable oversample_alpha so post-FX curr never flickers toward raw prev_tex"
                );
            }
        }
        assert_eq!(effective_oversample_alpha(RayPostFxMode::Off, false, 0.35), 0.0);
    }

    #[test]
    fn discrete_gpu_gate_accepts_dgpus_and_rejects_igpus() {
        assert!(is_discrete_gpu("NVIDIA Corporation", "NVIDIA GeForce RTX 5080/PCIe/SSE2"));
        assert!(is_discrete_gpu("NVIDIA Corporation", "GeForce GTX 1660 SUPER"));
        assert!(is_discrete_gpu("AMD", "AMD Radeon RX 7900 XTX"));
        assert!(is_discrete_gpu("Intel", "Intel(R) Arc(TM) A770 Graphics"));

        assert!(!is_discrete_gpu("ATI Technologies Inc.", "AMD Radeon(TM) Graphics"));
        assert!(!is_discrete_gpu("AMD", "AMD Custom GPU 0405 (radeonsi, vangogh, LLVM 17.0.6)"));
        assert!(!is_discrete_gpu("AMD", "AMD Radeon 780M Graphics"));
        assert!(!is_discrete_gpu("AMD", "AMD Radeon 890M Graphics"));
        assert!(!is_discrete_gpu("Intel", "Intel(R) Iris(R) Xe Graphics"));
        assert!(!is_discrete_gpu("Intel", "Intel(R) UHD Graphics 770"));
        assert!(!is_discrete_gpu("Apple", "Apple M4 Max"));
        assert!(!is_discrete_gpu("Mesa", "llvmpipe (LLVM 18.1.3, 256 bits)"));
    }

    #[test]
    fn acnet_ubo_packing_matches_trained_constant_identity() {
        let ubo = pack_acnet_ubos(ACNET_WEIGHTS_BYTES).expect("pack acnet weights");
        let prelu = |x: f32, a: f32| if x >= 0.0 { x } else { x * a };

        // Forward pass on constant luma = 0.500 using the EXACT UBO layout uploaded to GL
        let mut h = [0.0f32; 8];
        for og in 0..2 {
            for oc_l in 0..4 {
                let mut acc = ubo.head[72 + og * 4 + oc_l];
                for k in 0..9 {
                    acc += ubo.head[(k * 2 + og) * 4 + oc_l] * 0.5;
                }
                h[og * 4 + oc_l] = prelu(acc, ubo.head[80 + og * 4 + oc_l]);
            }
        }
        for bi in 0..4 {
            let b = &ubo.bodies[bi];
            let mut nxt = [0.0f32; 8];
            for og in 0..2 {
                for oc_l in 0..4 {
                    let mut acc = b[576 + og * 4 + oc_l];
                    for k in 0..9 {
                        for ig in 0..2 {
                            let m = (k * 4 + og * 2 + ig) * 16;
                            for ic_l in 0..4 {
                                acc += b[m + ic_l * 4 + oc_l] * h[ig * 4 + ic_l];
                            }
                        }
                    }
                    nxt[og * 4 + oc_l] = prelu(acc, b[584 + og * 4 + oc_l]);
                }
            }
            h = nxt;
        }
        let mut out = [0.0f32; 4];
        for oc_l in 0..4 {
            let mut acc = ubo.tail[288 + oc_l];
            for k in 0..9 {
                for ig in 0..2 {
                    let m = (k * 2 + ig) * 16;
                    for ic_l in 0..4 {
                        acc += ubo.tail[m + ic_l * 4 + oc_l] * h[ig * 4 + ic_l];
                    }
                }
            }
            out[oc_l] = acc + 0.5;
        }
        for (i, &v) in out.iter().enumerate() {
            assert!(
                (v - 0.5).abs() < 0.02,
                "ACNet subpixel {i} constant-0.5 check failed: got {v:.4} (expected ~0.500)"
            );
        }
    }
}
