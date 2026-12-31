// Clipboard, share sheet and file drags.
#import "bs_share.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSPasteboard *board_named(const uint8_t *p, size_t n) {
    return n ? [NSPasteboard pasteboardWithName:bs_share_str(p, n)] : NSPasteboard.generalPasteboard;
}

static BOOL is_there(NSString *path) { return [NSFileManager.defaultManager fileExistsAtPath:path]; }

static BOOL is_file(NSString *path) {
    BOOL dir = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&dir] && !dir;
}

int bs_share_put_image(NSString *path, NSPasteboard *board) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
    if (!img) {
        if (src) CFRelease(src);
        return bs_share_fail(@"Cannot read the image");
    }
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    BOOL is_png = [(__bridge NSString *)CGImageSourceGetType(src) isEqual:UTTypePNG.identifier];
    CFRelease(src);

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
    // Keep the size in points, so that a Retina capture is not two times too large when it is pasted.
    double dpi = [props[(id)kCGImagePropertyDPIWidth] doubleValue];
    if (dpi > 72) rep.size = NSMakeSize(CGImageGetWidth(img) * 72 / dpi, CGImageGetHeight(img) * 72 / dpi);
    CGImageRelease(img);
    NSData *png = is_png ? [NSData dataWithContentsOfURL:url] : [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    NSData *tiff = [rep TIFFRepresentationUsingCompression:NSTIFFCompressionLZW factor:0];
    if (!png || !tiff) return bs_share_fail(@"Cannot convert the image");

    NSPasteboardItem *item = [NSPasteboardItem new];
    [item setData:png forType:NSPasteboardTypePNG];
    [item setData:tiff forType:NSPasteboardTypeTIFF];
    [item setString:url.absoluteString forType:NSPasteboardTypeFileURL];
    [board clearContents];
    return [board writeObjects:@[item]] ? 0 : bs_share_fail(@"The clipboard refused the image");
}

int bs_share_put_file(NSString *path, NSPasteboard *board) {
    if (!is_file(path)) return bs_share_fail(@"The file is not there");
    [board clearContents];
    return [board writeObjects:@[[NSURL fileURLWithPath:path]]] ? 0 : bs_share_fail(@"The clipboard refused the file");
}

int bs_share_copy_image(const uint8_t *p, size_t n, const uint8_t *b, size_t bn) {
    @autoreleasepool { return bs_share_put_image(bs_share_str(p, n), board_named(b, bn)); }
}

int bs_share_copy_file(const uint8_t *p, size_t n, const uint8_t *b, size_t bn) {
    @autoreleasepool { return bs_share_put_file(bs_share_str(p, n), board_named(b, bn)); }
}

int bs_share_copy_text(const uint8_t *p, size_t n, const uint8_t *b, size_t bn) {
    @autoreleasepool {
        NSPasteboard *board = board_named(b, bn);
        [board clearContents];
        return [board setString:bs_share_str(p, n) forType:NSPasteboardTypeString] ? 0 : bs_share_fail(@"The clipboard refused the text");
    }
}

// Share sheet

@interface BSShareSheet : NSObject <NSSharingServicePickerDelegate>
@property(strong) NSSharingServicePicker *picker;
@property(copy) NSString *path;
@end

static BSShareSheet *g_sheet;

@implementation BSShareSheet
- (void)sharingServicePicker:(NSSharingServicePicker *)picker didChooseSharingService:(NSSharingService *)service {
    if (service) bs_share_post(@"share.done", [NSString stringWithFormat:@"%@\t%@", self.path, bs_share_escape(service.title)]);
    else bs_share_post(@"share.cancel", self.path);
    if (g_sheet == self) {
        // The picker still uses its delegate during this call.
        dispatch_async(dispatch_get_main_queue(), ^{ if (g_sheet == self) g_sheet = nil; });
    }
}
@end

static NSView *status_view(void) {
    for (NSWindow *w in NSApp.windows)
        if ([w.className isEqual:@"NSStatusBarWindow"] && w.contentView) return w.contentView;
    return nil;
}

int bs_share_sheet(const uint8_t *p, size_t n, int status_item, double x, double y, double w, double h) {
    @autoreleasepool {
        if (bs_share_ui_ready() < 0) return -1;
        NSString *path = bs_share_str(p, n);
        if (!is_file(path)) return bs_share_fail(@"The file is not there");
        NSView *view = status_item ? status_view() : (NSApp.keyWindow ?: NSApp.mainWindow).contentView;
        if (!view) return bs_share_fail(status_item ? @"There is no menu bar item" : @"There is no key window");
        NSRect r = view.bounds;
        if (!status_item) r = NSMakeRect(x, view.isFlipped ? y : NSHeight(view.bounds) - y - h, MAX(w, 1), MAX(h, 1));
        BSShareSheet *s = [BSShareSheet new];
        s.path = path;
        s.picker = [[NSSharingServicePicker alloc] initWithItems:@[[NSURL fileURLWithPath:path]]];
        s.picker.delegate = s;
        g_sheet = s;
        [s.picker showRelativeToRect:r ofView:view preferredEdge:NSRectEdgeMinY];
        return 0;
    }
}

