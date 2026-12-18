// Identical pads (pad_hid_mac.h) with fake IOKit entries and fake GameController controllers: only an entry that sends reports counts as a pad of its model, so one
// Pro Controller with a second, silent entry stays with GameController (GitHub issue #2237), while two that both stream are read as twins (GitHub issue #1218).
// Raw HID layouts: Steam Link's virtual Xbox 360 pad (045e:028e, GitHub issue #2465) through discovery and the value callback
#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDManager.h>
#import <GameController/GameController.h>
#import <GameController/GCSyntheticDeviceKeys.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "../dm_input.h"

@interface TestDev : NSObject
@property int vid, pid; @property long loc; @property uint64_t entry; @property NSString *transport;
@property uint8_t *buffer; @property IOHIDReportCallback callback; @property void *context;
@property NSString *name; @property NSArray *elements; @property IOHIDValueCallback valueCallback; @property void *valueContext;
@end
@implementation TestDev
@end
@interface TestElem : NSObject
@property uint32_t page, usage;
@end
@implementation TestElem
@end
static TestElem *elem(uint32_t page, uint32_t usage) { TestElem *e = [TestElem new]; e.page = page; e.usage = usage; return e; }
@interface TestValue : NSObject
@property TestElem *element; @property CFIndex value;
@end
@implementation TestValue
@end
@interface TestGC : NSObject
@property NSString *productCategory, *vendorName; @property id extendedGamepad;
@end
@implementation TestGC
static NSMutableArray *g_gc; static BOOL g_supports = YES;
+ (NSArray *)controllers { return g_gc; }
+ (BOOL)supportsHIDDevice:(IOHIDDeviceRef)d { (void)d; return g_supports; }
@end

static CFTypeRef test_property(IOHIDDeviceRef device, CFStringRef key) {
    TestDev *d = (__bridge id)device;
    if (CFEqual(key, CFSTR(kIOHIDProductKey))) return (__bridge CFTypeRef)(d.name ?: @"Pro Controller");
    if (CFEqual(key, CFSTR(kIOHIDVendorIDKey))) return (__bridge CFTypeRef)@(d.vid);
    if (CFEqual(key, CFSTR(kIOHIDProductIDKey))) return (__bridge CFTypeRef)@(d.pid);
    if (CFEqual(key, CFSTR(kIOHIDLocationIDKey))) return (__bridge CFTypeRef)@(d.loc);
    if (CFEqual(key, CFSTR(kIOHIDTransportKey))) return (__bridge CFTypeRef)d.transport;
    return NULL;
}
static void test_report_cb(IOHIDDeviceRef device, uint8_t *buffer, CFIndex len, IOHIDReportCallback callback, void *ctx) {
    TestDev *d = (__bridge id)device; assert(len >= 49);
    d.buffer = buffer; d.callback = callback; d.context = ctx;
}
static void test_value_cb(IOHIDDeviceRef device, IOHIDValueCallback callback, void *ctx) { TestDev *d = (__bridge id)device; d.valueCallback = callback; d.valueContext = ctx; }
static CFArrayRef test_elements(IOHIDDeviceRef device, CFDictionaryRef match, IOOptionBits o) { (void)match; (void)o; return CFBridgingRetain(((__bridge TestDev *)device).elements ?: @[]); }
static IOHIDElementRef test_val_element(IOHIDValueRef v) { return (__bridge IOHIDElementRef)((__bridge TestValue *)v).element; }
static CFIndex test_val_int(IOHIDValueRef v) { return ((__bridge TestValue *)v).value; }
static CFIndex test_el_min(IOHIDElementRef e) { (void)e; return 0; }
static CFIndex test_el_max(IOHIDElementRef e) { (void)e; return 1; }
static uint32_t test_el_page(IOHIDElementRef e) { return ((__bridge TestElem *)e).page; }
static uint32_t test_el_usage(IOHIDElementRef e) { return ((__bridge TestElem *)e).usage; }
static io_service_t test_service(IOHIDDeviceRef device) { return (io_service_t)((__bridge TestDev *)device).entry; }
static kern_return_t test_entry_id(io_registry_entry_t e, uint64_t *id) { *id = e; return KERN_SUCCESS; }
static int nouts;
static IOReturn test_set_report(IOHIDDeviceRef d, IOHIDReportType t, CFIndex id, const uint8_t *r, CFIndex n) { (void)d; (void)t; (void)id; (void)r; (void)n; nouts++; return kIOReturnSuccess; }

