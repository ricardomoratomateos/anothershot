// The overlay where the user picks what to capture. It shows up over the live screen at once, and the
// frozen picture slides under it when it is ready.
#import <Carbon/Carbon.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>

#import "anothershot_shared.h"

static const CGFloat BSMinSelection = 4.0;
static const CGFloat BSMinWindowSide = 8.0;
// A full picture holds up the window server, so the overlay goes first by one frame.
static const NSTimeInterval BSStillDelay = 0.012;
static const NSTimeInterval BSStillTimeout = 1.0;  // a nicety: never keep the user waiting
static const int BSLoupeCells = 15;                // odd, so that one pixel is in the middle
static const CGFloat BSLoupeCell = 9;
static const CGFloat BSLoupeCaption = 24;

static NSRect BSLastArea;  // AppKit global coordinates

// AppKit global (bottom-left of the primary display) to CoreGraphics global (top-left of it).
// The primary display's height is the only one involved, whatever display the rect is on.
static BsRect BSToCoreGraphics(NSRect rect, CGFloat primaryHeight) {
    return (BsRect){rect.origin.x, primaryHeight - NSMaxY(rect), rect.size.width, rect.size.height};
}

static NSDictionary *BSWords(CGFloat size) {
    return @{
        NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightMedium],
        NSForegroundColorAttributeName : NSColor.whiteColor,
    };
}

#pragma mark - Frozen screen

// One filter per display, made ahead: asking macOS what is on screen takes longer than the picture.
static NSMutableDictionary<NSNumber *, SCContentFilter *> *BSFilters = nil;

static BOOL BSHasFilters(void) {
    for (NSScreen *screen in NSScreen.screens) {
        if (!BSFilters[@(BSDisplayOf(screen))]) return NO;
    }
    return BSFilters.count > 0;
}

// A display as it was. It stays in the memory that the window server filled: nothing is copied but
// the parts that are cut out.
@interface BSStill : NSObject
@property(nonatomic, readonly) CVPixelBufferRef pixels;
@property(nonatomic, readonly) CGSize size;
@end

