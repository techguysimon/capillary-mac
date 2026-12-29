// Text and code recognition with Vision, on a background queue.
//
// Accurate recognition can wait a minute or more while macOS prepares its model for the Neural
// Engine, usually on the first request of a new build. So each Vision call has its own worker and a
// time limit. After a timeout the full picture is read again with the fast level.
//
// The late call keeps a queue inside Vision, and that blocks every other text request of this
// process, also a fast one. So the fast level runs in `osascript`, which calls Vision by itself.
// Later requests go there directly. Accurate recognition comes back when the late call ends without
// an error, or after RETRY_S when it ends with one. A late result is dropped.
#import "bs_share.h"
#import <Vision/Vision.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>

extern char **environ;

#define ACCURATE_MS 8000
#define OTHER_MS 20000
#define RETRY_S 300

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_limit_ms = ACCURATE_MS, g_late, g_last_fast;
static NSTimeInterval g_retry_at;

static NSTimeInterval now(void) { return NSProcessInfo.processInfo.systemUptime; }

// For tests: sets the limit of the accurate level and forgets earlier timeouts. 0 always times out.
int bs_share_ocr_limit(int ms) {
    pthread_mutex_lock(&g_lock);
    g_limit_ms = ms < 0 ? ACCURATE_MS : ms;
    g_retry_at = 0;
    g_late = 0;
    pthread_mutex_unlock(&g_lock);
    return 0;
}

// For tests: 1 when the last text request used the fast level.
int bs_share_ocr_was_fast(void) {
    pthread_mutex_lock(&g_lock);
    int fast = g_last_fast;
    pthread_mutex_unlock(&g_lock);
    return fast;
}

static BOOL accurate_allowed(void) {
    pthread_mutex_lock(&g_lock);
    BOOL ok = g_late <= 0 && now() >= g_retry_at;
    pthread_mutex_unlock(&g_lock);
    return ok;
}

typedef enum { RUN_OK, RUN_FAILED, RUN_LATE } RunState;

// Runs one request on its own worker and waits for at most `ms`.
static RunState run_limited(VNImageBasedRequest *r, CGImageRef img, int ms, BOOL accurate, NSError **error) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL ok = NO, late = NO;
    __block NSError *why = nil;
    CGImageRetain(img);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:img options:@{}];
            NSError *e = nil;
            BOOL good = [handler performRequests:@[r] error:&e];
            CGImageRelease(img);
            pthread_mutex_lock(&g_lock);
            ok = good;
            why = e;
            if (late && accurate) {
                // The model is ready now, so the next request can be accurate again.
                if (g_late > 0) g_late--;
                if (good) g_retry_at = 0;
            }
            pthread_mutex_unlock(&g_lock);
            dispatch_semaphore_signal(done);
        }
    });
    BOOL timeout = ms == 0 || dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * NSEC_PER_MSEC)) != 0;
    if (!timeout) {
        if (error) *error = why;
        return ok ? RUN_OK : RUN_FAILED;
    }
    pthread_mutex_lock(&g_lock);
    late = YES;
    if (accurate && dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0) g_late++;
    if (accurate) g_retry_at = now() + RETRY_S;
    pthread_mutex_unlock(&g_lock);
    // A cancel can wait for the model too, so nothing waits for the cancel.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [r cancel]; });
    return RUN_LATE;
}

@interface BSShareLine : NSObject
@property CGRect rect; // Image pixels, top-left origin.
@property(copy) NSString *text;
@property(copy) NSString *spans;
@end
@implementation BSShareLine
@end

static CGRect to_pixels(CGRect r, size_t w, size_t h, CGFloat top) {
    if (CGRectIsNull(r)) return CGRectZero;
    return CGRectMake(r.origin.x * w, (1 - r.origin.y - r.size.height) * h + top, r.size.width * w, r.size.height * h);
}

