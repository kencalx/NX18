// The empty-scissor check before a pass opens (draw_, DM_NVN_SC_ORIGIN): a scissor that starts at or before the target's origin on both axes is not given the target's size
// (rt_dims' texture lookup), since it is empty only by its own extent. Checked here over a grid of scissors and target sizes: wherever sc_pre_needs_dims says the size is not
// needed, the answer with the stand-in size (16384, the caller's) is the answer with the real one; and the control: for scissors that do need it the two differ somewhere.
// CPU only
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
int main(void) {
    static const int32_t pos[] = {INT32_MIN, -70000, -1281, -1280, -17, -1, 0, 1, 2, 15, 16, 17, 639, 640, 1279, 1280, 1281, 16383, 16384, 16385, 70000, INT32_MAX};
    static const int32_t ext[] = {INT32_MIN, -5, -1, 0, 1, 2, 16, 17, 640, 1279, 1280, 1281, 2560, 16384, 16385, 70000, INT32_MAX};
    static const long dim[] = {1, 2, 16, 17, 320, 640, 1280, 2560, 16384};
    enum { NP = sizeof pos / sizeof *pos, NE = sizeof ext / sizeof *ext, ND = sizeof dim / sizeof *dim };
    unsigned long n = 0, skipped = 0, bad = 0, differ = 0, empty = 0;
    for (int a = 0; a < NP; a++) for (int b = 0; b < NP; b++) for (int c = 0; c < NE; c++) for (int d = 0; d < NE; d++) {
        p_scissor sc = {pos[a], pos[b], ext[c], ext[d]}; int need = sc_pre_needs_dims(&sc), stand = sc_pre_empty(&sc, 16384, 16384);
        for (int i = 0; i < ND; i++) for (int j = 0; j < ND; j++) { int real = sc_pre_empty(&sc, dim[i], dim[j]); n++; empty += real;
            if (!need) { skipped++; bad += real != stand; } else differ += real != stand; }
    }
    printf("t_sc_origin: %lu scissor and target pairs, %lu empty; %lu answered without the target's size, %lu of them wrong; %lu of the others differ from the stand-in size's answer (control)\n", n, empty, skipped, bad, differ);
    // rt_dims_pre (draw_'s caller of rt_dims): a scissor at the origin is answered with the stand-in size and no lookup; any other goes to rt_dims; =0 sends every one there
    int pre_bad = 0; uint64_t c0 = g_stat_sc_origin[0], c1 = g_stat_sc_origin[1]; NSUInteger tw = 0, th = 0;
    R.sc = (p_scissor){0, 0, 1280, 720}; rt_dims_pre(&tw, &th); pre_bad |= tw != 16384 || th != 16384 || g_stat_sc_origin[0] != c0 + 1 || g_stat_sc_origin[1] != c1;
    R.sc = (p_scissor){-8, -8, 64, 64}; rt_dims_pre(&tw, &th); pre_bad |= g_stat_sc_origin[0] != c0 + 2 || g_stat_sc_origin[1] != c1;
    R.sc = (p_scissor){16, 0, 64, 64}; rt_dims_pre(&tw, &th); pre_bad |= g_stat_sc_origin[0] != c0 + 2 || g_stat_sc_origin[1] != c1 + 1;
    R.sc = (p_scissor){0, 1, 64, 64}; rt_dims_pre(&tw, &th); pre_bad |= g_stat_sc_origin[0] != c0 + 2 || g_stat_sc_origin[1] != c1 + 2;
    printf("t_sc_origin: rt_dims_pre %s\n", pre_bad ? "took the wrong path" : "answers origin scissors alone and looks the others up");
    int failed = bad != 0 || skipped == 0 || differ == 0 || empty == 0 || empty == n || pre_bad;
    printf("t_sc_origin: %s\n", failed ? "FAILED" : "ok"); return failed;
}
