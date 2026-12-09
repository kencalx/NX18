// dm_copy_big: the host's large CPU copies (64 KB and more) through the SME unit in streaming-SVE mode where the CPU has SME2 (the A20, the M4), memcpy elsewhere (M1, M2,
// M3) and below 64 KB (dm_copy.c). memmove semantics: overlapping ranges are copied by memmove. Switch: DM_SSVE_COPY=1 enables streaming (off by default: memcpy everywhere).
// site: which caller, for the big-copy line of the power tick (hle_nvn.c power_line, dm_copy_big_text).
#pragma once
#include <stddef.h>
enum { DMC_SPARSE,     // a sparse pool's texture gathered from its page table (hle_nvn.c nvn_sparse_copy), runs of consecutive physical pages; a placement
                       // sparse texture's 64 KB tile (nvn_mtl.m)
       DMC_LINEAR,     // a linear texture's rows into the upload staging buffer (nvn_mtl.m pkg_upload_'s CPU path)
       DMC_POOL,       // a texture pool table copied for its next version (nvn_mtl.m pool_patch_take)
       DMC_VBUF,       // a vertex stream not 4-byte aligned copied into the arena (nvn_mtl.m vbuf_unaligned)
       DMC_CAPTURE,    // DM_NVN_CAPTURE's new pool regions (nvn_capture.inc cap_reg_write)
       DMC_OTHER,      // tests
       DMC_N };
#define DMC_MIN (64u << 10)   // below this, memcpy: the switch in and out (10-16 ns) and the page touches do not pay
void dm_copy_big(void *dst, const void *src, size_t n, int site);
int dm_copy_ssve(void);   // 1 when copies of DMC_MIN or more go through the SME unit (SME2 present, DM_SSVE_COPY not 0); read once
// The copies since the last call, one part per site that copied (calls, MB, ms, MB streamed), into out; 0 (out empty) when nothing was copied
int dm_copy_big_text(char *out, size_t n);
// Tests: -1 as the CPU and DM_SSVE_COPY decide (the default), 0 memcpy only, 1 streaming whenever the CPU can
void dm_copy_big_force(int mode);
