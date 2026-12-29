// Helpers for the tests of this package. The app does not call them.
#import "bs_share.h"
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <arpa/inet.h>
#import <sys/socket.h>

static int save(CGImageRef img, NSString *path) {
    UTType *type = [path.pathExtension isEqual:@"jpg"] ? UTTypeJPEG : UTTypePNG;
    CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], (__bridge CFStringRef)type.identifier, 1, NULL);
    if (!d) return -1;
    CGImageDestinationAddImage(d, img, NULL);
    BOOL ok = CGImageDestinationFinalize(d);
    CFRelease(d);
    return ok ? 0 : -1;
}

// Draws black text on white. Each line of `spec` is `x,y,size,text`, from the top-left corner.
int bs_share_test_draw(const uint8_t *p, size_t n, int w, int h, const uint8_t *s, size_t sn) {
    @autoreleasepool {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(cs);
        CGContextSetRGBFillColor(c, 1, 1, 1, 1);
        CGContextFillRect(c, CGRectMake(0, 0, w, h));
        CGContextTranslateCTM(c, 0, h);
        CGContextScaleCTM(c, 1, -1);
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
        for (NSString *line in [bs_share_str(s, sn) componentsSeparatedByString:@"\n"]) {
            NSArray<NSString *> *f = [line componentsSeparatedByString:@","];
            if (f.count < 4) continue;
            NSString *text = [[f subarrayWithRange:NSMakeRange(3, f.count - 3)] componentsJoinedByString:@","];
            [text drawAtPoint:NSMakePoint(f[0].doubleValue, f[1].doubleValue)
               withAttributes:@{NSFontAttributeName: [NSFont systemFontOfSize:f[2].doubleValue], NSForegroundColorAttributeName: NSColor.blackColor}];
        }
        [NSGraphicsContext restoreGraphicsState];
        CGImageRef img = CGBitmapContextCreateImage(c);
        CGContextRelease(c);
        int r = save(img, bs_share_str(p, n));
        CGImageRelease(img);
        return r;
    }
}

int bs_share_test_qr(const uint8_t *p, size_t n, const uint8_t *s, size_t sn) {
    @autoreleasepool {
        CIFilter *f = [CIFilter filterWithName:@"CIQRCodeGenerator"];
        [f setValue:[NSData dataWithBytes:s length:sn] forKey:@"inputMessage"];
        CIImage *i = [f.outputImage imageByApplyingTransform:CGAffineTransformMakeScale(10, 10)];
        CGRect r = CGRectInset(i.extent, -40, -40);
        i = [i imageByCompositingOverImage:[[CIImage imageWithColor:CIColor.whiteColor] imageByCroppingToRect:r]];
        CGImageRef img = [[CIContext context] createCGImage:i fromRect:r];
        int out = img ? save(img, bs_share_str(p, n)) : -1;
        CGImageRelease(img);
        return out;
    }
}

// Runs the event loop of this process.
int bs_share_test_pump(int ms) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
        NSEvent *e;
        while ((e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:end inMode:NSDefaultRunLoopMode dequeue:YES])) [NSApp sendEvent:e];
        return 0;
    }
}

// The PNG size, the TIFF size, the text and the file name on a private pasteboard: `w h|w h|text|name`.
int64_t bs_share_test_board(const uint8_t *b, size_t bn, uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (!bn) return -1; // Never the clipboard of the user.
        NSPasteboard *board = [NSPasteboard pasteboardWithName:bs_share_str(b, bn)];
        NSString * (^size)(NSPasteboardType) = ^(NSPasteboardType t) {
            NSData *d = [board dataForType:t];
            NSBitmapImageRep *r = d ? [NSBitmapImageRep imageRepWithData:d] : nil;
            return [NSString stringWithFormat:@"%ld %ld", (long)r.pixelsWide, (long)r.pixelsHigh];
        };
        NSString *url = [board stringForType:NSPasteboardTypeFileURL];
        NSString *s = [NSString stringWithFormat:@"%@|%@|%@|%@", size(NSPasteboardTypePNG), size(NSPasteboardTypeTIFF),
                                                 [board stringForType:NSPasteboardTypeString] ?: @"", url ? [NSURL URLWithString:url].path.lastPathComponent : @""];
        [board releaseGlobally];
        return bs_share_text(s, out, cap);
    }
}

