// Mac: raw HID gamepads that GameController does not list (pad_hid.h, GitHub issue #637), read on the main run loop alongside front_mac.m's GameController players.
// Each device takes a player slot at its first button press (front_mac.m hidpad_first_press: a keyboard receiver that declares a GamePad collection never presses one, GitHub
// issue #1657); front_mac.m defines the slot side (hidpad_attach / hidpad_detach / hidpad_read / hidpad_motion).
// Skipped, so no controller is read twice: GameController's synthetic devices, and a device GameController lists itself. +[GCController supportsHIDDevice:] is only a hint for
// that: it answers YES for the 8BitDo Ultimate 2C (2dc8:301b), which GameController then never lists (GitHub issue #965). So a device it says YES for waits HIDPAD_GC_WAIT
// seconds for a GCController of its name; without one it is read as HID, and given back if that GCController connects later. Microsoft's, Sony's and Nintendo's pads
// (hidpad_gc_native) are trusted without the wait: GameController supports them itself, under names that need not be their HID product strings. DM_HID_PADS=0 turns this off.
// Identical pads (GitHub issue #1218): GameController can list fewer pads of one model than IOKit has; two Switch Pro Controllers over USB are listed as one (their USB serial
// numbers match, which may be why; over Bluetooth both are listed). So a device GameController reads is kept, unread, in g_hidpads_gc, to count each model's pads. When IOKit
// has at least two pads of a model and more than GameController lists, after HIDPAD_TWIN_WAIT for a pad not listed yet (pad_dupes_want), every pad of that model is read here,
// a player each, by USB location (twins): a Pro Controller from its report 0x30 (pad_pro.h, pro_motion), with its gyro and its own stick calibration, any other model from
// its HID elements. GameController gives a controller no HID identity, so front_mac.m leaves GameController's controllers of that model unread (hidpad_gc_unread) rather than
// read a pad twice. When GameController lists them all again, they go back to it. A model is matched to GameController's controllers by its name (vendorName is the HID product
// string), a Pro Controller by its product category; the other pads of Microsoft, Sony and Nintendo cannot be matched by name, so they are never read this way.
// Such pads have no rumble or player lights, and Home does not quit from them. DM_PAD_IDENTICAL=0 turns this part off.
// Only entries with a pad behind them are counted (hidpad_live): a Pro Controller's while it sends report 0x30 (pro_live), another model's once it has sent any input
// report. After a long Bluetooth disconnect IOKit kept a second entry of one Pro Controller, at USB location 0, that sends nothing and whose output fails with
// MACH_SEND_INVALID_DEST; counted, it made one pad two and both players (GitHub issue #2237).
#pragma once
#import <IOKit/hid/IOHIDManager.h>
#import <GameController/GameController.h>
#import <GameController/GCSyntheticDeviceKeys.h>
#include "pad_hid.h"
#include "pad_pro.h"
#include "motion_pro.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct hid_pad {
    IOHIDDeviceRef hid; pad_hid st; char name[64]; int vid, pid, gc_hint; struct hid_pad *next;
    int silent_pro, observing, check_pending;   // observe a physical Switch Pro Controller while GC owns it; silent_pro: switched here after its unique GC profile stayed silent
    CFTypeRef silent_profile;  // retained while silent_pro owns the pad: the silent GCController replaced by this HID device
    uint64_t obs_buttons;      // last report 0x30 gameplay buttons while observing a Pro Controller (pad_pro_buttons)
    int twin, twin_want;   // twin: read here although GameController lists its model; twin_want: hidpad_twins_eval's choice for it
    uint64_t heard; int streams, shown;   // heard: its last input report; streams: it sends a Pro Controller's 0x30 (hidpad_live); shown: 1 / 2 logged as not counted / counted
    pad_pro pro; uint64_t pro_m; int32_t pro_s[4]; pro_motion motion; uint8_t pro_counter; int pro_logged;   // a twin or silent-GC Pro Controller, from its report 0x30, not from st
    int kp20;   // a Betop Kunpeng 20 in NS mode over USB (pad_hid_kp20): GameController reads it with dead sticks, so its sticks come from its 0x30 (pro, pro_s; hidpad_kp20_pair)
    uint8_t report[512];   // its report buffer
} hid_pad;
static IOHIDManagerRef g_hidpad_manager;
static hid_pad *g_hidpads, *g_hidpads_waiting;   // waiting: GameController says it lists the device (gc_hint); read as HID if it has not after HIDPAD_GC_WAIT
static hid_pad *g_hidpads_gc;                    // GameController reads them: kept, unread, to count identical pads
static NSHashTable *g_gc_events;                 // GCControllers that have delivered at least one event (weak references)
#define HIDPAD_GC_WAIT 2.0
#define HIDPAD_TWIN_WAIT 3.0
static int g_hidpad_log, g_hidpad_motion = 1, g_twins_off, g_twins_due, g_twins_waiting;
static void hidpad_attach(hid_pad *d);
static void hidpad_detach(hid_pad *d);
static void hidpad_read(hid_pad *d);
static void hidpad_motion(hid_pad *d, const pro_motion_sample *s, int n);   // a twin or silent-GC Pro Controller's gyro
static void hidpad_models_changed(void);   // the pads of a model changed: front_mac.m runs hidpad_twins_eval / _release / _take again
static void hidpad_kp20_moved(void);       // the paired Kunpeng 20's sticks moved: front_mac.m reads its GameController controller again (GameController sends no stick change)
static int hidpad_can_compare(void);       // front_mac.m: window focused / pad input active, so a silent GC profile comparison is valid
static uint64_t hidpad_entry(IOHIDDeviceRef hid);
static const char *hidpad_transport(const hid_pad *d);
static void hidpad_pro_cal_ask(hid_pad *d, int tries);
static void hidpad_compare_pro(hid_pad *d);
static hid_pad *g_kp20_pad; static GCController *g_kp20_gc;   // hidpad_kp20_pair's pair, or none

