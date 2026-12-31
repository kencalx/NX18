// Vitals on the iPhone and iPad (DmVitals.h; NX18-X2.0 vitals.md §2, §7, §10).
// The present thread publishes the frame rate, CPU power, GPU busy time and the cap once a second (hle_nvn.c vitals_tick, nvn_vitals.h); this file adds Apple's thermal state,
// the battery and the time, formats both halves with nvn_vitals.h, and fits them beside − (≡) + by dropping fields in the fixed order. Solid pill fill (#141415 at 65%, 85% with
// Reduce Transparency or Increase Contrast), no blur, no masksToBounds; display only, so every touch reaches the pad and the game. One 1 s timer, tolerance 0.2 s, while Vitals is on
// or the in-game menu is open, in the foreground only; text is set only when it changed (the hysteresis in nvn_vitals.h keeps a steady scene's text still).
#import "DmVitals.h"
#include <mach/mach.h>
#include <stdatomic.h>
#include "dm.h"
#include "ui_font.h"
#include "nvn_vitals.h"

int dm_vitals_read(nvn_vitals *out);     // hle_nvn.c: the last whole window
void dm_vitals_level_set(int level);     // hle_nvn.c: the publisher's gate
void dm_vitals_menu_set(int open);
int dm_power_detail_on(void);
uint64_t now_ns(void);
extern bool dm_menu_net_status(char *out_title, int title_cap, char *out_subtitle, int sub_cap) __attribute__((weak_import));

NSString *const DmVitalsTickNotification = @"DmVitalsTick";

static UIColor *vit_cyan(void) { return [UIColor colorWithRed:0x00 / 255.0 green:0xC8 / 255.0 blue:0xF5 / 255.0 alpha:1]; }
static UIColor *vit_coral(void) { return [UIColor colorWithRed:0xFF / 255.0 green:0x6B / 255.0 blue:0x5A / 255.0 alpha:1]; }
static UIColor *vit_fill(void) {
    BOOL solid = UIAccessibilityIsReduceTransparencyEnabled() || UIAccessibilityDarkerSystemColorsEnabled();
    return [UIColor colorWithRed:0x14 / 255.0 green:0x14 / 255.0 blue:0x15 / 255.0 alpha:solid ? 0.85 : 0.65];
}

@interface DmVitalsPill : UIView
@property (nonatomic, strong) UILabel *line1, *line2;
@property (nonatomic, strong) CAShapeLayer *sparkline;
@end
@implementation DmVitalsPill
- (instancetype)init {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.layer.backgroundColor = vit_fill().CGColor; self.layer.cornerRadius = 6;   // rounded ends without masksToBounds: no offscreen pass
    self.userInteractionEnabled = NO; self.isAccessibilityElement = NO;
    for (int i = 0; i < 2; i++) {
        UILabel *l = [UILabel new];
        l.textColor = UIColor.whiteColor; l.userInteractionEnabled = NO; l.isAccessibilityElement = NO; l.backgroundColor = UIColor.clearColor;
        [self addSubview:l];
        if (i) self.line2 = l; else self.line1 = l;
    }
    CAShapeLayer *sp = [CAShapeLayer new];
    sp.fillColor = UIColor.clearColor.CGColor;
    sp.lineWidth = 1.5;
    sp.lineJoin = kCALineJoinRound;
    sp.lineCap = kCALineCapRound;
    sp.hidden = YES;
    [self.layer addSublayer:sp];
    self.sparkline = sp;
    return self;
}
@end

@interface DmVitalsView : UIView
@property (nonatomic, strong) DmVitalsPill *left, *right;
@end
@implementation DmVitalsView
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e { (void)p; (void)e; return nil; }   // display only: a tap goes to what is under it (the pad, the game's touch screen)
@end

