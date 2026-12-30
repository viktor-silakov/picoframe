// Compact Objective-C macOS FFI bridge for TailRemote (displays, permissions,
// clipboard, CGEvent input injection, power management, virtual displays,
// ScreenCaptureKit + VideoToolbox + AudioToolbox Opus encoder).

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

int32_t tr_mac_tune_udp_socket(int32_t fd) {
    if (fd < 0) return -1;
    const int sizes[3] = { 1048576, 524288, 262144 };
    int ok = 0;
    for (int i = 0; i < 3; i++) {
        int sz = sizes[i];
        if (setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sz, sizeof(sz)) == 0) {
            ok = 1;
            break;
        }
    }
    for (int i = 0; i < 3; i++) {
        int sz = sizes[i];
        if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sz, sizeof(sz)) == 0) {
            break;
        }
    }
    return ok ? 0 : -1;
}

// ── Displays ────────────────────────────────────────────────────────────────

#define TR_MAX_DISPLAYS 32
#define TR_DISPLAY_QUERY_MS 1500

typedef struct {
    uint32_t id, w, h, scale_x100, hz, primary;
} TrDisplayRow;

// macOS can take many seconds to answer display queries when its display services are stuck.
// The host has one main loop, so ask on another thread and wait only briefly.
static os_unfair_lock g_disp_lock = OS_UNFAIR_LOCK_INIT;
static TrDisplayRow g_disp_latest[TR_MAX_DISPLAYS]; // guarded by g_disp_lock
static int32_t g_disp_latest_count = -1;            // guarded by g_disp_lock
static bool g_disp_busy = false;                    // guarded by g_disp_lock
static dispatch_group_t g_disp_group = nil;         // guarded by g_disp_lock
static int64_t g_disp_start_ms = 0;                 // guarded by g_disp_lock
static int64_t g_disp_last_ok_ms = 0;               // guarded by g_disp_lock
static TrDisplayRow g_disp_view[TR_MAX_DISPLAYS];   // guarded by g_disp_lock
static int32_t g_disp_view_count = -1;              // guarded by g_disp_lock

static const int64_t TR_DISPLAY_CACHE_TTL_MS = 500;

static void tr_disp_invalidate_cache(void) {
    os_unfair_lock_lock(&g_disp_lock);
    g_disp_last_ok_ms = 0;
    os_unfair_lock_unlock(&g_disp_lock);
}

static int64_t tr_disp_mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ((int64_t)ts.tv_sec * 1000LL) + ((int64_t)ts.tv_nsec / 1000000LL);
}

static void tr_read_display(CGDirectDisplayID did, TrDisplayRow *row) {
    CGRect bounds = CGDisplayBounds(did);
    uint32_t w = bounds.size.width > 0.0 ? (uint32_t)llround(bounds.size.width) : 0;
    uint32_t h = bounds.size.height > 0.0 ? (uint32_t)llround(bounds.size.height) : 0;
    uint32_t scale_x100 = 100;
    uint32_t hz = 60;

    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(did);
    if (mode != NULL) {
        size_t pw = CGDisplayModeGetPixelWidth(mode);
        if (w == 0) w = (uint32_t)CGDisplayModeGetWidth(mode);
        if (h == 0) h = (uint32_t)CGDisplayModeGetHeight(mode);
        if (bounds.size.width > 0.0 && pw > 0) {
            scale_x100 = (uint32_t)llround(((double)pw * 100.0) / bounds.size.width);
        }
        double rate = CGDisplayModeGetRefreshRate(mode);
        if (rate > 0.0) {
            hz = (uint32_t)llround(rate);
        }
        CGDisplayModeRelease(mode);
    }

    *row = (TrDisplayRow){ (uint32_t)did, w, h, scale_x100, hz, (did == CGMainDisplayID()) ? 1u : 0u };
}

/// Refreshes the display list. When a recent snapshot exists, refreshes asynchronously
/// without blocking the 2 ms host media loop; on cold start or explicit invalidation,
/// waits up to TR_DISPLAY_QUERY_MS while sharing budget across concurrent callers.
int32_t tr_mac_display_count(void) {
    int64_t now_ms = tr_disp_mono_ms();
    dispatch_group_t wait_group = nil;
    bool should_dispatch = false;
    int64_t wait_ms = 0;

    os_unfair_lock_lock(&g_disp_lock);
    bool have_cache = (g_disp_latest_count >= 0);
    bool cache_fresh = have_cache && g_disp_last_ok_ms > 0 && (now_ms - g_disp_last_ok_ms) < TR_DISPLAY_CACHE_TTL_MS;
    if (!cache_fresh) {
        if (!g_disp_busy) {
            g_disp_busy = true;
            g_disp_start_ms = now_ms;
            dispatch_group_t grp = dispatch_group_create();
            dispatch_group_enter(grp);
            g_disp_group = grp;
            wait_group = grp;
            should_dispatch = true;
            // Non-blocking background refresh when a warm snapshot exists; wait on cold start or explicit invalidation.
            wait_ms = (have_cache && g_disp_last_ok_ms > 0) ? 0 : (int64_t)TR_DISPLAY_QUERY_MS;
        } else if (g_disp_group != nil && (!have_cache || g_disp_last_ok_ms == 0)) {
            int64_t elapsed = now_ms - g_disp_start_ms;
            if (elapsed < (int64_t)TR_DISPLAY_QUERY_MS) {
                wait_group = g_disp_group;
                wait_ms = (int64_t)TR_DISPLAY_QUERY_MS - elapsed;
            }
        }
    }
    os_unfair_lock_unlock(&g_disp_lock);

    if (should_dispatch) {
        dispatch_group_t active_group = wait_group;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            CGDirectDisplayID ids[TR_MAX_DISPLAYS];
            TrDisplayRow rows[TR_MAX_DISPLAYS];
            uint32_t count = 0;
            bool ok = CGGetActiveDisplayList(TR_MAX_DISPLAYS, ids, &count) == kCGErrorSuccess;
            if (count > TR_MAX_DISPLAYS) count = TR_MAX_DISPLAYS;
            for (uint32_t i = 0; ok && i < count; i++) tr_read_display(ids[i], &rows[i]);

            os_unfair_lock_lock(&g_disp_lock);
            if (ok) {
                memcpy(g_disp_latest, rows, count * sizeof(TrDisplayRow));
                g_disp_last_ok_ms = tr_disp_mono_ms();
            }
            g_disp_latest_count = ok ? (int32_t)count : -1;
            g_disp_busy = false;
            dispatch_group_t old_group = g_disp_group;
            g_disp_group = nil;
            os_unfair_lock_unlock(&g_disp_lock);

            dispatch_group_leave(active_group);
            (void)old_group;
        });
    }

    if (wait_group != nil && wait_ms > 0) {
        dispatch_group_wait(wait_group, dispatch_time(DISPATCH_TIME_NOW, wait_ms * (int64_t)NSEC_PER_MSEC));
    }

    os_unfair_lock_lock(&g_disp_lock);
    g_disp_view_count = g_disp_latest_count;
    memcpy(g_disp_view, g_disp_latest, sizeof(g_disp_view));
    int32_t ret = g_disp_view_count;
    os_unfair_lock_unlock(&g_disp_lock);
    return ret;
}

/// 1 while macOS has not answered the last display query.
int32_t tr_mac_displays_stalled(void) {
    os_unfair_lock_lock(&g_disp_lock);
    bool busy = g_disp_busy;
    os_unfair_lock_unlock(&g_disp_lock);
    return busy ? 1 : 0;
}

/// Reads one row of the list that the last tr_mac_display_count call returned.
int32_t tr_mac_display_info(
    int32_t index,
    uint32_t *id_out,
    uint32_t *w_out,
    uint32_t *h_out,
    uint32_t *scale_x100_out,
    uint32_t *hz_out,
    uint32_t *primary_out
) {
    os_unfair_lock_lock(&g_disp_lock);
    if (index < 0 || index >= g_disp_view_count) {
        os_unfair_lock_unlock(&g_disp_lock);
        return -1;
    }
    TrDisplayRow row = g_disp_view[index];
    os_unfair_lock_unlock(&g_disp_lock);
    if (id_out) *id_out = row.id;
    if (w_out) *w_out = row.w;
    if (h_out) *h_out = row.h;
    if (scale_x100_out) *scale_x100_out = row.scale_x100;
    if (hz_out) *hz_out = row.hz;
    if (primary_out) *primary_out = row.primary;
    return 0;
}

int32_t tr_mac_display_origin(uint32_t display_id, double *x_out, double *y_out) {
    if (display_id == 0) return -1;
    CGRect bounds = CGDisplayBounds((CGDirectDisplayID)display_id);
    if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) return -1;
    if (x_out) *x_out = (double)bounds.origin.x;
    if (y_out) *y_out = (double)bounds.origin.y;
    return 0;
}

// ── Virtual Displays & Display Modes ────────────────────────────────────────

@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic) uint32_t maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property(nonatomic) CGSize sizeInMillimeters;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(CGFloat)rate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic, strong) NSArray<CGVirtualDisplayMode *> *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(nonatomic, readonly) CGDirectDisplayID displayID;
@end

#define TR_MAX_VDISPLAYS 16
#define TR_MAX_SAVED_MODES 32

static os_unfair_lock g_vdisp_lock = OS_UNFAIR_LOCK_INIT;
static struct {
    uint32_t display_id;
    __strong id display;
} g_vdisplays[TR_MAX_VDISPLAYS];
static uint32_t g_vdisp_serial = 1;

static os_unfair_lock g_mode_lock = OS_UNFAIR_LOCK_INIT;
static struct {
    uint32_t display_id;
    CGDisplayModeRef mode;
} g_saved_modes[TR_MAX_SAVED_MODES];

uint32_t tr_mac_virtual_display_create(
    uint32_t width,
    uint32_t height,
    uint32_t ppi,
    uint32_t refresh_hz
) {
    if (width == 0 || height == 0) return 0;
    @autoreleasepool {
        Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
        Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
        Class dispCls = NSClassFromString(@"CGVirtualDisplay");
        if (!descCls || !modeCls || !settingsCls || !dispCls) return 0;

        CGVirtualDisplayDescriptor *desc = [descCls new];
        if (!desc) return 0;
        [desc setDispatchQueue:dispatch_get_main_queue()];
        desc.name = @"TailRemote Display";
        desc.vendorID = 0x5456;
        desc.productID = 1;
        os_unfair_lock_lock(&g_vdisp_lock);
        uint32_t serial = g_vdisp_serial++;
        os_unfair_lock_unlock(&g_vdisp_lock);
        desc.serialNum = serial;
        desc.maxPixelsWide = width > 8192 ? width : 8192;
        desc.maxPixelsHigh = height > 8192 ? height : 8192;
        double effPpi = ppi > 0 ? (double)ppi : 110.0;
        double mmW = ((double)width / effPpi) * 25.4;
        double mmH = ((double)height / effPpi) * 25.4;
        if (mmW < 10.0) mmW = 10.0;
        if (mmH < 10.0) mmH = 10.0;
        desc.sizeInMillimeters = CGSizeMake(mmW, mmH);

        CGVirtualDisplay *disp = [[dispCls alloc] initWithDescriptor:desc];
        if (!disp) return 0;

        CGFloat rate = refresh_hz > 0 ? (CGFloat)refresh_hz : 60.0;
        CGVirtualDisplaySettings *settings = [settingsCls new];
        if (!settings) return 0;
        settings.hiDPI = (ppi >= 160) ? 1u : 0u;
        CGVirtualDisplayMode *mode = [[modeCls alloc] initWithWidth:(NSUInteger)width
                                                             height:(NSUInteger)height
                                                        refreshRate:rate];
        if (!mode) return 0;
        settings.modes = @[mode];
        if (![disp applySettings:settings]) return 0;

        CGDirectDisplayID did = disp.displayID;
        if (did == 0 || did == kCGNullDirectDisplay) return 0;

        os_unfair_lock_lock(&g_vdisp_lock);
        int slot = -1;
        for (int i = 0; i < TR_MAX_VDISPLAYS; i++) {
            if (g_vdisplays[i].display_id == 0) {
                slot = i;
                break;
            }
        }
        if (slot >= 0) {
            g_vdisplays[slot].display_id = (uint32_t)did;
            g_vdisplays[slot].display = disp;
        }
        os_unfair_lock_unlock(&g_vdisp_lock);

        if (slot < 0) return 0;
        tr_disp_invalidate_cache();
        return (uint32_t)did;
    }
}

int32_t tr_mac_virtual_display_destroy(uint32_t display_id) {
    if (display_id == 0) return -1;
    id disp = nil;
    os_unfair_lock_lock(&g_vdisp_lock);
    for (int i = 0; i < TR_MAX_VDISPLAYS; i++) {
        if (g_vdisplays[i].display_id == display_id) {
            disp = g_vdisplays[i].display;
            g_vdisplays[i].display_id = 0;
            g_vdisplays[i].display = nil;
            break;
        }
    }
    os_unfair_lock_unlock(&g_vdisp_lock);
    if (!disp) return -1;
    disp = nil;
    tr_disp_invalidate_cache();
    return 0;
}

int32_t tr_mac_display_set_mode(
    uint32_t display_id,
    uint32_t width,
    uint32_t height,
    int32_t hidpi,
    uint32_t refresh_hz
) {
    if (display_id == 0 || width == 0 || height == 0) return -1;

    CGVirtualDisplay *vdisp = nil;
    os_unfair_lock_lock(&g_vdisp_lock);
    for (int i = 0; i < TR_MAX_VDISPLAYS; i++) {
        if (g_vdisplays[i].display_id == display_id) {
            vdisp = (CGVirtualDisplay *)g_vdisplays[i].display;
            break;
        }
    }
    os_unfair_lock_unlock(&g_vdisp_lock);
    if (vdisp) {
        @autoreleasepool {
            Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
            Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
            if (modeCls && settingsCls) {
                CGFloat rate = refresh_hz > 0 ? (CGFloat)refresh_hz : 60.0;
                CGVirtualDisplaySettings *settings = [settingsCls new];
                CGVirtualDisplayMode *mode = [[modeCls alloc] initWithWidth:(NSUInteger)width
                                                                     height:(NSUInteger)height
                                                                refreshRate:rate];
                if (settings && mode) {
                    settings.hiDPI = (hidpi != 0) ? 1u : 0u;
                    settings.modes = @[mode];
                    if ([vdisp applySettings:settings]) {
                        tr_disp_invalidate_cache();
                        return 0;
                    }
                }
            }
        }
    }

    CGDirectDisplayID did = (CGDirectDisplayID)display_id;
    CGDisplayModeRef orig = CGDisplayCopyDisplayMode(did);
    if (!orig) return -1;

    @autoreleasepool {
        NSDictionary *opts = @{
            (__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES,
        };
        CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, (__bridge CFDictionaryRef)opts);
        if (!modes) {
            CGDisplayModeRelease(orig);
            return -1;
        }

        size_t scale = (hidpi != 0) ? 2 : 1;
        CGRect bounds = CGDisplayBounds(did);
        size_t origW = CGDisplayModeGetWidth(orig);
        size_t origH = CGDisplayModeGetHeight(orig);
        BOOL swap = (origW != origH) &&
                    ((size_t)llround(bounds.size.width) == origH) &&
                    ((size_t)llround(bounds.size.height) == origW);
        size_t targetW = swap ? (size_t)height : (size_t)width;
        size_t targetH = swap ? (size_t)width : (size_t)height;
        double origRate = CGDisplayModeGetRefreshRate(orig);
        double targetRate = refresh_hz > 0 ? (double)refresh_hz : (origRate > 0.0 ? origRate : 60.0);

        CGDisplayModeRef best = NULL;
        bool bestUsable = false;
        double bestDiff = 1e9;

        CFIndex count = CFArrayGetCount(modes);
        for (CFIndex i = 0; i < count; i++) {
            CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
            if (!m) continue;
            if (CGDisplayModeGetWidth(m) != targetW || CGDisplayModeGetHeight(m) != targetH) continue;
            if (CGDisplayModeGetPixelWidth(m) != targetW * scale ||
                CGDisplayModeGetPixelHeight(m) != targetH * scale) {
                continue;
            }
            bool usable = CGDisplayModeIsUsableForDesktopGUI(m);
            double rate = CGDisplayModeGetRefreshRate(m);
            double diff = fabs(rate - targetRate);
            if (!best || (usable && !bestUsable) || (usable == bestUsable && diff < bestDiff)) {
                best = m;
                bestUsable = usable;
                bestDiff = diff;
            }
        }

        if (!best) {
            CFRelease(modes);
            CGDisplayModeRelease(orig);
            return -1;
        }

        CGDisplayModeRetain(best);
        CFRelease(modes);

        CGError err = CGDisplaySetDisplayMode(did, best, NULL);
        CGDisplayModeRelease(best);
        if (err != kCGErrorSuccess) {
            CGDisplayModeRelease(orig);
            return -1;
        }

        os_unfair_lock_lock(&g_mode_lock);
        bool alreadySaved = false;
        int freeSlot = -1;
        for (int i = 0; i < TR_MAX_SAVED_MODES; i++) {
            if (g_saved_modes[i].display_id == display_id) {
                alreadySaved = true;
                break;
            }
            if (freeSlot < 0 && g_saved_modes[i].display_id == 0) {
                freeSlot = i;
            }
        }
        if (!alreadySaved && freeSlot >= 0) {
            g_saved_modes[freeSlot].display_id = display_id;
            g_saved_modes[freeSlot].mode = orig;
            orig = NULL;
        }
        os_unfair_lock_unlock(&g_mode_lock);

        if (orig) CGDisplayModeRelease(orig);
        tr_disp_invalidate_cache();
        return 0;
    }
}

int32_t tr_mac_display_restore_mode(uint32_t display_id) {
    if (display_id == 0) return -1;
    CGDisplayModeRef orig = NULL;
    os_unfair_lock_lock(&g_mode_lock);
    for (int i = 0; i < TR_MAX_SAVED_MODES; i++) {
        if (g_saved_modes[i].display_id == display_id) {
            orig = g_saved_modes[i].mode;
            g_saved_modes[i].display_id = 0;
            g_saved_modes[i].mode = NULL;
            break;
        }
    }
    os_unfair_lock_unlock(&g_mode_lock);
    if (!orig) return -1;

    CGError err = CGDisplaySetDisplayMode((CGDirectDisplayID)display_id, orig, NULL);
    CGDisplayModeRelease(orig);
    if (err == kCGErrorSuccess) {
        tr_disp_invalidate_cache();
        return 0;
    }
    return -1;
}

// ── Permissions ─────────────────────────────────────────────────────────────

int32_t tr_mac_has_screen_recording(void) {
    return CGPreflightScreenCaptureAccess() ? 1 : 0;
}

int32_t tr_mac_has_accessibility(void) {
    return AXIsProcessTrusted() ? 1 : 0;
}

// ── Clipboard ───────────────────────────────────────────────────────────────

static const size_t TR_CLIPBOARD_TEXT_MAX_BYTES = 2 * 1024 * 1024;
static const size_t TR_CLIPBOARD_PNG_MAX_BYTES = 4 * 1024 * 1024;

static BOOL tr_mac_is_png_bytes(const uint8_t *buf, size_t len) {
    static const uint8_t kPngSig[8] = { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };
    return buf != NULL && len >= 8 && memcmp(buf, kPngSig, 8) == 0;
}

static NSData *tr_mac_pasteboard_read_png(NSPasteboard *pb) {
    if (!pb) return nil;
    NSData *png = [pb dataForType:NSPasteboardTypePNG];
    if (png && png.length >= 8 && png.length <= TR_CLIPBOARD_PNG_MAX_BYTES &&
        tr_mac_is_png_bytes((const uint8_t *)png.bytes, png.length)) {
        return png;
    }
    NSData *tiff = [pb dataForType:NSPasteboardTypeTIFF];
    if (tiff && tiff.length > 0 && tiff.length <= 32 * 1024 * 1024) {
        NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiff];
        if (rep) {
            NSData *converted = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            if (converted && converted.length >= 8 && converted.length <= TR_CLIPBOARD_PNG_MAX_BYTES &&
                tr_mac_is_png_bytes((const uint8_t *)converted.bytes, converted.length)) {
                return converted;
            }
        }
    }
    return nil;
}

int64_t tr_mac_clipboard_change_count(void) {
    @autoreleasepool {
        return (int64_t)[[NSPasteboard generalPasteboard] changeCount];
    }
}

int32_t tr_mac_clipboard_get(uint8_t *buf, size_t cap) {
    if (!buf || cap == 0) return -1;
    @autoreleasepool {
        NSString *str = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
        if (!str) return -1;
        NSData *data = [str dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return -1;
        NSUInteger len = data.length;
        if (len > cap || len > (NSUInteger)INT32_MAX) return -1;
        if (len > 0) memcpy(buf, data.bytes, len);
        return (int32_t)len;
    }
}

int32_t tr_mac_clipboard_set(const uint8_t *buf, size_t len) {
    if (!buf && len > 0) return -1;
    @autoreleasepool {
        NSString *str = (len == 0)
            ? @""
            : [[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding];
        if (!str) return -1;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb setString:str forType:NSPasteboardTypeString] ? 0 : -1;
    }
}

int32_t tr_mac_clipboard_get_png(uint8_t *buf, size_t cap) {
    if (!buf || cap == 0) return -1;
    @autoreleasepool {
        NSData *png = tr_mac_pasteboard_read_png([NSPasteboard generalPasteboard]);
        if (!png || png.length == 0) return 0;
        NSUInteger len = png.length;
        if (len > cap || len > (NSUInteger)INT32_MAX) return -1;
        memcpy(buf, png.bytes, len);
        return (int32_t)len;
    }
}

int32_t tr_mac_clipboard_set_png(const uint8_t *buf, size_t len) {
    if (!tr_mac_is_png_bytes(buf, len) || len > TR_CLIPBOARD_PNG_MAX_BYTES) return -1;
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:buf length:len];
        if (!data) return -1;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb setData:data forType:NSPasteboardTypePNG] ? 0 : -1;
    }
}

// ── Input injection ─────────────────────────────────────────────────────────

static os_unfair_lock g_input_lock = OS_UNFAIR_LOCK_INIT;
static uint32_t g_mouse_buttons_mask = 0;
static uint64_t g_last_click_time_ns = 0;
static double g_last_click_x = 0.0;
static double g_last_click_y = 0.0;
static int32_t g_last_click_btn = -1;
static int64_t g_click_state = 1;
static CGEventFlags g_active_mod_flags = 0;

static CGEventFlags tr_mac_modifier_mask_for_keycode(uint16_t keycode) {
    switch (keycode) {
        case 0x38: // ShiftLeft
        case 0x3C: // ShiftRight
            return kCGEventFlagMaskShift;
        case 0x3B: // ControlLeft
        case 0x3E: // ControlRight
            return kCGEventFlagMaskControl;
        case 0x3A: // AltLeft
        case 0x3D: // AltRight
            return kCGEventFlagMaskAlternate;
        case 0x37: // MetaLeft
        case 0x36: // MetaRight
            return kCGEventFlagMaskCommand;
        default:
            return 0;
    }
}

static uint64_t tr_mac_double_click_interval_ns(void) {
    NSTimeInterval sec = [NSEvent doubleClickInterval];
    if (!(sec >= 0.15 && sec <= 1.5)) sec = 0.5;
    return (uint64_t)(sec * 1e9);
}