@implementation BSStill
- (instancetype)initWithSample:(CMSampleBufferRef)sample {
    CVPixelBufferRef pixels = sample ? CMSampleBufferGetImageBuffer(sample) : NULL;
    if (!pixels || !CVPixelBufferGetIOSurface(pixels) || CVPixelBufferGetPixelFormatType(pixels) != kCVPixelFormatType_32BGRA) return nil;
    if ((self = [super init])) {
        _pixels = CVPixelBufferRetain(pixels);
        _size = CGSizeMake(CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels));
    }
    return self;
}
- (void)dealloc {
    CVPixelBufferRelease(_pixels);
}
// Whole pixels, from the top left. NULL when nothing of it is inside.
- (CGImageRef)cut:(CGRect)wanted CF_RETURNS_RETAINED {
    const CGRect area = CGRectIntersection(CGRectIntegral(wanted), (CGRect){CGPointZero, self.size});
    if (CGRectIsEmpty(area)) return NULL;
    CVPixelBufferLockBaseAddress(self.pixels, kCVPixelBufferLock_ReadOnly);
    const size_t stride = CVPixelBufferGetBytesPerRow(self.pixels);
    uint8_t *first = (uint8_t *)CVPixelBufferGetBaseAddress(self.pixels) + (size_t)area.origin.y * stride + (size_t)area.origin.x * 4;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(first, (size_t)area.size.width, (size_t)area.size.height, 8, stride, space,
                                                 (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    CGImageRef borrowed = context ? CGBitmapContextCreateImage(context) : NULL;
    CGContextRelease(context);
    // An image of its own: the one above can share memory that is about to change hands.
    CGImageRef image = NULL;
    if (borrowed) {
        CGContextRef copy = CGBitmapContextCreate(NULL, CGImageGetWidth(borrowed), CGImageGetHeight(borrowed), 8, 0,
                                                  CGImageGetColorSpace(borrowed), (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
        if (copy) CGContextDrawImage(copy, CGRectMake(0, 0, area.size.width, area.size.height), borrowed);
        image = copy ? CGBitmapContextCreateImage(copy) : NULL;
        CGContextRelease(copy);
        CGImageRelease(borrowed);
    }
    CVPixelBufferUnlockBaseAddress(self.pixels, kCVPixelBufferLock_ReadOnly);
    return image;
}
- (NSString *)hexAt:(CGPoint)pixel {
    if (!CGRectContainsPoint((CGRect){CGPointZero, self.size}, pixel)) return nil;
    CVPixelBufferLockBaseAddress(self.pixels, kCVPixelBufferLock_ReadOnly);
    const uint8_t *bgra = (const uint8_t *)CVPixelBufferGetBaseAddress(self.pixels) +
                          (size_t)pixel.y * CVPixelBufferGetBytesPerRow(self.pixels) + (size_t)pixel.x * 4;
    NSString *hex = [NSString stringWithFormat:@"#%02X%02X%02X", bgra[2], bgra[1], bgra[0]];
    CVPixelBufferUnlockBaseAddress(self.pixels, kCVPixelBufferLock_ReadOnly);
    return hex;
}
@end

static void BSTakeStill(NSScreen *screen, void (^finish)(BSStill *still)) {
    SCContentFilter *filter = BSFilters[@(BSDisplayOf(screen))];
    [SCScreenshotManager captureSampleBufferWithFilter:filter
                                         configuration:BSStillConfiguration(filter)
                                     completionHandler:^(CMSampleBufferRef sample, NSError *error) {
                                       BSStill *still = [[BSStill alloc] initWithSample:sample];
                                       if (!still) NSLog(@"anothershot: still: %@", error.localizedDescription);
                                       dispatch_async(dispatch_get_main_queue(), ^{
                                         finish(still);
                                         BSWake();
                                       });
                                     }];
}

#pragma mark - Selection

@class BSOverlayView;

@interface BSSelection : NSObject
@property(nonatomic) NSPoint anchor;
@property(nonatomic) NSRect rect;  // AppKit global coordinates
@property(nonatomic) BOOL dragging;
@property(nonatomic) BOOL done;
@property(nonatomic) BOOL accepted;
@property(nonatomic) BOOL picksWindow;
@property(nonatomic) BOOL switches;      // Space changes between an area and a window
@property(nonatomic) BOOL records;       // for a video: a whole display is a target of its own
@property(nonatomic) BOOL pickedScreen;
@property(nonatomic) BOOL freezes;       // the overlay shows the screen as it was
@property(nonatomic) uint32_t windowID;  // window under the pointer, 0 = none
@property(nonatomic) uint64_t picture;    // handle of the area as it was, 0 = none
@property(nonatomic) CGFloat primaryHeight;
@property(nonatomic, strong) NSMutableArray<BSOverlayView *> *views;
- (void)cancel;
- (void)redraw;
@end

// The frontmost normal window under `point` (CoreGraphics space). `windows` is ordered front to back,
// as CGWindowListCopyWindowInfo returns it.
static uint32_t BSWindowAt(NSArray<NSDictionary *> *windows, CGPoint point, pid_t ownPid, CGRect *bounds) {
    for (NSDictionary *info in windows) {
        NSNumber *layer = info[(__bridge NSString *)kCGWindowLayer];
        NSNumber *owner = info[(__bridge NSString *)kCGWindowOwnerPID];
        NSNumber *alpha = info[(__bridge NSString *)kCGWindowAlpha];
        NSDictionary *frame = info[(__bridge NSString *)kCGWindowBounds];
        CGRect rect;
        if (!layer || layer.intValue != 0 || owner.intValue == ownPid || (alpha && alpha.doubleValue <= 0)) continue;
        if (!frame || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)frame, &rect)) continue;
        if (rect.size.width < BSMinWindowSide || rect.size.height < BSMinWindowSide) continue;
        if (!CGRectContainsPoint(rect, point)) continue;
        *bounds = rect;
        return [info[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
    }
    return 0;
}

static void BSHighlightWindow(BSSelection *selection, NSPoint mouse) {
    NSArray<NSDictionary *> *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    CGRect bounds = CGRectZero;
    selection.windowID = BSWindowAt(windows, CGPointMake(mouse.x, selection.primaryHeight - mouse.y),
                                    NSProcessInfo.processInfo.processIdentifier, &bounds);
    // The flip between the two coordinate spaces is its own inverse.
    const BsRect flipped = BSToCoreGraphics(bounds, selection.primaryHeight);
    selection.rect = selection.windowID ? NSMakeRect(flipped.x, flipped.y, flipped.w, flipped.h) : NSZeroRect;
    [selection redraw];
}

#pragma mark - Views

// Words on a dark rounded label. Clicks go through to the overlay.
@interface BSLabel : NSView
@property(nonatomic, copy) NSString *text;
@property(nonatomic) CGFloat fontSize, radius;
@property(nonatomic) NSSize padding;
@end

@implementation BSLabel
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}
- (void)show:(NSString *)text {
    if ([text isEqualToString:self.text]) return;
    self.text = text;
    const NSSize size = [text sizeWithAttributes:BSWords(self.fontSize)];
    [self setFrameSize:NSMakeSize(ceil(size.width) + self.padding.width * 2, ceil(size.height) + self.padding.height * 2)];
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[NSColor colorWithSRGBRed:0.07 green:0.07 blue:0.09 alpha:0.9] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:self.radius yRadius:self.radius] fill];
    [self.text drawAtPoint:NSMakePoint(self.padding.width, self.padding.height) withAttributes:BSWords(self.fontSize)];
}
@end

// The pixels around the pointer, enlarged, and the color of the one in the middle.
@interface BSLoupe : NSView
@property(nonatomic, strong) BSStill *still;
@property(nonatomic) CGPoint pixel;  // from the top left
@end

@implementation BSLoupe
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}
- (NSString *)hex {
    return [self.still hexAt:self.pixel];
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSString *hex = self.hex;
    if (!hex) return;
    const NSRect box = self.bounds;
    [NSGraphicsContext saveGraphicsState];
    NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(box, 0.5, 0.5) xRadius:12 yRadius:12];
    [frame addClip];
    [[NSColor colorWithWhite:0.1 alpha:1] setFill];
    NSRectFill(box);
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSetInterpolationQuality(context, kCGInterpolationNone);
    // Cells that fall outside the display stay dark.
    const int half = BSLoupeCells / 2;
    const CGRect wanted = CGRectMake(self.pixel.x - half, self.pixel.y - half, BSLoupeCells, BSLoupeCells);
    const CGRect inside = CGRectIntersection(wanted, (CGRect){CGPointZero, self.still.size});
    CGImageRef near = [self.still cut:inside];
    if (near) {
        const CGFloat top = NSMaxY(box) - (inside.origin.y - wanted.origin.y) * BSLoupeCell;
        CGContextDrawImage(context, CGRectMake((inside.origin.x - wanted.origin.x) * BSLoupeCell,
                                               top - inside.size.height * BSLoupeCell, inside.size.width * BSLoupeCell,
                                               inside.size.height * BSLoupeCell), near);
        CGImageRelease(near);
    }
    const NSRect middle = NSMakeRect(half * BSLoupeCell, NSMaxY(box) - (half + 1) * BSLoupeCell, BSLoupeCell, BSLoupeCell);
    [NSColor.blackColor setFill];
    NSFrameRectWithWidth(NSInsetRect(middle, -2, -2), 1);
    [NSColor.whiteColor setFill];
    NSFrameRectWithWidth(NSInsetRect(middle, -1, -1), 1);
    NSMutableAttributedString *caption = [[NSMutableAttributedString alloc] initWithString:hex attributes:BSWords(12)];
    NSMutableDictionary *quiet = BSWords(11).mutableCopy;
    quiet[NSForegroundColorAttributeName] = [NSColor colorWithWhite:1 alpha:0.5];
    [caption appendAttributedString:[[NSAttributedString alloc] initWithString:@"  C copy" attributes:quiet]];
    const NSSize size = caption.size;
    [caption drawAtPoint:NSMakePoint(NSMidX(box) - size.width / 2, (BSLoupeCaption - size.height) / 2)];
    [NSGraphicsContext restoreGraphicsState];
    [[NSColor colorWithWhite:1 alpha:0.6] setStroke];
    [frame stroke];
}
@end