// Drag

static NSMutableSet *g_drags;

@implementation BSShareFileDrag {
    void (^_done)(BOOL);
}

+ (BOOL)startFrom:(NSView *)view event:(NSEvent *)event path:(NSString *)path image:(NSImage *)image
             done:(void (^)(BOOL))done {
    if (!is_there(path)) return NO;
    BSShareFileDrag *d = [BSShareFileDrag new];
    d->_done = [done copy];
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:[NSURL fileURLWithPath:path]];
    NSSize s = image.size;
    CGFloat k = MIN(1, 160 / MAX(MAX(s.width, s.height), 1));
    s = NSMakeSize(MAX(s.width * k, 16), MAX(s.height * k, 16));
    NSPoint at = [view convertPoint:event.locationInWindow fromView:nil];
    [item setDraggingFrame:NSMakeRect(at.x - s.width / 2, at.y - s.height / 2, s.width, s.height) contents:image];
    if (!g_drags) g_drags = [NSMutableSet set];
    [g_drags addObject:d];
    NSDraggingSession *session = [view beginDraggingSessionWithItems:@[item] event:event source:d];
    session.animatesToStartingPositionsOnCancelOrFail = YES;
    return YES;
}

- (NSDragOperation)draggingSession:(NSDraggingSession *)s sourceOperationMaskForDraggingContext:(NSDraggingContext)c {
    // Never "move": the capture must stay in the history.
    return c == NSDraggingContextOutsideApplication ? NSDragOperationCopy : NSDragOperationNone;
}

- (void)draggingSession:(NSDraggingSession *)s endedAtPoint:(NSPoint)p operation:(NSDragOperation)op {
    if (_done) _done(op != NSDragOperationNone);
    dispatch_async(dispatch_get_main_queue(), ^{ [g_drags removeObject:self]; });
}
@end

int bs_share_begin_drag(const uint8_t *p, size_t n, int64_t number) {
    @autoreleasepool {
        if (bs_share_ui_ready() < 0) return -1;
        NSString *path = bs_share_str(p, n);
        if (!is_there(path)) return bs_share_fail(@"The file is not there");
        if (!(NSEvent.pressedMouseButtons & 1)) return bs_share_fail(@"The left mouse button is not down");
        if (number == 0) number = [NSWindow windowNumberAtPoint:NSEvent.mouseLocation belowWindowWithWindowNumber:0];
        NSWindow *win = [NSApp windowWithWindowNumber:number];
        if (!win.contentView) return bs_share_fail(@"There is no such window");
        NSEvent *e = NSApp.currentEvent;
        BOOL usable = e.window == win && (e.type == NSEventTypeLeftMouseDown || e.type == NSEventTypeLeftMouseDragged);
        if (!usable) {
            e = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged
                                   location:[win convertPointFromScreen:NSEvent.mouseLocation]
                              modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                               windowNumber:win.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
        }
        CGImageRef thumb = bs_share_thumb(path, 320);
        NSImage *image = thumb ? [[NSImage alloc] initWithCGImage:thumb size:NSZeroSize] : [NSWorkspace.sharedWorkspace iconForFile:path];
        CGImageRelease(thumb);
        BOOL ok = [BSShareFileDrag startFrom:win.contentView event:e path:path image:image done:^(BOOL copied) {
            bs_share_post(@"drag.done", [NSString stringWithFormat:@"%@\t%@", path, copied ? @"copied" : @"cancelled"]);
        }];
        return ok ? 0 : bs_share_fail(@"The drag did not start");
    }
}

int bs_share_archive(const uint8_t *p, size_t n, const uint8_t *o, size_t on) {
    @autoreleasepool {
        NSURL *folder = [NSURL fileURLWithPath:bs_share_str(p, n)];
        NSURL *out = [NSURL fileURLWithPath:bs_share_str(o, on)];
        NSError *error = nil;
        __block BOOL ok = NO;
        [[NSFileCoordinator new] coordinateReadingItemAtURL:folder options:NSFileCoordinatorReadingForUploading error:&error byAccessor:^(NSURL *zip) {
            [NSFileManager.defaultManager removeItemAtURL:out error:nil];
            ok = [NSFileManager.defaultManager copyItemAtURL:zip toURL:out error:nil];
        }];
        return ok ? 0 : bs_share_fail(@"The zip file was not made");
    }
}