void tr_mac_mouse_move_flags(double x, double y, uint64_t flags) {
    os_unfair_lock_lock(&g_input_lock);
    uint32_t btns = g_mouse_buttons_mask;
    g_active_mod_flags = (CGEventFlags)flags;
    CGEventFlags modFlags = g_active_mod_flags;
    os_unfair_lock_unlock(&g_input_lock);

    CGEventType type = kCGEventMouseMoved;
    CGMouseButton btn = kCGMouseButtonLeft;
    int64_t otherBtnNum = -1;
    if ((btns & (1u << 0)) != 0) {
        type = kCGEventLeftMouseDragged;
        btn = kCGMouseButtonLeft;
    } else if ((btns & (1u << 1)) != 0) {
        type = kCGEventRightMouseDragged;
        btn = kCGMouseButtonRight;
    } else if (btns != 0) {
        type = kCGEventOtherMouseDragged;
        for (int32_t b = 2; b <= 7; b++) {
            if ((btns & (1u << b)) != 0) {
                btn = (CGMouseButton)b;
                otherBtnNum = b;
                break;
            }
        }
    }
    CGEventRef ev = CGEventCreateMouseEvent(NULL, type, CGPointMake(x, y), btn);
    if (ev) {
        if (otherBtnNum >= 2) {
            CGEventSetIntegerValueField(ev, kCGMouseEventButtonNumber, otherBtnNum);
        }
        CGEventSetFlags(ev, modFlags);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

void tr_mac_mouse_move(double x, double y) {
    os_unfair_lock_lock(&g_input_lock);
    CGEventFlags modFlags = g_active_mod_flags;
    os_unfair_lock_unlock(&g_input_lock);
    tr_mac_mouse_move_flags(x, y, (uint64_t)modFlags);
}

void tr_mac_mouse_button_flags(double x, double y, int32_t button, int32_t down, uint64_t flags) {
    int32_t safeBtn = (button >= 0 && button <= 7) ? button : 2;
    CGMouseButton btn = kCGMouseButtonLeft;
    CGEventType type = down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp;
    uint32_t btnBit = 1u << (uint32_t)safeBtn;
    if (safeBtn == 1) {
        btn = kCGMouseButtonRight;
        type = down ? kCGEventRightMouseDown : kCGEventRightMouseUp;
    } else if (safeBtn >= 2) {
        btn = (CGMouseButton)safeBtn;
        type = down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp;
    }

    uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t dblNs = tr_mac_double_click_interval_ns();
    int64_t clickState = 1;
    CGEventFlags modFlags = (CGEventFlags)flags;

    os_unfair_lock_lock(&g_input_lock);
    if (down) {
        BOOL withinTime = (g_last_click_time_ns > 0 && nowNs >= g_last_click_time_ns && (nowNs - g_last_click_time_ns) <= dblNs);
        BOOL withinDist = (fabs(x - g_last_click_x) <= 5.0 && fabs(y - g_last_click_y) <= 5.0);
        if (withinTime && withinDist && g_last_click_btn == safeBtn) {
            g_click_state = (g_click_state < 3) ? (g_click_state + 1) : 1;
        } else {
            g_click_state = 1;
        }
        g_last_click_time_ns = nowNs;
        g_last_click_x = x;
        g_last_click_y = y;
        g_last_click_btn = safeBtn;
        g_mouse_buttons_mask |= btnBit;
        clickState = g_click_state;
    } else {
        g_mouse_buttons_mask &= ~btnBit;
        clickState = (g_last_click_btn == safeBtn && g_click_state >= 1) ? g_click_state : 1;
    }
    g_active_mod_flags = modFlags;
    os_unfair_lock_unlock(&g_input_lock);

    CGEventRef ev = CGEventCreateMouseEvent(NULL, type, CGPointMake(x, y), btn);
    if (ev) {
        if (safeBtn >= 2) {
            CGEventSetIntegerValueField(ev, kCGMouseEventButtonNumber, (int64_t)safeBtn);
        }
        CGEventSetIntegerValueField(ev, kCGMouseEventClickState, clickState);
        CGEventSetFlags(ev, modFlags);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

void tr_mac_mouse_button(double x, double y, int32_t button, int32_t down) {
    os_unfair_lock_lock(&g_input_lock);
    CGEventFlags modFlags = g_active_mod_flags;
    os_unfair_lock_unlock(&g_input_lock);
    tr_mac_mouse_button_flags(x, y, button, down, (uint64_t)modFlags);
}

void tr_mac_mouse_wheel_flags(int32_t dx, int32_t dy, uint64_t flags) {
    CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, dy, dx);
    if (ev) {
        CGEventSetFlags(ev, (CGEventFlags)flags);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

void tr_mac_mouse_wheel(int32_t dx, int32_t dy) {
    os_unfair_lock_lock(&g_input_lock);
    CGEventFlags modFlags = g_active_mod_flags;
    os_unfair_lock_unlock(&g_input_lock);
    tr_mac_mouse_wheel_flags(dx, dy, (uint64_t)modFlags);
}

static BOOL tr_mac_tis_roman_switch_enabled(void) {
    Boolean exists = false;
    Boolean val = CFPreferencesGetAppBooleanValue(
        CFSTR("TISRomanSwitchState"), kCFPreferencesAnyApplication, &exists);
    return (exists && val) ? YES : NO;
}

typedef const void *TrTISInputSourceRef;
typedef TrTISInputSourceRef (*TrTISCopyCurrentFn)(void);
typedef CFArrayRef (*TrTISCreateListFn)(CFDictionaryRef, Boolean);
typedef void *(*TrTISGetPropFn)(TrTISInputSourceRef, CFStringRef);
typedef OSStatus (*TrTISSelectFn)(TrTISInputSourceRef);

typedef struct {
    TrTISCopyCurrentFn copy_current;
    TrTISCreateListFn create_list;
    TrTISGetPropFn get_prop;
    TrTISSelectFn select;
    CFStringRef kCategory;
    CFStringRef kCatKeyboard;
    CFStringRef kSelectCapable;
    CFStringRef kIsEnabled;
    CFStringRef kAsciiCapable;
    CFStringRef kSourceID;
    CFStringRef kSourceType;
    CFStringRef kTypeLayout;
    BOOL ready;
} TrTISAPI;

static const TrTISAPI *tr_mac_tis_api(void) {
    static TrTISAPI s_api;
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        void *carbon = dlopen("/System/Library/Frameworks/Carbon.framework/Carbon", RTLD_LAZY);
        if (!carbon) return;
        s_api.copy_current = (TrTISCopyCurrentFn)dlsym(carbon, "TISCopyCurrentKeyboardInputSource");
        s_api.create_list = (TrTISCreateListFn)dlsym(carbon, "TISCreateInputSourceList");
        s_api.get_prop = (TrTISGetPropFn)dlsym(carbon, "TISGetInputSourceProperty");
        s_api.select = (TrTISSelectFn)dlsym(carbon, "TISSelectInputSource");
        CFStringRef *p;
        if ((p = (CFStringRef *)dlsym(carbon, "kTISPropertyInputSourceCategory"))) s_api.kCategory = *p;
        if ((p = (CFStringRef *)dlsym(carbon, "kTISCategoryKeyboardInputSource"))) s_api.kCatKeyboard = *p;
        if ((p = (CFStringRef *)dlsym(carbon, "kTISPropertyInputSourceIsSelectCapable"))) s_api.kSelectCapable = *p;
        if ((p = (CFStringRef *)dlsym(carbon, "kTISPropertyInputSourceIsEnabled"))) s_api.kIsEnabled = *p;
        if ((p = (CFStringRef *)dlsym(carbon, "kTISPropertyInputSourceIsASCIICapable"))) s_api.kAsciiCapable = *p;
        if ((p = (CFStringRef *)dlsym(carbon, "kTISPropertyInputSourceID"))) s_api.kSourceID = *p;
        if ((p = (CFStringRef *)dlsym(carbon, "kTISPropertyInputSourceType"))) s_api.kSourceType = *p;
        if ((p = (CFStringRef *)dlsym(carbon, "kTISTypeKeyboardLayout"))) s_api.kTypeLayout = *p;
        s_api.ready = (s_api.copy_current && s_api.create_list && s_api.get_prop && s_api.select
            && s_api.kCategory && s_api.kCatKeyboard && s_api.kSelectCapable
            && s_api.kIsEnabled && s_api.kAsciiCapable && s_api.kSourceID
            && s_api.kSourceType && s_api.kTypeLayout);
    });
    return s_api.ready ? &s_api : NULL;
}

static NSString *tr_mac_current_input_source_info(BOOL *outIsAscii) {
    const TrTISAPI *api = tr_mac_tis_api();
    if (!api) return nil;
    TrTISInputSourceRef cur = api->copy_current();
    if (!cur) return nil;
    CFStringRef curIDRef = (CFStringRef)api->get_prop(cur, api->kSourceID);
    CFBooleanRef curAsciiRef = (CFBooleanRef)api->get_prop(cur, api->kAsciiCapable);
    NSString *curID = curIDRef ? [(__bridge NSString *)curIDRef copy] : @"";
    if (outIsAscii) *outIsAscii = (curAsciiRef == kCFBooleanTrue);
    CFRelease(cur);
    return curID;
}

static pthread_mutex_t g_tis_lock = PTHREAD_MUTEX_INITIALIZER;

// mode: 0 = toggle ASCII <-> non-ASCII, 1 = ensure ASCII, 2 = ensure non-ASCII
void tr_mac_switch_input_source(int32_t mode) {
    if (mode < 0 || mode > 2) return;
    const TrTISAPI *api = tr_mac_tis_api();
    if (!api) return;

    static NSString *s_last_ascii_id = nil;
    static NSString *s_last_non_ascii_id = nil;

    pthread_mutex_lock(&g_tis_lock);
    @autoreleasepool {
        BOOL curIsAscii = NO;
        NSString *curID = tr_mac_current_input_source_info(&curIsAscii);
        if (!curID) {
            pthread_mutex_unlock(&g_tis_lock);
            return;
        }

        if (curIsAscii) {
            s_last_ascii_id = curID;
            if (mode == 1) {
                pthread_mutex_unlock(&g_tis_lock);
                return;
            }
        } else {
            s_last_non_ascii_id = curID;
            if (mode == 2) {
                pthread_mutex_unlock(&g_tis_lock);
                return;
            }
        }

        BOOL wantAscii = (mode == 1) ? YES : (mode == 2) ? NO : !curIsAscii;

        NSDictionary *filter = @{
            (__bridge NSString *)api->kCategory: (__bridge NSString *)api->kCatKeyboard,
            (__bridge NSString *)api->kSelectCapable: @YES,
            (__bridge NSString *)api->kIsEnabled: @YES,
        };
        CFArrayRef list = api->create_list((__bridge CFDictionaryRef)filter, false);
        if (!list) {
            pthread_mutex_unlock(&g_tis_lock);
            return;
        }

        TrTISInputSourceRef target = NULL;
        TrTISInputSourceRef firstAscii = NULL;
        TrTISInputSourceRef firstNonAscii = NULL;
        TrTISInputSourceRef russianNonAscii = NULL;
        TrTISInputSourceRef nextInList = NULL;
        NSString *targetID = nil;
        NSString *firstAsciiID = nil;
        NSString *firstNonAsciiID = nil;
        NSString *russianNonAsciiID = nil;
        NSString *nextInListID = nil;
        BOOL seenCur = NO;

        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n; i++) {
            TrTISInputSourceRef src = CFArrayGetValueAtIndex(list, i);
            CFStringRef typ = (CFStringRef)api->get_prop(src, api->kSourceType);
            if (!typ || !CFEqual(typ, api->kTypeLayout)) continue;
            CFStringRef sidRef = (CFStringRef)api->get_prop(src, api->kSourceID);
            if (!sidRef) continue;
            NSString *sid = (__bridge NSString *)sidRef;
            BOOL isAscii = ((CFBooleanRef)api->get_prop(src, api->kAsciiCapable) == kCFBooleanTrue);

            if (seenCur && !nextInList) {
                nextInList = src;
                nextInListID = sid;
            }
            if ([sid isEqualToString:curID]) {
                seenCur = YES;
                continue;
            }
            if (isAscii) {
                if (!firstAscii) {
                    firstAscii = src;
                    firstAsciiID = sid;
                }
                if (wantAscii && s_last_ascii_id && [sid isEqualToString:s_last_ascii_id]) {
                    target = src;
                    targetID = sid;
                }
            } else {
                if (!firstNonAscii) {
                    firstNonAscii = src;
                    firstNonAsciiID = sid;
                }
                if (!russianNonAscii && [sid rangeOfString:@"Russian" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    russianNonAscii = src;
                    russianNonAsciiID = sid;
                }
                if (!wantAscii && s_last_non_ascii_id && [sid isEqualToString:s_last_non_ascii_id]) {
                    target = src;
                    targetID = sid;
                }
            }
        }

        if (!target) {
            if (wantAscii) {
                if (firstAscii) {
                    target = firstAscii;
                    targetID = firstAsciiID;
                } else if (mode == 0 && nextInList) {
                    target = nextInList;
                    targetID = nextInListID;
                }
            } else {
                if (russianNonAscii) {
                    target = russianNonAscii;
                    targetID = russianNonAsciiID;
                } else if (firstNonAscii) {
                    target = firstNonAscii;
                    targetID = firstNonAsciiID;
                } else if (mode == 0 && nextInList) {
                    target = nextInList;
                    targetID = nextInListID;
                }
            }
        }

        if (target && targetID) {
            OSStatus st = api->select(target);
            NSString *afterID = tr_mac_current_input_source_info(NULL);
            if (st != noErr || !afterID || ![afterID isEqualToString:targetID]) {
                if ([NSThread isMainThread]) {
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.015, false);
                } else {
                    usleep(15000);
                }
                (void)api->select(target);
                afterID = tr_mac_current_input_source_info(NULL);
            }
            if (afterID && [afterID isEqualToString:targetID]) {
                if (wantAscii) {
                    s_last_ascii_id = targetID;
                } else {
                    s_last_non_ascii_id = targetID;
                }
            }
        }
        CFRelease(list);
    }
    pthread_mutex_unlock(&g_tis_lock);
}

void tr_mac_key_event(uint16_t keycode, int32_t down, uint64_t flags) {
    if (keycode == 0x39 && tr_mac_tis_roman_switch_enabled()) {
        if (down != 0) {
            tr_mac_switch_input_source(0);
        }
        return;
    }
    CGEventFlags modMask = tr_mac_modifier_mask_for_keycode(keycode);
    CGEventFlags effectiveFlags = (CGEventFlags)flags;
    if (modMask != 0) {
        if (down != 0) {
            effectiveFlags |= modMask;
        } else {
            effectiveFlags &= ~modMask;
        }
    }
    os_unfair_lock_lock(&g_input_lock);
    g_active_mod_flags = effectiveFlags;
    os_unfair_lock_unlock(&g_input_lock);

    CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, down != 0);
    if (ev) {
        if (modMask != 0) {
            // Modifier keys on macOS must post FlagsChanged with explicit flags
            // (including 0 on release) so Shift/Ctrl/Opt/Cmd never latch stuck in HID state.
            CGEventSetType(ev, kCGEventFlagsChanged);
        }
        CGEventSetFlags(ev, effectiveFlags);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

void tr_mac_text_input(const uint8_t *utf8, size_t len) {
    if (!utf8 || len == 0) return;
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
        if (!str || str.length == 0) return;

        NSUInteger total = str.length;
        NSUInteger offset = 0;
        while (offset < total) {
            NSUInteger chunkLen = total - offset;
            if (chunkLen > 16) {
                chunkLen = 16;
                unichar last = [str characterAtIndex:offset + chunkLen - 1];
                if (CFStringIsSurrogateHighCharacter(last) && offset + chunkLen < total) {
                    chunkLen--;
                }
            }
            UniChar chars[16];
            [str getCharacters:chars range:NSMakeRange(offset, chunkLen)];
            for (int down = 1; down >= 0; down--) {
                CGEventRef ev = CGEventCreateKeyboardEvent(NULL, 0, down != 0);
                if (ev) {
                    CGEventSetFlags(ev, 0);
                    CGEventKeyboardSetUnicodeString(ev, (UniCharCount)chunkLen, chars);
                    CGEventPost(kCGHIDEventTap, ev);
                    CFRelease(ev);
                }
            }
            offset += chunkLen;
        }
    }
}

static void tr_post_magnify_phase(CGPoint pt, int64_t phase, double amount) {
    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) return;
    CGEventSetType(ev, (CGEventType)29);
    CGEventSetLocation(ev, pt);
    CGEventSetIntegerValueField(ev, (CGEventField)110, 8);
    CGEventSetIntegerValueField(ev, (CGEventField)132, phase);
    CGEventSetDoubleValueField(ev, (CGEventField)113, amount);
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
}

void tr_mac_magnify(double x, double y, double delta) {
    if (!isfinite(delta) || delta == 0.0) return;
    CGPoint pt = CGPointMake(x, y);
    CGEventRef probe = CGEventCreate(NULL);
    if (probe) {
        CFRelease(probe);
        tr_post_magnify_phase(pt, 1, 0.0);
        tr_post_magnify_phase(pt, 2, delta);
        tr_post_magnify_phase(pt, 4, 0.0);
        return;
    }
    int32_t wheelDelta = (int32_t)llround(delta * 120.0);
    if (wheelDelta == 0) wheelDelta = (delta > 0.0) ? 1 : -1;
    CGEventRef scroll = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 1, wheelDelta);
    if (scroll) {
        CGEventSetLocation(scroll, pt);
        CGEventSetFlags(scroll, kCGEventFlagMaskCommand);
        CGEventPost(kCGHIDEventTap, scroll);
        CFRelease(scroll);
    }
}

// ── Power Management ────────────────────────────────────────────────────────

static os_unfair_lock g_power_lock = OS_UNFAIR_LOCK_INIT;
static IOPMAssertionID g_sleep_assertion = kIOPMNullAssertionID;
static IOPMAssertionID g_user_activity_assertion = kIOPMNullAssertionID;

int32_t tr_mac_power_prevent_sleep(int32_t enable) {
    os_unfair_lock_lock(&g_power_lock);
    if (enable != 0) {
        if (g_sleep_assertion != kIOPMNullAssertionID) {
            os_unfair_lock_unlock(&g_power_lock);
            return 0;
        }
        IOPMAssertionID aid = kIOPMNullAssertionID;
        IOReturn err = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep,
            kIOPMAssertionLevelOn,
            CFSTR("TailRemote remote desktop session"),
            &aid
        );
        if (err != kIOReturnSuccess || aid == kIOPMNullAssertionID) {
            os_unfair_lock_unlock(&g_power_lock);
            return -1;
        }
        g_sleep_assertion = aid;
        os_unfair_lock_unlock(&g_power_lock);
        return 0;
    }

    IOPMAssertionID sleepAid = g_sleep_assertion;
    g_sleep_assertion = kIOPMNullAssertionID;
    IOPMAssertionID actAid = g_user_activity_assertion;
    g_user_activity_assertion = kIOPMNullAssertionID;
    os_unfair_lock_unlock(&g_power_lock);

    int32_t rc = 0;
    if (sleepAid != kIOPMNullAssertionID) {
        if (IOPMAssertionRelease(sleepAid) != kIOReturnSuccess) rc = -1;
    }
    if (actAid != kIOPMNullAssertionID) {
        IOPMAssertionRelease(actAid);
    }
    return rc;
}

void tr_mac_power_wake_display(void) {
    os_unfair_lock_lock(&g_power_lock);
    IOPMAssertionID aid = g_user_activity_assertion;
    IOReturn err = IOPMAssertionDeclareUserActivity(
        CFSTR("TailRemote remote desktop session"),
        kIOPMUserActiveLocal,
        &aid
    );
    if (err == kIOReturnSuccess && aid != kIOPMNullAssertionID) {
        g_user_activity_assertion = aid;
    }
    os_unfair_lock_unlock(&g_power_lock);
}

int32_t tr_mac_lock_screen(void) {
    typedef void (*SACLockScreenImmediateFn)(void);
    static dispatch_once_t onceToken;
    static SACLockScreenImmediateFn lockFn = NULL;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
            RTLD_LAZY | RTLD_LOCAL
        );
        if (handle) {
            lockFn = (SACLockScreenImmediateFn)dlsym(handle, "SACLockScreenImmediate");
        }
    });
    if (lockFn) {
        lockFn();
        return 0;
    }
    CGEventFlags flags = kCGEventFlagMaskControl | kCGEventFlagMaskCommand;
    tr_mac_key_event(0x0C, 1, (uint64_t)flags);
    tr_mac_key_event(0x0C, 0, 0);
    return 0;
}

int32_t tr_mac_wake_display(void) {
    os_unfair_lock_lock(&g_power_lock);
    IOPMAssertionID aid = g_user_activity_assertion;
    IOReturn err = IOPMAssertionDeclareUserActivity(
        CFSTR("PicoFrame wake display"),
        kIOPMUserActiveLocal,
        &aid
    );
    if (err == kIOReturnSuccess && aid != kIOPMNullAssertionID) {
        g_user_activity_assertion = aid;
    }
    os_unfair_lock_unlock(&g_power_lock);
    return (err == kIOReturnSuccess) ? 0 : -1;
}

// ── Host Audio Output Mute / Restore ────────────────────────────────────────

static os_unfair_lock g_host_mute_lock = OS_UNFAIR_LOCK_INIT;
static BOOL g_host_mute_active = NO;
static AudioDeviceID g_saved_output_dev = kAudioObjectUnknown;
static BOOL g_saved_used_mute_prop = NO;
static UInt32 g_saved_mute_val = 0;
static AudioObjectPropertyElement g_saved_vol_elem = kAudioObjectPropertyElementMain;
static Float32 g_saved_vol_scalar = 0.0f;
static Float32 g_saved_ch1_vol = 0.0f;
static Float32 g_saved_ch2_vol = 0.0f;
static BOOL g_saved_stereo_vol = NO;

int32_t tr_mac_set_host_audio_muted(int32_t muted);

static void tr_mac_restore_host_audio_atexit(void) {
    (void)tr_mac_set_host_audio_muted(0);
}

static void tr_mac_register_host_audio_atexit(void) {
    static dispatch_once_t s_host_mute_atexit_once;
    dispatch_once(&s_host_mute_atexit_once, ^{
        atexit(tr_mac_restore_host_audio_atexit);
    });
}

int32_t tr_mac_set_host_audio_muted(int32_t muted) {
    if (muted != 0) {
        tr_mac_register_host_audio_atexit();
        os_unfair_lock_lock(&g_host_mute_lock);
        if (g_host_mute_active) {
            os_unfair_lock_unlock(&g_host_mute_lock);
            return 0;
        }

        AudioObjectPropertyAddress devAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioDeviceID devId = kAudioObjectUnknown;
        UInt32 devSize = sizeof(devId);
        OSStatus devErr = AudioObjectGetPropertyData(
            kAudioObjectSystemObject, &devAddr, 0, NULL, &devSize, &devId
        );
        if (devErr != noErr || devId == kAudioObjectUnknown) {
            os_unfair_lock_unlock(&g_host_mute_lock);
            return -1;
        }

        // First try kAudioDevicePropertyMute on output main element (0).
        AudioObjectPropertyAddress muteAddr = {
            kAudioDevicePropertyMute,
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        Boolean muteSettable = false;
        if (AudioObjectHasProperty(devId, &muteAddr)
            && AudioObjectIsPropertySettable(devId, &muteAddr, &muteSettable) == noErr
            && muteSettable) {
            UInt32 curMute = 0;
            UInt32 muteSize = sizeof(curMute);
            if (AudioObjectGetPropertyData(devId, &muteAddr, 0, NULL, &muteSize, &curMute) == noErr) {
                UInt32 one = 1;
                if (AudioObjectSetPropertyData(devId, &muteAddr, 0, NULL, sizeof(one), &one) == noErr) {
                    g_saved_output_dev = devId;
                    g_saved_used_mute_prop = YES;
                    g_saved_mute_val = curMute;
                    g_saved_vol_elem = kAudioObjectPropertyElementMain;
                    g_saved_vol_scalar = 0.0f;
                    g_saved_ch1_vol = 0.0f;
                    g_saved_ch2_vol = 0.0f;
                    g_saved_stereo_vol = NO;
                    g_host_mute_active = YES;
                    os_unfair_lock_unlock(&g_host_mute_lock);
                    return 0;
                }
            }
        }

        // Fallback 1: kAudioDevicePropertyVolumeScalar on main element (0).
        AudioObjectPropertyAddress volMainAddr = {
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        Boolean mainVolSettable = false;
        if (AudioObjectHasProperty(devId, &volMainAddr)
            && AudioObjectIsPropertySettable(devId, &volMainAddr, &mainVolSettable) == noErr
            && mainVolSettable) {
            Float32 curVol = 0.0f;
            UInt32 volSize = sizeof(curVol);
            if (AudioObjectGetPropertyData(devId, &volMainAddr, 0, NULL, &volSize, &curVol) == noErr) {
                Float32 zero = 0.0f;
                if (AudioObjectSetPropertyData(devId, &volMainAddr, 0, NULL, sizeof(zero), &zero) == noErr) {
                    g_saved_output_dev = devId;
                    g_saved_used_mute_prop = NO;
                    g_saved_mute_val = 0;
                    g_saved_vol_elem = kAudioObjectPropertyElementMain;
                    g_saved_vol_scalar = curVol;
                    g_saved_ch1_vol = 0.0f;
                    g_saved_ch2_vol = 0.0f;
                    g_saved_stereo_vol = NO;
                    g_host_mute_active = YES;
                    os_unfair_lock_unlock(&g_host_mute_lock);
                    return 0;
                }
            }
        }

        // Fallback 2: kAudioDevicePropertyVolumeScalar on stereo channels 1 & 2.
        AudioObjectPropertyAddress ch1Addr = {
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyScopeOutput,
            1
        };
        AudioObjectPropertyAddress ch2Addr = {
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyScopeOutput,
            2
        };
        Boolean ch1Settable = false;
        Boolean ch2Settable = false;
        BOOL hasCh1 = AudioObjectHasProperty(devId, &ch1Addr)
            && AudioObjectIsPropertySettable(devId, &ch1Addr, &ch1Settable) == noErr
            && ch1Settable;
        BOOL hasCh2 = AudioObjectHasProperty(devId, &ch2Addr)
            && AudioObjectIsPropertySettable(devId, &ch2Addr, &ch2Settable) == noErr
            && ch2Settable;
        if (hasCh1 && hasCh2) {
            Float32 v1 = 0.0f;
            Float32 v2 = 0.0f;
            UInt32 s1 = sizeof(v1);
            UInt32 s2 = sizeof(v2);
            if (AudioObjectGetPropertyData(devId, &ch1Addr, 0, NULL, &s1, &v1) == noErr
                && AudioObjectGetPropertyData(devId, &ch2Addr, 0, NULL, &s2, &v2) == noErr) {
                Float32 zero = 0.0f;
                OSStatus e1 = AudioObjectSetPropertyData(devId, &ch1Addr, 0, NULL, sizeof(zero), &zero);
                OSStatus e2 = AudioObjectSetPropertyData(devId, &ch2Addr, 0, NULL, sizeof(zero), &zero);
                if (e1 == noErr && e2 == noErr) {
                    g_saved_output_dev = devId;
                    g_saved_used_mute_prop = NO;
                    g_saved_mute_val = 0;
                    g_saved_vol_elem = 1;
                    g_saved_vol_scalar = 0.0f;
                    g_saved_ch1_vol = v1;
                    g_saved_ch2_vol = v2;
                    g_saved_stereo_vol = YES;
                    g_host_mute_active = YES;
                    os_unfair_lock_unlock(&g_host_mute_lock);
                    return 0;
                }
                if (e1 == noErr) {
                    (void)AudioObjectSetPropertyData(devId, &ch1Addr, 0, NULL, sizeof(v1), &v1);
                }
            }
        } else if (hasCh1) {
            Float32 v1 = 0.0f;
            UInt32 s1 = sizeof(v1);
            if (AudioObjectGetPropertyData(devId, &ch1Addr, 0, NULL, &s1, &v1) == noErr) {
                Float32 zero = 0.0f;
                if (AudioObjectSetPropertyData(devId, &ch1Addr, 0, NULL, sizeof(zero), &zero) == noErr) {
                    g_saved_output_dev = devId;
                    g_saved_used_mute_prop = NO;
                    g_saved_mute_val = 0;
                    g_saved_vol_elem = 1;
                    g_saved_vol_scalar = v1;
                    g_saved_ch1_vol = 0.0f;
                    g_saved_ch2_vol = 0.0f;
                    g_saved_stereo_vol = NO;
                    g_host_mute_active = YES;
                    os_unfair_lock_unlock(&g_host_mute_lock);
                    return 0;
                }
            }
        }

        os_unfair_lock_unlock(&g_host_mute_lock);
        return -1;
    }

    os_unfair_lock_lock(&g_host_mute_lock);
    if (!g_host_mute_active) {
        os_unfair_lock_unlock(&g_host_mute_lock);
        return 0;
    }
    AudioDeviceID devId = g_saved_output_dev;
    BOOL usedMute = g_saved_used_mute_prop;
    UInt32 savedMute = g_saved_mute_val;
    AudioObjectPropertyElement volElem = g_saved_vol_elem;
    Float32 savedVol = g_saved_vol_scalar;
    Float32 savedCh1 = g_saved_ch1_vol;
    Float32 savedCh2 = g_saved_ch2_vol;
    BOOL stereoVol = g_saved_stereo_vol;

    if (devId != kAudioObjectUnknown) {
        if (usedMute) {
            AudioObjectPropertyAddress muteAddr = {
                kAudioDevicePropertyMute,
                kAudioDevicePropertyScopeOutput,
                kAudioObjectPropertyElementMain
            };
            (void)AudioObjectSetPropertyData(devId, &muteAddr, 0, NULL, sizeof(savedMute), &savedMute);
        } else if (stereoVol) {
            AudioObjectPropertyAddress ch1Addr = {
                kAudioDevicePropertyVolumeScalar,
                kAudioDevicePropertyScopeOutput,
                1
            };
            AudioObjectPropertyAddress ch2Addr = {
                kAudioDevicePropertyVolumeScalar,
                kAudioDevicePropertyScopeOutput,
                2
            };
            (void)AudioObjectSetPropertyData(devId, &ch1Addr, 0, NULL, sizeof(savedCh1), &savedCh1);
            (void)AudioObjectSetPropertyData(devId, &ch2Addr, 0, NULL, sizeof(savedCh2), &savedCh2);
        } else {
            AudioObjectPropertyAddress volAddr = {
                kAudioDevicePropertyVolumeScalar,
                kAudioDevicePropertyScopeOutput,
                volElem
            };
            (void)AudioObjectSetPropertyData(devId, &volAddr, 0, NULL, sizeof(savedVol), &savedVol);
        }
    }

    g_host_mute_active = NO;
    g_saved_output_dev = kAudioObjectUnknown;
    g_saved_used_mute_prop = NO;
    g_saved_mute_val = 0;
    g_saved_vol_elem = kAudioObjectPropertyElementMain;
    g_saved_vol_scalar = 0.0f;
    g_saved_ch1_vol = 0.0f;
    g_saved_ch2_vol = 0.0f;
    g_saved_stereo_vol = NO;
    os_unfair_lock_unlock(&g_host_mute_lock);
    return 0;
}

// ── ScreenCaptureKit + VideoToolbox + AudioToolbox Opus encoder ─────────────

#define TR_RING_CAP 16
#define TR_AUDIO_RING_CAP 64
#define TR_OPUS_FRAME_SAMPLES 960
#define TR_AUDIO_CHANNELS 2
#define TR_MAX_SESSIONS 16

typedef struct {
    uint8_t *data;
    size_t len;
    int64_t pts_us;
    int32_t keyframe;
} TrFrameSlot;

typedef struct {
    uint8_t *data;
    size_t len;
    int64_t pts_us;
} TrAudioSlot;

typedef struct {
    const int16_t *base;
    UInt32 totalFrames;
    UInt32 offset;
} TrOpusFillCtx;

@interface TrCaptureSession : NSObject <SCStreamOutput, SCStreamDelegate> {
    @public
    os_unfair_lock _lock;
    TrFrameSlot _ring[TR_RING_CAP];
    size_t _head;
    size_t _count;

    os_unfair_lock _audio_lock;
    TrAudioSlot _audio_ring[TR_AUDIO_RING_CAP];
    size_t _audio_head;
    size_t _audio_count;
    BOOL _audio_stopped;

    SCStream *_stream;
    SCStreamConfiguration *_stream_cfg;
    dispatch_queue_t _queue;
    dispatch_queue_t _audio_queue;
    VTCompressionSessionRef _vt;
    AudioConverterRef _audio_converter;
    int16_t _pcm_accum[TR_OPUS_FRAME_SAMPLES * TR_AUDIO_CHANNELS];
    UInt32 _pcm_accum_frames;
    int64_t _pcm_pts_us;
    uint8_t *_opus_out_buf;
    UInt32 _opus_max_pkt;
    UInt32 _audio_silent_frames;
    BOOL _hevc;
    BOOL _capture_audio;
    BOOL _forceKeyframe;
    BOOL _dropUntilKeyframe;
    BOOL _stopped;
    uint32_t _display_id;
    uint64_t _kfReqGen;
    CVImageBufferRef _lastPixelBuf;
    CMTime _lastInputPts;
}
- (instancetype)initWithHevc:(BOOL)hevc captureAudio:(BOOL)captureAudio;
- (BOOL)setupOpusEncoder;
- (void)markReferenceBroken;
- (void)pushAnnexB:(uint8_t *)data len:(size_t)len ptsUs:(int64_t)ptsUs keyframe:(int32_t)kf;
- (int32_t)peekFrameLen;
- (int32_t)pollFrame:(uint8_t *)buf cap:(size_t)cap ptsUsOut:(int64_t *)ptsOut kfOut:(int32_t *)kfOut;
- (void)pushOpusPacket:(uint8_t *)data len:(size_t)len ptsUs:(int64_t)ptsUs;
- (int32_t)pollAudioPacket:(uint8_t *)buf cap:(size_t)cap ptsUsOut:(int64_t *)ptsOut;
- (void)requestKeyframe;
- (void)setBitrateKbps:(uint32_t)kbps;
- (void)setShowCursor:(BOOL)showCursor;
- (BOOL)updateExcludedWindowId:(uint32_t)windowId;
- (void)stopSession;
@end

static size_t tr_read_nal_len(const uint8_t *p, int nalLenSize) {
    size_t len = 0;
    for (int i = 0; i < nalLenSize; i++) {
        len = (len << 8) | p[i];
    }
    return len;
}

static OSStatus tr_opus_fill_cb(
    AudioConverterRef inAudioConverter,
    UInt32 *ioNumberDataPackets,
    AudioBufferList *ioData,
    AudioStreamPacketDescription **outDataPacketDescription,
    void *inUserData
) {
    (void)inAudioConverter;
    (void)outDataPacketDescription;
    TrOpusFillCtx *ctx = (TrOpusFillCtx *)inUserData;
    UInt32 remaining = ctx->totalFrames - ctx->offset;
    if (remaining == 0) {
        *ioNumberDataPackets = 0;
        return (OSStatus)0x6E6F6D6F; // 'nomo'
    }
    UInt32 requested = *ioNumberDataPackets;
    UInt32 toProvide = requested < remaining ? requested : remaining;
    if (toProvide == 0) {
        *ioNumberDataPackets = 0;
        return (OSStatus)0x6E6F6D6F;
    }
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = TR_AUDIO_CHANNELS;
    ioData->mBuffers[0].mDataByteSize = toProvide * TR_AUDIO_CHANNELS * (UInt32)sizeof(int16_t);
    ioData->mBuffers[0].mData = (void *)(ctx->base + (ctx->offset * TR_AUDIO_CHANNELS));
    *ioNumberDataPackets = toProvide;
    ctx->offset += toProvide;
    return noErr;
}

static inline int16_t tr_float_to_s16(float v) {
    float clamped = fmaxf(-1.0f, fminf(1.0f, v));
    return (int16_t)(clamped * 32767.0f);
}

static void tr_vt_output_cb(
    void *outputCallbackRefCon,
    void *sourceFrameRefCon,
    OSStatus status,
    VTEncodeInfoFlags infoFlags,
    CMSampleBufferRef sampleBuffer
) {
    (void)sourceFrameRefCon;
    TrCaptureSession *sess = (__bridge TrCaptureSession *)outputCallbackRefCon;
    if (!sess) return;
    if (status != noErr) {
        [sess markReferenceBroken];
        return;
    }
    if (!sampleBuffer || (infoFlags & kVTEncodeInfo_FrameDropped)) return;

    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (!block || !fmt) {
        [sess markReferenceBroken];
        return;
    }

    bool is_kf = true;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (atts && CFArrayGetCount(atts) > 0) {
        CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
        CFBooleanRef notSync = NULL;
        if (dict && CFDictionaryGetValueIfPresent(dict, kCMSampleAttachmentKey_NotSync, (const void **)&notSync) && notSync) {
            is_kf = !CFBooleanGetValue(notSync);
        }
    }

    int nalLenSize = 4;
    size_t paramCount = 0;
    size_t paramBytes = 0;
    BOOL isHevc = (CMFormatDescriptionGetMediaSubType(fmt) == kCMVideoCodecType_HEVC);

    if (isHevc) {
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, NULL, NULL, &paramCount, &nalLenSize);
    } else {
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &paramCount, &nalLenSize);
    }
    if (nalLenSize <= 0 || nalLenSize > 4) nalLenSize = 4;

    if (is_kf) {
        for (size_t i = 0; i < paramCount; i++) {
            const uint8_t *ps = NULL;
            size_t psLen = 0;
            OSStatus psErr = isHevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps, &psLen, NULL, NULL)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &psLen, NULL, NULL);
            if (psErr == noErr && ps && psLen > 0) {
                paramBytes += 4 + psLen;
            }
        }
    }

    size_t totalLen = CMBlockBufferGetDataLength(block);
    if (totalLen == 0) {
        [sess markReferenceBroken];
        return;
    }

    size_t atOff = 0;
    size_t blkLen = 0;
    char *rawPtr = NULL;
    uint8_t *tempBuf = NULL;
    const uint8_t *avcc = NULL;
    if (CMBlockBufferGetDataPointer(block, 0, &atOff, &blkLen, &rawPtr) == kCMBlockBufferNoErr &&
        rawPtr && atOff == totalLen) {
        avcc = (const uint8_t *)rawPtr;
    } else {
        tempBuf = (uint8_t *)malloc(totalLen);
        if (!tempBuf) {
            [sess markReferenceBroken];
            return;
        }
        if (CMBlockBufferCopyDataBytes(block, 0, totalLen, tempBuf) != kCMBlockBufferNoErr) {
            free(tempBuf);
            [sess markReferenceBroken];
            return;
        }
        avcc = tempBuf;
    }

    size_t nalOutBytes = 0;
    size_t off = 0;
    while (off + (size_t)nalLenSize <= totalLen) {
        size_t nlen = tr_read_nal_len(avcc + off, nalLenSize);
        off += (size_t)nalLenSize;
        if (nlen == 0 || off + nlen > totalLen) break;
        nalOutBytes += 4 + nlen;
        off += nlen;
    }
    if (nalOutBytes == 0) {
        free(tempBuf);
        [sess markReferenceBroken];
        return;
    }

    uint8_t *out = (uint8_t *)malloc(paramBytes + nalOutBytes);
    if (!out) {
        free(tempBuf);
        [sess markReferenceBroken];
        return;
    }

    static const uint8_t kStartCode[4] = {0x00, 0x00, 0x00, 0x01};
    size_t w = 0;
    if (is_kf) {
        for (size_t i = 0; i < paramCount; i++) {
            const uint8_t *ps = NULL;
            size_t psLen = 0;
            OSStatus psErr = isHevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps, &psLen, NULL, NULL)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &psLen, NULL, NULL);
            if (psErr == noErr && ps && psLen > 0) {
                memcpy(out + w, kStartCode, 4); w += 4;
                memcpy(out + w, ps, psLen); w += psLen;
            }
        }
    }

    off = 0;
    while (off + (size_t)nalLenSize <= totalLen) {
        size_t nlen = tr_read_nal_len(avcc + off, nalLenSize);
        off += (size_t)nalLenSize;
        if (nlen == 0 || off + nlen > totalLen) break;
        memcpy(out + w, kStartCode, 4); w += 4;
        memcpy(out + w, avcc + off, nlen); w += nlen;
        off += nlen;
    }
    free(tempBuf);

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    int64_t pts_us = (CMTIME_IS_VALID(pts) && pts.timescale > 0)
        ? (int64_t)(((__int128)pts.value * 1000000) / pts.timescale)
        : 0;
    [sess pushAnnexB:out len:w ptsUs:pts_us keyframe:(is_kf ? 1 : 0)];
}