static uint64_t tick = 1000000000;
uint64_t now_ns(void) { return tick; }
#define LOG(...) (printf(__VA_ARGS__), putchar('\n'))
#define IOHIDDeviceGetProperty test_property
#define IOHIDDeviceRegisterInputReportCallback test_report_cb
#define IOHIDDeviceRegisterInputValueCallback test_value_cb
#define IOHIDDeviceCopyMatchingElements test_elements
#define IOHIDValueGetElement test_val_element
#define IOHIDValueGetIntegerValue test_val_int
#define IOHIDElementGetLogicalMin test_el_min
#define IOHIDElementGetLogicalMax test_el_max
#define IOHIDElementGetUsagePage test_el_page
#define IOHIDElementGetUsage test_el_usage
#define IOHIDDeviceGetService test_service
#define IORegistryEntryGetRegistryEntryID test_entry_id
#define IOHIDDeviceSetReport test_set_report
#define GCController TestGC
#include "../pad_hid_mac.h"

static int attached, changes, reads, motion_samples, can_compare = 1; static uint64_t buttons;
static void hidpad_attach(hid_pad *d) { (void)d; attached++; }
static void hidpad_detach(hid_pad *d) { (void)d; attached--; }
static void hidpad_read(hid_pad *d) { reads++; buttons = pad_hid_buttons(&d->st); }
static void hidpad_motion(hid_pad *d, const pro_motion_sample *s, int n) { (void)d; (void)s; motion_samples += n; }
static int hidpad_can_compare(void) { return can_compare; }
static void hidpad_models_changed(void) { changes++; hidpad_twins_eval(nil); hidpad_twins_release(); hidpad_twins_take(nil); hidpad_kp20_pair(nil); }   // front_mac.m's pads_changed, without its slots
static int moved;
static void hidpad_kp20_moved(void) { moved++; }

