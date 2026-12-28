// The live recorder: ScreenCaptureKit, the camera, the microphone, the pointer, and the public calls.
#import "bs_record_objc.h"
#import <ApplicationServices/ApplicationServices.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <stdatomic.h>

enum { IDLE, STARTING, RECORDING, PAUSED, FINISHING };
static _Atomic int g_state = IDLE;
static _Atomic int64_t g_ms = 0;

@class BSRecordLive;
static BSRecordLive *g_live;            // main thread
static BSRecordPreview *g_preview;      // main thread
static BSRecordControls *g_controls;    // main thread
static NSTimer *g_timer;                // main thread
static CGRect g_over;                   // the recorded part of the screen; main thread

int bs_record_state(void) { return atomic_load(&g_state); }

// ---- camera ----

static BSRecordEngine *g_camEngine;     // guarded by g_camLock
static NSLock *g_camLock;

@interface BSRecordCamera : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@end
@implementation BSRecordCamera { AVCaptureSession *_session; dispatch_queue_t _q; NSString *_device; }
+ (BSRecordCamera *)shared {
    static BSRecordCamera *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [self new]; g_camLock = [NSLock new]; c->_q = dispatch_queue_create("capillary.camera", 0); });
    return c;
}
- (NSString *)start:(NSString *)device {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] != AVAuthorizationStatusAuthorized) return @"Camera access is off";
    if (_session && [_device isEqualToString:device]) return nil;
    [self stop];
    AVCaptureDevice *d = device.length ? [AVCaptureDevice deviceWithUniqueID:device] : [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    if (!d) return @"The camera is not available";
    NSError *e = nil;
    AVCaptureDeviceInput *in = [AVCaptureDeviceInput deviceInputWithDevice:d error:&e];
    if (!in) return e.localizedDescription ?: @"The camera cannot be used";
    AVCaptureSession *s = [AVCaptureSession new];
    if ([s canSetSessionPreset:AVCaptureSessionPreset1280x720]) s.sessionPreset = AVCaptureSessionPreset1280x720;
    AVCaptureVideoDataOutput *out = [AVCaptureVideoDataOutput new];
    out.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
    out.alwaysDiscardsLateVideoFrames = YES;
    [out setSampleBufferDelegate:self queue:_q];
    if (![s canAddInput:in] || ![s canAddOutput:out]) return @"The camera cannot be used";
    [s addInput:in]; [s addOutput:out];
    _session = s; _device = [device copy];
    dispatch_async(_q, ^{ [s startRunning]; });
    return nil;
}
- (void)stop {
    AVCaptureSession *s = _session;
    _session = nil;
    if (s) dispatch_async(_q, ^{ [s stopRunning]; });
}
- (void)captureOutput:(AVCaptureOutput *)o didOutputSampleBuffer:(CMSampleBufferRef)s fromConnection:(AVCaptureConnection *)c {
    (void)o; (void)c;
    CVPixelBufferRef b = CMSampleBufferGetImageBuffer(s);
    CGImageRef i = b ? bs_record_image(b) : NULL;
    if (!i) return;
    [g_camLock lock];
    BSRecordEngine *e = g_camEngine;
    [g_camLock unlock];
    if (e) { CGImageRetain(i); dispatch_async(e.queue, ^{ [e setCam:i]; CGImageRelease(i); }); }
    dispatch_async(dispatch_get_main_queue(), ^{ [g_preview setImage:i]; CGImageRelease(i); });
}
@end

static void camera_to(BSRecordEngine *e) {
    (void)BSRecordCamera.shared;
    [g_camLock lock]; g_camEngine = e; [g_camLock unlock];
}

// ---- live session ----

@interface BSRecordLive : NSObject <SCStreamDelegate, SCStreamOutput, AVCaptureAudioDataOutputSampleBufferDelegate>
@property BSRecordEngine *engine;
@end

@implementation BSRecordLive {
    BSRecordOpts _o;
    NSString *_path, *_mic;
    SCStream *_stream;
    AVCaptureSession *_micSession; // before macOS 15
    dispatch_source_t _ticks;
    uint32_t _leftCount, _rightCount;
    double _lastTick;
    CGRect _fixedScreen;           // for a display or an area
    CGRect _controlsRect;          // on the engine queue
    id _keyMonitor, _ownKeyMonitor;
    BOOL _ended;
}