@implementation TrCaptureSession

- (instancetype)initWithHevc:(BOOL)hevc captureAudio:(BOOL)captureAudio {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _audio_lock = OS_UNFAIR_LOCK_INIT;
        _hevc = hevc;
        _capture_audio = captureAudio;
        _forceKeyframe = YES;
        _dropUntilKeyframe = YES;
        _lastInputPts = kCMTimeInvalid;
        _queue = dispatch_queue_create("tr_macos.capture", DISPATCH_QUEUE_SERIAL);
        if (captureAudio) {
            _audio_queue = dispatch_queue_create("tr_macos.audio", DISPATCH_QUEUE_SERIAL);
        }
    }
    return self;
}

- (void)dealloc {
    for (size_t i = 0; i < TR_RING_CAP; i++) {
        free(_ring[i].data);
        _ring[i].data = NULL;
    }
    for (size_t i = 0; i < TR_AUDIO_RING_CAP; i++) {
        free(_audio_ring[i].data);
        _audio_ring[i].data = NULL;
    }
    if (_audio_converter) {
        AudioConverterDispose(_audio_converter);
        _audio_converter = NULL;
    }
    free(_opus_out_buf);
    _opus_out_buf = NULL;
    if (_lastPixelBuf) {
        CVBufferRelease(_lastPixelBuf);
        _lastPixelBuf = NULL;
    }
}

- (BOOL)setupOpusEncoder {
    AudioStreamBasicDescription inDesc = {0};
    inDesc.mSampleRate = 48000.0;
    inDesc.mFormatID = kAudioFormatLinearPCM;
    inDesc.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    inDesc.mBytesPerPacket = TR_AUDIO_CHANNELS * sizeof(int16_t);
    inDesc.mFramesPerPacket = 1;
    inDesc.mBytesPerFrame = TR_AUDIO_CHANNELS * sizeof(int16_t);
    inDesc.mChannelsPerFrame = TR_AUDIO_CHANNELS;
    inDesc.mBitsPerChannel = 16;

    AudioStreamBasicDescription outDesc = {0};
    outDesc.mSampleRate = 48000.0;
    outDesc.mFormatID = kAudioFormatOpus;
    outDesc.mFramesPerPacket = TR_OPUS_FRAME_SAMPLES;
    outDesc.mChannelsPerFrame = TR_AUDIO_CHANNELS;

    AudioConverterRef conv = NULL;
    if (AudioConverterNew(&inDesc, &outDesc, &conv) != noErr || !conv) {
        return NO;
    }

    UInt32 packetLimit = 1200u * 8u;
    UInt32 bitrate = 128000;
    UInt32 maxPkt = 0;
    UInt32 propSz = sizeof(UInt32);
    if (AudioConverterSetProperty(conv, kAudioCodecPropertyPacketSizeLimitForVBR, propSz, &packetLimit) != noErr ||
        AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, propSz, &bitrate) != noErr ||
        AudioConverterGetProperty(conv, kAudioConverterPropertyMaximumOutputPacketSize, &propSz, &maxPkt) != noErr ||
        maxPkt == 0) {
        AudioConverterDispose(conv);
        return NO;
    }

    uint8_t *outBuf = (uint8_t *)malloc(maxPkt);
    if (!outBuf) {
        AudioConverterDispose(conv);
        return NO;
    }

    _audio_converter = conv;
    _opus_out_buf = outBuf;
    _opus_max_pkt = maxPkt;
    return YES;
}

- (void)markReferenceBroken {
    os_unfair_lock_lock(&_lock);
    if (!_stopped) {
        for (size_t i = 0; i < TR_RING_CAP; i++) {
            free(_ring[i].data);
            _ring[i].data = NULL;
        }
        _head = 0;
        _count = 0;
        _forceKeyframe = YES;
        _dropUntilKeyframe = YES;
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)pushAnnexB:(uint8_t *)data len:(size_t)len ptsUs:(int64_t)ptsUs keyframe:(int32_t)kf {
    os_unfair_lock_lock(&_lock);
    if (_stopped) {
        os_unfair_lock_unlock(&_lock);
        free(data);
        return;
    }
    if (_dropUntilKeyframe) {
        if (kf == 0) {
            os_unfair_lock_unlock(&_lock);
            free(data);
            return;
        }
        _dropUntilKeyframe = NO;
    }
    if (_count == TR_RING_CAP) {
        // Never leave dependent P-frames behind a dropped frame: flush the ring and wait for a clean IDR.
        for (size_t i = 0; i < TR_RING_CAP; i++) {
            free(_ring[i].data);
            _ring[i].data = NULL;
        }
        _head = 0;
        _count = 0;
        if (kf == 0) {
            _forceKeyframe = YES;
            _dropUntilKeyframe = YES;
            os_unfair_lock_unlock(&_lock);
            free(data);
            return;
        }
    }
    size_t idx = (_head + _count) % TR_RING_CAP;
    _ring[idx] = (TrFrameSlot){ .data = data, .len = len, .pts_us = ptsUs, .keyframe = kf };
    _count++;
    os_unfair_lock_unlock(&_lock);
}

- (int32_t)peekFrameLen {
    os_unfair_lock_lock(&_lock);
    if (_stopped) {
        os_unfair_lock_unlock(&_lock);
        return -1;
    }
    if (_count == 0) {
        os_unfair_lock_unlock(&_lock);
        return 0;
    }
    size_t len = _ring[_head].len;
    os_unfair_lock_unlock(&_lock);
    if (len > (size_t)INT32_MAX) return -1;
    return (int32_t)len;
}

- (int32_t)pollFrame:(uint8_t *)buf cap:(size_t)cap ptsUsOut:(int64_t *)ptsOut kfOut:(int32_t *)kfOut {
    if (!buf || cap == 0) return -1;
    os_unfair_lock_lock(&_lock);
    if (_stopped) {
        os_unfair_lock_unlock(&_lock);
        return -1;
    }
    if (_count == 0) {
        os_unfair_lock_unlock(&_lock);
        return 0;
    }
    TrFrameSlot slot = _ring[_head];
    if (slot.len > (size_t)INT32_MAX) {
        os_unfair_lock_unlock(&_lock);
        return -1;
    }
    if (slot.len > cap) {
        os_unfair_lock_unlock(&_lock);
        return -2;
    }
    _ring[_head] = (TrFrameSlot){0};
    _head = (_head + 1) % TR_RING_CAP;
    _count--;
    os_unfair_lock_unlock(&_lock);

    memcpy(buf, slot.data, slot.len);
    free(slot.data);
    if (ptsOut) *ptsOut = slot.pts_us;
    if (kfOut) *kfOut = slot.keyframe;
    return (int32_t)slot.len;
}

- (void)pushOpusPacket:(uint8_t *)data len:(size_t)len ptsUs:(int64_t)ptsUs {
    os_unfair_lock_lock(&_audio_lock);
    if (_audio_stopped) {
        os_unfair_lock_unlock(&_audio_lock);
        free(data);
        return;
    }
    if (_audio_count == TR_AUDIO_RING_CAP) {
        free(_audio_ring[_audio_head].data);
        _audio_ring[_audio_head].data = NULL;
        _audio_head = (_audio_head + 1) % TR_AUDIO_RING_CAP;
        _audio_count--;
    }
    size_t idx = (_audio_head + _audio_count) % TR_AUDIO_RING_CAP;
    _audio_ring[idx] = (TrAudioSlot){ .data = data, .len = len, .pts_us = ptsUs };
    _audio_count++;
    os_unfair_lock_unlock(&_audio_lock);
}

- (int32_t)pollAudioPacket:(uint8_t *)buf cap:(size_t)cap ptsUsOut:(int64_t *)ptsOut {
    if (!buf || cap == 0) return -1;
    os_unfair_lock_lock(&_audio_lock);
    if (_audio_stopped) {
        os_unfair_lock_unlock(&_audio_lock);
        return -1;
    }
    if (_audio_count == 0) {
        os_unfair_lock_unlock(&_audio_lock);
        return 0;
    }
    TrAudioSlot slot = _audio_ring[_audio_head];
    _audio_ring[_audio_head] = (TrAudioSlot){0};
    _audio_head = (_audio_head + 1) % TR_AUDIO_RING_CAP;
    _audio_count--;
    os_unfair_lock_unlock(&_audio_lock);

    if (slot.len > cap || slot.len > (size_t)INT32_MAX) {
        free(slot.data);
        return -1;
    }

    memcpy(buf, slot.data, slot.len);
    free(slot.data);
    if (ptsOut) *ptsOut = slot.pts_us;
    return (int32_t)slot.len;
}

- (void)encodeAccumulatedAudio {
    if (!_audio_converter || !_opus_out_buf || _opus_max_pkt == 0) return;

    UInt32 outPacketCount = 1;
    AudioStreamPacketDescription outDesc = {0};
    // Opus DTX silence suppression: after a 500 ms (25-frame) hangover of
    // digital silence, transmit 1 keepalive frame per second (every 50 frames)
    // instead of 50 full SRTP packets/sec, resuming instantly on any sound.
    BOOL isSilent = YES;
    const UInt32 totalSamples = TR_OPUS_FRAME_SAMPLES * TR_AUDIO_CHANNELS;
    for (UInt32 i = 0; i < totalSamples; i++) {
        int32_t s = (int32_t)_pcm_accum[i];
        if (s > 2 || s < -2) {
            isSilent = NO;
            break;
        }
    }
    if (isSilent) {
        _audio_silent_frames++;
        if (_audio_silent_frames > 25 && ((_audio_silent_frames - 25) % 50) != 0) {
            return;
        }
    } else {
        _audio_silent_frames = 0;
    }

    AudioBufferList outList;
    outList.mNumberBuffers = 1;
    outList.mBuffers[0].mNumberChannels = TR_AUDIO_CHANNELS;
    outList.mBuffers[0].mDataByteSize = _opus_max_pkt;
    outList.mBuffers[0].mData = _opus_out_buf;

    TrOpusFillCtx ctx = { _pcm_accum, TR_OPUS_FRAME_SAMPLES, 0 };
    OSStatus st = AudioConverterFillComplexBuffer(
        _audio_converter,
        tr_opus_fill_cb,
        &ctx,
        &outPacketCount,
        &outList,
        &outDesc
    );
    if ((st != noErr && st != (OSStatus)0x6E6F6D6F) || outPacketCount == 0) return;

    UInt32 encodedBytes = outDesc.mDataByteSize;
    if (encodedBytes == 0 || (UInt64)outDesc.mStartOffset + encodedBytes > _opus_max_pkt) return;

    uint8_t *pkt = (uint8_t *)malloc(encodedBytes);
    if (!pkt) return;
    memcpy(pkt, _opus_out_buf + outDesc.mStartOffset, encodedBytes);
    [self pushOpusPacket:pkt len:encodedBytes ptsUs:_pcm_pts_us];
}

- (void)handleAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    os_unfair_lock_lock(&_audio_lock);
    BOOL stopped = _audio_stopped;
    os_unfair_lock_unlock(&_audio_lock);
    if (stopped || !_audio_converter) return;

    if (!CMSampleBufferIsValid(sampleBuffer)) return;
    CMItemCount numSamples = CMSampleBufferGetNumSamples(sampleBuffer);
    if (numSamples <= 0) return;

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (!fmt) return;
    const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
    if (!asbd ||
        asbd->mFormatID != kAudioFormatLinearPCM ||
        asbd->mBitsPerChannel != 32 ||
        (asbd->mFormatFlags & kAudioFormatFlagIsFloat) == 0 ||
        asbd->mSampleRate != 48000.0 ||
        (asbd->mChannelsPerFrame != 1 && asbd->mChannelsPerFrame != TR_AUDIO_CHANNELS)) {
        return;
    }

    _Alignas(AudioBufferList) uint8_t ablBuf[offsetof(AudioBufferList, mBuffers) + 2 * sizeof(AudioBuffer)];
    AudioBufferList *abl = (AudioBufferList *)ablBuf;
    CMBlockBufferRef blockBuf = NULL;
    OSStatus err = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sampleBuffer,
        NULL,
        abl,
        sizeof(ablBuf),
        NULL,
        NULL,
        kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
        &blockBuf
    );
    if (err != noErr) {
        if (blockBuf) CFRelease(blockBuf);
        return;
    }

    UInt32 ch = asbd->mChannelsPerFrame;
    BOOL planar = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 totalInFrames = (UInt32)numSamples;
    const float *lp = NULL;
    const float *rp = NULL;
    const float *ip = NULL;

    if (ch == 1) {
        if (abl->mNumberBuffers < 1 ||
            !abl->mBuffers[0].mData ||
            abl->mBuffers[0].mDataByteSize < totalInFrames * sizeof(float)) {
            if (blockBuf) CFRelease(blockBuf);
            return;
        }
        lp = (const float *)abl->mBuffers[0].mData;
    } else if (planar) {
        if (abl->mNumberBuffers < 2 ||
            !abl->mBuffers[0].mData || !abl->mBuffers[1].mData ||
            abl->mBuffers[0].mDataByteSize < totalInFrames * sizeof(float) ||
            abl->mBuffers[1].mDataByteSize < totalInFrames * sizeof(float)) {
            if (blockBuf) CFRelease(blockBuf);
            return;
        }
        lp = (const float *)abl->mBuffers[0].mData;
        rp = (const float *)abl->mBuffers[1].mData;
    } else {
        if (abl->mNumberBuffers < 1 ||
            !abl->mBuffers[0].mData ||
            abl->mBuffers[0].mDataByteSize < totalInFrames * TR_AUDIO_CHANNELS * sizeof(float)) {
            if (blockBuf) CFRelease(blockBuf);
            return;
        }
        ip = (const float *)abl->mBuffers[0].mData;
    }

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    int64_t basePtsUs = (CMTIME_IS_VALID(pts) && pts.timescale > 0)
        ? (int64_t)(((__int128)pts.value * 1000000) / pts.timescale)
        : 0;

    UInt32 inOffset = 0;
    while (inOffset < totalInFrames) {
        if (_pcm_accum_frames == 0) {
            _pcm_pts_us = basePtsUs + ((int64_t)inOffset * 1000000) / 48000;
        }
        UInt32 needed = TR_OPUS_FRAME_SAMPLES - _pcm_accum_frames;
        UInt32 avail = totalInFrames - inOffset;
        UInt32 copyFrames = avail < needed ? avail : needed;

        int16_t *dst = _pcm_accum + (_pcm_accum_frames * TR_AUDIO_CHANNELS);
        if (ch == 1) {
            for (UInt32 i = 0; i < copyFrames; i++) {
                int16_t s = tr_float_to_s16(lp[inOffset + i]);
                dst[i * 2] = s;
                dst[i * 2 + 1] = s;
            }
        } else if (planar) {
            for (UInt32 i = 0; i < copyFrames; i++) {
                dst[i * 2] = tr_float_to_s16(lp[inOffset + i]);
                dst[i * 2 + 1] = tr_float_to_s16(rp[inOffset + i]);
            }
        } else {
            const float *src = ip + (inOffset * TR_AUDIO_CHANNELS);
            for (UInt32 i = 0; i < copyFrames * TR_AUDIO_CHANNELS; i++) {
                dst[i] = tr_float_to_s16(src[i]);
            }
        }

        _pcm_accum_frames += copyFrames;
        inOffset += copyFrames;

        if (_pcm_accum_frames == TR_OPUS_FRAME_SAMPLES) {
            [self encodeAccumulatedAudio];
            _pcm_accum_frames = 0;
        }
    }

    if (blockBuf) CFRelease(blockBuf);
}

- (void)requestKeyframe {
    os_unfair_lock_lock(&_lock);
    if (_stopped) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _forceKeyframe = YES;
    uint64_t gen = ++_kfReqGen;
    SCStream *stream = _stream;
    SCStreamConfiguration *cfg = _stream_cfg ? [_stream_cfg copy] : nil;
    dispatch_queue_t q = _queue;
    os_unfair_lock_unlock(&_lock);

    if (stream && cfg) {
        [stream updateConfiguration:cfg completionHandler:^(NSError *e) { (void)e; }];
    }
    if (q) {
        __weak TrCaptureSession *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), q, ^{
            TrCaptureSession *strongSelf = weakSelf;
            if (!strongSelf) return;
            os_unfair_lock_lock(&strongSelf->_lock);
            if (strongSelf->_stopped || !strongSelf->_forceKeyframe || strongSelf->_kfReqGen != gen
                || !strongSelf->_vt || !strongSelf->_lastPixelBuf || !CMTIME_IS_VALID(strongSelf->_lastInputPts)) {
                os_unfair_lock_unlock(&strongSelf->_lock);
                return;
            }
            VTCompressionSessionRef vt = (VTCompressionSessionRef)CFRetain(strongSelf->_vt);
            CVImageBufferRef buf = CVBufferRetain(strongSelf->_lastPixelBuf);
            CMTime nextPts = CMTimeAdd(strongSelf->_lastInputPts, CMTimeMake(1, 1000));
            strongSelf->_lastInputPts = nextPts;
            strongSelf->_forceKeyframe = NO;
            os_unfair_lock_unlock(&strongSelf->_lock);

            const void *keys[1] = { kVTEncodeFrameOptionKey_ForceKeyFrame };
            const void *vals[1] = { kCFBooleanTrue };
            CFDictionaryRef props = CFDictionaryCreate(NULL, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            OSStatus enc = VTCompressionSessionEncodeFrame(vt, buf, nextPts, kCMTimeInvalid, props, NULL, NULL);
            if (props) CFRelease(props);
            CVBufferRelease(buf);
            CFRelease(vt);
            if (enc != noErr) {
                [strongSelf markReferenceBroken];
            }
        });
    }
}

- (void)setBitrateKbps:(uint32_t)kbps {
    if (kbps == 0) return;
    os_unfair_lock_lock(&_lock);
    VTCompressionSessionRef vt = _vt;
    if (vt && !_stopped) CFRetain(vt); else vt = NULL;
    os_unfair_lock_unlock(&_lock);
    if (vt) {
        uint32_t clampedKbps = kbps > 500000 ? 500000u : kbps;
        int32_t bps = (int32_t)(clampedKbps * 1000u);
        CFNumberRef num = CFNumberCreate(NULL, kCFNumberSInt32Type, &bps);
        if (num) {
            VTSessionSetProperty(vt, kVTCompressionPropertyKey_AverageBitRate, num);
            CFRelease(num);
        }
        NSArray *dataRateLimits = @[@(((double)clampedKbps * 1000.0 / 8.0) * 2.5), @(1.0)];
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)dataRateLimits);
        CFRelease(vt);
    }
}

- (void)setShowCursor:(BOOL)showCursor {
    os_unfair_lock_lock(&_lock);
    if (_stopped || !_stream || !_stream_cfg) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    SCStream *stream = _stream;
    SCStreamConfiguration *cfg = _stream_cfg;
    if (cfg.showsCursor == showCursor) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    cfg.showsCursor = showCursor;
    SCStreamConfiguration *cfgCopy = [cfg copy];
    os_unfair_lock_unlock(&_lock);
    [stream updateConfiguration:cfgCopy completionHandler:^(NSError *e) { (void)e; }];
}

- (void)setFps:(uint32_t)fps {
    uint32_t targetFps = (fps > 0 && fps <= 240) ? fps : 60u;
    CMTime nextInterval = CMTimeMake(95, (int32_t)(targetFps * 100));
    os_unfair_lock_lock(&_lock);
    if (_stopped || !_stream || !_stream_cfg) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    SCStream *stream = _stream;
    SCStreamConfiguration *cfg = _stream_cfg;
    if (CMTIME_COMPARE_INLINE(cfg.minimumFrameInterval, ==, nextInterval)) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    cfg.minimumFrameInterval = nextInterval;
    SCStreamConfiguration *cfgCopy = [cfg copy];
    VTCompressionSessionRef vt = _vt;
    if (vt) CFRetain(vt);
    os_unfair_lock_unlock(&_lock);

    if (vt) {
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef)@(targetFps));
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)@(targetFps * 30));
        CFRelease(vt);
    }
    [stream updateConfiguration:cfgCopy completionHandler:^(NSError *e) { (void)e; }];
}