// What to pick, at the bottom of the display. Every button has a key too.
@interface BSModeBar : NSView
@property(nonatomic, strong) BSPill *areaMode, *windowMode, *screenMode, *last, *close;
- (void)pickWindow:(BOOL)window offersLast:(BOOL)offersLast;
@end

@implementation BSModeBar {
    BOOL _built, _picksWindow, _offersLast;
}
- (instancetype)initWithTarget:(id)target {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.wantsLayer = YES;
    self.layer.backgroundColor = [NSColor colorWithSRGBRed:0.09 green:0.09 blue:0.11 alpha:0.96].CGColor;
    self.layer.cornerRadius = 22;
    self.layer.borderWidth = 1;
    self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
    _areaMode = BSMakePill(@"Area", nil, BSPillPlain, target, @selector(pickAreaMode:));
    _windowMode = BSMakePill(@"Window", nil, BSPillPlain, target, @selector(pickWindowMode:));
    _screenMode = BSMakePill(@"Screen  ↩", @"display", BSPillPlain, target, @selector(pickScreen:));
    _last = BSMakePill(@"Last area  R", @"arrow.counterclockwise", BSPillPlain, target, @selector(pickLastArea));
    _close = BSRoundPill(@"xmark", @"Cancel (esc)", BSPillPlain, target, @selector(cancelOperation:));
    for (BSPill *pill in @[ _areaMode, _windowMode, _screenMode, _last, _close ]) {
        pill.refusesFirstResponder = YES;
        [self addSubview:pill];
    }
    return self;
}
- (void)pickWindow:(BOOL)window offersLast:(BOOL)offersLast {
    if (_built && window == _picksWindow && offersLast == _offersLast) return;
    _built = YES;
    _picksWindow = window;
    _offersLast = offersLast;
    [self.areaMode showTitle:window ? @"Area  space" : @"Area" symbol:@"rectangle.dashed" style:window ? BSPillPlain : BSPillOn];
    [self.windowMode showTitle:window ? @"Window" : @"Window  space" symbol:@"macwindow" style:window ? BSPillOn : BSPillPlain];
    self.last.hidden = !offersLast;
    CGFloat x = 7;
    for (BSPill *pill in @[ self.areaMode, self.windowMode, self.screenMode, self.last, self.close ]) {
        if (pill.hidden) continue;
        pill.frame = (NSRect){NSMakePoint(x, 7), pill.intrinsicContentSize};
        x = NSMaxX(pill.frame) + 6;
    }
    [self setFrameSize:NSMakeSize(x + 1, 44)];
}
// Clicks between the buttons do not start an area.
- (void)mouseDown:(NSEvent *)event {
    (void)event;
}
@end

