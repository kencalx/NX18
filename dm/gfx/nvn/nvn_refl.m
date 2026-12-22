// Shader reflection json (B: produced by translating the original Switch shaders, output of tools/dmsh_build.py) → C arrays (nvn_refl.h), the bindings and readable-tile tables in a tail block of their real size
#import "nvn_refl.h"
#include "dmsh_abi.h"   // the binding kinds the build writes (DMSH_KIND_*)
#import <Metal/Metal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Dummy texture type: same prefix rules as the original dummy_tex (an unbound texture slot reads 0 per D3D semantics)
static void dummy_kind(NSString *t, uint8_t *tt, uint8_t *pf) {
    MTLTextureType y = MTLTextureType2D;
    // A multisample slot (texelFetch of a multisample texture: URP's CopyDepth reads its MSAA depth through texture2d_ms) is its own type; read as 2D, the multisample
    // texture bound there was reported as a type mismatch, and the slot's dummy and handle pools took 2D textures, which Metal does not accept in it
    if ([t hasPrefix:@"texture2d_ms_array"] || [t hasPrefix:@"depth2d_ms_array"]) y = MTLTextureType2DMultisampleArray;
    else if ([t hasPrefix:@"texture2d_ms"] || [t hasPrefix:@"depth2d_ms"]) y = MTLTextureType2DMultisample;
    else if ([t hasPrefix:@"texture2d_array"] || [t hasPrefix:@"depth2d_array"]) y = MTLTextureType2DArray;
    else if ([t hasPrefix:@"texturecube_array"] || [t hasPrefix:@"depthcube_array"]) y = MTLTextureTypeCubeArray;
    else if ([t hasPrefix:@"texturecube"] || [t hasPrefix:@"depthcube"]) y = MTLTextureTypeCube;
    else if ([t hasPrefix:@"texture3d"]) y = MTLTextureType3D;
    else if ([t hasPrefix:@"texture1d_array"]) y = MTLTextureType1DArray;
    else if ([t hasPrefix:@"texture1d"]) y = MTLTextureType1D;
    else if ([t hasPrefix:@"texture_buffer"]) y = MTLTextureTypeTextureBuffer;
    *tt = (uint8_t)y;
    *pf = [t hasPrefix:@"depth"] ? NVN_DPF_DEPTH : [t containsString:@"<uint"] || [t containsString:@"<ulong"] ? NVN_DPF_UINT : [t containsString:@"<int"] ? NVN_DPF_SINT : NVN_DPF_FLOAT;
}

// array<element, n> → n and the element type (0 and the type itself for anything else)
static int arr_len(NSString *ty, NSString **el) {
    *el = ty;
    if (![ty isKindOfClass:[NSString class]] || ![ty hasPrefix:@"array<"] || ![ty hasSuffix:@">"]) return 0;
    NSRange c = [ty rangeOfString:@", " options:NSBackwardsSearch];
    if (c.location == NSNotFound) return 0;
    *el = [ty substringWithRange:NSMakeRange(6, c.location - 6)];
    return [[ty substringWithRange:NSMakeRange(NSMaxRange(c), ty.length - 1 - NSMaxRange(c))] intValue];
}