static DmVitalsView *g_view;
static int g_level, g_menu, g_fg = 1, g_bat_watch, g_expanded;
static int g_peek_on = 1, g_peek_temp;
static uint64_t g_peek_gen, g_place_gen;
static NSTimer *g_timer, *g_peek_timer;
static const NSTimeInterval k_vitals_peek_s = 5.0;
static int vit_eff_level(void) { return g_level > 0 ? g_level : (g_peek_temp ? 1 : 0); }
static void vit_sync(void);
static nvn_vitals_smooth g_smooth;
static nvn_vitals g_last; static int g_fresh, g_fps = -1, g_w10 = -1, g_shown;   // g_shown: the pictures on screen while frame generation shows frames (nvn_vitals_shown_step), 0 otherwise
static nvn_vitals_hist g_hist;
static nvn_vitals_bench g_bench;
static nvn_vitals_dev g_dev;
static char g_time[16];
static time_t g_time_min = -1;
static NSDateFormatter *g_fmt;
static CGRect g_row, g_center; static CGFloat g_u = 1;
static NSString *g_t1l, *g_t1r, *g_t2l, *g_t2r;   // the last texts set: set again only on a change
// The text cache (DM_VITALS_CACHE, on by default; =0 builds every string each tick and compares the plain text, as before): each half's attributed text, width and chosen
// drop are kept with what made them (the three drops' plain strings, the heat and Low Power Mode that colour its symbols, the size and the room), so a tick whose inputs did not
// change costs three snprintf calls and a compare instead of up to three attributed strings, symbol images and text measurements; a label is set when its attributed text is
// a new one, which also recolours the battery symbol when only Low Power Mode changed. The second lines and the accessibility label are compared before they are built or set
typedef struct { char s[4][160]; int thermal, lpm, expanded; CGFloat size, room; } vit_half_key;
static int g_vit_cache = -1;
static vit_half_key g_hk[2]; static BOOL g_hk_ok[2]; static NSString *g_hs[2]; static NSAttributedString *g_ha[2]; static CGFloat g_hw[2];
static NSString *g_c2s[2]; static CGFloat g_c2size[2], g_c2w[2]; static NSAttributedString *g_c2a[2];
static NSAttributedString *g_p1l, *g_p1r, *g_p2l, *g_p2r;   // with the cache: the attributed texts last set
static int g_cache_hits, g_cache_builds;
static BOOL vit_cache_on(void) {
    if (g_vit_cache < 0) { const char *e = getenv("DM_VITALS_CACHE"); g_vit_cache = !e || atoi(e) != 0; }
    return g_vit_cache;
}
static void vit_texts_reset(void) {   // the next place sets every label again
    g_t1l = g_t1r = g_t2l = g_t2r = nil; g_p1l = g_p1r = g_p2l = g_p2r = nil;
    g_hk_ok[0] = g_hk_ok[1] = NO; g_c2s[0] = g_c2s[1] = nil;
}

static void vit_time(void) {
    time_t now_min = time(NULL) / 60;
    if (g_fmt && g_time[0] && now_min == g_time_min) return;
    if (!g_fmt) {
        g_fmt = [NSDateFormatter new];
        NSString *f = [NSDateFormatter dateFormatFromTemplate:@"jmm" options:0 locale:NSLocale.currentLocale] ?: @"H:mm";
        f = [[f stringByReplacingOccurrencesOfString:@"a" withString:@""] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];   // the 12- or 24-hour setting, no AM/PM, as the status bar
        g_fmt.dateFormat = f;
    }
    strlcpy(g_time, [g_fmt stringFromDate:NSDate.date].UTF8String ?: "", sizeof g_time);
    g_time_min = now_min;
}
static void vit_battery_watch(int on) {
    if (on == g_bat_watch) return;
    g_bat_watch = on;
    if (on) UIDevice.currentDevice.batteryMonitoringEnabled = YES;
}
static int vit_ram_mb(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return (int)(info.phys_footprint / (1024ULL * 1024ULL));
}
static void vit_device(void) {   // main thread
    NSProcessInfoThermalState t = NSProcessInfo.processInfo.thermalState;
    g_dev.thermal = (int)t <= 3 ? (int)t : -1;
    UIDevice *d = UIDevice.currentDevice; float l = d.batteryMonitoringEnabled ? d.batteryLevel : -1; UIDeviceBatteryState s = d.batteryState;
    g_dev.bat_pct = l < 0 ? -1 : (int)lroundf(l * 100);
    g_dev.bat_state = s == UIDeviceBatteryStateUnplugged ? 1 : s == UIDeviceBatteryStateCharging ? 2 : s == UIDeviceBatteryStateFull ? 3 : 0;
    g_dev.lpm = NSProcessInfo.processInfo.lowPowerModeEnabled;
    if (g_expanded) g_dev.ram_mb = vit_ram_mb();
    vit_time(); g_dev.time = g_time;
}
static void vit_read(void) {
    nvn_vitals v;
    if (dm_vitals_read(&v)) g_last = v;
    g_fresh = nvn_vitals_fresh(&g_last, now_ns());
    int fps = g_fresh ? (g_last.fps10 + 5) / 10 : -1, w10 = g_fresh && g_last.cpu_mw >= 0 ? (g_last.cpu_mw + 50) / 100 : -1;
    nvn_vitals_smooth_step(&g_smooth, fps, w10, &g_fps, &g_w10);
    g_shown = nvn_vitals_shown_step(&g_smooth, &g_last, g_fresh);
    if (g_fresh) {
        nvn_vitals_hist_push(&g_hist, g_last.fps10, g_last.max_gap_100us);
        if (g_bench.active) nvn_vitals_bench_push(&g_bench, &g_last, g_dev.thermal);
    }
}