// Where each part of the line is: `;start:end:x:y:w:h`, in UTF-8 bytes. Vision gives one box for
// some letters together, so neighbours with the same box become one part.
static NSString *spans_of(NSString *s, CGRect (^box)(NSRange), size_t w, size_t h, CGFloat top, BOOL fast) {
    NSMutableString *out = [NSMutableString string];
    __block NSUInteger byte = 0, from = 0, to = 0;
    __block CGRect last = CGRectNull;
    void (^flush)(void) = ^{
        if (!CGRectIsNull(last) && to > from)
            [out appendFormat:@";%lu:%lu:%.1f:%.1f:%.1f:%.1f", (unsigned long)from, (unsigned long)to, last.origin.x, last.origin.y, last.size.width, last.size.height];
        last = CGRectNull;
    };
    [s enumerateSubstringsInRange:NSMakeRange(0, s.length) options:NSStringEnumerationByComposedCharacterSequences
        usingBlock:^(NSString *c, NSRange r, NSRange outer, BOOL *stop) {
            NSUInteger at = byte;
            byte += [c lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
            if ([c stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length == 0) return;
            CGRect b = box(r);
            if (CGRectIsEmpty(b)) return;
            CGRect p = to_pixels(b, w, h, top);
            // The fast level is less exact. Too much blur is safer than too little.
            if (fast) p = CGRectIntersection(CGRectInset(p, -0.25 * p.size.height, -0.15 * p.size.height), CGRectMake(0, 0, w, top + h));
            if (!CGRectIsNull(last) && fabs(p.origin.x - last.origin.x) < 0.5 && fabs(p.size.width - last.size.width) < 0.5) {
                to = byte;
                return;
            }
            flush();
            last = p;
            from = at;
            to = byte;
        }];
    flush();
    return out;
}

// Reading order

static BOOL same_row(BSShareLine *a, BSShareLine *b) {
    CGFloat top = MAX(CGRectGetMinY(a.rect), CGRectGetMinY(b.rect)), low = MIN(CGRectGetMaxY(a.rect), CGRectGetMaxY(b.rect));
    return low - top > 0.5 * MIN(a.rect.size.height, b.rect.size.height);
}

static NSArray<BSShareLine *> *by_left(NSArray<BSShareLine *> *lines) {
    return [lines sortedArrayUsingComparator:^(BSShareLine *a, BSShareLine *b) {
        return [@(CGRectGetMinX(a.rect)) compare:@(CGRectGetMinX(b.rect))];
    }];
}

// Rows from top to bottom, and each row from left to right.
static NSArray<NSArray<BSShareLine *> *> *rows_of(NSArray<BSShareLine *> *lines) {
    NSArray<BSShareLine *> *sorted = [lines sortedArrayUsingComparator:^(BSShareLine *a, BSShareLine *b) {
        return [@(CGRectGetMidY(a.rect)) compare:@(CGRectGetMidY(b.rect))];
    }];
    NSMutableArray<NSMutableArray<BSShareLine *> *> *rows = [NSMutableArray array];
    for (BSShareLine *l in sorted) {
        if (rows.count && same_row(rows.lastObject.lastObject, l)) [rows.lastObject addObject:l];
        else [rows addObject:[NSMutableArray arrayWithObject:l]];
    }
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *r in rows) [out addObject:by_left(r)];
    return out;
}

// The x of an empty strip between two text columns, or -1. A table has short cells and stays in rows.
static CGFloat gutter(NSArray<BSShareLine *> *lines) {
    if (lines.count < 6) return -1;
    NSArray<BSShareLine *> *all = by_left(lines);
    CGFloat right = CGRectGetMaxX(all[0].rect);
    for (NSUInteger i = 1; i < all.count; i++) {
        CGFloat x = CGRectGetMinX(all[i].rect);
        if (x - right > all[i].rect.size.height * 0.8 && i >= 3 && all.count - i >= 3) {
            CGFloat a = 0, b = 0;
            for (NSUInteger k = 0; k < all.count; k++) {
                CGFloat wide = all[k].rect.size.width / MAX(all[k].rect.size.height, 1);
                if (k < i) a += wide;
                else b += wide;
            }
            if (a / i > 9 && b / (all.count - i) > 9) return (x + right) / 2;
        }
        right = MAX(right, CGRectGetMaxX(all[i].rect));
    }
    return -1;
}

static NSArray<NSArray<BSShareLine *> *> *reading_order(NSArray<BSShareLine *> *lines, int depth) {
    if (depth > 6 || lines.count < 6) return rows_of(lines);
    CGFloat x = gutter(lines);
    if (x >= 0) {
        NSMutableArray *a = [NSMutableArray array], *b = [NSMutableArray array];
        for (BSShareLine *l in lines) [(CGRectGetMinX(l.rect) < x ? a : b) addObject:l];
        return [reading_order(a, depth + 1) arrayByAddingObjectsFromArray:reading_order(b, depth + 1)];
    }
    // A wide title can hide the strip: cut the page at it.
    CGRect all = CGRectNull;
    for (BSShareLine *l in lines) all = CGRectUnion(all, l.rect);
    for (BSShareLine *wide in lines) {
        if (wide.rect.size.width < all.size.width * 0.6) continue;
        NSMutableArray *up = [NSMutableArray array], *down = [NSMutableArray array];
        for (BSShareLine *l in lines)
            if (l != wide) [(CGRectGetMidY(l.rect) < CGRectGetMidY(wide.rect) ? up : down) addObject:l];
        if (gutter(up) < 0 && gutter(down) < 0) continue;
        NSArray *out = [reading_order(up, depth + 1) arrayByAddingObject:@[wide]];
        return [out arrayByAddingObjectsFromArray:reading_order(down, depth + 1)];
    }
    return rows_of(lines);
}

// The fast level, for `osascript -l JavaScript`. Arguments: the picture, and 1 for letter boxes.
static NSString *const FAST_SCRIPT = @""
    "ObjC.import('Vision');"
    "function run(argv) {"
    "  const r = $.VNRecognizeTextRequest.alloc.init;"
    "  r.recognitionLevel = 1;"
    "  r.automaticallyDetectsLanguage = true;"
    "  r.usesLanguageCorrection = argv[1] === '0';"
    "  const h = $.VNImageRequestHandler.alloc.initWithURLOptions($.NSURL.fileURLWithPath(argv[0]), $({}));"
    "  if (!h.performRequestsError($([r]), null)) return '';"
    "  const box = b => [b.origin.x, b.origin.y, b.size.width, b.size.height];"
    "  const out = [];"
    "  for (let i = 0; i < r.results.count; i++) {"
    "    const o = r.results.objectAtIndex(i), c = o.topCandidates(1);"
    "    if (!c.count) continue;"
    "    const t = c.objectAtIndex(0), text = ObjC.unwrap(t.string), chars = [];"
    "    for (let k = 0; argv[1] === '1' && k < text.length; k++) {"
    "      const b = t.boundingBoxForRangeError($.NSMakeRange(k, 1), null);"
    "      chars.push(b.isNil() ? [0, 0, 0, 0] : box(b.boundingBox));"
    "    }"
    "    out.push({ text: text, box: box(o.boundingBox), chars: chars });"
    "  }"
    "  return JSON.stringify(out);"
    "}";

// Runs the script and returns its output, or nil. Kills it at the time limit.
static NSData *run_fast(NSString *path, BOOL detail) {
    int fds[2];
    if (pipe(fds) != 0) return nil;
    posix_spawn_file_actions_t acts;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&acts);
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_adddup2(&acts, fds[1], 1);
    posix_spawn_file_actions_addopen(&acts, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&acts, 2, "/dev/null", O_WRONLY, 0);
    char *argv[] = {"osascript", "-l", "JavaScript", "-e", (char *)FAST_SCRIPT.UTF8String, (char *)path.fileSystemRepresentation, detail ? "1" : "0", NULL};
    pid_t pid = 0;
    int bad = posix_spawn(&pid, "/usr/bin/osascript", &acts, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&acts);
    posix_spawnattr_destroy(&attr);
    close(fds[1]);
    if (bad) {
        close(fds[0]);
        return nil;
    }
    fcntl(fds[0], F_SETFL, O_NONBLOCK);
    NSMutableData *out = [NSMutableData data];
    NSTimeInterval end = now() + OTHER_MS / 1000.0;
    BOOL closed = NO;
    while (!closed && now() < end) {
        struct pollfd p = {fds[0], POLLIN, 0};
        if (poll(&p, 1, 200) <= 0) continue;
        char buf[65536];
        ssize_t n;
        while ((n = read(fds[0], buf, sizeof buf)) > 0) [out appendBytes:buf length:n];
        closed = n == 0;
    }
    close(fds[0]);
    if (!closed) kill(pid, SIGKILL);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return closed && WIFEXITED(status) && WEXITSTATUS(status) == 0 ? out : nil;
}