- (instancetype)initWithOpts:(BSRecordOpts)o path:(NSString *)path mic:(NSString *)mic {
    if (!(self = [super init])) return nil;
    _o = o; _path = path; _mic = mic;
    return self;
}

- (void)failStart:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_live != self || self->_ended) return;
        self->_ended = YES;
        [self closeAll];
        SCStream *s = self->_stream;
        self->_stream = nil;
        [s stopCaptureWithCompletionHandler:nil];
        BSRecordEngine *e = self.engine;
        void (^over)(void) = ^{ atomic_store(&g_state, IDLE); bs_post("record.error", message.UTF8String); };
        if (e) dispatch_async(e.queue, ^{ [e finishAt:0 done:^(NSString *why, double ms) { (void)why; (void)ms; over(); }]; });
        else over();
    });
}

// Finds the windows and displays. New panels can be late in the list, so it looks again.
- (void)find:(int)tries {
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO completionHandler:^(SCShareableContent *all, NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_live != self || self->_ended) return;
            if (!all) { [self failStart:e.localizedDescription ?: @"The screen cannot be recorded"]; return; }
            NSMutableArray<SCWindow *> *hide = [NSMutableArray array];
            NSUInteger want = 0;
            for (NSPanel *p in @[g_controls.panel ?: NSNull.null, g_preview.panel ?: NSNull.null]) {
                if (![p isKindOfClass:NSPanel.class]) continue;
                want++;
                for (SCWindow *w in all.windows) if (w.windowID == (CGWindowID)p.windowNumber) [hide addObject:w];
            }
            if (hide.count < want && self->_o.kind != 1) {
                if (tries <= 0) { [self failStart:@"The recording controls cannot be kept out of the video"]; return; }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self find:tries - 1]; });
                return;
            }
            [self begin:all hiding:hide];
        });
    }];
}

- (void)begin:(SCShareableContent *)all hiding:(NSArray<SCWindow *> *)hide {
    SCContentFilter *filter = nil;
    SCStreamConfiguration *c = [SCStreamConfiguration new];
    double w = 0, h = 0;
    if (_o.kind == 1) {
        SCWindow *window = nil;
        for (SCWindow *x in all.windows) if (x.windowID == (CGWindowID)_o.id) window = x;
        if (!window) { [self failStart:@"The window is not open"]; return; }
        filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
        w = window.frame.size.width; h = window.frame.size.height;
        _fixedScreen = window.frame;
        c.ignoreShadowsSingleWindow = YES;
    } else {
        SCDisplay *display = nil;
        CGDirectDisplayID id = (CGDirectDisplayID)_o.id;
        CGRect area = CGRectMake(_o.x, _o.y, _o.w, _o.h);
        if (_o.kind == 2) {
            double best = 0;
            for (SCDisplay *d in all.displays) {
                CGRect r = CGRectIntersection(area, CGDisplayBounds(d.displayID));
                double size = CGRectIsNull(r) ? 0 : r.size.width * r.size.height;
                if (size > best) { best = size; id = d.displayID; }
            }
        } else if (id == 0) id = CGMainDisplayID();
        for (SCDisplay *d in all.displays) if (d.displayID == id) display = d;
        if (!display) { [self failStart:@"The display is not available"]; return; }
        CGRect bounds = CGDisplayBounds(id);
        CGRect part = _o.kind == 2 ? CGRectIntersection(area, bounds) : bounds;
        if (CGRectIsNull(part) || part.size.width < 16 || part.size.height < 16) { [self failStart:@"The area is not on a display"]; return; }
        SCRunningApplication *own = nil;
        for (SCRunningApplication *a in all.applications) if (a.processID == getpid()) own = a;
        filter = _o.hide_app && own ? [[SCContentFilter alloc] initWithDisplay:display excludingApplications:@[own] exceptingWindows:@[]]
                                    : [[SCContentFilter alloc] initWithDisplay:display excludingWindows:hide];
        if (_o.kind == 2) c.sourceRect = CGRectOffset(part, -bounds.origin.x, -bounds.origin.y);
        w = part.size.width; h = part.size.height;
        _fixedScreen = part;
    }
    double px = _o.retina ? filter.pointPixelScale : 1, size[2];
    bs_record_fit(w * px, h * px, (int)_o.hevc, size, 2);
    c.width = (size_t)size[0]; c.height = (size_t)size[1];
    c.minimumFrameInterval = CMTimeMake(1, (int32_t)_o.fps);
    c.queueDepth = 6;
    c.pixelFormat = kCVPixelFormatType_32BGRA;
    c.colorSpaceName = kCGColorSpaceSRGB;
    c.showsCursor = _o.cursor != 0;
    c.scalesToFit = YES;
    if (_o.system_audio) { c.capturesAudio = YES; c.sampleRate = 48000; c.channelCount = 2; c.excludesCurrentProcessAudio = YES; }
    BOOL streamMic = NO;
    if (@available(macOS 15.0, *)) if (_o.microphone) {
        streamMic = YES;
        c.captureMicrophone = YES;
        if (_mic.length) c.microphoneCaptureDeviceID = _mic;
    }

    BSRecordEngine *e = self.engine = [[BSRecordEngine alloc] initWithOpts:_o path:_path width:(int)size[0] height:(int)size[1] live:YES];
    NSString *bad = [e open];
    if (bad) { self.engine = nil; [self failStart:bad]; return; }
    if (_o.cam_on) camera_to(e);
    _stream = [[SCStream alloc] initWithFilter:filter configuration:c delegate:self];
    NSError *err = nil;
    BOOL ok = [_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:e.queue error:&err];
    if (ok && _o.system_audio) ok = [_stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:e.queue error:&err];
    if (@available(macOS 15.0, *)) if (ok && streamMic) ok = [_stream addStreamOutput:self type:SCStreamOutputTypeMicrophone sampleHandlerQueue:e.queue error:&err];
    if (!ok) { [self failStart:err.localizedDescription ?: @"The screen cannot be recorded"]; return; }
    if (_o.microphone && !streamMic && (bad = [self startOldMic])) { [self failStart:bad]; return; }
    [_stream startCaptureWithCompletionHandler:^(NSError *error) {
        if (error) { [self failStart:error.localizedDescription ?: @"The screen cannot be recorded"]; return; }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (g_live == self && atomic_load(&g_state) == STARTING) [self failStart:@"The screen sent no picture"];
        });
    }];
}

