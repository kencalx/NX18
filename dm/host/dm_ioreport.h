// Sudoless Apple Silicon Energy Model telemetry via libIOReport.dylib (macOS only; no-op on iOS).
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int32_t  available;
    uint32_t cpu_mw;
    uint32_t gpu_mw;
    uint32_t ane_mw;
    uint32_t dram_mw;
    uint32_t pkg_mw;
    uint64_t updated_ns;
    float    soc_temp_c;
    float    max_temp_c;
} dm_ioreport_sample_t;

void dm_ioreport_start(void);
void dm_ioreport_stop(void);
int  dm_ioreport_read(dm_ioreport_sample_t *out);

#ifdef __cplusplus
}
#endif