static IOHIDDeviceRef ref(TestDev *d) { return (__bridge IOHIDDeviceRef)d; }
static TestDev *pro(long loc, uint64_t entry, NSString *transport) { TestDev *d = [TestDev new]; d.vid = 0x057e; d.pid = 0x2009; d.loc = loc; d.entry = entry; d.transport = transport; return d; }
static void drain(void) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false); }   // the dispatch_async'd recounts
static void wait_ms(int ms) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, ms / 1000.0, false); }
static void push_report(TestDev *d, const uint8_t *r, CFIndex len) {
    assert(d.callback && d.buffer); memcpy(d.buffer, r, (size_t)len);
    d.callback(d.context, kIOReturnSuccess, ref(d), kIOHIDReportTypeInput, r[0], d.buffer, len);
    tick += 15000000; drain();
}
static void put16(uint8_t *p, int16_t v) { p[0] = (uint8_t)(v & 0xff); p[1] = (uint8_t)((v >> 8) & 0xff); }
static TestGC *controller(NSString *vendor, int ext) {
    TestGC *c = [TestGC new]; c.vendorName = vendor; c.extendedGamepad = ext ? @1 : nil;
    [g_gc addObject:c]; return c;
}
static void report(TestDev *d) {
    assert(d.callback && d.buffer); memset(d.buffer, 0, 49); d.buffer[0] = 0x30;
    d.callback(d.context, kIOReturnSuccess, ref(d), kIOHIDReportTypeInput, 0x30, d.buffer, 49);
    tick += 15000000; drain();
}
static int twins(void) { int n = 0; for (hid_pad *d = g_hidpads; d; d = d->next) n += d->twin; return n; }
static hid_pad *find(TestDev *t) { for (int pass = 0; pass < 2; pass++) for (hid_pad *d = pass ? g_hidpads : g_hidpads_gc; d; d = d->next) if (d->hid == ref(t)) return d; return NULL; }
static void push_value(TestDev *d, TestElem *element, CFIndex value) {
    assert(d.valueCallback);
    TestValue *v = [TestValue new]; v.element = element; v.value = value;
    int before = reads; d.valueCallback(d.valueContext, kIOReturnSuccess, ref(d), (__bridge IOHIDValueRef)v);
    assert(reads == before + 1);
}
// The Xbox 360 layout is chosen from the ID and the descriptor's axes, and discovery and the value callback map Z / Rz to the triggers alike. The devices are ones
// GameController does not support, so they are read as HID at once
static void hid_layouts(void) {
    TestElem *x = elem(1, 0x30), *y = elem(1, 0x31), *z = elem(1, 0x32), *rz = elem(1, 0x35), *rx = elem(1, 0x33), *ry = elem(1, 0x34);
    TestElem *face = elem(9, 3), *brake = elem(2, 0xC5), *accel = elem(2, 0xC4);
    TestDev *steam = [TestDev new]; steam.name = @"Remote controller"; steam.vid = 0x045e; steam.pid = 0x028e; steam.entry = 113; steam.elements = @[x, y, z, rz, rx, ry, face];
    TestDev *other = [TestDev new]; other.name = @"Xbox ID with dedicated triggers"; other.vid = 0x045e; other.pid = 0x028e; other.entry = 114; other.elements = @[x, y, rx, ry, brake, accel, face];
    g_supports = NO;
    for (TestDev *d in @[steam, other]) hidpad_found(NULL, kIOReturnSuccess, NULL, ref(d));
    g_supports = YES;
    assert(attached == 2 && find(steam)->st.layout == PAD_HID_X360 && find(other)->st.layout == PAD_HID_DEFAULT);
    assert(find(steam)->st.has[PH_BRAKE] && find(steam)->st.has[PH_ACCEL] && !find(steam)->st.has[PH_Z] && !find(steam)->st.has[PH_RZ]);

    int32_t s[4];
    push_value(steam, face, 1); assert(buttons == DM_BTN_Y);
    push_value(steam, face, 0); assert(buttons == 0);
    push_value(steam, rx, 1);
    push_value(steam, z, 1); assert(buttons == DM_BTN_ZL);
    push_value(steam, rz, 1); assert(buttons == (DM_BTN_ZL | DM_BTN_ZR));
    pad_hid_sticks(&find(steam)->st, s); assert(s[2] == DM_STICK_MAX && s[3] == 0);
    push_value(steam, z, 0); assert(buttons == DM_BTN_ZR);
    push_value(steam, rz, 0); assert(buttons == 0);

    push_value(other, face, 1); assert(buttons == 0);   // the default map has no usage 3
    push_value(other, brake, 1); assert(buttons == DM_BTN_ZL);
    push_value(other, accel, 1); assert(buttons == (DM_BTN_ZL | DM_BTN_ZR));
    push_value(other, brake, 0); push_value(other, accel, 0); assert(buttons == 0);
    for (TestDev *d in @[steam, other]) hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(d));
    assert(!attached && !g_hidpads && !g_hidpads_gc && !g_hidpads_waiting);
    puts("t_pad_hid_mac: Xbox 360 axis matching passed");
}