- (NSString *)startOldMic {
    AVCaptureDevice *d = _mic.length ? [AVCaptureDevice deviceWithUniqueID:_mic] : [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
    NSError *e = nil;
    AVCaptureDeviceInput *in = d ? [AVCaptureDeviceInput deviceInputWithDevice:d error:&e] : nil;
    if (!in) return e.localizedDescription ?: @"The microphone is not available";
    AVCaptureSession *s = [AVCaptureSession new];
    AVCaptureAudioDataOutput *out = [AVCaptureAudioDataOutput new];
    [out setSampleBufferDelegate:self queue:self.engine.queue];
    if (![s canAddInput:in] || ![s canAddOutput:out]) return @"The microphone cannot be used";
    [s addInput:in]; [s addOutput:out];
    _micSession = s;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [s startRunning]; });
    return nil;
}

- (void)captureOutput:(AVCaptureOutput *)o didOutputSampleBuffer:(CMSampleBufferRef)s fromConnection:(AVCaptureConnection *)c {
    (void)o; (void)c;
    CMClockRef clock = _micSession.synchronizationClock ?: CMClockGetHostTimeClock();
    CMTime at = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(s), clock, CMClockGetHostTimeClock());
    CMSampleTimingInfo timing = {CMSampleBufferGetDuration(s), at, kCMTimeInvalid};
    timing.duration = CMTimeMultiplyByRatio(timing.duration, 1, (int32_t)MAX(CMSampleBufferGetNumSamples(s), 1));
    CMSampleBufferRef copy = NULL;
    if (CMSampleBufferCreateCopyWithNewTiming(NULL, s, 1, &timing, &copy) == noErr) { [self.engine audio:copy source:1]; CFRelease(copy); }
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)s ofType:(SCStreamOutputType)type {
    (void)stream;
    if (!CMSampleBufferIsValid(s)) return;
    if (type == SCStreamOutputTypeAudio) { [self.engine audio:s source:0]; return; }
    if (@available(macOS 15.0, *)) if (type == SCStreamOutputTypeMicrophone) { [self.engine audio:s source:1]; return; }
    if (type != SCStreamOutputTypeScreen) return;
    NSArray *list = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(s, false);
    NSDictionary *info = list.firstObject;
    CVPixelBufferRef b = CMSampleBufferGetImageBuffer(s);
    if (!b || [info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
    CGRect content = CGRectMake(0, 0, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b)), screen = _fixedScreen;
    if (_o.kind == 1) { // the window can move and change its size
        CGRect r;
        double k = [info[SCStreamFrameInfoScaleFactor] doubleValue] ?: 1;
        NSDictionary *part = info[SCStreamFrameInfoContentRect], *where = info[SCStreamFrameInfoScreenRect];
        if (part && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)part, &r) && r.size.width > 0)
            content = CGRectMake(r.origin.x * k, r.origin.y * k, r.size.width * k, r.size.height * k);
        if (where && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)where, &r) && r.size.width > 0) screen = r;
    }
    [self.engine setBase:b content:content screen:screen];
    if (!self.engine.started && atomic_load(&g_state) == STARTING) [self firstFrame:screen];
}