static int hidpad_is_pro(const hid_pad *d) { return d->vid == 0x057e && d->pid == 0x2009; }
// A Switch Pro Controller currently read here from its report 0x30: either an identical pad (twin) or one whose GameController profile stayed silent (silent_pro)
static int hidpad_pro_active(const hid_pad *d) { return (d->twin || d->silent_pro) && hidpad_is_pro(d); }
static void hidpad_value(void *ctx, IOReturn result, void *sender, IOHIDValueRef v) {
    (void)sender;
    hid_pad *d = ctx; if (result != kIOReturnSuccess) return;
    IOHIDElementRef e = IOHIDValueGetElement(v);
    uint32_t page = IOHIDElementGetUsagePage(e), usage = IOHIDElementGetUsage(e);
    CFIndex x = IOHIDValueGetIntegerValue(v), min = IOHIDElementGetLogicalMin(e), max = IOHIDElementGetLogicalMax(e);
    if (page == kHIDPage_Button && usage >= 1 && usage <= 32) {
        uint32_t bit = 1u << (usage - 1), was = d->st.buttons & bit;
        d->st.buttons = x ? d->st.buttons | bit : d->st.buttons & ~bit;
        if (g_hidpad_log && x && !was) LOG("[hid] %s: button usage %u", d->name, usage);
    } else if (page == kHIDPage_GenericDesktop && usage == kHIDUsage_GD_Hatswitch) {
        d->st.hat = pad_hid_hat(x, min, max);
    } else {
        int a = pad_hid_axis_of(page, usage); if (a < 0) return;
        a = pad_hid_axis_for(d->st.layout, a);
        d->st.axis[a] = pad_hid_norm(x, min, max);
    }
    hidpad_read(d);
}
static long hidpad_location(const hid_pad *d) { return [(__bridge NSNumber *)IOHIDDeviceGetProperty(d->hid, CFSTR(kIOHIDLocationIDKey)) longValue]; }
// Whether a pad is behind the entry, so that it counts as one of its model (hidpad_model_count)
static int hidpad_live(const hid_pad *d, uint64_t now) { return d->streams ? pro_live(d->heard, now) : d->heard != 0; }
static int g_hidpad_recount;
static void hidpad_recount(void) {   // pads_changed once this report is handled: it registers callbacks on the device the report came from
    if (g_hidpad_recount) return;
    g_hidpad_recount = 1;
    dispatch_async(dispatch_get_main_queue(), ^{ g_hidpad_recount = 0; hidpad_models_changed(); });
}
static void hidpad_heard(hid_pad *d, uint8_t id) {
    uint64_t now = now_ns(); int was = hidpad_live(d, now);
    if (hidpad_is_pro(d) && id == 0x30) d->streams = 1;
    d->heard = now;
    if (was) return;
    hidpad_recount();   // it counts from now on
    if (hidpad_is_pro(d)) return;
    IOHIDDeviceRef hid = d->hid;   // another model counts for good after one report: its reports are not needed any more
    dispatch_async(dispatch_get_main_queue(), ^{
        for (int pass = 0; pass < 2; pass++) for (hid_pad *o = pass ? g_hidpads : g_hidpads_gc; o; o = o->next)
            if (o->hid == hid && o->heard) IOHIDDeviceRegisterInputReportCallback(hid, o->report, sizeof o->report, NULL, NULL);
    });
}
// Its input reports: each stamps heard (hidpad_listen); a twin Pro Controller's are read: 0x30 its buttons, sticks and gyro, 0x21 the answer to its stick calibration read
// (hidpad_pro_cal_ask)
static void hidpad_report(void *ctx, IOReturn result, void *sender, IOHIDReportType type, uint32_t report_id, uint8_t *r, CFIndex len) {
    (void)sender; (void)report_id;
    hid_pad *d = ctx;
    if (result != kIOReturnSuccess || type != kIOHIDReportTypeInput || len < 1) return;
    hidpad_heard(d, r[0]);
    // A physical Switch Pro Controller whose GameController profile stays silent (macOS 27.3, upstream 0c6afb0e56 / issue #4203):
    // compare only on gameplay buttons from report 0x30 (pad_pro_buttons excludes Home, Capture and the USB charging-grip bit).
    if (d->observing && hidpad_is_pro(d) && r[0] == 0x30 && len >= 12) {
        uint64_t b = pad_pro_buttons(r);
        if (b & ~d->obs_buttons) hidpad_compare_pro(d);
        d->obs_buttons = b;
    }
    if (!hidpad_pro_active(d) && d->kp20) {   // GameController reads its buttons; its sticks from here, when paired (no calibration asked: GameController's device, so its sticks measure themselves)
        int32_t was[4]; memcpy(was, d->pro_s, sizeof was); uint64_t m;
        if (pad_pro_decode(&d->pro, r, (size_t)len, &m, d->pro_s) && d == g_kp20_pad && memcmp(was, d->pro_s, sizeof was)) hidpad_kp20_moved();
        return;
    }
    if (!hidpad_pro_active(d)) return;
    if (r[0] == 0x21) {
        int set = pad_pro_spi_reply(&d->pro, r, (size_t)len);
        for (int k = 0; k < 2; k++) if (set >> k & 1)
            LOG("[hid] Pro Controller at USB location 0x%lx: %s stick, %s calibration: rest %d %d, reach %d-%d %d-%d", hidpad_location(d), k ? "right" : "left", d->pro.cal[k] == 2 ? "user" : "factory",
                d->pro.rest[2 * k], d->pro.rest[2 * k + 1], d->pro.reach[2 * k][0], d->pro.reach[2 * k][1], d->pro.reach[2 * k + 1][0], d->pro.reach[2 * k + 1][1]);
        return;
    }
    if (!pad_pro_decode(&d->pro, r, (size_t)len, &d->pro_m, d->pro_s)) return;
    if (!d->pro_logged) { d->pro_logged = 1; LOG("[hid] Pro Controller at USB location 0x%lx: first report, sticks at rest %d %d, %d %d", hidpad_location(d), d->pro.rest[0], d->pro.rest[1], d->pro.rest[2], d->pro.rest[3]); }
    hidpad_read(d);
    if (!g_hidpad_motion) return;
    pro_motion_sample s[3]; int n = pro_motion_decode(&d->motion, r, (size_t)len, now_ns(), s);
    if (n) hidpad_motion(d, s, n);
}
static hid_pad *hidpad_unlink(hid_pad **list, IOHIDDeviceRef hid) {
    while (*list && (*list)->hid != hid) list = &(*list)->next;
    hid_pad *d = *list; if (d) *list = d->next; return d;
}
// Whether GameController lists a controller of this name (its vendorName is the HID product string). A second pad of the same model counts as listed with the first
static int hidpad_gc_listed(const char *name) { for (GCController *c in GCController.controllers) if (c.vendorName && !strcmp(c.vendorName.UTF8String, name)) return 1; return 0; }
// The vendors whose pads GameController supports itself (Xbox, PlayStation, Switch controllers). The name match cannot vouch for them: a DualShock 4's HID product string is
// "Wireless Controller", and combined Joy-Cons are one GCController for two HID devices, so each would also be read as HID after the wait and take a player of its own
static int hidpad_gc_native(int vid) { return vid == 0x045e || vid == 0x054c || vid == 0x057e; }
static int hidpad_twin_able(const hid_pad *d) { return hidpad_is_pro(d) || !hidpad_gc_native(d->vid); }
// Its reading stops: no callback is left with it
static void hidpad_stop(hid_pad *d) {
    IOHIDDeviceRegisterInputValueCallback(d->hid, NULL, NULL);
    IOHIDDeviceRegisterInputReportCallback(d->hid, d->report, sizeof d->report, NULL, NULL);
}
// Its reports stamp heard while it may still be counted as one of its model: always for a Pro Controller (its 0x30 says it is there), another model until its first
static void hidpad_listen(hid_pad *d) {
    if (d->kp20 || (!g_twins_off && hidpad_twin_able(d) && (hidpad_is_pro(d) || !d->heard))) IOHIDDeviceRegisterInputReportCallback(d->hid, d->report, sizeof d->report, hidpad_report, d);
}
static void hidpad_drop(hid_pad *d) {
    hidpad_stop(d);
    if (d->silent_profile) { CFRelease(d->silent_profile); d->silent_profile = NULL; }
    CFRelease(d->hid); free(d);
}
static void hidpad_observe_pro(hid_pad *d);
static void hidpad_keep_gc(hid_pad *d) {
    hidpad_stop(d);
    if (d->silent_profile) { CFRelease(d->silent_profile); d->silent_profile = NULL; }
    d->silent_pro = d->observing = d->check_pending = 0; d->obs_buttons = 0;
    d->twin = d->twin_want = 0; d->next = g_hidpads_gc; g_hidpads_gc = d; hidpad_listen(d);
    hidpad_observe_pro(d);
}
// Switch a silent physical Switch Pro Controller onto report 0x30 (buttons, calibrated sticks, gyro), matching the twin Pro path without setting d->twin.
static void hidpad_use_pro(hid_pad *d) {
    d->pro = (pad_pro){0}; d->pro_m = 0; memset(d->pro_s, 0, sizeof d->pro_s); d->motion = (pro_motion){0}; d->pro_logged = 0;
    d->next = g_hidpads; g_hidpads = d;
    IOHIDDeviceRegisterInputValueCallback(d->hid, NULL, NULL);
    IOHIDDeviceRegisterInputReportCallback(d->hid, d->report, sizeof d->report, hidpad_report, d);
    hidpad_attach(d);
    hidpad_pro_cal_ask(d, 3);
}
static int hidpad_gc_is_pro(GCController *c) {
    return c.extendedGamepad && [c.productCategory isEqualToString:@"Switch Pro Controller"];
}
// Only compare a real gameplay button press with exactly one live physical Pro Controller and one Switch Pro GCController profile.
static GCController *hidpad_unique_pro_gc(hid_pad *d) {
    if (!hidpad_is_pro(d)) return nil;
    uint64_t now = now_ns();
    for (int pass = 0; pass < 3; pass++)
        for (hid_pad *o = pass == 0 ? g_hidpads_gc : pass == 1 ? g_hidpads : g_hidpads_waiting; o; o = o->next)
            if (o != d && hidpad_is_pro(o) && hidpad_live(o, now)) return nil;
    GCController *match = nil;
    for (GCController *c in GCController.controllers) if (hidpad_gc_is_pro(c)) {
        if (match) return nil;
        match = c;
    }
    return match;
}
static void hidpad_unobserve(hid_pad *d) {
    if (!d->observing) return;
    d->observing = 0; d->check_pending = 0; d->obs_buttons = 0;
    // Keep report listening when twin detection or kp20 needs it; otherwise unregister.
    if (g_twins_off && !d->kp20) IOHIDDeviceRegisterInputReportCallback(d->hid, d->report, sizeof d->report, NULL, NULL);
}
static void hidpad_observe_pro(hid_pad *d) {
    if (!hidpad_is_pro(d) || d->twin || d->silent_pro || d->observing) return;
    GCController *c = hidpad_unique_pro_gc(d);
    if (c && g_gc_events && [g_gc_events containsObject:c]) return;
    d->observing = 1; d->obs_buttons = 0;
    IOHIDDeviceRegisterInputReportCallback(d->hid, d->report, sizeof d->report, hidpad_report, d);
}
static void hidpad_gc_event(GCController *c) {
    if (!c) return;
    if (!g_gc_events) g_gc_events = [NSHashTable weakObjectsHashTable];
    [g_gc_events addObject:c];
    for (hid_pad *d = g_hidpads_gc; d; d = d->next)
        if (d->observing && hidpad_unique_pro_gc(d) == c) hidpad_unobserve(d);
}
static void hidpad_gc_disconnected(GCController *c) {
    if (!c) return;
    if (g_gc_events) [g_gc_events removeObject:c];
    for (hid_pad **link = &g_hidpads; *link;) {
        hid_pad *d = *link;
        if (!d->silent_pro || d->silent_profile != (__bridge CFTypeRef)c) { link = &d->next; continue; }
        *link = d->next; hidpad_detach(d); hidpad_keep_gc(d);
    }
}
static void hidpad_compare_pro(hid_pad *d) {
    if (d->check_pending || !hidpad_can_compare()) return;
    GCController *c0 = hidpad_unique_pro_gc(d);
    if (!c0) return;
    if (g_gc_events && [g_gc_events containsObject:c0]) { hidpad_unobserve(d); return; }
    d->check_pending = 1;
    IOHIDDeviceRef hid = d->hid;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        hid_pad *w = g_hidpads_gc;
        while (w && w->hid != hid) w = w->next;
        if (!w || !w->observing) return;
        w->check_pending = 0;
        if (!hidpad_can_compare()) return;
        GCController *c = hidpad_unique_pro_gc(w);
        if (!c) return;
        if (g_gc_events && [g_gc_events containsObject:c]) { hidpad_unobserve(w); return; }
        w->silent_profile = CFBridgingRetain(c);
        w->observing = 0; w->obs_buttons = 0; w->silent_pro = 1;
        LOG("[hid] '%s' (%04x:%04x) at USB location 0x%lx, %s, registry entry 0x%llx: raw report 0x30 button input while GameController was silent; switching to report 0x30",
            w->name, w->vid, w->pid, hidpad_location(w), hidpad_transport(w), (unsigned long long)hidpad_entry(w->hid));
        hidpad_models_changed();   // release the GC player slot before HID takes it
        if (hidpad_unlink(&g_hidpads_gc, w->hid)) hidpad_use_pro(w);
    });
}
static void hidpad_use(hid_pad *d) {
    d->next = g_hidpads; g_hidpads = d;
    IOHIDDeviceRegisterInputValueCallback(d->hid, hidpad_value, d);
    hidpad_attach(d);
    // HID has no standard button numbering: the default map is 8BitDo's, so another vendor's pad may have its buttons in other places
    if (d->st.layout == PAD_HID_X360)
        LOG("controller '%s' (HID, %04x:%04x): Xbox 360 layout (Z / Rz triggers, Rx / Ry right stick)", d->name, d->vid, d->pid);
    else if (d->vid != PAD_HID_DEFAULT_VENDOR && !getenv("DM_HID_MAP"))
        LOG("controller '%s' (HID, %04x:%04x): buttons use 8BitDo's numbering; if they are in the wrong places, DM_HID_LOG=1 logs each button's number for a DM_HID_MAP", d->name, d->vid, d->pid);
}
// The device's I/O Registry entry: IOHIDManager hands one device over once per matching dictionary it meets (a Pro Controller meets both the GamePad usage
// and its vendor / product one), each time as a new IOHIDDeviceRef, so a pad is known by its entry, not by its reference
static uint64_t hidpad_entry(IOHIDDeviceRef hid) { uint64_t id = 0; IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(hid), &id); return id; }
static int hidpad_known(const hid_pad *list, IOHIDDeviceRef hid, uint64_t entry) {
    for (const hid_pad *d = list; d; d = d->next) if (d->hid == hid || (entry && hidpad_entry(d->hid) == entry)) return 1;
    return 0;
}
static void hidpad_found(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef hid) {
    (void)ctx; (void)sender;
    if (result != kIOReturnSuccess || IOHIDDeviceGetProperty(hid, CFSTR(kIOHIDGCSyntheticDeviceKey)) == kCFBooleanTrue) return;
    uint64_t entry = hidpad_entry(hid);
    if (hidpad_known(g_hidpads, hid, entry) || hidpad_known(g_hidpads_waiting, hid, entry) || hidpad_known(g_hidpads_gc, hid, entry)) return;
    hid_pad *d = calloc(1, sizeof *d); if (!d) { LOG("[RED] HID gamepad: cannot allocate device state"); return; }
    NSString *name = (__bridge NSString *)IOHIDDeviceGetProperty(hid, CFSTR(kIOHIDProductKey));
    snprintf(d->name, sizeof d->name, "%s", name.UTF8String ?: "HID gamepad");
    d->vid = [(__bridge NSNumber *)IOHIDDeviceGetProperty(hid, CFSTR(kIOHIDVendorIDKey)) intValue];
    d->pid = [(__bridge NSNumber *)IOHIDDeviceGetProperty(hid, CFSTR(kIOHIDProductIDKey)) intValue];
    NSString *transport = (__bridge NSString *)IOHIDDeviceGetProperty(hid, CFSTR(kIOHIDTransportKey));
    d->kp20 = pad_hid_kp20(d->vid, d->pid, [transport isKindOfClass:NSString.class] ? transport.UTF8String : NULL, d->name);
    NSArray *els = CFBridgingRelease(IOHIDDeviceCopyMatchingElements(hid, NULL, kIOHIDOptionsTypeNone));
    uint8_t has[PH_AXES] = {0};
    for (id o in els) { IOHIDElementRef e = (__bridge IOHIDElementRef)o; int a = pad_hid_axis_of(IOHIDElementGetUsagePage(e), IOHIDElementGetUsage(e)); if (a >= 0) has[a] = 1; }
    enum pad_hid_layout layout = pad_hid_layout_for(d->vid, d->pid, has);
    pad_hid_init(&d->st, getenv("DM_HID_MAP"), layout);
    for (int a = 0; a < PH_AXES; a++) if (has[a]) d->st.has[pad_hid_axis_for(layout, a)] = 1;
    d->hid = (IOHIDDeviceRef)CFRetain(hid);
    d->gc_hint = [GCController supportsHIDDevice:hid];   // once per device: the call is not cheap
    if (!d->gc_hint) { hidpad_use(d); return; }
    if (hidpad_gc_native(d->vid) || hidpad_gc_listed(d->name)) { hidpad_keep_gc(d); hidpad_models_changed(); return; }   // front_mac.m reads it through its GCController
    d->next = g_hidpads_waiting; g_hidpads_waiting = d;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(HIDPAD_GC_WAIT * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        hid_pad *w = hidpad_unlink(&g_hidpads_waiting, hid); if (!w) return;   // removed meanwhile
        if (hidpad_gc_listed(w->name)) { hidpad_keep_gc(w); hidpad_models_changed(); return; }
        LOG("controller '%s' (HID, %04x:%04x): GameController says it lists it but has not after %g s, so it is read as HID", w->name, w->vid, w->pid, HIDPAD_GC_WAIT);
        hidpad_use(w);
    });
}
static void hidpad_removed(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef hid) {
    (void)ctx; (void)result; (void)sender;
    hid_pad *d = hidpad_unlink(&g_hidpads, hid); int counted = d && (d->twin || d->silent_pro);
    if (d) hidpad_detach(d); else d = hidpad_unlink(&g_hidpads_waiting, hid);
    if (!d && (d = hidpad_unlink(&g_hidpads_gc, hid))) counted = 1;
    if (d && d == g_kp20_pad) { g_kp20_pad = NULL; g_kp20_gc = nil; }   // until pads_changed pairs again
    if (d) hidpad_drop(d);
    if (counted) hidpad_models_changed();   // one pad fewer of its model
}
// A GCController connected (front_mac.m, before its pads_changed): a HID pad of its name that GameController had only promised is read through it from now on.
// ponytail: matched by name, so two pads of one model that both fell back to HID are both given back when GameController lists one; a per-device link would need an API
// GameController does not give. Twins stay: hidpad_twins_eval decides for them
static void hidpad_gc_connected(GCController *c) {
    if (!c.extendedGamepad) return;
    const char *name = c.vendorName.UTF8String;
    for (hid_pad **link = &g_hidpads; *link;) {
        hid_pad *d = *link;
        if (d->silent_pro && d->silent_profile && [GCController.controllers containsObject:(__bridge id)d->silent_profile]) { link = &d->next; continue; }
        int match = hidpad_is_pro(d) ? hidpad_gc_is_pro(c) : (name && !strcmp(d->name, name));
        if (!d->gc_hint || d->twin || !match) { link = &d->next; continue; }
        *link = d->next; LOG("controller '%s' (HID) is now a GameController controller: read through it", d->name); hidpad_detach(d); hidpad_keep_gc(d);
    }
    if (hidpad_gc_is_pro(c))
        for (hid_pad *d = g_hidpads_gc; d; d = d->next)
            if (hidpad_is_pro(d)) hidpad_observe_pro(d);
}

