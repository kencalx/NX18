// Single authoritative cadence owner for 40 fps intermediate ProMotion cadence (pure C, shared by Mac / iOS; tested by test_w68).
// Arbitrates base target, hard 30 fps overrides (movie/thermal/LPM/hold30), FrameGen mutual exclusion (30->60 and 60->120),
// the heat ladder's 40 fps rung (HEAT_R3), and Bowser's VRR cadence requests under one authority so guest pacing, present pacing,
// and CAMetalDisplayLink.preferredFrameRateRange never conflict or leave stale constraints on recovery.
// Ships 40 fps only (3 ticks of 120 Hz); 48 fps (2.5 ticks of 120 Hz) is deferred and normalized to 40 fps when qualified.
#pragma once
#include <stdint.h>

enum {
    NVN_CAD_SRC_BASE    = 0,
    NVN_CAD_SRC_HARD30  = 1,
    NVN_CAD_SRC_FG_EXCL = 2,
    NVN_CAD_SRC_USER40  = 3,
    NVN_CAD_SRC_HEAT40  = 4,
    NVN_CAD_SRC_GOV40   = 5
};

typedef struct {
    int base_fps;        // 30, 60, 120, or 0
    int hard_30;         // movie 30, thermal serious/critical 30, LPM 30, hold30, engine hold 30, or user 30 target
    int fg_active;       // FrameGen actively pacing (30->60 or 60->120)
    int has_fstep;       // frame-step state page present (dm_fps_state != NULL)
    int fstep_120;       // FRAME_STEP_120 stub present (3 ticks of 1/120 s = 40 fps)
    int display_mode;    // DM_PRESENT_INTERVAL=display
    int user_40;         // explicit user 40 fps target (DM_FPS_TARGET=40 or DM_FPS_40)
    int heat_40;         // heat ladder HEAT_R3 40 fps request
    int gov_vrr_ok;      // gov_vrr_cadence_allowed() && !dm_movie_playing()
    uint32_t gov_raw_hz; // Bowser raw cadence request (dm_gov_cadence_target_hz(): 0, 40, or 48)
    int screen_120_ok;   // screen supports 120 Hz multiple with LPM off and link not pinned to 60 (or headless for fstep_120)
    int has_window;      // mtl_has_window()
} nvn_cadence_in;

typedef struct {
    int committed_fps;    // authoritative target fps (30, 40, 60, 120)
    int step_cap;         // frame-step cap (0 when !has_fstep && base_fps != 120, else 30/40/60/120)
    int display_link_hz;  // 40 ONLY for non-fstep VRR 40 fps on a 120 Hz screen (1 tick of 40 Hz); 0 for fstep_120 (3 ticks of 120 Hz) and all other states
    int refused_40_to_30; // 1 when fstep user_40 or heat_40 requested 40 on a screen that refused it -> fell back to 30
    int source;           // NVN_CAD_SRC_*
} nvn_cadence_out;

static inline nvn_cadence_out nvn_cadence_arbitrate(const nvn_cadence_in *in) {
    nvn_cadence_out out = {60, 0, 0, 0, NVN_CAD_SRC_BASE};
    if (!in) return out;

    // 48 fps (2.5 ticks of 120 Hz) is deferred: normalize intermediate Bowser requests strictly to 40 fps.
    const int gov_40 = in->gov_vrr_ok && (in->gov_raw_hz == 40u || in->gov_raw_hz == 48u);

    // 1. Hard 30 fps overrides always win over intermediate 40 fps rungs.
    if (in->hard_30 || in->base_fps == 30) {
        out.committed_fps = 30;
        out.step_cap = in->has_fstep ? 30 : 0;
        out.display_link_hz = 0;
        out.source = NVN_CAD_SRC_HARD30;
        return out;
    }

    // 2. High-refresh 120 fps mode keeps 120 fps (no intermediate 40 fps rung).
    if (in->base_fps == 120) {
        out.committed_fps = 120;
        out.step_cap = 120;
        out.display_link_hz = 0;
        out.source = NVN_CAD_SRC_BASE;
        return out;
    }

    // 3. Explicit mutual exclusion with FrameGen (30->60 and 60->120): never commit 40 fps while FrameGen paces.
    if (in->fg_active) {
        out.committed_fps = in->base_fps > 0 ? in->base_fps : 60;
        out.step_cap = in->has_fstep ? out.committed_fps : 0;
        out.display_link_hz = 0;
        out.source = NVN_CAD_SRC_FG_EXCL;
        return out;
    }

    // 4. Frame-stepped titles: pace 40 fps as 3 ticks of a 120 Hz link (display_link_hz stays 0 so link_sync uses mode 2 120 Hz).
    if (in->has_fstep) {
        const int wants_40 = in->user_40 || (in->fstep_120 && (in->heat_40 || gov_40));
        if (wants_40) {
            if (in->fstep_120 && in->screen_120_ok) {
                out.committed_fps = 40;
                out.step_cap = 40;
                out.display_link_hz = 0;
                out.source = in->user_40 ? NVN_CAD_SRC_USER40 : in->heat_40 ? NVN_CAD_SRC_HEAT40 : NVN_CAD_SRC_GOV40;
                return out;
            }
            if (in->user_40 || in->heat_40) {
                out.committed_fps = 30;
                out.step_cap = 30;
                out.display_link_hz = 0;
                out.refused_40_to_30 = 1;
                out.source = NVN_CAD_SRC_HARD30;
                return out;
            }
        }
        out.committed_fps = 60;
        out.step_cap = 60;
        out.display_link_hz = 0;
        out.source = NVN_CAD_SRC_BASE;
        return out;
    }

    // 5. Non-fstep 60 fps titles: pace 40 fps as 1 tick of a 40 Hz ProMotion display link (3 refreshes of 120 Hz).
    const int user_vrr_40 = in->user_40 && in->display_mode;
    const int heat_vrr_40 = in->heat_40 && in->display_mode;
    const int wants_vrr_40 = user_vrr_40 || gov_40 || heat_vrr_40;
    if (wants_vrr_40 && in->has_window && in->screen_120_ok) {
        out.committed_fps = 40;
        out.step_cap = 0;
        out.display_link_hz = 40;
        out.source = user_vrr_40 ? NVN_CAD_SRC_USER40 : heat_vrr_40 ? NVN_CAD_SRC_HEAT40 : NVN_CAD_SRC_GOV40;
        return out;
    }

    out.committed_fps = in->base_fps > 0 ? in->base_fps : 60;
    out.step_cap = 0;
    out.display_link_hz = 0;
    out.source = NVN_CAD_SRC_BASE;
    return out;
}