// The first picture starts the clock, so the video has no black frames.
- (void)firstFrame:(CGRect)screen {
    _leftCount = CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventLeftMouseDown);
    _rightCount = CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventRightMouseDown);
    [self.engine startAt:bs_record_now()];
    atomic_store(&g_ms, 0);
    atomic_store(&g_state, RECORDING);
    [self armTicks];
    bs_post("record.started", _path.UTF8String);
    (void)screen;
}

// One tick for each video frame, in step with the frame grid also after a pause.
- (void)armTicks {
    if (_ticks) dispatch_source_cancel(_ticks);
    double step = 1.0 / _o.fps, vt = [self.engine videoTime:bs_record_now()];
    double wait = (floor(vt / step) + 1.2) * step - vt;
    _ticks = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, self.engine.queue);
    dispatch_source_set_timer(_ticks, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), (uint64_t)(step * NSEC_PER_SEC), NSEC_PER_MSEC);
    __weak BSRecordLive *me = self;
    dispatch_source_set_event_handler(_ticks, ^{ [me tick]; });
    dispatch_resume(_ticks);
    [self tick];
}

- (void)tick {
    BSRecordEngine *e = self.engine;
    if (e.paused || atomic_load(&g_state) != RECORDING) return;
    double now = bs_record_now();
    if (_o.halo || _o.clicks) {
        CGEventRef ev = CGEventCreate(NULL);
        CGPoint at = ev ? CGEventGetLocation(ev) : CGPointZero;
        if (ev) CFRelease(ev);
        [e setCursor:at];
        uint32_t l = CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventLeftMouseDown);
        uint32_t r = CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventRightMouseDown);
        BOOL own = CGRectContainsPoint(_controlsRect, at); // the controls are not in the video
        if (l != _leftCount && !own) [e click:0 at:at time:now];
        if (r != _rightCount && !own) [e click:1 at:at time:now];
        _leftCount = l; _rightCount = r;
    }
    NSString *bad = [e tick:now];
    int64_t ms = (int64_t)([e videoTime:now] * 1000);
    atomic_store(&g_ms, ms);
    if (now - _lastTick >= 0.5) { _lastTick = now; bs_post("record.tick", [NSString stringWithFormat:@"%lld", ms].UTF8String); }
    if (bad) dispatch_async(dispatch_get_main_queue(), ^{ [self end:bad]; });
}

- (void)pause:(BOOL)on {
    double now = bs_record_now();
    dispatch_async(self.engine.queue, ^{
        if (on == self.engine.paused) return;
        if (on) [self tick];
        [self.engine pause:on at:on ? MAX(now, bs_record_now()) : now];
        atomic_store(&g_state, on ? PAUSED : RECORDING);
        if (!on) {
            self->_leftCount = CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventLeftMouseDown);
            self->_rightCount = CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventRightMouseDown);
            [self armTicks];
        } else if (self->_ticks) { dispatch_source_cancel(self->_ticks); self->_ticks = nil; }
        bs_post("record.paused", on ? "1" : "0");
    });
}