- (BOOL)updateExcludedWindowId:(uint32_t)windowId {
    os_unfair_lock_lock(&_lock);
    if (_stopped || !_stream) {
        os_unfair_lock_unlock(&_lock);
        return NO;
    }
    SCStream *stream = _stream;
    uint32_t did = _display_id;
    os_unfair_lock_unlock(&_lock);

    SCDisplay *target = nil;
    SCWindow *excluded = nil;
    int maxAttempts = (windowId != 0) ? 6 : 1;
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
        if (attempt > 0) {
            usleep(50000);
        }
        __block SCShareableContent *content = nil;
        __block NSError *scErr = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                                  onScreenWindowsOnly:YES
                                                    completionHandler:^(SCShareableContent *c, NSError *e) {
            content = c;
            scErr = e;
            dispatch_semaphore_signal(sem);
        }];
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0 ||
            scErr != nil || !content) {
            continue;
        }
        SCDisplay *foundDisp = nil;
        for (SCDisplay *d in content.displays) {
            if ((uint32_t)d.displayID == did) {
                foundDisp = d;
                break;
            }
        }
        if (!foundDisp) {
            continue;
        }
        if (windowId == 0) {
            target = foundDisp;
            break;
        }
        for (SCWindow *w in content.windows) {
            if ((uint32_t)w.windowID == windowId) {
                target = foundDisp;
                excluded = w;
                break;
            }
        }
        if (target && excluded) {
            break;
        }
    }

    if (!target) {
        return NO;
    }
    if (windowId != 0 && !excluded) {
        return NO;
    }

    SCContentFilter *filter = [[SCContentFilter alloc]
        initWithDisplay:target
        excludingWindows:(excluded ? @[excluded] : @[])];
    __block NSError *updErr = nil;
    dispatch_semaphore_t updSem = dispatch_semaphore_create(0);
    [stream updateContentFilter:filter completionHandler:^(NSError *e) {
        updErr = e;
        dispatch_semaphore_signal(updSem);
    }];
    if (dispatch_semaphore_wait(updSem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0 ||
        updErr != nil) {
        return NO;
    }
    return YES;
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
    (void)stream;
    if (@available(macOS 13.0, *)) {
        if (type == SCStreamOutputTypeAudio) {
            [self handleAudioSampleBuffer:sampleBuffer];
            return;
        }
    }
    if (type != SCStreamOutputTypeScreen) return;

    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (!atts || CFArrayGetCount(atts) == 0) return;
    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
    NSNumber *statusNum = ((__bridge NSDictionary *)dict)[SCStreamFrameInfoStatus];
    if (!statusNum || statusNum.integerValue != SCFrameStatusComplete) return;

    CVImageBufferRef pixelBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuf) return;

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);

    os_unfair_lock_lock(&_lock);
    if (_stopped || !_vt) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    VTCompressionSessionRef vt = (VTCompressionSessionRef)CFRetain(_vt);
    BOOL forceKF = _forceKeyframe;
    _forceKeyframe = NO;
    if (_lastPixelBuf) {
        CVBufferRelease(_lastPixelBuf);
    }
    _lastPixelBuf = CVBufferRetain(pixelBuf);
    CMTime encPts = pts;
    if (!CMTIME_IS_VALID(encPts)) {
        encPts = CMTIME_IS_VALID(_lastInputPts)
            ? CMTimeAdd(_lastInputPts, CMTimeMake(1, 1000))
            : CMTimeMake(0, 1000);
    } else if (CMTIME_IS_VALID(_lastInputPts) && CMTimeCompare(encPts, _lastInputPts) <= 0) {
        encPts = CMTimeAdd(_lastInputPts, CMTimeMake(1, 1000));
    }
    _lastInputPts = encPts;
    os_unfair_lock_unlock(&_lock);

    CFDictionaryRef props = NULL;
    if (forceKF) {
        const void *keys[1] = { kVTEncodeFrameOptionKey_ForceKeyFrame };
        const void *vals[1] = { kCFBooleanTrue };
        props = CFDictionaryCreate(NULL, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    }
    OSStatus enc = VTCompressionSessionEncodeFrame(vt, pixelBuf, encPts, kCMTimeInvalid, props, NULL, NULL);
    if (props) CFRelease(props);
    if (enc != noErr) {
        [self markReferenceBroken];
    }
    CFRelease(vt);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    (void)stream; (void)error;
    os_unfair_lock_lock(&_lock);
    _stopped = YES;
    os_unfair_lock_unlock(&_lock);
    os_unfair_lock_lock(&_audio_lock);
    _audio_stopped = YES;
    os_unfair_lock_unlock(&_audio_lock);
}

- (void)stopSession {
    os_unfair_lock_lock(&_lock);
    _stopped = YES;
    SCStream *stream = _stream;
    _stream = nil;
    _stream_cfg = nil;
    VTCompressionSessionRef vt = _vt;
    _vt = NULL;
    os_unfair_lock_unlock(&_lock);

    os_unfair_lock_lock(&_audio_lock);
    _audio_stopped = YES;
    os_unfair_lock_unlock(&_audio_lock);

    if (stream) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [stream stopCaptureWithCompletionHandler:^(NSError *err) {
            (void)err;
            dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }
    if (_queue) {
        dispatch_sync(_queue, ^{});
    }
    if (vt) {
        VTCompressionSessionCompleteFrames(vt, kCMTimeInvalid);
        VTCompressionSessionInvalidate(vt);
        CFRelease(vt);
    }
    if (_audio_queue) {
        dispatch_sync(_audio_queue, ^{
            if (self->_audio_converter) {
                AudioConverterDispose(self->_audio_converter);
                self->_audio_converter = NULL;
            }
            free(self->_opus_out_buf);
            self->_opus_out_buf = NULL;
        });
    }

    os_unfair_lock_lock(&_lock);
    for (size_t i = 0; i < TR_RING_CAP; i++) {
        free(_ring[i].data);
        _ring[i].data = NULL;
    }
    _head = 0;
    _count = 0;
    if (_lastPixelBuf) {
        CVBufferRelease(_lastPixelBuf);
        _lastPixelBuf = NULL;
    }
    _lastInputPts = kCMTimeInvalid;
    os_unfair_lock_unlock(&_lock);

    os_unfair_lock_lock(&_audio_lock);
    for (size_t i = 0; i < TR_AUDIO_RING_CAP; i++) {
        free(_audio_ring[i].data);
        _audio_ring[i].data = NULL;
    }
    _audio_head = 0;
    _audio_count = 0;
    os_unfair_lock_unlock(&_audio_lock);
}

@end

static os_unfair_lock g_reg_lock = OS_UNFAIR_LOCK_INIT;
static struct {
    int64_t handle;
    __strong TrCaptureSession *session;
} g_sessions[TR_MAX_SESSIONS];
static int64_t g_next_handle = 1;

static os_unfair_lock g_curtain_lock = OS_UNFAIR_LOCK_INIT;
static pid_t g_curtain_pid = 0;
static int g_curtain_stdin_fd = -1;
static uint32_t g_curtain_wid = 0;
static uint32_t g_curtain_display_id = 0;
static BOOL g_curtain_glass = NO;

static TrCaptureSession *tr_lookup_session(int64_t handle) {
    if (handle <= 0) return nil;
    os_unfair_lock_lock(&g_reg_lock);
    TrCaptureSession *found = nil;
    for (int i = 0; i < TR_MAX_SESSIONS; i++) {
        if (g_sessions[i].handle == handle) {
            found = g_sessions[i].session;
            break;
        }
    }
    os_unfair_lock_unlock(&g_reg_lock);
    return found;
}

int64_t tr_mac_capture_start_ex(
    uint32_t display_id,
    uint32_t width,
    uint32_t height,
    uint32_t fps,
    uint32_t bitrate_kbps,
    int32_t hevc,
    int32_t capture_audio,
    int32_t show_cursor
) {
    @autoreleasepool {
        if (!CGPreflightScreenCaptureAccess()) {
            return 0;
        }
        __block SCShareableContent *content = nil;
        __block NSError *scErr = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                                  onScreenWindowsOnly:YES
                                                    completionHandler:^(SCShareableContent *c, NSError *e) {
            content = c;
            scErr = e;
            dispatch_semaphore_signal(sem);
        }];
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0 ||
            scErr != nil || content.displays.count == 0) {
            return 0;
        }

        CGDirectDisplayID targetId = display_id != 0 ? (CGDirectDisplayID)display_id : CGMainDisplayID();
        SCDisplay *target = nil;
        for (SCDisplay *d in content.displays) {
            if (d.displayID == targetId) { target = d; break; }
        }
        if (!target && display_id == 0) target = content.displays.firstObject;
        if (!target) return 0;

        uint32_t w = width > 0 ? width : (uint32_t)target.width;
        uint32_t h = height > 0 ? height : (uint32_t)target.height;
        w = (w / 2) * 2; if (w < 2) w = 2;
        h = (h / 2) * 2; if (h < 2) h = 2;
        uint32_t targetFps = (fps > 0 && fps <= 240) ? fps : 30u;
        uint32_t kbps = bitrate_kbps > 0 ? (bitrate_kbps > 500000u ? 500000u : bitrate_kbps) : 4000u;

        BOOL wantAudio = (capture_audio != 0);
        TrCaptureSession *sess = [[TrCaptureSession alloc] initWithHevc:(hevc != 0) captureAudio:wantAudio];
        sess->_display_id = (uint32_t)target.displayID;
        if (wantAudio && ![sess setupOpusEncoder]) {
            [sess stopSession];
            return 0;
        }

        NSDictionary *encSpec = @{
            (__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES,
        };
        VTCompressionSessionRef vt = NULL;
        OSStatus vtErr = VTCompressionSessionCreate(
            NULL,
            (int32_t)w,
            (int32_t)h,
            hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            (__bridge CFDictionaryRef)encSpec,
            NULL,
            NULL,
            tr_vt_output_cb,
            (__bridge void *)sess,
            &vt
        );
        if (vtErr != noErr || !vt) {
            [sess stopSession];
            return 0;
        }

        VTSessionSetProperty(vt, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_MaxFrameDelayCount, (__bridge CFNumberRef)@(1));
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef)@(targetFps));
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef)@(kbps * 1000u));
        NSArray *dataRateLimits = @[@(((double)kbps * 1000.0 / 8.0) * 2.5), @(1.0)];
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)dataRateLimits);
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)@(targetFps * 30));
        VTSessionSetProperty(vt, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFNumberRef)@(30.0));
        VTSessionSetProperty(
            vt,
            kVTCompressionPropertyKey_ProfileLevel,
            hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        );
        VTCompressionSessionPrepareToEncodeFrames(vt);
        sess->_vt = vt;

        os_unfair_lock_lock(&g_curtain_lock);
        uint32_t curtainWid = g_curtain_wid;
        uint32_t curtainDid = g_curtain_display_id;
        os_unfair_lock_unlock(&g_curtain_lock);

        NSArray<SCWindow *> *excludedWindows = @[];
        if (curtainWid != 0 && curtainDid == (uint32_t)target.displayID) {
            for (SCWindow *w in content.windows) {
                if ((uint32_t)w.windowID == curtainWid) {
                    excludedWindows = @[w];
                    break;
                }
            }
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:excludedWindows];
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        cfg.width = w;
        cfg.height = h;
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        cfg.minimumFrameInterval = CMTimeMake(95, (int32_t)(targetFps * 100));
        cfg.queueDepth = 6;
        cfg.showsCursor = (show_cursor != 0);
        if (wantAudio) {
            if (@available(macOS 13.0, *)) {
                cfg.capturesAudio = YES;
                cfg.excludesCurrentProcessAudio = YES;
                cfg.sampleRate = 48000;
                cfg.channelCount = TR_AUDIO_CHANNELS;
            }
        }

        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:sess];
        NSError *addErr = nil;
        if (![stream addStreamOutput:sess type:SCStreamOutputTypeScreen sampleHandlerQueue:sess->_queue error:&addErr] || addErr) {
            [sess stopSession];
            return 0;
        }
        if (wantAudio) {
            if (@available(macOS 13.0, *)) {
                NSError *addAudioErr = nil;
                if (![stream addStreamOutput:sess
                                        type:SCStreamOutputTypeAudio
                          sampleHandlerQueue:sess->_audio_queue
                                       error:&addAudioErr] || addAudioErr) {
                    [sess stopSession];
                    return 0;
                }
            }
        }

        __block NSError *startErr = nil;
        __block BOOL startCompleted = NO;
        __block BOOL startTimedOut = NO;
        dispatch_semaphore_t startSem = dispatch_semaphore_create(0);
        [stream startCaptureWithCompletionHandler:^(NSError *e) {
            os_unfair_lock_lock(&sess->_lock);
            startCompleted = YES;
            startErr = e;
            BOOL timedOut = startTimedOut;
            os_unfair_lock_unlock(&sess->_lock);
            if (timedOut) {
                if (e == nil) {
                    [stream stopCaptureWithCompletionHandler:^(NSError *se) {
                        (void)se;
                        (void)stream;
                    }];
                }
                return;
            }
            dispatch_semaphore_signal(startSem);
        }];
        long waitRc = dispatch_semaphore_wait(startSem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        BOOL startFailed = NO;
        os_unfair_lock_lock(&sess->_lock);
        if (waitRc != 0) {
            startTimedOut = YES;
            startFailed = YES;
            if (startCompleted && startErr == nil) {
                sess->_stream = stream;
                sess->_stream_cfg = cfg;
            }
        } else if (startErr != nil) {
            startFailed = YES;
        } else {
            sess->_stream = stream;
            sess->_stream_cfg = cfg;
        }
        os_unfair_lock_unlock(&sess->_lock);
        if (startFailed) {
            [sess stopSession];
            return 0;
        }

        os_unfair_lock_lock(&g_reg_lock);
        int64_t handle = 0;
        for (int i = 0; i < TR_MAX_SESSIONS; i++) {
            if (g_sessions[i].handle == 0) {
                handle = g_next_handle++;
                g_sessions[i].handle = handle;
                g_sessions[i].session = sess;
                break;
            }
        }
        os_unfair_lock_unlock(&g_reg_lock);

        if (handle == 0) {
            [sess stopSession];
            return 0;
        }

        // Close TOCTOU window: if the privacy curtain activated while startCapture was in flight,
        // apply window exclusion to this newly registered capture session immediately.
        os_unfair_lock_lock(&g_curtain_lock);
        uint32_t postCurtainWid = g_curtain_wid;
        uint32_t postCurtainDid = g_curtain_display_id;
        os_unfair_lock_unlock(&g_curtain_lock);
        if (postCurtainWid != 0 && postCurtainDid == (uint32_t)target.displayID && postCurtainWid != curtainWid) {
            [sess updateExcludedWindowId:postCurtainWid];
        }
        return handle;
    }
}

int64_t tr_mac_capture_start(
    uint32_t display_id,
    uint32_t width,
    uint32_t height,
    uint32_t fps,
    uint32_t bitrate_kbps,
    int32_t hevc
) {
    return tr_mac_capture_start_ex(display_id, width, height, fps, bitrate_kbps, hevc, 0, 0);
}

int32_t tr_mac_capture_peek_len(int64_t handle) {
    TrCaptureSession *sess = tr_lookup_session(handle);
    if (!sess) return -1;
    return [sess peekFrameLen];
}

int32_t tr_mac_capture_poll_frame(
    int64_t handle,
    uint8_t *buf,
    size_t cap,
    int64_t *pts_us_out,
    int32_t *keyframe_out
) {
    TrCaptureSession *sess = tr_lookup_session(handle);
    if (!sess) return -1;
    return [sess pollFrame:buf cap:cap ptsUsOut:pts_us_out kfOut:keyframe_out];
}

int32_t tr_mac_audio_poll_packet(
    int64_t handle,
    uint8_t *buf,
    size_t cap,
    int64_t *pts_us_out
) {
    TrCaptureSession *sess = tr_lookup_session(handle);
    if (!sess) return -1;
    return [sess pollAudioPacket:buf cap:cap ptsUsOut:pts_us_out];
}

void tr_mac_capture_request_keyframe(int64_t handle) {
    TrCaptureSession *sess = tr_lookup_session(handle);
    if (sess) [sess requestKeyframe];
}

void tr_mac_capture_set_bitrate(int64_t handle, uint32_t bitrate_kbps) {
    TrCaptureSession *sess = tr_lookup_session(handle);
    if (sess) [sess setBitrateKbps:bitrate_kbps];
}

void tr_mac_capture_set_show_cursor(int64_t handle, int32_t show_cursor) {
    TrCaptureSession *sess = tr_lookup_session(handle);
    if (sess) [sess setShowCursor:(show_cursor != 0)];
}

void tr_mac_capture_set_fps(int64_t handle, uint32_t fps) {
    TrCaptureSession *sess = tr_lookup_session(handle);
    if (sess) [sess setFps:fps];
}

void tr_mac_capture_stop(int64_t handle) {
    if (handle <= 0) return;
    os_unfair_lock_lock(&g_reg_lock);
    TrCaptureSession *sess = nil;
    BOOL anyActive = NO;
    for (int i = 0; i < TR_MAX_SESSIONS; i++) {
        if (g_sessions[i].handle == handle) {
            sess = g_sessions[i].session;
            g_sessions[i].handle = 0;
            g_sessions[i].session = nil;
        } else if (g_sessions[i].handle != 0) {
            anyActive = YES;
        }
    }
    os_unfair_lock_unlock(&g_reg_lock);
    if (sess) [sess stopSession];
    if (!anyActive) {
        os_unfair_lock_lock(&g_input_lock);
        CGEventFlags staleMods = g_active_mod_flags;
        g_active_mod_flags = 0;
        g_mouse_buttons_mask = 0;
        g_click_state = 1;
        os_unfair_lock_unlock(&g_input_lock);
        if (staleMods != 0) {
            CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)0x38, false);
            if (ev) {
                CGEventSetType(ev, kCGEventFlagsChanged);
                CGEventSetFlags(ev, 0);
                CGEventPost(kCGHIDEventTap, ev);
                CFRelease(ev);
            }
        }
    }
}

int32_t tr_mac_test_opus_encode_sine(uint8_t *out_buf, size_t out_cap) {
    if (!out_buf || out_cap == 0) return -1;
    @autoreleasepool {
        TrCaptureSession *sess = [[TrCaptureSession alloc] initWithHevc:NO captureAudio:YES];
        if (!sess || ![sess setupOpusEncoder]) {
            if (sess) [sess stopSession];
            return -1;
        }
        const double twoPi = 2.0 * M_PI;
        for (UInt32 i = 0; i < TR_OPUS_FRAME_SAMPLES; i++) {
            double s = sin(twoPi * 440.0 * (double)i / 48000.0) * 0.5;
            int16_t sample = (int16_t)(s * 32767.0);
            sess->_pcm_accum[i * TR_AUDIO_CHANNELS] = sample;
            sess->_pcm_accum[i * TR_AUDIO_CHANNELS + 1] = sample;
        }
        sess->_pcm_accum_frames = TR_OPUS_FRAME_SAMPLES;
        sess->_pcm_pts_us = 0;
        [sess encodeAccumulatedAudio];
        int64_t ptsUs = 0;
        int32_t len = [sess pollAudioPacket:out_buf cap:out_cap ptsUsOut:&ptsUs];
        [sess stopSession];
        return len > 0 ? len : -1;
    }
}

// ── Cursor Shape Detection ──────────────────────────────────────────────────

typedef struct {
    uint64_t hash;
    const char *shape;
} TrCursorShapeEntry;

#define TR_CURSOR_TABLE_CAP 96

typedef int32_t (*TrCursorSeedFn)(void);

static inline uint64_t tr_fnv1a_mix_u64(uint64_t h, uint64_t v) {
    const uint64_t prime = 0x100000001b3ULL;
    for (int i = 0; i < 8; i++) {
        h ^= (v & 0xffu);
        h *= prime;
        v >>= 8;
    }
    return h;
}

static inline uint64_t tr_fnv1a_mix_f64(uint64_t h, double d) {
    double normalized = d + 0.0;
    uint64_t bits = 0;
    memcpy(&bits, &normalized, sizeof(bits));
    return tr_fnv1a_mix_u64(h, bits);
}

static BOOL tr_cursor_fingerprint(NSCursor *cursor, uint64_t *outHash) {
    if (!cursor || !outHash) return NO;
    NSImage *image = cursor.image;
    if (!image) return NO;
    NSData *tiff = [image TIFFRepresentation];
    if (!tiff) return NO;

    uint64_t h = 0xcbf29ce484222325ULL;
    const uint64_t prime = 0x100000001b3ULL;

    NSPoint hot = cursor.hotSpot;
    NSSize sz = image.size;
    h = tr_fnv1a_mix_f64(h, (double)hot.x);
    h = tr_fnv1a_mix_f64(h, (double)hot.y);
    h = tr_fnv1a_mix_f64(h, (double)sz.width);
    h = tr_fnv1a_mix_f64(h, (double)sz.height);

    const uint8_t *bytes = (const uint8_t *)tiff.bytes;
    NSUInteger len = tiff.length;
    for (NSUInteger i = 0; i < len; i++) {
        h ^= (uint64_t)bytes[i];
        h *= prime;
    }

    *outHash = h;
    return YES;
}

static int32_t tr_copy_cursor_shape(const char *shape, uint8_t *buf, size_t cap) {
    size_t len = strlen(shape);
    size_t n = len < cap ? len : cap;
    if (n > (size_t)INT32_MAX) return -1;
    if (n > 0) memcpy(buf, shape, n);
    return (int32_t)n;
}

static void tr_register_cursor(TrCursorShapeEntry *table, size_t *count, size_t cap, NSCursor *cursor, const char *shape) {
    if (!table || !count || !cursor || !shape || *count >= cap) return;
    uint64_t fp = 0;
    if (!tr_cursor_fingerprint(cursor, &fp)) return;
    for (size_t j = 0; j < *count; j++) {
        if (table[j].hash == fp) return;
    }
    table[(*count)++] = (TrCursorShapeEntry){ fp, shape };
}

static void tr_register_cursor_selector(TrCursorShapeEntry *table, size_t *count, size_t cap, const char *selName, const char *shape) {
    if (!selName || !shape) return;
    SEL sel = sel_registerName(selName);
    if (![NSCursor respondsToSelector:sel]) return;
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id obj = [NSCursor performSelector:sel];
#pragma clang diagnostic pop
        if ([obj isKindOfClass:[NSCursor class]]) {
            tr_register_cursor(table, count, cap, (NSCursor *)obj, shape);
        }
    } @catch (NSException *e) {
        (void)e;
    }
}

int32_t tr_mac_cursor_shape(uint8_t *buf, size_t cap) {
    if (!buf || cap == 0) return -1;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (!CGCursorIsVisible()) {
        return tr_copy_cursor_shape("none", buf, cap);
    }
#pragma clang diagnostic pop

    static TrCursorSeedFn s_seed_fn = NULL;
    static TrCursorShapeEntry s_table[TR_CURSOR_TABLE_CAP];
    static size_t s_table_count = 0;
    static dispatch_once_t s_once;

    dispatch_once(&s_once, ^{
        NSApplicationLoad();
        void *sym = dlsym(RTLD_DEFAULT, "CGSCurrentCursorSeed");
        if (!sym) sym = dlsym(RTLD_DEFAULT, "SLSCurrentCursorSeed");
        if (sym) memcpy(&s_seed_fn, &sym, sizeof(s_seed_fn));

        @autoreleasepool {
            // Core public AppKit cursors
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor arrowCursor], "default");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor IBeamCursor], "text");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor IBeamCursorForVerticalLayout], "vertical-text");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor pointingHandCursor], "pointer");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor openHandCursor], "grab");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor closedHandCursor], "grabbing");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor crosshairCursor], "crosshair");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor operationNotAllowedCursor], "not-allowed");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor contextualMenuCursor], "context-menu");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor dragCopyCursor], "copy");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor dragLinkCursor], "alias");

            // Splitter / divider cursors (legacy + macOS 15+)
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "columnResizeCursor", "col-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "rowResizeCursor", "row-resize");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor resizeLeftRightCursor], "col-resize");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor resizeLeftCursor], "w-resize");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor resizeRightCursor], "e-resize");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor resizeUpDownCursor], "row-resize");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor resizeUpCursor], "n-resize");
            tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor resizeDownCursor], "s-resize");
#pragma clang diagnostic pop

            // Window edge & corner resize cursors (macOS 15+ public API)
            if (@available(macOS 15.0, *)) {
                tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor columnResizeCursorInDirections:NSHorizontalDirectionsAll], "col-resize");
                tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor columnResizeCursorInDirections:NSHorizontalDirectionsLeft], "w-resize");
                tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor columnResizeCursorInDirections:NSHorizontalDirectionsRight], "e-resize");
                tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor rowResizeCursorInDirections:NSVerticalDirectionsAll], "row-resize");
                tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor rowResizeCursorInDirections:NSVerticalDirectionsUp], "n-resize");
                tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor rowResizeCursorInDirections:NSVerticalDirectionsDown], "s-resize");

                struct {
                    NSCursorFrameResizePosition pos;
                    const char *shape;
                } frameDefs[] = {
                    { NSCursorFrameResizePositionLeft,        "ew-resize" },
                    { NSCursorFrameResizePositionRight,       "ew-resize" },
                    { NSCursorFrameResizePositionTop,         "ns-resize" },
                    { NSCursorFrameResizePositionBottom,      "ns-resize" },
                    { NSCursorFrameResizePositionTopLeft,     "nwse-resize" },
                    { NSCursorFrameResizePositionBottomRight, "nwse-resize" },
                    { NSCursorFrameResizePositionTopRight,    "nesw-resize" },
                    { NSCursorFrameResizePositionBottomLeft,  "nesw-resize" },
                };
                NSCursorFrameResizeDirections dirs[] = {
                    NSCursorFrameResizeDirectionsAll,
                    NSCursorFrameResizeDirectionsInward,
                    NSCursorFrameResizeDirectionsOutward,
                };
                for (size_t i = 0; i < sizeof(frameDefs) / sizeof(frameDefs[0]); i++) {
                    for (size_t d = 0; d < sizeof(dirs) / sizeof(dirs[0]); d++) {
                        NSCursor *fc = [NSCursor frameResizeCursorFromPosition:frameDefs[i].pos inDirections:dirs[d]];
                        tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, fc, frameDefs[i].shape);
                    }
                }
                tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor zoomInCursor], "zoom-in");
                tr_register_cursor(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, [NSCursor zoomOutCursor], "zoom-out");
            }

            // AppKit system window-resize & utility selectors (covers macOS 13/14 + extra variants)
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeEastWestCursor", "ew-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeEastCursor", "e-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeWestCursor", "w-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeNorthSouthCursor", "ns-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeNorthCursor", "n-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeSouthCursor", "s-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeNorthWestSouthEastCursor", "nwse-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeNorthWestCursor", "nw-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeSouthEastCursor", "se-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeNorthEastSouthWestCursor", "nesw-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeNorthEastCursor", "ne-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_windowResizeSouthWestCursor", "sw-resize");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_moveCursor", "move");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_helpCursor", "help");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_zoomInCursor", "zoom-in");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_zoomOutCursor", "zoom-out");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_waitCursor", "wait");
            tr_register_cursor_selector(s_table, &s_table_count, TR_CURSOR_TABLE_CAP, "_busyButClickableCursor", "progress");
        }
    });

    static os_unfair_lock s_cache_lock = OS_UNFAIR_LOCK_INIT;
    static int32_t s_cached_seed = 0;
    static const char *s_cached_shape = "default";

    int32_t seed = s_seed_fn ? s_seed_fn() : 0;
    if (seed != 0) {
        os_unfair_lock_lock(&s_cache_lock);
        if (s_cached_seed == seed) {
            const char *cached = s_cached_shape;
            os_unfair_lock_unlock(&s_cache_lock);
            return tr_copy_cursor_shape(cached, buf, cap);
        }
        os_unfair_lock_unlock(&s_cache_lock);
    }

    @autoreleasepool {
        NSCursor *current = [NSCursor currentSystemCursor];
        const char *shape = "default";
        uint64_t fp = 0;
        if (current && tr_cursor_fingerprint(current, &fp)) {
            for (size_t i = 0; i < s_table_count; i++) {
                if (s_table[i].hash == fp) {
                    shape = s_table[i].shape;
                    break;
                }
            }
        }
        if (seed != 0 && current) {
            os_unfair_lock_lock(&s_cache_lock);
            s_cached_seed = seed;
            s_cached_shape = shape;
            os_unfair_lock_unlock(&s_cache_lock);
        }
        return tr_copy_cursor_shape(shape, buf, cap);
    }
}

