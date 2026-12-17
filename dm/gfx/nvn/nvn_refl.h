// Shader reflection json → C arrays (A: PC chain reflection; B: reflection produced by translating the original Switch shaders, route = "B", output of tools/dmsh_build.py).
// Kinds added by B: SBUFP = storage buffer device pointer (NVN storage buffer slot); SUPPORT = Ryujinx auxiliary constants; C1 = the shader's own constant segment (c[1]);
//            DRV0 / DRV2 = NVN driver constant segments c[0] (storage buffer address table) / c[2] (texture and sampler handle table)
// The json names a binding's kind with a string, DMSH_KIND_* in dmsh_abi.h (one definition for the build and the host); nvn_refl.m maps each to one of the NVN_RB_* codes below, which only the host uses
// PC shader reflection json → C arrays (converted once when the shader is fetched; each draw only walks the arrays and does not touch NSDictionary / NSString).
// Unit test tests/t_refl.m computes the expectations by hand from real reflection.
#pragma once
#include <stdint.h>

enum { NVN_RB_CBUF = 1, NVN_RB_SAMP, NVN_RB_TEX, NVN_RB_IMG, NVN_RB_TBUF,
       NVN_RB_SBUFP, NVN_RB_SUPPORT, NVN_RB_C1, NVN_RB_DRV0, NVN_RB_DRV2, NVN_RB_SAMPT, NVN_RB_UBOP, NVN_RB_TEXU, NVN_RB_SAMPU, NVN_RB_SAMPI, NVN_RB_SBUFU, NVN_RB_TEXD, NVN_RB_SAMPD, NVN_RB_TEXA, NVN_RB_SAMPA, NVN_RB_GEOMETRY, NVN_RB_TEXP, NVN_RB_SAMPP, NVN_RB_TEXH, NVN_RB_SAMPH, NVN_RB_BORDER, NVN_RB_PUSH, NVN_RB_GMEM, NVN_RB_GMEML, NVN_RB_IMGU, NVN_RB_TBUFU, NVN_RB_CBSIZE, NVN_RB_SBUFQ, NVN_RB_TBIAS };
// IMGU / TBUFU: an image / a buffer texture whose handle the game keeps in uniform slot reg at byte off, as TEXU (Unreal Engine 5.4 on the Switch 2 keeps every image in c[3]). Read at encode time
// GMEM: the host's memory pool table for global memory the translator traced to no storage buffer (dmsh_abi.h DMSH_GMEM_MAP_*, nvn_mtl.m gmem_map_gpu): the shader may read, and with rw
// write, anything in any pool. GMEML: the write log of those stores (dmsh_abi.h DMSH_GMEM_LOG_*, nvn_mtl.m gml_take)
// TEXP / SAMPP: the texture / sampler pool as one array indexed by the handle's ID, for a handle the translator traced to no slot (dmsh_reflect.py pool_arrays): one argument buffer entry,
// the address of the buffer the replay keeps for the element type dtt / dpf and the pool bound at the draw (nvn_mtl.m pool_gpu). Mario Party Superstars' characters
// TEXA / SAMPA: an array of n handles in the driver table c2 that the shader indexes at run time (dmsh_reflect.py c2_array): element k = the texture / sampler of the slot whose c2 word lies
// at byte off + 8k (combined, else separate); words outside both tables give the dummy. Luigi's Mansion 3's shadow cascades
// TEXD / SAMPD: Ryujinx's fallback for a texture handle it cannot trace to one slot (handle type 4, <stage>_<t|tb|s>_cb0_40000000): an array of n textures / samplers indexed by
// the handle's texture / sampler ID (capped at n - 1); the replay binds slot k at element k and puts slot indices in c2 (profile key tex_dyn_slots, Octopath Traveler 0)
// BORDER: the shader's border colour block (dmsh_abi.h DMSH_BORDER_*), filled from its twin samplers (a sampler binding with bw set) by nvn_mtl.m encode_args
// SAMPI: the sampler ID is a constant in the shader (reg = the ID; Ryujinx's SeparateConstantSamplerHandle: the handle ORs a constant sampler into a bound texture, Monster Hunter Rise)
// UBOP: device pointer of compute-stage uniform slot r (the Maxwell compute stage reads uniforms via the c0 address table + global memory)   // SAMPT: the sampler is taken from the combined handle of texture slot r (high bits = sampler ID)   // Binding kind (type in the json); IMG = writable texture (D3D u_r, NVN image slot r); TBUF = typed buffer (D3D t_r Buffer<T>, buffer texture in NVN texture slot r)
enum { NVN_DPF_FLOAT = 0, NVN_DPF_UINT, NVN_DPF_SINT, NVN_DPF_DEPTH };            // Dummy texture pixel class (determined by msl_type)
enum { NVN_CT_FLOAT = 0, NVN_CT_UINT, NVN_CT_INT };                               // Vertex input component type
// Bindings of one shader: NVN gives a stage 32 texture and 32 sampler slots beside its uniform and storage buffers and images. OCTOPATH TRAVELER II's 3D world map material
// (UiMM_WorldMap3D) has a pixel shader with 30 textures, 30 samplers, 3 uniform buffers and the c1 / support / driver segments, 66 in all, which the old limit of 64 refused
// (the traveler selection drew its map black). The border colour twins (dmsh_rewrite.py border_emu) add one binding per sampler and the block: that shader has 97
#define NVN_REFL_MAXB 128
#define NVN_REFL_MAXARG 768   // argument buffer entries of one shader (an array binding takes n of them; a c2 handle array 301, with its samplers 602)
#define NVN_REFL_MAXV 32