// Main thread. `problem` is nil for a normal stop.
- (void)end:(NSString *)problem {
    if (_ended) return;
    _ended = YES;
    double now = bs_record_now();
    atomic_store(&g_state, FINISHING);
    [self closeAll];
    BSRecordEngine *e = self.engine;
    void (^finish)(void) = ^{
        dispatch_async(e.queue, ^{
            if (self->_ticks) { dispatch_source_cancel(self->_ticks); self->_ticks = nil; }
            [e tick:now];
            [e finishAt:now done:^(NSString *bad, double ms) {
                atomic_store(&g_ms, 0);
                atomic_store(&g_state, IDLE);
                dispatch_async(dispatch_get_main_queue(), ^{ if (g_live == self) g_live = nil; });
                if (bad) bs_post("record.error", bad.UTF8String);
                else if (problem) bs_post("record.error", [NSString stringWithFormat:@"The recording stopped early: %@. The video until then is in %@", problem, self->_path].UTF8String);
                else bs_post("record.done", [NSString stringWithFormat:@"%@\t%lld", self->_path, (int64_t)ms].UTF8String);
            }];
        });
    };
    SCStream *s = _stream;
    _stream = nil;
    if (s) [s stopCaptureWithCompletionHandler:^(NSError *x) { (void)x; finish(); }];
    else finish();
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    (void)stream;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_stream = nil;
        if (atomic_load(&g_state) == STARTING) { [self failStart:error.localizedDescription]; return; }
        BOOL user = [error.domain isEqualToString:SCStreamErrorDomain] && error.code == SCStreamErrorUserStopped;
        [self end:user ? nil : error.localizedDescription];
    });
}

- (void)closeAll {
    [g_timer invalidate]; g_timer = nil;
    [g_controls.panel orderOut:nil]; g_controls = nil;
    [g_preview.panel orderOut:nil]; g_preview = nil;
    if (_o.cam_on) { camera_to(nil); [BSRecordCamera.shared stop]; }
    if (_micSession) { AVCaptureSession *s = _micSession; dispatch_async(dispatch_get_global_queue(0, 0), ^{ [s stopRunning]; }); }
    if (_keyMonitor) { [NSEvent removeMonitor:_keyMonitor]; _keyMonitor = nil; }
    if (_ownKeyMonitor) { [NSEvent removeMonitor:_ownKeyMonitor]; _ownKeyMonitor = nil; }
}

- (void)watchKeys {
    void (^show)(NSEvent *) = ^(NSEvent *ev) {
        NSEventModifierFlags f = ev.modifierFlags;
        if (!(f & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption))) return; // never plain typing
        NSString *key = [ev charactersByApplyingModifiers:0].uppercaseString;
        NSDictionary *names = @{@"\r": @"↩", @"\t": @"⇥", @" ": @"Space", @"\x1b": @"⎋", @"\x7f": @"⌫",
                                @"\uF700": @"↑", @"\uF701": @"↓", @"\uF702": @"←", @"\uF703": @"→"};
        key = names[key] ?: key;
        if (!key.length) return;
        NSString *text = [NSString stringWithFormat:@"%@%@%@%@%@", f & NSEventModifierFlagControl ? @"⌃" : @"", f & NSEventModifierFlagOption ? @"⌥" : @"",
                          f & NSEventModifierFlagShift ? @"⇧" : @"", f & NSEventModifierFlagCommand ? @"⌘" : @"", key];
        double now = bs_record_now();
        BSRecordEngine *e = self.engine;
        if (e) dispatch_async(e.queue, ^{ [e keys:text time:now]; });
    };
    _keyMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:show];
    _ownKeyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *ev) { show(ev); return ev; }];
}

- (void)controlsAt:(CGRect)r { BSRecordEngine *e = self.engine; if (e) dispatch_async(e.queue, ^{ self->_controlsRect = r; }); }
@end

// ---- public calls ----

// The recorded part of the screen, for the panels.
static BOOL screen_part(const BSRecordOpts *o, CGRect *out) {
    if (o->kind == 2) { *out = CGRectMake(o->x, o->y, o->w, o->h); return YES; }
    if (o->kind == 0) { *out = CGDisplayBounds(o->id ? (CGDirectDisplayID)o->id : CGMainDisplayID()); return out->size.width > 0; }
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, (CGWindowID)o->id));
    NSDictionary *r = ((NSDictionary *)list.firstObject)[(id)kCGWindowBounds];
    return r && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)r, out) && out->size.width > 0;
}