// ── Native WebKit Viewer ────────────────────────────────────────────────────

@protocol TrPasteboardCaptureDelegate <NSObject>
- (void)capturePasteboardForCommandV;
- (void)handleCapsLockFlagsChanged:(NSEvent *)event;
@end

@interface TrViewerWebView : WKWebView {
    BOOL _forwardingKeyEquiv;
}
@property(nonatomic, weak) id<TrPasteboardCaptureDelegate> pasteDelegate;
@end

@implementation TrViewerWebView
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (_forwardingKeyEquiv) {
        return NO;
    }
    if (event.type == NSEventTypeKeyDown) {
        NSEventModifierFlags mods =
            event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        if ((mods & NSEventModifierFlagCommand) != 0) {
            // Match by physical macOS keyCode so shortcuts work identically in EN and RU layouts.
            // Keep only Cmd+Q (quit viewer) and Opt+Cmd+M (toggle telemetry panel) local;
            // forward every other Cmd+key shortcut directly to the remote Mac.
            uint16_t kc = event.keyCode;
            NSEventModifierFlags otherMods = mods & ~NSEventModifierFlagCommand;
            if (kc == 0x0C && otherMods == 0) {
                return [super performKeyEquivalent:event];
            }
            if (kc == 0x2E && otherMods == NSEventModifierFlagOption) {
                return [super performKeyEquivalent:event];
            }
            if (kc == 0x09 && (otherMods == 0 || otherMods == NSEventModifierFlagShift)) {
                [self.pasteDelegate capturePasteboardForCommandV];
            }
            _forwardingKeyEquiv = YES;
            @try {
                [self keyDown:event];
            } @finally {
                _forwardingKeyEquiv = NO;
            }
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

- (void)keyDown:(NSEvent *)event {
    if (!_forwardingKeyEquiv && event.type == NSEventTypeKeyDown) {
        NSEventModifierFlags mods =
            event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        if ((mods & NSEventModifierFlagCommand) != 0) {
            uint16_t kc = event.keyCode;
            NSEventModifierFlags otherMods = mods & ~NSEventModifierFlagCommand;
            if (kc == 0x09 && (otherMods == 0 || otherMods == NSEventModifierFlagShift)) {
                [self.pasteDelegate capturePasteboardForCommandV];
            }
        }
    }
    [super keyDown:event];
}

- (void)flagsChanged:(NSEvent *)event {
    if (event.keyCode == 0x39 && tr_mac_tis_roman_switch_enabled()) {
        [self.pasteDelegate handleCapsLockFlagsChanged:event];
        return;
    }
    [super flagsChanged:event];
}
@end

static BOOL tr_viewer_is_http_scheme(NSString *scheme) {
    if (!scheme || scheme.length == 0) return NO;
    return [scheme caseInsensitiveCompare:@"http"] == NSOrderedSame
        || [scheme caseInsensitiveCompare:@"https"] == NSOrderedSame;
}

static BOOL tr_viewer_is_loopback_host(NSString *host) {
    if (!host || host.length == 0) return NO;
    return [host isEqualToString:@"127.0.0.1"]
        || [host caseInsensitiveCompare:@"localhost"] == NSOrderedSame
        || [host isEqualToString:@"::1"];
}

static NSInteger tr_viewer_effective_port(NSString *scheme, NSNumber *port) {
    if (port) {
        NSInteger p = port.integerValue;
        if (p < 0 || p > 65535) return -1;
        if (p > 0) return p;
    }
    if (!scheme) return -1;
    if ([scheme caseInsensitiveCompare:@"http"] == NSOrderedSame) return 80;
    if ([scheme caseInsensitiveCompare:@"https"] == NSOrderedSame) return 443;
    return -1;
}

static BOOL tr_viewer_origin_matches_base(WKSecurityOrigin *origin, NSURL *baseURL) {
    if (!origin || !baseURL) return NO;
    NSString *baseScheme = baseURL.scheme;
    NSString *baseHost = baseURL.host;
    if (!tr_viewer_is_http_scheme(baseScheme) || !baseHost || baseHost.length == 0) {
        return NO;
    }
    NSString *origProto = origin.protocol;
    NSString *origHost = origin.host;
    if (!origProto || !origHost) return NO;
    if ([origProto caseInsensitiveCompare:baseScheme] != NSOrderedSame) return NO;
    if ([origHost caseInsensitiveCompare:baseHost] != NSOrderedSame) return NO;
    NSInteger basePort = tr_viewer_effective_port(baseScheme, baseURL.port);
    NSInteger origPort = tr_viewer_effective_port(origProto, @(origin.port));
    return basePort > 0 && origPort == basePort;
}

static BOOL tr_viewer_url_matches_base(NSURL *navURL, NSURL *baseURL) {
    if (!navURL || !baseURL) return NO;
    NSString *navScheme = navURL.scheme;
    NSString *baseScheme = baseURL.scheme;
    if (!tr_viewer_is_http_scheme(navScheme) || !tr_viewer_is_http_scheme(baseScheme)) {
        return NO;
    }
    if ([navScheme caseInsensitiveCompare:baseScheme] != NSOrderedSame) return NO;
    NSString *navHost = navURL.host;
    NSString *baseHost = baseURL.host;
    if (!navHost || navHost.length == 0 || !baseHost || baseHost.length == 0) {
        return NO;
    }
    if ([navHost caseInsensitiveCompare:baseHost] != NSOrderedSame) return NO;
    NSInteger basePort = tr_viewer_effective_port(baseScheme, baseURL.port);
    NSInteger navPort = tr_viewer_effective_port(navScheme, navURL.port);
    return basePort > 0 && navPort == basePort;
}

static BOOL tr_viewer_is_allowed_main_frame_message(WKScriptMessage *message, NSURL *baseURL) {
    if (!message || !message.frameInfo || !message.frameInfo.isMainFrame) {
        return NO;
    }
    return tr_viewer_origin_matches_base(message.frameInfo.securityOrigin, baseURL);
}

static BOOL tr_viewer_is_valid_session_id(NSString *sid) {
    if (!sid) return NO;
    NSUInteger len = sid.length;
    if (len == 0 || len > 64) return NO;
    for (NSUInteger i = 0; i < len; i++) {
        unichar c = [sid characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z')
               || (c >= 'A' && c <= 'Z')
               || (c >= '0' && c <= '9')
               || c == '_' || c == '-';
        if (!ok) return NO;
    }
    return YES;
}

@interface TrAudioPrefsHandler : NSObject <WKScriptMessageHandler>
@property(nonatomic, copy, readonly) NSString *enabledKey;
@property(nonatomic, copy, readonly) NSString *volumeKey;
@property(nonatomic, copy, readonly) NSString *muteHostKey;
@property(nonatomic, copy, readonly) NSString *clipboardKey;
@property(nonatomic, strong, readonly) NSURL *baseURL;
- (instancetype)initWithEnabledKey:(NSString *)enabledKey
                         volumeKey:(NSString *)volumeKey
                       muteHostKey:(NSString *)muteHostKey
                      clipboardKey:(NSString *)clipboardKey
                           baseURL:(NSURL *)baseURL;
@end

@implementation TrAudioPrefsHandler
- (instancetype)initWithEnabledKey:(NSString *)enabledKey
                         volumeKey:(NSString *)volumeKey
                       muteHostKey:(NSString *)muteHostKey
                      clipboardKey:(NSString *)clipboardKey
                           baseURL:(NSURL *)baseURL {
    self = [super init];
    if (self) {
        _enabledKey = [enabledKey copy];
        _volumeKey = [volumeKey copy];
        _muteHostKey = [muteHostKey copy];
        _clipboardKey = [clipboardKey copy];
        _baseURL = baseURL;
    }
    return self;
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    if (!tr_viewer_is_allowed_main_frame_message(message, _baseURL)) {
        return;
    }
    if (![message.body isKindOfClass:[NSDictionary class]]) {
        return;
    }
    NSDictionary *dict = (NSDictionary *)message.body;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id audioObj = dict[@"audio"];
    if ([audioObj isKindOfClass:[NSNumber class]]) {
        [defaults setBool:[(NSNumber *)audioObj boolValue] forKey:_enabledKey];
    }
    id volumeObj = dict[@"volume"];
    if ([volumeObj isKindOfClass:[NSNumber class]]) {
        double rawVol = [(NSNumber *)volumeObj doubleValue];
        if (isfinite(rawVol)) {
            NSInteger vol = (NSInteger)llround(rawVol);
            if (vol < 0) vol = 0;
            if (vol > 150) vol = 150;
            [defaults setInteger:vol forKey:_volumeKey];
        }
    }
    id muteHostObj = dict[@"muteHost"];
    if ([muteHostObj isKindOfClass:[NSNumber class]]) {
        [defaults setBool:[(NSNumber *)muteHostObj boolValue] forKey:_muteHostKey];
    }
    id clipboardObj = dict[@"clipboard"];
    if ([clipboardObj isKindOfClass:[NSNumber class]]) {
        [defaults setBool:[(NSNumber *)clipboardObj boolValue] forKey:_clipboardKey];
    }
}
@end

static long tr_diag_long(NSDictionary *dict, NSString *key, long fallback) {
    id val = dict[key];
    if (![val isKindOfClass:[NSNumber class]]) return fallback;
    double d = [(NSNumber *)val doubleValue];
    if (!isfinite(d)) return fallback;
    if (d >= (double)LONG_MAX) return LONG_MAX;
    if (d <= (double)LONG_MIN) return LONG_MIN;
    return (long)llround(d);
}

static int tr_diag_bool(NSDictionary *dict, NSString *key) {
    id val = dict[key];
    if ([val isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)val boolValue] ? 1 : 0;
    }
    return 0;
}

static void tr_diag_copy_token(NSDictionary *dict, NSString *key, char *out, size_t cap, const char *fallback) {
    if (!out || cap == 0) return;
    id val = dict[key];
    if (![val isKindOfClass:[NSString class]]) {
        snprintf(out, cap, "%s", fallback);
        return;
    }
    NSString *s = (NSString *)val;
    size_t j = 0;
    for (NSUInteger i = 0; i < s.length && j + 1 < cap; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
            || (c >= '0' && c <= '9') || c == '-' || c == '_') {
            out[j++] = (char)c;
        }
    }
    if (j == 0) {
        snprintf(out, cap, "%s", fallback);
    } else {
        out[j] = '\0';
    }
}

static void tr_diag_copy_err(NSDictionary *dict, NSString *key, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = '\0';
    id val = dict[key];
    if (![val isKindOfClass:[NSString class]]) return;
    NSString *s = (NSString *)val;
    size_t maxChars = cap - 1;
    if (maxChars > 120) maxChars = 120;
    size_t j = 0;
    for (NSUInteger i = 0; i < s.length && j < maxChars; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= 0x20 && c <= 0x7E) {
            out[j++] = (c == '"') ? '\'' : (char)c;
        } else if (c == '\n' || c == '\r' || c == '\t') {
            if (j > 0 && out[j - 1] != ' ') out[j++] = ' ';
        }
    }
    out[j] = '\0';
}

static FILE *tr_viewer_diag_log_open(BOOL truncate) {
    NSString *tmp = NSTemporaryDirectory();
    if (!tmp || tmp.length == 0) return NULL;
    NSString *path = [tmp stringByAppendingPathComponent:@"picoframe-viewer-diag.log"];
    const char *cpath = [path fileSystemRepresentation];
    if (!cpath) return NULL;
    int flags = O_WRONLY | O_CREAT | O_NOFOLLOW | (truncate ? O_TRUNC : O_APPEND);
    int fd = open(cpath, flags, 0600);
    if (fd < 0) return NULL;
    struct stat st;
    if (!truncate && fstat(fd, &st) == 0 && st.st_size > 65536) {
        if (ftruncate(fd, 0) != 0) {
            close(fd);
            return NULL;
        }
        lseek(fd, 0, SEEK_SET);
    }
    return fdopen(fd, truncate ? "w" : "a");
}

static void tr_viewer_diag_write_line(BOOL allowFileLog, const char *line) {
    if (!line) return;
    fprintf(stderr, "%s\n", line);
    fflush(stderr);
    if (!allowFileLog) return;
    FILE *f = tr_viewer_diag_log_open(NO);
    if (!f) return;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tm_buf;
    localtime_r(&tv.tv_sec, &tm_buf);
    fprintf(
        f,
        "%02d:%02d:%02d.%03d %s\n",
        tm_buf.tm_hour, tm_buf.tm_min, tm_buf.tm_sec, (int)(tv.tv_usec / 1000), line
    );
    fclose(f);
}

@interface TrViewerDiagHandler : NSObject <WKScriptMessageHandler>
@property(nonatomic, strong, readonly) NSURL *baseURL;
@property(nonatomic, assign, readonly) BOOL logToFile;
- (instancetype)initWithBaseURL:(NSURL *)baseURL logToFile:(BOOL)logToFile;
@end

@implementation TrViewerDiagHandler
- (instancetype)initWithBaseURL:(NSURL *)baseURL logToFile:(BOOL)logToFile {
    self = [super init];
    if (self) {
        _baseURL = baseURL;
        _logToFile = logToFile;
    }
    return self;
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    if (!tr_viewer_is_allowed_main_frame_message(message, _baseURL)) {
        return;
    }
    if (![message.body isKindOfClass:[NSDictionary class]]) {
        return;
    }
    NSDictionary *dict = (NSDictionary *)message.body;
    id rawEvent = dict[@"event"];
    if ([rawEvent isKindOfClass:[NSString class]] && [(NSString *)rawEvent length] > 0) {
        char evBuf[48];
        tr_diag_copy_token(dict, @"event", evBuf, sizeof(evBuf), "event");
        long w = tr_diag_long(dict, @"w", 0);
        long ready = tr_diag_long(dict, @"ready", 0);
        int paused = tr_diag_bool(dict, @"paused");
        int muted = tr_diag_bool(dict, @"muted");
        int trackMuted = tr_diag_bool(dict, @"trackMuted");
        long dec = tr_diag_long(dict, @"dec", -1);
        long kf = tr_diag_long(dict, @"kf", -1);
        long drop = tr_diag_long(dict, @"drop", -1);
        long frz = tr_diag_long(dict, @"frz", -1);
        long lost = tr_diag_long(dict, @"lost", -1);
        long nack = tr_diag_long(dict, @"nack", -1);
        long jbMs = tr_diag_long(dict, @"jbMs", -1);
        long rtt = tr_diag_long(dict, @"rtt", -1);
        long pres = tr_diag_long(dict, @"pres", -1);
        long luma = tr_diag_long(dict, @"luma", -1);
        int focus = tr_diag_bool(dict, @"focus");
        char dcBuf[24];
        tr_diag_copy_token(dict, @"dc", dcBuf, sizeof(dcBuf), "none");
        long dcQueued = tr_diag_long(dict, @"dcBuf", -1);
        long pendMs = tr_diag_long(dict, @"pendMs", 0);
        char line[512];
        snprintf(
            line,
            sizeof(line),
            "[viewer-diag] event=%s w=%ld ready=%ld paused=%d muted=%d trkMuted=%d dec=%ld kf=%ld drop=%ld frz=%ld lost=%ld nack=%ld jbMs=%ld rtt=%ld pres=%ld luma=%ld focus=%d dc=%s dcBuf=%ld pendMs=%ld",
            evBuf, w, ready, paused, muted, trackMuted, dec, kf, drop, frz, lost, nack, jbMs, rtt, pres, luma, focus, dcBuf, dcQueued, pendMs
        );
        tr_viewer_diag_write_line(_logToFile, line);
        return;
    }
    long w = tr_diag_long(dict, @"w", 0);
    long h = tr_diag_long(dict, @"h", 0);
    long ready = tr_diag_long(dict, @"ready", 0);
    int paused = tr_diag_bool(dict, @"paused");
    int muted = tr_diag_bool(dict, @"muted");
    long decoded = tr_diag_long(dict, @"decoded", -1);
    long pkts = tr_diag_long(dict, @"pkts", -1);
    int overlayHidden = tr_diag_bool(dict, @"overlayHidden");
    char iceBuf[32];
    char connBuf[32];
    char errBuf[121];
    tr_diag_copy_token(dict, @"ice", iceBuf, sizeof(iceBuf), "none");
    tr_diag_copy_token(dict, @"conn", connBuf, sizeof(connBuf), "none");
    tr_diag_copy_err(dict, @"err", errBuf, sizeof(errBuf));
    char line[512];
    snprintf(
        line,
        sizeof(line),
        "[viewer-diag] w=%ld h=%ld ready=%ld paused=%d muted=%d decoded=%ld pkts=%ld ice=%s conn=%s overlayHidden=%d err=\"%s\"",
        w, h, ready, paused, muted, decoded, pkts, iceBuf, connBuf, overlayHidden, errBuf
    );
    tr_viewer_diag_write_line(_logToFile, line);
}
@end

static NSString *tr_audio_prefs_sanitize_title(NSString *title) {
    NSString *trimmed = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed || trimmed.length == 0) {
        return @"TailRemote";
    }
    NSUInteger len = trimmed.length;
    if (len > 128) len = 128;
    unichar buf[128];
    for (NSUInteger i = 0; i < len; i++) {
        unichar c = [trimmed characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z')
               || (c >= 'A' && c <= 'Z')
               || (c >= '0' && c <= '9')
               || c == '.' || c == '_' || c == '-';
        buf[i] = ok ? c : '_';
    }
    NSString *sanitized = [[NSString alloc] initWithCharacters:buf length:len];
    return sanitized.length > 0 ? sanitized : @"TailRemote";
}

static NSString *tr_viewer_json_string_literal(NSString *s) {
    NSArray *arr = @[s ?: @""];
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:arr options:0 error:&err];
    if (!data || err) return @"\"\"";
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!json || json.length < 2) return @"\"\"";
    if (![json hasPrefix:@"["] || ![json hasSuffix:@"]"]) return @"\"\"";
    NSString *inner = [json substringWithRange:NSMakeRange(1, json.length - 2)];
    inner = [inner stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"];
    inner = [inner stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
    return inner;
}

@interface TrSessionHandler : NSObject <WKScriptMessageHandler>
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong, readonly) NSURL *baseURL;
- (instancetype)initWithBaseURL:(NSURL *)baseURL;
@end

@interface TrViewerDelegate : NSObject <NSWindowDelegate, WKNavigationDelegate, WKDownloadDelegate, TrPasteboardCaptureDelegate>
@property(nonatomic, weak) NSWindow *window;
@property(nonatomic, weak) WKWebView *webView;
@property(nonatomic, strong) NSButton *muteButton;
@property(nonatomic, strong) NSSlider *volumeSlider;
@property(nonatomic, strong) NSTextField *volumeLabel;
@property(nonatomic, strong) NSButton *muteHostButton;
@property(nonatomic, strong) NSButton *hudButton;
@property(nonatomic, strong) NSButton *curtainButton;
@property(nonatomic, strong) NSButton *displayButton;
@property(nonatomic, strong) NSButton *controlsButton;
@property(nonatomic, assign) BOOL controlsVisible;
@property(nonatomic, assign) BOOL draggingVolumeSlider;
@property(nonatomic, assign) NSInteger lastSliderSent;
@property(nonatomic, strong) id<NSObject> activityToken;
@property(nonatomic, strong) id<NSObject> inputSourceObserver;
@property(nonatomic, copy) NSString *lastInputSourceId;
@property(nonatomic, assign) BOOL lastCapsLockFlagOn;
@property(nonatomic, assign) BOOL capsLockSwitchHandledForPress;
@property(nonatomic, assign) uint64_t capsLockFallbackToken;
@property(nonatomic, assign) uint64_t lastCapsLockKeyDownNs;
@property(nonatomic, assign) NSInteger lastPasteboardChangeCount;
@property(nonatomic, assign) BOOL clipboardReadInFlight;
@property(nonatomic, strong) dispatch_queue_t clipboardQueue;
@property(nonatomic, strong) NSTimer *clipboardTimer;
@property(nonatomic, copy) NSString *capturedPasteText;
@property(nonatomic, assign) BOOL capturedPasteChanged;
@property(nonatomic, assign) uint64_t capturedPasteAtNs;
@property(nonatomic, assign) uint64_t suppressPasteboardPollUntilNs;
@property(nonatomic, copy) NSString *activeSessionId;
@property(nonatomic, copy) NSString *baseTitle;
@property(nonatomic, copy) NSString *activeDisplayName;
@property(nonatomic, weak) NSView *titlebarAccessoryView;
@property(nonatomic, strong) NSURL *baseURL;
@property(nonatomic, assign) BOOL cleanedUp;
@property(nonatomic, assign) BOOL wasOccluded;
@property(nonatomic, strong) NSView *noticeView;
@property(nonatomic, weak) NSTextField *noticeTitle;
@property(nonatomic, weak) NSTextField *noticeDetail;
@property(nonatomic, strong) NSTimer *loadTimer;
- (void)loadPage;
- (void)cleanupViewerState;
- (void)syncWindowTitle;
- (void)pollLocalPasteboard;
- (void)quitViewer:(id)sender;
- (void)toggleControls:(id)sender;
- (void)toggleMute:(id)sender;
- (void)volumeSliderChanged:(id)sender;
- (void)toggleMuteHost:(id)sender;
- (void)toggleHud:(id)sender;
- (void)toggleCurtain:(id)sender;
- (void)syncCurtainAvailable:(BOOL)available on:(BOOL)on;
- (void)toggleDisplays:(id)sender;
- (void)syncControlsButton:(BOOL)visible;
- (void)syncQuickStateAudio:(BOOL)audio
                     volume:(NSInteger)volume
                   muteHost:(BOOL)muteHost
                        hud:(BOOL)hud
                      panel:(NSString *)panelKind;
@end

@implementation TrSessionHandler
- (instancetype)initWithBaseURL:(NSURL *)baseURL {
    self = [super init];
    if (self) {
        _baseURL = baseURL;
    }
    return self;
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    if (!tr_viewer_is_allowed_main_frame_message(message, _baseURL)) return;
    if (![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *dict = (NSDictionary *)message.body;
    TrViewerDelegate *del = (TrViewerDelegate *)self.delegate;
    if (!del) return;
    id action = dict[@"action"];
    if ([action isKindOfClass:[NSString class]] && [(NSString *)action isEqualToString:@"unlockPlayback"]) {
        NSWindow *win = del.window;
        WKWebView *wv = del.webView;
        if (win && wv) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSRect b = wv.bounds;
                NSPoint pt = [wv convertPoint:NSMakePoint(NSMidX(b), NSMidY(b)) toView:nil];
                NSTimeInterval ts = [[NSProcessInfo processInfo] systemUptime];
                NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                   location:pt
                                              modifierFlags:0
                                                  timestamp:ts
                                               windowNumber:win.windowNumber
                                                    context:nil
                                                eventNumber:0
                                                 clickCount:1
                                                   pressure:1.0f];
                NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                                 location:pt
                                            modifierFlags:0
                                                timestamp:ts + 0.01
                                             windowNumber:win.windowNumber
                                                  context:nil
                                              eventNumber:0
                                               clickCount:1
                                                 pressure:0.0f];
                if (down) [wv mouseDown:down];
                if (up) [wv mouseUp:up];
            });
        }
        return;
    }
    if ([action isKindOfClass:[NSString class]] && [(NSString *)action isEqualToString:@"toolbarState"]) {
        BOOL vis = [dict[@"visible"] isKindOfClass:[NSNumber class]] && [(NSNumber *)dict[@"visible"] boolValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            [del syncControlsButton:vis];
        });
        return;
    }
    if ([action isKindOfClass:[NSString class]] && [(NSString *)action isEqualToString:@"quickState"]) {
        BOOL audioOn = [dict[@"audio"] isKindOfClass:[NSNumber class]] && [(NSNumber *)dict[@"audio"] boolValue];
        NSInteger vol = [dict[@"volume"] isKindOfClass:[NSNumber class]] ? [(NSNumber *)dict[@"volume"] integerValue] : 0;
        if (vol < 0) vol = 0;
        if (vol > 150) vol = 150;
        BOOL muteHost = [dict[@"muteHost"] isKindOfClass:[NSNumber class]] && [(NSNumber *)dict[@"muteHost"] boolValue];
        BOOL hudOn = [dict[@"hud"] isKindOfClass:[NSNumber class]] && [(NSNumber *)dict[@"hud"] boolValue];
        NSString *panelKind = [dict[@"panel"] isKindOfClass:[NSString class]] ? [(NSString *)dict[@"panel"] copy] : @"";
        BOOL curtainOn = [dict[@"curtain"] isKindOfClass:[NSNumber class]] && [(NSNumber *)dict[@"curtain"] boolValue];
        BOOL curtainAvailable = [dict[@"curtainAvailable"] isKindOfClass:[NSNumber class]] && [(NSNumber *)dict[@"curtainAvailable"] boolValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            [del syncQuickStateAudio:audioOn volume:vol muteHost:muteHost hud:hudOn panel:panelKind];
            [del syncCurtainAvailable:curtainAvailable on:curtainOn];
        });
        return;
    }
    id rawId = dict[@"id"];
    NSString *nextSid = nil;
    if ([rawId isKindOfClass:[NSString class]]) {
        NSString *sid = (NSString *)rawId;
        if (tr_viewer_is_valid_session_id(sid)) {
            nextSid = [sid copy];
        }
    }
    id rawDisp = dict[@"display"];
    NSString *nextDisp = nil;
    if ([rawDisp isKindOfClass:[NSString class]]) {
        NSCharacterSet *ctrl = [NSCharacterSet controlCharacterSet];
        NSArray<NSString *> *parts = [(NSString *)rawDisp componentsSeparatedByCharactersInSet:ctrl];
        NSString *joined = [[parts componentsJoinedByString:@" "]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (joined.length > 64) {
            joined = [joined substringToIndex:64];
        }
        if (joined.length > 0) {
            nextDisp = joined;
        }
    }
    del.activeSessionId = nextSid;
    del.activeDisplayName = nextSid ? nextDisp : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [del syncWindowTitle];
    });
}
@end

static void tr_viewer_delete_session_sync(NSURL *baseURL, NSString *sessionId) {
    if (!baseURL || !tr_viewer_is_valid_session_id(sessionId)) return;
    if (!tr_viewer_is_http_scheme(baseURL.scheme)) return;
    if (!tr_viewer_is_loopback_host(baseURL.host)) return;
    NSURLComponents *comps = [NSURLComponents componentsWithURL:baseURL resolvingAgainstBaseURL:NO];
    if (!comps) return;
    comps.path = [@"/api/sessions/" stringByAppendingString:sessionId];
    comps.query = nil;
    comps.fragment = nil;
    NSURL *delURL = comps.URL;
    if (!delURL) return;

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:delURL];
    req.HTTPMethod = @"DELETE";
    req.timeoutInterval = 0.35;

    NSURLSessionConfiguration *sc = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sc.timeoutIntervalForRequest = 0.35;
    sc.timeoutIntervalForResource = 0.35;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:sc];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [sess dataTaskWithRequest:req
                                         completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                                             (void)d; (void)r; (void)e;
                                             dispatch_semaphore_signal(sem);
                                         }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)));
    [sess invalidateAndCancel];
}