// The attributed text: 🌡 becomes the thermometer symbol (its fill steps with the state; cyan at Cool and Warm, coral at Hot and Too hot), ▮ the battery symbol
// (yellow in Low Power Mode, as iOS draws it); everything else white, digits that do not jitter
static NSAttributedString *vit_text(NSString *s, CGFloat size, BOOL second) {
    UIFont *f = dm_ui_mono_digits(size, second ? UIFontWeightMedium : UIFontWeightSemibold);
    NSMutableAttributedString *a = [NSMutableAttributedString new];
    NSDictionary *base = @{NSFontAttributeName: f, NSForegroundColorAttributeName: second ? [UIColor colorWithWhite:1 alpha:0.8] : UIColor.whiteColor};
    NSScanner *sc = [NSScanner scannerWithString:s]; sc.charactersToBeSkipped = nil;
    NSCharacterSet *marks = [NSCharacterSet characterSetWithCharactersInString:@"🌡▮"];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithFont:f scale:UIImageSymbolScaleSmall];
    while (!sc.atEnd) {
        NSString *run = nil;
        if ([sc scanUpToCharactersFromSet:marks intoString:&run] && run.length) [a appendAttributedString:[[NSAttributedString alloc] initWithString:run attributes:base]];
        if (sc.atEnd) break;
        NSRange r = [s rangeOfComposedCharacterSequenceAtIndex:sc.scanLocation];
        NSString *m = [s substringWithRange:r]; sc.scanLocation = NSMaxRange(r);
        NSString *name; UIColor *tint;
        if ([m isEqualToString:@"🌡"]) {
            int t = g_dev.thermal; name = t <= 0 ? @"thermometer.low" : t == 1 ? @"thermometer.medium" : @"thermometer.high"; tint = t >= 2 ? vit_coral() : vit_cyan();
        } else {
            int p = g_dev.bat_pct; name = p >= 88 ? @"battery.100percent" : p >= 63 ? @"battery.75percent" : p >= 38 ? @"battery.50percent" : p >= 13 ? @"battery.25percent" : @"battery.0percent";
            tint = g_dev.lpm ? UIColor.systemYellowColor : UIColor.whiteColor;
        }
        UIImage *img = [[UIImage systemImageNamed:name withConfiguration:cfg] imageWithTintColor:tint renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (!img) { [a appendAttributedString:[[NSAttributedString alloc] initWithString:m attributes:base]]; continue; }
        NSTextAttachment *at = [NSTextAttachment textAttachmentWithImage:img];
        at.bounds = CGRectMake(0, f.descender * 0.6, img.size.width, img.size.height);
        NSMutableAttributedString *as = [[NSAttributedString attributedStringWithAttachment:at] mutableCopy];
        [as addAttributes:base range:NSMakeRange(0, as.length)];
        [a appendAttributedString:as];
    }
    return a;
}
static CGFloat vit_width(NSAttributedString *a) { return ceil([a boundingRectWithSize:CGSizeMake(1e4, 100) options:NSStringDrawingUsesLineFragmentOrigin context:nil].size.width); }

static CGFloat vit_size(void) {   // 13 pt; 15 pt at the player's accessibility text sizes (the app's setting, not the window's forced Small)
    return UIContentSizeCategoryIsAccessibilityCategory(UIApplication.sharedApplication.preferredContentSizeCategory) ? 15 : 13;
}