static CGRect rect_of(NSArray<NSNumber *> *v) {
    return v.count == 4 ? CGRectMake(v[0].doubleValue, v[1].doubleValue, v[2].doubleValue, v[3].doubleValue) : CGRectZero;
}

// Gives each line of one band to `add`: the text, its box, and the box of a part of it.
typedef void (^AddLine)(NSString *text, CGRect box, CGRect (^part)(NSRange));

static RunState read_fast(CGImageRef img, NSString *path, BOOL detail, AddLine add) {
    NSString *temp = nil;
    if (img) {
        temp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"bs-ocr-%@.png", NSUUID.UUID.UUIDString]];
        NSData *png = [[[NSBitmapImageRep alloc] initWithCGImage:img] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (![NSFileManager.defaultManager createFileAtPath:temp contents:png attributes:@{NSFilePosixPermissions: @0600}]) return RUN_FAILED;
    }
    NSData *d = run_fast(temp ?: path, detail);
    if (temp) [NSFileManager.defaultManager removeItemAtPath:temp error:nil];
    NSArray<NSDictionary *> *lines = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![lines isKindOfClass:NSArray.class]) return RUN_FAILED;
    for (NSDictionary *l in lines) {
        NSArray<NSArray<NSNumber *> *> *chars = l[@"chars"];
        add(l[@"text"], rect_of(l[@"box"]), ^(NSRange r) {
            CGRect all = CGRectNull;
            for (NSUInteger i = r.location; i < NSMaxRange(r) && i < chars.count; i++) {
                CGRect c = rect_of(chars[i]);
                if (!CGRectIsEmpty(c)) all = CGRectUnion(all, c);
            }
            return all;
        });
    }
    return RUN_OK;
}

