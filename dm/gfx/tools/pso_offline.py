#!/usr/bin/env python3
# The pipeline archive made offline: the base of every shader pair, as the host's pipeline prebuild makes it on the device (pre_desc / pre_pair in dm/gfx/nvn/nvn_mtl.m), compiled on the Mac
# by metal-tt into one Metal 4 pipeline archive per GPU architecture, so an iPhone takes the bases from the app bundle instead of compiling them on its first start.
# The host matches libraries by content, so the archive serves the libraries the app ships (msl/b-<chain>); measurements are in dm/games/01007EF00011E000/README.md.
# Per pair (vertex key, pixel key) of the profile's shader_pairs.tsv and pso_pairs.tsv, read in that order with repeated lines dropped, as the host reads them:
#   · the vertex shader's pulling library <key>_bp (a vertex shader without stage inputs: its own <key>_b), entry `entry`, or `entry_z` for the near = 0 depth mode, from its reflection
#     <key>_b.json: the pulling library's under `pull` there (vertex_entry); the pixel shader's <key>_b, entry `entry` (main0); no vertex descriptor, one sample, every colour
#     attachment unspecialized
#   · left out as the host leaves them out (to the draws): a reflection of another chain version or none, a vertex shader with stage inputs and no pulling library, a vertex library that
#     writes the layer (its reflection's layer_out, dmsh_entry.py layer_out: its pipelines take an input primitive class), a pixel shader that reads the primitive ID (its reflection's
#     raster.primitive_id: the host builds its pipelines whole, since through a base every primitive reads 0), a missing library or entry point
#   · a pair with no pixel key (a line "<vertex key><TAB>") is a depth-only program's: its base has the host's empty fragment, dm_nop of dm/gfx/msl/nop_frag.metal, as pso_desc4 gives
#     such a draw (Metal 4 needs a fragment function whenever rasterization is on). That library is not among the game's: it is compiled here as the host compiles its own shaders
#     (host_msl.py: the SDK of the platform, the host's minimum OS, MSL_MIN_<sdk> in dm/host/Makefile), since the archive finds a function by its hash, which the minimum OS changes
#     and the file's path does not. The split writes no such pairs yet
#   · a function that declares function constants is specialized as the host's prebuild specializes it (pre_fn in nvn_mtl.m): the border colour corrections' dm_border_off set (true:
#     off), the specialization the draws that bind no sampler with a twin share (fn_off). metal-tt specializes a <key>_b or <key>_bp function, cut by dmsh_side.cut or not, and the host
#     finds that base by its specialized descriptor (checked on Ocarina of Time's libraries, macOS 27.2, metal-tt 32023); one that is not its library's first function, as a near = 0
#     game's <key>_bp main0_z, from a library of its own (needs_cut). It cannot lower a function unspecialized ("cannot lower module
#     with unresolved function constants"), and failed with "cannot find private metadata" on a side library (<key>_bx), which no base uses. A pair whose functions declare any other
#     constant is left to the device (rest_pairs.tsv), as before (HOST_CONSTANTS). The pool read marks' dm_pool_mark_off (MARK_CONSTANT) is left undefined in that specialization, as the
#     host's draws that keep the marks take it; a base whose functions declare it is in the archive twice, once more with it set (true: the marks compiled out), the base the frames
#     without marks take (nvn_mtl.m pm_tick, pm_pso, FN_OFF_POOL_MARK), so their variants, built on the device in the background after the twin, come from the archive too. Not a
#     pulling base (<key>_bp): only hybrid stand-ins draw with one, and they keep the marks
# And a compute pipeline per compute shader, which depends on its function alone (the host makes it from the function, cps_new in nvn_mtl.m; the threadgroup size is the dispatch's):
# the C rows of the profile's prewarm list (pso_manifest.tsv, recorded, in order), then every compute shader of its shader map (shader_map.tsv, stage compute), so a game whose list
# names none (a provisional profile) still has them; per shader <key>_b, entry `entry`. Left out as the host would not find them: a reflection of another chain version or none, a
# missing library or entry point, a function with a function constant other than HOST_CONSTANTS (the host specializes it with an MTL4SpecializedFunctionDescriptor and compiles it
# through its MTL4Compiler on the device). One with the border corrections' constant is specialized as for the bases, as the host's common dispatch and its prewarm take it (cps_new_b)
# And a native task / mesh pipeline per M row of the prewarm lists (pso_manifest.tsv), whole, as the host's mtk_build describes it (mtk_desc4 in nvn_geometry.inc): its object function
# (the task shader's entry, or the mesh shader's own entry_object when the row has no task), the mesh shader's entry (entry_z for near = 0), the pixel shader's entry, the threads and
# payload of the reflection's mesh_stage, and the colour attachments pso_desc makes from the row's key, fully specialized. Without them a fresh install built every one at its first
# draw or in the prepare step through the MTLDevice: 1.9-5 s each on an iPad Pro (M5), 2.1 s for one in Ocarina of Time's play on an iPhone 18 Pro Max. Left out as the host's
# descriptor could not be matched or would not be built: a key that does not parse, a reflection of another chain version or none, stages that do not fit (a task row whose mesh shader
# has its own object entry, or the reverse), a missing library or entry point, a function with a function constant other than HOST_CONSTANTS, or with the border corrections' when
# the row keeps them (its key's border: mtk_desc4 then takes the functions unspecialized) or in the mesh shader's own object entry (taken as noted), no pixel shader (the host's own empty fragment, dm/gfx/msl/mesh_nop.metal, is not among the game's libraries), the alpha test or a logic
# operation (their fragments come from side libraries), a colour format the script cannot name. They go into groups of their own (batches.<arch>/m<index>/); a group metal-tt
# refuses is left out of the archive with a red line and the rest is shipped, since its pipelines are still built on the device as before (GitHub issue #283: one refused pipeline
# failed the whole archive). The refusal is kept by the key of that group's own inputs (refused.<arch> in its folder) and the archive's key is written, so the next build reuses the
# archive and repeats neither the refused compile nor the merge of every group (3.5 GB for Ocarina of Time's g19p); a group whose inputs change (new rows, a new toolchain) is
# compiled again. The key names the groups it left out, so removing one's refused.<arch> makes the archive stale and the next build tries that group again (the reused archive
# compiles nothing and would never read the file). A full volume or a compiler that did not exit by itself is no refusal: no key then, and the next build tries the group again
# And the base of every R row of the prewarm lists (pso_manifest.tsv): a pipeline with a vertex layout, as pso_desc / pso_desc4 make its base (plan_layout: the vertex function, or its
# shadow-input one from <key>_bv; the vertex descriptor of vfmt / vfmt_for_ct / VB_SLOT, the zero buffer at 30 and the CPU conversion's slots from 1; the fragment entry the colour
# targets call for; samples and alpha to coverage; colour unspecialized; the empty fragment for depth only). The host's plain lookups ask the bundle for them (arch_lookup_in), so a
# first start takes them from the app instead of compiling them. Left out as the host's descriptor could not be matched or metal-tt would refuse it (plan_layout), counted in the
# output and archive.tsv (layout_rows). Groups of their own (batches.<arch>/l<index>/); one metal-tt refuses is compiled again in halves (l<index>/a, l<index>/b, ...) down to
# single bases, so only the bases it refuses are left out, each refusal kept by its own inputs as a task / mesh group's is. --no-layout: none
# And a stand-in per R row whose vertex shader has a pulling library (plan_standins): the pulling base hybrid_get asks for when a later draw of the same pair misses its pipeline (another
# vertex layout or colour state), as pso_desc_pull describes it (the <key>_bp function, no vertex descriptor, the row's fragment entry, samples and alpha to coverage). The pair bases
# above are those of the pair lists, which for a game of single-stage programs are covers no draw makes (13 Sentinels, Luigi's Mansion 3, Persona 5 Royal, Catherine) and for others
# miss pairs made only at draw time (Smash): such a miss had no stand-in and its draw waited for the compiler (Persona 5 Royal: 935 misses, stalls of 0.57-0.95 s). The R rows are
# read here alone: not a pair list, so they feed neither vs_pad's padding nor the host's prebuild stamp. A pair whose pixel shader reads a [[user(locnN)]] input the pulling library
# does not write is left out (GitHub issue #283; user_locations reads the libraries' AIR metadata strings), and the stand-ins are groups of their own (batches.<arch>/s<index>/),
# halved down to a base metal-tt refuses as the layout groups are. --no-standins: none
# Output folder (what the app bundles as pso/, the host's DM_PSO_BUNDLE):
#   <arch>.mtl4a     one archive per GPU architecture (applegpu_g18p = A19 / A19 Pro); the host opens the one named after its device's architecture
#   prebuilt.tsv     what the archives cover, in the host's stamp format (pso_prebuild): chain version, depth mode, the pair lists' size and SHA-256. The host skips its prebuild when
#                    it matches and a probe of a few bases finds them in the archive
#   rest_pairs.tsv   the pairs the device still builds (only when there are any)
#   standins.tsv     the stand-ins the archives hold (standin_rows), which the host's probe of the bundle asks a few of (only when there are any)
#   archive.tsv      what was built: architectures, OS minimum, toolchain, bases, compute and task / mesh pipelines, layout bases, the R rows and those left out by reason, the
#                    stand-ins and the rows left without one by reason, and per architecture the groups left out (refused by metal-tt) (for people and logs; the host does not read it)
# Each archive is made again only when its compiler inputs change (key.<arch> in the work folder): the complete pipeline configuration without library locations,
# the referenced libraries' bytes, architecture, platform, minimum OS and metal-tt version. Chain/profile stamps are validated and refreshed independently.
# More bases than --batch-size are compiled in groups (base_jobs at a time; batches.<arch>/<index>/ in the work folder, each cached by its own inputs) and merged with metal-pack: one metal-tt on
# Super Mario Odyssey's 32,864 bases runs an 8 GB Mac out of paging space (docs/reference/shaders.md, Bounded groups for the offline pipeline compiler). The output is the same single file.
# With compute pipelines, they and the bases are separate groups (batches.<arch>/c<index>/ and <index>/) merged the same way, so new pairs leave the compute pipelines compiled, and the
# reverse. The compute groups are small (COMPUTE_BATCH) and run --jobs at a time: one metal-tt keeps about three cores busy.
# Usage: pso_offline.py --msl <b-<chain> folder> --out <folder> --work <folder> [--game <id>] [--pairs <shader_pairs.tsv> [--pairs <pso_pairs.tsv>]] [--gpu g18p[,g17p]]
#          [--depth gl|zero] [--platform ios|macos] [--os-min 27.2] [--script-only] [--batch-size N] [--shader-map <shader_map.tsv>] [--manifest <pso_manifest.tsv>] [--no-compute] [--keep-upscaler-compute] [--no-mesh] [--no-layout] [--no-standins] [--jobs N]
#   --game: the profile (DM_GAMES_DIR as for game.py) whose shader_pairs.tsv and pso_pairs.tsv are the pairs, whose shader_map.tsv and pso_manifest.tsv name the compute shaders and the
#   task / mesh pipelines and layout bases, and whose depth_mode key the depth mode, unless --pairs / --shader-map / --manifest / --depth say; --no-compute: no compute pipelines;
#   --keep-upscaler-compute: keep NDSR upscaler compute shaders in the archive (default omits 1-tex-1-img-push NDSR upscale shaders intercepted by MetalFX);
#   --no-mesh: no task / mesh pipelines; --no-layout: no layout bases (the R rows); --no-standins: no stand-ins (the R rows' pulling bases); --jobs: metal-tt runs at a time for
#   the compute, task / mesh, layout and stand-in groups;
#   --gpu: architectures, with or without the applegpu_ prefix (default g19p); --depth: the game's NVN depth mode (gl = near -w, NVN's default; zero = near 0, which the game sets
#   with nvnDeviceSetDepthMode: the host knows it only at run time, so the profile says it; a wrong one costs the device its own prebuild, as without the archive);
#   --os-min: the archives' system (default: for iOS the app's deployment target, deploymentTarget in dm/ios/project.yml (27.2), or the SDK's major version without it; for macOS
#   the major version this Mac runs, since the Mac app is built for the Mac that builds it).
#   A device opens only an archive of its own major version (macOS 27.2 refused archives made for 26.0 and 26.6 and opened those for 27.0 and 27.2), and builds the bases itself
#   otherwise: the SDK's version on a Mac whose system is older than its Xcode's SDK (macOS 26.6 with Xcode 27.1) left that Mac without them (GitHub issue #673)
import argparse, concurrent.futures, contextlib, filecmp, hashlib, json, os, re, shutil, signal, struct, subprocess, sys, tempfile, threading, time
from pathlib import Path
from typing import NamedTuple

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'tools'))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import romfs, shader_lib, shared_cache   # the libraries may be one file (shader_lib.py), read in place; metal-tt alone needs files of its own (real_libraries)
import dmsh_abi as abi, dmsh_side
import vol_space   # the space metal-tt may write, with what APFS frees on demand

_PRINT_LOCK = threading.Lock()


def _say(msg):
    """Write one newline-terminated line atomically so concurrent batch workers never interleave stdout."""
    with _PRINT_LOCK:
        sys.stdout.write(msg + '\n')
        sys.stdout.flush()

# The function constants the host's prebuild sets in a base's functions (nvn_mtl.m pre_fn), by name: (index, bool value). A pair whose functions declare another constant is left to the
# device: the host leaves it at its default, which metal-tt can do too, but no other constant was tried there, and one function metal-tt fails fails its whole group
HOST_CONSTANTS = {'dm_border_off': (abi.BORDER_FC, True)}
# The pool read marks' constant (dmsh_reflect.py POOL_MARK): undefined in the pipelines that keep the marks, true in their twin without them (script: every base, layout base and task /
# mesh pipeline whose functions declare it; not the pulling bases, the compute pipelines and the stand-ins, which the host builds with the marks only).
# The raw-GMEM write log constant (dmsh_rewrite.py gmem_log_fc): undefined on initial/sampled frames, true in the twin without log atomics on steady-state frames (FN_OFF_GMEM_LOG).
# KNOWN_CONSTANTS: the constants the script specializes
MARK_CONSTANT = 'dm_pool_mark_off'
MARK_VALUE = (abi.POOL_MARK_FC, True)
GMEM_LOG_CONSTANT = 'dm_gmem_log_off'
GMEM_LOG_VALUE = (abi.GMEM_LOG_FC, True)
SPARSE_OFF_CONSTANT = 'dm_sparse_off'
KNOWN_CONSTANTS = frozenset(HOST_CONSTANTS) | {MARK_CONSTANT, GMEM_LOG_CONSTANT}


def sparse_off_constants(cmap):
    """Copy of cmap with dm_sparse_off specialized to False (upstream 40b04a9, AGX LLVM RegisterCoalescer SIGSEGV
    fallback, Refs #4112), or cmap unchanged when dm_sparse_off is absent or not True."""
    entry = cmap.get(SPARSE_OFF_CONSTANT)
    if entry is not None and entry[1] is True:
        return dict(cmap, **{SPARSE_OFF_CONSTANT: (entry[0], False)})
    return cmap