// One half: its strings from drop 0 to maxDrop, the first that fits `room` (text plus 8 pt a side); the last when none does
static NSString *vit_fit_cached(int left, CGFloat room, CGFloat size, NSAttributedString **out, CGFloat *w) {
    vit_half_key k; memset(&k, 0, sizeof k);   // padding zeroed: the key compares with memcmp
    int maxDrop = g_expanded ? 3 : 2;
    for (int drop = 0; drop <= maxDrop; drop++) {
        if (g_expanded) {
            if (left) nvn_vitals_left_expanded(k.s[drop], sizeof k.s[drop], &g_last, g_fps, g_shown, g_w10, g_fresh, vit_eff_level() == 2, drop);
            else nvn_vitals_right_expanded(k.s[drop], sizeof k.s[drop], &g_last, g_fresh, &g_dev, drop);
        } else {
            if (left) nvn_vitals_left(k.s[drop], sizeof k.s[drop], &g_last, g_fps, g_shown, g_w10, g_fresh, vit_eff_level() == 2, drop);
            else nvn_vitals_right(k.s[drop], sizeof k.s[drop], &g_dev, drop);
        }
    }
    k.thermal = g_dev.thermal; k.lpm = g_dev.lpm; k.expanded = g_expanded; k.size = size; k.room = room;
    if (g_hk_ok[left] && !memcmp(&k, &g_hk[left], sizeof k)) { g_cache_hits++; *out = g_ha[left]; *w = g_hw[left]; return g_hs[left]; }
    g_cache_builds++;
    NSString *s = nil;
    for (int drop = 0; drop <= maxDrop; drop++) {
        s = @(k.s[drop]);
        NSAttributedString *a = vit_text(s, size, NO); CGFloat aw = vit_width(a);
        *out = a; *w = aw;
        if (aw + 16 <= room) break;
    }
    g_hk[left] = k; g_hk_ok[left] = YES; g_hs[left] = s; g_ha[left] = *out; g_hw[left] = *w;
    return s;
}
static NSString *vit_fit(int left, CGFloat room, CGFloat size, NSAttributedString **out, CGFloat *w) {
    if (vit_cache_on()) return vit_fit_cached(left, room, size, out, w);
    char b[160]; NSString *s = nil;
    int maxDrop = g_expanded ? 3 : 2;
    for (int drop = 0; drop <= maxDrop; drop++) {
        if (g_expanded) {
            if (left) nvn_vitals_left_expanded(b, sizeof b, &g_last, g_fps, g_shown, g_w10, g_fresh, vit_eff_level() == 2, drop);
            else nvn_vitals_right_expanded(b, sizeof b, &g_last, g_fresh, &g_dev, drop);
        } else {
            if (left) nvn_vitals_left(b, sizeof b, &g_last, g_fps, g_shown, g_w10, g_fresh, vit_eff_level() == 2, drop);
            else nvn_vitals_right(b, sizeof b, &g_dev, drop);
        }
        s = @(b);
        NSAttributedString *a = vit_text(s, size, NO); CGFloat aw = vit_width(a);
        *out = a; *w = aw;
        if (aw + 16 <= room) break;
    }
    return s;
}

static void vit_accessibility(void) {   // one element, read in words on focus; it never speaks by itself
    NSMutableArray *p = [NSMutableArray array];
    if (g_fresh && g_fps >= 0) [p addObject:[NSString stringWithFormat:@"%d frames per second%@", g_fps, g_last.capped ? @", capped" : @""]];
    if (g_fresh && g_w10 >= 0) [p addObject:[NSString stringWithFormat:@"CPU power %d.%d watts", g_w10 / 10, g_w10 % 10]];
    if (g_expanded && g_fresh && g_last.gpu_busy_pm >= 0) [p addObject:[NSString stringWithFormat:@"GPU %d percent", (g_last.gpu_busy_pm + 5) / 10]];
    const char *h = nvn_vitals_heat_word(g_dev.thermal); if (h) [p addObject:@(h)];
    if (g_dev.bat_pct >= 0) [p addObject:[NSString stringWithFormat:@"Battery %d percent%@", g_dev.bat_pct, g_dev.bat_state == 2 ? @", charging" : @""]];
    if (g_expanded && g_dev.ram_mb > 0) {
        if (g_dev.ram_mb >= 1024) { int gb10 = (g_dev.ram_mb * 10 + 512) / 1024; [p addObject:[NSString stringWithFormat:@"RAM %d.%d gigabytes", gb10 / 10, gb10 % 10]]; }
        else [p addObject:[NSString stringWithFormat:@"RAM %d megabytes", g_dev.ram_mb]];
    } else if (g_time[0]) [p addObject:@(g_time)];
    NSString *label = [p componentsJoinedByString:@". "];
    if (vit_cache_on() && [label isEqualToString:g_view.accessibilityLabel]) return;
    g_view.accessibilityLabel = label;
}

