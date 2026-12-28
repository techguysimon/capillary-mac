// Displays, windows and pictures through ScreenCaptureKit.
#import "bs_capture.h"
#import <ImageIO/ImageIO.h>

@implementation BSWindowInfo
@end
@implementation BSShot
@end

static NSMutableSet<NSNumber *> *g_overlays;

void bs_capture_register_overlay(NSWindow *w, BOOL on) {
    if (!g_overlays) g_overlays = [NSMutableSet set];
    if (w.windowNumber <= 0) return;
    if (on) [g_overlays addObject:@(w.windowNumber)]; else [g_overlays removeObject:@(w.windowNumber)];
}
NSSet<NSNumber *> *bs_capture_overlay_ids(void) { return [g_overlays copy] ?: [NSSet set]; }

// Cocoa puts the origin at the bottom left of the main display. Quartz puts it at the top left.
static CGFloat main_height(void) { return CGDisplayBounds(CGMainDisplayID()).size.height; }
CGRect bs_capture_quartz_from_cocoa(NSRect r) {
    return CGRectMake(r.origin.x, main_height() - r.origin.y - r.size.height, r.size.width, r.size.height);
}
NSRect bs_capture_cocoa_from_quartz(CGRect r) { return bs_capture_quartz_from_cocoa(r); }

NSScreen *bs_capture_screen(CGDirectDisplayID display) {
    for (NSScreen *s in NSScreen.screens)
        if ([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display) return s;
    return nil;
}

// Pixels for each point, from the display mode, so it also works off the main thread.
double bs_capture_scale(CGDirectDisplayID display) {
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(display);
    if (!m) return 1;
    double pw = CGDisplayModeGetPixelWidth(m), w = CGDisplayModeGetWidth(m);
    CGDisplayModeRelease(m);
    return w > 0 && pw > 0 ? pw / w : 1;
}

CGDirectDisplayID bs_capture_display_at(CGPoint p) {
    CGDirectDisplayID d = 0;
    uint32_t n = 0;
    if (CGGetDisplaysWithPoint(p, 1, &d, &n) == kCGErrorSuccess && n > 0) return d;
    return CGMainDisplayID();
}

// Visible windows, front to back.
NSArray<BSWindowInfo *> *bs_capture_window_list(BOOL skip_own) {
    NSArray *raw = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    NSMutableArray *out = [NSMutableArray array];
    NSSet *overlays = NSThread.isMainThread ? bs_capture_overlay_ids() : [NSSet set];
    for (NSDictionary *d in raw) {
        BSWindowInfo *w = [BSWindowInfo new];
        w.windowID = [d[(id)kCGWindowNumber] unsignedIntValue];
        w.pid = [d[(id)kCGWindowOwnerPID] intValue];
        w.layer = [d[(id)kCGWindowLayer] integerValue];
        w.app = d[(id)kCGWindowOwnerName] ?: @"";
        w.title = d[(id)kCGWindowName] ?: @"";
        CGRect r = CGRectZero;
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(id)kCGWindowBounds], &r);
        w.frame = r;
        if ([d[(id)kCGWindowAlpha] doubleValue] <= 0.01 || r.size.width < 2 || r.size.height < 2) continue;
        if ((skip_own && w.pid == getpid()) || [overlays containsObject:@(w.windowID)]) continue;
        [out addObject:w];
    }
    return out;
}

static NSError *make_error(NSString *text) {
    return [NSError errorWithDomain:@"capillary.capture" code:1 userInfo:@{NSLocalizedDescriptionKey: text}];
}
static dispatch_time_t limit(void) { return dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC); }

static SCShareableContent *content_sync(BOOL on_screen, NSError **err) {
    __block SCShareableContent *got = nil;
    __block NSError *bad = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:on_screen
                                                 completionHandler:^(SCShareableContent *c, NSError *e) {
        got = c; bad = e;
        dispatch_semaphore_signal(sem);
    }];
    if (dispatch_semaphore_wait(sem, limit()) != 0) { if (err) *err = make_error(@"The screen list did not arrive in time"); return nil; }
    if (!got && err) *err = bad ?: make_error(@"No screen content");
    return got;
}