/// Covers the page until it has loaded, so a host that does not answer never leaves a blank window.
static NSView *tr_viewer_make_notice(NSRect frame, NSTextField **titleOut, NSTextField **detailOut) {
    NSView *view = [[NSView alloc] initWithFrame:frame];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    view.wantsLayer = YES;
    view.layer.backgroundColor = [NSColor colorWithSRGBRed:0x0b / 255.0 green:0x0c / 255.0 blue:0x10 / 255.0 alpha:1.0].CGColor;

    NSTextField *title = [NSTextField labelWithString:@""];
    title.font = [NSFont systemFontOfSize:20.0 weight:NSFontWeightSemibold];
    title.textColor = [NSColor colorWithWhite:1.0 alpha:0.92];
    NSTextField *detail = [NSTextField wrappingLabelWithString:@""];
    detail.font = [NSFont systemFontOfSize:14.0];
    detail.textColor = [NSColor colorWithWhite:1.0 alpha:0.6];
    detail.alignment = NSTextAlignmentCenter;
    detail.selectable = NO;

    NSStackView *stack = [NSStackView stackViewWithViews:@[title, detail]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.spacing = 10.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:view.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [detail.widthAnchor constraintLessThanOrEqualToConstant:460.0],
        [stack.widthAnchor constraintLessThanOrEqualToAnchor:view.widthAnchor constant:-40.0],
    ]];
    *titleOut = title;
    *detailOut = detail;
    return view;
}

@implementation TrViewerDelegate
- (void)showNotice:(NSString *)title detail:(NSString *)detail {
    WKWebView *webView = self.webView;
    if (!webView || self.cleanedUp) return;
    if (!self.noticeView) {
        NSTextField *titleField = nil, *detailField = nil;
        self.noticeView = tr_viewer_make_notice(webView.bounds, &titleField, &detailField);
        self.noticeTitle = titleField;
        self.noticeDetail = detailField;
        [webView addSubview:self.noticeView];
    }
    self.noticeTitle.stringValue = title;
    self.noticeDetail.stringValue = detail;
    fprintf(stderr, "[viewer-diag] notice=\"%s\"\n", title.UTF8String);
}

- (void)after:(NSTimeInterval)seconds run:(void (^)(TrViewerDelegate *))block {
    [self.loadTimer invalidate];
    __weak TrViewerDelegate *weakSelf = self;
    self.loadTimer = [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        TrViewerDelegate *me = weakSelf;
        if (me && !me.cleanedUp) block(me);
    }];
}

- (void)loadPage {
    if (!self.noticeView) [self showNotice:@"Connecting…" detail:@""];
    // A slow Mac still gets time to answer after the notice appears.
    [self.webView loadRequest:[NSURLRequest requestWithURL:self.baseURL
                                               cachePolicy:NSURLRequestUseProtocolCachePolicy
                                           timeoutInterval:30.0]];
    [self after:8.0 run:^(TrViewerDelegate *me) {
        [me showNotice:@"The other Mac is not answering"
                detail:@"PicoFrame on that Mac accepted the connection but has not sent the page. "
                       @"The Mac may be overloaded or stuck. Still trying…"];
    }];
}

- (void)pageFailed:(NSError *)error {
    fprintf(stderr, "[viewer-diag] nav_error code=%ld\n", (long)(error ? error.code : -1));
    // Replaced by a newer load, or turned into a download.
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) return;
    if ([error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 102) return;
    if (!error) {
        [self showNotice:@"The viewer page stopped" detail:@"Opening it again…"];
    } else if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorTimedOut) {
        [self showNotice:@"The other Mac is not answering"
                  detail:@"It may be asleep, overloaded or stuck. Trying again…"];
    } else if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCannotConnectToHost) {
        [self showNotice:@"Cannot reach the other Mac"
                  detail:@"Nothing answers at this address. PicoFrame may be closed there. Trying again…"];
    } else {
        [self showNotice:@"Cannot reach the other Mac"
                  detail:[NSString stringWithFormat:@"%@ Trying again…", error.localizedDescription]];
    }
    [self after:3.0 run:^(TrViewerDelegate *me) { [me loadPage]; }];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)webView;
    (void)navigation;
    [self.loadTimer invalidate];
    self.loadTimer = nil;
    [self.noticeView removeFromSuperview];
    self.noticeView = nil;
    fprintf(stderr, "[viewer-diag] page_loaded\n");
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    if (!decisionHandler) return;
    NSURL *navURL = navigationAction.request.URL;
    if (navigationAction.shouldPerformDownload) {
        // <a download>: a screenshot or recording (blob:) or a file from the host.
        NSURL *src = [navURL.scheme isEqualToString:@"blob"]
            ? [NSURL URLWithString:[navURL.absoluteString substringFromIndex:5]] : navURL;
        BOOL ok = navigationAction.sourceFrame.isMainFrame && tr_viewer_url_matches_base(src, self.baseURL);
        decisionHandler(ok ? WKNavigationActionPolicyDownload : WKNavigationActionPolicyCancel);
        return;
    }
    if (navURL && ([navURL.absoluteString caseInsensitiveCompare:@"about:blank"] == NSOrderedSame
                   || tr_viewer_url_matches_base(navURL, self.baseURL))) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }
    decisionHandler(WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)webView
navigationAction:(WKNavigationAction *)navigationAction
didBecomeDownload:(WKDownload *)download {
    (void)webView;
    (void)navigationAction;
    download.delegate = self;
}

- (void)download:(WKDownload *)download
decideDestinationUsingResponse:(NSURLResponse *)response
suggestedFilename:(NSString *)suggestedFilename
completionHandler:(void (^)(NSURL *))completionHandler {
    (void)response;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *dir = [fm URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
    NSString *name = suggestedFilename.lastPathComponent;
    if (name.length == 0 || [name hasPrefix:@"."] || [name isEqualToString:@"/"]) name = @"picoframe-download";
    NSURL *dest = [dir URLByAppendingPathComponent:name];
    // WebKit fails on an existing file, so pick a free name.
    for (int n = 2; dest && [fm fileExistsAtPath:dest.path] && n < 1000; n++) {
        NSString *next = [NSString stringWithFormat:@"%@ %d", name.stringByDeletingPathExtension, n];
        if (name.pathExtension.length > 0) next = [next stringByAppendingPathExtension:name.pathExtension];
        dest = [dir URLByAppendingPathComponent:next];
    }
    objc_setAssociatedObject(download, @selector(downloadDidFinish:), dest, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    completionHandler(dest);
    if (!dest) [self reportDownload:download ok:NO];
}

- (void)reportDownload:(WKDownload *)download ok:(BOOL)ok {
    NSURL *dest = objc_getAssociatedObject(download, @selector(downloadDidFinish:));
    if (ok) {
        // The bytes come from another Mac: let Gatekeeper check them like any web download.
        [dest setResourceValue:@{(__bridge NSString *)kLSQuarantineTypeKey: (__bridge NSString *)kLSQuarantineTypeWebDownload}
                        forKey:NSURLQuarantinePropertiesKey error:nil];
    }
    if (self.cleanedUp) return;
    NSString *js = [NSString stringWithFormat:@"window.__picoframeNativeDownloads?.onDone?.(%@, %@);",
                    ok ? @"true" : @"false", tr_viewer_json_string_literal(dest.lastPathComponent ?: @"")];
    [self.webView evaluateJavaScript:js completionHandler:nil];
}

- (void)downloadDidFinish:(WKDownload *)download {
    [self reportDownload:download ok:YES];
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)resumeData {
    (void)error;
    (void)resumeData;
    [self reportDownload:download ok:NO];
}

- (void)webView:(WKWebView *)webView
didFailNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    [self pageFailed:error];
}

- (void)webView:(WKWebView *)webView
didFailProvisionalNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    [self pageFailed:error];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    (void)webView;
    [self pageFailed:nil];
}

- (void)cleanupViewerState {
    if (self.cleanedUp) return;
    self.cleanedUp = YES;

    NSString *sid = self.activeSessionId;
    self.activeSessionId = nil;
    if (sid && sid.length > 0) {
        tr_viewer_delete_session_sync(self.baseURL, sid);
    }
    [self.loadTimer invalidate];
    self.loadTimer = nil;
    if (self.clipboardTimer) {
        [self.clipboardTimer invalidate];
        self.clipboardTimer = nil;
    }
    if (self.inputSourceObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.inputSourceObserver];
        self.inputSourceObserver = nil;
    }
    if (self.activityToken) {
        [[NSProcessInfo processInfo] endActivity:self.activityToken];
        self.activityToken = nil;
    }
    WKWebView *webView = self.webView;
    if (webView) {
        webView.navigationDelegate = nil;
        [webView.configuration.userContentController removeScriptMessageHandlerForName:@"picoframeAudio"];
        [webView.configuration.userContentController removeScriptMessageHandlerForName:@"picoframeClipboard"];
        [webView.configuration.userContentController removeScriptMessageHandlerForName:@"picoframeDiag"];
        [webView.configuration.userContentController removeScriptMessageHandlerForName:@"picoframeSession"];
    }
    [NSApp stop:nil];
    NSEvent *wakeup = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                         location:NSZeroPoint
                                    modifierFlags:0
                                        timestamp:0
                                     windowNumber:0
                                          context:nil
                                          subtype:0
                                            data1:0
                                            data2:0];
    if (wakeup) {
        [NSApp postEvent:wakeup atStart:YES];
    }
}

- (void)capturePasteboardForCommandV {
    if (self.cleanedUp || !self.clipboardTimer) return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSInteger cc = [pb changeCount];
    BOOL changed = (cc != self.lastPasteboardChangeCount);
    NSString *str = [pb stringForType:NSPasteboardTypeString];
    if (str && str.length > 0) {
        NSData *utf8 = [str dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8 || utf8.length > TR_CLIPBOARD_TEXT_MAX_BYTES) {
            str = nil;
        }
    } else {
        str = nil;
    }
    uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    self.capturedPasteText = str;
    self.capturedPasteChanged = changed;
    self.capturedPasteAtNs = nowNs;
    self.suppressPasteboardPollUntilNs = nowNs + 400ULL * 1000000ULL;
    if (str) {
        self.lastPasteboardChangeCount = cc;
    }
}

- (void)pollLocalPasteboardIfKey {
    if (self.cleanedUp || !self.window || !self.window.isKeyWindow) return;
    if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < self.suppressPasteboardPollUntilNs) return;
    [self pollLocalPasteboard];
}

- (void)pollLocalPasteboard {
    if (self.cleanedUp || self.clipboardReadInFlight) return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSInteger cc = [pb changeCount];
    if (cc == self.lastPasteboardChangeCount) return;
    WKWebView *wv = self.webView;
    if (!wv) return;
    self.lastPasteboardChangeCount = cc;
    self.clipboardReadInFlight = YES;
    dispatch_queue_t q = self.clipboardQueue;
    if (!q) {
        q = dispatch_queue_create("com.picoframe.viewer.clipboard", DISPATCH_QUEUE_SERIAL);
        self.clipboardQueue = q;
    }
    __weak TrViewerDelegate *weakSelf = self;
    dispatch_async(q, ^{
        @autoreleasepool {
            NSPasteboard *bgPb = [NSPasteboard generalPasteboard];
            NSString *js = nil;
            NSString *str = [bgPb stringForType:NSPasteboardTypeString];
            if (str && str.length > 0) {
                NSData *utf8 = [str dataUsingEncoding:NSUTF8StringEncoding];
                if (utf8 && utf8.length <= TR_CLIPBOARD_TEXT_MAX_BYTES) {
                    js = [NSString stringWithFormat:
                        @"window.__picoframeNativeClipboard && window.__picoframeNativeClipboard._dispatchLocalChange(%@);",
                        tr_viewer_json_string_literal(str)];
                }
            } else {
                NSData *png = tr_mac_pasteboard_read_png(bgPb);
                if (png && png.length >= 8 && png.length <= TR_CLIPBOARD_PNG_MAX_BYTES) {
                    NSString *b64 = [png base64EncodedStringWithOptions:0];
                    if (b64 && b64.length > 0) {
                        js = [NSString stringWithFormat:
                            @"window.__picoframeNativeClipboard && window.__picoframeNativeClipboard._dispatchLocalImage(%@);",
                            tr_viewer_json_string_literal(b64)];
                    }
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                TrViewerDelegate *strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.clipboardReadInFlight = NO;
                if (strongSelf.cleanedUp || strongSelf.lastPasteboardChangeCount != cc) return;
                WKWebView *mainWv = strongSelf.webView;
                if (mainWv && js) {
                    [mainWv evaluateJavaScript:js completionHandler:nil];
                }
            });
        }
    });
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    if (self.cleanedUp) return;
    WKWebView *wv = self.webView;
    if (wv) {
        [wv evaluateJavaScript:@"window.__picoframeNativeActions && window.__picoframeNativeActions.onWindowResignKey && window.__picoframeNativeActions.onWindowResignKey(); window.__picoframeNativeUI?.onWindowFocusChange?.(false);"
             completionHandler:nil];
    }
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    if (self.cleanedUp) return;
    self.lastInputSourceId = tr_mac_current_input_source_info(NULL);
    self.lastCapsLockFlagOn = (([NSEvent modifierFlags] & NSEventModifierFlagCapsLock) != 0);
    self.capsLockSwitchHandledForPress = NO;
    if (self.clipboardTimer != nil) {
        [self pollLocalPasteboard];
    }
    WKWebView *wv = self.webView;
    if (wv) {
        if (self.window && self.window.firstResponder != wv) {
            [self.window makeFirstResponder:wv];
        }
        [wv evaluateJavaScript:@"window.__picoframeNativeActions && window.__picoframeNativeActions.onWindowBecomeKey && window.__picoframeNativeActions.onWindowBecomeKey(); window.__picoframeNativeUI?.onWindowFocusChange?.(true);"
             completionHandler:nil];
    }
}

- (void)handleCapsLockFlagsChanged:(NSEvent *)event {
    if (self.cleanedUp) return;
    BOOL capsFlagOn = (event.modifierFlags & NSEventModifierFlagCapsLock) != 0;
    BOOL flagToggled = (capsFlagOn != self.lastCapsLockFlagOn);
    self.lastCapsLockFlagOn = capsFlagOn;

    // Long press toggles hardware Caps Lock flag instead of switching input source.
    if (flagToggled) {
        self.capsLockFallbackToken += 1;
        return;
    }

    uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    // Ignore duplicate release edge within 250ms of the press edge.
    if (self.lastCapsLockKeyDownNs != 0 && (nowNs - self.lastCapsLockKeyDownNs) < 250000000ULL) {
        return;
    }
    self.lastCapsLockKeyDownNs = nowNs;
    self.capsLockSwitchHandledForPress = NO;
    uint64_t token = ++self.capsLockFallbackToken;

    __weak TrViewerDelegate *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        TrViewerDelegate *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.cleanedUp) return;
        if (strongSelf.capsLockFallbackToken != token) return;
        if (strongSelf.capsLockSwitchHandledForPress) return;
        NSWindow *w = strongSelf.window;
        WKWebView *wv = strongSelf.webView;
        if (!w || !w.isKeyWindow || !wv) return;
        BOOL isAscii = NO;
        NSString *curID = tr_mac_current_input_source_info(&isAscii);
        if (curID && (!strongSelf.lastInputSourceId || ![curID isEqualToString:strongSelf.lastInputSourceId])) {
            strongSelf.lastInputSourceId = curID;
            strongSelf.capsLockSwitchHandledForPress = YES;
            NSString *js = [NSString stringWithFormat:@"window.__picoframeSetInputSource && window.__picoframeSetInputSource(%d);", isAscii ? 1 : 2];
            [wv evaluateJavaScript:js completionHandler:nil];
            return;
        }
        [wv evaluateJavaScript:@"window.__picoframeCapsLockTap && window.__picoframeCapsLockTap();"
             completionHandler:nil];
    });
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
    (void)notification;
    if (self.cleanedUp || !self.window) return;
    BOOL isVisible = (self.window.occlusionState & NSWindowOcclusionStateVisible) != 0;
    WKWebView *wv = self.webView;
    if (!isVisible) {
        self.wasOccluded = YES;
        if (wv) {
            [wv evaluateJavaScript:@"window.__picoframeNativeUI?.onWindowVisibility?.(false);"
                 completionHandler:nil];
        }
        return;
    }
    if (self.wasOccluded) {
        self.wasOccluded = NO;
        if (wv) {
            [wv evaluateJavaScript:@"window.__picoframeNativeActions && window.__picoframeNativeActions.onWindowVisible && window.__picoframeNativeActions.onWindowVisible(true); window.__picoframeNativeUI?.onWindowVisibility?.(true);"
                 completionHandler:nil];
        }
    } else if (wv) {
        [wv evaluateJavaScript:@"window.__picoframeNativeUI?.onWindowVisibility?.(true);"
             completionHandler:nil];
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [self cleanupViewerState];
}

- (void)quitViewer:(id)sender {
    (void)sender;
    NSWindow *win = self.window;
    if (win) {
        [win close];
    }
    [self cleanupViewerState];
}

- (void)syncWindowTitle {
    NSWindow *win = self.window;
    if (!win) return;
    NSString *base = (self.baseTitle && self.baseTitle.length > 0) ? self.baseTitle : @"PicoFrame";
    NSString *sid = (self.activeSessionId && self.activeSessionId.length > 0) ? self.activeSessionId : nil;
    NSString *disp = (self.activeDisplayName && self.activeDisplayName.length > 0) ? self.activeDisplayName : nil;

    NSString *fullTitle = sid
        ? [NSString stringWithFormat:@"%@ · %@", base, sid]
        : base;
    win.title = fullTitle;
    win.miniwindowTitle = fullTitle;
    if (@available(macOS 11.0, *)) {
        win.subtitle = disp ? disp : @"";
    }

    NSView *acc = self.titlebarAccessoryView;
    if (acc) {
        NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithObject:base];
        if (sid) [lines addObject:[NSString stringWithFormat:@"Session: %@", sid]];
        if (disp) [lines addObject:[NSString stringWithFormat:@"Display: %@", disp]];
        acc.toolTip = [lines componentsJoinedByString:@"\n"];
    }
}

static NSImage *tr_viewer_symbol(NSString *name, NSString *fallbackName, NSString *desc) {
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:desc];
    if (!img && fallbackName) {
        img = [NSImage imageWithSystemSymbolName:fallbackName accessibilityDescription:desc];
    }
    if (!img) return nil;
    NSImageSymbolConfiguration *cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:12.0 weight:NSFontWeightMedium];
    return [img imageWithSymbolConfiguration:cfg] ?: img;
}

static void tr_viewer_update_volume_ui(NSButton *muteBtn, NSTextField *volLbl, BOOL audioOn, NSInteger vol) {
    if (muteBtn) {
        NSImage *img = audioOn && vol > 0
            ? tr_viewer_symbol(@"speaker.wave.2.fill", @"speaker.wave.2", @"Mute audio")
            : tr_viewer_symbol(@"speaker.slash.fill", @"speaker.slash", @"Unmute audio");
        if (img) muteBtn.image = img;
        muteBtn.toolTip = (audioOn && vol > 0) ? @"Mute sound" : @"Unmute sound";
    }
    if (volLbl) {
        NSInteger disp = (audioOn && vol > 0) ? vol : 0;
        volLbl.stringValue = [NSString stringWithFormat:@"%ld%%", (long)disp];
        if (disp > 100) {
            volLbl.textColor = [NSColor colorWithSRGBRed:0.984 green:0.749 blue:0.141 alpha:1.0];
        } else if (disp > 0) {
            volLbl.textColor = [NSColor colorWithWhite:0.90 alpha:0.90];
        } else {
            volLbl.textColor = [NSColor colorWithWhite:0.3 alpha:0.70];
        }
    }
}

- (void)toggleControls:(id)sender {
    (void)sender;
    WKWebView *wv = self.webView;
    if (!wv) return;
    [wv evaluateJavaScript:@"window.__picoframeNativeActions ? window.__picoframeNativeActions.toggleStream() : (window.__picoframeToggleToolbar && window.__picoframeToggleToolbar());"
         completionHandler:nil];
}

- (void)toggleMute:(id)sender {
    (void)sender;
    WKWebView *wv = self.webView;
    if (!wv) return;
    [wv evaluateJavaScript:@"window.__picoframeNativeActions && window.__picoframeNativeActions.toggleMute();"
         completionHandler:nil];
}

- (void)volumeSliderChanged:(id)sender {
    NSSlider *slider = (NSSlider *)sender;
    if (!slider) return;
    NSEvent *ev = [NSApp currentEvent];
    self.draggingVolumeSlider = (ev && (ev.type == NSEventTypeLeftMouseDown || ev.type == NSEventTypeLeftMouseDragged));
    NSInteger val = (NSInteger)llround(slider.doubleValue);
    if (val < 0) val = 0;
    if (val > 150) val = 150;
    tr_viewer_update_volume_ui(self.muteButton, self.volumeLabel, val > 0, val);
    if (val == self.lastSliderSent && self.draggingVolumeSlider) return;
    self.lastSliderSent = val;
    WKWebView *wv = self.webView;
    if (!wv) return;
    NSString *js = [NSString stringWithFormat:@"window.__picoframeNativeActions && window.__picoframeNativeActions.setVolume(%ld);", (long)val];
    [wv evaluateJavaScript:js completionHandler:nil];
}

- (void)toggleMuteHost:(id)sender {
    (void)sender;
    WKWebView *wv = self.webView;
    if (!wv) return;
    [wv evaluateJavaScript:@"window.__picoframeNativeActions && window.__picoframeNativeActions.toggleMuteHost();"
         completionHandler:nil];
}

- (void)toggleHud:(id)sender {
    (void)sender;
    WKWebView *wv = self.webView;
    if (!wv) return;
    [wv evaluateJavaScript:@"window.__picoframeNativeActions && window.__picoframeNativeActions.toggleHud();"
         completionHandler:nil];
}

- (void)toggleCurtain:(id)sender {
    (void)sender;
    WKWebView *wv = self.webView;
    if (!wv) return;
    [wv evaluateJavaScript:@"window.__picoframeNativeActions && window.__picoframeNativeActions.toggleCurtain && window.__picoframeNativeActions.toggleCurtain();"
         completionHandler:nil];
}

- (void)syncCurtainAvailable:(BOOL)available on:(BOOL)on {
    self.curtainButton.enabled = available;
    self.curtainButton.state = on ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)toggleDisplays:(id)sender {
    (void)sender;
    WKWebView *wv = self.webView;
    if (!wv) return;
    [wv evaluateJavaScript:@"window.__picoframeNativeActions && window.__picoframeNativeActions.toggleDisplays();"
         completionHandler:nil];
}

- (void)syncControlsButton:(BOOL)visible {
    self.controlsVisible = visible;
    NSButton *btn = self.controlsButton;
    if (btn) {
        btn.state = visible ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)syncQuickStateAudio:(BOOL)audio
                     volume:(NSInteger)volume
                   muteHost:(BOOL)muteHost
                        hud:(BOOL)hud
                      panel:(NSString *)panelKind {
    NSInteger disp = (audio && volume > 0) ? volume : 0;
    if (!self.draggingVolumeSlider && self.volumeSlider) {
        self.volumeSlider.doubleValue = (double)disp;
        self.lastSliderSent = disp;
    }
    tr_viewer_update_volume_ui(self.muteButton, self.volumeLabel, audio, disp);
    if (self.muteHostButton) {
        self.muteHostButton.state = muteHost ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (self.hudButton) {
        self.hudButton.state = hud ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (self.displayButton) {
        self.displayButton.state = [panelKind isEqualToString:@"display"]
            ? NSControlStateValueOn
            : NSControlStateValueOff;
    }
    if (self.controlsButton) {
        BOOL streamOpen = [panelKind isEqualToString:@"stream"];
        self.controlsVisible = streamOpen;
        self.controlsButton.state = streamOpen ? NSControlStateValueOn : NSControlStateValueOff;
    }
}
@end

@interface TrClipboardHandler : NSObject <WKScriptMessageHandler>
@property(nonatomic, weak) TrViewerDelegate *delegate;
@property(nonatomic, strong, readonly) NSURL *baseURL;
- (instancetype)initWithBaseURL:(NSURL *)baseURL;
@end

@implementation TrClipboardHandler
- (instancetype)initWithBaseURL:(NSURL *)baseURL {
    self = [super init];
    if (self) {
        _baseURL = baseURL;
    }
    return self;
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    if (!tr_viewer_is_allowed_main_frame_message(message, _baseURL)) return;
    if (![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *dict = (NSDictionary *)message.body;
    id action = dict[@"action"];
    if (![action isKindOfClass:[NSString class]]) return;
    NSString *act = (NSString *)action;
    __weak TrViewerDelegate *weakDel = self.delegate;
    if ([act isEqualToString:@"read"]) {
        id rawReqId = dict[@"reqId"];
        if (![rawReqId isKindOfClass:[NSNumber class]]) return;
        long long reqId = [(NSNumber *)rawReqId longLongValue];
        if (reqId <= 0) return;
        void (^handleRead)(void) = ^{
            TrViewerDelegate *del = weakDel;
            if (!del || del.cleanedUp) return;
            WKWebView *wv = del.webView;
            if (!wv) return;
            uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (del.capturedPasteText != nil &&
                nowNs >= del.capturedPasteAtNs &&
                (nowNs - del.capturedPasteAtNs) <= 1000ULL * 1000000ULL) {
                NSString *text = del.capturedPasteText;
                BOOL changed = del.capturedPasteChanged;
                del.capturedPasteText = nil;
                del.capturedPasteChanged = NO;
                NSString *js = [NSString stringWithFormat:
                    @"window.__picoframeNativeClipboard && window.__picoframeNativeClipboard._resolveRead(%lld, 'text', %@, %@);",
                    reqId,
                    tr_viewer_json_string_literal(text),
                    changed ? @"true" : @"false"];
                [wv evaluateJavaScript:js completionHandler:nil];
                return;
            }
            del.capturedPasteText = nil;
            del.capturedPasteChanged = NO;
            NSInteger prevCc = del.lastPasteboardChangeCount;
            dispatch_queue_t q = del.clipboardQueue;
            if (!q) {
                q = dispatch_queue_create("com.picoframe.viewer.clipboard", DISPATCH_QUEUE_SERIAL);
                del.clipboardQueue = q;
            }
            dispatch_async(q, ^{
                @autoreleasepool {
                    NSPasteboard *bgPb = [NSPasteboard generalPasteboard];
                    NSInteger cc = [bgPb changeCount];
                    BOOL changed = (cc != prevCc);
                    NSString *kind = @"empty";
                    NSString *payload = @"";
                    NSString *str = [bgPb stringForType:NSPasteboardTypeString];
                    if (str && str.length > 0) {
                        NSData *utf8 = [str dataUsingEncoding:NSUTF8StringEncoding];
                        if (utf8 && utf8.length <= TR_CLIPBOARD_TEXT_MAX_BYTES) {
                            kind = @"text";
                            payload = str;
                        }
                    } else {
                        NSData *png = tr_mac_pasteboard_read_png(bgPb);
                        if (png && png.length >= 8 && png.length <= TR_CLIPBOARD_PNG_MAX_BYTES) {
                            NSString *b64 = [png base64EncodedStringWithOptions:0];
                            if (b64 && b64.length > 0) {
                                kind = @"image";
                                payload = b64;
                            }
                        }
                    }
                    NSString *js = [NSString stringWithFormat:
                        @"window.__picoframeNativeClipboard && window.__picoframeNativeClipboard._resolveRead(%lld, '%@', %@, %@);",
                        reqId,
                        kind,
                        tr_viewer_json_string_literal(payload),
                        changed ? @"true" : @"false"];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        TrViewerDelegate *strongDel = weakDel;
                        if (!strongDel || strongDel.cleanedUp) return;
                        if (changed) {
                            strongDel.lastPasteboardChangeCount = cc;
                        }
                        WKWebView *mainWv = strongDel.webView;
                        if (mainWv) {
                            [mainWv evaluateJavaScript:js completionHandler:nil];
                        }
                    });
                }
            });
        };
        if ([NSThread isMainThread]) handleRead();
        else dispatch_async(dispatch_get_main_queue(), handleRead);
        return;
    }
    if ([act isEqualToString:@"write"]) {
        id rawText = dict[@"text"];
        if (![rawText isKindOfClass:[NSString class]]) return;
        NSString *text = (NSString *)rawText;
        NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8 || utf8.length > TR_CLIPBOARD_TEXT_MAX_BYTES) return;
        void (^applyWrite)(void) = ^{
            TrViewerDelegate *del = weakDel;
            if (!del || del.cleanedUp || !del.clipboardTimer) return;
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            [pb setString:text forType:NSPasteboardTypeString];
            del.lastPasteboardChangeCount = [pb changeCount];
        };
        if ([NSThread isMainThread]) applyWrite();
        else dispatch_async(dispatch_get_main_queue(), applyWrite);
        return;
    }
    if ([act isEqualToString:@"writeImage"]) {
        id rawB64 = dict[@"pngBase64"];
        if (![rawB64 isKindOfClass:[NSString class]]) return;
        NSString *b64 = (NSString *)rawB64;
        if (b64.length == 0 || b64.length > 6 * 1024 * 1024) return;
        NSData *png = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
        if (!png || png.length > TR_CLIPBOARD_PNG_MAX_BYTES ||
            !tr_mac_is_png_bytes((const uint8_t *)png.bytes, png.length)) {
            return;
        }
        void (^applyImg)(void) = ^{
            TrViewerDelegate *del = weakDel;
            if (!del || del.cleanedUp || !del.clipboardTimer) return;
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            [pb setData:png forType:NSPasteboardTypePNG];
            del.lastPasteboardChangeCount = [pb changeCount];
        };
        if ([NSThread isMainThread]) applyImg();
        else dispatch_async(dispatch_get_main_queue(), applyImg);
    }
}
@end

static NSString *tr_viewer_dock_badge_for_title(NSString *title) {
    if (!title || title.length == 0 || [title isEqualToString:@"PicoFrame"]) {
        return nil;
    }
    NSString *cand = title;
    NSRange sep = [cand rangeOfString:@"·" options:NSBackwardsSearch];
    if (sep.location != NSNotFound && NSMaxRange(sep) < cand.length) {
        cand = [cand substringFromIndex:NSMaxRange(sep)];
    }
    cand = [cand stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (cand.length == 0 || [cand isEqualToString:@"PicoFrame"]) {
        return nil;
    }
    if (cand.length > 8) {
        cand = [cand substringToIndex:8];
    }
    return cand;
}

static NSMenu *tr_viewer_build_menu(NSString *appTitle, TrViewerDelegate *delegate, NSMenu **outWindowMenu) {
    NSMenu *mainMenu = [[NSMenu alloc] init];

    NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] init];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Quit %@", appTitle]
                                                      action:@selector(quitViewer:)
                                               keyEquivalent:@"q"];
    quitItem.target = delegate;
    [appMenu addItem:quitItem];
    [appMenuItem setSubmenu:appMenu];

    NSMenuItem *editMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:editMenuItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editMenuItem setSubmenu:editMenu];

    NSMenuItem *viewMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:viewMenuItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    NSMenuItem *toggleItem = [[NSMenuItem alloc] initWithTitle:@"Toggle Controls"
                                                        action:@selector(toggleControls:)
                                                 keyEquivalent:@"m"];
    toggleItem.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    toggleItem.target = delegate;
    [viewMenu addItem:toggleItem];
    [viewMenuItem setSubmenu:viewMenu];

    NSMenuItem *windowMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:windowMenuItem];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@""];
    [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [windowMenuItem setSubmenu:windowMenu];
    if (outWindowMenu) *outWindowMenu = windowMenu;

    return mainMenu;
}