typedef struct {
    uint8_t kind, rw;        // rw: storage buffer access is read_write / write / device
    uint8_t dtt, dpf;        // Dummy texture when the texture slot is unbound: MTLTextureType value, pixel class
    uint16_t reg, aid;       // D3D register number, index within the argument buffer
    uint16_t off;            // TEXU / SAMPU: byte offset of the handle within the uniform buffer; SBUFU: of the 64-bit storage buffer address
    uint16_t n;              // TEXD / SAMPD, TEXA / SAMPA, and TEXU / SAMPU arrays (element k = the handle at byte 8k of the uniform buffer): array length (argument buffer entries aid .. aid + n - 1)
    uint16_t soff;           // TEXA / SAMPA: c2 byte of a separate sampler word ORed into every element's handle (handle type 1), 0 = none; TEXU / SAMPU / TBUFU: byte of the other word ORed into the handle (handle type 1) + 1, in uniform slot sreg (DMSH_SREG_C2: SAMPU's sampler is the word at that c2 byte), 0 = none
    uint8_t sreg;
    uint8_t f1d;             // TEX: read by 1D integer fetches as 2D rows of 16384 texels (dmsh_build.py "fetch1d"): a buffer texture here is bound as such rows (nvn_mtl.m tbuf_as_2d)
    uint8_t atom;            // IMG: the shader runs image atomics on it (dmsh_build.py "atomic"): the texture must allow Metal's texture atomics (nvn_mtl.m dummy_img_atomic); 2: 64-bit ones (texture2d<ulong>, an RG32Uint texture: pf_atomic)
    uint16_t fixw;           // CBUF: the slot's words the shader reads at fixed offsets, from its start to the end of the highest (dmsh_reflect.py "fixed"): a binding shorter than that is encoded with zeros up to there (nvn_mtl.m ub_padded)
    uint8_t bw;              // SAMP / SAMPT / SAMPU / SAMPI: a twin sampler for border colours (dmsh_rewrite.py border_emu), its bit in the BORDER block + 1; 0 = an ordinary sampler binding
    uint16_t tbx;            // IMG / IMGU / TBUF / TBUFU: a buffer image's or buffer texture's index in the shader's offset table (TBIAS, dmsh_abi.h DMSH_TBIAS_BANK) + 1, whose coordinates the shader moves by it
                             // (nvn_mtl.m tbuf_lead); TEXD / TEXA of buffer textures: element 0's, element k's at tbx - 1 + k; 0 = none
} nvn_rbind;
// The readable-tile tables of Merge B step 2 (readable-tile version <key>_bf, dmsh_fetch.py), in two parts that a shader has only when it has an entry in them.
// Fragment (nvn_refl_fc): the i-th of nvn_refl.nfc redirectable samples reads texture slot fc_reg[i] at interpolated output fc_locn[i]; fc_mixed is a bit per texture slot 0-255 with
// mixed use (such a slot must not be redirected to read the tile; slots 128+ are separate texture binds, NVN_SEPTEX_SLOT0); a pixel-position sample i (nvn_refl.fc_fpos) reads at
// (gl_FragCoord.x * U, gl_FragCoord.y * V), fc_scale[i] = {U, V} as uniform references (slot << 16) | (vector 0..4095 << 2) | component, and its fc_locn is 0xff.
// Vertex (nvn_refl_uv): .xy of interpolated output locn is taken as-is from attribute uv_attr[locn] (-1 = no), or .x / .y = fma(.x / .y of attribute uv_aff_attr[locn], scale, offset)
// with uv_aff[locn] = [sx, ox, sy, oy] as uniform references (-1 = no)
typedef struct { uint64_t fc_mixed[4]; uint32_t fc_scale[32][2]; uint8_t fc_reg[32], fc_locn[32]; } nvn_refl_fc;
typedef struct { uint32_t uv_aff[32][4]; int8_t uv_attr[32], uv_aff_attr[32]; } nvn_refl_uv;
// The tables of a shader that has none: all 0, and uv_attr and uv_aff_attr all -1. Shared by every such shader and never written (nvn_refl_fcw / nvn_refl_uvw give a shader its own to write)
extern const nvn_refl_fc nvn_refl_fc_none;
extern const nvn_refl_uv nvn_refl_uv_none;
typedef struct { uint8_t reg; uint16_t off; } nvn_gptr;   // a raw pointer source: NVN storage slot reg, byte off (nvn_refl.gptr)
typedef struct {
    int nb, abi, nv;         // Binding count, argument buffer slot, vertex input count
    // The bindings: nb of them in the shader's tail block (nvn_refl_from_json), not a fixed array of NVN_REFL_MAXB. That array and the readable-tile tables were embedded in every shader loaded,
    // 3,232 of the struct's 3,544 bytes and mostly empty (t_refl's round trip: NieR:Automata's library holds 454 bytes a shader in tails, Persona 5 Royal's 687), which Persona 5 Royal's
    // 30,357 prewarmed shaders made about 100 MB. Every reader stops at nb. DM_NVN_REFL_FIXED=1 gives every shader NVN_REFL_MAXB entries and both tables of its own, as before (zeros past nb)
    nvn_rbind *b;
    const nvn_refl_fc *fc;   // the readable-tile tables: the shader's own in its tail block when it has an entry in that part, else &nvn_refl_fc_none / &nvn_refl_uv_none. Never NULL once
    const nvn_refl_uv *uv;   // nvn_refl_init or nvn_refl_from_json ran
    void *tail;              // the one malloc'd block that holds the shader's own tables (fc, then uv) and then its bindings (NULL: none); nvn_refl_free releases it with c1
    uint16_t cap;            // bindings b has room for (nb at most, but NVN_REFL_MAXB with DM_NVN_REFL_FIXED=1 or after nvn_refl_reserve)
    struct { uint8_t loc, ct, nvn, sh[3]; } v[NVN_REFL_MAXV];   // loc: Metal vertex attribute slot (DXBC input register); nvn: NVN vertex attribute number (the n of HLSL semantic ATTRn);
                                                                // sh[ct]: Metal attribute index of the input's shadow of that component type in the <key>_bv library (0xff = none; dmsh_vin.py)
    uint8_t has_vin;         // has a shadow-input library <key>_bv (nvn_mtl.m vin_fn)
    uint16_t tg[3];          // Compute thread group size (none = 0)
    uint32_t tg_spill;       // Compute: threadgroup memory bytes per workgroup the shader takes from a device buffer at DMSH_TG_SLOT (dmsh_rewrite.py tg_spill; 0 = none)
    uint32_t loop_sites;     // Compute: number of contained loop sites, including helpers (dmsh_rewrite.py compute_loops); 0: no containment state to bind
    uint8_t mesh_spill;      // Mesh: the stage array is a device slice of a scratch buffer bound at DMSH_MESH_SCRATCH_SLOT (dmsh_meshstage.py to_stage; nvn_geometry.inc mesh_scratch)
    struct { uint8_t reg; uint16_t word; uint32_t value; } first[4]; uint8_t nfirst;   // Stores to storage buffer words the host makes before each dispatch (dmsh_rewrite.py first_store)
    uint8_t route_b, has_c1; // Route B; has a c1 constant segment
    uint8_t bindless;        // Has TEXU / SAMPU bindings (which texture is read is known only at replay time)
    uint8_t border;          // index in b of the BORDER binding + 1, 0 = none
    uint8_t dyn;             // Has TEXD / SAMPD bindings: c2's texture and sampler tables hold slot indices for this shader
    uint16_t tbias_n;        // The offset table's length in entries (its TBIAS binding; dmsh_abi.h DMSH_TBIAS_BANK), 0 = none
    uint8_t pool;            // Has TEXP / SAMPP bindings (it also sets bindless): its argument block holds pool addresses, which change when a pool is rebuilt
    uint8_t htab;            // Has TEXH / SAMPH bindings (tables of a uniform buffer's handles, nvn_mtl.m htab_gpu; it also sets bindless): likewise
    uint8_t drv_read[3];     // B: reads driver segments c0 / c2 at runtime (indices 0, 2; gathered statically from the MSL at packaging time, tools/dmsh_reflect.py drv_reads)
    uint16_t c1_len;         // Length of the c1 constant segment (B; 0 / 256 / 512 / 768 across the whole library)
    // For the fully-covering-first-draw proof (dmsh_reflect.py raster_facts; missing field = not provable): vertex - position xyz from attribute pos_attr (-1 = no) with optional affine scale/bias and z source (pos_kind 1, or legacy pos_attr>=0 with pos_kind 0), or deterministic [[vertex_id]] table pos_vid[6][4] (pos_kind 2);
    // fragment - may discard, writes sample_mask, implicit-LOD sample_compare (scmp_implicit), bitmap of the color numbers written
    int8_t pos_attr; uint8_t pos_w1, pos_kind, pos_z_kind, pos_z_ubo[3], scmp_implicit, may_discard, writes_smask, color_mask, color_known;   // color_known: the color list was recorded at packaging (color_mask can be trusted)
    float pos_scale[3], pos_bias[3];
    float (*pos_vid)[4];     // pos_kind == 2: 6x4 clip-space vertices for [[vertex_id]] 0..5, malloc'd by nvn_refl_from_json (NULL otherwise)
    uint8_t fcols, ucols, scols, fcols_known;   // fragment: bitmaps of the colour outputs main0 declares float, unsigned and signed (dmsh_reflect.py raster_facts float_colors, uint_colors, sint_colors); a target of another class takes the typed-output entry point (nvn_mtl.m pso_cls)
    uint8_t reads_prim_id;   // fragment: reads the primitive ID, so its pipelines are built whole (nvn_mtl.m pso_build_ex)
    uint8_t pos_far;         // vertex: gl_Position z = w (dmsh_reflect.py far_plane): drawn with a depth bias past the far value and depth clamping (nvn_mtl.m draw)
    // fragment: the SPH's output map (word 18, dmsh_build.py ps_omap): 4 bits per colour output, R G B A from the low bit; the GPU writes only these components of the target.
    // omap_known: recorded at packaging (libraries of an older chain have none and get no component mask)
    uint32_t omap; uint8_t omap_known;
    // Merge B step 2 (readable-tile version <key>_bf, dmsh_fetch.py; the tables are in fc and uv): fragment - nfc redirectable samples, nfo outputs (each with color number fo_color),
    // up to 8 (S2Arm 69f75818: G-buffer decals and lights that write 5 or 6 targets)
    uint8_t nfc, nfo, fo_color[8];
    // Projective samples (dmsh_fetch.py 'proj'): fragment - bit i: the i-th redirectable sample reads at in.m_X.xy / in.m_X.w (X = fc->fc_locn[i]); vertex - bit K: interpolated output K is the
    // clip → screen varying ((x + w) / 2, (w − y) / 2, ·, w) of gl_Position in every entry point (dmsh_fetch.py screen_varyings)
    uint32_t fc_proj, scr_locn;
    // NDC samples (dmsh_fetch.py 'ndc', S2Arm 4804ac50): fragment - bit i: the i-th redirectable sample (also in fc_proj) reads at fma(in.m_X.x / in.m_X.w, 0.5, 0.5),
    // fma(in.m_X.y / in.m_X.w, -0.5, 0.5), the clip position's NDC as a screen UV; vertex - bit K: interpolated output K is gl_Position itself (.x, .y, .w) in every entry point
    // (dmsh_fetch.py screen_positions, the reflection's screen_pos)
    uint32_t fc_ndc, scr_pos;
    // Pixel-position samples (dmsh_fetch.py 'frag_pos'): bit i: the i-th redirectable sample reads at the pixel position times fc->fc_scale[i]
    uint32_t fc_fpos;
    // Direct pixel-coordinate integer texelFetch samples (dmsh_fetch.py coord:'frag_pix', W63-3): bit i reads at int2(gl_FragCoord.xy), 1:1 attachment coords (fc_locn == 0xfd)
    uint32_t fc_fpix;
    // Tiled-barrier samples (dmsh_fetch.py 'tiled', upstream NXNative c52ab2d0f): bit i: the i-th redirectable sample reads the tile only after the game's ORDER_FRAGMENTS_TILED
    // barrier (nvn_mtl.m fb_tile_plan); its fc_locn is 0xfe
    uint32_t fc_tiled;
    // gmem_map's fixed pointer sources (dmsh_reflect.py gptr_sites; upstream f15d65850), read before argument-block reuse as well as a fresh encode (nvn_mtl.m gmem_discover): ngptr of
    // them (DMSH_GPTR_MAX at most) in a block malloc'd by nvn_refl_from_json, NULL without any. Upstream embeds a 64-entry array; here it would add 196 bytes to every shader loaded
    // (the tail block's reason, above), and most shaders have none
    uint8_t ngptr; nvn_gptr *gptr;
    uint8_t *c1;             // c1 constant segment as-is (B): c1_len bytes, malloc'd by nvn_refl_from_json (NULL without one). It was a 4 KB array; Hyrule Warriors: Age of Calamity has 6 KB segments (its soldiers' vertex shaders)
} nvn_refl;