// Covers one display. Everything that follows the pointer is a layer or a small view, so that a
// mouse move never repaints the whole screen.
@interface BSOverlayView : NSView
@property(nonatomic, weak) BSSelection *selection;
@property(nonatomic) NSPoint screenOrigin;
@property(nonatomic, strong) BSStill *still;  // the display when the overlay opened, or nil
// Plain colors, which cost no memory: above, below, left and right of the selection.
@property(nonatomic, copy) NSArray<CALayer *> *shades;
@property(nonatomic, strong) CALayer *edge;
@property(nonatomic, strong) BSLabel *measure;
@property(nonatomic, strong) BSModeBar *modes;
@property(nonatomic, strong) BSLoupe *loupe;
- (void)refresh;
@end

@implementation BSSelection
- (instancetype)init {
    if ((self = [super init])) _views = [NSMutableArray array];
    return self;
}
- (void)cancel {
    self.done = YES;
    BSWake();
}
- (void)redraw {
    for (BSOverlayView *view in self.views) [view refresh];
}
@end

@implementation BSOverlayView
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    self.layer.contentsGravity = kCAGravityResize;
    _shades = @[ [CALayer layer], [CALayer layer], [CALayer layer], [CALayer layer] ];
    for (CALayer *shade in _shades) {
        shade.backgroundColor = [NSColor colorWithWhite:0 alpha:0.35].CGColor;
        [self.layer addSublayer:shade];
    }
    _edge = [CALayer layer];
    _edge.borderColor = NSColor.whiteColor.CGColor;
    [self.layer addSublayer:_edge];
    _measure = [[BSLabel alloc] initWithFrame:NSZeroRect];
    _measure.fontSize = 11;
    _measure.radius = 4;
    _measure.padding = NSMakeSize(6, 3);
    _modes = [[BSModeBar alloc] initWithTarget:self];
    _loupe = [[BSLoupe alloc] initWithFrame:NSMakeRect(0, 0, BSLoupeCells * BSLoupeCell, BSLoupeCells * BSLoupeCell + BSLoupeCaption)];
    for (NSView *view in @[ _measure, _modes, _loupe ]) {
        view.hidden = YES;
        [self addSubview:view];
    }
    return self;
}
- (void)freeze:(BSStill *)still {
    self.still = still;
    self.loupe.still = still;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.contents = still ? (__bridge id)CVPixelBufferGetIOSurface(still.pixels) : nil;
    [CATransaction commit];
    [self refresh];
}
- (NSPoint)pointerInView {
    const NSPoint mouse = NSEvent.mouseLocation;
    return NSMakePoint(mouse.x - self.screenOrigin.x, mouse.y - self.screenOrigin.y);
}
- (void)refresh {
    BSSelection *selection = self.selection;
    const NSRect local = NSOffsetRect(selection.rect, -self.screenOrigin.x, -self.screenOrigin.y);
    const BOOL shown = !NSIsEmptyRect(selection.rect) && NSIntersectsRect(local, self.bounds);
    const BOOL window = selection.picksWindow;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    const NSRect all = self.bounds;
    const NSRect hole = shown ? NSIntersectionRect(local, all) : NSMakeRect(0, 0, 0, 0);
    self.shades[0].frame = NSMakeRect(0, NSMaxY(hole), all.size.width, all.size.height - NSMaxY(hole));
    self.shades[1].frame = NSMakeRect(0, 0, all.size.width, NSMinY(hole));
    self.shades[2].frame = NSMakeRect(0, NSMinY(hole), NSMinX(hole), hole.size.height);
    self.shades[3].frame = NSMakeRect(NSMaxX(hole), NSMinY(hole), all.size.width - NSMaxX(hole), hole.size.height);

    // The border sits just outside an area, so it is not part of what is captured.
    self.edge.hidden = !shown;
    self.edge.frame = window ? local : NSInsetRect(local, -1, -1);
    self.edge.borderWidth = window ? 2 : 1;
    self.edge.backgroundColor = window ? [NSColor.controlAccentColor colorWithAlphaComponent:0.18].CGColor : NULL;

    self.measure.hidden = !shown;
    if (shown) {
        [self.measure show:[NSString stringWithFormat:@"%.0f × %.0f", selection.rect.size.width, selection.rect.size.height]];
        const NSSize size = self.measure.frame.size;
        CGFloat y = NSMinY(local) - size.height - 6;
        if (y < 0) y = NSMinY(local) + 6;
        [self.measure setFrameOrigin:NSMakePoint(floor(MAX(4, MIN(NSMaxX(local) - size.width, NSMaxX(self.bounds) - size.width - 4))), floor(y))];
    }
    [self refreshModes];
    [self refreshLoupe];
    [CATransaction commit];
}
- (void)refreshModes {
    BSSelection *selection = self.selection;
    // Without a selection the overlay is only getting ready, and draws the buttons ahead.
    self.modes.hidden = selection && (!selection.switches || selection.dragging);
    if (self.modes.hidden) return;
    [self.modes pickWindow:selection.picksWindow offersLast:!NSIsEmptyRect(BSLastArea)];
    [self.modes setFrameOrigin:NSMakePoint(floor(NSMidX(self.bounds) - self.modes.frame.size.width / 2), 96)];
}
- (BOOL)pointsAtModes {
    return !self.modes.hidden && NSPointInRect(self.pointerInView, self.modes.frame);
}
- (void)refreshLoupe {
    const NSPoint at = self.pointerInView;
    self.loupe.hidden = !self.still || self.selection.picksWindow || !NSPointInRect(at, self.bounds) || self.pointsAtModes;
    if (self.loupe.hidden) return;
    const CGFloat scale = self.still.size.width / self.bounds.size.width;
    self.loupe.pixel = CGPointMake(floor(at.x * scale), floor((self.bounds.size.height - at.y) * scale));
    self.loupe.needsDisplay = YES;
    const CGFloat away = 22;
    const NSSize size = self.loupe.frame.size;
    NSPoint corner = NSMakePoint(at.x + away, at.y - away - size.height);
    if (corner.x + size.width > self.bounds.size.width) corner.x -= size.width + away * 2;
    if (corner.y < 0) corner.y += size.height + away * 2;
    [self.loupe setFrameOrigin:corner];
}

