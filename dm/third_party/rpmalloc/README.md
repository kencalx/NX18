# rpmalloc v1.4.5

- Upstream: <https://github.com/mjansson/rpmalloc>
- Version: tag `1.4.5` (`rpmalloc.h`, `rpmalloc.c`, `LICENSE`), with local changes in `rpmalloc.h`.
- Local changes (`rpmalloc.h`):
  - On `TARGET_OS_IPHONE`, defaults `ENABLE_GLOBAL_CACHE=0`, `DEFAULT_SPAN_MAP_COUNT=16`, and `GLOBAL_CACHE_MULTIPLIER=1` to bound iOS jetsam footprint.
  - Gates `RPMALLOC_EXPORT` (`__attribute__((visibility("default")))`) behind `BUILD_DYNAMIC_LINK` so static archives (`librpmalloc.a`, `libnx18_ios_host.a`) keep symbols hidden.
- License: Public Domain or MIT (dual-licensed; see `LICENSE`).
- Used by: `dm/host/hle_uemalloc.c` (compiled with `-DDM_RPMALLOC=1 -DENABLE_OVERRIDE=0 -DENABLE_PRELOAD=0`) as the lock-free per-thread small/medium (`<= 28 KiB`, `<= 4 KiB` align) backing allocator for Unreal Engine's `FMallocBinned3` takeover on macOS and iOS, paired with `g_zone` for `>= 64 KiB` Wwise-aligned virtual spans.