// A 0x30 report with these raw 12-bit sticks (left x, y, right x, y; 0x800 the middle)
static void report_sticks(TestDev *d, const int raw[4]) {
    assert(d.callback && d.buffer); memset(d.buffer, 0, 49); d.buffer[0] = 0x30;
    for (int k = 0; k < 2; k++) { uint8_t *b = d.buffer + 6 + 3 * k; int x = raw[2 * k], y = raw[2 * k + 1]; b[0] = x & 0xff; b[1] = (x >> 8 & 0x0f) | (y & 0x0f) << 4; b[2] = y >> 4; }
    d.callback(d.context, kIOReturnSuccess, ref(d), kIOHIDReportTypeInput, 0x30, d.buffer, 49);
    tick += 15000000; drain();
}
// Betop Kunpeng 20 in NS mode over USB (S2Arm 0d4e4c702's idea): GameController lists it as a Pro Controller with dead sticks; alone, its sticks come from its 0x30 for that
// controller, and a stick change reads the controller again. A Pro Controller is never paired (the negative control), nor a Kunpeng 20 beside one, nor one over Bluetooth
static void kp20(void) {
    TestGC *gc = [TestGC new]; gc.productCategory = @"Switch Pro Controller"; gc.vendorName = @"Pro Controller"; gc.extendedGamepad = @1;
    [g_gc addObject:gc];
    static const int rest[4] = {0x800, 0x800, 0x800, 0x800}, push[4] = {0xe00, 0x800, 0x800, 0x200};
    int32_t s[4] = {7, 7, 7, 7};
    // a Pro Controller alone: nothing paired, its GameController sticks stay
    TestDev *real = pro(0x01300000, 31, @"USB"); hidpad_found(NULL, kIOReturnSuccess, NULL, ref(real));
    assert(find(real) && !find(real)->kp20 && real.callback);
    report_sticks(real, rest); report_sticks(real, push);
    assert(!g_kp20_pad && !hidpad_kp20_sticks(gc, s) && s[0] == 7 && moved == 0);
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(real));
    // the Kunpeng 20 on its receiver: paired at its first report, its sticks for its controller only
    TestDev *kp = pro(0x01400000, 41, @"USB"); kp.name = @"BTP-KP20E NS DONGLE";
    g_twins_off = 1;   // listened to even with DM_PAD_IDENTICAL=0
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(kp));
    g_twins_off = 0;
    assert(find(kp) && find(kp)->kp20 && kp.callback && !g_kp20_pad);
    report_sticks(kp, rest);
    assert(g_kp20_pad == find(kp) && g_kp20_gc == gc && attached == 0 && twins() == 0 && !hidpad_gc_unread(gc));   // GameController keeps its buttons
    assert(hidpad_kp20_sticks(gc, s) && !s[0] && !s[1] && !s[2] && !s[3]);
    int before = moved; report_sticks(kp, push);
    assert(moved == before + 1 && hidpad_kp20_sticks(gc, s) && s[0] == DM_STICK_MAX && s[1] == 0 && s[2] == 0 && s[3] == -DM_STICK_MAX);
    report_sticks(kp, push); assert(moved == before + 1);   // unchanged: no read
    TestGC *other = [TestGC new]; other.productCategory = @"Xbox One"; other.extendedGamepad = @1;
    s[0] = 7; assert(!hidpad_kp20_sticks(other, s) && s[0] == 7);   // another controller keeps its own
    tick += PRO_SILENT_NS; assert(!hidpad_kp20_sticks(gc, s));         // silent: GameController's again
    report_sticks(kp, rest);
    // a Pro Controller beside it: two entries send 0x30, so no pair; its going pairs again
    TestDev *real2 = pro(0x01500000, 51, @"USB"); hidpad_found(NULL, kIOReturnSuccess, NULL, ref(real2));
    report_sticks(real2, rest);
    hidpad_models_changed();
    assert(!g_kp20_pad && !g_kp20_gc && !hidpad_kp20_sticks(gc, s));
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(real2)); report_sticks(kp, rest); hidpad_models_changed();
    assert(g_kp20_pad == find(kp));
    // GameController listing a second Pro Controller (one IOKit has no live entry for): which one is the Kunpeng 20 is not known, so no pair; with it gone, the pair again
    TestGC *gc2 = [TestGC new]; gc2.productCategory = @"Switch Pro Controller"; gc2.vendorName = @"Pro Controller"; gc2.extendedGamepad = @1;
    [g_gc addObject:gc2]; report_sticks(kp, rest); hidpad_models_changed();
    assert(!g_kp20_pad && !g_kp20_gc && !hidpad_kp20_sticks(gc, s) && !hidpad_kp20_sticks(gc2, s));
    [g_gc removeObject:gc2]; hidpad_models_changed();
    assert(g_kp20_pad == find(kp) && g_kp20_gc == gc);
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(kp));
    assert(!g_kp20_pad && !g_kp20_gc);
    // the same name over Bluetooth is not taken for one
    TestDev *bt = pro(0x69aabbdd, 61, @"Bluetooth"); bt.name = @"BTP-KP20E NS DONGLE";
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(bt)); assert(!find(bt)->kp20);
    report_sticks(bt, rest); assert(!g_kp20_pad);
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(bt));
    [g_gc removeObject:gc];
    assert(!g_hidpads && !g_hidpads_gc && attached == 0);
    puts("t_pad_hid_mac: Betop Kunpeng 20 sticks passed");
}