static void on_corner(int corner) {
    static const char *names[4] = {"top-left", "top-right", "bottom-left", "bottom-right"};
    BSRecordEngine *e = g_live.engine;
    if (e) dispatch_async(e.queue, ^{ BSRecordOpts o = e.opts; o.cam_corner = corner; e.opts = o; });
    bs_post("record.webcam", names[corner & 3]);
}

static void open_preview(BSRecordOpts o, CGRect over) {
    if (g_preview) { [g_preview setOpts:o over:over]; }
    else {
        g_preview = [[BSRecordPreview alloc] initWithOpts:o over:over];
        g_preview.onCorner = ^(int corner) { on_corner(corner); };
    }
    [g_preview.panel orderFrontRegardless];
}

int bs_record_preview(const BSRecordOpts *o, const uint8_t *cam, size_t nc) {
    if (!NSThread.isMainThread) return bs_record_fail(@"Show the camera from the main thread");
    CGRect over;
    if (!screen_part(o, &over)) return bs_record_fail(@"The window or display is not available");
    NSString *bad = [BSRecordCamera.shared start:bs_record_string(cam, nc)];
    if (bad) return bs_record_fail(bad);
    [NSApplication sharedApplication];
    open_preview(*o, over);
    return 0;
}

void bs_record_preview_off(void) {
    if (!NSThread.isMainThread) return;
    [g_preview.panel orderOut:nil];
    g_preview = nil;
    [g_camLock lock]; BOOL used = g_camEngine != nil; [g_camLock unlock];
    if (!used && atomic_load(&g_state) != STARTING) [BSRecordCamera.shared stop];
}