int64_t bs_share_test_listeners(int port, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSMutableArray<NSString *> *found = [NSMutableArray array];
        for (int fd = 0; fd < getdtablesize(); fd++) {
            struct sockaddr_storage a = {0}, peer = {0};
            socklen_t len = sizeof a, n = sizeof peer;
            if (getsockname(fd, (void *)&a, &len) != 0 || getpeername(fd, (void *)&peer, &n) == 0) continue;
            char s[INET6_ADDRSTRLEN] = "";
            struct sockaddr_in *v4 = (void *)&a;
            struct sockaddr_in6 *v6 = (void *)&a;
            if (a.ss_family == AF_INET && ntohs(v4->sin_port) == port) inet_ntop(AF_INET, &v4->sin_addr, s, sizeof s);
            else if (a.ss_family == AF_INET6 && ntohs(v6->sin6_port) == port) inet_ntop(AF_INET6, &v6->sin6_addr, s, sizeof s);
            if (s[0]) [found addObject:@(s)];
        }
        return bs_share_text([found componentsJoinedByString:@" "], out, cap);
    }
}

static NSWindow *panel(int id) {
    NSString *pin = [NSString stringWithFormat:@"bs.pin.%d", id], *quick = [NSString stringWithFormat:@"bs.quick.%d", id];
    for (NSWindow *w in NSApp.windows)
        if ([w.identifier isEqual:pin] || [w.identifier isEqual:quick]) return w;
    return nil;
}

int bs_share_test_click(int id, const uint8_t *a, size_t n) {
    @autoreleasepool {
        for (NSView *v in panel(id).contentView.subviews)
            if ([v isKindOfClass:NSButton.class] && [v.identifier isEqual:bs_share_str(a, n)]) {
                [(NSButton *)v performClick:nil];
                return 0;
            }
        return -1;
    }
}

// Gives events directly to a panel of this process. what: 0 drag from (x,y) by (dx,dy), 1 double-click,
// 2 scroll by dy lines, 3 key with code point dx. Points are from the bottom-left corner of the panel.
int bs_share_test_event(int id, int what, double x, double y, double dx, double dy) {
    @autoreleasepool {
        NSWindow *w = panel(id);
        if (!w) return -1;
        NSEvent * (^mouse)(NSEventType, NSPoint, int) = ^(NSEventType t, NSPoint p, int clicks) {
            return [NSEvent mouseEventWithType:t location:p modifierFlags:0 timestamp:0 windowNumber:w.windowNumber context:nil eventNumber:0 clickCount:clicks pressure:1];
        };
        NSView *v = w.contentView;
        if (what == 0) {
            NSPoint goal = [w convertPointToScreen:NSMakePoint(x + dx, y + dy)];
            [v mouseDown:mouse(NSEventTypeLeftMouseDown, NSMakePoint(x, y), 1)];
            for (int i = 0; i < 3; i++) [v mouseDragged:mouse(NSEventTypeLeftMouseDragged, [w convertPointFromScreen:goal], 1)];
        } else if (what == 1) {
            [v mouseDown:mouse(NSEventTypeLeftMouseDown, NSMakePoint(x, y), 2)];
        } else if (what == 2) {
            CGEventRef e = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, (int)dy);
            [v scrollWheel:[NSEvent eventWithCGEvent:e]];
            CFRelease(e);
        } else {
            unichar c = (unichar)dx;
            NSString *s = [NSString stringWithCharacters:&c length:1];
            [v keyDown:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:w.windowNumber
                                         context:nil characters:s charactersIgnoringModifiers:s isARepeat:NO keyCode:0]];
        }
        return 0;
    }
}

// Draws the panel, without the screen behind it, to a file.
int bs_share_test_snapshot(int id, const uint8_t *p, size_t n) {
    @autoreleasepool {
        NSView *v = panel(id).contentView;
        NSBitmapImageRep *r = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
        if (!r) return -1;
        [v cacheDisplayInRect:v.bounds toBitmapImageRep:r];
        return [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:bs_share_str(p, n) atomically:YES] ? 0 : -1;
    }
}

// `level alpha ignores-clicks visible` of a panel, or nothing.
int64_t bs_share_test_window(int id, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSWindow *w = panel(id);
        if (!w) return 0;
        return bs_share_text([NSString stringWithFormat:@"%ld %.2f %d %d", (long)w.level, w.alphaValue, w.ignoresMouseEvents, w.visible], out, cap);
    }
}