static void vit_place(void) {   // main thread: fit both halves into the row, either side of − (≡) + (or expanded across the top when touch controls are hidden)
    if (!g_view || g_view.hidden) return;
    g_place_gen++;
    CGFloat size = vit_size(), h1 = round(size * 1.7), u = g_u;
    CGFloat y = g_expanded ? floor(CGRectGetMinY(g_row) + 6) : floor(CGRectGetMinY(g_row) + 22 * u - h1 / 2);
    CGFloat lx = g_expanded ? floor(CGRectGetMinX(g_row) + 12) : floor(CGRectGetMinX(g_row) + 130 * u);
    CGFloat rx = g_expanded ? ceil(CGRectGetMaxX(g_row) - 12) : ceil(CGRectGetMaxX(g_row) - 130 * u);
    BOOL center = !CGRectIsEmpty(g_center);
    CGFloat lroom = (center ? CGRectGetMinX(g_center) - 8 : CGRectGetMidX(g_row) - 4) - lx, rroom = rx - (center ? CGRectGetMaxX(g_center) + 8 : CGRectGetMidX(g_row) + 4);
    NSAttributedString *la, *ra; CGFloat lw, rw;
    NSString *ls = vit_fit(1, lroom, size, &la, &lw), *rs = vit_fit(0, rroom, size, &ra, &rw);
    char b2[96]; NSString *l2 = @"", *r2 = @"";
    int eff = vit_eff_level();
    if (!g_expanded && eff == 2) {
        nvn_vitals_left2(b2, sizeof b2, &g_last, g_fresh); l2 = @(b2);
        nvn_vitals_right2(b2, sizeof b2, &g_last, g_fresh); r2 = @(b2);
    }
    if ((g_expanded || eff == 2) && &dm_menu_net_status) {
        char nt[96] = {0}, ns[160] = {0};
        if (dm_menu_net_status(nt, (int)sizeof nt, ns, (int)sizeof ns) && nt[0]) {
            NSString *badge = nil;
            if (strstr(nt, "ZeroTier")) badge = @"ZT";
            else if (strstr(nt, "AWDL")) badge = @"AWDL";
            else if (strstr(nt, "LAN")) badge = @"LAN";
            if (badge) {
                NSString *extra = ns[0] ? [NSString stringWithFormat:@"%@ · %s", badge, ns] : badge;
                if (extra.length > 36) extra = badge;
                r2 = r2.length ? [NSString stringWithFormat:@"%@ · %@", r2, badge] : extra;
            }
        }
    }
    CGFloat size2 = size - 2, h2 = l2.length || r2.length ? round(size2 * 1.5) : 0;
    NSAttributedString *la2, *ra2; CGFloat lw2, rw2;
    DmVitalsPill *L = g_view.left, *R = g_view.right;
    if (vit_cache_on()) {
        NSString *t2[2] = {l2, r2}; NSAttributedString *a2[2]; CGFloat w2[2];
        for (int i = 0; i < 2; i++) {
            if (!g_c2s[i] || g_c2size[i] != size2 || ![t2[i] isEqualToString:g_c2s[i]]) {
                g_c2a[i] = t2[i].length ? vit_text(t2[i], size2, YES) : nil; g_c2w[i] = g_c2a[i] ? vit_width(g_c2a[i]) : 0; g_c2s[i] = t2[i]; g_c2size[i] = size2;
            }
            a2[i] = g_c2a[i]; w2[i] = g_c2w[i];
        }
        la2 = a2[0]; ra2 = a2[1]; lw2 = w2[0]; rw2 = w2[1];
        if (la != g_p1l) { L.line1.attributedText = la; g_p1l = la; }
        if (ra != g_p1r) { R.line1.attributedText = ra; g_p1r = ra; }
        if (la2 != g_p2l || !g_t2l) { L.line2.attributedText = la2; g_p2l = la2; g_t2l = l2; }
        if (ra2 != g_p2r || !g_t2r) { R.line2.attributedText = ra2; g_p2r = ra2; g_t2r = r2; }
    } else {
        la2 = l2.length ? vit_text(l2, size2, YES) : nil; ra2 = r2.length ? vit_text(r2, size2, YES) : nil;
        lw2 = la2 ? vit_width(la2) : 0; rw2 = ra2 ? vit_width(ra2) : 0;
        if (![ls isEqualToString:g_t1l]) { L.line1.attributedText = la; g_t1l = ls; }
        if (![rs isEqualToString:g_t1r]) { R.line1.attributedText = ra; g_t1r = rs; }
        if (![l2 isEqualToString:g_t2l]) { L.line2.attributedText = la2; g_t2l = l2; }
        if (![r2 isEqualToString:g_t2r]) { R.line2.attributedText = ra2; g_t2r = r2; }
    }
    BOOL showSpark = (g_expanded || eff == 2) && g_hist.count >= 2 && (lw + 52 <= lroom);
    CGFloat sparkReserve = showSpark ? 44 : 0;
    CGFloat lW = MIN(MAX(lw + sparkReserve, lw2) + 16, MAX(lroom, 0)), rW = MIN(MAX(rw, rw2) + 16, MAX(rroom, 0)), H = h1 + h2;
    L.frame = CGRectMake(lx, y, lW, H); R.frame = CGRectMake(rx - rW, y, rW, H);
    L.line1.frame = CGRectMake(8, 0, lW - 16 - sparkReserve, h1); R.line1.frame = CGRectMake(8, 0, rW - 16, h1); R.line1.textAlignment = NSTextAlignmentRight;
    L.line2.frame = CGRectMake(8, h1 - 3, lW - 16, h2); R.line2.frame = CGRectMake(8, h1 - 3, rW - 16, h2); R.line2.textAlignment = NSTextAlignmentRight;
    L.line2.hidden = !la2; R.line2.hidden = !ra2;
    if (showSpark && L.sparkline) {
        CGFloat sw = 40, sh = 12;
        CGFloat sx = lW - 8 - sw;
        CGFloat sy = floor((h1 - sh) * 0.5);
        UIBezierPath *path = [UIBezierPath bezierPath];
        BOOL spike = NO;
        int cnt = g_hist.count;
        for (int i = 0; i < cnt; i++) {
            int f10 = 0, g100 = 0;
            nvn_vitals_hist_at(&g_hist, i, &f10, &g100);
            if (g100 > 330) spike = YES;
            CGFloat clamped = (CGFloat)MIN(MAX(g100, 100), 500);
            CGFloat norm = (clamped - 100.0) / 400.0;   // 0 at 10 ms (bottom), 1 at 50 ms (top)
            CGFloat px = (cnt > 1) ? ((CGFloat)i / (CGFloat)(cnt - 1)) * sw : sw;
            CGFloat py = sh - norm * sh;
            if (i == 0) [path moveToPoint:CGPointMake(px, py)];
            else [path addLineToPoint:CGPointMake(px, py)];
        }
        L.sparkline.frame = CGRectMake(sx, sy, sw, sh);
        L.sparkline.path = path.CGPath;
        L.sparkline.strokeColor = (spike ? vit_coral() : vit_cyan()).CGColor;
        L.sparkline.hidden = NO;
    } else if (L.sparkline) {
        L.sparkline.hidden = YES;
    }
    R.hidden = !ra.length;
    vit_accessibility();
}