// Physical Switch Pro Controller whose GameController profile stays silent (macOS 27.3, upstream 0c6afb0e56 / issue #4203):
// switches to report 0x30 on first raw gameplay button press while ignoring Home/Capture/charging-grip/sticks alone.
static void silent_pro_controller(void) {
    int a0 = attached, out0 = nouts;
    TestDev *p = pro(0x01100000, 401, @"USB"); p.name = @"IINE Pro Controller";
    TestGC *c = controller(@"Pro Controller", 1); c.productCategory = @"Switch Pro Controller";
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(p));
    hid_pad *hp = find(p);
    assert(hp && hp->observing && p.callback && !p.valueCallback);
    assert(attached == a0 && !hp->twin && !hp->silent_pro && !hidpad_gc_unread(c));
    // Non-gameplay bits (USB charging-grip 0x80, Home 0x10, Capture 0x20) and stick motion alone must never trigger takeover.
    uint8_t r[49] = {0}; r[0] = 0x30; r[4] = 0x80;
    push_report(p, r, 49); wait_ms(250);
    assert(attached == a0 && hp->observing && !hp->check_pending && !hp->silent_pro);
    r[4] = 0x80 | 0x10 | 0x20;
    push_report(p, r, 49); wait_ms(250);
    assert(attached == a0 && hp->observing && !hp->check_pending && !hp->silent_pro);
    r[4] = 0x80; r[6] = 0xff; r[7] = 0x0f; r[8] = 0xff;
    push_report(p, r, 49); wait_ms(250);
    assert(attached == a0 && hp->observing && !hp->check_pending && !hp->silent_pro);
    // A gameplay button (A: byte 3 0x08) while GameController stays silent switches to report 0x30 without setting d->twin.
    r[3] = 0x08; push_report(p, r, 49);
    wait_ms(250);
    assert(attached == a0 + 1 && !hp->twin && hp->silent_pro && hidpad_pro_active(hp));
    assert(hp->silent_profile == (__bridge CFTypeRef)c && hidpad_gc_unread(c) && !hp->observing && p.callback && !p.valueCallback);
    assert(nouts == out0 + 2);   // factory + user SPI stick calibration reads
    push_report(p, r, 49);
    assert(hp->pro_m == DM_BTN_A);
    // SPI stick calibration reply (0x21) and IMU samples from report 0x30 reach the active silent Pro Controller.
    uint8_t cal_rep[49] = {0x21}; cal_rep[13] = 0x90; cal_rep[14] = 0x10; cal_rep[15] = 0x3d; cal_rep[16] = 0x60; cal_rep[19] = 18;
    uint8_t stick_cal[9] = {0x40, 0x06, 0x64, 0x00, 0x08, 0x80, 0x40, 0x06, 0x64};
    memcpy(cal_rep + 20, stick_cal, 9);
    push_report(p, cal_rep, 49);
    assert(hp->pro.cal[0] == 1 && hp->pro.rest[0] == 2048 && hp->pro.reach[0][0] == 1600);
    motion_samples = 0;
    r[1] = 1; put16(r + 17, 4096); put16(r + 29, 4096); put16(r + 41, 4096);
    push_report(p, r, 49);
    assert(motion_samples == 3);
    // While the silent profile is still listed, a second Pro Controller profile stays readable and does not steal the silent pad.
    TestGC *c2 = controller(@"Pro Controller", 1); c2.productCategory = @"Switch Pro Controller";
    hidpad_gc_connected(c2);
    assert(attached == a0 + 1 && hp->silent_pro && hidpad_gc_unread(c) && !hidpad_gc_unread(c2));
    // Once the silent profile disconnects, the replacement profile gets a chance to deliver input; if silent too, it falls back again.
    hidpad_gc_disconnected(c); [g_gc removeObject:c];
    hidpad_gc_connected(c2);
    assert(attached == a0 && !hp->twin && !hp->silent_pro && hp->observing && !p.valueCallback && p.callback);
    assert(!hidpad_gc_unread(c2));
    r[3] = 0x00; push_report(p, r, 49); r[3] = 0x08; push_report(p, r, 49); wait_ms(250);
    assert(attached == a0 + 1 && !hp->twin && hp->silent_pro && hp->silent_profile == (__bridge CFTypeRef)c2 && hidpad_gc_unread(c2));
    // A second USB Pro Controller while the first is on silent_pro (GameController listing 1 of 2) counts both and takes over as a twin.
    TestDev *p2 = pro(0x01200000, 405, @"USB");
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(p2));
    report(p2);
    g_twins_due = 1; hidpad_models_changed(); g_twins_due = 0;
    assert(attached == a0 + 2 && twins() == 1 && find(p2)->twin && !hp->twin && hp->silent_pro);
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(p2));
    assert(attached == a0 + 1 && twins() == 0 && hp->silent_pro);
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(p));
    assert(attached == a0 && !find(p) && !p.callback && !p.valueCallback);
    hidpad_gc_disconnected(c2); [g_gc removeAllObjects];

    // A stale/silent second Bluetooth 057e:2009 entry (#2237) does not block silent-profile fallback for the live pad.
    TestDev *live = pro(0x69aabbcc, 406, @"Bluetooth"), *ghost = pro(0, 407, @"Bluetooth");
    TestGC *gc_bt = controller(@"Pro Controller", 1); gc_bt.productCategory = @"Switch Pro Controller";
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(live));
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(ghost));
    r[3] = 0x08; push_report(live, r, 49); wait_ms(250);
    assert(attached == a0 + 1 && find(live)->silent_pro && hidpad_gc_unread(gc_bt) && !find(ghost)->silent_pro);
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(live));
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(ghost));
    hidpad_gc_disconnected(gc_bt); [g_gc removeAllObjects];

    // Two live Pro Controllers with two GameController profiles stay ambiguous and do not switch via silent-profile fallback.
    TestDev *d1 = pro(0x01300000, 408, @"Bluetooth"), *d2 = pro(0x01400000, 409, @"Bluetooth");
    TestGC *g1 = controller(@"Pro Controller", 1); g1.productCategory = @"Switch Pro Controller";
    TestGC *g2 = controller(@"Pro Controller", 1); g2.productCategory = @"Switch Pro Controller";
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(d1));
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(d2));
    report(d1); report(d2);
    r[3] = 0x08; push_report(d1, r, 49); wait_ms(250);
    assert(attached == a0 && !find(d1)->silent_pro && !hidpad_gc_unread(g1) && !hidpad_gc_unread(g2));
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(d1));
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(d2));
    hidpad_gc_disconnected(g1); hidpad_gc_disconnected(g2); [g_gc removeAllObjects];

    // A working GameController Pro Controller stops observation on its first GC event; report listening stays with twins on and stops with DM_PAD_IDENTICAL=0.
    for (int twins_off = 0; twins_off < 2; twins_off++) {
        g_twins_off = twins_off;
        TestDev *w = pro(0x01500000, 410ull + (uint64_t)twins_off, @"USB");
        TestGC *wc = controller(@"Pro Controller", 1); wc.productCategory = @"Switch Pro Controller";
        hidpad_found(NULL, kIOReturnSuccess, NULL, ref(w));
        hid_pad *wp = find(w);
        assert(wp && wp->observing && !w.valueCallback && w.callback && attached == a0);
        // Focus loss cancels an in-flight comparison; a GC event mid-comparison cancels and stops observation.
        r[3] = 0x08; push_report(w, r, 49); assert(wp->check_pending);
        can_compare = 0; wait_ms(250); can_compare = 1;
        assert(attached == a0 && wp->observing && !wp->silent_pro && !hidpad_gc_unread(wc));
        r[3] = 0x00; push_report(w, r, 49); r[3] = 0x08; push_report(w, r, 49); assert(wp->check_pending);
        hidpad_gc_event(wc);
        assert(!wp->observing && !wp->check_pending && !w.valueCallback && attached == a0);
        wait_ms(250);
        if (twins_off) assert(!w.callback);
        else assert(w.callback);
        if (w.callback) { r[3] = 0x00; push_report(w, r, 49); r[3] = 0x08; push_report(w, r, 49); wait_ms(250); }
        assert(attached == a0 && !wp->twin && !wp->silent_pro && !hidpad_gc_unread(wc));
        hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(w));
        assert(!w.callback);
        hidpad_gc_disconnected(wc); [g_gc removeAllObjects];
    }
    g_twins_off = 0;
    assert(!g_hidpads && !g_hidpads_gc && !g_hidpads_waiting && attached == a0);
    puts("t_pad_hid_mac: silent physical Switch Pro Controller fallback passed");
}

