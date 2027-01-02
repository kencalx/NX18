// Dedicated Apple Neural Engine (ANE) runtime interface for NX 18 (CoreML MLComputeUnitsCPUAndNeuralEngine).
// All symbols are declared weak so legacy standalone unit tests that compile nvn_mtl.m without linking nvn_ane.m
// link cleanly and safely observe nvn_ane_available == NULL.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *rel_path;
    const unsigned char *data;
    unsigned int len;
} nvn_ane_file_t;

typedef struct nvn_ane_model nvn_ane_model_t;

int nvn_ane_available(void) __attribute__((weak));

nvn_ane_model_t *nvn_ane_load_mlmodelc(const char *tag,
                                       const char *hash,
                                       const nvn_ane_file_t *files,
                                       unsigned int nfiles) __attribute__((weak));

nvn_ane_model_t *nvn_ane_compile_ndve(const void *nvn_w_0x3c320,
                                      size_t len,
                                      int *out_cache_hit) __attribute__((weak));

nvn_ane_model_t *nvn_ane_compile_artcnn_luma(int *out_cache_hit) __attribute__((weak));

int nvn_ane_eval_f16(nvn_ane_model_t *m,
                     const void *in_f16,
                     const int in_shape[4],
                     void *out_f16,
                     const int out_shape[4]) __attribute__((weak));

int nvn_ane_eval_f16_zero_copy(nvn_ane_model_t *m,
                               const void *in_f16,
                               const int in_shape[4],
                               void *out_f16,
                               const int out_shape[4],
                               int *out_was_zc) __attribute__((weak));

int nvn_ane_eval_f16_aligned(nvn_ane_model_t *m,
                             const void *in_f16,
                             const int in_shape[4],
                             void *out_f16,
                             const int out_shape[4],
                             size_t out_backing_bytes) __attribute__((weak));

int nvn_ane_eval_f16_strided(nvn_ane_model_t *m,
                             const void *in_f16,
                             const uint32_t in_shape[4],
                             uint32_t in_row_stride,
                             void *out_f16,
                             const uint32_t out_shape[4],
                             uint32_t out_row_stride,
                             size_t out_backing_bytes,
                             int *out_zero_copy) __attribute__((weak));

void nvn_ane_clear_cache(nvn_ane_model_t *m) __attribute__((weak));

void nvn_ane_get_stats(const nvn_ane_model_t *m,
                       uint64_t *evals,
                       uint64_t *in_zc,
                       uint64_t *out_zc) __attribute__((weak));

void nvn_ane_free(nvn_ane_model_t *m) __attribute__((weak));

#ifdef __cplusplus
}
#endif