SCContentFilter *bs_capture_filter_sync(CGDirectDisplayID display, NSSet<NSNumber *> *skip, BOOL skip_own, NSError **err) {
    SCShareableContent *c = content_sync(YES, err);
    if (!c) return nil;
    SCDisplay *found = nil;
    for (SCDisplay *d in c.displays) if (d.displayID == display) found = d;
    if (!found) { if (err) *err = make_error(@"The display is not connected"); return nil; }
    NSMutableArray<SCWindow *> *out = [NSMutableArray array];
    for (SCWindow *w in c.windows)
        if ([skip containsObject:@(w.windowID)] || (skip_own && w.owningApplication.processID == getpid())) [out addObject:w];
    return [[SCContentFilter alloc] initWithDisplay:found excludingWindows:out];
}

CGImageRef bs_capture_grab_filter_sync(SCContentFilter *filter, CGRect local, double scale, BOOL cursor, NSError **err) {
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    cfg.sourceRect = local;
    cfg.width = (size_t)llround(local.size.width * scale);
    cfg.height = (size_t)llround(local.size.height * scale);
    cfg.showsCursor = cursor;
    cfg.captureResolution = SCCaptureResolutionBest;
    cfg.colorSpaceName = kCGColorSpaceSRGB;
    __block CGImageRef got = NULL;
    __block NSError *bad = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SCScreenshotManager captureImageWithFilter:filter configuration:cfg completionHandler:^(CGImageRef i, NSError *e) {
        got = CGImageRetain(i); bad = e;
        dispatch_semaphore_signal(sem);
    }];
    if (dispatch_semaphore_wait(sem, limit()) != 0) { if (err) *err = make_error(@"The picture did not arrive in time"); return NULL; }
    if (!got && err) *err = bad ?: make_error(@"No picture");
    return got;
}

// Fallback for a ScreenCaptureKit failure: the `screencapture` program of macOS gives an equal picture,
// but it cannot leave out our own windows.
static CGImageRef cli_sync(NSArray<NSString *> *args, BOOL cursor, NSError **err) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", NSUUID.UUID.UUIDString]];
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
    t.arguments = [[(cursor ? @[@"-x", @"-C"] : @[@"-x"]) arrayByAddingObjectsFromArray:args] arrayByAddingObject:path];
    if (![t launchAndReturnError:err]) return NULL;
    [t waitUntilExit];
    CGImageRef img = NULL;
    NSData *d = [NSData dataWithContentsOfFile:path];
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    if (d) {
        CGImageSourceRef s = CGImageSourceCreateWithData((__bridge CFDataRef)d, NULL);
        if (s) { img = CGImageSourceCreateImageAtIndex(s, 0, NULL); CFRelease(s); }
    }
    if (!img && err) *err = make_error(@"screencapture made no picture");
    return img;
}

CGImageRef bs_capture_grab_rect_sync(CGDirectDisplayID display, CGRect local, BOOL cursor, NSSet<NSNumber *> *skip, BOOL skip_own, NSError **err) {
    NSError *first = nil;
    SCContentFilter *f = bs_capture_filter_sync(display, skip, skip_own, &first);
    CGImageRef img = f ? bs_capture_grab_filter_sync(f, local, bs_capture_scale(display), cursor, &first) : NULL;
    if (img) return img;
    CGRect b = CGDisplayBounds(display);
    if (!CGPreflightScreenCaptureAccess() || CGRectIsEmpty(b)) { if (err) *err = first; return NULL; }
    NSString *r = [NSString stringWithFormat:@"-R%g,%g,%g,%g", b.origin.x + local.origin.x, b.origin.y + local.origin.y,
                                             local.size.width, local.size.height];
    img = cli_sync(@[r], cursor, NULL);
    if (!img && err) *err = first;
    return img;
}