int32_t tr_mac_open_viewer_ex(
    const uint8_t *url_utf8,
    size_t url_len,
    const uint8_t *title_utf8,
    size_t title_len,
    int32_t headless
) {
    if (!url_utf8 || url_len == 0) return -1;

    @autoreleasepool {
        BOOL isHeadless = (headless != 0);
        if (!isHeadless) {
            const char *envHeadless = getenv("PICOFRAME_VIEWER_HEADLESS");
            if (envHeadless && envHeadless[0] == '1') {
                isHeadless = YES;
            }
        }

        NSString *urlStr = [[NSString alloc] initWithBytes:url_utf8
                                                    length:url_len
                                                  encoding:NSUTF8StringEncoding];
        if (!urlStr || urlStr.length == 0) return -1;

        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url || !tr_viewer_is_http_scheme(url.scheme) || url.host.length == 0) {
            return -1;
        }

        NSString *title = nil;
        if (title_utf8 && title_len > 0) {
            title = [[NSString alloc] initWithBytes:title_utf8
                                             length:title_len
                                           encoding:NSUTF8StringEncoding];
        }
        if (!title || title.length == 0) {
            title = @"TailRemote";
        }

        NSString *safeTitle = tr_audio_prefs_sanitize_title(title);
        NSString *enabledKey = [NSString stringWithFormat:@"picoframe.audio.enabled.%@", safeTitle];
        NSString *volumeKey = [NSString stringWithFormat:@"picoframe.audio.volume.%@", safeTitle];
        NSString *muteHostKey = [NSString stringWithFormat:@"picoframe.audio.muteHost.%@", safeTitle];
        NSString *clipboardKey = [NSString stringWithFormat:@"picoframe.audio.clipboard.%@", safeTitle];

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        BOOL initialAudio = YES;
        id enabledObj = [defaults objectForKey:enabledKey];
        if ([enabledObj isKindOfClass:[NSNumber class]]) {
            initialAudio = [(NSNumber *)enabledObj boolValue];
        }
        NSInteger initialVolume = 100;
        id volumeObj = [defaults objectForKey:volumeKey];
        if ([volumeObj isKindOfClass:[NSNumber class]]) {
            NSInteger v = [(NSNumber *)volumeObj integerValue];
            if (v < 0) v = 0;
            if (v > 150) v = 150;
            initialVolume = v;
        }
        BOOL initialMuteHost = NO;
        id muteHostObj = [defaults objectForKey:muteHostKey];
        if ([muteHostObj isKindOfClass:[NSNumber class]]) {
            initialMuteHost = [(NSNumber *)muteHostObj boolValue];
        }
        BOOL initialClipboard = YES;
        id clipboardObj = [defaults objectForKey:clipboardKey];
        if ([clipboardObj isKindOfClass:[NSNumber class]]) {
            initialClipboard = [(NSNumber *)clipboardObj boolValue];
        }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:isHeadless
            ? NSApplicationActivationPolicyAccessory
            : NSApplicationActivationPolicyRegular];

        WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
        cfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
        cfg.preferences.elementFullscreenEnabled = NO;

        TrAudioPrefsHandler *audioHandler =
            [[TrAudioPrefsHandler alloc] initWithEnabledKey:enabledKey
                                                  volumeKey:volumeKey
                                                muteHostKey:muteHostKey
                                               clipboardKey:clipboardKey
                                                    baseURL:url];
        [cfg.userContentController addScriptMessageHandler:audioHandler name:@"picoframeAudio"];

        TrClipboardHandler *clipboardHandler = [[TrClipboardHandler alloc] initWithBaseURL:url];
        [cfg.userContentController addScriptMessageHandler:clipboardHandler name:@"picoframeClipboard"];

        if (!isHeadless) {
            FILE *initLog = tr_viewer_diag_log_open(YES);
            if (initLog) fclose(initLog);
        }
        TrViewerDiagHandler *diagHandler = [[TrViewerDiagHandler alloc] initWithBaseURL:url logToFile:!isHeadless];
        [cfg.userContentController addScriptMessageHandler:diagHandler name:@"picoframeDiag"];

        TrSessionHandler *sessionHandler = [[TrSessionHandler alloc] initWithBaseURL:url];
        [cfg.userContentController addScriptMessageHandler:sessionHandler name:@"picoframeSession"];

        NSString *audioScriptSrc = [NSString stringWithFormat:
            @"window.__picoframeNativeAudio = {\n"
            @"  initial: { audio: %@, volume: %ld, muteHost: %@, clipboard: %@ },\n"
            @"  save: function(audio, volume, muteHost, clipboard) {\n"
            @"    try {\n"
            @"      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.picoframeAudio) {\n"
            @"        var payload = {\n"
            @"          audio: !!audio,\n"
            @"          volume: Math.max(0, Math.min(150, Math.round(Number(volume)))),\n"
            @"          clipboard: (clipboard === undefined ? true : !!clipboard)\n"
            @"        };\n"
            @"        if (muteHost !== undefined) { payload.muteHost = !!muteHost; }\n"
            @"        window.webkit.messageHandlers.picoframeAudio.postMessage(payload);\n"
            @"      }\n"
            @"    } catch (_) {}\n"
            @"  }\n"
            @"};\n"
            @"window.__picoframeNativeToolbar = {\n"
            @"  setVisible: function(visible) {\n"
            @"    try {\n"
            @"      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.picoframeSession) {\n"
            @"        window.webkit.messageHandlers.picoframeSession.postMessage({\n"
            @"          action: 'toolbarState',\n"
            @"          visible: !!visible\n"
            @"        });\n"
            @"      }\n"
            @"    } catch (_) {}\n"
            @"  },\n"
            @"  setQuickState: function(st) {\n"
            @"    try {\n"
            @"      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.picoframeSession && st) {\n"
            @"        window.webkit.messageHandlers.picoframeSession.postMessage({\n"
            @"          action: 'quickState',\n"
            @"          audio: !!st.audio,\n"
            @"          volume: Math.max(0, Math.min(150, Math.round(Number(st.volume) || 0))),\n"
            @"          muteHost: !!st.muteHost,\n"
            @"          hud: !!st.hud,\n"
            @"          curtain: !!st.curtain,\n"
            @"          curtainAvailable: !!st.curtainAvailable,\n"
            @"          panel: String(st.panel || '')\n"
            @"        });\n"
            @"      }\n"
            @"    } catch (_) {}\n"
            @"  }\n"
            @"};",
            initialAudio ? @"true" : @"false",
            (long)initialVolume,
            initialMuteHost ? @"true" : @"false",
            initialClipboard ? @"true" : @"false"];
        WKUserScript *audioScript =
            [[WKUserScript alloc] initWithSource:audioScriptSrc
                                   injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                forMainFrameOnly:YES];
        [cfg.userContentController addUserScript:audioScript];

        NSString *initialClipText = @"";
        NSString *initialClipImgB64 = @"";
        if (!isHeadless) {
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            NSString *pbStr = [pb stringForType:NSPasteboardTypeString];
            if (pbStr && pbStr.length > 0) {
                NSData *pbUtf8 = [pbStr dataUsingEncoding:NSUTF8StringEncoding];
                if (pbUtf8 && pbUtf8.length <= TR_CLIPBOARD_TEXT_MAX_BYTES) {
                    initialClipText = pbStr;
                }
            } else {
                NSData *pbPng = tr_mac_pasteboard_read_png(pb);
                if (pbPng && pbPng.length >= 8 && pbPng.length <= TR_CLIPBOARD_PNG_MAX_BYTES) {
                    initialClipImgB64 = [pbPng base64EncodedStringWithOptions:0] ?: @"";
                }
            }
        }
        NSString *clipScriptSrc = [NSString stringWithFormat:
            @"window.__picoframeNativeDownloads = { onDone: null };\n"
            @"window.__picoframeNativeClipboard = {\n"
            @"  available: %@,\n"
            @"  lastText: %@,\n"
            @"  lastImageBase64: %@,\n"
            @"  onLocalChange: null,\n"
            @"  onLocalImage: null,\n"
            @"  readText: function() { return typeof this.lastText === 'string' ? this.lastText : ''; },\n"
            @"  readImageBase64: function() { return typeof this.lastImageBase64 === 'string' ? this.lastImageBase64 : ''; },\n"
            @"  writeText: function(text) {\n"
            @"    var s = String(text || '');\n"
            @"    this.lastText = s;\n"
            @"    this.lastImageBase64 = '';\n"
            @"    try {\n"
            @"      var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.picoframeClipboard;\n"
            @"      if (!h) return false;\n"
            @"      h.postMessage({ action: 'write', text: s });\n"
            @"      return true;\n"
            @"    } catch (_) { return false; }\n"
            @"  },\n"
            @"  writeImage: function(pngBase64) {\n"
            @"    var b = String(pngBase64 || '');\n"
            @"    if (!b) return false;\n"
            @"    this.lastText = '';\n"
            @"    this.lastImageBase64 = b;\n"
            @"    try {\n"
            @"      var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.picoframeClipboard;\n"
            @"      if (!h) return false;\n"
            @"      h.postMessage({ action: 'writeImage', pngBase64: b });\n"
            @"      return true;\n"
            @"    } catch (_) { return false; }\n"
            @"  },\n"
            @"  _pendingReads: {},\n"
            @"  _nextReadId: 1,\n"
            @"  readFresh: function() {\n"
            @"    var self = this;\n"
            @"    return new Promise(function(resolve) {\n"
            @"      try {\n"
            @"        var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.picoframeClipboard;\n"
            @"        if (!self.available || !h) { resolve(undefined); return; }\n"
            @"        var id = self._nextReadId++;\n"
            @"        var timer = setTimeout(function() {\n"
            @"          if (self._pendingReads[id]) {\n"
            @"            delete self._pendingReads[id];\n"
            @"            resolve(undefined);\n"
            @"          }\n"
            @"        }, 400);\n"
            @"        self._pendingReads[id] = function(res) {\n"
            @"          clearTimeout(timer);\n"
            @"          resolve(res);\n"
            @"        };\n"
            @"        h.postMessage({ action: 'read', reqId: id });\n"
            @"      } catch (_) { resolve(undefined); }\n"
            @"    });\n"
            @"  },\n"
            @"  _resolveRead: function(id, kind, data, localChanged) {\n"
            @"    var cb = this._pendingReads[id];\n"
            @"    if (!cb) return;\n"
            @"    delete this._pendingReads[id];\n"
            @"    var changed = Boolean(localChanged);\n"
            @"    if (kind === 'text' && typeof data === 'string' && data.length > 0) {\n"
            @"      this.lastText = data;\n"
            @"      this.lastImageBase64 = '';\n"
            @"      cb({ kind: 'text', text: data, localChanged: changed });\n"
            @"    } else if (kind === 'image' && typeof data === 'string' && data.length > 0) {\n"
            @"      this.lastText = '';\n"
            @"      this.lastImageBase64 = data;\n"
            @"      cb({ kind: 'image', pngBase64: data, localChanged: changed });\n"
            @"    } else {\n"
            @"      cb({ kind: 'empty', localChanged: changed });\n"
            @"    }\n"
            @"  },\n"
            @"  _dispatchLocalChange: function(text) {\n"
            @"    var s = String(text || '');\n"
            @"    this.lastText = s;\n"
            @"    this.lastImageBase64 = '';\n"
            @"    try { if (typeof this.onLocalChange === 'function') this.onLocalChange(s); } catch (_) {}\n"
            @"  },\n"
            @"  _dispatchLocalImage: function(pngBase64) {\n"
            @"    var b = String(pngBase64 || '');\n"
            @"    this.lastText = '';\n"
            @"    this.lastImageBase64 = b;\n"
            @"    try { if (typeof this.onLocalImage === 'function') this.onLocalImage(b); } catch (_) {}\n"
            @"  }\n"
            @"};",
            isHeadless ? @"false" : @"true",
            tr_viewer_json_string_literal(initialClipText),
            tr_viewer_json_string_literal(initialClipImgB64)];
        WKUserScript *clipScript =
            [[WKUserScript alloc] initWithSource:clipScriptSrc
                                   injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                forMainFrameOnly:YES];
        [cfg.userContentController addUserScript:clipScript];

        NSString *diagScriptSrc =
            @"(function(){\n"
            @"  var latestPc = null, lastErr = '', done = false, timer = null, obs = null, vid = null;\n"
            @"  var startedAt = Date.now();\n"
            @"  function cleanErr(v){\n"
            @"    var s = String(v || '');\n"
            @"    s = s.replace(/[a-z][a-z0-9+.-]*:\\/\\/\\S+/gi, '[url]');\n"
            @"    s = s.replace(/\\b\\d{1,3}(?:\\.\\d{1,3}){3}\\b/g, '[ip]');\n"
            @"    s = s.replace(/([?&](?:token|key|secret|auth|session|sid|sessionId)=)[^&\\s]+/gi, '$1[redacted]');\n"
            @"    return s.replace(/[\\r\\n\\t]+/g, ' ').slice(0, 120);\n"
            @"  }\n"
            @"  var OrigPC = window.RTCPeerConnection;\n"
            @"  if (typeof OrigPC === 'function') {\n"
            @"    var WrappedPC = function(cfg, opts) {\n"
            @"      var pc = arguments.length > 1 ? new OrigPC(cfg, opts) : new OrigPC(cfg);\n"
            @"      latestPc = pc;\n"
            @"      return pc;\n"
            @"    };\n"
            @"    WrappedPC.prototype = OrigPC.prototype;\n"
            @"    try { Object.setPrototypeOf(WrappedPC, OrigPC); } catch (_) {}\n"
            @"    try { if (typeof OrigPC.generateCertificate === 'function') WrappedPC.generateCertificate = OrigPC.generateCertificate.bind(OrigPC); } catch (_) {}\n"
            @"    window.RTCPeerConnection = WrappedPC;\n"
            @"  }\n"
            @"  window.addEventListener('error', function(e) {\n"
            @"    try { lastErr = cleanErr((e && e.message) || (e && e.error && e.error.message) || 'error'); } catch (_) {}\n"
            @"  });\n"
            @"  window.addEventListener('unhandledrejection', function(e) {\n"
            @"    try {\n"
            @"      var r = e && e.reason;\n"
            @"      lastErr = cleanErr((r && typeof r === 'object' && 'message' in r) ? r.message : (r || 'rejection'));\n"
            @"    } catch (_) {}\n"
            @"  });\n"
            @"  var evs = ['resize', 'loadeddata', 'playing', 'canplay'];\n"
            @"  function cleanup() {\n"
            @"    if (timer) { clearInterval(timer); timer = null; }\n"
            @"    if (obs) { obs.disconnect(); obs = null; }\n"
            @"    if (vid) { for (var i = 0; i < evs.length; i++) vid.removeEventListener(evs[i], onReadyCheck); }\n"
            @"  }\n"
            @"  function sendSnap(decoded, pkts) {\n"
            @"    try {\n"
            @"      var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.picoframeDiag;\n"
            @"      if (!h) return;\n"
            @"      var v = document.getElementById('screen');\n"
            @"      var c = document.getElementById('connection');\n"
            @"      h.postMessage({\n"
            @"        w: v ? (v.videoWidth || 0) : 0,\n"
            @"        h: v ? (v.videoHeight || 0) : 0,\n"
            @"        ready: v ? (v.readyState || 0) : 0,\n"
            @"        paused: v ? !!v.paused : true,\n"
            @"        muted: v ? !!v.muted : true,\n"
            @"        decoded: decoded,\n"
            @"        pkts: pkts,\n"
            @"        ice: latestPc ? String(latestPc.iceConnectionState || 'none') : 'none',\n"
            @"        conn: latestPc ? String(latestPc.connectionState || 'none') : 'none',\n"
            @"        overlayHidden: c ? !!c.hidden : false,\n"
            @"        err: lastErr\n"
            @"      });\n"
            @"    } catch (_) {}\n"
            @"  }\n"
            @"  function postSnap(isFinal) {\n"
            @"    if (done) return;\n"
            @"    if (isFinal) { done = true; cleanup(); }\n"
            @"    var pc = latestPc;\n"
            @"    if (pc && typeof pc.getStats === 'function' && pc.connectionState !== 'closed') {\n"
            @"      pc.getStats().then(function(stats) {\n"
            @"        var decoded = -1, pkts = -1;\n"
            @"        if (stats && typeof stats.forEach === 'function') {\n"
            @"          stats.forEach(function(r) {\n"
            @"            if (r && r.type === 'inbound-rtp' && (r.kind === 'video' || r.mediaType === 'video')) {\n"
            @"              if (typeof r.framesDecoded === 'number') decoded = r.framesDecoded;\n"
            @"              if (typeof r.packetsReceived === 'number') pkts = r.packetsReceived;\n"
            @"            }\n"
            @"          });\n"
            @"        }\n"
            @"        sendSnap(decoded, pkts);\n"
            @"      }).catch(function() { sendSnap(-1, -1); });\n"
            @"    } else {\n"
            @"      sendSnap(-1, -1);\n"
            @"    }\n"
            @"  }\n"
            @"  function onReadyCheck() {\n"
            @"    if (done) return;\n"
            @"    var v = document.getElementById('screen');\n"
            @"    var c = document.getElementById('connection');\n"
            @"    if (v && v.videoWidth > 0 && c && c.hidden) postSnap(true);\n"
            @"  }\n"
            @"  function attachObservers() {\n"
            @"    if (done) return;\n"
            @"    vid = document.getElementById('screen');\n"
            @"    var c = document.getElementById('connection');\n"
            @"    if (vid) { for (var i = 0; i < evs.length; i++) vid.addEventListener(evs[i], onReadyCheck); }\n"
            @"    if (c && typeof MutationObserver === 'function') {\n"
            @"      obs = new MutationObserver(onReadyCheck);\n"
            @"      obs.observe(c, { attributes: true, attributeFilter: ['hidden'] });\n"
            @"    }\n"
            @"    onReadyCheck();\n"
            @"  }\n"
            @"  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', attachObservers, { once: true });\n"
            @"  else attachObservers();\n"
            @"  timer = setInterval(function() {\n"
            @"    if (done) { cleanup(); return; }\n"
            @"    if (Date.now() - startedAt > 12500) { done = true; cleanup(); return; }\n"
            @"    var v = document.getElementById('screen');\n"
            @"    var c = document.getElementById('connection');\n"
            @"    var hidden = c ? !!c.hidden : false;\n"
            @"    if (v && v.videoWidth > 0 && hidden) { postSnap(true); return; }\n"
            @"    if (!hidden) postSnap(false);\n"
            @"  }, 2000);\n"
            @"})();";
        WKUserScript *diagScript =
            [[WKUserScript alloc] initWithSource:diagScriptSrc
                                   injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                forMainFrameOnly:YES];
        [cfg.userContentController addUserScript:diagScript];

        if (isHeadless) {
            // WebKit suspends a page nobody can see once its video stops. Behave like a visible window.
            if (@available(macOS 14.0, *)) {
                cfg.preferences.inactiveSchedulingPolicy = WKInactiveSchedulingPolicyNone;
            }
            NSString *visScriptSrc =
                @"(function(){\n"
                @"  try {\n"
                @"    Object.defineProperty(document, 'visibilityState', { get: function(){ return 'visible'; }, configurable: true });\n"
                @"    Object.defineProperty(document, 'hidden', { get: function(){ return false; }, configurable: true });\n"
                @"  } catch (_) {}\n"
                @"})();";
            WKUserScript *visScript =
                [[WKUserScript alloc] initWithSource:visScriptSrc
                                       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                    forMainFrameOnly:YES];
            [cfg.userContentController addUserScript:visScript];
        }

        NSRect frame = isHeadless
            ? NSMakeRect(-16000.0, -16000.0, 1280.0, 820.0)
            : NSMakeRect(0.0, 0.0, 1280.0, 820.0);
        NSWindowStyleMask style = isHeadless
            ? NSWindowStyleMaskBorderless
            : (NSWindowStyleMaskTitled
               | NSWindowStyleMaskClosable
               | NSWindowStyleMaskMiniaturizable
               | NSWindowStyleMaskResizable);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                    styleMask:style
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        NSColor *bg = [NSColor colorWithSRGBRed:(0x0b / 255.0)
                                          green:(0x0c / 255.0)
                                           blue:(0x10 / 255.0)
                                          alpha:1.0];
        if (isHeadless) {
            win.alphaValue = 0.0;
            win.ignoresMouseEvents = YES;
            win.sharingType = NSWindowSharingNone;
            win.collectionBehavior = NSWindowCollectionBehaviorTransient
                                   | NSWindowCollectionBehaviorIgnoresCycle
                                   | NSWindowCollectionBehaviorStationary;
        } else {
            [win center];
            [win setTitle:title];
            win.titleVisibility = NSWindowTitleVisible;
            win.acceptsMouseMovedEvents = YES;
            win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        }
        win.backgroundColor = bg;
        win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        win.releasedWhenClosed = NO;

        TrViewerDelegate *delegate = [[TrViewerDelegate alloc] init];
        delegate.window = win;
        delegate.baseTitle = title;
        delegate.baseURL = url;
        sessionHandler.delegate = delegate;
        clipboardHandler.delegate = delegate;
        delegate.activityToken = [[NSProcessInfo processInfo]
            beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical)
                              reason:@"PicoFrame live remote desktop viewer"];
        [win setDelegate:delegate];
        if (!isHeadless) {
            NSMenu *windowMenu = nil;
            [app setMainMenu:tr_viewer_build_menu(title, delegate, &windowMenu)];
            if (windowMenu) [app setWindowsMenu:windowMenu];
            NSString *dockBadge = tr_viewer_dock_badge_for_title(title);
            if (dockBadge) {
                [app.dockTile setBadgeLabel:dockBadge];
                [app.dockTile display];
            }
            NSTitlebarAccessoryViewController *acc = [[NSTitlebarAccessoryViewController alloc] init];
            acc.layoutAttribute = NSLayoutAttributeRight;
            NSView *accView = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 308.0, 24.0)];
            delegate.titlebarAccessoryView = accView;

            NSButton * (^makeIconBtn)(CGFloat, CGFloat, NSButtonType, NSString *, NSString *, NSString *, NSString *, SEL) =
                ^NSButton *(CGFloat x, CGFloat w, NSButtonType btype, NSString *symName, NSString *fallbackSym, NSString *fallbackTitle, NSString *tip, SEL sel) {
                    NSButton *b = [[NSButton alloc] initWithFrame:NSMakeRect(x, 2.0, w, 20.0)];
                    [b setButtonType:btype];
                    b.bezelStyle = NSBezelStyleAccessoryBarAction;
                    b.bordered = YES;
                    b.focusRingType = NSFocusRingTypeNone;
                    b.refusesFirstResponder = YES;
                    b.toolTip = tip;
                    b.target = delegate;
                    b.action = sel;
                    NSImage *img = tr_viewer_symbol(symName, fallbackSym, tip);
                    if (img) {
                        b.image = img;
                        b.imagePosition = NSImageOnly;
                    } else {
                        b.title = fallbackTitle;
                    }
                    return b;
                };

            NSInteger initDispVol = initialAudio ? initialVolume : 0;
            NSButton *muteBtn = makeIconBtn(
                4.0, 24.0, NSButtonTypeMomentaryPushIn,
                initDispVol > 0 ? @"speaker.wave.2.fill" : @"speaker.slash.fill",
                initDispVol > 0 ? @"speaker.wave.2" : @"speaker.slash",
                @"♪", @"Mute / Unmute sound", @selector(toggleMute:)
            );
            [accView addSubview:muteBtn];
            delegate.muteButton = muteBtn;

            NSSlider *volSlider = [[NSSlider alloc] initWithFrame:NSMakeRect(32.0, 4.0, 76.0, 16.0)];
            volSlider.minValue = 0.0;
            volSlider.maxValue = 150.0;
            volSlider.doubleValue = (double)initDispVol;
            volSlider.continuous = YES;
            volSlider.controlSize = NSControlSizeMini;
            volSlider.focusRingType = NSFocusRingTypeNone;
            volSlider.refusesFirstResponder = YES;
            volSlider.toolTip = @"Volume (0–150%)";
            volSlider.target = delegate;
            volSlider.action = @selector(volumeSliderChanged:);
            [accView addSubview:volSlider];
            delegate.volumeSlider = volSlider;
            delegate.lastSliderSent = initDispVol;

            NSTextField *volLbl = [NSTextField labelWithString:[NSString stringWithFormat:@"%ld%%", (long)initDispVol]];
            volLbl.frame = NSMakeRect(111.0, 4.0, 36.0, 16.0);
            volLbl.alignment = NSTextAlignmentRight;
            volLbl.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightMedium];
            tr_viewer_update_volume_ui(muteBtn, volLbl, initialAudio, initDispVol);
            [accView addSubview:volLbl];
            delegate.volumeLabel = volLbl;

            NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(152.0, 5.0, 1.0, 14.0)];
            sep.boxType = NSBoxCustom;
            sep.borderWidth = 0.0;
            sep.fillColor = [NSColor colorWithWhite:1.0 alpha:0.16];
            [accView addSubview:sep];

            NSButton *muteHostBtn = makeIconBtn(
                158.0, 26.0, NSButtonTypePushOnPushOff,
                @"hifispeaker.slash", @"speaker.badge.exclamationmark",
                @"H", @"Mute remote Mac speakers (capture audio only)", @selector(toggleMuteHost:)
            );
            muteHostBtn.state = initialMuteHost ? NSControlStateValueOn : NSControlStateValueOff;
            [accView addSubview:muteHostBtn];
            delegate.muteHostButton = muteHostBtn;

            NSButton *hudBtn = makeIconBtn(
                188.0, 26.0, NSButtonTypePushOnPushOff,
                @"speedometer", @"chart.bar",
                @"S", @"Toggle Stats HUD overlay", @selector(toggleHud:)
            );
            [accView addSubview:hudBtn];
            delegate.hudButton = hudBtn;

            NSButton *curtainBtn = makeIconBtn(
                218.0, 26.0, NSButtonTypePushOnPushOff,
                @"curtains.closed", @"eye.slash",
                @"C", @"Privacy curtain: hide the remote Mac's own screen", @selector(toggleCurtain:)
            );
            curtainBtn.enabled = NO;
            [accView addSubview:curtainBtn];
            delegate.curtainButton = curtainBtn;

            NSButton *dispBtn = makeIconBtn(
                248.0, 26.0, NSButtonTypePushOnPushOff,
                @"display", @"rectangle.on.rectangle",
                @"D", @"Displays", @selector(toggleDisplays:)
            );
            [accView addSubview:dispBtn];
            delegate.displayButton = dispBtn;

            NSButton *ctrlBtn = makeIconBtn(
                278.0, 26.0, NSButtonTypePushOnPushOff,
                @"slider.horizontal.3", @"gearshape",
                @"≡", @"Stream & Telemetry (⌥⌘M)", @selector(toggleControls:)
            );
            [accView addSubview:ctrlBtn];
            delegate.controlsButton = ctrlBtn;

            acc.view = accView;
            [win addTitlebarAccessoryViewController:acc];
            [delegate syncWindowTitle];
        }

        TrViewerWebView *webView = [[TrViewerWebView alloc] initWithFrame:win.contentView.bounds
                                                            configuration:cfg];
        webView.pasteDelegate = delegate;
        delegate.webView = webView;
        __weak TrViewerDelegate *weakDelegate = delegate;
        if (!isHeadless) {
            delegate.lastPasteboardChangeCount = [[NSPasteboard generalPasteboard] changeCount];
            delegate.clipboardTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                                       target:delegate
                                                                     selector:@selector(pollLocalPasteboardIfKey)
                                                                     userInfo:nil
                                                                      repeats:YES];
            delegate.lastInputSourceId = tr_mac_current_input_source_info(NULL);
            delegate.lastCapsLockFlagOn = (([NSEvent modifierFlags] & NSEventModifierFlagCapsLock) != 0);
            delegate.inputSourceObserver = [[NSNotificationCenter defaultCenter]
                addObserverForName:NSTextInputContextKeyboardSelectionDidChangeNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                            (void)note;
                            TrViewerDelegate *strongDelegate = weakDelegate;
                            if (!strongDelegate || strongDelegate.cleanedUp) return;
                            NSWindow *w = strongDelegate.window;
                            WKWebView *wv = strongDelegate.webView;
                            if (!w || !w.isKeyWindow || !wv) return;
                            BOOL isAscii = NO;
                            NSString *curID = tr_mac_current_input_source_info(&isAscii);
                            if (!curID || curID.length == 0) return;
                            if (strongDelegate.lastInputSourceId && [curID isEqualToString:strongDelegate.lastInputSourceId]) {
                                return;
                            }
                            strongDelegate.lastInputSourceId = curID;
                            strongDelegate.capsLockSwitchHandledForPress = YES;
                            strongDelegate.capsLockFallbackToken += 1;
                            NSString *js = [NSString stringWithFormat:@"window.__picoframeSetInputSource && window.__picoframeSetInputSource(%d);", isAscii ? 1 : 2];
                            [wv evaluateJavaScript:js completionHandler:nil];
                        }];
        }
        webView.navigationDelegate = delegate;
        webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        if (@available(macOS 12.0, *)) {
            webView.underPageBackgroundColor = bg;
        }
        [win setContentView:webView];

        [app finishLaunching];
        if (isHeadless) {
            [win orderBack:nil];
        } else {
            [win makeFirstResponder:webView];
            [win makeKeyAndOrderFront:nil];
            [app activateIgnoringOtherApps:YES];
        }

        [delegate loadPage];

        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);

        __block BOOL shuttingDown = NO;
        void (^handleSignal)(int) = ^(int sig) {
            if (shuttingDown) {
                _exit(sig == SIGINT ? 130 : 143);
            }
            shuttingDown = YES;
            TrViewerDelegate *strongDelegate = weakDelegate;
            if (strongDelegate) {
                [strongDelegate quitViewer:nil];
            } else {
                [NSApp stop:nil];
            }
        };

        dispatch_source_t sigtermSource = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)SIGTERM, 0, dispatch_get_main_queue());
        if (sigtermSource) {
            dispatch_source_set_event_handler(sigtermSource, ^{
                handleSignal(SIGTERM);
            });
            dispatch_resume(sigtermSource);
        }

        dispatch_source_t sigintSource = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)SIGINT, 0, dispatch_get_main_queue());
        if (sigintSource) {
            dispatch_source_set_event_handler(sigintSource, ^{
                handleSignal(SIGINT);
            });
            dispatch_resume(sigintSource);
        }

        [app run];

        if (sigtermSource) {
            dispatch_source_cancel(sigtermSource);
        }
        if (sigintSource) {
            dispatch_source_cancel(sigintSource);
        }
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);

        [delegate cleanupViewerState];
        [win setDelegate:nil];
        [app setMainMenu:nil];
        return 0;
    }
}