- (BOOL)acceptsFirstResponder {
    return YES;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}
- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.crosshairCursor];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *area in self.trackingAreas.copy) [self removeTrackingArea:area];
    const NSTrackingAreaOptions options =
        NSTrackingActiveAlways | NSTrackingCursorUpdate | NSTrackingMouseMoved | NSTrackingInVisibleRect;
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:options owner:self userInfo:nil]];
}
- (void)cursorUpdate:(NSEvent *)event {
    (void)event;
    [self showCursor];
}
- (void)showCursor {
    [self.pointsAtModes ? NSCursor.arrowCursor : NSCursor.crosshairCursor set];
}
- (void)mouseMoved:(NSEvent *)event {
    [self showCursor];
    if (self.selection.picksWindow) {
        if (self.pointsAtModes) return;
        BSHighlightWindow(self.selection, [self globalPoint:event]);
    } else {
        for (BSOverlayView *view in self.selection.views) [view refreshLoupe];
    }
}
- (NSPoint)globalPoint:(NSEvent *)event {
    return [self.window convertPointToScreen:event.locationInWindow];
}
- (void)mouseDown:(NSEvent *)event {
    [self.window makeKeyWindow];
    BSSelection *selection = self.selection;
    if (selection.picksWindow) {
        BSHighlightWindow(selection, [self globalPoint:event]);
        selection.dragging = YES;
        return;
    }
    selection.anchor = [self globalPoint:event];
    selection.rect = NSZeroRect;
    selection.dragging = YES;
    [selection redraw];
}
- (void)stretchTo:(NSPoint)b {
    BSSelection *selection = self.selection;
    const NSPoint a = selection.anchor;
    const NSRect raw = NSMakeRect(MIN(a.x, b.x), MIN(a.y, b.y), fabs(a.x - b.x), fabs(a.y - b.y));
    selection.rect = NSIntegralRect(raw);
    // NSIntegralRect turns an empty rect into zero, but a thin one into 1 pt.
    [selection redraw];
}
- (void)mouseDragged:(NSEvent *)event {
    if (self.selection.picksWindow) {
        BSHighlightWindow(self.selection, [self globalPoint:event]);
    } else if (self.selection.dragging) {
        [self stretchTo:[self globalPoint:event]];
    }
}
- (void)mouseUp:(NSEvent *)event {
    BSSelection *selection = self.selection;
    if (!selection.dragging) return;
    selection.dragging = NO;
    if (selection.picksWindow) {
        BSHighlightWindow(selection, [self globalPoint:event]);
        // A click on the desktop, the Dock or the menu bar picks nothing and keeps the overlay.
        selection.accepted = selection.windowID != 0;
        selection.done = selection.accepted;
        return;
    }
    [self stretchTo:[self globalPoint:event]];
    selection.accepted = selection.rect.size.width >= BSMinSelection && selection.rect.size.height >= BSMinSelection;
    selection.done = YES;
}
- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
    [self.selection cancel];
}
- (void)keyDown:(NSEvent *)event {
    BSSelection *selection = self.selection;
    if (event.keyCode == kVK_Escape) [selection cancel];
    if (event.keyCode >= kVK_LeftArrow && event.keyCode <= kVK_UpArrow) {
        [self nudge:event.keyCode by:(event.modifierFlags & NSEventModifierFlagShift) ? 10 : 1];
        return;
    }
    if (selection.dragging) return;
    NSString *key = event.charactersIgnoringModifiers.lowercaseString;
    if ([key isEqualToString:@"r"] && selection.switches) [self pickLastArea];
    if ([key isEqualToString:@"c"]) {
        for (BSOverlayView *view in selection.views) [view copyColor];
    }
    if (event.keyCode == kVK_Space && selection.switches && !event.isARepeat) {
        [self pickMode:!selection.picksWindow];
    }
    if ((event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) && selection.switches) [self pickScreen:nil];
}
- (void)pickMode:(BOOL)window {
    BSSelection *selection = self.selection;
    selection.picksWindow = window;
    selection.windowID = 0;
    selection.rect = NSZeroRect;
    if (window && !self.pointsAtModes) BSHighlightWindow(selection, NSEvent.mouseLocation);
    [selection redraw];
}
- (void)pickAreaMode:(id)sender {
    (void)sender;
    [self pickMode:NO];
}
- (void)pickWindowMode:(id)sender {
    (void)sender;
    [self pickMode:YES];
}
- (void)pickScreen:(id)sender {
    (void)sender;
    BSSelection *selection = self.selection;
    selection.picksWindow = NO;
    selection.pickedScreen = YES;
    selection.rect = BSScreenUnderPointer().frame;
    selection.accepted = YES;
    selection.done = YES;
    BSWake();
}
- (void)cancelOperation:(id)sender {
    (void)sender;
    [self.selection cancel];
}
- (void)copyColor {
    NSString *hex = self.loupe.hidden ? nil : self.loupe.hex;
    if (!hex) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:hex forType:NSPasteboardTypeString];
    [self.selection cancel];
}
- (void)pickLastArea {
    BOOL visible = NO;
    for (NSScreen *screen in NSScreen.screens) visible |= NSContainsRect(screen.frame, BSLastArea);
    if (NSIsEmptyRect(BSLastArea) || !visible) return;
    self.selection.picksWindow = NO;
    self.selection.rect = BSLastArea;
    self.selection.accepted = YES;
    self.selection.done = YES;
    BSWake();
}
// Moves the pointer by hand, for an exact edge.
- (void)nudge:(unsigned short)key by:(CGFloat)step {
    NSPoint to = NSEvent.mouseLocation;
    if (key == kVK_LeftArrow) to.x -= step;
    if (key == kVK_RightArrow) to.x += step;
    if (key == kVK_UpArrow) to.y += step;
    if (key == kVK_DownArrow) to.y -= step;
    CGWarpMouseCursorPosition(CGPointMake(to.x, self.selection.primaryHeight - to.y));
    CGAssociateMouseAndMouseCursorPosition(true);  // no pause before the mouse moves it again
    if (self.selection.dragging && !self.selection.picksWindow) [self stretchTo:to];
    [self.selection redraw];
}
@end