CGImageRef bs_capture_grab_window_sync(CGWindowID window, BOOL shadow, BOOL cursor, NSError **err) {
    NSError *first = nil;
    SCShareableContent *c = content_sync(NO, &first);
    SCWindow *found = nil;
    for (SCWindow *w in c.windows) if (w.windowID == window) found = w;
    if (!found) { if (err) *err = first ?: make_error(@"The window is closed"); return NULL; }
    SCContentFilter *f = [[SCContentFilter alloc] initWithDesktopIndependentWindow:found];
    __block CGImageRef got = NULL;
    __block NSError *bad = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSString *cli = [NSString stringWithFormat:@"-l%u", window];
    if (@available(macOS 26.0, *)) {
        SCScreenshotConfiguration *cfg = [SCScreenshotConfiguration new];
        cfg.showsCursor = cursor;
        cfg.ignoreShadows = !shadow;
        [SCScreenshotManager captureScreenshotWithFilter:f configuration:cfg completionHandler:^(SCScreenshotOutput *o, NSError *e) {
            got = CGImageRetain(o.sdrImage); bad = e;
            dispatch_semaphore_signal(sem);
        }];
    } else if (shadow) {
        // Before macOS 26 ScreenCaptureKit shrinks a window to make room for its shadow. screencapture does not.
        return cli_sync(@[cli], cursor, err);
    } else {
        SCStreamConfiguration *cfg = [SCStreamConfiguration new];
        cfg.width = (size_t)llround(f.contentRect.size.width * f.pointPixelScale);
        cfg.height = (size_t)llround(f.contentRect.size.height * f.pointPixelScale);
        cfg.showsCursor = cursor;
        cfg.ignoreShadowsSingleWindow = YES;
        cfg.colorSpaceName = kCGColorSpaceSRGB;
        [SCScreenshotManager captureImageWithFilter:f configuration:cfg completionHandler:^(CGImageRef i, NSError *e) {
            got = CGImageRetain(i); bad = e;
            dispatch_semaphore_signal(sem);
        }];
    }
    if (dispatch_semaphore_wait(sem, limit()) != 0) bad = make_error(@"The picture did not arrive in time");
    else if (got) return got;
    CGImageRef img = cli_sync(shadow ? @[cli] : @[@"-o", cli], cursor, NULL);
    if (!img && err) *err = bad ?: make_error(@"No picture");
    return img;
}

static CGColorSpaceRef srgb(void) {
    static CGColorSpaceRef cs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    return cs;
}

// Any picture as RGBA8 in sRGB. Alpha is premultiplied, so opaque pixels are also straight alpha.
NSMutableData *bs_capture_rgba(CGImageRef image) {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    NSMutableData *d = [NSMutableData dataWithLength:w * h * 4];
    CGContextRef c = CGBitmapContextCreate(d.mutableBytes, w, h, 8, w * 4, srgb(),
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!c) return nil;
    CGContextSetBlendMode(c, kCGBlendModeCopy);
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
    CGContextRelease(c);
    return d;
}

CGImageRef bs_capture_image(NSData *rgba, size_t w, size_t h) {
    CGDataProviderRef p = CGDataProviderCreateWithCFData((__bridge CFDataRef)rgba);
    CGImageRef i = CGImageCreate(w, h, 8, 32, w * 4, srgb(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big,
                                 p, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(p);
    return i;
}

BOOL bs_capture_write_png(CGImageRef image, double scale, NSString *path, NSError **err) {
    NSURL *url = [NSURL fileURLWithPath:path];
    if (![NSFileManager.defaultManager createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:err]) return NO;
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    NSMutableData *px = bs_capture_rgba(image);
    CGImageRef flat = px ? bs_capture_image(px, w, h) : NULL;
    NSMutableData *file = [NSMutableData data];
    CGImageDestinationRef d = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)file, CFSTR("public.png"), 1, NULL);
    BOOL ok = NO;
    if (d && flat) {
        NSDictionary *props = @{(id)kCGImagePropertyDPIWidth: @(72 * scale), (id)kCGImagePropertyDPIHeight: @(72 * scale)};
        CGImageDestinationAddImage(d, flat, (__bridge CFDictionaryRef)props);
        ok = CGImageDestinationFinalize(d);
    }
    if (d) CFRelease(d);
    CGImageRelease(flat);
    if (!ok) { if (err) *err = make_error(@"The picture could not be encoded"); return NO; }
    return [file writeToURL:url options:NSDataWritingAtomic error:err];
}