int bs_record_start(const BSRecordOpts *o, const uint8_t *path, size_t np, const uint8_t *cam, size_t nc, const uint8_t *mic, size_t nm) {
    if (!NSThread.isMainThread) return bs_record_fail(@"Start the recording from the main thread");
    if (atomic_load(&g_state) != IDLE) return bs_record_fail(@"A recording runs already");
    if (@available(macOS 14.0, *)) {} else return bs_record_fail(@"Recording needs macOS 14 or later");
    NSString *file = bs_record_string(path, np);
    if ([NSFileManager.defaultManager fileExistsAtPath:file]) return bs_record_fail(@"A file with this name exists already");
    if (!CGPreflightScreenCaptureAccess()) return bs_record_fail(@"Screen recording access is off");
    if (o->microphone && [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) return bs_record_fail(@"Microphone access is off");
    if (o->keys && !AXIsProcessTrusted()) return bs_record_fail(@"The key display needs Accessibility access");
    CGRect over;
    if (!screen_part(o, &over)) return bs_record_fail(@"The window or display is not available");
    [NSApplication sharedApplication];
    if (o->cam_on) {
        NSString *bad = [BSRecordCamera.shared start:bs_record_string(cam, nc)];
        if (bad) return bs_record_fail(bad);
    }
    if (o->cam_on && o->cam_preview) open_preview(*o, over);
    else if (g_preview) { [g_preview.panel orderOut:nil]; g_preview = nil; if (!o->cam_on) [BSRecordCamera.shared stop]; }
    atomic_store(&g_state, STARTING);
    atomic_store(&g_ms, 0);
    g_over = over;
    g_live = [[BSRecordLive alloc] initWithOpts:*o path:file mic:bs_record_string(mic, nm)];
    if (o->controls) {
        g_controls = [[BSRecordControls alloc] initNear:over];
        [g_controls.panel orderFrontRegardless];
    }
    if (o->keys) [g_live watchKeys];
    BSRecordOpts copy = *o;
    g_timer = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [g_controls showMs:atomic_load(&g_ms) paused:atomic_load(&g_state) == PAUSED];
        if (g_controls) [g_live controlsAt:bs_record_flip(g_controls.panel.frame)];
        CGRect now;
        if (g_preview && copy.kind == 1 && screen_part(&copy, &now) && !CGRectEqualToRect(now, g_over)) { // follows the window
            g_over = now;
            [g_preview setOpts:g_live.engine ? g_live.engine.opts : copy over:now];
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:g_timer forMode:NSRunLoopCommonModes];
    [g_live find:10];
    return 0;
}

static void on_main(dispatch_block_t work) { if (NSThread.isMainThread) work(); else dispatch_async(dispatch_get_main_queue(), work); }

int bs_record_stop(void) {
    int s = atomic_load(&g_state);
    if (s == IDLE || s == FINISHING) return bs_record_fail(@"No recording runs");
    on_main(^{ if (atomic_load(&g_state) == STARTING) [g_live failStart:@"cancelled"]; else [g_live end:nil]; });
    return 0;
}

int bs_record_pause(int on) {
    int s = atomic_load(&g_state);
    if (s != RECORDING && s != PAUSED) return bs_record_fail(@"No recording runs");
    on_main(^{ [g_live pause:on != 0]; });
    return 0;
}

int64_t bs_record_elapsed_ms(void) { return atomic_load(&g_ms); }

int bs_record_set_webcam(const BSRecordOpts *n) {
    if (!NSThread.isMainThread) return bs_record_fail(@"Change the camera from the main thread");
    BSRecordEngine *e = g_live.engine;
    if (!e && !g_preview) return bs_record_fail(@"No camera picture is in use");
    BSRecordOpts want = *n;
    BSRecordOpts (^merge)(BSRecordOpts) = ^(BSRecordOpts o) {
        o.cam_corner = want.cam_corner; o.cam_shape = want.cam_shape; o.cam_size = want.cam_size; o.cam_margin = want.cam_margin;
        o.cam_border = want.cam_border; o.cam_border_color = want.cam_border_color; o.cam_mirror = want.cam_mirror;
        return o;
    };
    if (e) dispatch_async(e.queue, ^{ e.opts = merge(e.opts); });
    if (g_preview) [g_preview setOpts:merge(g_preview.view.opts) over:g_preview.over];
    return 0;
}

// ---- permissions and devices: kind 0 screen, 1 microphone, 2 camera ----

int bs_record_access(int kind) {
    if (kind == 0) return CGPreflightScreenCaptureAccess() ? 1 : 0; // macOS does not tell "denied" from "not asked"
    switch ([AVCaptureDevice authorizationStatusForMediaType:kind == 1 ? AVMediaTypeAudio : AVMediaTypeVideo]) {
        case AVAuthorizationStatusAuthorized: return 1;
        case AVAuthorizationStatusNotDetermined: return 0;
        default: return -1;
    }
}

int bs_record_request_access(int kind) {
    const char *names[3] = {"screen", "microphone", "camera"};
    if (kind < 0 || kind > 2) return bs_record_fail(@"The permission is not known");
    const char *name = names[kind];
    if (kind == 0) {
        bs_post("record.access", CGRequestScreenCaptureAccess() ? "screen\t1" : "screen\t0");
        return 0;
    }
    NSBundle *app = NSBundle.mainBundle;
    NSString *key = kind == 1 ? @"NSMicrophoneUsageDescription" : @"NSCameraUsageDescription";
    // macOS stops an app that asks without this text.
    if ([app.bundlePath hasSuffix:@".app"] && ![app objectForInfoDictionaryKey:key]) return bs_record_fail([NSString stringWithFormat:@"Info.plist needs %@", key]);
    [AVCaptureDevice requestAccessForMediaType:kind == 1 ? AVMediaTypeAudio : AVMediaTypeVideo completionHandler:^(BOOL ok) {
        bs_post("record.access", [NSString stringWithFormat:@"%s\t%d", name, ok].UTF8String);
    }];
    return 0;
}

int64_t bs_record_devices(int kind, uint8_t *buf, size_t cap) {
    NSMutableArray *types = [NSMutableArray array];
    if (kind == 1) {
        if (@available(macOS 14.0, *)) [types addObject:AVCaptureDeviceTypeMicrophone];
    } else {
        [types addObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
        if (@available(macOS 14.0, *)) [types addObjectsFromArray:@[AVCaptureDeviceTypeExternal, AVCaptureDeviceTypeContinuityCamera]];
    }
    NSMutableString *text = [NSMutableString string];
    for (AVCaptureDevice *d in [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types mediaType:kind == 1 ? AVMediaTypeAudio : AVMediaTypeVideo
                                                                                         position:AVCaptureDevicePositionUnspecified].devices) {
        NSString *name = [[d.localizedName stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
        NSString *line = [NSString stringWithFormat:@"%@\t%@\n", d.uniqueID, name];
        if ([text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + [line lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > cap) break;
        [text appendString:line];
    }
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    memcpy(buf, d.bytes, d.length);
    return (int64_t)d.length;
}