#pragma mark - Panels

@interface BSOverlayPanel : NSPanel
@end

@implementation BSOverlayPanel
- (BOOL)canBecomeKeyWindow {
    return YES;
}
// AppKit would otherwise push the frame below the menu bar.
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen {
    (void)screen;
    return frame;
}
@end

static NSPanel *BSCreateOverlay(NSScreen *screen) {
    BSOverlayPanel *panel = [[BSOverlayPanel alloc]
        initWithContentRect:screen.frame
                  styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.releasedWhenClosed = NO;
    panel.level = NSScreenSaverWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = NO;
    panel.hidesOnDeactivate = NO;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.acceptsMouseMovedEvents = YES;
    panel.ignoresMouseEvents = NO;
    [panel setFrame:screen.frame display:NO];

    BSOverlayView *view = [[BSOverlayView alloc] initWithFrame:(NSRect){NSZeroPoint, screen.frame.size}];
    view.screenOrigin = screen.frame.origin;
    panel.contentView = view;
    [panel makeFirstResponder:view];
    return panel;
}

// One panel per display, in order, kept hidden between captures.
static NSArray<NSPanel *> *BSPanels = nil;

static NSArray<NSPanel *> *BSOverlays(void) {
    if (BSPanels) return BSPanels;
    NSMutableArray<NSPanel *> *panels = [NSMutableArray array];
    for (NSScreen *screen in NSScreen.screens) [panels addObject:BSCreateOverlay(screen)];
    return BSPanels = panels;
}

static void BSMakeFilters(void) {
    // Anothershot is only left out of a filter if it has a window on screen when the filter is made.
    // The overlays serve, unseen, and the first capture finds them ready.
    NSArray<NSPanel *> *panels = BSOverlays();
    for (NSPanel *panel in panels) {
        panel.alphaValue = 0;
        panel.ignoresMouseEvents = YES;
        [(BSOverlayView *)panel.contentView refresh];
        [panel orderFrontRegardless];
        [panel displayIfNeeded];
    }
    [CATransaction flush];
    // All windows, not only the visible ones: opened from Finder, macOS leaves the unseen overlays out.
    SCShareableContent *content = BSShareableContent(NO, [NSDate dateWithTimeIntervalSinceNow:BSStillTimeout]);
    for (NSPanel *panel in panels) {
        [panel orderOut:nil];
        panel.alphaValue = 1;
        // Explicit NO: otherwise clicks fall through the parts of the overlay that are fully transparent.
        panel.ignoresMouseEvents = NO;
    }
    BOOL found = NO;
    for (SCRunningApplication *application in content.applications) {
        found |= application.processID == NSProcessInfo.processInfo.processIdentifier;
    }
    BSFilters = [NSMutableDictionary dictionary];
    if (!found) NSLog(@"anothershot: the screen cannot be frozen: %@", content ? @"Anothershot is not listed" : @"no answer");
    if (!found) return;  // the overlay would be in its own picture
    for (NSScreen *screen in NSScreen.screens) {
        SCContentFilter *filter = BSDisplayFilter(content, BSDisplayOf(screen));
        if (filter) BSFilters[@(BSDisplayOf(screen))] = filter;
    }
}

void BSWarmOverlay(void) {
    if (!CGPreflightScreenCaptureAccess()) return;
    BSMakeFilters();
    static BOOL watches = NO;
    if (watches) return;
    watches = YES;
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(NSNotification *note) {
                                                  (void)note;
                                                  BSFilters = nil;  // made again by the next capture
                                                  BSPanels = nil;
                                                }];
    // The first picture of a process takes twice as long as the next ones.
    if (BSHasFilters()) BSTakeStill(NSScreen.screens.firstObject, ^(BSStill *still) { (void)still; });
}