static void vit_tick(void) {
    vit_device();
    vit_read();
    int eff = vit_eff_level();
    if (eff && !g_menu && g_view && !g_view.hidden) vit_place();
    if (g_menu) [NSNotificationCenter.defaultCenter postNotificationName:DmVitalsTickNotification object:nil];
}
static void vit_peek_fire(void);
static void vit_arm_peek_timer(void) {
    [g_peek_timer invalidate]; g_peek_timer = nil;
    if (UIAccessibilityIsVoiceOverRunning() || UIAccessibilityIsSwitchControlRunning()) return;
    if ((g_peek_on || g_peek_temp) && !g_menu && g_fg && !g_bench.active && vit_eff_level() > 0) {
        g_peek_timer = [NSTimer timerWithTimeInterval:k_vitals_peek_s repeats:NO block:^(NSTimer *t) { (void)t; vit_peek_fire(); }];
        g_peek_timer.tolerance = 0.15;
        [NSRunLoop.mainRunLoop addTimer:g_peek_timer forMode:NSRunLoopCommonModes];
    }
}
static void vit_peek_fire(void) {
    g_peek_timer = nil;
    if (g_menu || g_bench.active || UIAccessibilityIsVoiceOverRunning() || UIAccessibilityIsSwitchControlRunning()) {
        return;
    }
    uint64_t gen = ++g_peek_gen;
    if (!g_view || g_view.hidden) {
        g_peek_on = 0; g_peek_temp = 0;
        vit_sync();
        return;
    }
    [UIView animateWithDuration:0.35 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        g_view.alpha = 0.0;
    } completion:^(BOOL finished) {
        (void)finished;
        if (gen == g_peek_gen) {
            g_peek_on = 0; g_peek_temp = 0; g_view.alpha = 1.0;
            vit_sync();
        }
    }];
}
static void vit_timer_update(void) {   // the one 1 s timer: only while Vitals is visible over the game, a benchmark runs, or the menu is open, in the foreground
    int eff = vit_eff_level();
    int show_over_game = (eff > 0) && (g_peek_on || g_peek_temp || g_bench.active) && !g_menu;
    int want = (show_over_game || g_menu || g_bench.active) && g_fg;
    vit_battery_watch((show_over_game || g_menu || g_bench.active) ? 1 : 0);
    if (want && !g_timer) {
        g_timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) { (void)t; vit_tick(); }];
        g_timer.tolerance = 0.2;   // iOS may bundle the wakeup with others
        [NSRunLoop.mainRunLoop addTimer:g_timer forMode:NSRunLoopCommonModes];
        vit_tick();
    } else if (!want && g_timer) { [g_timer invalidate]; g_timer = nil; }
}
static void vit_sync(void) {
    int eff = vit_eff_level();
    int show_over_game = (eff > 0) && (g_peek_on || g_peek_temp || g_bench.active) && !g_menu;
    BOOL was_hidden = g_view ? g_view.hidden : YES;
    if (g_view) {
        if (show_over_game) {
            [g_view.layer removeAllAnimations];
            g_view.alpha = 1.0;
        }
        g_view.hidden = !show_over_game;
    }
    dm_vitals_level_set(show_over_game ? eff : (g_menu ? g_level : 0));
    vit_timer_update();
    if (show_over_game) {
        if (was_hidden) { vit_device(); vit_read(); vit_place(); }
        vit_arm_peek_timer();
    } else {
        [g_peek_timer invalidate]; g_peek_timer = nil;
    }
}