// An empty reflection (no bindings, the shared empty tables); what a shader that is not loaded from a json starts with
void nvn_refl_init(nvn_refl *r);
// Releases the tail block and c1 and leaves r as nvn_refl_init does. r must be zeroed, initialized or filled by nvn_refl_from_json
void nvn_refl_free(nvn_refl *r);
// Gives r room for cap bindings (b[0..nb) kept) and, with own, both tables of its own (their entries kept): for a shader made by hand (NvShader's init, the unit tests). 0 on allocation failure
int nvn_refl_reserve(nvn_refl *r, int cap, int own);
// r's own tables for writing, made first when r has none (a shader made by hand, the unit tests); NULL on allocation failure
nvn_refl_fc *nvn_refl_fcw(nvn_refl *r);
nvn_refl_uv *nvn_refl_uvw(nvn_refl *r);
// The layout nvn_refl_from_json gives: 1 the fixed one (DM_NVN_REFL_FIXED=1: NVN_REFL_MAXB bindings and both tables of its own for every shader), 0 the tail at its real length. Read from the
// environment once; t_refl sets it to convert one library both ways (-1 reads the environment again)
int nvn_refl_fixed(void);
void nvn_refl_set_fixed(int fixed);
// Shaders holding a tail block now, and the block bytes (the memory line)
void nvn_refl_stats(uint64_t *tails, uint64_t *bytes);
#ifdef __OBJC__
#import <Foundation/Foundation.h>
// 0 on success; on failure returns non-0 and writes the reason into err (unknown binding type, fixed-length limit exceeded, missing field). out must be zeroed, initialized or filled by an
// earlier call (what it holds is released first); on failure it is left as nvn_refl_init does
int nvn_refl_from_json(NSDictionary *j, nvn_refl *out, char *err, int errlen);
#endif