// The selected area, cut out of the still of its display. 0 when it was not frozen or spans two displays.
static uint64_t BSCutStill(BSSelection *selection) {
    for (BSOverlayView *view in selection.views) {
        const NSRect screen = {view.screenOrigin, view.bounds.size};
        if (!view.still || !NSContainsRect(screen, selection.rect)) continue;
        const CGFloat scale = view.still.size.width / screen.size.width;
        const CGRect area = CGRectMake((selection.rect.origin.x - screen.origin.x) * scale,
                                       (NSMaxY(screen) - NSMaxY(selection.rect)) * scale,
                                       selection.rect.size.width * scale, selection.rect.size.height * scale);
        return BSStoreImage(CFBridgingRelease([view.still cut:area]));
    }
    return 0;
}

// Shows the overlays until the selection is made or cancelled, then removes them. YES if something
// was selected.
static BOOL BSRunOverlay(BSSelection *selection) {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (screens.count == 0) return NO;
    selection.primaryHeight = NSMaxY(screens.firstObject.frame);
    if (selection.freezes && !BSHasFilters()) BSMakeFilters();
    selection.freezes = selection.freezes && BSHasFilters();

    BSRememberFrontApp();
    NSArray<NSPanel *> *panels = BSOverlays();
    for (NSPanel *panel in panels) {
        BSOverlayView *view = panel.contentView;
        view.selection = selection;
        [selection.views addObject:view];
    }

    // Taking the focus closes the menus of other apps, so it waits until they are in the picture.
    __block NSUInteger missing = selection.freezes ? screens.count : 0;
    __block BOOL focused = NO;
    void (^takeFocus)(void) = ^{
      if (focused || selection.done) return;
      focused = YES;
      BSActivate();
      NSPanel *keyPanel = panels.firstObject;
      for (NSPanel *panel in panels) {
          if (NSMouseInRect(NSEvent.mouseLocation, panel.frame, NO)) keyPanel = panel;
      }
      [keyPanel makeKeyAndOrderFront:nil];
    };
    [selection redraw];
    for (NSPanel *panel in panels) [panel orderFrontRegardless];
    [CATransaction flush];
    if (selection.freezes) {
        BSWarmReader();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(BSStillDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          if (selection.done) return;
          for (NSUInteger i = 0; i < screens.count; i++) {
              BSOverlayView *view = selection.views[i];
              BSTakeStill(screens[i], ^(BSStill *still) {
                if (still && !selection.done) [view freeze:still];
                if (--missing == 0) takeFocus();
              });
          }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(BSStillTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), takeFocus);
    }
    if (!selection.freezes) takeFocus();
    [NSCursor.crosshairCursor push];
    if (selection.picksWindow) BSHighlightWindow(selection, NSEvent.mouseLocation);

    // Losing focus or a display change would leave an overlay that Esc cannot reach.
    NSMutableArray *observers = [NSMutableArray array];
    for (NSNotificationName name in
         @[ NSApplicationDidResignActiveNotification, NSApplicationDidChangeScreenParametersNotification ]) {
        [observers addObject:[NSNotificationCenter.defaultCenter addObserverForName:name
                                                                             object:nil
                                                                              queue:nil
                                                                         usingBlock:^(NSNotification *note) {
                                                                           // The last capture can still be giving the focus back.
                                                                           const BOOL resigned = [note.name isEqual:NSApplicationDidResignActiveNotification];
                                                                           if (focused || !resigned) [selection cancel];
                                                                         }]];
    }

    while (!selection.done && !BSPendingQuit) BSPump(NSDate.distantFuture);
    selection.done = YES;

    for (id observer in observers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    [NSCursor pop];
    for (NSPanel *panel in panels) [panel orderOut:nil];
    [CATransaction flush];
    if (selection.accepted && !selection.picksWindow && !selection.records) selection.picture = BSCutStill(selection);
    for (BSOverlayView *view in selection.views) [view freeze:nil];  // the picture of a display is large
    [CATransaction flush];
    BSPendingCapture = 0;  // A hotkey press during selection is not a second request.

    const BOOL accepted = selection.accepted && !BSPendingQuit;
    if (!accepted) BSRestoreFrontApp();
    return accepted;
}

#pragma mark - Contract

int32_t bs_select_region(BsRect *out) {
    if (!out) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        BSSelection *selection = [[BSSelection alloc] init];
        if (!BSRunOverlay(selection)) return 0;
        BSPumpFor(BSRepaintDelay);
        *out = BSToCoreGraphics(selection.rect, selection.primaryHeight);
        return 1;
    }
}