int main(void) { @autoreleasepool {
    g_gc = [NSMutableArray new];
    hid_layouts();
    kp20();
    silent_pro_controller();
    TestGC *gc = [TestGC new]; gc.productCategory = @"Switch Pro Controller"; gc.vendorName = @"Pro Controller"; gc.extendedGamepad = @1;
    // issue #2237: one Pro Controller over Bluetooth, which GameController lists, and a second entry of its model at location 0 that sends nothing
    [g_gc addObject:gc];
    TestDev *bt = pro(0x69aabbcc, 11, @"Bluetooth"), *ghost = pro(0, 12, @"Bluetooth");
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(bt)); hidpad_found(NULL, kIOReturnSuccess, NULL, ref(ghost));
    assert(find(bt) && find(ghost) && bt.callback && ghost.callback);   // both listened to
    report(bt); report(bt);
    g_twins_due = 1; hidpad_models_changed(); g_twins_due = 0;           // past the twin wait
    assert(twins() == 0 && attached == 0 && !hidpad_gc_unread(gc));     // GameController keeps reading the one pad
    assert(find(ghost)->shown == 1);                                    // named once as not counted
    // a pad that stops streaming without being removed is not counted at the next change: the old entry of a reconnected pad
    TestDev *bt2 = pro(0x69aabbcc, 13, @"Bluetooth");
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(bt2));
    tick += PRO_SILENT_NS; report(bt2);
    g_twins_due = 1; hidpad_models_changed(); g_twins_due = 0;
    assert(twins() == 0 && !hidpad_gc_unread(gc));
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(bt)); hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(ghost)); hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(bt2));
    assert(!g_hidpads && !g_hidpads_gc);
    // issue #1218: two Pro Controllers over USB that GameController lists as one; both stream, so both are read here, and the second only once it sends
    TestDev *u1 = pro(0x01100000, 21, @"USB"), *u2 = pro(0x01200000, 22, @"USB");
    hidpad_found(NULL, kIOReturnSuccess, NULL, ref(u1)); hidpad_found(NULL, kIOReturnSuccess, NULL, ref(u2));
    report(u1);
    g_twins_due = 1; hidpad_models_changed(); g_twins_due = 0;
    assert(twins() == 0);                                               // u2 has sent nothing yet
    report(u2);
    g_twins_due = 1; hidpad_models_changed(); g_twins_due = 0;
    assert(twins() == 2 && attached == 2 && hidpad_gc_unread(gc) && g_hidpads->hid == ref(u2));   // by USB location: u1 taken first, so u2 is at the head
    report(u1); report(u2);
    // one falls silent (no removal): at the next change it is not counted, so both go back to GameController
    tick += PRO_SILENT_NS; report(u2);
    hidpad_models_changed();
    assert(twins() == 0 && attached == 0 && !hidpad_gc_unread(gc));
    report(u1); g_twins_due = 1; hidpad_models_changed(); g_twins_due = 0;   // it streams again: read here again
    assert(twins() == 2 && attached == 2);
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(u1));
    assert(twins() == 0 && attached == 0);                              // one left: back to GameController
    hidpad_removed(NULL, kIOReturnSuccess, NULL, ref(u2));
    assert(!g_hidpads && !g_hidpads_gc);
    printf("t_pad_hid_mac: passed (%d recounts)\n", changes);
} }
