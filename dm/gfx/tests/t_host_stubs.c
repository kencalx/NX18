// What the tests that link (or #include) hle_nvn.c and hle_bigstack.c without the host need of it: weak definitions, so a test that defines its own keeps it. Every such test links this file, so a new host symbol is stubbed here once
#include <stdbool.h>
#include <stdint.h>
__attribute__((weak)) uint64_t g_t0_ns;   // process start time (host main.c), read by hle_nvn's per-frame timing
__attribute__((weak)) _Atomic uint64_t dm_present_ns;   // when the last present was made, for DM_HITCH_DUMP (hle_thread.c)
__attribute__((weak)) _Atomic uint64_t dm_present_done_ns;   // when the last present completed on the GPU, for the freeze detector (stall.c)
__attribute__((weak)) int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }   // no guest address space (hle_bigstack.c)
int g_shape_w, g_shape_h; void front_picture_shape(int w, int h) { g_shape_w = w; g_shape_h = h; }   // the shape the present reports to the front end (t_present_crop reads it)
int g_size_w, g_size_h; void front_picture_size(int w, int h) { g_size_w = w; g_size_h = h; }   // and the render size it reports for the front end's drawable (t_present_crop)
__attribute__((weak)) void dm_vi_layer_crop(int c[4]) { c[0] = c[1] = c[2] = c[3] = 0; }   // no vi layer crop (hle_vi.c), read by hle_nvn's present
__attribute__((weak)) void dm_device_share(const void *p, uint64_t size, int share) { (void)p; (void)size; (void)share; }   // no SVC layer (hle_svc.c), told of each memory pool's storage by hle_nvn
__attribute__((weak)) void dm_vi_frame_queued(uint64_t frame) { (void)frame; }   // no vi layer frame history (hle_vi.c), told of each present by hle_nvn
__attribute__((weak)) void dm_vi_frame_ticket(uint64_t frame, uint64_t ticket) { (void)frame; (void)ticket; }   // and of its present queue ticket by the NVN queue worker (nvn_queue.inc)
uint64_t now_ns(void);
__attribute__((weak)) uint64_t now_cont_ns(void) { return now_ns(); }   // the clock that counts the device's sleep (hle_os.c): a test's own now_ns, so a test clock drives the heat hold's timers too (t_thermal has its own)
__attribute__((weak)) int dm_sdk_modules(void *out, int max) { (void)out; (void)max; return 0; }   // no SDK module list (loader.c), read by hle_os.c in t_counter_clock
__attribute__((weak)) bool dm_replay_clip_want_frame(uint64_t now_ns) { (void)now_ns; return false; }   // no replay clip ring in standalone gfx tests
__attribute__((weak)) bool dm_replay_clip_acquire_metal_target(void *mtl_device, int width, int height, uint64_t now_ns, void **out_mtl_tex, void **out_ticket) {
    (void)mtl_device; (void)width; (void)height; (void)now_ns;
    if (out_mtl_tex) *out_mtl_tex = 0;
    if (out_ticket) *out_ticket = 0;
    return false;
}
__attribute__((weak)) void dm_replay_clip_submit_metal_target(void *ticket, bool gpu_ok) { (void)ticket; (void)gpu_ok; }