int32_t bs_select_window(uint32_t *out_window_id) {
    if (!out_window_id) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        BSSelection *selection = [[BSSelection alloc] init];
        selection.picksWindow = YES;
        if (!BSRunOverlay(selection)) return 0;
        *out_window_id = selection.windowID;
        return 1;
    }
}

int32_t bs_select_target(int32_t offers_screen, BsTarget *out) {
    if (!out) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        BSSelection *selection = [[BSSelection alloc] init];
        selection.switches = YES;
        selection.records = offers_screen != 0;
        selection.freezes = !selection.records;
        if (!BSRunOverlay(selection)) return 0;
        out->area = BSToCoreGraphics(selection.rect, selection.primaryHeight);
        out->kind = selection.pickedScreen && selection.records ? BS_TARGET_SCREEN : selection.picksWindow ? BS_TARGET_WINDOW : BS_TARGET_AREA;
        out->window_id = out->kind == BS_TARGET_WINDOW ? selection.windowID : 0;
        out->picture = out->kind == BS_TARGET_AREA ? selection.picture : 0;
        if (out->kind == BS_TARGET_AREA && !selection.pickedScreen) BSLastArea = selection.rect;
        // Only what is captured live has to wait for the overlay to leave the screen.
        if (out->kind != BS_TARGET_WINDOW && !out->picture) BSPumpFor(BSRepaintDelay);
        return 1;
    }
}
