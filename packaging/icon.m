// Draws the Capillary icon: a droplet inside four viewfinder corners. Usage: icon OUT.iconset
#import <AppKit/AppKit.h>
static void draw(CGContextRef c, CGFloat s) {
    CGContextScaleCTM(c, s / 1024, s / 1024);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGPathRef tile = CGPathCreateWithRoundedRect(CGRectMake(100, 100, 824, 824), 186, 186, NULL);
    CGContextSaveGState(c); CGContextAddPath(c, tile); CGContextClip(c);
    CGFloat bg[] = {0.16, 0.12, 0.15, 1, 0.07, 0.05, 0.08, 1};
    CGGradientRef g = CGGradientCreateWithColorComponents(cs, bg, NULL, 2);
    CGContextDrawLinearGradient(c, g, CGPointMake(512, 924), CGPointMake(512, 100), 0);
    CGContextRestoreGState(c);
    CGContextSetRGBStrokeColor(c, 0.96, 0.92, 0.88, 1);
    CGContextSetLineWidth(c, 40); CGContextSetLineCap(c, kCGLineCapRound); CGContextSetLineJoin(c, kCGLineJoinRound);
    for (int i = 0; i < 4; i++) {
        CGFloat x = (i & 1) ? 752 : 272, y = (i & 2) ? 752 : 272, dx = (i & 1) ? -110 : 110, dy = (i & 2) ? -110 : 110;
        CGContextMoveToPoint(c, x + dx, y); CGContextAddLineToPoint(c, x, y); CGContextAddLineToPoint(c, x, y + dy);
        CGContextStrokePath(c);
    }
    CGMutablePathRef d = CGPathCreateMutable();
    CGPathMoveToPoint(d, NULL, 512, 716);
    CGPathAddCurveToPoint(d, NULL, 560, 620, 640, 540, 640, 448);
    CGPathAddCurveToPoint(d, NULL, 640, 374, 583, 320, 512, 320);
    CGPathAddCurveToPoint(d, NULL, 441, 320, 384, 374, 384, 448);
    CGPathAddCurveToPoint(d, NULL, 384, 540, 464, 620, 512, 716);
    CGContextSaveGState(c); CGContextAddPath(c, d); CGContextClip(c);
    CGFloat red[] = {0.93, 0.25, 0.25, 1, 0.58, 0.05, 0.13, 1};
    CGGradientRef r = CGGradientCreateWithColorComponents(cs, red, NULL, 2);
    CGContextDrawLinearGradient(c, r, CGPointMake(512, 716), CGPointMake(512, 320), 0);
    CGContextRestoreGState(c);
    CGGradientRelease(g); CGGradientRelease(r); CGPathRelease(d); CGPathRelease(tile); CGColorSpaceRelease(cs);
}
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        NSString *dir = @(argv[1]);
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        for (int pt = 16; pt <= 512; pt *= 2) for (int k = 1; k <= 2; k++) {
            int px = pt * k;
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px
                bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
            draw([NSGraphicsContext graphicsContextWithBitmapImageRep:rep].CGContext, px);
            NSString *f = [NSString stringWithFormat:@"%@/icon_%dx%d%@.png", dir, pt, pt, k == 2 ? @"@2x" : @""];
            if (![[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:f atomically:YES]) return 1;
        }
        return 0;
    }
}