UIView *dm_vitals_view(void) {
    if (g_view) return g_view;
    g_view = [DmVitalsView new];
    g_view.userInteractionEnabled = NO; g_view.backgroundColor = UIColor.clearColor;
    g_view.left = [DmVitalsPill new]; g_view.right = [DmVitalsPill new];
    [g_view addSubview:g_view.left]; [g_view addSubview:g_view.right];
    g_view.isAccessibilityElement = YES; g_view.accessibilityTraits = UIAccessibilityTraitUpdatesFrequently | UIAccessibilityTraitStaticText;
    g_view.hidden = YES;
    for (NSNotificationName nm in @[UIAccessibilityReduceTransparencyStatusDidChangeNotification, UIAccessibilityDarkerSystemColorsStatusDidChangeNotification])
        [NSNotificationCenter.defaultCenter addObserverForName:nm object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            (void)n; g_view.left.layer.backgroundColor = g_view.right.layer.backgroundColor = vit_fill().CGColor; }];
    for (NSNotificationName nm in @[NSSystemClockDidChangeNotification, NSCurrentLocaleDidChangeNotification])
        [NSNotificationCenter.defaultCenter addObserverForName:nm object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; g_fmt = nil; g_time_min = -1; }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIContentSizeCategoryDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n; vit_texts_reset(); vit_place(); }];
    for (NSNotificationName nm in @[UIAccessibilityVoiceOverStatusDidChangeNotification, UIAccessibilitySwitchControlStatusDidChangeNotification])
        [NSNotificationCenter.defaultCenter addObserverForName:nm object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            (void)n; vit_arm_peek_timer(); }];
    return g_view;
}
void dm_vitals_set_level(int level) {
    level = level < 0 ? 0 : level > 2 ? 2 : level;
    if (level != g_level) LOG("front end: Vitals %s", level == 2 ? "on (Detailed)" : level ? "on" : "off");
    g_level = level;
    g_peek_temp = 0;
    g_peek_gen++;
    g_peek_on = (g_level > 0) ? 1 : 0;
    if (g_level == 0) { [g_peek_timer invalidate]; g_peek_timer = nil; }
    vit_texts_reset();
    vit_sync();
    if (level && !g_menu) { vit_device(); vit_read(); vit_place(); }
}
int dm_vitals_get_level(void) { return g_level; }
void dm_vitals_layout(CGRect row, CGFloat u, CGRect center) { g_row = row; g_u = u; g_center = center; g_t1l = g_t1r = nil; g_p1l = g_p1r = nil; vit_place(); }
void dm_vitals_set_expanded(int expanded) {
    expanded = !!expanded;
    if (expanded == g_expanded) return;
    g_expanded = expanded;
    vit_texts_reset();
    if (vit_eff_level() && !g_menu && g_view && !g_view.hidden) {
        if (expanded) g_dev.ram_mb = vit_ram_mb();
        vit_place();
    }
}
void dm_vitals_menu_open(int open) {
    open = !!open; if (open == g_menu) return;
    g_menu = open; dm_vitals_menu_set(open);
    if (open) {
        g_peek_temp = 0;
        g_peek_gen++;
    } else {
        vit_texts_reset();
        if (g_level > 0) { g_peek_on = 1; g_peek_gen++; }
    }
    vit_sync();
    if (!open && vit_eff_level() && g_view && !g_view.hidden) vit_place();
}
void dm_vitals_foreground(int fg) {
    g_fg = !!fg;
    if (g_fg && g_level > 0) { g_peek_on = 1; g_peek_gen++; }
    vit_sync();
    if (!fg && g_cache_hits + g_cache_builds) { LOG("front end: Vitals text: %d halves reused, %d built (DM_VITALS_CACHE)", g_cache_hits, g_cache_builds); g_cache_hits = g_cache_builds = 0; }   // each trip away from the game
}
void dm_vitals_peek(int force_if_off) {
    g_peek_gen++;
    if (g_view) { [g_view.layer removeAllAnimations]; g_view.alpha = 1.0; }
    if (g_level > 0) g_peek_on = 1;
    else if (force_if_off) g_peek_temp = 1;
    vit_texts_reset();
    uint64_t placeBefore = g_place_gen;
    vit_sync();
    if (vit_eff_level() > 0 && !g_menu) {
        if (g_place_gen == placeBefore) { vit_device(); vit_read(); }
        uint64_t beforeLayout = g_place_gen;
        if (g_view.superview) { [g_view.superview setNeedsLayout]; [g_view.superview layoutIfNeeded]; }
        if (g_place_gen == beforeLayout && g_place_gen == placeBefore) vit_place();
    }
}
void dm_vitals_hide_peek(void) {
    if (g_bench.active || UIAccessibilityIsVoiceOverRunning() || UIAccessibilityIsSwitchControlRunning()) return;
    [g_peek_timer invalidate]; g_peek_timer = nil;
    g_peek_gen++;
    g_peek_on = 0;
    g_peek_temp = 0;
    if (g_view) { [g_view.layer removeAllAnimations]; g_view.alpha = 1.0; }
    vit_sync();
}
int dm_vitals_is_peeking(void) {
    return (g_view && !g_view.hidden && !g_menu && (g_peek_on || g_peek_temp)) ? 1 : 0;
}
const char *dm_vitals_compact_text(int drop) {
    static char b[160];
    if (!g_timer) { vit_device(); vit_read(); }   // a read before the first tick
    nvn_vitals_compact(b, sizeof b, &g_last, g_fps, g_shown, g_fresh, &g_dev, drop);
    return b;
}
int dm_vitals_thermal(void) { return g_dev.thermal; }
int dm_vitals_battery(void) { return g_dev.bat_pct; }
int dm_vitals_timer_running(void) { return g_timer != nil; }
void dm_vitals_bench_start(void) {
    nvn_vitals_bench_start(&g_bench, NVN_VITALS_HIST_N);
    dm_vitals_peek(1);
}
int dm_vitals_bench_status(char *out_title, int title_cap, char *out_sub, int sub_cap) {
    if (out_title && title_cap > 0) out_title[0] = 0;
    if (out_sub && sub_cap > 0) out_sub[0] = 0;
    if (g_bench.active) {
        if (out_title && title_cap > 0) snprintf(out_title, (size_t)title_cap, "Benchmarking (%d/%d s)…", g_bench.count, g_bench.target);
        if (out_sub && sub_cap > 0) snprintf(out_sub, (size_t)sub_cap, "Keep playing for a 30 s summary");
        return 1;
    }
    if (g_bench.done) {
        if (out_title && title_cap > 0) snprintf(out_title, (size_t)title_cap, "30 s Benchmark · Done");
        if (out_sub && sub_cap > 0) nvn_vitals_bench_format(&g_bench, out_sub, (size_t)sub_cap);
        return 2;
    }
    if (out_title && title_cap > 0) snprintf(out_title, (size_t)title_cap, "30 s Benchmark");
    if (out_sub && sub_cap > 0) snprintf(out_sub, (size_t)sub_cap, "Measures avg FPS, low FPS, peak power & heat");
    return 0;
}