static RunState read_accurate(CGImageRef img, BOOL detail, int limit, NSError **error, AddLine add) {
    VNRecognizeTextRequest *r = [VNRecognizeTextRequest new];
    r.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    r.automaticallyDetectsLanguage = YES;
    // Correction can change a key or a password to a word.
    r.usesLanguageCorrection = !detail;
    r.minimumTextHeight = 0;
    RunState state = run_limited(r, img, limit, YES, error);
    if (state != RUN_OK) return state;
    for (VNRecognizedTextObservation *o in r.results) {
        VNRecognizedText *t = [o topCandidates:1].firstObject;
        if (t) add(t.string, o.boundingBox, ^(NSRange part) {
            VNRectangleObservation *b = [t boundingBoxForRange:part error:nil];
            return b ? b.boundingBox : CGRectNull;
        });
    }
    return RUN_OK;
}

// Vision makes a large picture smaller, and then small text in a long scroll capture is lost. So a
// tall picture is read in bands that overlap; the band that holds the centre of a line keeps it.
static RunState read_bands(CGImageRef img, NSString *path, BOOL detail, BOOL fast, NSMutableArray<BSShareLine *> *out, NSError **error) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    const size_t band = MAX((size_t)2400, w * 3 / 2), lap = 240;
    pthread_mutex_lock(&g_lock);
    int limit = g_limit_ms;
    pthread_mutex_unlock(&g_lock);
    for (size_t top = 0; top < h; top += band) {
        size_t y0 = top >= lap ? top - lap : 0, y1 = MIN(top + band + lap, h);
        AddLine add = ^(NSString *text, CGRect box, CGRect (^part)(NSRange)) {
            CGRect p = to_pixels(box, w, y1 - y0, y0);
            CGFloat mid = CGRectGetMidY(p);
            if (!text.length || mid < top || (mid >= top + band && y1 < h)) return;
            BSShareLine *l = [BSShareLine new];
            l.rect = p;
            l.text = text;
            l.spans = detail ? spans_of(text, part, w, y1 - y0, y0, fast) : @"";
            [out addObject:l];
        };
        BOOL whole = y0 == 0 && y1 == h;
        CGImageRef part = whole ? CGImageRetain(img) : CGImageCreateWithImageInRect(img, CGRectMake(0, y0, w, y1 - y0));
        RunState state = fast ? read_fast(whole ? NULL : part, path, detail, add) : read_accurate(part, detail, limit, error, add);
        CGImageRelease(part);
        if (state != RUN_OK) return state;
        if (y1 == h) break;
    }
    return RUN_OK;
}

