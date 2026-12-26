// Draws the app icon. Usage: icon OUT.png (1024 x 1024)
#import <AppKit/AppKit.h>

static NSColor *RGB(int hex, CGFloat alpha) {
    return [NSColor colorWithSRGBRed:(hex >> 16 & 255) / 255.0 green:(hex >> 8 & 255) / 255.0 blue:(hex & 255) / 255.0 alpha:alpha];
}

static NSBezierPath *Rounded(CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r) {
    return [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x, y, w, h) xRadius:r yRadius:r];
}

static void Shadow(CGFloat alpha, CGFloat blur, CGFloat drop) {
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [NSColor colorWithWhite:0 alpha:alpha];
    shadow.shadowBlurRadius = blur;
    shadow.shadowOffset = NSMakeSize(0, -drop);
    [shadow set];
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    @autoreleasepool {
        NSBitmapImageRep *image = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                          pixelsWide:1024
                                                                          pixelsHigh:1024
                                                                       bitsPerSample:8
                                                                     samplesPerPixel:4
                                                                            hasAlpha:YES
                                                                            isPlanar:NO
                                                                      colorSpaceName:NSCalibratedRGBColorSpace
                                                                         bytesPerRow:0
                                                                        bitsPerPixel:0];
        image = [image bitmapImageRepByRetaggingWithColorSpace:NSColorSpace.sRGBColorSpace];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:image];

        // Apple's icon grid: an 824 pt tile inside 1024.
        NSBezierPath *tile = Rounded(100, 100, 824, 824, 186);
        [NSGraphicsContext saveGraphicsState];
        Shadow(0.35, 28, 12);
        [RGB(0x1B1430, 1) setFill];
        [tile fill];
        [NSGraphicsContext restoreGraphicsState];
        [NSGraphicsContext saveGraphicsState];
        [tile addClip];
        [[[NSGradient alloc] initWithColorsAndLocations:RGB(0x2B1360, 1), 0.0, RGB(0x8A349C, 1), 0.42, RGB(0xF0527A, 1), 0.74,
                                                        RGB(0xFFAA68, 1), 1.0, nil] drawInRect:NSMakeRect(100, 100, 824, 824) angle:-52];

        // Two lines of code, and a third one under glass.
        NSColor *ink = [NSColor colorWithWhite:1 alpha:0.92];
        [ink setFill];
        [Rounded(290, 660, 270, 46, 23) fill];
        [Rounded(596, 660, 138, 46, 23) fill];
        [Rounded(290, 318, 196, 46, 23) fill];
        [Rounded(522, 318, 104, 46, 23) fill];
        [NSGraphicsContext saveGraphicsState];
        Shadow(0.32, 36, 16);
        [[NSColor colorWithWhite:1 alpha:0.30] setFill];
        NSBezierPath *glass = Rounded(236, 424, 552, 176, 52);
        [glass fill];
        [NSGraphicsContext restoreGraphicsState];
        [NSGraphicsContext saveGraphicsState];
        [glass addClip];
        // Soft blobs, as text looks through frosted glass.
        for (int i = 0; i < 6; i++) {
            NSGradient *blob = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithWhite:1 alpha:0.62]
                                                             endingColor:[NSColor colorWithWhite:1 alpha:0]];
            const CGFloat x = 322 + i * 76;
            [blob drawFromCenter:NSMakePoint(x, 512) radius:0 toCenter:NSMakePoint(x, 512) radius:i % 2 ? 50 : 62 options:0];
        }
        [NSGraphicsContext restoreGraphicsState];
        [[NSColor colorWithWhite:1 alpha:0.7] setStroke];
        glass.lineWidth = 5;
        [glass stroke];

        // Viewfinder corners.
        NSBezierPath *corners = [NSBezierPath bezierPath];
        const CGFloat low = 190, high = 834, arm = 104, bend = 54;
        const CGFloat ends[4][4] = {{low, low, 1, 1}, {high, low, -1, 1}, {low, high, 1, -1}, {high, high, -1, -1}};
        for (int i = 0; i < 4; i++) {
            const CGFloat x = ends[i][0], y = ends[i][1], dx = ends[i][2], dy = ends[i][3];
            [corners moveToPoint:NSMakePoint(x + dx * arm, y)];
            [corners lineToPoint:NSMakePoint(x + dx * bend, y)];
            [corners curveToPoint:NSMakePoint(x, y + dy * bend)
                    controlPoint1:NSMakePoint(x + dx * bend * 0.45, y)
                    controlPoint2:NSMakePoint(x, y + dy * bend * 0.45)];
            [corners lineToPoint:NSMakePoint(x, y + dy * arm)];
        }
        corners.lineWidth = 30;
        corners.lineCapStyle = NSLineCapStyleRound;
        [ink setStroke];
        [corners stroke];
        [NSGraphicsContext restoreGraphicsState];
        [NSGraphicsContext.currentContext flushGraphics];
        NSData *png = [image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        return [png writeToFile:@(argv[1]) atomically:YES] ? 0 : 1;
    }
}