BATCH = 1000   # bases per metal-tt run: Odyssey's largest compiler lifetime footprint at this size was 2.065 GiB on an 8 GB M2
COMPUTE_BATCH = 16   # compute pipelines per metal-tt run, JOBS runs at a time: one metal-tt keeps about 2-3 cores busy: Star Fox's 233 took 268 s in 16 groups against 453 s in one run (M5 Pro, background priority, a loaded Mac)
JOBS = max(1, (os.cpu_count() or 2) // 2)


def effective_compute_batch(n_computes, jobs=JOBS):
    """Adaptive compute batch size in multiples of 16 within [COMPUTE_BATCH, 128], targeting 4 * jobs batches so small titles keep full concurrency while large titles cut cold metal-tt spawns up to 8x."""
    if n_computes <= 0:
        return COMPUTE_BATCH
    target_groups = max(1, 4 * max(1, jobs))
    raw = (n_computes + target_groups - 1) // target_groups
    rounded = ((raw + 15) // 16) * 16
    return max(COMPUTE_BATCH, min(128, rounded))
def base_jobs(cpus=None, ram=None):
    """Base groups (BATCH bases each) compiled at once: one metal-tt keeps about three cores busy and its largest footprint at BATCH was 2.065 GiB (Odyssey, 8 GB M2), so a core
    count over three and a memory budget of 6 GiB a group, the first 4 GiB left to the system and the rest of the build. An 8 GB Mac keeps one at a time, as all did before;
    the M4 Max (16 cores, 48 GB) runs five. The archive holds the same pipelines: each group is its own folder and metal-pack merges them in their order (its bytes are not
    reproducible either way: two sequential runs of Donkey Kong Bananza's 21,225 bases gave 1,861,781,840 and 1,861,384,992 bytes, metal-tt 32023.925, and metal-pack
    merging the same 65 pieces twice gave two different files of the same size; -nthreads 8 merged them in 17 s against 18-24 s, so the merge keeps one thread)"""
    cpus = cpus or os.cpu_count() or 2
    if ram is None:
        try: ram = os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES')
        except (ValueError, OSError, AttributeError): ram = 0
    return max(1, min(cpus // 3, (ram - (4 << 30)) // (6 << 30)))
COLOUR = ('pixel_format', 'write_mask', 'blending_state', 'alpha_blend_operation', 'rgb_blend_operation', 'destination_alpha_blend_factor', 'destination_rgb_blend_factor',
          'source_alpha_blend_factor', 'source_rgb_blend_factor')
MESH_BATCH = 16   # task / mesh pipelines per metal-tt run, --jobs runs at a time, as the compute groups; a group metal-tt refuses costs only its own pipelines
LAYOUT_BATCH = 64   # layout bases (the R rows') per metal-tt run, --jobs runs at a time; a group metal-tt refuses costs only its own bases, as a task / mesh group
STANDIN_BATCH = 64   # stand-ins (the R rows' pulling bases, plan_standins) per metal-tt run, as the layout groups

# The colour formats a render target can have, MTLPixelFormat's value → the script's name (metal4-pipelines-script(5), PIXEL FORMAT: the enumerator less its MTLPixelFormat prefix).
# The key stores the value (pso_key.cfmt); a value not here leaves its row to the device
PIXEL_FORMATS = {
    1: 'A8Unorm', 10: 'R8Unorm', 11: 'R8Unorm_sRGB', 12: 'R8Snorm', 13: 'R8Uint', 14: 'R8Sint', 20: 'R16Unorm', 22: 'R16Snorm', 23: 'R16Uint', 24: 'R16Sint', 25: 'R16Float',
    30: 'RG8Unorm', 31: 'RG8Unorm_sRGB', 32: 'RG8Snorm', 33: 'RG8Uint', 34: 'RG8Sint', 40: 'B5G6R5Unorm', 41: 'A1BGR5Unorm', 42: 'ABGR4Unorm', 43: 'BGR5A1Unorm',
    53: 'R32Uint', 54: 'R32Sint', 55: 'R32Float', 60: 'RG16Unorm', 62: 'RG16Snorm', 63: 'RG16Uint', 64: 'RG16Sint', 65: 'RG16Float',
    70: 'RGBA8Unorm', 71: 'RGBA8Unorm_sRGB', 72: 'RGBA8Snorm', 73: 'RGBA8Uint', 74: 'RGBA8Sint', 80: 'BGRA8Unorm', 81: 'BGRA8Unorm_sRGB',
    90: 'RGB10A2Unorm', 91: 'RGB10A2Uint', 92: 'RG11B10Float', 93: 'RGB9E5Float', 94: 'BGR10A2Unorm', 103: 'RG32Uint', 104: 'RG32Sint', 105: 'RG32Float',
    110: 'RGBA16Unorm', 112: 'RGBA16Snorm', 113: 'RGBA16Uint', 114: 'RGBA16Sint', 115: 'RGBA16Float', 123: 'RGBA32Uint', 124: 'RGBA32Sint', 125: 'RGBA32Float',
    552: 'BGRA10_XR', 553: 'BGRA10_XR_sRGB', 554: 'BGR10_XR', 555: 'BGR10_XR_sRGB'}
UINT_FORMATS = {13, 23, 53, 33, 63, 73, 91, 113, 123}   # pf_int_kind's unsigned formats in nvn_mtl.m (kind 1)
SINT_FORMATS = {14, 24, 54, 34, 64, 74, 114, 124}   # with UINT_FORMATS, pf_int_kind's integer formats: never blended
# NVN's blend functions (NVNblendFunc) → MTLBlendFactor, as bfac maps them (anything else: One); its equations (NVNblendEquation) → MTLBlendOperation, as bop does (anything else: Add)
BLEND_FACTORS = {1: 'Zero', 2: 'One', 3: 'SourceColor', 4: 'OneMinusSourceColor', 5: 'SourceAlpha', 6: 'OneMinusSourceAlpha', 7: 'DestinationAlpha', 8: 'OneMinusDestinationAlpha',
                 9: 'DestinationColor', 10: 'OneMinusDestinationColor', 11: 'SourceAlphaSaturated', 0x10: 'Source1Color', 0x11: 'OneMinusSource1Color', 0x12: 'Source1Alpha',
                 0x13: 'OneMinusSource1Alpha', 0x61: 'BlendColor', 0x62: 'OneMinusBlendColor', 0x63: 'BlendAlpha', 0x64: 'OneMinusBlendAlpha'}
BLEND_OPS = {2: 'Subtract', 3: 'ReverseSubtract', 4: 'Min', 5: 'Max'}
B_ZERO, B_ONE, B_SA, B_ISA, B_DA, B_IDA = 1, 2, 5, 6, 7, 8
B_SRC1 = {0x10: B_ZERO, 0x12: B_ZERO, 0x11: B_ONE, 0x13: B_ONE}   # blend_zero_src1: an unwritten second source counts as zero
# adv_blend: the Porter-Duff advanced modes (NVNblendAdvancedMode) with their fixed-function factors, {mode: (colour source, colour destination, alpha source, alpha destination)}
ADV_BLEND = {5: (B_ZERO, B_ZERO, B_ZERO, B_ZERO), 6: (B_ONE, B_ZERO, B_ONE, B_ZERO), 7: (B_ZERO, B_ONE, B_ZERO, B_ONE), 8: (B_ONE, B_ISA, B_ONE, B_ISA), 9: (B_IDA, B_ONE, B_IDA, B_ONE),
             10: (B_DA, B_ZERO, B_DA, B_ZERO), 11: (B_ZERO, B_SA, B_ZERO, B_SA), 12: (B_IDA, B_ZERO, B_IDA, B_ZERO), 13: (B_ZERO, B_ISA, B_ZERO, B_ISA),
             14: (B_DA, B_ISA, B_ZERO, B_ONE), 15: (B_IDA, B_SA, B_ONE, B_ZERO), 16: (B_IDA, B_ISA, B_IDA, B_ISA), 17: (B_ONE,) * 4, 18: (B_ONE,) * 4, 19: (B_ONE,) * 4}
# pso_skey (dm/gfx/nvn/nvn_pso_skey.h) as the host writes it, little-endian: vs[24], fs[24], vs_stage, fs_stage, merged, fz, the fz description (34 bytes), padding to 88, then pso_key:
# two pointers, cfmt[8], dfmt, sfmt, samples, blend_en, chmask, a2c, blend_st[8] (8 bytes each), attr[16], stream[16] (8 bytes each), lmap[8], a pointer, atest, logic, attr_hi[16],
# border, early_read_only, pool_mark_off, pso_pad[2] (what was border_spare; offline both variants are built whatever a row's pool_mark_off: script). Rows from before border, before attr_hi, and also before atest / logic, are shorter and read with those fields zero, as pso_skey_parse reads them (LENGTHS)
from pso_skey_layout import SKEY, KEY, LENGTHS   # noqa: E402 (beside this file, as dmsh_abi)
D16, D32, S8, D32S8, X32S8 = 250, 252, 253, 260, 261   # nvn_pso_ds.h


# The host's empty fragment (nvn_mtl.m nop_fragment): its library's name here (no game library has it: theirs are <key>_b / <key>_bp) and its function. HOST_LIBS: the host libraries
# a build compiled (host_libraries), by name; every other library is <name>.metallib in the game's library folder
NOP_LIB, NOP_ENTRY = 'host_nop_frag', 'dm_nop'
MESH_NOP_LIB, MESH_NOP_ENTRY = 'host_mesh_nop', 'dm_mesh_nop'
HOST_MSL = {NOP_LIB: 'nop_frag.metal', MESH_NOP_LIB: 'mesh_nop.metal'}
HOST_MSL_STD = '-std=metal4.1'   # host_msl.py's STD: the host compiles its own shaders as MSL 4.1
HOST_LIBS = {}
DM = Path(__file__).resolve().parents[2]


def lib_path(lib_dir, lib):
    """Where a base's library is: a host library compiled for this build (HOST_LIBS), else <lib>.metallib in lib_dir"""
    return HOST_LIBS[lib] if lib in HOST_LIBS else os.path.join(lib_dir, f'{lib}.metallib')


def host_msl_min(platform):
    """The minimum OS the host compiles its own shaders for (host_msl.py --min): iOS dm/host/Makefile's MSL_MIN_iphoneos, macOS MACOS_MIN of dm/mac/min_os.mk (the Makefile's MSL_MIN_macosx)"""
    path, var = (DM / 'host' / 'Makefile', 'MSL_MIN_iphoneos') if platform == 'ios' else (DM / 'mac' / 'min_os.mk', 'MACOS_MIN')
    try: m = re.search(rf'^{var}\s*:?=\s*(\S+)', path.read_text(encoding='utf-8'), re.M)
    except OSError: m = None
    if not m: sys.exit(f'[RED] pso_offline: no {var} in {path}: the host\'s minimum OS for its shaders')
    return m.group(1)


def host_libraries(bases, platform, work, pipes=()):
    """Compiles the host libraries the bases and pipelines name (the empty fragment of depth-only pairs and layout bases) into work/host, as host_msl.py compiles them for the host, and
    notes them in HOST_LIBS. Each compile gives the file another identifier, so the archive's key takes their function hashes (library_digest), which the same source, compiler and
    minimum OS keep"""
    HOST_LIBS.clear()
    names = sorted({fl for _, _, fl, _ in bases if fl in HOST_MSL} | {lib for p in pipes for lib in pipe_libs(p) if lib in HOST_MSL})
    if not names: return
    folder = Path(work) / 'host'; folder.mkdir(parents=True, exist_ok=True)
    flag = f'-m{"ios" if platform == "ios" else "macosx"}-version-min={host_msl_min(platform)}'   # and host_msl.py's language, HOST_MSL_STD
    for name in names:
        src, out = DM / 'gfx' / 'msl' / HOST_MSL[name], folder / f'{name}.metallib'
        cmd = ['xcrun', '-sdk', sdk(platform), 'metal', flag, HOST_MSL_STD, '-o', str(out), str(src)]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode or not out.is_file(): sys.exit(f'[RED] pso_offline: the host library {src} does not compile ({" ".join(cmd)}): {(r.stderr or r.stdout).strip()}')
        HOST_LIBS[name] = str(out)


class MeshPipe(NamedTuple):
    """A native task / mesh pipeline as mtk_desc4 describes it: (library, entry) of the object, mesh and fragment functions, the threads and payload, the raster state and the
    eight colour attachments, each its values of COLOUR in that order"""
    obj: tuple
    mesh: tuple
    frag: tuple
    obj_threads: int
    mesh_threads: int
    payload: int
    samples: int
    a2c: bool
    colours: tuple


def arch_name(a):   # 'g18p' → 'applegpu_g18p'
    a = a.strip()
    return a if a.startswith('applegpu_') else f'applegpu_{a}'


def pair_text(paths):
    """The pair lists as the host reads them: their bytes one after the other (shader_pairs.tsv, then pso_pairs.tsv when it exists)"""
    return b''.join(Path(p).read_bytes() for p in paths if p and Path(p).is_file())


def read_pairs(text):
    """(vertex key, pixel key) per line, in order, without empty lines, comments, # cover padding sections and repeated lines (pso_prebuild's reading)"""
    seen, out, cover = set(), [], False
    for line in text.decode('utf-8').split('\n'):
        if not line: continue
        if line.startswith('#'):
            if line.startswith('# cover') and (len(line) == 7 or line[7] in ':\t '): cover = True
            elif line.startswith('# kind:'): cover = False
            continue
        if cover or line in seen: continue
        seen.add(line); c = line.split('\t')
        if len(c) >= 2: out.append((c[0], c[1]))
    return out


def read_pairs_files(paths):
    """read_pairs across files independently so a # cover section in one file never hides a headerless later file."""
    seen, out = set(), []
    for p in paths:
        if not p or not Path(p).is_file(): continue
        for row in read_pairs(Path(p).read_bytes()):
            if row not in seen: seen.add(row); out.append(row)
    return out


def read_computes(maps, manifests):
    """The compute shaders by the library the host loads each from (<key>_b, as shader_load names it): the prewarm lists' C rows in their order, then the shader maps' rows of stage
    compute (column 3; the key is column 4, as shmap_load reads it), each once. Missing files are skipped"""
    out = {}
    for path, kind in [*((p, 'C') for p in manifests or ()), *((p, 'map') for p in maps or ())]:
        if not path or not Path(path).is_file(): continue
        for line in Path(path).read_text(encoding='utf-8').split('\n'):
            c = line.rstrip('\r').split('\t')
            if kind == 'C' and len(c) >= 2 and c[0] == 'C' and c[1]: out.setdefault(c[1], None)
            elif kind == 'C' and len(c) >= 3 and c[0] == 'K' and c[1] and c[2]: out.setdefault(f'{c[1]}_{c[2]}_pc', None)
            elif kind == 'map' and len(c) > 3 and c[2] == 'compute' and c[3]: out.setdefault(c[3] + '_b', None)
    return list(out)


def stamp(chain, zero, text):
    """The host's prebuild stamp (pso_prebuild in nvn_mtl.m): chain version, depth mode, and the pair lists' length in bytes and SHA-256 (first 16 hex digits)"""
    return f'chain\t{chain}\ndepth\t{"near=0" if zero else "near=-w"}\npairs\t{len(text)}\t{hashlib.sha256(text).hexdigest()[:16]}\n'


def functions(path, hashes=False):
    """{entry name: declares function constants} of a .metallib (constants). hashes: {entry name: its HASH tag} instead, what an archive finds the function by. Raises ValueError on a
    file it cannot read"""
    return constants(path, hashes=True) if hashes else {k: bool(v) for k, v in constants(path).items()}


def _constant_names(cnst):
    """The names in a CNST tag: a 16-bit count, then per constant its name (NUL-terminated), a type byte, a 16-bit index and a byte"""
    n, p, out = struct.unpack_from('<H', cnst, 0)[0], 2, []
    for _ in range(n):
        end = cnst.index(b'\0', p); out.append(cnst[p:end].decode()); p = end + 1 + 4
    if p > len(cnst): raise ValueError('a truncated CNST tag')
    return tuple(out)


_META_LOCK = threading.Lock()
_LIB_DIGESTS_LOCK = threading.Lock()
_CONSTANTS_CACHE: dict[tuple, dict] = {}
_USER_LOCS_CACHE: dict[tuple, frozenset[int] | None] = {}
_REFL_CACHE: dict[tuple, object] = {}


def clear_metadata_caches():
    """Clear run-scoped reflection, MTLB header, and AIR user_locations caches."""
    with _META_LOCK:
        _CONSTANTS_CACHE.clear()
        _USER_LOCS_CACHE.clear()
        _REFL_CACHE.clear()


def _norm_path(path):
    return os.path.normpath(os.fspath(path))


def _path_sig(p_str):
    parent = os.path.dirname(p_str)
    st = os.stat(parent) if (parent and os.path.isfile(parent)) else romfs.stat(p_str)
    return (st.st_ino, st.st_size, st.st_mtime_ns)


def _read_reflection(lib_dir, filename):
    """Read and memoize a reflection JSON file keyed by (path, stat signature); returns None on missing or invalid JSON."""
    p_str = _norm_path(os.path.join(os.fspath(lib_dir), filename))
    try:
        sig = _path_sig(p_str)
    except (OSError, ValueError):
        return None
    ck = (p_str, *sig)
    with _META_LOCK:
        if ck in _REFL_CACHE:
            return _REFL_CACHE[ck]
    try:
        with romfs.open(p_str, 'rb') as f:
            obj = json.loads(f.read())
    except (OSError, ValueError):
        obj = None
    with _META_LOCK:
        _REFL_CACHE[ck] = obj
    return obj


def preload_library_index(lib_dir):
    """Single-pass parallel preload of .metallib digests, MTLB function tables, AIR user_locations, and .json reflections via nx18-fast."""
    if subprocess.run is not _ORIG_SUBPROCESS_RUN:
        return False
    lib_str = _norm_path(lib_dir)
    is_img = os.path.isfile(lib_str)
    if not is_img and not os.path.isdir(lib_str):
        return False
    try:
        import nx18_fast, tempfile
        if not nx18_fast.available():
            return False
        with tempfile.TemporaryDirectory(prefix='nx18idx_') as td:
            oj = os.path.join(td, 'index.json')
            r = nx18_fast.run(['pso-index', '--msl', lib_str, '--out', oj], capture=True, check=False)
            if r is None or r.returncode != 0 or not os.path.isfile(oj):
                return False
            data = json.loads(Path(oj).read_bytes())
    except Exception:
        return False

    img_sig = None
    if is_img:
        try:
            st = os.stat(lib_str)
            img_sig = (st.st_ino, st.st_size, st.st_mtime_ns)
        except OSError:
            return False

    def entry_sig(p_str):
        if img_sig is not None:
            return img_sig
        try:
            st = os.stat(p_str)
            return (st.st_ino, st.st_size, st.st_mtime_ns)
        except OSError:
            return None

    mlibs = data.get('metallibs') or {}
    refls = data.get('reflections') or {}
    with _LIB_DIGESTS_LOCK:
        for stem, info in mlibs.items():
            p_str = _norm_path(os.path.join(lib_str, f'{stem}.metallib'))
            sig = entry_sig(p_str)
            if sig is None:
                continue
            sha = info.get('sha256')
            if isinstance(sha, str) and len(sha) == 64:
                _LIB_DIGESTS[(p_str, False, *sig)] = bytes.fromhex(sha)
    with _META_LOCK:
        for stem, info in mlibs.items():
            p_str = _norm_path(os.path.join(lib_str, f'{stem}.metallib'))
            sig = entry_sig(p_str)
            if sig is None:
                continue
            consts = info.get('constants')
            hashes = info.get('hashes')
            if isinstance(consts, list):
                _CONSTANTS_CACHE[(p_str, False, *sig)] = {k: tuple(v) for k, v in consts}
            if isinstance(hashes, list):
                _CONSTANTS_CACHE[(p_str, True, *sig)] = {k: v for k, v in hashes}
            ulocs = info.get('user_locs')
            _USER_LOCS_CACHE[(p_str, *sig)] = None if ulocs is None else frozenset(ulocs)
        for fname, val in refls.items():
            p_str = _norm_path(os.path.join(lib_str, fname))
            sig = entry_sig(p_str)
            if sig is not None:
                _REFL_CACHE[(p_str, *sig)] = val
    return True


def constants(path, hashes=False):
    """{entry name: the names of the function constants it declares, a tuple, empty for none} of a .metallib, from its header: the function list (NAME tags) and each function's public
    metadata (a CNST tag lists its constants). hashes: {entry name: its HASH tag} instead. Raises ValueError on a file it cannot read"""
    p_str = _norm_path(path)
    want_hashes = bool(hashes)
    try:
        sig = _path_sig(p_str)
    except (OSError, ValueError):
        sig = None
    if sig is not None:
        ck = (p_str, want_hashes, *sig)
        with _META_LOCK:
            cached = _CONSTANTS_CACHE.get(ck)
            if cached is not None:
                return dict(cached)
    with romfs.open(path, 'rb') as f: b = f.read(1 << 20)
    if b[:4] != b'MTLB' or len(b) < 0x58: raise ValueError(f'{path}: not a Metal library')
    fo, _, po, ps = struct.unpack_from('<QQQQ', b, 0x18)
    def tags(p, end):
        t = {}
        while p + 4 <= end:
            tag = b[p:p + 4]; p += 4
            if tag == b'ENDT': return t
            n = struct.unpack_from('<H', b, p)[0]; p += 2; t[tag] = b[p:p + n]; p += n
        raise ValueError(f'{path}: unterminated tag list')
    try:
        count = struct.unpack_from('<I', b, fo)[0]; p = fo + 4; names, hs = [], []
        for _ in range(count):   # each entry: its size (counting the size field), then tags
            size = struct.unpack_from('<I', b, p)[0]; t = tags(p + 4, p + size); names.append(t[b'NAME'].rstrip(b'\0').decode()); hs.append(t.get(b'HASH', b'').hex()); p += size
        hash_map = dict(zip(names, hs))
        if want_hashes:
            if sig is not None:
                with _META_LOCK:
                    _CONSTANTS_CACHE[(p_str, True, *sig)] = hash_map
            return dict(hash_map)
        consts, p = [], po
        for _ in range(count):   # each entry: its size (not counting the size field), then tags
            size = struct.unpack_from('<I', b, p)[0]; t = tags(p + 4, p + 4 + size); consts.append(_constant_names(t[b'CNST']) if b'CNST' in t else ()); p += 4 + size
        if p != po + ps: raise ValueError(f'{path}: public metadata does not match the function list')
    except (struct.error, KeyError, UnicodeDecodeError) as e: raise ValueError(f'{path}: unreadable function list ({e})') from e
    const_map = dict(zip(names, consts))
    if sig is not None:
        with _META_LOCK:
            _CONSTANTS_CACHE[(p_str, False, *sig)] = const_map
            _CONSTANTS_CACHE[(p_str, True, *sig)] = hash_map
    return dict(const_map)


def vertex_entry(vj, zero):
    """The entry point a base takes from a vertex shader's library, by its reflection vj: the shader's own (`entry`, or `entry_z` for the near = 0 depth mode) in <key>_b, and in a
    pulling library <key>_bp the name the reflection's `pull` gives that entry point (dmsh_pull.py), which is the shader's own where `pull` names none. As the host takes it
    (nvn_mtl.m: side_entry in shader_load and pre_desc)"""
    z = bool(zero and vj.get('entry_z')); own = vj['entry_z'] if z else vj.get('entry')
    pull = vj.get('pull')
    name = pull.get('entry_z' if z else 'entry') if isinstance(pull, dict) else None
    return name if isinstance(name, str) and name else own


def plan(lib_dir, chain, pairs, zero):
    """The bases the archive holds: [(vertex library, vertex entry, pixel library, pixel entry)], the pairs left to the device (function constants), and counts of the pairs left out"""
    lib_dir = romfs.Path(lib_dir); js, fns = {}, {}
    def refl(key):
        if key not in js:
            js[key] = _read_reflection(lib_dir, f'{key}_b.json')
        return js[key]
    def fn(lib):
        if lib == NOP_LIB: return {NOP_ENTRY: ()}   # the host's, compiled with the build (host_libraries); it declares no constants
        if lib not in fns:
            try: fns[lib] = constants(lib_dir / f'{lib}.metallib')
            except (OSError, ValueError): fns[lib] = None
        return fns[lib]
    bases, rest, seen, left = [], [], set(), dict.fromkeys(('reflection', 'mesh', 'stage inputs', 'library', 'layer', 'primitive ID', 'entry'), 0)
    for vk, fk in pairs:
        depth = not fk   # a depth-only pair: the host's empty fragment
        vj, fj = refl(vk), {'chain': chain, 'entry': NOP_ENTRY} if depth else refl(fk)
        if not vj or not fj or vj.get('chain') != chain or fj.get('chain') != chain: left['reflection'] += 1; continue
        if vj.get('mesh_stage'): left['mesh'] += 1; continue   # a mesh shader's pair (shader_split.py var_pairs, for its padding): its pipelines are mesh pipelines, built at the draw (nvn_geometry.inc mtk_pso)
        ventry = vertex_entry(vj, zero); fentry = fj.get('entry') or 'main0'
        pull = isinstance(vj.get('pull'), dict)
        if not pull and vj.get('vertex_inputs'): left['stage inputs'] += 1; continue
        if vj.get('layer_out'): left['layer'] += 1; continue
        if (fj.get('raster') or {}).get('primitive_id'): left['primitive ID'] += 1; continue
        vl, fl = vk + ('_bp' if pull else '_b'), NOP_LIB if depth else fk + '_b'
        vf, ff = fn(vl), fn(fl)
        if vf is None or ff is None: left['library'] += 1; continue
        if ventry not in vf or fentry not in ff: left['entry'] += 1; continue
        if any(c not in KNOWN_CONSTANTS for c in vf[ventry] + ff[fentry]): rest.append((vk, fk)); continue   # script specializes HOST_CONSTANTS as the host does
        entries = [fentry]   # and the early-test entry point a draw with a depth target takes (fragment_entry, pso_desc): a base of its own (upstream NXNative 1a54371cf)
        early = fj.get('entry_early')
        if isinstance(early, str) and early in ff and all(c in KNOWN_CONSTANTS for c in ff[early]): entries.append(early)
        for e in entries:
            b = (vl, ventry, fl, e)
            if b not in seen: seen.add(b); bases.append(b)
    return bases, rest, left


UPSCALER_SOURCE = re.compile(r'#NDSR@0x[0-9a-f]+$', re.I)   # game.py UPSCALER_SOURCE: compute shaders inside an NDSR pack
_NDSR_EXTRA_TEX_KINDS = frozenset((
    abi.KIND_TBUF, abi.KIND_TEX_UBO, abi.KIND_TBUF_UBO,
    abi.KIND_TEX_C2A, abi.KIND_TEX_POOL, abi.KIND_TEX_HTAB,
))
_NDSR_SSBO_KINDS = frozenset((
    abi.KIND_SBUF, abi.KIND_SBUF_UBO, abi.KIND_SBUF_PUSH,
    abi.KIND_GMEM_MAP, abi.KIND_GMEM_LOG,
))


def upscaler_compute_keys(maps):
    """Candidate NDSR compute shader keys from shader_map.tsv files, matching game.py's upscaler_keys rule
    (compute stage inside an NDSR pack: source ending in #NDSR@0x<hex>). Missing files are skipped"""
    keys = set()
    for path in maps or ():
        if not path or not Path(path).is_file(): continue
        for line in Path(path).read_text(encoding='utf-8').splitlines():
            c = line.split('\t')
            if len(c) >= 5 and c[2] == 'compute' and c[3] and UPSCALER_SOURCE.search(c[4]):
                keys.add(c[3])
    return keys


def _img_is_writable(b):
    if 'rw' in b: return bool(b['rw'])
    ty = b.get('msl_type')
    return isinstance(ty, str) and ('access::write' in ty or 'access::read_write' in ty)


def is_ndsr_upscale_reflection(j):
    """Whether reflection j is an NDSR compute upscale shader intercepted 100% by MetalFX: compute stage with
    exactly 1 sampled texture, 1 writable image, push constants (bank 24), and no SSBOs. Multi-texture or
    non-upscale helper pre-pass shaders inside NDSR packs return False so they stay in the archive"""
    if not isinstance(j, dict) or j.get('stage', 'cs') != 'cs': return False
    binds = j.get('bindings')
    if not isinstance(binds, list) or not binds: return False
    tex = img = writable_img = push = 0
    for b in binds:
        if not isinstance(b, dict): return False
        k = b.get('kind')
        if k == abi.KIND_TEX: tex += 1
        elif k in _NDSR_EXTRA_TEX_KINDS: return False
        elif k == abi.KIND_IMG:
            img += 1
            if _img_is_writable(b): writable_img += 1
        elif k == abi.KIND_IMG_UBO: return False
        elif k == abi.KIND_DRVCB and b.get('bank') == abi.PUSH_BANK: push += 1
        elif k in _NDSR_SSBO_KINDS: return False
    return tex == 1 and img == 1 and writable_img == 1 and push >= 1


def plan_compute(lib_dir, chain, shaders, skip_upscalers=()):
    """The compute pipelines the archive holds, [(library, entry)]: each of shaders (<key>_b) with its reflection's entry; and counts of
    the shaders left out as the host would not find their pipeline (reflection, library, entry point, function constants, and upscaler
    when skip_upscalers omits NDSR upscale shaders intercepted by MetalFX)"""
    lib_dir = romfs.Path(lib_dir); pipes, seen, skipped = [], set(), set()
    skip = set(skip_upscalers)
    keys = ('reflection', 'library', 'entry', 'constants', 'upscaler') if skip else ('reflection', 'library', 'entry', 'constants')
    left = dict.fromkeys(keys, 0)
    for pc in shaders:
        if pc.endswith('_pc'):   # pass-as-compute kernel (<vk>_<fk>_pc.metallib, entry dm_pc; no reflection json, unspecialized off = 0)
            entry = 'dm_pc'
            try: fs = constants(lib_dir / f'{pc}.metallib')
            except (OSError, ValueError): left['library'] += 1; continue
            if entry not in fs: left['entry'] += 1; continue
            if any(c not in KNOWN_CONSTANTS for c in fs[entry]): left['constants'] += 1; continue
            if (pc, entry) not in seen: seen.add((pc, entry)); pipes.append((pc, entry))
            continue
        j = _read_reflection(lib_dir, f'{pc}.json')
        if not isinstance(j, dict) or j.get('chain') != chain or j.get('stage', 'cs') != 'cs': left['reflection'] += 1; continue
        if skip and (pc in skip or (pc.endswith('_b') and pc[:-2] in skip)) and is_ndsr_upscale_reflection(j):
            if pc not in skipped: skipped.add(pc); left['upscaler'] += 1
            continue
        entry = j.get('entry') or 'main0'
        try: fs = constants(lib_dir / f'{pc}.metallib')
        except (OSError, ValueError): left['library'] += 1; continue
        if entry not in fs: left['entry'] += 1; continue
        if any(c not in KNOWN_CONSTANTS for c in fs[entry]): left['constants'] += 1; continue   # script specializes HOST_CONSTANTS, as cps_new looks the pipeline up
        if (pc, entry) not in seen: seen.add((pc, entry)); pipes.append((pc, entry))
    return pipes, left


def read_meshes(manifests):
    """The native task / mesh pipelines of the prewarm lists' M rows, [(task shader key or None, pso_skey hex)], in their order, each once (the host takes a row of exactly three columns)"""
    out = {}
    for path in manifests or ():
        if not path or not Path(path).is_file(): continue
        for line in Path(path).read_bytes().decode('utf-8').split('\n'):   # bytes as they are, split on \n alone, as warm_parse: read_text would turn \r\n into \n, which the host does not
            c = line.split('\t')   # a row ending in \r keeps it in its key, which parse_mesh_key refuses as pso_mesh_skey_parse does
            if len(c) == 3 and c[0] == 'M' and c[1] and c[2]: out.setdefault((None if c[1] == '-' else c[1], c[2]), None)
    return list(out)


def parse_mesh_key(text):
    """An M row's pso_skey hex as pso_mesh_skey_parse reads it: a dict of the fields the pipeline's descriptor depends on, or None where the host refuses the row"""
    if len(text) not in LENGTHS: return None
    try: b = bytes.fromhex(text)
    except ValueError: return None
    b += bytes(SKEY - len(b))
    def cstr(raw): return raw.split(b'\0')[0].decode('ascii', 'replace')
    vs, fs, (vs_stage, fs_stage, merged, fz) = cstr(b[0:24]), cstr(b[24:48]), b[48:52]
    vptr, fptr = struct.unpack_from('<QQ', b, KEY)
    cfmt = list(struct.unpack_from('<8I', b, KEY + 16))
    dfmt, sfmt, samples, blend_en, chmask, a2c = struct.unpack_from('<6I', b, KEY + 48)
    raw = struct.unpack_from('<8Q', b, KEY + 72)
    fsfn, = struct.unpack_from('<Q', b, KEY + 336)
    atest, logic = struct.unpack_from('<2I', b, KEY + 344)
    border, = struct.unpack_from('<I', b, KEY + 416)   # 1: the draw binds a sampler with a twin, so mtk_desc4 keeps the border corrections (fn4_of_b)
    early_read_only = b[KEY + 420]
    if early_read_only > 1: return None
    # pso_ds_pair, then the checks of pso_mesh_skey_parse (a mesh shader in the vertex place, a pixel shader or none, no merged pass, tile fragment or pointer, valid depth / stencil)
    if not dfmt and sfmt == D32S8: dfmt = D32S8
    if not sfmt and dfmt == D32S8: sfmt = D32S8
    ds_ok = (not dfmt or dfmt in (D16, D32, D32S8)) and (not sfmt or sfmt in (S8, D32S8, X32S8)) and (dfmt == sfmt if D32S8 in (dfmt, sfmt) else True)
    if not vs or vs_stage != 4 or (fs and fs_stage != 1) or merged or fz or vptr or fptr or fsfn or not ds_ok: return None
    blend = []
    for i, v in enumerate(raw):   # blend_st's bit fields (nvn_obj.h), lowest first; pso_key_norm drops them where blending is off or the target absent
        on = blend_en >> i & 1 and cfmt[i]
        blend.append({'src_rgb': v >> 3 & 0x7f, 'dst_rgb': v >> 10 & 0x7f, 'src_a': v >> 17 & 0x7f, 'dst_a': v >> 24 & 0x7f, 'eq_rgb': v >> 31 & 7, 'eq_a': v >> 34 & 7,
                      'adv': v >> 37 & 0x3f, 'adv_npm': v >> 43 & 1, 'adv_ovl': v >> 44 & 3} if on else dict.fromkeys(('src_rgb', 'dst_rgb', 'src_a', 'dst_a', 'eq_rgb', 'eq_a', 'adv', 'adv_npm', 'adv_ovl'), 0))
    for i in range(8):
        if not cfmt[i]: blend_en &= ~(1 << i); chmask &= ~(0xf << 4 * i)
    return {'vs': vs, 'fs': fs, 'cfmt': cfmt, 'dfmt': dfmt, 'sfmt': sfmt, 'samples': samples, 'blend_en': blend_en, 'chmask': chmask, 'a2c': a2c, 'blend': blend, 'atest': atest, 'logic': logic, 'border': border, 'early_read_only': early_read_only}


def adv_blend(b):
    """adv_blend in nvn_mtl.m: a Porter-Duff advanced mode as fixed-function factors with the ADD equation; another mode keeps the state's own functions, as the host does"""
    f = ADV_BLEND.get(b['adv']) if b['adv'] else None
    if not f or b['adv_ovl'] or (b['adv_npm'] and f[0] not in (B_ONE, B_ZERO)): return b
    return dict(b, src_rgb=B_SA if b['adv_npm'] and f[0] == B_ONE else f[0], dst_rgb=f[1], src_a=f[2], dst_a=f[3], eq_rgb=1, eq_a=1)


def write_mask(m):
    return 'All' if m == 15 else 'None' if not m else ' '.join(n for bit, n in ((1, 'Red'), (2, 'Green'), (4, 'Blue'), (8, 'Alpha')) if m & bit)


DEFAULT_COLOUR = ('Invalid', 'All', 'Disabled', 'Add', 'Add', 'Zero', 'Zero', 'One', 'One')   # pso_col4 of an absent target: MTLRenderPipelineColorAttachmentDescriptor's defaults


def fragment_entry(k, fj, funcs):
    """pso_desc's fragment entry point for a pipeline that is not merged and has no specialized fragment: the dual-source one (entry_d, pso_reads_src1) where the targets call for it,
    else the shader's entry. A colour target of another class than main0 declares (pso_cls: the reflection's float_colors / uint_colors / sint_colors, every output a float when it
    has none) takes the typed-output entry point (entry_u, typed_fn), specialized for the pipeline's classes: the build puts it in the side library <key>_bx with its constants, so
    such a row is left out ('entry' when funcs, the base library's, does not hold it; 'constants' when it declares any); a shader without one keeps main0, as pso_desc does with its red
    line. (entry, dual, dual_fn), or a reason the row is left out.
    A base leaves the colour state open but not its fragment function, so a layout base (plan_layout) takes this choice as the pipeline's colour targets make it"""
    raster = fj.get('raster') if isinstance(fj.get('raster'), dict) else {}
    colors = raster.get('colors'); known = isinstance(colors, list)
    mask = sum(1 << c for c in set(colors) if isinstance(c, int) and 0 <= c < 8) if known else 0
    cfmt, entry = k['cfmt'], fj.get('entry')
    def has(name): return bool(name) and name in funcs
    bits = {c: raster.get(c) for c in ('float_colors', 'uint_colors', 'sint_colors')}
    classes = all(isinstance(v, int) and not isinstance(v, bool) for v in bits.values())
    fn = entry
    for i in range(8):
        if not cfmt[i]: continue
        if classes:
            ui, si, fi = (int(bits[k] or 0) for k in ('uint_colors', 'sint_colors', 'float_colors'))   # all ints here (classes)
            decl = 1 if ui >> i & 1 else 2 if si >> i & 1 else 0 if fi >> i & 1 else None
            if decl is None: continue   # an output main0 does not declare takes no constant
        else:
            if known and not mask >> i & 1: continue
            decl = 0   # a reflection without the classes: every output a float, as the translator declares them
        kind = 1 if cfmt[i] in UINT_FORMATS else 2 if cfmt[i] in SINT_FORMATS else 0
        if kind != decl: fn = fj.get('entry_u') or entry; break   # main0_u for the classes; a shader without one keeps main0 (pso_desc's red line)
    b0 = adv_blend(k['blend'][0])
    src1 = cfmt[0] and k['blend_en'] & 1 and any(b0[x] in B_SRC1 for x in ('src_rgb', 'dst_rgb', 'src_a', 'dst_a'))
    dual = bool(known and mask & 2 and fn == entry and src1 and not k.get('logic'))   # a logic operation takes the place of blending
    dual_fn = bool(dual and has(fj.get('entry_d')))
    if dual_fn: fn = fj['entry_d']
    # pso_desc's early-test entry point of a texture-pool shader (entry_early, dmsh_reflect.pool_early_variant; DM_NVN_POOL_EARLY): in place of main0 itself, with no alpha test, alpha to
    # coverage or logic operation, and a depth or stencil target
    early = fj.get('entry_early')
    if fn == entry and has(early) and not k.get('a2c') and not k.get('atest') and not k.get('logic') and (k.get('dfmt') or k.get('sfmt')) and (not fj.get('early_read_only') or k.get('early_read_only')): fn = early
    if not has(fn): return 'entry'
    if funcs[fn]: return 'constants'
    return fn, dual, dual_fn


def mesh_fragment(k, fj, funcs):
    """pso_desc's fragment entry and colour attachments for a native mesh pipeline (no vertex shader, not merged, no specialized fragment): the entry point of fragment_entry,
    write masks limited to the outputs the shader writes and maps, blending only on written float targets, an unwritten second source as zero.
    (entry, colours), or a reason the row is left out"""
    raster = fj.get('raster') if isinstance(fj.get('raster'), dict) else {}
    colors = raster.get('colors'); known = isinstance(colors, list)
    mask = sum(1 << c for c in set(colors) if isinstance(c, int) and 0 <= c < 8) if known else 0
    omap = raster.get('omap') if isinstance(raster.get('omap'), int) and not isinstance(raster.get('omap'), bool) else None
    cfmt = k['cfmt']
    chosen = fragment_entry(k, fj, funcs)
    if isinstance(chosen, str): return chosen
    fn, dual, dual_fn = chosen
    colours = []
    for i in range(8):
        f = cfmt[i]
        if not f: colours.append(DEFAULT_COLOUR); continue
        if f not in PIXEL_FORMATS: return 'format'
        m = k['chmask'] >> 4 * i & 0xf
        unwritten = known and (not mask >> i & 1 or (dual_fn and i == 1))
        if unwritten: m = 0
        elif omap is not None: m &= omap >> 4 * i & 0xf
        if k['blend_en'] >> i & 1 and not unwritten and f not in UINT_FORMATS and f not in SINT_FORMATS:
            bl = adv_blend(k['blend'][i])
            if known and (not mask & 2 or (dual and not dual_fn)): bl = dict(bl, **{x: B_SRC1.get(bl[x], bl[x]) for x in ('src_rgb', 'dst_rgb', 'src_a', 'dst_a')})
            fac = {x: BLEND_FACTORS.get(bl[x], 'One') for x in ('dst_a', 'dst_rgb', 'src_a', 'src_rgb')}
            colours.append((PIXEL_FORMATS[f], write_mask(m), 'Enabled', BLEND_OPS.get(bl['eq_a'], 'Add'), BLEND_OPS.get(bl['eq_rgb'], 'Add'),
                            fac['dst_a'], fac['dst_rgb'], fac['src_a'], fac['src_rgb']))
        else: colours.append((PIXEL_FORMATS[f], write_mask(m), *DEFAULT_COLOUR[2:]))
    return fn, tuple(colours)


def plan_mesh(lib_dir, chain, rows, zero, allow_mesh_nop=False):
    """The native task / mesh pipelines the archive holds, [MeshPipe], from the M rows (read_meshes) as the host's prewarm builds them (mtk_build), and counts of the rows left out.
    When allow_mesh_nop is True, depth-only M rows with no pixel shader use the host's empty mesh fragment (dm/gfx/msl/mesh_nop.metal: dm_mesh_nop), matching mtk_nop_fragment()."""
    lib_dir = romfs.Path(lib_dir); js, fns = {}, {}
    def refl(key):
        if key not in js:
            raw = _read_reflection(lib_dir, f'{key}.json')
            js[key] = raw if isinstance(raw, dict) and raw.get('chain') == chain else None
        return js[key]
    def fn(lib):
        if lib == MESH_NOP_LIB: return {MESH_NOP_ENTRY: ()}
        if lib not in fns:
            try: fns[lib] = constants(lib_dir / f'{lib}.metallib')
            except (OSError, ValueError): fns[lib] = None
        return fns[lib]
    # A function's constants the script cannot specialize as the host does: any but HOST_CONSTANTS, or any at all where the host takes the function unspecialized (no border
    # variant: the mesh shader's own object entry, which mtk_desc4 takes by fn4_of; every function of a row that keeps the border corrections)
    def other(cs, plain=False): return any(plain or c not in KNOWN_CONSTANTS for c in cs)
    pipes, seen = [], set()
    left: dict[str, int] = dict.fromkeys(('key', 'reflection', 'stages', 'library', 'entry', 'constants', 'no pixel shader', 'side library', 'format'), 0)
    for task, text in rows:
        k = parse_mesh_key(text)
        if not k: left['key'] += 1; continue
        if k['atest'] or k['logic']: left['side library'] += 1; continue
        depth_only = not k['fs']
        if depth_only and not allow_mesh_nop: left['no pixel shader'] += 1; continue
        mj = refl(k['vs'])
        fj = {'chain': chain, 'entry': MESH_NOP_ENTRY, 'raster': {'colors': []}} if depth_only else refl(k['fs'])
        tj = refl(task) if task else None
        if not mj or not fj or (task and not tj): left['reflection'] += 1; continue
        ms, ts = mj.get('mesh_stage'), tj.get('mesh_stage') if tj else None
        if not isinstance(ms, dict) or ms.get('kind') == 'ts' or (task and (not isinstance(ts, dict) or ts.get('kind') != 'ts')) or bool(task) != bool(ms.get('task')):   # as warm_task takes a row
            left['stages'] += 1; continue
        ments = [k['vs'], mj['entry_z'] if zero and mj.get('entry_z') else mj.get('entry')]
        obj = [task, (tj or {}).get('entry')] if task else [k['vs'], mj.get('entry_object')]
        flib = MESH_NOP_LIB if depth_only else k['fs']
        mf, of, ff = fn(k['vs']), fn(obj[0]), fn(flib)
        if mf is None or of is None or ff is None: left['library'] += 1; continue
        if ments[1] not in mf or obj[1] not in of: left['entry'] += 1; continue
        plain = bool(k['border'])
        if other(mf[ments[1]], plain) or other(of[obj[1]], plain or not task): left['constants'] += 1; continue
        if not depth_only and fj.get('entry') in ff and other(ff[fj['entry']], plain): left['constants'] += 1; continue   # shader_load specializes every entry point of such a shader
        frag = mesh_fragment(k, fj, {e: other(cs, plain) for e, cs in ff.items()})
        if isinstance(frag, str): left[frag] += 1; continue
        u16 = lambda d, x: int(d.get(x) or 0) & 0xffff   # NvShader keeps the threads and payload as uint16_t
        p = MeshPipe(tuple(obj), tuple(ments), (flib, frag[0]), u16(ts, 'threads') if task else 1, u16(ms, 'threads'), (u16(ts, 'payload') + 15) & ~15 if task else 16,
                     k['samples'] or 1, bool(k['a2c']), frag[1])
        if p not in seen: seen.add(p); pipes.append(p)
    return pipes, left


class LayoutBase(NamedTuple):
    """The base of a pipeline with a vertex layout as pso_desc / pso_desc4 describe it (nvn_mtl.m): (library, entry) of the vertex and fragment functions, the vertex descriptor
    (attributes: ((index, format, offset, buffer index), ...); layouts: ((buffer index, stride, step function, step rate), ...), each sorted), the sample count and alpha to coverage;
    every colour attachment unspecialized"""
    vert: tuple
    frag: tuple
    attributes: tuple
    layouts: tuple
    samples: int
    a2c: bool


# vfmt in nvn_mtl.m: NVN's vertex formats (NVNformat) → MTLVertexFormat, by the script's names (metal4-pipelines-script(5), ATTRIBUTE FORMAT: the enumerator less its prefix);
# the *_UI2F / *_I2F formats (vconv_i2f) are read through the integer format of the same layout (vfmt_name), which Metal's fetch converts into a float input (8 / 16-bit, i2f_native)
VFMT = {0x01: 'UCharNormalized', 0x02: 'CharNormalized', 0x03: 'UChar', 0x04: 'Char', 0x05: 'Half', 0x06: 'UShortNormalized', 0x07: 'ShortNormalized', 0x08: 'UShort', 0x09: 'Short',
        0x0A: 'Float', 0x0B: 'UInt', 0x0C: 'Int', 0x0D: 'UChar2Normalized', 0x0E: 'Char2Normalized', 0x0F: 'UChar2', 0x10: 'Char2', 0x11: 'Half2', 0x12: 'UShort2Normalized',
        0x13: 'Short2Normalized', 0x14: 'UShort2', 0x15: 'Short2', 0x16: 'Float2', 0x17: 'UInt2', 0x18: 'Int2', 0x19: 'UChar3Normalized', 0x1A: 'Char3Normalized', 0x1B: 'UChar3',
        0x1C: 'Char3', 0x1D: 'Half3', 0x1E: 'UShort3Normalized', 0x1F: 'Short3Normalized', 0x20: 'UShort3', 0x21: 'Short3', 0x22: 'Float3', 0x23: 'UInt3', 0x24: 'Int3',
        0x25: 'UChar4Normalized', 0x26: 'Char4Normalized', 0x27: 'UChar4', 0x28: 'Char4', 0x29: 'Half4', 0x2A: 'UShort4Normalized', 0x2B: 'Short4Normalized', 0x2C: 'UShort4',
        0x2D: 'Short4', 0x2E: 'Float4', 0x2F: 'UInt4', 0x30: 'Int4', 0x3D: 'UInt1010102Normalized', 0x69: 'Int1010102Normalized', 0x3F: 'FloatRG11B10', 0x9A: 'UChar4Normalized_BGRA'}
VF_U = ('UChar', 'UChar2', 'UChar3', 'UChar4', 'UShort', 'UShort2', 'UShort3', 'UShort4', 'UInt', 'UInt2', 'UInt3', 'UInt4')   # vfmt_for_ct's U / I / F
VF_I = ('Char', 'Char2', 'Char3', 'Char4', 'Short', 'Short2', 'Short3', 'Short4', 'Int', 'Int2', 'Int3', 'Int4')
VF_F = ('Float', 'Float2', 'Float3', 'Float4')
VF_P = {'UCharNormalized': 0, 'CharNormalized': 0, 'UChar2Normalized': 1, 'Char2Normalized': 1, 'UChar3Normalized': 2, 'Char3Normalized': 2, 'UChar4Normalized': 3,   # vfmt_for_ct's P
        'Char4Normalized': 3, 'UChar4Normalized_BGRA': 3, 'UShortNormalized': 4, 'ShortNormalized': 4, 'Half': 4, 'UShort2Normalized': 5, 'Short2Normalized': 5, 'Half2': 5,
        'UShort3Normalized': 6, 'Short3Normalized': 6, 'Half3': 6, 'UShort4Normalized': 7, 'Short4Normalized': 7, 'Half4': 7, 'UInt1010102Normalized': 8,
        'Int1010102Normalized': 8, 'FloatRG11B10': 8}
# The formats the script can name (metal4-pipelines-script(5), ATTRIBUTE FORMAT): FloatRG11B10 is not among them, so a row whose layout has it is left to the device
SCRIPT_VFORMATS = {*VF_U, *VF_I, *VF_F, *(n for n in VF_P if n != 'FloatRG11B10'), 'Invalid'}
CT_FLOAT, CT_UINT, CT_INT = 0, 1, 2   # nvn_refl.h NVN_CT_*


def vformat_size(name):   # bytes of one element of a vertex format (the script's name)
    if name in ('UInt1010102Normalized', 'Int1010102Normalized', 'UChar4Normalized_BGRA', 'FloatRG11B10'): return 4
    base = name.replace('Normalized', '')
    n = int(base[-1]) if base[-1].isdigit() else 1
    return n * (1 if 'Char' in base else 2 if 'Short' in base or 'Half' in base else 4)
VCONV_SLOT0, VCONV_MAX, ZERO_SLOT = 1, 12, 30   # nvn_mtl.m: the converted attributes' buffer slots, the zero buffer's


def vconv_ncomp(f):   # nvn_mtl.m vconv_ncomp: components of a float-type format that an integer input takes converted; 0 = not one
    return (1 if f in (0x01, 0x02, 0x05, 0x06, 0x07, 0x0A) else 2 if f in (0x0D, 0x0E, 0x11, 0x12, 0x13, 0x16) else 3 if f in (0x19, 0x1A, 0x1D, 0x1E, 0x1F, 0x22, 0x3F)
            else 4 if f in (0x25, 0x26, 0x29, 0x2A, 0x2B, 0x3D, 0x69, 0x9A) else 0)


def vconv_int(f):   # nvn_mtl.m vconv_int: (components, bits, signed) of an 8 / 16-bit integer format, None for any other
    t = (0x03, 0x04, 0x08, 0x09, 0x0F, 0x10, 0x14, 0x15, 0x1B, 0x1C, 0x20, 0x21, 0x27, 0x28, 0x2C, 0x2D)
    if f not in t: return None
    i = t.index(f); return i // 4 + 1, 16 if i & 2 else 8, i & 1


def vconv_i2f(f):   # nvn_mtl.m vconv_i2f: (components, bits, signed) of an integer-read-as-float format (0x51-0x68), None for any other
    if f < 0x51 or f > 0x68: return None
    i = (f - 0x51) >> 1; return i // 3 + 1, 8 << (i % 3), (f - 0x51) & 1


def vfmt_name(f):   # nvn_mtl.m vfmt: the format's name, None for MTLVertexFormatInvalid
    if f in VFMT: return VFMT[f]
    c = vconv_i2f(f)
    if not c: return None
    n, bits, sgn = c
    return (VF_I if sgn else VF_U)[(0 if bits == 8 else 4 if bits == 16 else 8) + n - 1]


def vfmt_for_ct(f, ct):   # nvn_mtl.m vfmt_for_ct: the format corrected by the input's component type
    iu = VF_U.index(f) if f in VF_U else -1; ii = VF_I.index(f) if f in VF_I else -1; iff = VF_F.index(f) if f in VF_F else -1
    if ct == CT_UINT:
        if iu >= 0: return f
        if ii >= 0: return VF_U[ii]
        if iff >= 0: return VF_U[8 + iff]
    elif ct == CT_INT:
        if ii >= 0: return f
        if iu >= 0: return VF_I[iu]
        if iff >= 0: return VF_I[8 + iff]
    else:
        if iu < 0 and ii < 0: return f
        if 8 <= iu < 12 or 8 <= ii < 12: return VF_F[(iu if iu >= 8 else ii) - 8]
    if ct in (CT_UINT, CT_INT) and f in VF_P: return (VF_U if ct == CT_UINT else VF_I)[VF_P[f]]
    return f


def parse_render_key(text):
    """An R row's pso_skey hex as pso_skey_parse reads it (pso_key_norm applied): the fields pso_desc's descriptor of a base depends on, or None where the host refuses the row"""
    if len(text) not in LENGTHS: return None
    try: b = bytes.fromhex(text)
    except ValueError: return None
    b += bytes(SKEY - len(b))
    def cstr(raw): return raw.split(b'\0')[0].decode('ascii', 'replace')
    vs, fs, (vs_stage, fs_stage, merged, fz) = cstr(b[0:24]), cstr(b[24:48]), b[48:52]
    cfmt = list(struct.unpack_from('<8I', b, KEY + 16))
    border, = struct.unpack_from('<I', b, KEY + 416)   # 1: the draw binds a sampler with a twin, so pso_build keeps the border corrections (off = !border)
    early_read_only = b[KEY + 420]
    if early_read_only > 1: return None
    dfmt, sfmt, samples, blend_en, chmask, a2c = struct.unpack_from('<6I', b, KEY + 48)   # dfmt / sfmt: only whether there is one (fragment_entry's early-test entry point)
    raw = struct.unpack_from('<8Q', b, KEY + 72)
    attr = [struct.unpack_from('<I', b, KEY + 136 + 4 * i)[0] for i in range(16)] + [struct.unpack_from('<I', b, KEY + 352 + 4 * i)[0] for i in range(16)]
    stream = [struct.unpack_from('<2I', b, KEY + 200 + 8 * i) for i in range(16)]
    atest, logic = struct.unpack_from('<2I', b, KEY + 344)
    if not merged:   # pso_key_norm: an absent target has no blending and no channels
        for i in range(8):
            if not cfmt[i]: blend_en &= ~(1 << i); chmask &= ~(0xf << 4 * i)
    blend = []
    for i, v in enumerate(raw):
        on = blend_en >> i & 1
        blend.append({'src_rgb': v >> 3 & 0x7f, 'dst_rgb': v >> 10 & 0x7f, 'src_a': v >> 17 & 0x7f, 'dst_a': v >> 24 & 0x7f, 'eq_rgb': v >> 31 & 7, 'eq_a': v >> 34 & 7,
                      'adv': v >> 37 & 0x3f, 'adv_npm': v >> 43 & 1, 'adv_ovl': v >> 44 & 3} if on else dict.fromkeys(('src_rgb', 'dst_rgb', 'src_a', 'dst_a', 'eq_rgb', 'eq_a', 'adv', 'adv_npm', 'adv_ovl'), 0))
    return {'vs': vs, 'fs': fs, 'vs_stage': vs_stage, 'fs_stage': fs_stage, 'merged': merged, 'fz': fz, 'cfmt': cfmt, 'dfmt': dfmt, 'sfmt': sfmt, 'samples': samples, 'blend_en': blend_en, 'chmask': chmask,
            'a2c': a2c, 'blend': blend, 'attr': [(a & 0xff, a >> 8 & 0x7ffff, a >> 27 & 0x1f) for a in attr], 'stream': stream, 'atest': atest, 'logic': logic,
            'border': border, 'early_read_only': early_read_only}


def read_layouts(manifests):
    """The R rows of the prewarm lists (pso_manifest.tsv), [pso_skey hex], in their order, each once (the host's warm list takes a row of two columns or more)"""
    out = {}
    for path in manifests or ():
        if not path or not Path(path).is_file(): continue
        if str(path).endswith('.gz'):
            import gzip
            with gzip.open(path, 'rb') as f: raw_text = f.read().decode('utf-8')
        else:
            raw_text = Path(path).read_bytes().decode('utf-8')
        for line in raw_text.split('\n'):   # as read_meshes: a two-column row ending in \r is refused by parse_render_key, as pso_skey_parse refuses it
            c = line.split('\t')
            if len(c) >= 2 and c[0] == 'R' and c[1]: out.setdefault(c[1], None)
    return list(out)


def vertex_inputs(vj):
    """The reflection's vertex inputs as nvn_refl.m reads them: [(location = NVN attribute = Metal attribute, component type, {component type: shadow attribute index})], and whether
    the shader has shadow inputs (has_vin); None for a reflection the host refuses"""
    ins = []
    for v in vj.get('vertex_inputs') or ():
        loc, t = int(v.get('location', -1)), str(v.get('msl_type', ''))
        if not 0 <= loc < 32: return None
        ins.append((loc, CT_UINT if t.startswith('uint') else CT_INT if t.startswith('int') else CT_FLOAT, {}))
    vin = vj.get('vin') if isinstance(vj.get('vin'), dict) else {}
    used = False
    for e in vin.get('shadow') or ():
        hit = [x for x in ins if x[0] == int(e.get('location', -1))]
        if not hit or hit[0][1] == CT_FLOAT: return None
        for name, ct in (('float', CT_FLOAT), ('sint', CT_INT), ('uint', CT_UINT)):
            if name in e: hit[0][2][ct] = int(e[name]); used = True
    return ins, used


def i2f_native(f):   # nvn_mtl.m vin_i2f_native: an 8 / 16-bit integer-read-as-float format, which Metal's fetch converts into a float input (native integer-to-float fetch, on by default:
    c = vconv_i2f(f)   # a device run with DM_NVN_I2F_NATIVE=0 builds such layouts itself; a row is never a capture's, whose routes are the CPU conversion's)
    return bool(c) and c[1] < 32


def vin_ct(v, f, on):   # nvn_mtl.m vin_ct: the class input v takes its attribute as (on: the shadow inputs; native integer-to-float fetch is always on here)
    _, ct, sh = v
    if not on or ct == CT_FLOAT: return ct
    c = vconv_int(f)
    want = CT_FLOAT if vconv_ncomp(f) or i2f_native(f) else (CT_INT if c[2] else CT_UINT) if c else ct
    return want if want != ct and want in sh else ct


def vconv_wanted(v, f, on):   # nvn_mtl.m vconv_wanted: input v of this pipeline takes the CPU's converted data
    _, ct, _ = v
    if vconv_i2f(f): return not i2f_native(f) or vin_ct(v, f, on) != CT_FLOAT   # native fetch into a float input or a float shadow
    c = vconv_int(f)
    if ct == CT_FLOAT: return bool(c)
    if vin_ct(v, f, on) != ct: return False
    return bool(vconv_ncomp(f) or (c and c[2] != (ct == CT_INT)))


def vertex_descriptor(k, ins, on):
    """pso_desc's MTLVertexDescriptor for key k (parse_render_key) and the shader's inputs (vertex_inputs), on: the shadow inputs are used (vin_on). (attributes, layouts) as
    LayoutBase holds them, or the reason the row is left out: 'format' (a format the script cannot name), 'stride' (an attribute metal-tt would refuse)"""
    attrs, layouts, nconv = {}, {}, 0
    def zero(i, ct): attrs[i] = ('UInt4' if ct == CT_UINT else 'Int4' if ct == CT_INT else 'Float4', 0, ZERO_SLOT); layouts[ZERO_SLOT] = (32, 'Constant', 0)   # nvn_mtl.m ZERO_ATTR: stride 32, so the absent default at offset 16 fits it (metal-tt refuses an attribute past its stride)
    def step(st):
        stride, div = k['stream'][st] if st < 16 else (0, 0)
        return ('Constant', 0) if stride == 0 else ('PerInstance', div) if div else ('PerVertex', 1)
    for v in ins:
        loc, vct, sh = v
        fmt, off, st = k['attr'][loc] if loc < 32 else (0, 0, 0)
        vf = vfmt_name(fmt) if loc < 32 else None
        ct = vin_ct(v, fmt, 1) if on else vct
        at = loc if ct == vct else sh[ct]
        if on:
            if at != loc: zero(loc, vct)
            for q in (CT_FLOAT, CT_UINT, CT_INT):
                if q in sh and sh[q] != at: zero(sh[q], q)
        if vf is None:
            zero(at, ct)
            if not fmt: attrs[at] = (attrs[at][0], 16, ZERO_SLOT)   # nvn_mtl.m pso_desc: an absent attribute reads (0, 0, 0, 1.0) at offset 16 (vertex_constants)
            continue
        if vconv_wanted(v, fmt, on) and nconv < VCONV_MAX:
            slot = VCONV_SLOT0 + nconv; nconv += 1
            attrs[loc] = ('UInt4' if vct == CT_UINT else 'Int4' if vct == CT_INT else 'Float4', 0, slot); layouts[slot] = (16, *step(st))
            continue
        vf = vfmt_for_ct(vf, ct)
        slot = 16 + st if st < 14 else st
        attrs[at] = (vf, off, slot)
        stride = k['stream'][st][0] if st < 16 else 0
        layouts[slot] = (stride or 4, *step(st))
    if any(a[0] not in SCRIPT_VFORMATS for a in attrs.values()): return 'format'
    # metal-tt refuses an attribute that does not fit its buffer's stride ("the attribute offset (0) + attribute size (8) must be <= the stride of the buffer (4)"), which the device's
    # compiler takes (a constant stream: pso_desc gives it stride 4 whatever its format), and its refusal cost the whole group: such a row is left to the device
    if any(off + vformat_size(f) > layouts[b][0] for f, off, b in attrs.values() if b in layouts): return 'stride'
    return tuple((i, *a) for i, a in sorted(attrs.items())), tuple((i, *l) for i, l in sorted(layouts.items()))


def plan_layout(lib_dir, chain, rows, zero, pair_bases=()):
    """The bases of the prewarm lists' R rows, [LayoutBase], as the host's prewarm builds them (warm_task: pso_build(pso_desc(...)), the base pso_desc4 makes with the colour state
    unspecialized), and counts of the rows left out: a key that does not parse, a merged pass, a specialized fragment (fz: the merge's own function, or the mark of transform
    feedback, geometry capture, rasterizer discard or view amplification, which pso_desc builds with another vertex function or none), the alpha test or a logic operation (side libraries), a reflection of another chain version or none, a mesh shader, a vertex
    shader that writes the layer (an input primitive class), a pixel shader that reads the primitive ID (built whole), a missing library or entry point, a function with function
    constants other than HOST_CONSTANTS, or with any when the row keeps the border corrections (its key's border: pso_build then takes the functions unspecialized), which are
    specialized on the device, a vertex format the script cannot name, an attribute that does not fit its buffer's stride (metal-tt refuses it). A row whose vertex shader has no stage input has no layout: its base is the pair base when the
    pair lists name it (pair_bases), else one of these with no vertex descriptor"""
    lib_dir = romfs.Path(lib_dir); js, fns = {}, {}
    def refl(key):
        if key not in js:
            raw = _read_reflection(lib_dir, f'{key}.json')
            js[key] = raw if isinstance(raw, dict) and raw.get('chain') == chain else None
        return js[key]
    def fn(lib):
        if lib == NOP_LIB: return {NOP_ENTRY: ()}
        if lib not in fns:
            try: fns[lib] = constants(lib_dir / f'{lib}.metallib')
            except (OSError, ValueError): fns[lib] = None
        return fns[lib]
    def other(cs, plain): return any(plain or c not in KNOWN_CONSTANTS for c in cs)   # as plan_mesh: script specializes HOST_CONSTANTS where pso_build takes fn_off's function
    pairs = set(pair_bases); out, seen = [], set()
    left: dict[str, int] = dict.fromkeys(('key', 'merged', 'specialized', 'side library', 'reflection', 'mesh', 'layer', 'primitive ID', 'library', 'entry', 'constants', 'format',
                                          'stride'), 0)
    for text in rows:
        k = parse_render_key(text)
        if not k or not k['vs'] or k['vs_stage'] != 0 or (k['fs'] and k['fs_stage'] != 1): left['key'] += 1; continue
        if k['fz']: left['specialized'] += 1; continue   # pso_skey.fz: a specialized fragment (bf_fn) or a mark (transform feedback, geometry capture, rasterizer discard, amplification)
        if k['merged']: left['merged'] += 1; continue   # a merged pass: lmap maps its outputs, which the base's fragment choice and the alpha test depend on
        if k['atest'] or k['logic']: left['side library'] += 1; continue
        vj = refl(k['vs']); fj: dict | None = refl(k['fs']) if k['fs'] else {'entry': NOP_ENTRY}   # dict, not the literal's dict[str, str]: a reflection's values are not all strings
        ins = vertex_inputs(vj) if vj else None
        if not vj or not fj or ins is None: left['reflection'] += 1; continue
        if vj.get('mesh_stage'): left['mesh'] += 1; continue
        if vj.get('layer_out'): left['layer'] += 1; continue
        if (fj.get('raster') or {}).get('primitive_id'): left['primitive ID'] += 1; continue
        ins, has_vin = ins
        ventry = vj['entry_z'] if zero and vj.get('entry_z') else vj.get('entry')
        vf = fn(k['vs'])
        if vf is None: left['library'] += 1; continue
        if ventry not in vf: left['entry'] += 1; continue
        plain = bool(k['border'])
        if other(vf[ventry], plain): left['constants'] += 1; continue
        vlib = k['vs']
        need = has_vin and any(vin_ct(v, k['attr'][v[0]][0], 1) != v[1] for v in ins)
        bv = (fn(k['vs'][:-2] + '_bv') if need else None) or {}   # vin_fn: <key less _b>_bv; no library or entry point there keeps the conversion
        on = ventry in bv
        if on:
            if other(bv[ventry], plain): left['constants'] += 1; continue
            vlib = k['vs'][:-2] + '_bv'
        if k['fs']:
            ff = fn(k['fs'])
            if ff is None: left['library'] += 1; continue
            if fj.get('entry') in ff and other(ff[fj['entry']], plain): left['constants'] += 1; continue   # shader_load specializes every entry point of such a shader
            chosen = fragment_entry(k, fj, {e: other(cs, plain) for e, cs in ff.items()})
            if isinstance(chosen, str): left[chosen] += 1; continue
            frag = (k['fs'], chosen[0])
        else: frag = (NOP_LIB, NOP_ENTRY)   # a depth-only program: pso_desc4's nop_fragment
        vd = vertex_descriptor(k, ins, on)
        if isinstance(vd, str): left[vd] += 1; continue
        b = LayoutBase((vlib, ventry), frag, *vd, k['samples'] or 1, bool(k['a2c']))
        if not b.attributes and not b.layouts and b.samples == 1 and not b.a2c and (vlib, ventry, *frag) in pairs: continue   # the pair base
        if b not in seen: seen.add(b); out.append(b)
    return out, left


class StandIn(LayoutBase):
    """A stand-in: the pulling base of a shader pair an R row draws with, as hybrid_get looks it up (pso_desc_pull in nvn_mtl.m: pso_desc's pipeline with the pulling vertex function
    <key>_bp and no vertex descriptor, the fragment entry the row's colour targets call for, the row's samples and alpha to coverage, colour unspecialized). A LayoutBase with no
    vertex descriptor, compiled in groups of its own (s<index>)"""
    __slots__ = ()


USER_LOC = re.compile(rb'user\(locn(\d+)\)')


def user_locations(path):
    """The [[user(locnN)]] locations a library's functions name, from the metadata strings of its AIR (air.vertex_output / air.fragment_input: a vertex library's outputs, a fragment
    library's inputs), {N}; None when the file cannot be read or holds no AIR metadata strings (no 'air.' at all), so nothing is known. Each string is stored once per library, so
    the set is the union over its functions (main0, main0_z, the integer and dual-source entries), and it holds no types: a pair whose types differ is left to metal-tt's refusal"""
    p_str = _norm_path(path)
    try:
        sig = _path_sig(p_str)
    except (OSError, ValueError):
        return None
    ck = (p_str, *sig)
    with _META_LOCK:
        if ck in _USER_LOCS_CACHE:
            cached = _USER_LOCS_CACHE[ck]
            return None if cached is None else set(cached)
    try:
        with romfs.open(path, 'rb') as f: b = f.read()
    except (OSError, ValueError): return None
    res = None if b'air.' not in b else {int(m.group(1)) for m in USER_LOC.finditer(b)}
    with _META_LOCK:
        _USER_LOCS_CACHE[ck] = None if res is None else frozenset(res)
    return res


def plan_standins(lib_dir, chain, rows, zero, pair_bases=()):
    """The stand-ins of the prewarm lists' R rows, [StandIn]: for each row whose vertex shader has a pulling library (its reflection's pull: the shaders with stage inputs), the pulling
    base hybrid_get asks for when a draw of the same pair misses its pipeline (another vertex layout or colour state than the row's), so the draw has a stand-in from the app instead
    of waiting for the compiler. The shader split pairs single-stage programs through a cover (shader_pairs.tsv), and its other lists miss pairs made only at draw time, so the pair
    bases (plan) are not the pairs these games draw with; the R rows are, as the device recorded them. They are read here alone, never by the shader build: a pair list of their own
    would feed vs_pad's padding (dmsh_build.py load_pairs) and the libraries' inputs, and the host's prebuild stamp (prebuilt.tsv) covers only the pair lists.
    Left out, counted by reason: the reasons plan_layout leaves a row out (key, merged, specialized, side library, reflection, mesh, layer, primitive ID, library, entry, constants),
    a vertex shader with no pulling library (no stand-in: its draws wait, or it has no stage input and the row's own base serves), a base the pair bases already hold (pair base), a
    base met before (each once, not counted), and the interface check of GitHub issue #283: a pixel shader that reads a [[user(locnN)]] input the pulling vertex library does not
    write (user_locations), which metal-tt refuses, and with it its group (the groups are halved down to a base it refuses, as the layout groups are)"""
    lib_dir = romfs.Path(lib_dir); js, fns, locs = {}, {}, {}
    def refl(key):
        if key not in js:
            raw = _read_reflection(lib_dir, f'{key}.json')
            js[key] = raw if isinstance(raw, dict) and raw.get('chain') == chain else None
        return js[key]
    def fn(lib):
        if lib == NOP_LIB: return {NOP_ENTRY: ()}
        if lib not in fns:
            try: fns[lib] = constants(lib_dir / f'{lib}.metallib')
            except (OSError, ValueError): fns[lib] = None
        return fns[lib]
    def loc(lib):
        if lib == NOP_LIB: return set()   # the host's empty fragment reads nothing
        if lib not in locs: locs[lib] = user_locations(lib_dir / f'{lib}.metallib')
        return locs[lib]
    def other(cs, plain): return any(plain or c not in KNOWN_CONSTANTS for c in cs)   # as plan_layout
    held = set(pair_bases); out, seen = [], set()
    left: dict[str, int] = dict.fromkeys(('key', 'merged', 'specialized', 'side library', 'reflection', 'mesh', 'no pulling library', 'layer', 'primitive ID', 'library', 'entry',
                                          'constants', 'pair base', 'interface'), 0)
    for text in rows:
        k = parse_render_key(text)
        if not k or not k['vs'] or k['vs_stage'] != 0 or (k['fs'] and k['fs_stage'] != 1): left['key'] += 1; continue
        if k['fz']: left['specialized'] += 1; continue
        if k['merged']: left['merged'] += 1; continue   # hybrid_get is not for merged passes
        if k['atest'] or k['logic']: left['side library'] += 1; continue
        vj = refl(k['vs']); fj: dict | None = refl(k['fs']) if k['fs'] else {'entry': NOP_ENTRY}
        if not vj or not fj: left['reflection'] += 1; continue
        if vj.get('mesh_stage'): left['mesh'] += 1; continue
        if not isinstance(vj.get('pull'), dict): left['no pulling library'] += 1; continue   # NvShader.has_pull: pull_fn gives no function
        if vj.get('layer_out'): left['layer'] += 1; continue   # nor to a vertex shader that writes the layer
        if (fj.get('raster') or {}).get('primitive_id'): left['primitive ID'] += 1; continue
        ventry = vj['entry_z'] if zero and vj.get('entry_z') else vj.get('entry')   # pull_load: the vertex shader's entry for the depth mode, from <key>_bp
        vlib = k['vs'][:-2] + '_bp'
        vf = fn(vlib)
        if vf is None: left['library'] += 1; continue
        if ventry not in vf: left['entry'] += 1; continue
        plain = bool(k['border'])
        if other(vf[ventry], plain): left['constants'] += 1; continue
        if k['fs']:
            ff = fn(k['fs'])
            if ff is None: left['library'] += 1; continue
            if fj.get('entry') in ff and other(ff[fj['entry']], plain): left['constants'] += 1; continue
            chosen = fragment_entry(k, fj, {e: other(cs, plain) for e, cs in ff.items()})
            if isinstance(chosen, str): left[chosen] += 1; continue
            frag = (k['fs'], chosen[0])
        else: frag = (NOP_LIB, NOP_ENTRY)
        b = StandIn((vlib, ventry), frag, (), (), k['samples'] or 1, bool(k['a2c']))
        if b in seen: continue
        seen.add(b)
        if b.samples == 1 and not b.a2c and (vlib, ventry, *frag) in held: left['pair base'] += 1; continue   # plan's base of a listed pair is this pipeline
        vo, fi = loc(vlib), loc(frag[0])
        if vo is not None and fi is not None and fi - vo: left['interface'] += 1; continue
        out.append(b)
    return out, left


def group_items(groups, name):
    """The pipelines of a group compile_batches compiled or left out, by its name: a group of groups_of, or a half of a refused one (<group>/a, <group>/b/a, ...)"""
    head, *halves = name.split('/')
    items = next((list(b or c) for n, b, c in groups if n == head), [])
    for h in halves:
        half = (len(items) + 1) // 2
        items = items[:half] if h == 'a' else items[half:]
    return items


def standin_rows(standins):
    """standins.tsv beside the archive, read by the host's probe (pso_bundle_covers): a stand-in per line, <vertex key> <pixel key, empty for depth only> <pixel entry> <samples>
    <alpha to coverage 0 / 1>"""
    return ''.join(f'{s.vert[0][:-3]}\t{"" if s.frag[0] == NOP_LIB else s.frag[0][:-2]}\t{s.frag[1]}\t{s.samples}\t{int(s.a2c)}\n' for s in standins)


def pipe_libs(p):
    """The libraries a compute pipeline (library, entry), a task / mesh pipeline (MeshPipe) or a layout base (LayoutBase) is made of"""
    return (p.obj[0], p.mesh[0], p.frag[0]) if isinstance(p, MeshPipe) else (p.vert[0], p.frag[0]) if isinstance(p, LayoutBase) else (p[0],)


def pipe_functions(p):
    """The functions, (library, entry) each, a compute pipeline, a task / mesh pipeline (MeshPipe) or a layout base (LayoutBase) names"""
    return (p.obj, p.mesh, p.frag) if isinstance(p, MeshPipe) else (p.vert, p.frag) if isinstance(p, LayoutBase) else (tuple(p),)


# metal-tt specializes only a library's first function: a later one's fails in applegpu-nt with "cannot find private metadata at offset '8'" (the second function's entry), while the
# first function of the same library specialized compiles; with the two functions swapped the other one fails, so it is the position (metal-tt 32023.922 and 32023.925, macOS 27.2
# and 27.3, applegpu_g16s and applegpu_g19p). A near = 0 game names main0_z, the second function of each pulling library <key>_bp, of a vertex library <key>_b or <key>_bv in a
# layout base, and of a mesh library <key>_b in a task / mesh pipeline (entry_z), and a pixel library's entry_u / entry_d may follow its main0. So such a function is
# specialized from a library of its own, cut from its library (dmsh_side.cut, the bytes metallib --function-name gives): the archive serves the host's lookup through the whole library,
# as the base is found by its function, not by its library file (checked: an archive made from main0_z cut alone gives the host's specialized descriptor of main0_z in the whole
# library, and not main0). A workaround for Apple's compiler; a function that declares no constant is not specialized and compiles in any place
def needs_cut(declared, entry):   # declared: constants() of the function's library, in the library's order
    return bool(declared.get(entry)) and next(iter(declared), entry) != entry


def cut_name(lib, entry): return f'{lib}@{entry}'


def _lib_entry_path(lib_dir, name):
    """Path to <name>.metallib for romfs.open(): prefer a loose file in lib_dir, else a single-file shader_lib image."""
    p = os.path.join(lib_dir, f'{name}.metallib')
    if os.path.isfile(p) or os.path.isfile(lib_dir): return p
    img = shader_lib.image_of(lib_dir)
    if os.path.isfile(img): return os.path.join(img, f'{name}.metallib')
    return p


def cut_entries(lib_dir, bases, computes=()):
    """The functions script specializes from a library of their own (needs_cut): {(library, entry)} among the bases' and the other pipelines' (computes: compute pipelines, MeshPipe,
    LayoutBase). The host's own libraries (HOST_LIBS) declare no constants"""
    want = {f for vl, ve, fl, fe in bases for f in ((vl, ve), (fl, fe))} | {f for p in computes for f in pipe_functions(p)}
    declared, found = {}, set()
    for lib, entry in want:
        if lib in HOST_MSL or lib in HOST_LIBS: continue
        if lib not in declared:
            try: declared[lib] = constants(_lib_entry_path(lib_dir, lib))
            except (OSError, ValueError): declared[lib] = {}
        if needs_cut(declared[lib], entry): found.add((lib, entry))
    return found


def mesh_descriptor(p, fd):
    return {'object_function_descriptor': fd(*p.obj), 'mesh_function_descriptor': fd(*p.mesh), 'fragment_function_descriptor': fd(*p.frag),
            'max_total_threads_per_object_threadgroup': p.obj_threads, 'max_total_threads_per_mesh_threadgroup': p.mesh_threads, 'payload_memory_length': p.payload,
            'raster_sample_count': p.samples, 'alpha_to_coverage_state': 'Enabled' if p.a2c else 'Disabled',
            'color_attachments': [dict(zip(COLOUR, c)) for c in p.colours]}


def layout_descriptor(p, fd):
    """A layout base's render pipeline descriptor as pso_desc4 makes it: its functions, the vertex descriptor (attributes and layouts indexed by attribute and buffer index, the
    entries pso_desc leaves alone at MTLVertexDescriptor's defaults), the sample count and alpha to coverage, every colour attachment unspecialized"""
    d = {'vertex_function_descriptor': fd(*p.vert), 'fragment_function_descriptor': fd(*p.frag)}
    if p.attributes or p.layouts:
        attrs, layouts = [{} for _ in range(max((a[0] for a in p.attributes), default=-1) + 1)], [{} for _ in range(max((l[0] for l in p.layouts), default=-1) + 1)]
        for i, f, off, b in p.attributes: attrs[i] = {'format': f, 'offset': off, 'buffer_index': b}
        for i, stride, step, rate in p.layouts: layouts[i] = {'stride': stride, 'step_function': step, 'step_rate': rate}
        d['vertex_descriptor'] = {'attributes': attrs, 'layouts': layouts}
    if p.samples != 1: d['raster_sample_count'] = p.samples
    if p.a2c: d['alpha_to_coverage_state'] = 'Enabled'
    d['color_attachments'] = [dict.fromkeys(COLOUR, 'Unspecialized') for _ in range(8)]
    return d


def script(lib_dir, bases, computes=(), constants_map=None, sparse_off_false=None):
    """A Metal 4 pipelines script (metal4-pipelines-script(5), the .mtl4-json format metal-tt reads) with one render pipeline descriptor per base, and one compute pipeline descriptor per
    compute pipeline (library, entry) that names the function alone, as the host's lookup does (cps_bundle in nvn_mtl.m: no threadgroup size, no indirect command buffers), and one mesh
    render pipeline descriptor per task / mesh pipeline (MeshPipe among computes) as mtk_desc4 makes it, and one render pipeline descriptor per layout base (LayoutBase among
    computes). A function that declares constants is named through its specialization by constants_map (default HOST_CONSTANTS; a pair or a row with other constants is not among them: plan, plan_mesh),
    from a library of its own when it is not its library's first function (needs_cut). Items in sparse_off_false (('b', base), ('c', compute), ('m', mesh), or ('l', layout)) specialize
    dm_sparse_off = False instead of True (upstream 40b04a9 AGX LLVM RegisterCoalescer crash fallback)."""
    cmap = HOST_CONSTANTS if constants_map is None else constants_map
    cmap_sp = sparse_off_constants(cmap)
    has_sp_toggle = cmap_sp is not cmap
    sp_set = sparse_off_false or ()
    meshes = [p for p in computes if isinstance(p, MeshPipe)]; layouts = [p for p in computes if isinstance(p, LayoutBase)]
    computes = [p for p in computes if not isinstance(p, (MeshPipe, LayoutBase))]
    libs, fns, specs, declared, pipes = {}, {}, {}, {}, []
    def decl(lib, entry):
        if lib not in declared:
            try: declared[lib] = constants(lib_path(lib_dir, lib))
            except (OSError, ValueError): declared[lib] = {}   # plan read every base's libraries; one it could not read is not among them
        return declared[lib].get(entry, ())
    def fd(lib, entry, pm=False, gl=False, border_off=True, use_sparse_false=False):   # pm: without pool read marks (MARK_CONSTANT); gl: without raw-GMEM write log atomics (GMEM_LOG_CONSTANT); border_off: False for dm_pc (off = 0)
        cs = decl(lib, entry)
        source = cut_name(lib, entry) if needs_cut(declared[lib], entry) else lib   # see needs_cut: real_libraries writes it
        if source not in libs: libs[source] = {'label': source, 'path': str(Path(lib_path(lib_dir, source)).resolve())}
        label = f'{lib}.{entry}'
        if label not in fns: fns[label] = {'label': label, 'library': f'lib:{source}', 'name': entry}
        if not cs: return f'fnd:{label}'
        pm = pm and MARK_CONSTANT in cs
        gl = gl and GMEM_LOG_CONSTANT in cs
        sp = use_sparse_false and has_sp_toggle and SPARSE_OFF_CONSTANT in cs
        use_cmap = cmap_sp if sp else cmap
        spec = f'{label}.' + ('host' if border_off else 'off0') + ('_pm' if pm else '') + ('_gl' if gl else '') + ('.sp' if sp else '')
        if spec not in specs:
            values = sorted(([use_cmap[c] for c in cs if c in use_cmap] if border_off else [])
                            + ([MARK_VALUE] if pm else [])
                            + ([GMEM_LOG_VALUE] if gl else []))
            specs[spec] = {'label': spec, 'function_descriptor': f'fnd:{label}',
                           'constant_values': [{'id_type': 'FunctionConstantIndex', 'id': {'data': i}, 'value_type': 'ConstantBool' if isinstance(v, bool) else 'ConstantUInt', 'value': {'data': v}} for i, v in values]}
        return f'fnd:{spec}'
    def marked(*functions): return any(MARK_CONSTANT in decl(*f) for f in functions)
    def glogged(*functions): return any(GMEM_LOG_CONSTANT in decl(*f) for f in functions)
    def variants(allow_pm, allow_gl, use_sp, *functions):
        pms = (False, True) if allow_pm and marked(*functions) else (False,)
        gls = (False, True) if allow_gl and glogged(*functions) else (False,)
        return [lambda lib, entry, _pm=pm, _gl=gl, _sp=use_sp: fd(lib, entry, _pm, _gl, use_sparse_false=_sp) for gl in gls for pm in pms]
    for b in bases:   # a pulling base (<key>_bp) once: only a hybrid stand-in draws with it, and stand-ins keep marks and gmem log; a vertex shader without stage inputs draws with its own
        vl, ve, fl, fe = b
        use_sp = ('b', b) in sp_set
        for f in variants(not vl.endswith('_bp'), not vl.endswith('_bp'), use_sp, (vl, ve), (fl, fe)):
            pipes.append({'vertex_function_descriptor': f(vl, ve), 'fragment_function_descriptor': f(fl, fe),
                          'color_attachments': [dict.fromkeys(COLOUR, 'Unspecialized') for _ in range(8)]})
    for p in layouts:
        use_sp = ('l', p) in sp_set
        for f in variants(not isinstance(p, StandIn), not isinstance(p, StandIn), use_sp, p.vert, p.frag): pipes.append(layout_descriptor(p, f))
    descriptors = {'render_pipeline_descriptors': pipes}
    if computes:
        descriptors['compute_pipeline_descriptors'] = [
            {'compute_function_descriptor': fd(lib, entry, border_off=False)} if entry == 'dm_pc' else {'compute_function_descriptor': (f or fd)(lib, entry)}
            for lib, entry in computes for f in ([None] if entry == 'dm_pc' else variants(False, True, ('c', (lib, entry)) in sp_set, (lib, entry)))
        ]   # none: the script of bases alone, as before
    if meshes: descriptors['mesh_render_pipeline_descriptors'] = [mesh_descriptor(p, f) for p in meshes for f in variants(True, True, ('m', p) in sp_set, p.obj, p.mesh, p.frag)]
    functions_ = {'library_function_descriptors': list(fns.values())}
    if specs: functions_['specialized_function_descriptors'] = list(specs.values())   # none: the script as before, so other games' archive keys hold
    return {'libraries': list(libs.values()), 'function_descriptors': functions_, 'pipeline_descriptors': descriptors}


def _has_spec_suffix(desc, suffix):
    return any(isinstance(v, str) and (v.endswith(suffix) or f'{suffix}_' in v) for k, v in desc.items() if k.endswith('_function_descriptor'))


def mark_twins(configuration, bases, pipes):
    """How many of the pipelines script described with the pool read marks compiled out (MARK_CONSTANT)"""
    d = configuration['pipeline_descriptors']
    return sum(1 for k in ('render_pipeline_descriptors', 'mesh_render_pipeline_descriptors')
               for p in d.get(k, ()) if _has_spec_suffix(p, '.host_pm'))


def gmem_log_twins(configuration):
    """How many of the pipelines script described with raw-GMEM write log atomics compiled out (GMEM_LOG_CONSTANT)"""
    d = configuration['pipeline_descriptors']
    return sum(1 for k in ('render_pipeline_descriptors', 'compute_pipeline_descriptors', 'mesh_render_pipeline_descriptors')
               for p in d.get(k, ()) if any(isinstance(v, str) and v.endswith('_gl') for f, v in p.items() if f.endswith('_function_descriptor')))


def write_script(path, configuration):
    """Write the script atomically beside the previous one (<name>.partial) only when bytes differ: an unchanged file avoids disk writes and keeps its mtime."""
    data = json.dumps(configuration, indent=1).encode('utf-8')
    try:
        if path.is_file() and path.stat().st_size == len(data) and path.read_bytes() == data:
            return
    except OSError:
        pass
    part = path.with_name(path.name + '.partial')
    try:
        part.write_bytes(data)
        os.replace(part, path)
    finally:
        part.unlink(missing_ok=True)


_LIB_DIGESTS = {}   # per run: each library's digest by its path and stat, so groups that share libraries read each once; a rewritten file or library image has another stat

def _one_library_digest(path, host, image):
    """image: the stat of the library image the path is in (shader_lib.py), which stands for every library in it; else the file's own"""
    p_str = _norm_path(path)
    st = image or romfs.stat(p_str); k = (p_str, host, st.st_ino, st.st_size, st.st_mtime_ns)
    with _LIB_DIGESTS_LOCK:
        if (d := _LIB_DIGESTS.get(k)) is not None: return d
    lib = hashlib.sha256()
    if host:   # compiled with this build, each time with another identifier: its functions by their hashes
        lib.update(json.dumps(sorted(functions(path, hashes=True).items())).encode())
    else:
        with romfs.open(path, 'rb') as f:
            while chunk := f.read(1 << 20): lib.update(chunk)
    d = lib.digest()
    with _LIB_DIGESTS_LOCK:
        _LIB_DIGESTS[k] = d
    return d

def library_digest(lib_dir, bases, computes=()):
    """The bytes metal-tt consumes: a profile/chain stamp does not change when the same shaders are rebuilt by another Metal compiler."""
    h = hashlib.sha256()
    lib_str = _norm_path(lib_dir)
    image = os.stat(lib_str) if os.path.isfile(lib_str) else None
    all_names = sorted({lib for vl, _, fl, _ in bases for lib in (vl, fl)} | {lib for p in computes for lib in pipe_libs(p)})
    non_host = [n for n in all_names if n not in HOST_LIBS]
    missing_non_host = []
    for n in non_host:
        p_str = _norm_path(os.path.join(lib_str, f'{n}.metallib'))
        try:
            st = image or romfs.stat(p_str)
            k = (p_str, False, st.st_ino, st.st_size, st.st_mtime_ns)
            with _LIB_DIGESTS_LOCK:
                if k in _LIB_DIGESTS:
                    continue
        except (OSError, ValueError):
            pass
        missing_non_host.append(n)
    fast_digests = {}
    if len(missing_non_host) >= 32:
        try:
            import nx18_fast, tempfile
            if nx18_fast.available():
                with tempfile.TemporaryDirectory(prefix='nx18pso_') as td:
                    lj = os.path.join(td, 'libs.json')
                    oj = os.path.join(td, 'out.json')
                    Path(lj).write_text(json.dumps(missing_non_host))
                    r = nx18_fast.run(['pso-digest', '--msl', lib_str, '--libs-json', lj, '--out', oj], capture=True, check=False)
                    if r is not None and r.returncode == 0 and os.path.isfile(oj):
                        fast_digests = {k: bytes.fromhex(v) for k, v in json.loads(Path(oj).read_text()).items()}
        except Exception:
            fast_digests = {}
    if fast_digests:
        with _LIB_DIGESTS_LOCK:
            for n, digest_bytes in fast_digests.items():
                p_str = _norm_path(os.path.join(lib_str, f'{n}.metallib'))
                try:
                    st = image or romfs.stat(p_str)
                    _LIB_DIGESTS[(p_str, False, st.st_ino, st.st_size, st.st_mtime_ns)] = digest_bytes
                except (OSError, ValueError):
                    pass
    for name in all_names:
        h.update(name.encode() + b'\0')
        if name in HOST_LIBS:
            h.update(_one_library_digest(HOST_LIBS[name], True, None))
        elif name in fast_digests:
            h.update(fast_digests[name])
        else:
            h.update(_one_library_digest(os.path.join(lib_str, f'{name}.metallib'), False, image))
    return h.hexdigest()


def space_needed(bases):   # what metal-tt is let start with, an estimate: its temporary files (TMPDIR, one .airp per base) and the archive (about 41 KB per base at 15,767 bases); Cruis'n Blast's 33,858 bases failed with 366 MB free
    return max(2 << 30, bases * (96 << 10))


def clear_temporaries(work):   # what a failed or killed metal-tt leaves in its TMPDIR (the work folder): translate-*, *.airp, multiple-functions-input-*.metallib
    for f in [*work.glob('translate-*'), *work.glob('*.airp'), *work.glob('multiple-functions-input-*.metallib')]:
        shutil.rmtree(f) if f.is_dir() else f.unlink(missing_ok=True)


def archive_key(configuration, libraries, arch, platform, osmin, toolchain):
    """Identity of metal-tt's inputs, independent of chain labels and library locations.

    The generated configuration includes all entry points and pipeline settings; the
    library digest covers every referenced file's name and bytes. Only absolute
    library paths are replaced: moving identical inputs cannot change the GPU code.
    Version this format if a future input is not represented here. Legacy keys miss
    once; runtime stamps are rewritten even when the compiled archive is reused.
    """
    config = dict(configuration, libraries=[dict(lib, path=lib['label'] + '.metallib') for lib in configuration['libraries']])
    inputs = {'format': 1, 'configuration': config, 'libraries': libraries,
              'arch': arch, 'platform': platform, 'os_min': osmin, 'toolchain': toolchain}
    digest = hashlib.sha256()
    for chunk in json.JSONEncoder(sort_keys=True, separators=(',', ':')).iterencode(inputs):
        digest.update(chunk.encode())
    return digest.hexdigest()


def sdk(platform):
    return 'iphoneos' if platform == 'ios' else 'macosx'


_TOOL_PATHS: dict[tuple[str, str], list[str]] = {}
_TOOL_LOCK = threading.Lock()


def _tool_cmd(platform, tool):
    """Resolve metal-tt / metal-pack once per SDK instead of spawning xcrun per batch."""
    # Preserve mock-compatibility when tests patch subprocess.run
    if getattr(subprocess.run, '__module__', '') != 'subprocess':
        return ['xcrun', '-sdk', sdk(platform), tool]
    k = (platform, tool)
    with _TOOL_LOCK:
        if k not in _TOOL_PATHS:
            cmd = ['xcrun', '-sdk', sdk(platform), tool]
            if sys.platform == 'darwin':
                try:
                    r = subprocess.run(['xcrun', '-sdk', sdk(platform), '-f', tool], capture_output=True, text=True, check=True)
                    p = r.stdout.strip()
                    if p and os.path.isfile(p):
                        cmd = [p]
                except (OSError, subprocess.SubprocessError, ValueError):
                    pass
            _TOOL_PATHS[k] = cmd
        return _TOOL_PATHS[k]


def tool_version(platform):
    r = subprocess.run([*_tool_cmd(platform, 'metal-tt'), '-version'], capture_output=True, text=True)
    if r.returncode: raise SystemExit(f'[RED] pso_offline: metal-tt is not available ({(r.stderr or r.stdout).strip()}); install the Metal toolchain: xcodebuild -downloadComponent MetalToolchain')
    return r.stdout.strip().splitlines()[0]


IOS_PROJECT = Path(__file__).resolve().parents[2] / 'ios' / 'project.yml'


def ios_deployment_target(project=IOS_PROJECT):
    """The app's deployment target, options.deploymentTarget.iOS of dm/ios/project.yml; None when this checkout has none"""
    try: text = project.read_text(encoding='utf-8')
    except OSError: return None
    m = re.search(r'^\s*deploymentTarget:[^\n]*\n\s*iOS:\s*["\']?(\d+(?:\.\d+)*)', text, re.M)
    return m.group(1) if m else None


def os_min_default(platform):
    # iOS: the app's deployment target (27.2), the system every device that runs the app has at least and the one its libraries are built for (ios_metal.py, host_msl.py),
    # so the archives open on all of them; the SDK's major version only without the project. It was the SDK's major version (27.0), which a device on 27.2 or 27.3 opens as well
    # (same major version), but which no longer matched what the app is built for. A changed minimum is in each archive's key: the archives are made again once
    if platform != 'macos' and (v := ios_deployment_target()): return v
    cmd = ['sw_vers', '-productVersion'] if platform == 'macos' else ['xcrun', '-sdk', sdk(platform), '--show-sdk-version']
    v = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()
    return v.split('.')[0] + '.0'


class Refused(SystemExit):
    """metal-tt ran and refused its input (or timed out under DM_PSO_TT_TIMEOUT_S): an exit of its own with room left on the volume, which the same input meets again (not a full volume, nor an external kill)"""
    def __init__(self, msg, *, timeout_s=None):
        super().__init__(msg)
        self.timeout_s = timeout_s


TT_TIMEOUT_DEFAULT_S = 600.0
_ORIG_SUBPROCESS_RUN = subprocess.run
_TT_PEAK = threading.local()


def tt_timeout_s():
    """Per-invocation metal-tt timeout in seconds from DM_PSO_TT_TIMEOUT_S (default 600; <=0 disables)."""
    raw = os.environ.get('DM_PSO_TT_TIMEOUT_S')
    if raw is None or not raw.strip():
        return TT_TIMEOUT_DEFAULT_S
    try:
        v = float(raw.strip())
    except ValueError:
        return TT_TIMEOUT_DEFAULT_S
    return None if v <= 0 else v


def refused_active(rf, timeout_s=None):
    """Whether a refusal file rf still suppresses recompilation under timeout_s (None = timeout disabled).
    Timeout refusals (`<key>\\ttimeout=<sec>`) are retried automatically if DM_PSO_TT_TIMEOUT_S is raised or disabled."""
    if not rf.is_file():
        return False
    line = rf.read_text().strip()
    if not line:
        return False
    if '\ttimeout=' in line:
        try:
            prev_s = float(line.split('\ttimeout=', 1)[1].split('\t', 1)[0])
        except ValueError:
            return False
        return timeout_s is not None and timeout_s <= prev_s
    return True


def refused_matches(rf, key, timeout_s=None):
    """Whether rf holds an active refusal for key under timeout_s."""
    if not rf.is_file():
        return False
    line = rf.read_text().strip()
    if not line or line.split('\t', 1)[0] != key:
        return False
    return refused_active(rf, timeout_s)


def available_ram_mb():
    """Estimate currently available host RAM in MiB without starving the OS; None if unreadable."""
    try:
        r = _ORIG_SUBPROCESS_RUN(['vm_stat'], capture_output=True, text=True, timeout=5)
        if r.returncode == 0 and r.stdout:
            m = re.search(r'page size of (\d+) bytes', r.stdout)
            page = int(m.group(1)) if m else os.sysconf('SC_PAGE_SIZE')
            pages = 0
            for label in ('Pages free', 'Pages inactive', 'Pages speculative', 'Pages purgeable'):
                hit = re.search(rf'^{label}:\s+(\d+)\.', r.stdout, re.M)
                if hit:
                    pages += int(hit.group(1))
            if pages > 0:
                return (pages * page) // 1048576
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    try:
        total = os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES')
        return max(1024, (total // 2) // 1048576) if total > 0 else None
    except (ValueError, OSError, AttributeError):
        return None


def mem_budget_mb():
    """RAM admission budget in MiB for concurrent metal-tt runs (DM_PSO_MEM_MB overrides host probe)."""
    raw = os.environ.get('DM_PSO_MEM_MB')
    if raw and raw.strip():
        try:
            v = int(raw.strip())
            if v > 0:
                return v
        except ValueError:
            pass
    avail = available_ram_mb()
    return 4096 if avail is None else max(1024, avail - 1024)


class MemGate:
    """RAM-budget admission gate for concurrent metal-tt invocations (clean-room adaptation of S2Arm 3365a74b80).
    Estimates each job's peak memory from its input metallib bytes: max(floor_mb, per_mb * input_mb).
    Never deadlocks a single oversized batch (always admits head-of-line when live == 0), reserves budget
    for the head waiter so small batches cannot starve a large batch, and calibrates floor_mb / per_mb upward
    whenever an invocation's observed child-tree peak RSS exceeds its estimate."""

    def __init__(self, budget_mb=None, floor_mb=160.0, per_mb=256.0):
        self.budget = float(budget_mb if budget_mb is not None else mem_budget_mb())
        self.floor_mb = float(floor_mb)
        self.per_mb = float(per_mb)
        self._cv = threading.Condition()
        self._used = 0.0
        self._live = 0
        self._queue = []
        self.peak_used = 0.0
        self.overshoots = []

    def estimate(self, nbytes):
        return max(self.floor_mb, self.per_mb * (max(0, nbytes) / 1048576.0))

    def _can_admit(self, ticket, est):
        if self._live == 0:
            return self._queue[0] is ticket
        if self._queue[0] is ticket:
            return self._used + est <= self.budget
        return self._used + est + min(self._queue[0][0], self.budget) <= self.budget

    def run(self, nbytes, fn):
        est = self.estimate(nbytes)
        ticket = [est]
        with self._cv:
            self._queue.append(ticket)
            while not self._can_admit(ticket, est):
                self._cv.wait()
            idx = next(i for i, item in enumerate(self._queue) if item is ticket)
            del self._queue[idx]
            self._used += est
            self._live += 1
            if self._used > self.peak_used:
                self.peak_used = self._used
            self._cv.notify_all()
        _TT_PEAK.mb = None
        try:
            return fn()
        finally:
            peak = getattr(_TT_PEAK, 'mb', None)
            with self._cv:
                self._used = max(0.0, self._used - est)
                self._live -= 1
                if peak is not None and peak > est:
                    self._calibrate(nbytes, peak, est)
                self._cv.notify_all()

    def _calibrate(self, nbytes, peak, est):
        self.overshoots.append((peak, est, nbytes))
        mb = max(0, nbytes) / 1048576.0
        if mb <= 0.0 or self.per_mb * mb <= self.floor_mb:
            self.floor_mb = max(self.floor_mb, peak)
        else:
            self.per_mb = max(self.per_mb, peak / mb)


def script_input_bytes(js_path):
    """Sum unique .metallib input bytes referenced by a metal4-pipelines-script file."""
    try:
        doc = json.loads(Path(js_path).read_bytes())
        seen = set()
        total = 0
        for lib in doc.get('libraries') or ():
            p = lib.get('path')
            if p and p not in seen:
                seen.add(p)
                try:
                    total += Path(p).stat().st_size
                except OSError:
                    pass
        return total
    except (OSError, ValueError, TypeError):
        return 0


def _run_metal_tt(cmd, log, env, timeout_s):
    """Run metal-tt, capturing subtree peak RSS (via wait4) and killing its whole process group on timeout.
    Falls back to subprocess.run when tests patch subprocess.run."""
    _TT_PEAK.mb = None
    if subprocess.run is not _ORIG_SUBPROCESS_RUN or not hasattr(os, 'wait4'):
        return subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT, env=env, timeout=timeout_s)
    proc = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT, env=env, start_new_session=True)
    timed_out = threading.Event()

    def _kill_group():
        timed_out.set()
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except OSError:
            try:
                proc.kill()
            except OSError:
                pass

    timer = threading.Timer(timeout_s, _kill_group) if timeout_s is not None else None
    if timer is not None:
        timer.daemon = True
        timer.start()
    try:
        _, st, ru = os.wait4(proc.pid, 0)
        rc = os.waitstatus_to_exitcode(st)
        proc.returncode = rc
        if os.WIFEXITED(st):
            _TT_PEAK.mb = ru.ru_maxrss / (1024.0 if sys.platform.startswith('linux') else 1048576.0)
    finally:
        if timer is not None:
            timer.cancel()
    if timed_out.is_set():
        raise subprocess.TimeoutExpired(cmd, timeout_s if timeout_s is not None else 0.0)
    return subprocess.CompletedProcess(cmd, rc)


_SHARED_WRITES = 0
_SHARED_WRITES_LOCK = threading.Lock()


def _shared_cache_allowed():
    """Whether cross-build shared PSO batch caching is active (disabled when DM_SHARED_BUILD_CACHE=0 or when compiler subprocesses are mocked without an explicit DM_SHARED_BUILD_CACHE override)."""
    if not shared_cache.pso_cache_enabled():
        return False
    if 'DM_SHARED_BUILD_CACHE' in os.environ:
        return True
    return subprocess.run is _ORIG_SUBPROCESS_RUN and compile_archive is _ORIG_COMPILE_ARCHIVE


def _pso_scratch_est_bytes(n_libs, max_workers, max_batch_items, total_pipelines, pool_bytes=0):
    """Realistic peak local scratch demand (extracted .metallib pool + concurrent metal-tt temps + staged merged archive)."""
    p_bytes = pool_bytes if pool_bytes > 0 else max(0, n_libs) * (24 << 10)
    per_worker = max(256 << 20, max(1, max_batch_items) * (96 << 10))
    merged = max(0, total_pipelines) * (48 << 10)
    return p_bytes + max(1, max_workers) * per_worker + merged


@contextlib.contextmanager
def _pso_scratch_context(work, est_bytes):
    """Yield a fast run-scoped scratch Path (preferring local APFS /tmp when free space >= max(8 GiB, 2 * est_bytes) and subprocess.run is unmocked), always cleaned up on exit."""
    use_tmp = False
    if subprocess.run is _ORIG_SUBPROCESS_RUN:
        try:
            tmp_root = tempfile.gettempdir()
            if vol_space.free_bytes(tmp_root) >= max(8 << 30, 2 * est_bytes):
                use_tmp = True
        except OSError:
            use_tmp = False
    if use_tmp:
        td = tempfile.TemporaryDirectory(prefix='nx18pso_')
        try:
            yield Path(td.name)
        finally:
            td.cleanup()
    else:
        fallback = Path(work) / '_scratch'
        try:
            fallback.mkdir(parents=True, exist_ok=True)
            yield fallback
        finally:
            shutil.rmtree(fallback, ignore_errors=True)


def _publish_file(src, dst):
    """Atomically publish src to dst across same or different filesystems."""
    src_p, dst_p = Path(src), Path(dst)
    dst_p.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.replace(src_p, dst_p)
        return
    except OSError:
        pass
    part = dst_p.with_name(f'.{dst_p.name}.pub-{os.getpid()}-{threading.get_ident()}')
    try:
        shutil.copyfile(src_p, part)
        os.replace(part, dst_p)
    finally:
        part.unlink(missing_ok=True)
        src_p.unlink(missing_ok=True)


def materialize_library_pool(lib_dir, names, pool_dir):
    """Extract requested non-host <stem>.metallib files once in parallel into pool_dir (via nx18-fast pso-extract with Python fallback)."""
    pool = Path(pool_dir)
    pool.mkdir(parents=True, exist_ok=True)
    missing = sorted({n for n in names if n not in HOST_LIBS and n not in HOST_MSL
                      and not ((pool / f'{n}.metallib').is_file() and (pool / f'{n}.metallib').stat().st_size > 0)})
    if not missing:
        return pool
    lib_str = _norm_path(lib_dir)
    if subprocess.run is _ORIG_SUBPROCESS_RUN:
        try:
            import nx18_fast
            if nx18_fast.available():
                nj = pool / f'.extract-{os.getpid()}-{threading.get_ident()}.json'
                try:
                    nj.write_text(json.dumps(missing))
                    nx18_fast.run(['pso-extract', '--msl', lib_str, '--names-json', str(nj), '--out-dir', str(pool)], capture=True, check=False)
                finally:
                    nj.unlink(missing_ok=True)
        except Exception:
            pass
    for n in missing:
        dst = pool / f'{n}.metallib'
        if dst.is_file() and dst.stat().st_size > 0:
            continue
        src = _lib_entry_path(lib_dir, n)
        tmp = pool / f'.{n}.{os.getpid()}-{threading.get_ident()}.tmp'
        try:
            with romfs.open(src, 'rb') as f, open(tmp, 'wb') as o:
                shutil.copyfileobj(f, o)
            os.replace(tmp, dst)
        except OSError:
            tmp.unlink(missing_ok=True)
    return pool


def compile_archive(js, part, work, arch, platform, osmin, count, gate=None, input_bytes=None, *, tmp_dir=None):
    """One compiler invocation, with its temporaries on tmp_dir (default work). Never publish a failed output."""
    tmp = Path(tmp_dir) if tmp_dir is not None else Path(work)
    tmp.mkdir(parents=True, exist_ok=True)
    part.unlink(missing_ok=True)
    clear_temporaries(tmp)
    need, free = space_needed(count), vol_space.free_bytes(tmp)
    if free < need: sys.exit(f'[RED] pso_offline: {free / 2**30:.1f} GB free on the volume of {tmp}, metal-tt needs about {need / 2**30:.0f} GB for {count} bases: free some space and run again')
    if part.parent != tmp:
        out_need = max(256 << 20, count * (48 << 10))
        out_free = vol_space.free_bytes(part.parent)
        if out_free < out_need:
            sys.exit(f'[RED] pso_offline: {out_free / 2**30:.1f} GB free on the volume of {part.parent}, need about {out_need / 2**30:.1f} GB for {count} bases: free some space and run again')
    cmd = [*_tool_cmd(platform, 'metal-tt'), '-arch', arch, f'-{platform}-version-min', osmin, str(js), '-no-pack-sources', '-no-embed-unused-generated-libraries', '-compress-resources', '-o', str(part)]
    log_path = work / f'metal-tt.{arch}.log'
    timeout_s = tt_timeout_s()
    env = dict(os.environ, TMPDIR=str(tmp))
    nbytes = script_input_bytes(js) if (gate is not None and input_bytes is None) else (input_bytes or 0)
    try:
        with log_path.open('w') as log:
            if gate is not None:
                r = gate.run(nbytes, lambda: _run_metal_tt(cmd, log, env, timeout_s))
            else:
                r = _run_metal_tt(cmd, log, env, timeout_s)
    except subprocess.TimeoutExpired:
        clear_temporaries(tmp); part.unlink(missing_ok=True)
        tail = log_path.read_text()[-2000:] if log_path.is_file() else ''
        raise Refused(f'[RED] pso_offline: metal-tt timed out for {arch} after {timeout_s:g}s: {tail}', timeout_s=timeout_s) from None
    if r.returncode or not part.is_file() or not part.stat().st_size:
        free = shutil.disk_usage(tmp).free   # what was really left as it failed, not what APFS could still free
        clear_temporaries(tmp); part.unlink(missing_ok=True)
        full = f' ({free / 2**30:.1f} GB free on the volume of {tmp} when it failed: likely out of disk space)' if free < 1 << 30 else ''
        text = f'[RED] pso_offline: metal-tt failed for {arch} (exit {r.returncode}){full}: {log_path.read_text()[-2000:]}'
        raise Refused(text) if r.returncode > 0 and not full else SystemExit(text)


_ORIG_COMPILE_ARCHIVE = compile_archive


_cut_cache: dict[tuple[Path, tuple[str, ...]], bytes] = {}
_cut_cache_stat: dict[tuple[Path, tuple[str, ...]], tuple[int, int, int]] = {}
_cut_cache_lock = threading.Lock()


def _cut_cached(src, keep_set):
    """Run-scoped cache of pruned/cut .metallib slices keyed by (Path(src), tuple(sorted(keep_set)))."""
    src_path = Path(src)
    key = (src_path, tuple(sorted(keep_set)))
    try:
        st = romfs.stat(src)
        sig = (st.st_ino, st.st_size, st.st_mtime_ns)
    except OSError:
        sig = None
    with _cut_cache_lock:
        if key in _cut_cache and (sig is None or _cut_cache_stat.get(key) == sig):
            return _cut_cache[key]
    with romfs.open(src, 'rb') as f:
        raw = f.read()
    sliced = dmsh_side.cut(raw, keep_set)[1]
    with _cut_cache_lock:
        _cut_cache[key] = sliced
        if sig is not None:
            _cut_cache_stat[key] = sig
        else:
            _cut_cache_stat.pop(key, None)
    return sliced


def real_libraries(lib_dir, bases, work, computes=(), *, pool_dir=None):
    """Where metal-tt finds the bases' libraries: it takes file paths, so the libraries of one file, multi-entry libraries pruned to the functions this batch uses, and the functions
    specialized from a library of their own (needs_cut), get a temporary folder of what this compile reads, which clear_real_libraries removes after it: an unpruned library of a
    folder or pre-materialized pool_dir is linked/used directly, one of a single file copied. An archive whose key still holds compiles nothing and gets none"""
    cuts = cut_entries(lib_dir, bases, computes)
    direct_used: dict[str, set[str]] = {}
    for lib, entry in (*(f for vl, ve, fl, fe in bases for f in ((vl, ve), (fl, fe))), *(f for p in computes for f in pipe_functions(p))):
        if lib in HOST_LIBS or lib in HOST_MSL or (lib, entry) in cuts: continue
        direct_used.setdefault(lib, set()).add(entry)
    pruned: dict[str, set[str]] = {}
    for name, used_set in direct_used.items():
        try: all_fns = set(functions(_lib_entry_path(lib_dir, name)))
        except (OSError, ValueError): all_fns = set()
        if all_fns and 0 < len(used_set) < len(all_fns) and used_set <= all_fns:
            pruned[name] = used_set
    pool_p = Path(pool_dir) if pool_dir is not None else None
    if pool_p is not None and not cuts and not pruned and all((pool_p / f'{name}.metallib').is_file() for name in direct_used):
        return pool_p
    folder = os.path.isdir(lib_dir)
    img_backed = not folder or os.path.isfile(shader_lib.image_of(lib_dir))
    if pool_p is None and folder and not cuts and not pruned and (not img_backed or all(os.path.isfile(os.path.join(lib_dir, f'{name}.metallib')) for name in direct_used)):
        return lib_dir
    real = Path(work) / 'libraries'; shutil.rmtree(real, ignore_errors=True); real.mkdir(parents=True)
    for name in sorted(direct_used):
        pool_file = (pool_p / f'{name}.metallib') if pool_p is not None else None
        src = str(pool_file) if (pool_file is not None and pool_file.is_file()) else _lib_entry_path(lib_dir, name)
        if name in pruned:
            try: (real / f'{name}.metallib').write_bytes(_cut_cached(src, pruned[name])); continue
            except ValueError: pass
        if pool_file is not None and pool_file.is_file():
            try: (real / f'{name}.metallib').symlink_to(pool_file.resolve()); continue
            except OSError: pass
        if folder and os.path.isfile(os.path.join(lib_dir, f'{name}.metallib')):
            try: (real / f'{name}.metallib').symlink_to(Path(lib_dir).resolve() / f'{name}.metallib'); continue
            except OSError: pass
        with romfs.open(src, 'rb') as f, open(real / f'{name}.metallib', 'wb') as o: shutil.copyfileobj(f, o)
    for lib, entry in sorted(cuts):   # a function specialized from a library of its own (needs_cut)
        pool_file = (pool_p / f'{lib}.metallib') if pool_p is not None else None
        src = str(pool_file) if (pool_file is not None and pool_file.is_file()) else _lib_entry_path(lib_dir, lib)
        (real / f'{cut_name(lib, entry)}.metallib').write_bytes(_cut_cached(src, {entry}))
    return real


def rebind_libraries(configuration, lib_dir):
    """Point a script's library entries at lib_dir (real_libraries) without re-reading pruned or cut libraries."""
    return dict(configuration, libraries=[dict(lib, path=str(Path(lib_path(lib_dir, lib['label'])).resolve())) for lib in configuration['libraries']])


def clear_real_libraries(work): shutil.rmtree(Path(work) / 'libraries', ignore_errors=True)


def _item_declares_sparse_off(lib_dir, bases, computes):
    """Return sparse_off_false tags for items whose functions declare dm_sparse_off."""
    declared = {}
    def has_sp(lib, entry):
        if lib not in declared:
            try: declared[lib] = constants(lib_path(lib_dir, lib))
            except (OSError, ValueError): declared[lib] = {}
        return SPARSE_OFF_CONSTANT in declared[lib].get(entry, ())
    tags = set()
    for b in bases:
        if has_sp(b[0], b[1]) or has_sp(b[2], b[3]): tags.add(('b', b))
    for p in computes:
        if isinstance(p, MeshPipe):
            if any(has_sp(*f) for f in (p.obj, p.mesh, p.frag)): tags.add(('m', p))
        elif isinstance(p, LayoutBase):
            if has_sp(*p.vert) or has_sp(*p.frag): tags.add(('l', p))
        else:
            if has_sp(*p): tags.add(('c', p))
    return tags


def compile_batch(lib_dir, bases, work, arch, platform, osmin, toolchain, computes=(), keep_refusal=False, constants_map=None, sparse_fallbacks=None, gate=None, *, configuration=None, key=None, pool_dir=None, scratch_dir=None, use_shared_cache=None):
    """Cache one bounded group by its actual libraries and descriptors; also used for an isolated pilot. keep_refusal (a task / mesh group): a refusal is kept by the group's key
    (refused.<arch>), and a group refused with the same key raises Refused again without running metal-tt. When a single-pipeline batch is refused and declares dm_sparse_off
    under a constants_map specializing dm_sparse_off=True, retries once with dm_sparse_off=False (upstream 40b04a9 AGX LLVM RegisterCoalescer crash fallback)."""
    global _SHARED_WRITES
    work.mkdir(parents=True, exist_ok=True)
    cmap = HOST_CONSTANTS if constants_map is None else constants_map
    if configuration is None:
        configuration = script(lib_dir, bases, computes, constants_map=constants_map)
    if key is None:
        key = archive_key(configuration, library_digest(lib_dir, bases, computes), arch, platform, osmin, toolchain)
    use_sc = _shared_cache_allowed() if use_shared_cache is None else bool(use_shared_cache)
    dst, kf = work / f'{arch}.mtl4a', work / f'key.{arch}'
    js = work / 'bases.mtl4-json'
    if dst.is_file() and dst.stat().st_size and kf.is_file() and kf.read_text().strip() == key:
        if not js.is_file():
            write_script(js, configuration)
        return dst, True
    if use_sc and shared_cache.get_pso_batch(arch, key, dst):
        kf.write_text(key + '\n')
        (work / f'refused.{arch}').unlink(missing_ok=True)
        if not js.is_file():
            write_script(js, configuration)
        return dst, True
    kf.unlink(missing_ok=True)
    rf = work / f'refused.{arch}'
    timeout_s = tt_timeout_s()
    if keep_refusal and refused_matches(rf, key, timeout_s):
        if not js.is_file():
            write_script(js, configuration)
        raise Refused(f'metal-tt refused it before with the same inputs (remove {rf} to try again)')
    rf.unlink(missing_ok=True)
    stage_root = Path(scratch_dir) if scratch_dir is not None else work
    if scratch_dir is not None:
        out_need = max(256 << 20, (len(bases) + len(computes)) * (48 << 10))
        out_free = vol_space.free_bytes(dst.parent)
        if out_free < out_need:
            sys.exit(f'[RED] pso_offline: {out_free / 2**30:.1f} GB free on the volume of {dst.parent}, need about {out_need / 2**30:.1f} GB for {len(bases) + len(computes)} pipelines: free some space and run again')
        stage_root.mkdir(parents=True, exist_ok=True)
    part = stage_root / f'{arch}.mtl4a.partial'
    tmp_dir = (stage_root / 'tmp') if scratch_dir is not None else None
    real = real_libraries(lib_dir, bases, stage_root, computes, pool_dir=pool_dir) if pool_dir is not None else real_libraries(lib_dir, bases, stage_root, computes)
    write_script(js, rebind_libraries(configuration, real) if str(real) != str(lib_dir) else configuration)
    del configuration
    def _record_refusal(exc):
        if not keep_refusal:
            return
        if getattr(exc, 'timeout_s', None) is not None:
            rf.write_text(f'{key}\ttimeout={exc.timeout_s:g}\n')
        else:
            rf.write_text(key + '\n')
    ca_kw = {'gate': gate}
    if tmp_dir is not None:
        ca_kw['tmp_dir'] = tmp_dir
    used_sparse_fb = False
    try:
        try: compile_archive(js, part, work, arch, platform, osmin, len(bases) + len(computes), **ca_kw)
        except Refused as exc:
            sp_tags = _item_declares_sparse_off(lib_dir, bases, computes) if (exc.timeout_s is None and len(bases) + len(computes) == 1 and sparse_off_constants(cmap) is not cmap) else set()
            if sp_tags:
                fb_cfg = script(lib_dir, bases, computes, constants_map=constants_map, sparse_off_false=sp_tags)
                write_script(js, rebind_libraries(fb_cfg, real) if str(real) != str(lib_dir) else fb_cfg)
                try:
                    compile_archive(js, part, work, arch, platform, osmin, 1, **ca_kw)
                except Refused as exc2:
                    _record_refusal(exc2)
                    raise
                used_sparse_fb = True
                if sparse_fallbacks is not None: sparse_fallbacks.update(sp_tags)
            else:
                _record_refusal(exc)
                raise
    finally:
        clear_real_libraries(stage_root)
        if tmp_dir is not None:
            shutil.rmtree(tmp_dir, ignore_errors=True)
    _publish_file(part, dst); kf.write_text(key + '\n')
    if use_sc and not used_sparse_fb and shared_cache.put_pso_batch(arch, key, dst):
        with _SHARED_WRITES_LOCK:
            _SHARED_WRITES += 1
    return dst, False


_ORIG_COMPILE_BATCH = compile_batch


def cluster_by_vlib(items, key_fn):
    """Group items by key_fn(item) in first-seen key order while preserving relative order within each bucket."""
    buckets = {}
    for item in items:
        buckets.setdefault(key_fn(item), []).append(item)
    return [item for bucket in buckets.values() for item in bucket]


def groups_of(bases, computes, batch_size, compute_size=COMPUTE_BATCH, mesh_size=MESH_BATCH, layout_size=LAYOUT_BATCH, standin_size=STANDIN_BATCH):
    """The groups compile_batches compiles, [(folder name, bases, other pipelines)]: the bases in groups of batch_size (00001, ...), then the compute pipelines in groups of compute_size
    of their own (c00001, ...), then the task / mesh pipelines (the MeshPipe among computes) in groups of mesh_size (m00001, ...), then the layout bases (the LayoutBase among
    computes) in groups of layout_size (l00001, ...), then the stand-ins (the StandIn among computes) in groups of standin_size (s00001, ...), so that a change to one kind leaves
    the others' groups as they are. 0: one group of each"""
    groups, meshes = [], [p for p in computes if isinstance(p, MeshPipe)]
    layouts, standins = [p for p in computes if isinstance(p, LayoutBase) and not isinstance(p, StandIn)], [p for p in computes if isinstance(p, StandIn)]
    for prefix, items, size, key_fn in (
        ('', bases, batch_size, lambda b: b[0]),
        ('c', [p for p in computes if not isinstance(p, (MeshPipe, LayoutBase))], compute_size, None),
        ('m', meshes, mesh_size, lambda m: m.mesh[0]),
        ('l', layouts, layout_size, lambda p: p.vert[0]),
        ('s', standins, standin_size, lambda p: p.vert[0]),
    ):
        if key_fn and size and len(items) > size:
            items = cluster_by_vlib(items, key_fn)
        size = size or len(items) or 1
        for index, start in enumerate(range(0, len(items), size), 1):
            group = items[start:start + size]
            groups.append((f'{prefix}{index:05d}', group if not prefix else [], group if prefix else []))
    return groups


def compile_batches(lib_dir, bases, work, part, arch, platform, osmin, toolchain, batch_size, computes=(), jobs=1, compute_size=None, bjobs=1, *, scratch_root=None, pool_dir=None):
    """Limit compiler input size, then combine every completed group into the usual single archive.

    This bounds input count, not memory: a single pipeline can still exceed Apple's compiler resources.
    On M2, merged archives passed archive-only lookups of two synthetic pipelines and all 32,864 Odyssey bases.
    Other workloads and compiler versions can have different resource use.
    The groups of bases run bjobs at a time (base_jobs: one after the other on a Mac with little memory, as before), then the compute, task / mesh, layout and stand-in groups,
    small, jobs at a time; each group is in its own folder (its TMPDIR), and the pieces are merged in the groups' order whatever order they finished in.
    A task / mesh, layout or stand-in group metal-tt refuses is left out with a red line and the others are merged: its pipelines are built on the device at their first draw, as
    without the archive, where a refused base or compute group still stops the build. A refused layout or stand-in group of more than one base is compiled again in halves
    (<group>/a and <group>/b, each cached and refused by its own inputs, and so on down to one base), so a row metal-tt refuses where the device's compiler takes it costs only itself:
    its own validation of the vertex descriptor is stricter (an attribute beyond its buffer's stride cost a whole group of 64 before plan_layout left such rows out), and a stand-in's
    pair was never checked by the shader build's padding (vs_pad), only by user_locations (GitHub issue #283). Returns the names of the groups left out
    (a half by its path, l00001/b/a): one metal-tt refused has refused.<arch> in its folder, kept by its own inputs (the caller then writes the archive's key); for any other the
    caller keeps no key, so the next build tries it again
    """
    if compute_size is None:
        n_comp_only = sum(1 for p in computes if not isinstance(p, (MeshPipe, LayoutBase)))
        compute_size = effective_compute_batch(n_comp_only, jobs)
    groups = groups_of(bases, computes, batch_size, compute_size); total = len(groups); names = {name for name, _, _ in groups}
    for old in [*(work / f'batches.{arch}').glob('[0-9]*'), *(work / f'batches.{arch}').glob('[cmls][0-9]*')]:   # the groups of a longer list than this one
        if old.name not in names: shutil.rmtree(old)
    gate = MemGate() if (bjobs > 1 or jobs > 1) else None
    direct_mode = compile_batch is not _ORIG_COMPILE_BATCH or lib_dir is None
    use_sc = False if direct_mode else _shared_cache_allowed()
    precomputed: dict[int, tuple] = {}
    resolved: dict[int, tuple[list[Path], list[str]]] = {}
    uncached_stems: set[str] = set()
    if not direct_mode:
        timeout_s = tt_timeout_s()
        for index, (name, group, cgroup) in enumerate(groups, 1):
            what = (f'{len(group)} bases' if group else f'{len(cgroup)} task / mesh pipelines' if name.startswith('m') else f'{len(cgroup)} layout bases' if name.startswith('l')
                    else f'{len(cgroup)} stand-ins' if name.startswith('s') else f'{len(cgroup)} compute pipelines')
            folder = work / f'batches.{arch}' / name
            dst, kf, js, rf = folder / f'{arch}.mtl4a', folder / f'key.{arch}', folder / 'bases.mtl4-json', folder / f'refused.{arch}'
            cfg = script(lib_dir, group, cgroup)
            key = archive_key(cfg, library_digest(lib_dir, group, cgroup), arch, platform, osmin, toolchain)
            if dst.is_file() and dst.stat().st_size and kf.is_file() and kf.read_text().strip() == key:
                _say(f'pso_offline: {arch}: batch {index}/{total}: {what}, compiling or checking cache')
                if not js.is_file():
                    write_script(js, cfg)
                if name[0] in 'ls':
                    for h in ('a', 'b'): shutil.rmtree(folder / h, ignore_errors=True)
                _say(f'pso_offline: {arch}: batch {index}/{total}: ready (reused)')
                resolved[index] = ([dst], [])
                continue
            if use_sc and shared_cache.get_pso_batch(arch, key, dst):
                _say(f'pso_offline: {arch}: batch {index}/{total}: {what}, compiling or checking cache')
                kf.write_text(key + '\n')
                rf.unlink(missing_ok=True)
                if not js.is_file():
                    write_script(js, cfg)
                if name[0] in 'ls':
                    for h in ('a', 'b'): shutil.rmtree(folder / h, ignore_errors=True)
                _say(f'pso_offline: {arch}: batch {index}/{total}: ready (reused)')
                resolved[index] = ([dst], [])
                continue
            if name[0] in 'mls' and refused_matches(rf, key, timeout_s):
                precomputed[index] = (cfg, key)
                continue
            precomputed[index] = (cfg, key)
            for vl, _, fl, _ in group:
                if vl not in HOST_LIBS and vl not in HOST_MSL: uncached_stems.add(vl)
                if fl not in HOST_LIBS and fl not in HOST_MSL: uncached_stems.add(fl)
            for p in cgroup:
                for lib in pipe_libs(p):
                    if lib not in HOST_LIBS and lib not in HOST_MSL: uncached_stems.add(lib)

    max_workers = max(bjobs, jobs, 1)
    max_items = max((len(g) + len(cg) for _, g, cg in groups), default=1)
    est_bytes = _pso_scratch_est_bytes(len(uncached_stems), max_workers, max_items, len(bases) + len(computes))
    own_scratch = (scratch_root is None) and (not direct_mode)
    with (_pso_scratch_context(work, est_bytes) if own_scratch else contextlib.nullcontext(scratch_root)) as active_scratch:
        active_pool = None
        if not direct_mode and uncached_stems and active_scratch is not None:
            active_pool = materialize_library_pool(lib_dir, uncached_stems, pool_dir or (active_scratch / 'pool'))

        def one(index, name, group, cgroup, cfg=None, key=None):
            """(the pieces, the names left out) of one group, or of a half of a refused layout group (name <group>/a ...)"""
            what = (f'{len(group)} bases' if group else f'{len(cgroup)} task / mesh pipelines' if name.startswith('m') else f'{len(cgroup)} layout bases' if name.startswith('l')
                    else f'{len(cgroup)} stand-ins' if name.startswith('s') else f'{len(cgroup)} compute pipelines') + (f', {name}' if '/' in name else '')
            _say(f'pso_offline: {arch}: batch {index}/{total}: {what}, compiling or checking cache')
            folder = work / f'batches.{arch}' / name
            b_scratch = (active_scratch / 'batches' / name.replace('/', '_')) if (active_scratch is not None and not direct_mode) else None
            try:
                if direct_mode:
                    piece, reused = compile_batch(lib_dir, group, folder, arch, platform, osmin, toolchain, cgroup, keep_refusal=name[0] in 'mls', gate=gate)
                else:
                    piece, reused = compile_batch(lib_dir, group, folder, arch, platform, osmin, toolchain, cgroup, keep_refusal=name[0] in 'mls', gate=gate,
                                                  configuration=cfg, key=key, pool_dir=active_pool, scratch_dir=b_scratch, use_shared_cache=use_sc)
            except SystemExit as e:
                if name[0] not in 'mls': raise
                if name[0] in 'ls' and isinstance(e, Refused) and len(cgroup) > 1:
                    _say(f'[RED] pso_offline: {arch}: batch {index}/{total} ({what}) refused by metal-tt: compiling it in halves, to leave out only the '
                         f'{"layout bases" if name[0] == "l" else "stand-ins"} it refuses')
                    half = (len(cgroup) + 1) // 2
                    parts = [one(index, f'{name}/{h}', [], c) for h, c in (('a', cgroup[:half]), ('b', cgroup[half:]))]
                    return [p for ps, _ in parts for p in ps], [n for _, ns in parts for n in ns]
                _say(f'[RED] pso_offline: {arch}: batch {index}/{total} ({what}) left out of the archive, the device builds them at their first draw: {e}')
                return [], [name]
            finally:
                if b_scratch is not None:
                    shutil.rmtree(b_scratch, ignore_errors=True)
            if name[0] in 'ls':
                for h in ('a', 'b'): shutil.rmtree(folder / h, ignore_errors=True)   # the halves of an earlier refusal of this group's former inputs
            _say(f'pso_offline: {arch}: batch {index}/{total}: ready ({"reused" if reused else "compiled"})')
            return [piece], []

        def run_all(todo, n):   # the groups' results in their order, n at a time; a failure stops the build once the groups under way have finished (their pieces stay cached),
            stop = threading.Event()   # and the groups not started yet are dropped (with n = 1, the groups after the failed one, as before)
            def guarded(i, g):
                if i in resolved:
                    return resolved[i]
                if stop.is_set(): return [], []
                cfg_k = precomputed.get(i)
                try:
                    return one(i, *g, *(cfg_k if cfg_k is not None else (None, None)))
                except BaseException: stop.set(); raise
            with concurrent.futures.ThreadPoolExecutor(max(1, n)) as pool:
                futures = [pool.submit(guarded, i, g) for i, g in todo]
                try: return [f.result() for f in futures]
                except BaseException:
                    stop.set(); pool.shutdown(wait=True, cancel_futures=True); raise

        pieces = [p for ps, _ in run_all([(i, g) for i, g in enumerate(groups, 1) if g[1]], bjobs) for p in ps]   # a group of bases that fails stops the build: never left out
        done = run_all([(i, g) for i, g in enumerate(groups, 1) if not g[1]], jobs)
        skipped = [n for _, names in done for n in names]
        pieces += [p for ps, _ in done for p in ps]
        if not pieces: sys.exit(f'[RED] pso_offline: no group of {arch} compiled')
        part.unlink(missing_ok=True)
        need, free = max(2 << 30, sum(p.stat().st_size for p in pieces)), vol_space.free_bytes(work)
        if free < need: sys.exit(f'[RED] pso_offline: {free / 2**30:.1f} GB free before merging; need at least {need / 2**30:.1f} GB')
        print(f'pso_offline: {arch}: merging {len(pieces)} batches', flush=True)
        pack_tmp = (active_scratch / 'pack') if (active_scratch is not None and subprocess.run is _ORIG_SUBPROCESS_RUN) else None
        if pack_tmp is not None:
            pack_tmp.mkdir(parents=True, exist_ok=True)
            pack_free = vol_space.free_bytes(pack_tmp)
            if pack_free < need:
                sys.exit(f'[RED] pso_offline: {pack_free / 2**30:.1f} GB free on scratch {pack_tmp} before merging; need at least {need / 2**30:.1f} GB')
            pack_out = pack_tmp / part.name
        else:
            pack_out = part
        cmd = [*_tool_cmd(platform, 'metal-pack'), '-nthreads', '1', '-compress-resources', *map(str, pieces), '-o', str(pack_out)]
        log_path = work / f'metal-pack.{arch}.log'
        with log_path.open('w') as log:
            r = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT, env=dict(os.environ, TMPDIR=str(pack_tmp or work)))
        if r.returncode or not pack_out.is_file() or not pack_out.stat().st_size:
            pack_out.unlink(missing_ok=True)
            sys.exit(f'[RED] pso_offline: metal-pack failed for {arch} (exit {r.returncode}): {log_path.read_text()[-2000:]}')
        if not macho_offsets_ok(pack_out):
            sz = pack_out.stat().st_size
            pack_out.unlink(missing_ok=True)
            sys.exit(f'[RED] pso_offline: metal-pack output for {arch} exceeded 32-bit archive offset limits ({sz / 2**30:.2f} GiB)')
        if pack_out != part:
            _publish_file(pack_out, part)
    return skipped


ARCHIVE_MAX_BYTES = 1 << 32   # 32-bit Mach-O section_64.offset / AIR_OBJECT / fat_arch ceiling (4 GiB)


def _macho_slice_offsets_ok(f, slice_off, slice_size):
    """Validate 32-bit __TEXT section_64.offset monotonicity and AIR_OBJECT (< 4 GiB) bounds inside one 64-bit Mach-O GPU image.
    NX 18 queries MTL4Archive directly (never MTL4CompilerTaskOptions.lookupArchives), so a trailing __metallib section whose
    32-bit start offset is < 4 GiB may legitimately extend past 4 GiB via its 64-bit section_64.size and 64-bit AIR_METALLIB records."""
    if slice_size < 32:
        return False
    f.seek(slice_off)
    hdr = f.read(32)
    if len(hdr) < 32:
        return False
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack('<IIIIIIII', hdr)
    if magic != 0xFEEDFACF:
        return False
    if sizeofcmds > slice_size - 32:
        return False
    cmds = f.read(sizeofcmds)
    if len(cmds) < sizeofcmds:
        return False
    pos = 0
    for _ in range(ncmds):
        if pos + 8 > len(cmds):
            return False
        cmd, cmdsize = struct.unpack_from('<II', cmds, pos)
        if cmdsize < 8 or pos + cmdsize > len(cmds):
            return False
        if cmd == 0x19:   # LC_SEGMENT_64
            if cmdsize < 72:
                return False
            segname = cmds[pos + 8:pos + 24].split(b'\0', 1)[0]
            _, _, fileoff, filesize, _, _, nsects, _ = struct.unpack_from('<QQQQIIII', cmds, pos + 24)
            if fileoff > slice_size or filesize > slice_size - fileoff:
                return False
            if segname == b'__TEXT':
                if nsects > 0 and fileoff >= ARCHIVE_MAX_BYTES:
                    return False
                prev_off = fileoff
                prev_end = fileoff
                sec_pos = pos + 72
                for _ in range(nsects):
                    if sec_pos + 80 > pos + cmdsize:
                        return False
                    sectname = cmds[sec_pos:sec_pos + 16].split(b'\0', 1)[0]
                    sec_size, sec_off = struct.unpack_from('<QI', cmds, sec_pos + 40)
                    if sec_off:
                        if prev_end >= ARCHIVE_MAX_BYTES or sec_off < prev_off or sec_off < prev_end:
                            return False
                    if sec_off + sec_size > slice_size:
                        return False
                    if sectname != b'__metallib' and sec_off + sec_size > ARCHIVE_MAX_BYTES:
                        return False
                    if sec_off:
                        prev_off = sec_off
                        prev_end = sec_off + sec_size
                    sec_pos += 80
        pos += cmdsize
    return True


def macho_offsets_ok(path):
    """Whether an offline pipeline archive stays within its container's 32-bit offset limits.
    - 64-bit Mach-O GPU images (MH_MAGIC_64, emitted by metal-tt / metal-pack): every __TEXT section_64.offset must be
      monotonic without 32-bit wrap and every non-__metallib section (indexed by 32-bit AIR_OBJECT offsets) must end within
      4 GiB; the trailing __metallib section may extend past 4 GiB via its 64-bit section_64.size and 64-bit AIR_METALLIB table.
    - 32-bit universal / Metal fat containers (0xCAFEBABE, 0xCBFEBABE): total size and fat_arch slices must stay under 4 GiB.
    - 64-bit universal containers (0xCAFEBABF): each GPU Mach-O slice is validated independently.
    - Non-Mach-O files (e.g. unit-test stubs): pass if non-empty and under 4 GiB."""
    try:
        size = Path(path).stat().st_size
        if size <= 0:
            return False
        with Path(path).open('rb') as f:
            hdr = f.read(32)
            if len(hdr) < 4:
                return size < ARCHIVE_MAX_BYTES
            magic_le, = struct.unpack_from('<I', hdr, 0)
            magic_be, = struct.unpack_from('>I', hdr, 0)
            if magic_le == 0xFEEDFACF:
                return _macho_slice_offsets_ok(f, 0, size)
            if magic_be in (0xCAFEBABE, 0xCBFEBABE, 0xCAFEBABF):
                if len(hdr) < 8:
                    return False
                wide = magic_be == 0xCAFEBABF
                if not wide and size >= ARCHIVE_MAX_BYTES:
                    return False
                nfat, = struct.unpack_from('>I', hdr, 4)
                ent = 32 if wide else 20
                if nfat == 0 or 8 + nfat * ent > size:
                    return False
                f.seek(8)
                table = f.read(nfat * ent)
                if len(table) < nfat * ent:
                    return False
                for i in range(nfat):
                    if wide:
                        _, _, off, slen, _, _ = struct.unpack_from('>IIQQII', table, i * ent)
                    else:
                        _, _, off, slen, _ = struct.unpack_from('>IIIII', table, i * ent)
                    if off < 8 + nfat * ent or off > size or slen > size - off or slen < 4:
                        return False
                    f.seek(off)
                    smagic, = struct.unpack('<I', f.read(4))
                    if magic_be == 0xCBFEBABE and smagic == 0x424C544D:
                        continue
                    if not _macho_slice_offsets_ok(f, off, slen):
                        return False
                return True
            return size < ARCHIVE_MAX_BYTES
    except (OSError, struct.error):
        return False


def archive_held(work, arch, kf, key):
    """Whether the archive of key.<arch> still serves: (True, the groups it left out as refused) when its key is this one and each of those groups still has its refused.<arch>;
    (None, those groups) when one of them lost it, which is how a refusal is tried again by hand (the reused archive never reaches compile_batch, the only reader of refused.<arch>);
    (False, []) otherwise. The key file holds the key, then a line `refused<TAB><group>` per group left out"""
    lines = kf.read_text().splitlines() if kf.is_file() else []
    if not lines or lines[0].strip() != key: return False, []
    refused = [l.split('\t', 1)[1] for l in lines[1:] if l.startswith('refused\t')]
    timeout_s = tt_timeout_s()
    return (True if all(refused_active(work / f'batches.{arch}' / name / f'refused.{arch}', timeout_s) for name in refused) else None), refused


PIPELINE_KINDS = (
    'render_pipeline_descriptors',
    'compute_pipeline_descriptors',
    'mesh_render_pipeline_descriptors',
    'tile_render_pipeline_descriptors',
)
PIPELINE_FN_FIELDS = (
    'vertex_function_descriptor',
    'fragment_function_descriptor',
    'compute_function_descriptor',
    'object_function_descriptor',
    'mesh_function_descriptor',
    'tile_function_descriptor',
)
SPARSE_FALLBACK_TAG = '# sparse-fallback-v1'


class PrewarmFailed(RuntimeError):
    """Offline prewarm archive compilation failed for a batch or GPU architecture."""


def write_bytes_changed(path, data):
    """Write data atomically only when the file does not already hold the exact bytes."""
    path = Path(path)
    if path.is_file() and path.read_bytes() == data:
        return
    part = path.with_name(path.name + '.partial')
    try:
        part.write_bytes(data)
        os.replace(part, path)
    except BaseException:
        part.unlink(missing_ok=True)
        raise


def write_changed(path, text):
    """Write UTF-8 text atomically only when the file does not already hold the exact bytes."""
    write_bytes_changed(path, text.encode('utf-8'))


def prewarm_positions(entries):
    """The Metal script groups descriptors by kind. A cached omission keeps its position within that kind even when the host interleaves kinds differently."""
    counts = {}
    for e in entries:
        kind = e['kind']
        i = counts.get(kind, 0)
        counts[kind] = i + 1
        yield i, e


def prewarm_omissions(path):
    """An older nonempty .failed file only names kinds or predates dm_sparse_off fallback. Recompile that batch once to learn exact omissions or recover fallback pipelines."""
    if not path.is_file():
        return None
    lines = path.read_text().splitlines()
    if lines and lines[0] != SPARSE_FALLBACK_TAG:
        return None
    rows = []
    for line in lines:
        if not line or line.startswith('#'):
            continue
        fields = line.split('\t', 2)
        if len(fields) != 3 or not fields[0].isdigit():
            return None
        rows.append((int(fields[0]), fields[1], fields[2]))
    return rows


def prewarm_sparse_fallbacks(path):
    """Cached prewarm pipelines in a batch that compiled with dm_sparse_off = False: set of (pos_within_kind, kind)."""
    if not path.is_file():
        return set()
    rows = set()
    for line in path.read_text().splitlines():
        if not line or line.startswith('#'):
            continue
        fields = line.split('\t', 1)
        if len(fields) == 2 and fields[0].isdigit():
            rows.add((int(fields[0]), fields[1]))
    return rows


def update_prewarm_keys(path, entries):
    """Host lookup keys can change independently of the Metal script. Keep an unchanged index in place for the app packers."""
    keys = [key for e in entries if (key := int(e.get('key') or '0', 16))]
    if not keys:
        path.unlink(missing_ok=True)
        return
    # For bundled prewarm, a complete index covers every published entry. The host skips unlisted pipelines left in a reused archive.
    write_bytes_changed(path, b'DMPSOIX2' + struct.pack(f'<II{len(keys)}Q', len(keys) == len(entries), len(keys), *keys))


def prewarm_batch_script(libs_by_label, lfns_by_label, sfns_by_label, entries):
    """Build a self-contained metal4-pipelines-script dict holding only the libraries and function descriptors referenced by entries."""
    used_libs, used_lfns, used_sfns = {}, {}, {}

    def add_fn(ref):
        if not ref:
            return
        label = ref.removeprefix('fnd:')
        if label in sfns_by_label:
            if label not in used_sfns:
                sd = sfns_by_label[label]
                add_fn(sd.get('function_descriptor', ''))
                used_sfns[label] = sd
            return
        if label in lfns_by_label and label not in used_lfns:
            ld = lfns_by_label[label]
            used_lfns[label] = ld
            lh = ld.get('library', '').removeprefix('lib:')
            if lh in libs_by_label and lh not in used_libs:
                used_libs[lh] = dict(libs_by_label[lh])

    pd = {}
    for e in entries:
        d = e['desc']
        for fld in PIPELINE_FN_FIELDS:
            if fld in d:
                add_fn(d[fld])
        pd.setdefault(e['kind'], []).append(d)
    fds = {'library_function_descriptors': list(used_lfns.values())}
    if used_sfns:
        fds['specialized_function_descriptors'] = list(used_sfns.values())
    return {'libraries': list(used_libs.values()), 'function_descriptors': fds, 'pipeline_descriptors': pd}


def prewarm_batch_key(config, arch, platform, osmin, toolchain):
    """Content-addressed cache key for one prewarm batch: library labels are already SHA-256 digests of the .metallib bytes, so path hints are stripped."""
    canon = dict(config, libraries=[{'label': lib['label'].upper(), 'path': lib['label'].upper() + '.metallib'} for lib in config['libraries']])
    inputs = {'format': 1, 'config': canon, 'arch': arch, 'platform': platform, 'os_min': osmin, 'toolchain': toolchain}
    h = hashlib.sha256(b'prewarm-batch-1')
    encoder = json.JSONEncoder(sort_keys=True, separators=(',', ':'))
    if sum(map(len, config['pipeline_descriptors'].values())) <= BATCH:
        h.update(encoder.encode(inputs).encode())
    else:   # --batch-size 0 can put a whole game in one script
        for chunk in encoder.iterencode(inputs):
            h.update(chunk.encode())
    return h.hexdigest()


def prewarm_maps(doc):
    fds = doc.get('function_descriptors', {})
    def labels(group):
        return {d['label']: d for d in group}
    return labels(doc.get('libraries', [])), labels(fds.get('library_function_descriptors', [])), labels(fds.get('specialized_function_descriptors', []))


def prewarm_member_digest(maps, entry, target):
    libs, lfns, sfns = maps
    return bytes.fromhex(prewarm_batch_key(prewarm_batch_script(libs, lfns, sfns, [entry]), *target))


def prewarm_index(path, size):
    try:
        data = path.read_bytes()
    except OSError:
        return ()
    if len(data) != 16 + 8 * size or not data.startswith(b'DMPSOIX2' + struct.pack('<II', 1, size)):
        return ()
    keys = struct.unpack_from(f'<{size}Q', data, 16)
    return keys if len(set(keys)) == size else ()


def prewarm_complete_archive(folder, key):
    # A sparse fallback compiled a different descriptor under a different lookup key.
    base = folder / key[:24]
    try:
        return (base.with_suffix('.mtl4a').stat().st_size > 0
                and base.with_suffix('.key').read_text().strip() == key
                and base.with_suffix('.failed').stat().st_size == 0
                and not base.with_suffix('.sparse').exists())
    except (OSError, UnicodeError):
        return False


def prewarm_minimum(size):
    """Retain at least 90% of the original archive across successive updates."""
    return (9 * size + 9) // 10


def prewarm_members_valid(path, bkey, keys):
    """True when path already holds a checksummed .members record for bkey and keys in order."""
    try:
        data = path.read_bytes()
    except OSError:
        return False
    if len(data) != 64 + 40 * len(keys) or data[32:64].hex() != bkey or hashlib.sha256(data[32:]).digest() != data[:32]:
        return False
    return tuple(k for k, _ in struct.iter_unpack('<Q32s', data[64:])) == tuple(keys)


def prewarm_members_bytes(bkey, keys, batch, maps, target):
    """Bind each key in a clean full batch to its individual compiler inputs and the verified archive digest."""
    body = bytearray.fromhex(bkey)
    for k, e in zip(keys, batch):
        body.extend(struct.pack('<Q32s', k, prewarm_member_digest(maps, e, target)))
    return hashlib.sha256(body).digest() + bytes(body)


def prewarm_subset(path, pending, size, maps, target):
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if len(data) != 64 + 40 * size or hashlib.sha256(data[32:]).digest() != data[:32]:
        return None
    key = data[32:64].hex()
    if not prewarm_complete_archive(path.parent, key):
        return None
    # Bound the number of unreferenced pipelines retained in each original archive.
    members = [(k, h) for k, h in struct.iter_unpack('<Q32s', data[64:]) if k in pending]
    if len(members) < prewarm_minimum(size):
        return None
    keep = [k for k, h in members if prewarm_member_digest(maps, pending[k], target) == h]
    if len(keep) >= prewarm_minimum(size):
        return keep, key, data


def prewarm_batches(entries, size, out, archs, pw, maps, target):
    """Prefer intact full batches. A partially retained archive must also prove each surviving member's compilation inputs."""
    pending = {int(e['key'], 16): e for e in entries if e.get('key')}
    if len(pending) != len(entries):
        return [(entries[i:i + size], None) for i in range(0, len(entries), size)]
    batches, candidates = [], []
    # Also take the published indexes of builds from before the work folder kept them in batch order.
    for arch in archs:
        for folder, pattern in ((pw / arch, 'batch-*.keys'), (out, f'{arch}-prewarm-*.keys')):
            for path in sorted(folder.glob(pattern), key=lambda p: (len(p.name), p.name)):
                keys = prewarm_index(path, size)
                if keys and all(k in pending for k in keys):
                    batches.append(([pending.pop(k) for k in keys], None))
                elif target and folder != out:
                    # Reserve the old position. Moving a later full batch ahead of a subset
                    # on an unchanged build would make the app packer copy both again.
                    candidates.append((len(batches), path.with_suffix('.members')))
                    batches.append(None)
    for i, path in candidates:
        subset = prewarm_subset(path, pending, size, maps, target)
        if subset:
            keys, key, data = subset
            batches[i] = ([pending.pop(k) for k in keys], (key, data))
    tail = list(pending.values())
    return [b for b in batches if b] + [(tail[i:i + size], None) for i in range(0, len(tail), size)]


_PREWARM_SHARED_LIBS: Path | None = None


def _prewarm_resolve_libraries(config, lib_dir, real_dir, shared_dir=None):
    """Materialize the .metallib files referenced by a prewarm batch script into real_dir.
    When shared_dir is supplied, reuse/symlink hash-named files already extracted once for this run."""
    if shared_dir is None:
        shared_dir = _PREWARM_SHARED_LIBS
    real = Path(real_dir)
    shutil.rmtree(real, ignore_errors=True)
    real.mkdir(parents=True)
    want = {lib['label'].upper(): lib.get('path', '') for lib in config.get('libraries', [])}
    found = {}
    if shared_dir is not None:
        sdir = Path(shared_dir)
        for h in want:
            cand = sdir / f'{h}.metallib'
            if cand.is_file() and cand.stat().st_size > 0:
                dst_lib = real / f'{h}.metallib'
                try:
                    dst_lib.symlink_to(cand.resolve())
                except OSError:
                    shutil.copyfile(cand, dst_lib)
                found[h] = dst_lib
    missing_hashes = [h for h in want if h not in found]
    if missing_hashes:
        try:
            import nx18_fast, tempfile
            if nx18_fast.available() and shared_dir is not None:
                sdir = Path(shared_dir)
                with tempfile.TemporaryDirectory(prefix='nx18mat_') as td:
                    wj = os.path.join(td, 'want.json')
                    Path(wj).write_text(json.dumps(missing_hashes))
                    r = nx18_fast.run(['pso-materialize', '--msl', str(lib_dir), '--want-json', wj, '--out-dir', str(sdir)], capture=True, check=False)
                    if r is not None and r.returncode == 0:
                        for h in missing_hashes:
                            cand = sdir / f'{h}.metallib'
                            if cand.is_file() and cand.stat().st_size > 0:
                                dst_lib = real / f'{h}.metallib'
                                try:
                                    dst_lib.symlink_to(cand.resolve())
                                except OSError:
                                    shutil.copyfile(cand, dst_lib)
                                found[h] = dst_lib
        except Exception:
            pass
    for h, hint in want.items():
        if h in found:
            continue
        if hint:
            hint_p = Path(hint)
            cand = hint_p if hint_p.is_file() else Path(str(lib_dir)) / hint_p.name
            if cand.is_file():
                b = cand.read_bytes()
                if hashlib.sha256(b).hexdigest().upper() == h:
                    dst_lib = real / f'{h}.metallib'
                    dst_lib.write_bytes(b)
                    found[h] = dst_lib
    if len(found) < len(want):
        for root, _, fnames in romfs.walk(str(lib_dir)):
            for f in fnames:
                if not f.endswith('.metallib') or len(found) == len(want):
                    continue
                with romfs.open(os.path.join(root, f), 'rb') as fh:
                    b = fh.read()
                h = hashlib.sha256(b).hexdigest().upper()
                if h in want and h not in found:
                    dst_lib = real / f'{h}.metallib'
                    dst_lib.write_bytes(b)
                    found[h] = dst_lib
    missing = set(want) - set(found)
    if missing:
        raise LookupError(f'{len(missing)} of the libraries the prewarm scripts name are not in {lib_dir} (one is {sorted(missing)[0]})')
    resolved = json.loads(json.dumps(config))
    for lib in resolved.get('libraries', []):
        h = lib['label'].upper()
        if h in found:
            lib['path'] = str(found[h])
    return resolved


def compile_prewarm_batch(config, entries, dst, work, arch, platform, osmin, lib_dir, sparse_out=None):
    """Compile one bounded prewarm batch with metal-tt (isolating any refused pipeline individually and merging pieces) and return its omissions."""
    work = Path(work)
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    try:
        resolved = _prewarm_resolve_libraries(config, lib_dir, work / 'libraries')
        items = [(i, e['kind'], e['desc']) for i, e in prewarm_positions(entries)]
        js_run = work / 'run.mtl4-json'
        part = work / f'{arch}.mtl4a'

        def run_sub(sub, out_part):
            pd = {}
            for _, k, d in sub:
                pd.setdefault(k, []).append(d)
            write_script(js_run, dict(resolved, pipeline_descriptors=pd))
            try:
                compile_archive(js_run, out_part, work, arch, platform, osmin, len(sub))
                return None
            except (Refused, SystemExit) as e:
                return str(e)

        err = run_sub(items, part)
        bad = []
        if err is not None:
            iso_dir = work / 'iso'
            iso_dir.mkdir(parents=True, exist_ok=True)
            pieces = []
            seq = 0

            def bisect_sub(sub, sub_err=None):
                nonlocal seq
                if not sub:
                    return
                if len(sub) == 1:
                    item = sub[0]
                    piece = iso_dir / f'{seq:05d}.mtl4a'
                    seq += 1
                    e1 = sub_err if sub_err is not None else run_sub(sub, piece)
                    if e1 is None:
                        pieces.append(piece)
                    else:
                        bad.append((item[0], item[1], e1.splitlines()[-1] if e1 else 'failed'))
                    return
                piece = iso_dir / f'{seq:05d}.mtl4a'
                seq += 1
                e_sub = sub_err if sub_err is not None else run_sub(sub, piece)
                if e_sub is None:
                    pieces.append(piece)
                    return
                piece.unlink(missing_ok=True)
                mid = len(sub) // 2
                bisect_sub(sub[:mid])
                bisect_sub(sub[mid:])

            bisect_sub(items, err)
            if not pieces:
                raise PrewarmFailed(err[-2000:])
            if len(pieces) == 1:
                os.replace(pieces[0], part)
            else:
                log_path = work / f'metal-pack.{arch}.log'
                with log_path.open('w') as log:
                    r = subprocess.run(
                        [*_tool_cmd(platform, 'metal-pack'), '-nthreads', '1', '-compress-resources', *map(str, pieces), '-o', str(part)],
                        stdout=log, stderr=subprocess.STDOUT, env=dict(os.environ, TMPDIR=str(work)),
                    )
                if r.returncode or not part.is_file() or not part.stat().st_size:
                    part.unlink(missing_ok=True)
                    raise PrewarmFailed(f'metal-pack failed for {arch} (exit {r.returncode}): {log_path.read_text()[-2000:]}')
        dst = Path(dst)
        dst_part = dst.with_name(dst.name + '.partial')
        shutil.copyfile(part, dst_part)
        os.replace(dst_part, dst)
        return bad
    except (LookupError, OSError, ValueError) as e:
        raise PrewarmFailed(str(e)) from e
    finally:
        shutil.rmtree(work, ignore_errors=True)


def publish_prewarm(out, sources):
    """Publish only changed prewarm files. Both app packers key their inputs by file identity, including ctime: replacing an unchanged link or copy repacks every archive."""
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    pending = dict(sources)
    for old in [*out.glob('*-prewarm-*'), out / 'prewarm.tsv']:
        src = pending.get(old.name)
        if src and old.is_file() and (os.path.samefile(src, old) or (src.stat().st_size == old.stat().st_size and filecmp.cmp(src, old, shallow=False))):
            del pending[old.name]
        else:
            old.unlink(missing_ok=True)
    for name, src in pending.items():
        try:
            os.link(src, out / name)
        except OSError:
            dst = out / name
            part = dst.with_name(dst.name + '.partial')
            try:
                shutil.copyfile(src, part)
                os.replace(part, dst)
            except BaseException:
                part.unlink(missing_ok=True)
                raise


def clear_prewarm(out):
    out = Path(out)
    if not out.is_dir():
        return
    for f in out.glob('*-prewarm-*'):
        f.unlink()
    (out / 'prewarm.tsv').unlink(missing_ok=True)


def prewarm_compile(export_dir, out, archs, platform, osmin, toolchain, work, lib_dir, batch_size, bjobs=1):
    """Compile prewarm_export.json in content-addressed cached metal-tt batches (parallel across bjobs) for each arch in archs and publish <arch>-prewarm-<NN>.mtl4a + .keys + prewarm.tsv into out.
    -> ({arch: files}, [(arch, batch name, kind, why)] of pipelines left out). Raises PrewarmFailed when no arch succeeds (or on iOS when any arch fails)."""
    global _PREWARM_SHARED_LIBS
    pw, out, export_dir = Path(work) / 'prewarm', Path(out), Path(export_dir)
    shared_libs = pw / '_shared_libs'
    shutil.rmtree(shared_libs, ignore_errors=True)
    shared_libs.mkdir(parents=True, exist_ok=True)
    _PREWARM_SHARED_LIBS = shared_libs
    try:
        return _prewarm_compile_inner(export_dir, out, archs, platform, osmin, toolchain, work, pw, lib_dir, batch_size, bjobs, shared_libs)
    finally:
        _PREWARM_SHARED_LIBS = None
        shutil.rmtree(shared_libs, ignore_errors=True)


def _prewarm_compile_inner(export_dir, out, archs, platform, osmin, toolchain, work, pw, lib_dir, batch_size, bjobs, shared_libs):
    target = (archs[0], platform, osmin, toolchain) if len(archs) == 1 and batch_size and platform == 'macos' else None
    doc = json.loads((export_dir / 'prewarm_export.json').read_bytes())
    entries = doc.get('pipelines') or []
    if not entries:
        raise PrewarmFailed('the prebuild exporter produced 0 pipelines')
    maps = prewarm_maps(doc)
    size = batch_size or len(entries)
    batches = prewarm_batches(entries, size, out, archs, pw, maps, target)
    batch_cfgs = [None if subset else prewarm_batch_script(*maps, b) for b, subset in batches]
    total = len(batches)
    # Materialize every unique library hash referenced by uncached batches ONCE across all batches/archs
    all_want = sorted({lib['label'].upper() for cfg in batch_cfgs if cfg for lib in cfg.get('libraries', [])})
    if all_want:
        try:
            import nx18_fast, tempfile
            if nx18_fast.available():
                with tempfile.TemporaryDirectory(prefix='nx18mat_') as td:
                    wj = os.path.join(td, 'want.json')
                    Path(wj).write_text(json.dumps(all_want))
                    nx18_fast.run(['pso-materialize', '--msl', str(lib_dir), '--want-json', wj, '--out-dir', str(shared_libs)], capture=True, check=False)
        except Exception:
            pass
    files, failed, publish = {}, [], {}
    for arch in archs:
        arch_dir = pw / arch
        arch_dir.mkdir(parents=True, exist_ok=True)
        used_stems, arch_files, arch_failed, arch_publish, arch_ok = set(), [], [], {}, True
        prepared = []
        to_compile = []
        for bi, ((batch, subset), cfg) in enumerate(zip(batches, batch_cfgs), 1):
            bkey = subset[0] if subset else prewarm_batch_key(cfg, arch, platform, osmin, toolchain)
            stem = bkey[:24]
            used_stems.add(stem)
            cache = arch_dir / f'{stem}.mtl4a'
            cfailed = arch_dir / f'{stem}.failed'
            csparse = arch_dir / f'{stem}.sparse'
            ckf = arch_dir / f'{stem}.key'
            omitted, sparse_fb = ([] if subset else None), set()
            if not subset and cache.is_file() and cache.stat().st_size and ckf.is_file() and ckf.read_text().strip() == bkey:
                omitted = prewarm_omissions(cfailed)
                if omitted is not None:
                    sparse_fb = prewarm_sparse_fallbacks(csparse)
            prepared.append((bi, batch, subset, cfg, bkey, stem, cache, cfailed, csparse, ckf, omitted, sparse_fb))
            if omitted is None:
                to_compile.append((bi, batch, cfg, bkey, stem, cache, cfailed, csparse, ckf))

        compiled_results = {}
        def _run_one(item, _arch=arch, _arch_dir=arch_dir):
            bi, batch, cfg, bkey, stem, cache, cfailed, csparse, ckf = item
            ckf.unlink(missing_ok=True)
            cache.unlink(missing_ok=True)
            cfailed.unlink(missing_ok=True)
            csparse.unlink(missing_ok=True)
            _say(f'pso_offline: prewarm: {_arch}: batch {bi}/{total}: {len(batch)} pipelines, compiling ...')
            t0 = time.time()
            sparse_fb = set()
            try:
                omitted = compile_prewarm_batch(cfg, batch, cache, _arch_dir / f'{stem}.work', _arch, platform, osmin, lib_dir, sparse_out=sparse_fb)
            except PrewarmFailed as exc:
                cache.unlink(missing_ok=True)
                cfailed.unlink(missing_ok=True)
                csparse.unlink(missing_ok=True)
                return bi, None, sparse_fb, exc
            cfailed.write_text((SPARSE_FALLBACK_TAG + '\n' if omitted else '') + ''.join(f'{i}\t{kind}\t{why}\n' for i, kind, why in omitted))
            if sparse_fb:
                csparse.write_text(''.join(f'{i}\t{kind}\n' for i, kind in sorted(sparse_fb)))
            else:
                csparse.unlink(missing_ok=True)
            ckf.write_text(bkey + '\n')
            _say(f'pso_offline: prewarm: {_arch}: batch {bi}/{total}: ready (compiled, {cache.stat().st_size / 2**20:.0f} MB in {time.time() - t0:.0f} s'
                 + (f', {len(omitted)} left out' if omitted else '')
                 + (f', {len(sparse_fb)} dm_sparse_off=false' if sparse_fb else '') + ')')
            return bi, omitted, sparse_fb, None

        if to_compile:
            workers = max(1, min(bjobs or 1, len(to_compile)))
            if workers > 1:
                with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
                    for bi, omitted, sparse_fb, err in ex.map(_run_one, to_compile):
                        compiled_results[bi] = (omitted, sparse_fb, err)
            else:
                for item in to_compile:
                    bi, omitted, sparse_fb, err = _run_one(item)
                    compiled_results[bi] = (omitted, sparse_fb, err)

        for bi, batch, subset, cfg, bkey, stem, cache, cfailed, csparse, ckf, omitted, sparse_fb in prepared:
            if omitted is not None:
                _say(f'pso_offline: prewarm: {arch}: batch {bi}/{total}: ready (reused)')
            else:
                c_omitted, c_sparse, err = compiled_results[bi]
                if err is not None:
                    if platform != 'macos' or len(archs) == 1:
                        raise err
                    _say(f'[RED] pso_offline: prewarm: {arch}: batch {bi}/{total} failed ({err}); that GPU builds those pipelines on its first start')
                    arch_ok = False
                    break
                omitted, sparse_fb = c_omitted, c_sparse
            # Two groups may share a Metal binary but have different host keys.
            ckeys = arch_dir / f'batch-{bi - 1:02d}.keys'
            used_stems.add(ckeys.stem)
            update_prewarm_keys(ckeys, batch)
            members = ckeys.with_suffix('.members')
            if subset:
                write_bytes_changed(members, subset[1])
            elif target and len(batch) == size and not omitted and not sparse_fb:
                keys = [int(e['key'], 16) for e in batch if e.get('key')]
                if len(keys) == size and len(set(keys)) == size:
                    if not prewarm_members_valid(members, bkey, keys):
                        write_bytes_changed(members, prewarm_members_bytes(bkey, keys, batch, maps, target))
                else:
                    members.unlink(missing_ok=True)
            else:
                members.unlink(missing_ok=True)
            if omitted or sparse_fb:   # retain the full group for the next build, publish only the actual compiled descriptors' keys
                skipped = {(i, kind) for i, kind, _ in omitted}
                ckeys = arch_dir / f'kept-{bi - 1:02d}.keys'
                used_stems.add(ckeys.stem)
                kept = []
                for i, e in prewarm_positions(batch):
                    if (i, e['kind']) in skipped:
                        continue
                    if (i, e['kind']) in sparse_fb:
                        kept.append(dict(e, key=e.get('sparse_fallback_key') or ''))
                    else:
                        kept.append(e)
                update_prewarm_keys(ckeys, kept)
            name = f'{arch}-prewarm-{bi - 1:02d}'
            arch_publish[f'{name}.mtl4a'] = cache
            if ckeys.is_file():
                arch_publish[f'{name}.keys'] = ckeys
            arch_files.append(out / f'{name}.mtl4a')
            arch_failed += [(arch, f'prewarm-{bi - 1:02d}', kind, why) for _, kind, why in omitted]
        if arch_ok:
            publish.update(arch_publish)
            files[arch] = arch_files
            failed += arch_failed
            for p in arch_dir.iterdir():
                if p.is_file() and p.stem not in used_stems:
                    p.unlink(missing_ok=True)
    if not files:
        raise PrewarmFailed('no prewarm archives compiled for any requested GPU')
    for arch in [p.name for p in pw.iterdir() if p.is_dir() and p.name.startswith('applegpu_')] if pw.is_dir() else ():
        if arch not in archs:
            shutil.rmtree(pw / arch)
    if (export_dir / 'prewarm.tsv').is_file():
        stamp_lines = [ln for ln in (export_dir / 'prewarm.tsv').read_text().splitlines() if not ln.startswith('files\t')]
        stamp_lines.append(f'files\t{total}')
        stamp_path = export_dir / 'prewarm.published.tsv'
        write_changed(stamp_path, '\n'.join(stamp_lines) + '\n')
        publish['prewarm.tsv'] = stamp_path
    publish_prewarm(out, publish)
    return files, failed


def main(argv=None):
    ap = argparse.ArgumentParser(description='Build the pipeline archive of a game\'s shader pairs offline (metal-tt)')
    ap.add_argument('--msl', required=True, help='the shader libraries, b-<chain version> (with their reflection <key>_b.json)')
    ap.add_argument('--game', help='the game profile: its pair lists and depth_mode key')
    ap.add_argument('--pairs', action='append', help='shader_pairs.tsv, then pso_pairs.tsv (missing files are skipped; default: the profile\'s)')
    ap.add_argument('--out', required=True, help='the folder the app bundles (archives and stamp)')
    ap.add_argument('--work', required=True, help='the script, keys and logs')
    ap.add_argument('--gpu', default='g19p', help='GPU architectures, comma-separated (default g19p, the A20 Pro)')
    ap.add_argument('--depth', choices=('gl', 'zero'), help='the game\'s NVN depth mode (default: the profile\'s depth_mode, else gl: near = -w)')
    ap.add_argument('--platform', choices=('ios', 'macos'), default='ios')
    ap.add_argument('--os-min', help='minimum OS of the archives (default: iOS, the app\'s deployment target from dm/ios/project.yml, else the SDK\'s major version; macOS, this Mac\'s major version)')
    ap.add_argument('--script-only', action='store_true', help='write the script and the stamp, run no metal-tt')
    ap.add_argument('--batch-size', type=int, default=BATCH, help=f'compile sequential groups of at most N bases and merge with metal-pack, when there are more (default {BATCH}; 0: one compiler invocation)')
    ap.add_argument('--shader-map', action='append', help='shader_map.tsv: its compute shaders get pipelines (default: the profile\'s)')
    ap.add_argument('--manifest', action='append', help='pso_manifest.tsv: its C rows first, its M rows\' task / mesh pipelines and its R rows\' layout bases (default: the profile\'s)')
    ap.add_argument('--no-compute', action='store_true', help='no compute pipelines')
    ap.add_argument('--keep-upscaler-compute', action='store_true', help='keep NDSR upscaler compute pipelines in the archive instead of omitting those intercepted by MetalFX')
    ap.add_argument('--no-mesh', action='store_true', help='no task / mesh pipelines (the M rows)')
    ap.add_argument('--no-layout', action='store_true', help='no layout bases (the R rows: pipelines with a vertex layout)')
    ap.add_argument('--no-standins', action='store_true', help='no stand-ins (the pulling bases of the pairs the R rows draw with)')
    ap.add_argument('--jobs', type=int, default=int(os.environ.get('DM_PSO_JOBS') or JOBS), help=f'metal-tt runs at a time for the compute, task / mesh and layout groups (default {JOBS}, half the logical CPUs)')
    ap.add_argument('--base-jobs', type=int, default=int(os.environ.get('DM_PSO_BASE_JOBS') or base_jobs()), help=f'groups of bases compiled at once (default {base_jobs()} here: a third of the logical CPUs, at most one per 6 GiB of memory over 4 GiB; 1: one after the other)')
    ap.add_argument('--prewarm-export', help='folder holding prewarm_export.json to compile into cached <arch>-prewarm-<NN>.mtl4a + .keys batches')
    a = ap.parse_args(argv)
    if a.batch_size < 0: ap.error('--batch-size must be zero or positive')
    g, game_mod = None, None
    if a.game:
        sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'games')); import game as game_mod
        g = game_mod.load(a.game)
        a.pairs = a.pairs or [str(g.table('shader_pairs.tsv')), str(g.table('pso_pairs.tsv'))]
        a.shader_map = a.shader_map or [str(g.table('shader_map.tsv'))]; a.manifest = a.manifest or [str(g.table('pso_manifest.tsv'))]
        a.depth = a.depth or g.get('depth_mode', 'gl')
        if a.depth not in ('gl', 'zero'): sys.exit(f'[RED] pso_offline: {g.id}: depth_mode must be gl or zero: {a.depth}')
    if not a.pairs: sys.exit('[RED] pso_offline: no pair lists (--pairs or --game)')
    a.depth = a.depth or 'gl'
    lib_dir, out, work = shader_lib.view(a.msl), Path(a.out), Path(a.work)
    chain = shader_lib.name_of(lib_dir)[2:] if shader_lib.name_of(lib_dir).startswith('b-') else sys.exit(f'[RED] pso_offline: {lib_dir} is not a b-<chain version> folder')
    archs = sorted({arch_name(x) for x in a.gpu.split(',') if x.strip()})
    if not archs: sys.exit('[RED] pso_offline: no GPU architecture (--gpu)')
    text = pair_text(a.pairs)
    if not text: sys.exit(f'[RED] pso_offline: no pair list ({", ".join(a.pairs)})')
    zero = a.depth == 'zero'
    t0 = time.time()
    preload_library_index(lib_dir)
    pairs = read_pairs_files(a.pairs)   # each file on its own: # cover sections (synthetic padding pairs) are not built
    bases, rest, left = plan(lib_dir, chain, pairs, zero)
    shaders = [] if a.no_compute else read_computes(a.shader_map, a.manifest)
    skip_upscalers = set()
    if shaders and not a.keep_upscaler_compute:
        skip_upscalers = upscaler_compute_keys(a.shader_map)
        if g is not None and game_mod is not None:
            skip_upscalers |= set(game_mod.upscaler_keys(g))
    computes, cleft = plan_compute(lib_dir, chain, shaders, skip_upscalers=skip_upscalers)
    mesh_rows = [] if a.no_mesh else read_meshes(a.manifest)
    meshes, mleft = plan_mesh(lib_dir, chain, mesh_rows, zero, allow_mesh_nop=True)
    layout_rows = [] if a.no_layout else read_layouts(a.manifest)
    layouts, lleft = plan_layout(lib_dir, chain, layout_rows, zero, bases)
    standins, sleft = plan_standins(lib_dir, chain, [] if a.no_standins else layout_rows, zero, bases)
    pipes = computes + meshes + layouts + standins   # the pipelines beside the bases: script, groups and keys tell the kinds apart (MeshPipe, LayoutBase, StandIn)
    work.mkdir(parents=True, exist_ok=True); out.mkdir(parents=True, exist_ok=True)
    host_libraries(bases, a.platform, work, pipes)   # the empty fragment of depth-only pairs and rows; none without them, so no other archive's key changes
    js = work / 'bases.mtl4-json'   # metal-tt takes the format from the extension: .mtl4-json is Metal 4's (.mtlp-json is the Metal 3 format)
    configuration = script(lib_dir, bases, pipes)
    write_script(js, configuration)
    st = stamp(chain, zero, text)
    print(f'pso_offline: {len(pairs)} pairs: {len(bases)} bases, {len(rest)} left to the device (function constants), left out as the host leaves them: '
          + ', '.join(f'{k} {v}' for k, v in left.items()) + f' ({time.time() - t0:.1f} s)')
    if shaders: print(f'pso_offline: {len(shaders)} compute shaders: {len(computes)} compute pipelines, left out: '
                      + ', '.join(f'{k} {v}' for k, v in cleft.items()))
    if cleft.get('upscaler'): print(f'pso_offline: skipped {cleft["upscaler"]} NDSR upscaler compute shader(s) intercepted by MetalFX (--keep-upscaler-compute to retain)')
    if mesh_rows: print(f'pso_offline: {len(mesh_rows)} task / mesh rows: {len(meshes)} task / mesh pipelines, left out: ' + ', '.join(f'{k} {v}' for k, v in mleft.items()))
    if layout_rows: print(f'pso_offline: {len(layout_rows)} render rows: {len(layouts)} layout bases, left out: ' + ', '.join(f'{k} {v}' for k, v in lleft.items()))
    if layout_rows and not a.no_standins: print(f'pso_offline: {len(layout_rows)} render rows: {len(standins)} stand-ins for {len({(s.vert[0], s.frag[0]) for s in standins})} '
                                                 'shader pairs, left out: ' + ', '.join(f'{k} {v}' for k, v in sleft.items()))
    twins = mark_twins(configuration, bases, pipes)
    if twins: print(f'pso_offline: {twins} of these pipelines are in the archive twice, with the pool read marks and without them (the frames without marks: {MARK_CONSTANT})')
    gtwins = gmem_log_twins(configuration)
    if gtwins: print(f'pso_offline: {gtwins} of these pipelines also include a steady-state twin without raw-GMEM write log atomics ({GMEM_LOG_CONSTANT})')
    if a.script_only: (out / 'prebuilt.tsv').write_text(st); return 0
    if pairs and not bases and not rest and not layouts and not standins: sys.exit('[RED] pso_offline: no base to build')   # pairs, but the host would leave out every one: wrong or missing libraries
    if not pairs: print('pso_offline: no pairs (only a header)' + (': nothing to build, no archive' if not pipes else ''))   # a profile whose split found no pair (GitHub issue #338)
    if not bases and not pipes: archs = []   # no pair, or every eligible pair needs device specialization, and no compute pipeline; clear old archives and still write the stamp and the remainder list
    osmin = a.os_min or os_min_default(a.platform); tv = tool_version(a.platform) if bases or pipes else 'not used (function constants only)'
    libraries = library_digest(lib_dir, bases, pipes)
    keys = {arch: archive_key(configuration, libraries, arch, a.platform, osmin, tv) for arch in archs}
    del configuration   # the compiler reads the script from disk
    comp_size = effective_compute_batch(len(computes), a.jobs)
    left_out = {}   # per architecture, the groups left out of its archive (archive.tsv)
    with _SHARED_WRITES_LOCK:
        writes_before = _SHARED_WRITES
    est_run = _pso_scratch_est_bytes(
        len({lib for vl, _, fl, _ in bases for lib in (vl, fl)} | {lib for p in pipes for lib in pipe_libs(p)}),
        max(a.base_jobs, a.jobs, 1),
        max(a.batch_size or (len(bases) + len(pipes)), comp_size, LAYOUT_BATCH, STANDIN_BATCH, MESH_BATCH),
        len(bases) + len(pipes),
    )
    need_any = any(not ((out / f'{arch}.mtl4a').is_file() and archive_held(work, arch, work / f'key.{arch}', key)[0]) for arch, key in keys.items())
    use_batched = bool(meshes or layouts or standins or (a.batch_size and len(groups_of(bases, pipes, a.batch_size, comp_size)) > 1))
    with (_pso_scratch_context(work, est_run) if (need_any and (use_batched or subprocess.run is _ORIG_SUBPROCESS_RUN)) else contextlib.nullcontext(None)) as run_scratch:
        run_pool = (run_scratch / 'pool') if run_scratch is not None else None
        for arch, key in keys.items():
            dst, kf = out / f'{arch}.mtl4a', work / f'key.{arch}'
            held, refused = archive_held(work, arch, kf, key)
            if dst.is_file() and held:
                left_out[arch] = refused
                print(f'pso_offline: {arch}: reused ({dst.stat().st_size / 2**20:.0f} MB)')
                if refused: print(f'[RED] pso_offline: {arch}: group(s) {", ".join(refused)} left out of the archive, refused by metal-tt with these inputs; the device builds '
                                  f'their pipelines at their first draw (remove batches.{arch}/<group>/refused.{arch} to try again)', flush=True)
                continue
            if held is None: print(f'pso_offline: {arch}: refused.{arch} of group(s) '
                                   + ', '.join(n for n in refused if not (work / f'batches.{arch}' / n / f'refused.{arch}').is_file()) + ' removed: trying again', flush=True)
            kf.unlink(missing_ok=True); dst.unlink(missing_ok=True)
            part = work / f'{arch}.mtl4a.partial'; part.unlink(missing_ok=True)
            t1 = time.time(); print(f'pso_offline: {arch}: metal-tt, {len(bases)} bases, {len(computes)} compute pipelines, {len(meshes)} task / mesh pipelines, {len(layouts)} layout bases'
                                    + (f', {len(standins)} stand-ins' if standins else '') + ' (minutes) ...', flush=True)
            skipped = []
            if use_batched:   # task / mesh pipelines, layout bases and stand-ins always in groups: one metal-tt refuses must not cost the archive
                skipped = compile_batches(lib_dir, bases, work, part, arch, a.platform, osmin, tv, a.batch_size, pipes, a.jobs, compute_size=comp_size, bjobs=a.base_jobs, scratch_root=run_scratch, pool_dir=run_pool)
            else:
                stage_w = (run_scratch / 'single') if run_scratch is not None else work
                if run_scratch is not None:
                    out_need = max(256 << 20, (len(bases) + len(pipes)) * (48 << 10))
                    out_free = vol_space.free_bytes(dst.parent)
                    if out_free < out_need:
                        sys.exit(f'[RED] pso_offline: {out_free / 2**30:.1f} GB free on the volume of {dst.parent}, need about {out_need / 2**30:.1f} GB: free some space and run again')
                    stage_w.mkdir(parents=True, exist_ok=True)
                    stems = {lib for vl, _, fl, _ in bases for lib in (vl, fl)} | {lib for p in pipes for lib in pipe_libs(p)}
                    active_pool = materialize_library_pool(lib_dir, stems, run_pool) if stems else None
                else:
                    active_pool = None
                real = real_libraries(lib_dir, bases, stage_w, pipes, pool_dir=active_pool) if active_pool is not None else real_libraries(lib_dir, bases, stage_w, pipes)
                if str(real) != str(lib_dir): write_script(js, rebind_libraries(json.loads(js.read_bytes()), real))
                single_part = (stage_w / part.name) if run_scratch is not None else part
                single_tmp = (stage_w / 'tmp') if run_scratch is not None else None
                try:
                    if single_tmp is not None:
                        compile_archive(js, single_part, work, arch, a.platform, osmin, len(bases) + len(pipes), tmp_dir=single_tmp)
                    else:
                        compile_archive(js, single_part, work, arch, a.platform, osmin, len(bases) + len(pipes))
                finally:
                    clear_real_libraries(stage_w)
                    if single_tmp is not None:
                        shutil.rmtree(single_tmp, ignore_errors=True)
                if single_part != part:
                    _publish_file(single_part, part)
            os.replace(part, dst); left_out[arch] = sorted(skipped)
            if all((work / f'batches.{arch}' / name / f'refused.{arch}').is_file() for name in skipped):   # refusals only: kept by their own inputs, and named under the key
                kf.write_text(key + '\n' + ''.join(f'refused\t{name}\n' for name in sorted(skipped)))
            print(f'pso_offline: {arch}: {dst.stat().st_size / 2**20:.0f} MB in {time.time() - t1:.0f} s')
    with _SHARED_WRITES_LOCK:
        wrote_new = _SHARED_WRITES > writes_before
    if wrote_new and _shared_cache_allowed():
        shared_cache.prune_pso_batches()
    for f in out.glob('*.mtl4a'):   # architectures no longer asked for
        if f.stem not in archs: f.unlink()
    (out / 'prebuilt.tsv').write_text(st)
    rp = out / 'rest_pairs.tsv'
    if rest: rp.write_text(''.join(f'{v}\t{f}\n' for v, f in rest))
    else: rp.unlink(missing_ok=True)
    sp = out / 'standins.tsv'   # read by the host's probe: the stand-ins every archive holds (none left out of one by metal-tt); none without stand-ins or without an archive
    gone = {p for names in left_out.values() for n in names if n.startswith('s') for p in group_items(groups_of(bases, pipes, a.batch_size, comp_size), n)}
    held = [p for p in standins if p not in gone]
    if held and archs: sp.write_text(standin_rows(held))
    else: sp.unlink(missing_ok=True)
    # layout_rows: the prewarm lists' R rows, then those left out by reason (nonzero only); left_out: an architecture's groups metal-tt refused or that failed (task / mesh, layout)
    (out / 'archive.tsv').write_text(f'# the pipeline archive made offline (dm/gfx/tools/pso_offline.py); the host reads prebuilt.tsv, not this file\narch\t{" ".join(archs)}\n'
                                     f'platform\t{a.platform}\t{osmin}\ntoolchain\t{tv}\nbases\t{len(bases)}\nrest\t{len(rest)}\ncompute\t{len(computes)}\nmesh\t{len(meshes)}\nlayout\t{len(layouts)}\n'
                                     f'layout_rows\t{len(layout_rows)}' + ''.join(f'\t{k} {v}' for k, v in lleft.items() if v) + '\n'
                                     + (f'standin\t{len(standins)}' + ''.join(f'\t{k} {v}' for k, v in sleft.items() if v) + '\n' if layout_rows and not a.no_standins else '')
                                     + ''.join(f'left_out\t{arch}\t{" ".join(names)}\n' for arch, names in sorted(left_out.items()) if names))
    if a.prewarm_export and not a.script_only:
        prewarm_compile(a.prewarm_export, out, archs, a.platform, osmin, tv, work, lib_dir, a.batch_size, bjobs=a.base_jobs)
    return 0


if __name__ == '__main__':
    sys.exit(main())