int32_t tr_mac_open_viewer(
    const uint8_t *url_utf8,
    size_t url_len,
    const uint8_t *title_utf8,
    size_t title_len
) {
    return tr_mac_open_viewer_ex(url_utf8, url_len, title_utf8, title_len, 0);
}

// ── Privacy Curtain ─────────────────────────────────────────────────────────

static NSScreen *tr_curtain_find_screen(uint32_t display_id) {
    if (display_id != 0) {
        for (NSScreen *screen in [NSScreen screens]) {
            NSNumber *num = (NSNumber *)screen.deviceDescription[@"NSScreenNumber"];
            if (num && [num unsignedIntValue] == display_id) {
                return screen;
            }
        }
    }
    NSScreen *mainScreen = [NSScreen mainScreen];
    if (mainScreen) return mainScreen;
    return [[NSScreen screens] firstObject];
}

static NSArray<TrCaptureSession *> *tr_curtain_collect_sessions(uint32_t filterDisplayId) {
    NSMutableArray<TrCaptureSession *> *list = [NSMutableArray array];
    os_unfair_lock_lock(&g_reg_lock);
    for (int i = 0; i < TR_MAX_SESSIONS; i++) {
        if (g_sessions[i].handle != 0 && g_sessions[i].session != nil) {
            TrCaptureSession *s = g_sessions[i].session;
            if (filterDisplayId == 0 || s->_display_id == filterDisplayId) {
                [list addObject:s];
            }
        }
    }
    os_unfair_lock_unlock(&g_reg_lock);
    return list;
}

// Glass style: the curtain window stays opaque and shows a tiny, heavily blurred copy of the display.
// Nothing sharp is behind it, so any capture failure simply leaves the curtain black.
static const size_t TR_CURTAIN_GLASS_CAPTURE_WIDTH = 288;
static const size_t TR_CURTAIN_GLASS_IMAGE_WIDTH = 96;

// Returns a +1 image no wider than TR_CURTAIN_GLASS_IMAGE_WIDTH.
static CGImageRef tr_curtain_glass_create_image(CIContext *ctx, CIImage *source) {
    CGRect extent = source.extent;
    if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return NULL;
    double scale = (double)TR_CURTAIN_GLASS_IMAGE_WIDTH / extent.size.width;
    CIImage *blurred = [[source imageByClampingToExtent]
        imageByApplyingGaussianBlurWithSigma:extent.size.width * 0.028];
    // Core Image works in linear light: 0.3 turns white into a mid grey, so the white label stays readable.
    CIImage *dimmed = [blurred imageByApplyingFilter:@"CIColorMatrix" withInputParameters:@{
        @"inputRVector": [CIVector vectorWithX:0.3 Y:0 Z:0 W:0],
        @"inputGVector": [CIVector vectorWithX:0 Y:0.3 Z:0 W:0],
        @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:0.3 W:0],
    }];
    CIImage *small = [dimmed imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect out = CGRectMake(0, 0, TR_CURTAIN_GLASS_IMAGE_WIDTH, MAX(1.0, floor(extent.size.height * scale)));
    return [ctx createCGImage:small fromRect:out];
}

@interface TrCurtainGlass : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic, strong) CALayer *layer;
@property(nonatomic, copy) void (^onVisible)(BOOL visible);
@property(nonatomic, assign) CGWindowID windowId;
@property(nonatomic, assign) uint32_t displayId;
@property(nonatomic, strong) SCStream *stream;
@property(nonatomic, strong) CIContext *context;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, assign) BOOL enabled;
@property(nonatomic, assign) NSUInteger generation;
@end

// All state is touched on the main queue. Only frame conversion runs on self.queue.
@implementation TrCurtainGlass
- (void)setGlassEnabled:(BOOL)on {
    if (self.enabled == on) return;
    self.enabled = on;
    if (on) {
        [self start];
    } else {
        [self stopAndShowBlack];
    }
}

- (void)stopAndShowBlack {
    self.generation += 1;
    SCStream *old = self.stream;
    self.stream = nil;
    self.layer.contents = nil;
    if (self.onVisible) self.onVisible(NO);
    [old stopCaptureWithCompletionHandler:^(NSError *e) { (void)e; }];
}

- (void)failGeneration:(NSUInteger)gen {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gen != self.generation) return;
        [self stopAndShowBlack];
        NSUInteger next = self.generation;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (self.enabled && next == self.generation) [self start];
        });
    });
}

- (void)start {
    self.generation += 1;
    NSUInteger gen = self.generation;
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                              onScreenWindowsOnly:NO
                                                completionHandler:^(SCShareableContent *content, NSError *err) {
        SCDisplay *display = nil;
        SCWindow *own = nil;
        for (SCDisplay *d in content.displays) {
            if ((uint32_t)d.displayID == self.displayId) { display = d; break; }
        }
        for (SCWindow *w in content.windows) {
            if (w.windowID == self.windowId) { own = w; break; }
        }
        // Without our own window in the filter the curtain would film itself.
        if (err || !display || !own) {
            [self failGeneration:gen];
            return;
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[own]];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gen != self.generation) return;
            [self startWithFilter:filter width:(size_t)display.width height:(size_t)display.height];
        });
    }];
}

- (void)startWithFilter:(SCContentFilter *)filter width:(size_t)width height:(size_t)height {
    NSUInteger gen = self.generation;
    if (!self.queue) self.queue = dispatch_queue_create("com.picoframe.curtain.glass", DISPATCH_QUEUE_SERIAL);
    if (!self.context) self.context = [CIContext contextWithOptions:@{ kCIContextCacheIntermediates: @NO }];
    SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
    cfg.width = TR_CURTAIN_GLASS_CAPTURE_WIDTH;
    cfg.height = MAX((size_t)2, TR_CURTAIN_GLASS_CAPTURE_WIDTH * height / MAX((size_t)1, width));
    cfg.pixelFormat = kCVPixelFormatType_32BGRA;
    cfg.minimumFrameInterval = CMTimeMake(1, 10);
    cfg.queueDepth = 3;
    cfg.showsCursor = NO;
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
    NSError *addErr = nil;
    if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.queue error:&addErr]) {
        [self failGeneration:gen];
        return;
    }
    self.stream = stream;
    [stream startCaptureWithCompletionHandler:^(NSError *e) {
        if (e) [self failGeneration:gen];
    }];
}

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sample
                   ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
    if (!pixels) return;
    CGImageRef image = tr_curtain_glass_create_image(self.context, [CIImage imageWithCVPixelBuffer:pixels]);
    if (!image) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.enabled && stream == self.stream) {
            BOOL first = (self.layer.contents == nil);
            self.layer.contents = (__bridge id)image;
            if (first && self.onVisible) self.onVisible(YES);
        }
        CGImageRelease(image);
    });
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    (void)error;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (stream == self.stream) [self failGeneration:self.generation];
    });
}
@end

int32_t tr_mac_run_curtain_window(uint32_t display_id, int32_t glass_style) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

        NSScreen *targetScreen = tr_curtain_find_screen(display_id);
        if (!targetScreen) {
            return -1;
        }

        NSWindow *win = [[NSWindow alloc] initWithContentRect:targetScreen.frame
                                                    styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        win.level = NSScreenSaverWindowLevel;
        win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
                               | NSWindowCollectionBehaviorFullScreenAuxiliary
                               | NSWindowCollectionBehaviorStationary
                               | NSWindowCollectionBehaviorIgnoresCycle;
        win.backgroundColor = [NSColor blackColor];
        win.opaque = YES;
        win.ignoresMouseEvents = YES;
        win.sharingType = NSWindowSharingNone;
        win.hasShadow = NO;
        win.releasedWhenClosed = NO;

        NSTextField *label = [NSTextField labelWithString:@"PicoFrame \u00B7 Privacy Curtain Active\nPress Ctrl+Opt+Esc to exit"];
        label.editable = NO;
        label.selectable = NO;
        label.bezeled = NO;
        label.drawsBackground = NO;
        label.alignment = NSTextAlignmentCenter;
        label.textColor = [NSColor colorWithWhite:0.28 alpha:1.0];
        label.font = [NSFont systemFontOfSize:14.0];
        [label sizeToFit];

        NSRect bounds = win.contentView.bounds;
        CGFloat lw = label.frame.size.width + 24.0;
        CGFloat lh = label.frame.size.height + 8.0;
        label.frame = NSMakeRect(
            floor((bounds.size.width - lw) * 0.5),
            floor((bounds.size.height - lh) * 0.5),
            lw,
            lh
        );
        label.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin;

        NSView *glassView = [[NSView alloc] initWithFrame:bounds];
        glassView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        glassView.layer = [CALayer layer];
        glassView.wantsLayer = YES;
        glassView.layer.contentsGravity = kCAGravityResize;
        glassView.layer.magnificationFilter = kCAFilterLinear;
        [win.contentView addSubview:glassView];
        [win.contentView addSubview:label];

        [app finishLaunching];
        [win setFrame:targetScreen.frame display:YES];
        [win orderFrontRegardless];

        uint32_t wid = win.windowNumber > 0 ? (uint32_t)win.windowNumber : 0u;
        printf("CURTAIN_WID=%u\n", wid);
        fflush(stdout);

        TrCurtainGlass *glass = [[TrCurtainGlass alloc] init];
        glass.layer = glassView.layer;
        glass.windowId = (CGWindowID)wid;
        glass.displayId = [(NSNumber *)targetScreen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        glass.onVisible = ^(BOOL visible) {
            label.textColor = [NSColor colorWithWhite:(visible ? 1.0 : 0.28) alpha:(visible ? 0.95 : 1.0)];
        };
        [glass setGlassEnabled:(glass_style != 0)];

        dispatch_source_t stdinSource = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_READ,
            (uintptr_t)STDIN_FILENO,
            0,
            dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)
        );
        if (stdinSource) {
            dispatch_source_set_event_handler(stdinSource, ^{
                uint8_t buf[64];
                ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
                if (n < 0 && (errno == EINTR || errno == EAGAIN)) {
                    return;
                }
                if (n <= 0) {
                    dispatch_source_cancel(stdinSource);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [NSApp terminate:nil];
                    });
                    return;
                }
                // The host switches the style in place, so the display is never uncovered.
                uint8_t cmd = buf[n - 1];
                if (cmd == 'g' || cmd == 'b') {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [glass setGlassEnabled:(cmd == 'g')];
                    });
                }
            });
            dispatch_resume(stdinSource);
        }

        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);

        dispatch_source_t sigtermSource = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)SIGTERM, 0, dispatch_get_main_queue());
        if (sigtermSource) {
            dispatch_source_set_event_handler(sigtermSource, ^{
                [NSApp terminate:nil];
            });
            dispatch_resume(sigtermSource);
        }

        dispatch_source_t sigintSource = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)SIGINT, 0, dispatch_get_main_queue());
        if (sigintSource) {
            dispatch_source_set_event_handler(sigintSource, ^{
                [NSApp terminate:nil];
            });
            dispatch_resume(sigintSource);
        }

        NSEventModifierFlags reqMods = NSEventModifierFlagControl | NSEventModifierFlagOption;
        id globalMon = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^(NSEvent *ev) {
            if (ev.keyCode == 53 && (ev.modifierFlags & reqMods) == reqMods) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [NSApp terminate:nil];
                });
            }
        }];
        id localMon = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *ev) {
            if (ev.keyCode == 53 && (ev.modifierFlags & reqMods) == reqMods) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [NSApp terminate:nil];
                });
                return nil;
            }
            return ev;
        }];

        __weak NSWindow *weakWin = win;
        id screenObs = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationDidChangeScreenParametersNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        NSWindow *strongWin = weakWin;
                        if (!strongWin) return;
                        NSScreen *scr = tr_curtain_find_screen(display_id);
                        if (scr) {
                            [strongWin setFrame:scr.frame display:YES];
                        }
                    }];

        [app run];

        if (screenObs) {
            [[NSNotificationCenter defaultCenter] removeObserver:screenObs];
        }
        if (globalMon) {
            [NSEvent removeMonitor:globalMon];
        }
        if (localMon) {
            [NSEvent removeMonitor:localMon];
        }
        if (stdinSource) {
            dispatch_source_cancel(stdinSource);
        }
        if (sigtermSource) {
            dispatch_source_cancel(sigtermSource);
        }
        if (sigintSource) {
            dispatch_source_cancel(sigintSource);
        }
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        return 0;
    }
}

int32_t tr_mac_curtain_is_active(void) {
    os_unfair_lock_lock(&g_curtain_lock);
    pid_t pid = g_curtain_pid;
    if (pid <= 0) {
        os_unfair_lock_unlock(&g_curtain_lock);
        return 0;
    }

    int st = 0;
    pid_t r = 0;
    do {
        r = waitpid(pid, &st, WNOHANG);
    } while (r < 0 && errno == EINTR);

    if (r == 0) {
        os_unfair_lock_unlock(&g_curtain_lock);
        return 1;
    }

    int fd = g_curtain_stdin_fd;
    g_curtain_pid = 0;
    g_curtain_stdin_fd = -1;
    g_curtain_wid = 0;
    g_curtain_display_id = 0;
    os_unfair_lock_unlock(&g_curtain_lock);

    if (fd >= 0) {
        close(fd);
    }
    for (TrCaptureSession *s in tr_curtain_collect_sessions(0)) {
        [s updateExcludedWindowId:0];
    }
    return 0;
}

static pthread_mutex_t g_curtain_op_lock = PTHREAD_MUTEX_INITIALIZER;

static int32_t tr_mac_curtain_disable_locked(void) {
    os_unfair_lock_lock(&g_curtain_lock);
    pid_t pid = g_curtain_pid;
    int fd = g_curtain_stdin_fd;
    g_curtain_pid = 0;
    g_curtain_stdin_fd = -1;
    g_curtain_wid = 0;
    g_curtain_display_id = 0;
    os_unfair_lock_unlock(&g_curtain_lock);

    if (fd >= 0) {
        close(fd);
    }
    if (pid > 0) {
        kill(pid, SIGTERM);
        BOOL reaped = NO;
        for (int i = 0; i < 4; i++) {
            int st = 0;
            pid_t r = waitpid(pid, &st, WNOHANG);
            if (r == pid || (r < 0 && errno == ECHILD)) {
                reaped = YES;
                break;
            }
            usleep(5000);
        }
        if (!reaped) {
            // Reap remaining graceful shutdown asynchronously so the 2 ms media loop never stalls.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                for (int i = 0; i < 25; i++) {
                    int st = 0;
                    pid_t r = waitpid(pid, &st, WNOHANG);
                    if (r == pid || (r < 0 && errno == ECHILD)) {
                        return;
                    }
                    usleep(10000);
                }
                kill(pid, SIGKILL);
                int st = 0;
                while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
            });
        }
    }
    for (TrCaptureSession *s in tr_curtain_collect_sessions(0)) {
        [s updateExcludedWindowId:0];
    }
    return 0;
}

// enabled: 0 = off, 1 = black, 2 = glass.
int32_t tr_mac_curtain_set(uint32_t display_id, int32_t enabled) {
    BOOL glass = (enabled == 2);
    pthread_mutex_lock(&g_curtain_op_lock);
    if (enabled == 0) {
        int32_t rc = tr_mac_curtain_disable_locked();
        pthread_mutex_unlock(&g_curtain_op_lock);
        return rc;
    }

    uint32_t effDisplay = display_id != 0 ? display_id : (uint32_t)CGMainDisplayID();
    (void)tr_mac_curtain_is_active();

    os_unfair_lock_lock(&g_curtain_lock);
    BOOL alreadyActive = (g_curtain_pid > 0 && g_curtain_wid != 0);
    BOOL sameDisplay = (alreadyActive && g_curtain_display_id == effDisplay);
    BOOL sameStyle = (g_curtain_glass == glass);
    int styleFd = g_curtain_stdin_fd;
    os_unfair_lock_unlock(&g_curtain_lock);

    if (sameDisplay) {
        BOOL ok = YES;
        if (!sameStyle) {
            const char cmd = glass ? 'g' : 'b';
            ssize_t wn;
            do {
                wn = write(styleFd, &cmd, 1);
            } while (wn < 0 && errno == EINTR);
            ok = (wn == 1);
            if (ok) {
                os_unfair_lock_lock(&g_curtain_lock);
                g_curtain_glass = glass;
                os_unfair_lock_unlock(&g_curtain_lock);
            }
        }
        pthread_mutex_unlock(&g_curtain_op_lock);
        return ok ? 0 : -1;
    }
    if (alreadyActive) {
        (void)tr_mac_curtain_disable_locked();
    }

    char rawPath[PATH_MAX];
    uint32_t pathSz = (uint32_t)sizeof(rawPath);
    if (_NSGetExecutablePath(rawPath, &pathSz) != 0) {
        pthread_mutex_unlock(&g_curtain_op_lock);
        return -1;
    }
    char resolvedPath[PATH_MAX];
    if (!realpath(rawPath, resolvedPath)) {
        pthread_mutex_unlock(&g_curtain_op_lock);
        return -1;
    }

    int inPipe[2] = { -1, -1 };
    int outPipe[2] = { -1, -1 };
    if (pipe(inPipe) != 0) {
        pthread_mutex_unlock(&g_curtain_op_lock);
        return -1;
    }
    if (pipe(outPipe) != 0) {
        close(inPipe[0]);
        close(inPipe[1]);
        pthread_mutex_unlock(&g_curtain_op_lock);
        return -1;
    }
    fcntl(inPipe[1], F_SETFD, FD_CLOEXEC);
    fcntl(inPipe[1], F_SETNOSIGPIPE, 1);
    fcntl(outPipe[0], F_SETFD, FD_CLOEXEC);

    posix_spawn_file_actions_t fa;
    if (posix_spawn_file_actions_init(&fa) != 0) {
        close(inPipe[0]);
        close(inPipe[1]);
        close(outPipe[0]);
        close(outPipe[1]);
        pthread_mutex_unlock(&g_curtain_op_lock);
        return -1;
    }
    posix_spawn_file_actions_adddup2(&fa, inPipe[0], STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&fa, outPipe[1], STDOUT_FILENO);
    if (inPipe[0] != STDIN_FILENO) posix_spawn_file_actions_addclose(&fa, inPipe[0]);
    if (inPipe[1] != STDIN_FILENO) posix_spawn_file_actions_addclose(&fa, inPipe[1]);
    if (outPipe[0] != STDOUT_FILENO) posix_spawn_file_actions_addclose(&fa, outPipe[0]);
    if (outPipe[1] != STDOUT_FILENO) posix_spawn_file_actions_addclose(&fa, outPipe[1]);

    char dispStr[32];
    snprintf(dispStr, sizeof(dispStr), "%u", effDisplay);
    char *const argv[] = {
        resolvedPath,
        (char *)"curtain",
        (char *)"--display",
        dispStr,
        glass ? (char *)"--glass" : NULL,
        NULL
    };
    extern char **environ;
    pid_t pid = 0;
    int spRc = posix_spawn(&pid, resolvedPath, &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(inPipe[0]);
    close(outPipe[1]);

    if (spRc != 0 || pid <= 0) {
        close(inPipe[1]);
        close(outPipe[0]);
        pthread_mutex_unlock(&g_curtain_op_lock);
        return -1;
    }

    char lineBuf[128];
    size_t lineLen = 0;
    uint32_t wid = 0;
    struct timespec startTs;
    clock_gettime(CLOCK_MONOTONIC, &startTs);
    for (;;) {
        struct timespec nowTs;
        clock_gettime(CLOCK_MONOTONIC, &nowTs);
        int64_t elapsedMs = ((int64_t)(nowTs.tv_sec - startTs.tv_sec) * 1000LL)
                          + ((int64_t)(nowTs.tv_nsec - startTs.tv_nsec) / 1000000LL);
        int remainMs = (int)(3000LL - elapsedMs);
        if (remainMs <= 0) break;

        struct pollfd pfd;
        pfd.fd = outPipe[0];
        pfd.events = POLLIN;
        pfd.revents = 0;
        int prc = poll(&pfd, 1, remainMs);
        if (prc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (prc == 0) break;
        if (pfd.revents & (POLLIN | POLLHUP)) {
            ssize_t rn = read(outPipe[0], lineBuf + lineLen, sizeof(lineBuf) - 1 - lineLen);
            if (rn < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (rn == 0) break;
            lineLen += (size_t)rn;
            lineBuf[lineLen] = '\0';
            char *nl = strchr(lineBuf, '\n');
            if (nl) {
                *nl = '\0';
                char *tag = strstr(lineBuf, "CURTAIN_WID=");
                if (tag) {
                    unsigned long parsed = strtoul(tag + strlen("CURTAIN_WID="), NULL, 10);
                    if (parsed > 0 && parsed <= UINT32_MAX) {
                        wid = (uint32_t)parsed;
                    }
                }
                break;
            }
            if (lineLen >= sizeof(lineBuf) - 1) break;
        } else if (pfd.revents & (POLLERR | POLLNVAL)) {
            break;
        }
    }
    close(outPipe[0]);

    if (wid == 0) {
        close(inPipe[1]);
        kill(pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        pthread_mutex_unlock(&g_curtain_op_lock);
        return -1;
    }

    os_unfair_lock_lock(&g_curtain_lock);
    g_curtain_pid = pid;
    g_curtain_stdin_fd = inPipe[1];
    g_curtain_wid = wid;
    g_curtain_display_id = effDisplay;
    g_curtain_glass = glass;
    os_unfair_lock_unlock(&g_curtain_lock);

    NSArray<TrCaptureSession *> *sessions = tr_curtain_collect_sessions(effDisplay);
    for (TrCaptureSession *s in sessions) {
        if (![s updateExcludedWindowId:wid]) {
            (void)tr_mac_curtain_disable_locked();
            pthread_mutex_unlock(&g_curtain_op_lock);
            return -1;
        }
    }
    pthread_mutex_unlock(&g_curtain_op_lock);
    return 0;
}