static NSArray<BSShareLine *> *read_lines(CGImageRef img, NSString *path, BOOL detail, NSString **why) {
    NSMutableArray<BSShareLine *> *out = [NSMutableArray array];
    NSError *error = nil;
    BOOL fast = !accurate_allowed();
    RunState state = read_bands(img, path, detail, fast, out, &error);
    if (state != RUN_OK && !fast) {
        fast = YES;
        [out removeAllObjects];
        state = read_bands(img, path, detail, YES, out, &error);
    }
    pthread_mutex_lock(&g_lock);
    g_last_fast = fast;
    pthread_mutex_unlock(&g_lock);
    if (state == RUN_OK) return out;
    *why = error.localizedDescription ?: @"Text recognition failed";
    return nil;
}

static NSArray<BSShareLine *> *read_codes(CGImageRef img, NSString **why) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    VNDetectBarcodesRequest *r = [VNDetectBarcodesRequest new];
    NSError *error = nil;
    RunState state = run_limited(r, img, OTHER_MS, NO, &error);
    if (state != RUN_OK) {
        *why = state == RUN_LATE ? @"Code recognition did not answer in time" : error.localizedDescription ?: @"Code recognition failed";
        return nil;
    }
    NSMutableArray *out = [NSMutableArray array];
    for (VNBarcodeObservation *o in r.results) {
        if (!o.payloadStringValue.length) continue;
        BSShareLine *l = [BSShareLine new];
        l.rect = to_pixels(o.boundingBox, w, h, 0);
        l.text = o.payloadStringValue;
        l.spans = @"";
        [out addObject:l];
    }
    return out;
}

// kind: 0 text, 1 boxes, 2 boxes with parts, 3 codes.
int bs_share_recognize(const uint8_t *p, size_t n, int kind) {
    @autoreleasepool {
        NSString *path = bs_share_str(p, n);
        if (![NSFileManager.defaultManager isReadableFileAtPath:path]) return bs_share_fail(@"The file is not there");
        static dispatch_queue_t queue;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            queue = dispatch_queue_create("bs.share.ocr", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        });
        dispatch_async(queue, ^{
            @autoreleasepool {
                CGImageRef img = bs_share_load(path);
                if (!img) {
                    bs_share_post(@"ocr.error", [path stringByAppendingString:@"\tCannot read the image"]);
                    return;
                }
                NSString *why = nil;
                NSArray<BSShareLine *> *lines = kind == 3 ? read_codes(img, &why) : read_lines(img, path, kind == 2, &why);
                CGImageRelease(img);
                if (!lines) {
                    bs_share_post(@"ocr.error", [NSString stringWithFormat:@"%@\t%@", path, bs_share_escape(why)]);
                    return;
                }
                NSMutableString *s = [NSMutableString string];
                if (kind == 2 && bs_share_ocr_was_fast()) [s appendString:@"\tquick"];
                for (NSArray<BSShareLine *> *row in reading_order(lines, 0)) {
                    if (kind == 0) {
                        if (s.length) [s appendString:@"\n"];
                        [s appendString:[[row valueForKey:@"text"] componentsJoinedByString:@" "]];
                        continue;
                    }
                    for (BSShareLine *l in row)
                        [s appendFormat:@"\t%.1f,%.1f,%.1f,%.1f%@,%@", l.rect.origin.x, l.rect.origin.y, l.rect.size.width,
                                        l.rect.size.height, l.spans, bs_share_escape(l.text)];
                }
                if (kind == 0) bs_share_post(@"ocr.done", [NSString stringWithFormat:@"%@\t%@", path, bs_share_escape(s)]);
                else bs_share_post(kind == 1 ? @"ocr.boxes" : kind == 2 ? @"ocr.detail" : @"ocr.codes", [path stringByAppendingString:s]);
            }
        });
        return 0;
    }
}