// Identical pads (twins), from front_mac.m's pads_changed: hidpad_twins_eval, then hidpad_twins_release before GameController's controllers take their slots (leaving out
// those hidpad_gc_unread names), then hidpad_twins_take. gone: the controller just removed, not counted
static int hidpad_same_model(const hid_pad *a, const hid_pad *b) { return a->vid == b->vid && a->pid == b->pid; }
static int hidpad_gc_is_model(GCController *c, const hid_pad *d) {
    if (!c.extendedGamepad) return 0;
    if (hidpad_is_pro(d)) return [c.productCategory isEqualToString:@"Switch Pro Controller"];
    return !hidpad_gc_native(d->vid) && c.vendorName && !strcmp(c.vendorName.UTF8String, d->name);
}
static int hidpad_gc_count(const hid_pad *d, GCController *gone) { int n = 0; for (GCController *c in GCController.controllers) if (c != gone && hidpad_gc_is_model(c, d)) n++; return n; }
// IOKit's pads of its model, the entries with a pad behind them (hidpad_live); read: how many of them are twins already; all: every entry of the model
static int hidpad_model_count(const hid_pad *d, uint64_t now, int *read, int *all) {
    int n = 0; *read = 0; if (all) *all = 0;
    for (int pass = 0; pass < 2; pass++) for (hid_pad *o = pass ? g_hidpads : g_hidpads_gc; o; o = o->next) if ((!pass || o->twin || o->silent_pro) && hidpad_same_model(o, d)) {
        if (all) (*all)++;
        if (hidpad_live(o, now)) { n++; if (pass && o->twin) (*read)++; }
    }
    return n;
}
static const char *hidpad_transport(const hid_pad *d) { NSString *t = (__bridge NSString *)IOHIDDeviceGetProperty(d->hid, CFSTR(kIOHIDTransportKey)); return t.UTF8String ?: "no transport"; }
// One line when an entry of a model with others starts or stops counting, naming the entry, so a report shows which entries a pad has
static void hidpad_show(hid_pad *d, int live, int all, uint64_t now) {
    if (all < 2 || d->shown == 1 + live || (live && !d->shown)) { if (live) d->shown = 2; return; }
    d->shown = 1 + live;
    char why[64];
    if (live) snprintf(why, sizeof why, "sends reports: counted");
    else if (!d->heard) snprintf(why, sizeof why, "has sent no input report: not counted");
    else snprintf(why, sizeof why, "no report 0x30 for %.1f s: not counted", (double)(now - d->heard) / 1e9);
    LOG("[hid] '%s' (%04x:%04x) at USB location 0x%lx, %s, registry entry 0x%llx: %s as a pad of its model", d->name, d->vid, d->pid, hidpad_location(d), hidpad_transport(d),
        (unsigned long long)hidpad_entry(d->hid), why);
}
static void hidpad_twins_wait(void) {   // a pad connected a moment ago may simply not be listed yet
    if (g_twins_waiting) return;
    g_twins_waiting = 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(HIDPAD_TWIN_WAIT * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ g_twins_waiting = 0; g_twins_due = 1; hidpad_models_changed(); g_twins_due = 0; });
}
static void hidpad_twins_eval(GCController *gone) {
    int wait = 0; uint64_t now = now_ns();
    for (int pass = 0; pass < 2; pass++) for (hid_pad *d = pass ? g_hidpads : g_hidpads_gc; d; d = d->next) {
        if (pass && !d->twin) continue;
        if (g_twins_off || !hidpad_twin_able(d)) { d->twin_want = 0; continue; }
        int read, all, n = hidpad_model_count(d, now, &read, &all), live = hidpad_live(d, now);
        hidpad_show(d, live, all, now);
        int want = !live ? 0 : pad_dupes_want(n, hidpad_gc_count(d, gone), read > 0, g_twins_due);
        if (want < 0) { want = 0; wait = 1; }
        d->twin_want = want;
    }
    if (wait) hidpad_twins_wait();
}
// Whether front_mac.m leaves a GameController controller unread, the pads of its model being read here
static int hidpad_gc_unread(GCController *c) {
    for (int pass = 0; pass < 2; pass++) for (hid_pad *d = pass ? g_hidpads : g_hidpads_gc; d; d = d->next) {
        if (d->silent_pro && d->silent_profile == (__bridge CFTypeRef)c) return 1;
        if (d->twin_want && (!pass || d->twin) && hidpad_gc_is_model(c, d)) return 1;
    }
    return 0;
}
// A Betop Kunpeng 20 in NS mode over USB (pad_hid_kp20): its GameController controller's sticks come from its report 0x30, which this file already listens to for every
// 057e:2009 entry. GameController gives a controller no HID identity, so the pair is made only when it is the one: one entry of that ID sends 0x30, it is a Kunpeng 20 that
// GameController reads (not a twin), and GameController lists one Switch Pro Controller. Otherwise (a Pro Controller beside it, two of them) nothing is paired and every
// controller reads as before, with a line saying so. From front_mac.m's pads_changed (gone: the controller just removed, not counted)
static void hidpad_kp20_pair(GCController *gone) {
    hid_pad *pad = NULL, *kp = NULL; GCController *gc = nil; int n = 0, listed = 0; uint64_t now = now_ns();
    for (int pass = 0; pass < 2; pass++) for (hid_pad *d = pass ? g_hidpads : g_hidpads_gc; d; d = d->next)
        if (hidpad_is_pro(d) && (!pass || d->twin) && pro_live(d->heard, now)) { n++; pad = d; if (d->kp20) kp = d; }
    for (GCController *c in GCController.controllers) if (c != gone && c.extendedGamepad && [c.productCategory isEqualToString:@"Switch Pro Controller"]) { listed++; gc = c; }
    static int said_n = -1, said_listed = -1;   // the counts last said unpairable: said again only when they change
    int ok = kp && n == 1 && listed == 1 && !pad->twin;
    if (!ok) { pad = NULL; gc = nil; }
    if (kp && !ok && !kp->twin && (n != said_n || listed != said_listed)) {
        said_n = n; said_listed = listed;
        LOG("controller '%s' (Betop Kunpeng 20, NS mode over USB): %d entries of its ID send reports, GameController's Pro Controllers: %d, so its sticks cannot be paired: "
            "GameController's are read", kp->name, n, listed);
    }
    if (pad == g_kp20_pad && gc == g_kp20_gc) return;
    if (pad) { said_n = said_listed = -1; LOG("controller '%s' (Betop Kunpeng 20, NS mode over USB): its sticks are read from its report 0x30, as GameController gives none", pad->name); }
    g_kp20_pad = pad; g_kp20_gc = gc;
}
// The paired Kunpeng 20's sticks (left x, y, right x, y) in place of GameController's for its controller c; 0 for any other controller, or one silent past pro_live
static int hidpad_kp20_sticks(GCController *c, int32_t s[4]) {
    if (!g_kp20_pad || c != g_kp20_gc || !g_kp20_pad->pro.seen || !pro_live(g_kp20_pad->heard, now_ns())) return 0;
    memcpy(s, g_kp20_pad->pro_s, sizeof g_kp20_pad->pro_s); return 1;
}
// The twins of a model GameController lists them all of again go back to it
static void hidpad_twins_release(void) {
    for (hid_pad **link = &g_hidpads; *link;) {
        hid_pad *d = *link; if (!d->twin || d->twin_want) { link = &d->next; continue; }
        *link = d->next; LOG("[hid] '%s': GameController lists every pad of this model again: read through it", d->name);
        hidpad_detach(d); hidpad_keep_gc(d);
    }
}
// A Pro Controller's stick calibration, from SPI flash (pad_pro.h): asked when it becomes a twin, and again a second later while it has not answered, tries times in all
static void hidpad_pro_cal_ask(hid_pad *d, int tries) {
    uint8_t out[16]; size_t n = pad_pro_spi_read(out, d->pro_counter++, PAD_PRO_SPI_FACTORY, PAD_PRO_SPI_FACTORY_LEN);
    IOReturn e = IOHIDDeviceSetReport(d->hid, kIOHIDReportTypeOutput, out[0], out, (CFIndex)n);
    n = pad_pro_spi_read(out, d->pro_counter++, PAD_PRO_SPI_USER, PAD_PRO_SPI_USER_LEN);
    if (e == kIOReturnSuccess) e = IOHIDDeviceSetReport(d->hid, kIOHIDReportTypeOutput, out[0], out, (CFIndex)n);
    if (e != kIOReturnSuccess) { LOG("[hid] Pro Controller '%s': cannot ask its stick calibration (IOReturn 0x%x): its sticks measure themselves", d->name, e); return; }
    IOHIDDeviceRef hid = d->hid;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        hid_pad *h = g_hidpads; while (h && h->hid != hid) h = h->next;
        if (!h || !hidpad_pro_active(h) || h->pro.cal[0] || h->pro.cal[1]) return;   // gone, given back, or answered
        if (tries > 1) hidpad_pro_cal_ask(h, tries - 1);
        else LOG("[hid] Pro Controller '%s': no stick calibration answer: its sticks measure themselves", h->name);
    });
}
// The pads of a model GameController lists fewer of are read here, by USB location, so the same ports give the same players at the next start
static void hidpad_twins_take(GCController *gone) {
    for (;;) {
        hid_pad **at = NULL; long loc = 0;
        for (hid_pad **link = &g_hidpads_gc; *link; link = &(*link)->next) if ((*link)->twin_want) {
            long l = hidpad_location(*link);
            if (!at || l < loc) { at = link; loc = l; }
        }
        if (!at) return;
        hid_pad *d = *at; *at = d->next; int read, n = hidpad_model_count(d, now_ns(), &read, NULL);
        int pro = hidpad_is_pro(d);
        LOG("[hid] '%s' (%04x:%04x) at USB location 0x%lx, %s, registry entry 0x%llx: GameController lists %d of %d pads of this model: read here, from its %s", d->name, d->vid, d->pid, loc,
            hidpad_transport(d), (unsigned long long)hidpad_entry(d->hid), hidpad_gc_count(d, gone), n + 1, pro ? "report 0x30" : "HID elements");
        d->observing = d->check_pending = 0; d->obs_buttons = 0;
        d->twin = 1; d->next = g_hidpads; g_hidpads = d;
        if (pro) {
            d->pro = (pad_pro){0}; d->pro_m = 0; memset(d->pro_s, 0, sizeof d->pro_s); d->motion = (pro_motion){0}; d->pro_logged = 0;
            IOHIDDeviceRegisterInputReportCallback(d->hid, d->report, sizeof d->report, hidpad_report, d);
        } else {
            uint8_t has[PH_AXES]; memcpy(has, d->st.has, sizeof has);   // the axes hidpad_found saw
            pad_hid_init(&d->st, getenv("DM_HID_MAP"), d->st.layout); memcpy(d->st.has, has, sizeof has);   // nothing held from an earlier turn
            IOHIDDeviceRegisterInputValueCallback(d->hid, hidpad_value, d);
        }
        hidpad_attach(d);
        if (pro) hidpad_pro_cal_ask(d, 3);
    }
}
static void hidpad_start(void) {
    const char *e = getenv("DM_HID_PADS"); if (e && !atoi(e)) return;
    e = getenv("DM_HID_LOG"); g_hidpad_log = e && atoi(e);
    e = getenv("DM_PAD_IDENTICAL"); g_twins_off = e && !atoi(e);
    e = getenv("DM_MOTION"); const char *h = getenv("DM_MOTION_HID"); g_hidpad_motion = !(e && !atoi(e)) && !(h && !atoi(h));   // a twin's gyro is HID motion, as motion_pro_mac.h's
    g_hidpad_manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone); if (!g_hidpad_manager) return;
    IOHIDManagerSetDeviceMatchingMultiple(g_hidpad_manager, (__bridge CFArrayRef)@[
        @{@kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop), @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_GamePad)},
        @{@kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop), @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_Joystick)},
        @{@kIOHIDVendorIDKey: @0x057E, @kIOHIDProductIDKey: @0x2009}]);   // the Pro Controller, whatever usage it declares, so that identical ones are counted
    IOHIDManagerRegisterDeviceMatchingCallback(g_hidpad_manager, hidpad_found, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(g_hidpad_manager, hidpad_removed, NULL);
    IOHIDManagerScheduleWithRunLoop(g_hidpad_manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    IOReturn r = IOHIDManagerOpen(g_hidpad_manager, kIOHIDOptionsTypeNone);   // nonexclusive: GameController and other apps keep their devices; the only output report is a twin Pro Controller's calibration read
    if (r != kIOReturnSuccess) {
        LOG("[RED] HID gamepads: cannot open HID (0x%x); only GameController controllers are read", r);
        IOHIDManagerUnscheduleFromRunLoop(g_hidpad_manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        CFRelease(g_hidpad_manager); g_hidpad_manager = NULL;
    }
}