// Whether a storage buffer binding may be written: current B reflection carries the translator's write flag ("rw"); old samples without it fall back to SPIRV-Cross's const device qualifier.
static int sbuf_rw(NSDictionary *b) { id rw = b[@"rw"]; if (rw) return [rw boolValue]; id ty = b[@"msl_type"]; return !([ty isKindOfClass:[NSString class]] && [ty hasPrefix:@"const "]); }
static inline int hex_nib(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

const nvn_refl_fc nvn_refl_fc_none;
const nvn_refl_uv nvn_refl_uv_none = { .uv_attr = { [0 ... 31] = -1 }, .uv_aff_attr = { [0 ... 31] = -1 } };
static _Atomic int g_fixed = -1;
static _Atomic uint64_t g_tails, g_tail_bytes;
int nvn_refl_fixed(void) { int f = atomic_load(&g_fixed); if (f < 0) { const char *e = getenv("DM_NVN_REFL_FIXED"); f = e && atoi(e) == 1; atomic_store(&g_fixed, f); } return f; }
void nvn_refl_set_fixed(int fixed) { atomic_store(&g_fixed, fixed < 0 ? -1 : !!fixed); }
void nvn_refl_stats(uint64_t *tails, uint64_t *bytes) { *tails = atomic_load(&g_tails); *bytes = atomic_load(&g_tail_bytes); }
// The tail block: the shader's own fragment tables, then its own vertex tables (each 8-byte aligned, as malloc gives and their sizes keep), then its bindings, last, so that a read past
// the end of b runs off the block (Guard Malloc catches it)
_Static_assert(sizeof(nvn_refl_fc) % 8 == 0 && sizeof(nvn_refl_uv) % 8 == 0, "tail block parts stay 8-byte aligned");
static size_t tail_size(int cap, int own_fc, int own_uv) { return (own_fc ? sizeof(nvn_refl_fc) : 0) + (own_uv ? sizeof(nvn_refl_uv) : 0) + (size_t)cap * sizeof(nvn_rbind); }
static void tables_none(nvn_refl *r) { r->fc = &nvn_refl_fc_none; r->uv = &nvn_refl_uv_none; }
static void tail_drop(nvn_refl *r) {
    if (r->tail) { atomic_fetch_sub(&g_tails, 1); atomic_fetch_sub(&g_tail_bytes, tail_size(r->cap, r->fc != &nvn_refl_fc_none, r->uv != &nvn_refl_uv_none)); free(r->tail); }
    r->tail = NULL; r->b = NULL; r->cap = 0; tables_none(r);
}
// Makes a tail block with room for cap bindings holding b[0..nb), and the tables *fc / *uv when own_fc / own_uv; replaces r's. 0 on allocation failure (r unchanged)
static int tail_make(nvn_refl *r, int cap, const nvn_rbind *b, int nb, int own_fc, const nvn_refl_fc *fc, int own_uv, const nvn_refl_uv *uv) {
    size_t sz = tail_size(cap, own_fc, own_uv);
    if (!sz) { tail_drop(r); return 1; }
    uint8_t *t = calloc(1, sz), *at = t; if (!t) return 0;
    nvn_refl_fc *tfc = own_fc ? (nvn_refl_fc *)at : NULL; if (own_fc) { memcpy(tfc, fc, sizeof *fc); at += sizeof *fc; }
    nvn_refl_uv *tuv = own_uv ? (nvn_refl_uv *)at : NULL; if (own_uv) { memcpy(tuv, uv, sizeof *uv); at += sizeof *uv; }
    if (nb) memcpy(at, b, (size_t)nb * sizeof *b);
    tail_drop(r);
    r->tail = t; r->cap = (uint16_t)cap; r->b = cap ? (nvn_rbind *)at : NULL;
    r->fc = own_fc ? tfc : &nvn_refl_fc_none; r->uv = own_uv ? tuv : &nvn_refl_uv_none;
    atomic_fetch_add(&g_tails, 1); atomic_fetch_add(&g_tail_bytes, sz);
    return 1;
}
void nvn_refl_init(nvn_refl *r) { memset(r, 0, sizeof *r); tables_none(r); }
void nvn_refl_free(nvn_refl *r) { tail_drop(r); free(r->c1); free(r->gptr); free(r->pos_vid); nvn_refl_init(r); }
static int reserve(nvn_refl *r, int cap, int own_fc, int own_uv) {
    if (!r->fc) r->fc = &nvn_refl_fc_none;   // a zeroed struct
    if (!r->uv) r->uv = &nvn_refl_uv_none;
    int nb = r->nb < 0 ? 0 : r->nb > r->cap ? r->cap : r->nb, have_fc = r->fc != &nvn_refl_fc_none, have_uv = r->uv != &nvn_refl_uv_none;
    own_fc |= have_fc; own_uv |= have_uv;
    if (cap < r->cap) cap = r->cap;
    if (cap > NVN_REFL_MAXB) cap = NVN_REFL_MAXB;
    if (cap == r->cap && own_fc == have_fc && own_uv == have_uv) return 1;
    return tail_make(r, cap, r->b, nb, own_fc, r->fc, own_uv, r->uv);
}
int nvn_refl_reserve(nvn_refl *r, int cap, int own) { return reserve(r, cap, own, own); }
nvn_refl_fc *nvn_refl_fcw(nvn_refl *r) { return reserve(r, r->cap, 1, 0) ? (nvn_refl_fc *)r->fc : NULL; }
nvn_refl_uv *nvn_refl_uvw(nvn_refl *r) { return reserve(r, r->cap, 0, 1) ? (nvn_refl_uv *)r->uv : NULL; }
int nvn_refl_from_json(NSDictionary *j, nvn_refl *o, char *err, int errlen) {
    nvn_refl_free(o);
    // Converted into whole-size arrays on the stack, then moved into a tail block of the real size (refl_done)
    nvn_rbind bt[NVN_REFL_MAXB]; nvn_refl_fc fct = nvn_refl_fc_none, *F = &fct; nvn_refl_uv uvt = nvn_refl_uv_none, *U = &uvt;
    memset(bt, 0, sizeof bt); o->b = bt;
    #define FAIL(...) do { free(o->c1); free(o->gptr); free(o->pos_vid); nvn_refl_init(o); snprintf(err, errlen, __VA_ARGS__); return 1; } while (0)
    if (![j[@"route"] isEqual:@"B"]) FAIL("not a B reflection (route ≠ B; route A / PC-chain reflection is retired)");
    {   // Translated original Switch shaders: kind and NVN slot number are already parsed from the MSL member names by dmsh_build.py
        NSArray *bs = j[@"bindings"];
        if (![bs isKindOfClass:[NSArray class]]) FAIL("missing bindings");
        if (bs.count > NVN_REFL_MAXB) FAIL("%lu bindings, over the limit %d", (unsigned long)bs.count, NVN_REFL_MAXB);
        o->route_b = 1; o->abi = 0;   // spirv-cross set 0 → [[buffer(0)]]
        for (NSDictionary *b in bs) {
            NSString *k = b[@"kind"]; nvn_rbind *r = &o->b[o->nb];
            id rg = b[@"reg"]; int reg = [rg isKindOfClass:[NSNumber class]] ? [rg intValue] : -1, aid = [b[@"arg_id"] intValue];
            r->aid = (uint16_t)aid; r->reg = reg < 0 ? 0 : (uint16_t)reg;
            NSString *nm = b[@"msl_name"], *ty = b[@"msl_type"];
            // Ryujinx's fallback for a handle it cannot trace to one slot (handle type 4: <stage>_<t|tb|s>_cb0_40000000, declared array<element, n>); the build leaves it without a slot
            // ('tbuf' / 'tex' with no reg, '?' for the samplers). Octopath Traveler 0's vertex shaders pick one of several c2 table slots at run time (61 shaders, slots 0-10)
            NSString *el; int n = arr_len(ty, &el);
            if ([nm isKindOfClass:[NSString class]] && [nm hasSuffix:@"_cb0_40000000"] && [ty isKindOfClass:[NSString class]] && [ty hasPrefix:@"array<"] && [ty hasSuffix:@">"]) {
                if (n < 1 || n > 32) FAIL("B binding %s: array of %d", nm.UTF8String, n);
                if ([el hasPrefix:@"sampler"]) r->kind = NVN_RB_SAMPD;
                else if ([el hasPrefix:@"texture_buffer"]) { r->kind = NVN_RB_TEXD; r->dtt = (uint8_t)MTLTextureTypeTextureBuffer; uint8_t tt; dummy_kind(el, &tt, &r->dpf); }
                else if ([el hasPrefix:@"texture"] || [el hasPrefix:@"depth"]) { r->kind = NVN_RB_TEXD; dummy_kind(el, &r->dtt, &r->dpf); }
                else FAIL("B binding %s: dynamic handle array of %s", nm.UTF8String, el.UTF8String);
                id dx = b[@"tbx"];   // an array of buffer textures: its first element's entry in the offset table, the rest following it (dmsh_reflect.py buffer_image_bias)
                if (dx) { int x = [dx intValue]; if (x < 0 || x + n > DMSH_TBIAS_SLOTS || r->dtt != (uint8_t)MTLTextureTypeTextureBuffer) FAIL("B binding %s: offset table entries %d + %d of an array that is not of buffer textures", nm.UTF8String, x, n);
                    r->tbx = (uint16_t)(x + 1); }
                r->n = (uint8_t)n; o->dyn = 1; o->nb++; continue;
            }
            if ([k isEqualToString:@DMSH_KIND_CBUF]) { int fx = [b[@"fixed"] intValue]; if (fx < 0 || fx > 65536 || fx % 4) FAIL("B binding %s: %d bytes read at fixed offsets", nm.UTF8String, fx);
                r->kind = NVN_RB_CBUF; r->fixw = (uint16_t)(fx / 4); }
            else if ([k isEqualToString:@DMSH_KIND_SAMP]) r->kind = NVN_RB_SAMP;
            else if ([k isEqualToString:@DMSH_KIND_SAMP_TEX]) r->kind = NVN_RB_SAMPT;
            else if ([k isEqualToString:@DMSH_KIND_TEX]) { r->kind = NVN_RB_TEX; dummy_kind(b[@"msl_type"], &r->dtt, &r->dpf); r->f1d = [b[@"fetch1d"] boolValue]; }
            // An array of them (array<element, n>): the handles of a uniform buffer the shader indexes at run time (Ryujinx's texture array from a buffer, handle 0: the index is the handle's
            // byte offset ÷ 8, an NVN handle being 64-bit). Paper Mario: The Thousand-Year Door's reflection shaders: array<texture2d<float>, 32> fp_t2d_cb14_0, the handles of uniform slot 11
            else if ([k isEqualToString:@DMSH_KIND_TEX_UBO]) { r->kind = NVN_RB_TEXU; dummy_kind(el, &r->dtt, &r->dpf); r->off = (uint16_t)[b[@"off"] intValue]; o->bindless = 1;
                if (b[@"soff"]) { r->soff = (uint16_t)([b[@"soff"] intValue] + 1); r->sreg = (uint8_t)[b[@"sreg"] intValue]; }
                if (n) { if (n > 32) FAIL("B binding %s: array of %d", nm.UTF8String, n); r->n = (uint8_t)n; } }
            else if ([k isEqualToString:@DMSH_KIND_SAMP_UBO]) { r->kind = NVN_RB_SAMPU; r->off = (uint16_t)[b[@"off"] intValue]; o->bindless = 1;
                if (b[@"soff"]) { r->soff = (uint16_t)([b[@"soff"] intValue] + 1); r->sreg = (uint8_t)[b[@"sreg"] intValue]; }
                if (n) { if (n > 32) FAIL("B binding %s: array of %d", nm.UTF8String, n); r->n = (uint8_t)n; } }
            else if ([k isEqualToString:@DMSH_KIND_SAMP_ID]) r->kind = NVN_RB_SAMPI;
            // The pools, indexed by the handle's IDs (nvn_refl.h TEXP / SAMPP): which texture is read is known only when the GPU runs the draw
            else if ([k isEqualToString:@DMSH_KIND_TEX_POOL]) { r->kind = NVN_RB_TEXP; dummy_kind(b[@"elem"], &r->dtt, &r->dpf); r->f1d = [b[@"fetch1d"] boolValue]; o->bindless = o->pool = 1; }
            else if ([k isEqualToString:@DMSH_KIND_SAMP_POOL]) { r->kind = NVN_RB_SAMPP; o->bindless = o->pool = 1; }
            // A table of the handles in a uniform buffer (nvn_refl.h TEXH / SAMPH)
            else if ([k isEqualToString:@DMSH_KIND_TEX_HTAB] || [k isEqualToString:@DMSH_KIND_SAMP_HTAB]) { int samp = [k isEqualToString:@DMSH_KIND_SAMP_HTAB];
                r->kind = samp ? NVN_RB_SAMPH : NVN_RB_TEXH; if (!samp) dummy_kind(b[@"elem"], &r->dtt, &r->dpf); r->off = (uint16_t)[b[@"off"] intValue]; o->bindless = o->htab = 1;
                if (b[@"soff"]) { r->soff = (uint16_t)([b[@"soff"] intValue] + 1); r->sreg = (uint8_t)[b[@"sreg"] intValue]; } }
            else if ([k isEqualToString:@DMSH_KIND_TEX_C2A] || [k isEqualToString:@DMSH_KIND_SAMP_C2A]) {   // driver-table handles (nvn_refl.h TEXA / SAMPA)
                int words = (DMSH_C2_SAMP + DMSH_C2_ROW * DMSH_C2_SEP_SLOTS) / DMSH_C2_ROW, soff = [b[@"soff"] intValue];   // one element per c2 handle word (Program.cs C2HandleWords)
                int off = [b[@"off"] intValue];
                if (!n && [k isEqualToString:@DMSH_KIND_TEX_C2A] && [ty isKindOfClass:[NSString class]] &&
                    ([ty hasPrefix:@"texture"] || [ty hasPrefix:@"depth"]) &&
                    off >= DMSH_C2_SAMP && off < DMSH_C2_SAMP + DMSH_C2_ROW * DMSH_C2_SEP_SLOTS && off % DMSH_C2_ROW == 0) n = 1;
                if (n < 1 || n > words) FAIL("B binding %s: array of %d", nm.UTF8String, n);
                if (soff < 0 || soff % DMSH_C2_ROW || soff >= DMSH_C2_SAMP + DMSH_C2_ROW * DMSH_C2_SEP_SLOTS) FAIL("B binding %s: sampler word at c2 byte %#x", nm.UTF8String, soff);
                r->kind = [k isEqualToString:@DMSH_KIND_TEX_C2A] ? NVN_RB_TEXA : NVN_RB_SAMPA; r->n = (uint16_t)n; r->off = (uint16_t)off; r->soff = (uint16_t)soff;
                if (r->kind == NVN_RB_TEXA) dummy_kind(el, &r->dtt, &r->dpf);
            }
            else if ([k isEqualToString:@DMSH_KIND_IMG]) { r->kind = NVN_RB_IMG; dummy_kind(b[@"msl_type"], &r->dtt, &r->dpf);   // rw: the shader writes it (access::write / read_write; a load-only view of the slot is not)
                r->rw = [ty isKindOfClass:[NSString class]] && ([ty containsString:@"access::write"] || [ty containsString:@"access::read_write"]); r->atom = [b[@"atomic"] boolValue] ? ([ty isKindOfClass:[NSString class]] && [ty containsString:@"<ulong"] ? 2 : 1) : 0; }   // 2: 64-bit atomics (texture2d<ulong>)
            else if ([k isEqualToString:@DMSH_KIND_TBUF]) { r->kind = NVN_RB_TBUF; uint8_t tt; dummy_kind(b[@"msl_type"], &tt, &r->dpf); }
            else if ([k isEqualToString:@DMSH_KIND_IMG_UBO]) { r->kind = NVN_RB_IMGU; dummy_kind(b[@"msl_type"], &r->dtt, &r->dpf); r->off = (uint16_t)[b[@"off"] intValue]; o->bindless = 1;
                r->rw = [ty isKindOfClass:[NSString class]] && ([ty containsString:@"access::write"] || [ty containsString:@"access::read_write"]); r->atom = [b[@"atomic"] boolValue] ? ([ty isKindOfClass:[NSString class]] && [ty containsString:@"<ulong"] ? 2 : 1) : 0; }   // 2: 64-bit atomics (texture2d<ulong>)
            else if ([k isEqualToString:@DMSH_KIND_TBUF_UBO]) { r->kind = NVN_RB_TBUFU; uint8_t tt; dummy_kind(b[@"msl_type"], &tt, &r->dpf); r->off = (uint16_t)[b[@"off"] intValue]; o->bindless = 1;
                if (b[@"soff"]) { r->soff = (uint16_t)([b[@"soff"] intValue] + 1); r->sreg = (uint8_t)[b[@"sreg"] intValue]; } }   // the handle's other word (upstream 44b8ab17b)
            else if ([k isEqualToString:@DMSH_KIND_SBUF]) { r->kind = NVN_RB_SBUFP; r->rw = sbuf_rw(b); }
            else if ([k isEqualToString:@DMSH_KIND_UBO_PTR]) r->kind = NVN_RB_UBOP;
            else if ([k isEqualToString:@DMSH_KIND_SBUF_UBO]) { r->kind = NVN_RB_SBUFU; r->rw = sbuf_rw(b); r->off = (uint16_t)[b[@"off"] intValue]; }
            else if ([k isEqualToString:@DMSH_KIND_SBUF_PUSH]) { r->kind = NVN_RB_SBUFQ; r->rw = sbuf_rw(b); r->off = (uint16_t)[b[@"off"] intValue]; }
            else if ([k isEqualToString:@DMSH_KIND_GEOMETRY]) { if (reg < 0 || reg > 4) FAIL("invalid geometry helper slot"); r->kind = NVN_RB_GEOMETRY; }
            else if ([k isEqualToString:@DMSH_KIND_SUPPORT]) r->kind = NVN_RB_SUPPORT;
            else if ([k isEqualToString:@DMSH_KIND_GMEM_MAP]) {
                r->kind = NVN_RB_GMEM; r->rw = [b[@"rw"] boolValue];
                _Static_assert(DMSH_GPTR_MAX <= UINT8_MAX, "nvn_refl.ngptr counts at most DMSH_GPTR_MAX sources");
                id sources = b[@"pointers"];   // the raw pointer sources (upstream f15d65850): none in libraries of an older translator
                if (sources && (![sources isKindOfClass:[NSArray class]] || [sources count] > DMSH_GPTR_MAX || o->gptr)) FAIL("B binding %s: invalid or duplicate raw pointer sources", nm.UTF8String);
                nvn_gptr gp[DMSH_GPTR_MAX]; int ng = 0;
                for (id e in sources) {
                    if (![e isKindOfClass:[NSArray class]] || [e count] != 2 || ![e[0] isKindOfClass:[NSNumber class]] || ![e[1] isKindOfClass:[NSNumber class]]) FAIL("B binding %s: a raw pointer source is not [slot, byte]", nm.UTF8String);
                    int sreg = [e[0] intValue], soff = [e[1] intValue];
                    int is_ubo = (sreg & 0x80) != 0, raw_reg = sreg & 0x7f;
                    if (sreg < 0 || sreg > 0xff || raw_reg >= 16 || soff < 0 || (soff > 0xfff8 && !(is_ubo && soff == 0xffff))) FAIL("B binding %s: raw pointer slot %d byte %d out of range", nm.UTF8String, sreg, soff);
                    gp[ng].reg = (uint8_t)sreg; gp[ng].off = (uint16_t)soff; ng++;
                }
                if (ng) { if (!(o->gptr = malloc((size_t)ng * sizeof *o->gptr))) FAIL("raw pointer sources: allocation failed"); memcpy(o->gptr, gp, (size_t)ng * sizeof *o->gptr); o->ngptr = (uint8_t)ng; }
            }
            else if ([k isEqualToString:@DMSH_KIND_GMEM_LOG]) { r->kind = NVN_RB_GMEML; r->rw = 1; }
            else if ([k isEqualToString:@DMSH_KIND_C1]) r->kind = NVN_RB_C1;
            else if ([k isEqualToString:@DMSH_KIND_CBSIZE]) r->kind = NVN_RB_CBSIZE;
            else if ([k isEqualToString:@DMSH_KIND_TBIAS]) { int tn = [b[@"n"] intValue];   // the offset table: its length in entries, as the shader declares it
                if (tn < 4 || tn > DMSH_TBIAS_SLOTS || tn % 4 || o->tbias_n) FAIL("B binding %s: offset table of %d entries", nm.UTF8String, tn);
                r->kind = NVN_RB_TBIAS; o->tbias_n = (uint16_t)tn; }
            else if ([k isEqualToString:@DMSH_KIND_DRVCB]) r->kind = [b[@"bank"] intValue] == DMSH_PUSH_BANK ? NVN_RB_PUSH : [b[@"bank"] intValue] == 2 ? NVN_RB_DRV2 : NVN_RB_DRV0;
            else if ([k isEqualToString:@DMSH_KIND_BORDER]) { if (o->border) FAIL("two border colour blocks"); r->kind = NVN_RB_BORDER; o->border = (uint8_t)(o->nb + 1); }
            else FAIL("B binding kind %s not implemented (%s)", k.UTF8String, [b[@"msl_name"] UTF8String]);
            id tx = b[@"tbx"];   // a buffer image's or buffer texture's index in the offset table, an array of buffer textures' first (dmsh_reflect.py buffer_image_bias)
            if (tx) { int x = [tx intValue], arr = r->kind == NVN_RB_TEXA;
                if (x < 0 || x + (arr ? r->n : 1) > DMSH_TBIAS_SLOTS || (r->kind != NVN_RB_IMG && r->kind != NVN_RB_IMGU && r->kind != NVN_RB_TBUF && r->kind != NVN_RB_TBUFU &&
                                                                            !(arr && r->dtt == (uint8_t)MTLTextureTypeTextureBuffer)))
                    FAIL("B binding %s: offset table index %d of a binding that is not an image or buffer texture, nor an array of buffer textures", nm.UTF8String, x);
                r->tbx = (uint16_t)(x + 1); }
            id bb = b[@"border_bit"];   // a twin sampler (dmsh_rewrite.py border_emu)
            if (bb) { int bit = [bb intValue]; if (bit < 0 || bit >= DMSH_BORDER_SAMPLERS || (r->kind != NVN_RB_SAMP && r->kind != NVN_RB_SAMPT && r->kind != NVN_RB_SAMPU && r->kind != NVN_RB_SAMPI) || r->n)
                    FAIL("B binding %s: border colour twin %d of a binding that is not one sampler", nm.UTF8String, bit);
                r->bw = (uint8_t)(bit + 1); }
            if ((r->kind == NVN_RB_CBUF || r->kind == NVN_RB_SAMP || r->kind == NVN_RB_SAMPT || r->kind == NVN_RB_TEX || r->kind == NVN_RB_IMG || r->kind == NVN_RB_TBUF || r->kind == NVN_RB_SBUFP || r->kind == NVN_RB_UBOP || r->kind == NVN_RB_SBUFU || r->kind == NVN_RB_TEXU || r->kind == NVN_RB_SAMPU || r->kind == NVN_RB_SAMPI || r->kind == NVN_RB_IMGU || r->kind == NVN_RB_TBUFU || r->kind == NVN_RB_TEXH || r->kind == NVN_RB_SAMPH) && reg < 0)
                FAIL("B binding %s has no resolved slot number", [b[@"msl_name"] UTF8String]);
            o->nb++;
        }
        for (int i = 0; i < o->nb; i++) {   // every offset table entry a binding takes lies in the table the shader declares
            const nvn_rbind *r = &o->b[i]; int many = r->kind == NVN_RB_TEXD || r->kind == NVN_RB_TEXA;
            if (r->tbx && r->tbx - 1 + (many ? r->n : 1) > o->tbias_n) FAIL("B binding %d: offset table entries %d + %d past the table's %d", i, r->tbx - 1, many ? r->n : 1, o->tbias_n);
        }
        NSDictionary *dr = j[@"drv_reads"];
        if ([dr isKindOfClass:[NSDictionary class]]) { o->drv_read[0] = dr[@"0"] != nil; o->drv_read[2] = dr[@"2"] != nil; }
        // A declared driver-segment binding means the shader reads it: the build's drv_reads scan (dmsh_build.py) matches only fragment-shader names (fp_c0 / fp_c2), so vertex and compute
        // shaders reading c0 got an all-zero segment (Link's Awakening's light culling multiplied the tile row by a zero workgroup count: every row's lights landed in row 0)
        for (int i = 0; i < o->nb; i++) { if (o->b[i].kind == NVN_RB_DRV0) o->drv_read[0] = 1; else if (o->b[i].kind == NVN_RB_DRV2) o->drv_read[2] = 1; }
        NSArray *uf = j[@"drv_unfillable"];
        if ([uf isKindOfClass:[NSArray class]] && uf.count) FAIL("reads driver-bank locations at run time that the replay layer cannot fill: %s", [[uf componentsJoinedByString:@" "] UTF8String]);
        id c1_obj = j[@"c1"];
        if (c1_obj && ![c1_obj isKindOfClass:[NSString class]]) FAIL("c1 is not a hex string");
        NSString *c1 = c1_obj;
        if (c1.length % 2 || c1.length / 2 > 0xffff) FAIL("c1 is %lu bytes: over the limit or an odd hex length", (unsigned long)c1.length / 2);
        if (c1.length) {
            const char *hex = c1.UTF8String;
            if (!hex || strlen(hex) != c1.length) FAIL("c1 has non-ASCII or embedded NUL byte");
            if (!(o->c1 = malloc(c1.length / 2))) FAIL("c1 allocation of %lu bytes failed", (unsigned long)c1.length / 2);
            o->has_c1 = 1; o->c1_len = (uint16_t)(c1.length / 2);
            for (unsigned i = 0; i < o->c1_len; i++) {
                int hi = hex_nib((unsigned char)hex[2 * i]), lo = hex_nib((unsigned char)hex[2 * i + 1]);
                if ((hi | lo) < 0) FAIL("c1 has invalid hex digit at byte %u", i);
                o->c1[i] = (uint8_t)((hi << 4) | lo);
            }
        }
        for (NSDictionary *v in j[@"vertex_inputs"]) {   // [[attribute(n)]]: n is the NVN vertex attribute number
            int loc = [v[@"location"] intValue]; NSString *t = v[@"msl_type"];
            if (loc < 0 || loc >= NVN_REFL_MAXV || o->nv >= NVN_REFL_MAXV) FAIL("B vertex input %d out of range", loc);
            o->v[o->nv].loc = o->v[o->nv].nvn = (uint8_t)loc;
            o->v[o->nv].ct = [t hasPrefix:@"uint"] ? NVN_CT_UINT : [t hasPrefix:@"int"] ? NVN_CT_INT : NVN_CT_FLOAT;
            memset(o->v[o->nv].sh, 0xff, sizeof o->v[o->nv].sh);
            o->nv++;
        }
        NSDictionary *vin = j[@"vin"];   // shadow inputs of the <key>_bv library (dmsh_vin.py): per input, the Metal attribute index of its float / other-sign declaration
        if ([vin isKindOfClass:[NSDictionary class]]) {
            uint32_t used = 0;
            for (NSDictionary *e in vin[@"shadow"]) {
                int loc = [e[@"location"] intValue], v = 0;
                while (v < o->nv && o->v[v].loc != loc) v++;
                if (v == o->nv || o->v[v].ct == NVN_CT_FLOAT) FAIL("shadow input for location %d, which is not an integer input", loc);
                const struct { NSString *k; int ct; } T[3] = { { @"float", NVN_CT_FLOAT }, { @"sint", NVN_CT_INT }, { @"uint", NVN_CT_UINT } };
                for (int q = 0; q < 3; q++) { id x = e[T[q].k]; if (!x) continue; int idx = [x intValue];
                    if (idx < 16 || idx > 30 || used >> idx & 1 || T[q].ct == o->v[v].ct) FAIL("shadow input %s of location %d at attribute %d: out of 16-30, used twice or of the input's own type", T[q].k.UTF8String, loc, idx);
                    used |= 1u << idx; o->v[v].sh[T[q].ct] = (uint8_t)idx; }
            }
            o->has_vin = used != 0;
        }
        NSDictionary *ra = j[@"raster"];
        o->pos_attr = -1; o->may_discard = 1; o->writes_smask = 1;
        if ([ra isKindOfClass:[NSDictionary class]]) {
            if (ra[@"pos_attr"]) {
                int pa = [ra[@"pos_attr"] intValue];
                o->pos_attr = (int8_t)(pa >= 0 && pa < 16 ? pa : -1);
                o->pos_w1 = [ra[@"pos_w"] isEqual:@"one"];
                if (o->pos_attr >= 0) {
                    o->pos_kind = 1;
                    o->pos_scale[0] = o->pos_scale[1] = o->pos_scale[2] = 1.0f;
                    NSArray *ps = ra[@"pos_scale"], *pb = ra[@"pos_bias"], *zu = ra[@"pos_z_ubo"];
                    if ([ps isKindOfClass:[NSArray class]] && ps.count == 3) for (int k = 0; k < 3; k++) o->pos_scale[k] = [ps[k] floatValue];
                    if ([pb isKindOfClass:[NSArray class]] && pb.count == 3) for (int k = 0; k < 3; k++) o->pos_bias[k] = [pb[k] floatValue];
                    NSString *pz = ra[@"pos_z"];
                    if ([pz isEqual:@"const"]) o->pos_z_kind = 1;
                    else if ([pz isEqual:@"ubo"] && [zu isKindOfClass:[NSArray class]] && zu.count == 3) {
                        int s = [zu[0] intValue], v = [zu[1] intValue], c = [zu[2] intValue];
                        if (s >= 0 && s < 16 && v >= 0 && v < 256 && c >= 0 && c < 4) { o->pos_z_kind = 2; o->pos_z_ubo[0] = (uint8_t)s; o->pos_z_ubo[1] = (uint8_t)v; o->pos_z_ubo[2] = (uint8_t)c; }
                        else { o->pos_attr = -1; o->pos_kind = 0; }
                    }
                }
            }
            NSArray *pv = ra[@"pos_vid"];
            if (o->pos_kind == 0 && [pv isKindOfClass:[NSArray class]] && pv.count == 6) {
                float (*tbl)[4] = malloc(6 * sizeof *tbl);
                if (!tbl) FAIL("pos_vid: allocation failed");
                int ok = 1;
                for (int k = 0; k < 6 && ok; k++) {
                    NSArray *pt = pv[k];
                    if (![pt isKindOfClass:[NSArray class]] || pt.count != 4) { ok = 0; break; }
                    for (int c = 0; c < 4; c++) tbl[k][c] = [pt[c] floatValue];
                }
                if (ok) { o->pos_vid = tbl; o->pos_kind = 2; } else free(tbl);
            }
            if (ra[@"discard"]) o->may_discard = [ra[@"discard"] intValue] != 0;
            if (ra[@"sample_mask"]) o->writes_smask = [ra[@"sample_mask"] intValue] != 0;
            if (ra[@"scmp_implicit"]) o->scmp_implicit = [ra[@"scmp_implicit"] intValue] != 0;
            o->reads_prim_id = [ra[@"primitive_id"] intValue] != 0;
            o->pos_far = [ra[@"far"] intValue] != 0;
            for (NSNumber *c in ra[@"colors"]) if (c.intValue >= 0 && c.intValue < 8) o->color_mask |= (uint8_t)(1u << c.intValue);
            o->color_known = [ra[@"colors"] isKindOfClass:[NSArray class]];
            if ([ra[@"float_colors"] isKindOfClass:[NSNumber class]]) { o->fcols = (uint8_t)[ra[@"float_colors"] unsignedIntValue]; o->fcols_known = 1;
                o->ucols = (uint8_t)[ra[@"uint_colors"] unsignedIntValue]; o->scols = (uint8_t)[ra[@"sint_colors"] unsignedIntValue]; }
            if ([ra[@"omap"] isKindOfClass:[NSNumber class]]) { o->omap = (uint32_t)[ra[@"omap"] unsignedLongLongValue]; o->omap_known = 1; }
        }
        NSDictionary *ua = [ra isKindOfClass:[NSDictionary class]] ? ra[@"uv_affine"] : nil;
        if ([ua isKindOfClass:[NSDictionary class]]) for (NSString *k in ua) { int l = k.intValue; NSDictionary *e = ua[k]; int a = [e[@"attr"] intValue];
            if (l < 0 || l >= 32 || a < 0 || a >= 16) continue;
            NSArray *refs[4] = {e[@"sx"], e[@"ox"], e[@"sy"], e[@"oy"]}; int ok = 1;
            for (int q = 0; q < 4; q++) { NSArray *r = refs[q]; if (![r isKindOfClass:[NSArray class]] || r.count != 3) { ok = 0; break; }
                int sl = [r[0] intValue], vec = [r[1] intValue], cmp = [r[2] intValue]; if (sl < 0 || sl > 15 || vec < 0 || vec > 4095 || cmp < 0 || cmp > 3) { ok = 0; break; }
                U->uv_aff[l][q] = (uint32_t)(sl << 16 | vec << 2 | cmp); }
            if (ok) U->uv_aff_attr[l] = (int8_t)a; }
        NSDictionary *uv = [ra isKindOfClass:[NSDictionary class]] ? ra[@"uv_from_attr"] : nil;
        if ([uv isKindOfClass:[NSDictionary class]]) for (NSString *k in uv) { int l = k.intValue, a = [uv[k] intValue]; if (l >= 0 && l < 32 && a >= 0 && a < 16) U->uv_attr[l] = (int8_t)a; }
        NSArray *scr = [ra isKindOfClass:[NSDictionary class]] ? ra[@"screen"] : nil;
        if ([scr isKindOfClass:[NSArray class]]) for (NSNumber *k in scr) if (k.intValue >= 0 && k.intValue < 32) o->scr_locn |= 1u << k.intValue;
        NSArray *spos = [ra isKindOfClass:[NSDictionary class]] ? ra[@"screen_pos"] : nil;   // outputs that are gl_Position itself (nvn_refl.h scr_pos)
        if ([spos isKindOfClass:[NSArray class]]) for (NSNumber *k in spos) if ([k isKindOfClass:[NSNumber class]] && k.intValue >= 0 && k.intValue < 32) o->scr_pos |= 1u << k.intValue;
        NSDictionary *fe = j[@"fetch"];
        if ([fe isKindOfClass:[NSDictionary class]]) {
            for (NSDictionary *c in fe[@"calls"]) { int i = [c[@"fc"] intValue], r = [c[@"tex_reg"] intValue], l = [c[@"varying_locn"] intValue]; NSArray *fp = c[@"frag_pos"];
                if ([fp isKindOfClass:[NSArray class]]) {   // a pixel-position sample: two uniform references, no interpolated output
                    if (fp.count != 2 || i >= 32) FAIL("fetch call %d: frag_pos is not two uniform references", i);
                    for (int q = 0; q < 2; q++) { NSArray *x = fp[q]; int sl = [x isKindOfClass:[NSArray class]] && x.count == 3 ? [x[0] intValue] : -1, vec = sl >= 0 ? [x[1] intValue] : -1, cmp = sl >= 0 ? [x[2] intValue] : -1;
                        if (sl < 0 || sl > 15 || vec < 0 || vec > 4095 || cmp < 0 || cmp > 3) FAIL("fetch call %d: frag_pos uniform reference out of range", i);
                        F->fc_scale[i][q] = (uint32_t)(sl << 16 | vec << 2 | cmp); }
                    o->fc_fpos |= 1u << i; l = 0xff; }
                else if (([c[@"coord"] isKindOfClass:[NSString class]] && [c[@"coord"] isEqualToString:@"frag_pix"]) || [c[@"frag_pix"] intValue]) {
                    if (i >= 32) FAIL("fetch call %d out of range", i);
                    o->fc_fpix |= 1u << i; if ([c[@"tiled"] intValue]) o->fc_tiled |= 1u << i; l = 0xfd; }   // W63-3: 1:1 pixel-coordinate integer texelFetch (dmsh_fetch.py coord:'frag_pix')
                else if ([c[@"tiled"] intValue]) { if (i >= 32) FAIL("fetch call %d out of range", i); o->fc_tiled |= 1u << i; l = 0xfe; }   // read after a tiled barrier only, at no output
                else if (l < 0 || l >= 32) l = -1;
                if (i != o->nfc || i >= 32 || r < 0 || r >= 256 || l < 0) FAIL("fetch call table not contiguous or out of range (entry %d)", i);
                if ([c[@"proj"] intValue]) o->fc_proj |= 1u << i;
                if ([c[@"ndc"] intValue]) o->fc_ndc |= 1u << i;
                F->fc_reg[o->nfc] = (uint8_t)r; F->fc_locn[o->nfc] = (uint8_t)l; o->nfc++; }
            for (NSNumber *r in fe[@"mixed_regs"]) if (r.intValue >= 0 && r.intValue < 256) F->fc_mixed[r.intValue >> 6] |= 1ull << (r.intValue & 63);
            for (NSDictionary *u in fe[@"outputs"]) { if (o->nfo >= 8) FAIL("more than 8 fetch outputs"); o->fo_color[o->nfo++] = (uint8_t)[u[@"color"] intValue]; }
        }
        NSArray *tg = j[@"threadgroup_size"];
        if ([tg isKindOfClass:[NSArray class]] && tg.count == 3) for (int i = 0; i < 3; i++) o->tg[i] = (uint16_t)[tg[i] intValue];
        o->tg_spill = (uint32_t)[j[@"tg_spill"] unsignedIntValue];
        o->loop_sites = (uint32_t)[j[@"loop_sites"] count];
        o->mesh_spill = [j[@"mesh_spill"] boolValue];
        for (NSDictionary *u in j[@"first_store"]) { if (o->nfirst >= 4) FAIL("more than 4 first-invocation stores");
            int reg = [u[@"reg"] intValue]; if (reg < 0 || reg >= 16) FAIL("first-invocation store to storage slot %d", reg);
            o->first[o->nfirst].reg = (uint8_t)reg; o->first[o->nfirst].word = (uint16_t)[u[@"word"] intValue]; o->first[o->nfirst++].value = (uint32_t)[u[@"value"] unsignedIntValue]; }
        // The tail block: the bindings at their real number and the tables only when the shader has an entry in them (DM_NVN_REFL_FIXED=1: all NVN_REFL_MAXB bindings, zeros past nb, and
        // tables of its own, as every shader had embedded before)
        int fixed = nvn_refl_fixed(), own_fc = fixed || memcmp(F, &nvn_refl_fc_none, sizeof *F), own_uv = fixed || memcmp(U, &nvn_refl_uv_none, sizeof *U);
        o->b = NULL; tables_none(o);
        if (!tail_make(o, fixed ? NVN_REFL_MAXB : o->nb, bt, o->nb, own_fc, F, own_uv, U)) FAIL("reflection block of %d bindings: allocation failed", o->nb);
        return 0;
    }
    #undef FAIL
}
