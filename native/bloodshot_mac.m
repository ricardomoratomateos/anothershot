// Thin macOS adapter for bloodshot_mac.h. No business logic lives here.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <Vision/Vision.h>

#include <math.h>
#include <string.h>

#include "bloodshot_mac.h"

static const uint32_t BSMaxSide = 32768;
static const CGFloat BSMinSelection = 4.0;
static const CGFloat BSMinWindowSide = 8.0;
static const NSTimeInterval BSCaptureTimeout = 5.0;
static const NSTimeInterval BSRepaintDelay = 0.12;

#pragma mark - Handles

static NSMutableDictionary<NSNumber *, id> *BSHandles(void) {
    static NSMutableDictionary<NSNumber *, id> *handles;
    if (!handles) handles = [NSMutableDictionary dictionary];
    return handles;
}

// Handles are never reused, so a stale or repeated free is a harmless no-op.
static uint64_t BSStore(id object) {
    static uint64_t last = 0;
    if (!object) return 0;
    BSHandles()[@(++last)] = object;
    return last;
}

static id BSLookup(uint64_t handle, Class kind) {
    id object = handle ? BSHandles()[@(handle)] : nil;
    return [object isKindOfClass:kind] ? object : nil;
}

static void BSRelease(uint64_t handle, Class kind) {
    if (BSLookup(handle, kind)) [BSHandles() removeObjectForKey:@(handle)];
}

@interface BSImage : NSObject
@property(nonatomic, readonly) CGImageRef cgImage;
- (instancetype)initWithCGImage:(CGImageRef)image;
@end

@implementation BSImage
- (instancetype)initWithCGImage:(CGImageRef)image {
    if ((self = [super init])) _cgImage = CGImageRetain(image);
    return self;
}
- (void)dealloc {
    CGImageRelease(_cgImage);
}
@end

@interface BSOcr : NSObject
@property(nonatomic, copy) NSArray<VNRecognizedText *> *lines;
@property(nonatomic) uint32_t width;
@property(nonatomic) uint32_t height;
@end

@implementation BSOcr
@end

#pragma mark - Pixels

static BOOL BSValidPixels(const uint8_t *rgba, size_t len, uint32_t width, uint32_t height) {
    if (!rgba || width == 0 || height == 0 || width > BSMaxSide || height > BSMaxSide) return NO;
    return (uint64_t)len == (uint64_t)width * height * 4;
}

// Copies straight-alpha, top-left RGBA into a new sRGB CGImage (+1).
static CGImageRef BSCreateImage(const uint8_t *rgba, size_t len, uint32_t width, uint32_t height) CF_RETURNS_RETAINED {
    NSData *data = [NSData dataWithBytes:rgba length:len];
    if (!data) return NULL;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = CGImageCreate(width, height, 8, 32, (size_t)width * 4, space,
                                     (CGBitmapInfo)kCGImageAlphaLast | kCGBitmapByteOrder32Big,
                                     provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    return image;
}

static void BSUnpremultiply(uint8_t *pixels, size_t len) {
    for (size_t i = 0; i < len; i += 4) {
        const unsigned alpha = pixels[i + 3];
        if (alpha == 0 || alpha == 255) continue;
        for (size_t c = 0; c < 3; c++) {
            const unsigned value = (pixels[i + c] * 255u + alpha / 2) / alpha;
            pixels[i + c] = (uint8_t)(value > 255 ? 255 : value);
        }
    }
}

#pragma mark - Events

static int32_t BSPendingCapture = 0;  // a BS_EVENT_CAPTURE* value, or 0
static BOOL BSPendingQuit = NO;

static void BSWake(void) {
    NSEvent *event = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                        location:NSZeroPoint
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:0
                                         context:nil
                                         subtype:0
                                           data1:0
                                           data2:0];
    [NSApp postEvent:event atStart:NO];
}

// Dispatches at most one event, sleeping until it arrives or the deadline passes.
static void BSPump(NSDate *deadline) {
    @autoreleasepool {
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                            untilDate:deadline
                                               inMode:NSDefaultRunLoopMode
                                              dequeue:YES];
        if (event) [NSApp sendEvent:event];
    }
}

static void BSPumpFor(NSTimeInterval seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (deadline.timeIntervalSinceNow > 0) BSPump(deadline);
}

static void BSActivate(void) {
    // The cooperative -activate can be refused for accessory apps.
    [NSApp activateIgnoringOtherApps:YES];
}

static NSRunningApplication *BSPreviousApp = nil;

static void BSRememberFrontApp(void) {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (front && ![front isEqual:NSRunningApplication.currentApplication]) BSPreviousApp = front;
}

static void BSRestoreFrontApp(void) {
    if (BSPreviousApp && !BSPreviousApp.terminated) {
        [NSApp yieldActivationToApplication:BSPreviousApp];
        [BSPreviousApp activateFromApplication:NSRunningApplication.currentApplication options:0];
    }
    BSPreviousApp = nil;
}

#pragma mark - App

static void BSRequest(int32_t event) {
    BSPendingCapture = event;
    BSWake();
}

@interface BSAppTarget : NSObject
- (void)capture:(NSMenuItem *)sender;
- (void)quit:(id)sender;
@end

@implementation BSAppTarget
- (void)capture:(NSMenuItem *)sender {
    BSRequest((int32_t)sender.tag);
}
- (void)quit:(id)sender {
    (void)sender;
    BSPendingQuit = YES;
    BSWake();
}
@end

typedef struct {
    int32_t event;
    UInt32 key;
    __unsafe_unretained NSString *title;
} BSCommand;

static const BSCommand BSCommands[] = {
    {BS_EVENT_CAPTURE, kVK_ANSI_4, @"Capture area ⌥⇧4"},
    {BS_EVENT_CAPTURE_WINDOW, kVK_ANSI_5, @"Capture window ⌥⇧5"},
    {BS_EVENT_CAPTURE_SCREEN, kVK_ANSI_3, @"Capture screen ⌥⇧3"},
};
static const size_t BSCommandCount = sizeof BSCommands / sizeof BSCommands[0];

static BSAppTarget *BSTarget = nil;
static NSStatusItem *BSStatus = nil;

static OSStatus BSHotKeyPressed(EventHandlerCallRef next, EventRef event, void *context) {
    (void)next;
    (void)context;
    @autoreleasepool {
        EventHotKeyID identifier;
        const OSStatus status = GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                                                  sizeof identifier, NULL, &identifier);
        if (status != noErr) return status;
        BSRequest((int32_t)identifier.id);  // the hotkey id is the event value
    }
    return noErr;
}

// Registers every hotkey that is free. NO if at least one is not.
static BOOL BSRegisterHotKeys(void) {
    const EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
    if (InstallEventHandler(GetApplicationEventTarget(), BSHotKeyPressed, 1, &spec, NULL, NULL) != noErr) return NO;
    BOOL all = YES;
    for (size_t i = 0; i < BSCommandCount; i++) {
        const EventHotKeyID identifier = {.signature = 'BSht', .id = (UInt32)BSCommands[i].event};
        EventHotKeyRef reference = NULL;
        // Exclusive, so that a combination owned by another app is reported instead of shared.
        if (RegisterEventHotKey(BSCommands[i].key, optionKey | shiftKey, identifier, GetApplicationEventTarget(),
                                kEventHotKeyExclusive, &reference) != noErr) {
            all = NO;
        }
    }
    return all;
}

static void BSCreateStatusItem(void) {
    BSStatus = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSImage *icon = [NSImage imageWithSystemSymbolName:@"viewfinder" accessibilityDescription:@"Bloodshot"];
    icon.template = YES;
    BSStatus.button.image = icon;

    NSMenu *menu = [[NSMenu alloc] init];
    for (size_t i = 0; i < BSCommandCount; i++) {
        NSMenuItem *item = [menu addItemWithTitle:BSCommands[i].title action:@selector(capture:) keyEquivalent:@""];
        item.target = BSTarget;
        item.tag = BSCommands[i].event;
    }
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [menu addItemWithTitle:@"Quit Bloodshot" action:@selector(quit:) keyEquivalent:@""];
    quit.target = BSTarget;
    BSStatus.menu = menu;
}

int32_t bs_app_init(void) {
    static int32_t result = -1;
    if (result >= 0) return result;
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        BSTarget = [[BSAppTarget alloc] init];
        BSCreateStatusItem();
        result = BSRegisterHotKeys() ? 1 : 0;
        return result;
    }
}

int32_t bs_next_event(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        for (;;) {
            if (BSPendingQuit) {
                BSPendingQuit = NO;
                return BS_EVENT_QUIT;
            }
            if (BSPendingCapture) {
                const int32_t event = BSPendingCapture;
                BSPendingCapture = 0;
                return event;
            }
            BSPump(NSDate.distantFuture);
        }
    }
}

int32_t bs_screen_access_granted(void) {
    return CGPreflightScreenCaptureAccess() ? 1 : 0;
}

int32_t bs_screen_access_request(void) {
    @autoreleasepool {
        return CGRequestScreenCaptureAccess() ? 1 : 0;
    }
}

#pragma mark - Region selection

// AppKit global (bottom-left of the primary display) to CoreGraphics global (top-left of it).
// The primary display's height is the only one involved, whatever display the rect is on.
static BsRect BSToCoreGraphics(NSRect rect, CGFloat primaryHeight) {
    return (BsRect){rect.origin.x, primaryHeight - NSMaxY(rect), rect.size.width, rect.size.height};
}

@interface BSSelection : NSObject
@property(nonatomic) NSPoint anchor;
@property(nonatomic) NSRect rect;  // AppKit global coordinates
@property(nonatomic) BOOL dragging;
@property(nonatomic) BOOL done;
@property(nonatomic) BOOL accepted;
@property(nonatomic) BOOL picksWindow;
@property(nonatomic) uint32_t windowID;  // window under the pointer, 0 = none
@property(nonatomic) CGFloat primaryHeight;
@property(nonatomic, strong) NSMutableArray<NSView *> *views;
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
    for (NSView *view in self.views) view.needsDisplay = YES;
}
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

@interface BSOverlayView : NSView
@property(nonatomic, weak) BSSelection *selection;
@property(nonatomic) NSPoint screenOrigin;
@end

@implementation BSOverlayView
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
    [NSCursor.crosshairCursor set];
}
- (void)mouseMoved:(NSEvent *)event {
    [NSCursor.crosshairCursor set];
    if (self.selection.picksWindow) BSHighlightWindow(self.selection, [self globalPoint:event]);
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
- (void)updateRect:(NSEvent *)event {
    BSSelection *selection = self.selection;
    const NSPoint a = selection.anchor;
    const NSPoint b = [self globalPoint:event];
    const NSRect raw = NSMakeRect(MIN(a.x, b.x), MIN(a.y, b.y), fabs(a.x - b.x), fabs(a.y - b.y));
    selection.rect = NSIntegralRect(raw);
    // NSIntegralRect turns an empty rect into zero, but a thin one into 1 pt.
    [selection redraw];
}
- (void)mouseDragged:(NSEvent *)event {
    if (self.selection.picksWindow) {
        BSHighlightWindow(self.selection, [self globalPoint:event]);
    } else if (self.selection.dragging) {
        [self updateRect:event];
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
    [self updateRect:event];
    selection.accepted = selection.rect.size.width >= BSMinSelection && selection.rect.size.height >= BSMinSelection;
    selection.done = YES;
}
- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
    [self.selection cancel];
}
- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == kVK_Escape) [self.selection cancel];
}
- (void)cancelOperation:(id)sender {
    (void)sender;
    [self.selection cancel];
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[NSColor colorWithSRGBRed:0 green:0 blue:0 alpha:0.35] setFill];
    NSRectFillUsingOperation(self.bounds, NSCompositingOperationCopy);

    const NSRect global = self.selection.rect;
    if (NSIsEmptyRect(global)) return;
    const NSRect local = NSOffsetRect(global, -self.screenOrigin.x, -self.screenOrigin.y);
    if (!NSIntersectsRect(local, self.bounds)) return;

    [NSColor.clearColor setFill];
    NSRectFillUsingOperation(local, NSCompositingOperationCopy);
    if (self.selection.picksWindow) {
        [[NSColor.controlAccentColor colorWithAlphaComponent:0.18] setFill];
        NSRectFillUsingOperation(local, NSCompositingOperationSourceOver);
        [NSColor.whiteColor setFill];
        NSFrameRectWithWidth(local, 2);
    } else {
        // The border sits just outside the selection, so it is not part of the captured area.
        [NSColor.whiteColor setFill];
        NSFrameRectWithWidth(NSInsetRect(local, -1, -1), 1);
    }

    NSString *text = [NSString stringWithFormat:@"%.0f × %.0f", global.size.width, global.size.height];
    NSDictionary *attributes = @{
        NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName : NSColor.whiteColor,
    };
    const NSSize size = [text sizeWithAttributes:attributes];
    NSRect label = NSMakeRect(NSMaxX(local) - size.width - 12, NSMinY(local) - size.height - 12,
                              size.width + 12, size.height + 6);
    if (NSMinY(label) < 0) label.origin.y = NSMinY(local) + 6;
    label.origin.x = MAX(4, MIN(label.origin.x, NSMaxX(self.bounds) - label.size.width - 4));
    [[NSColor colorWithSRGBRed:0 green:0 blue:0 alpha:0.75] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:label xRadius:4 yRadius:4] fill];
    [text drawAtPoint:NSMakePoint(label.origin.x + 6, label.origin.y + 3) withAttributes:attributes];
}
@end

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

static NSPanel *BSCreateOverlay(NSScreen *screen, BSSelection *selection) {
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
    // Explicit NO: otherwise clicks fall through the fully transparent selection hole.
    panel.ignoresMouseEvents = NO;
    [panel setFrame:screen.frame display:NO];

    BSOverlayView *view = [[BSOverlayView alloc] initWithFrame:NSMakeRect(0, 0, screen.frame.size.width,
                                                                          screen.frame.size.height)];
    view.selection = selection;
    view.screenOrigin = screen.frame.origin;
    panel.contentView = view;
    [panel makeFirstResponder:view];
    [selection.views addObject:view];
    return panel;
}

// Shows the overlays until the selection is made or cancelled, then removes them and lets the
// window server repaint. YES if something was selected.
static BOOL BSRunOverlay(BSSelection *selection) {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (screens.count == 0) return NO;
    selection.primaryHeight = NSMaxY(screens.firstObject.frame);

    BSRememberFrontApp();
    NSMutableArray<NSPanel *> *panels = [NSMutableArray array];
    for (NSScreen *screen in screens) [panels addObject:BSCreateOverlay(screen, selection)];

    BSActivate();
    const NSPoint mouse = NSEvent.mouseLocation;
    NSPanel *keyPanel = panels.firstObject;
    for (NSPanel *panel in panels) {
        [panel orderFrontRegardless];
        if (NSMouseInRect(mouse, panel.frame, NO)) keyPanel = panel;
    }
    [keyPanel makeKeyAndOrderFront:nil];
    [NSCursor.crosshairCursor push];
    if (selection.picksWindow) BSHighlightWindow(selection, mouse);

    // Losing focus or a display change would leave an overlay that Esc cannot reach.
    NSMutableArray *observers = [NSMutableArray array];
    for (NSNotificationName name in
         @[ NSApplicationDidResignActiveNotification, NSApplicationDidChangeScreenParametersNotification ]) {
        [observers addObject:[NSNotificationCenter.defaultCenter addObserverForName:name
                                                                             object:nil
                                                                              queue:nil
                                                                         usingBlock:^(NSNotification *note) {
                                                                           (void)note;
                                                                           [selection cancel];
                                                                         }]];
    }

    while (!selection.done && !BSPendingQuit) BSPump(NSDate.distantFuture);

    for (id observer in observers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    [NSCursor pop];
    for (NSPanel *panel in panels) {
        [panel orderOut:nil];
        [panel close];
    }
    [CATransaction flush];
    BSPumpFor(BSRepaintDelay);
    BSPendingCapture = 0;  // A hotkey press during selection is not a second request.

    const BOOL accepted = selection.accepted && !BSPendingQuit;
    if (!accepted) BSRestoreFrontApp();
    return accepted;
}

int32_t bs_select_region(BsRect *out) {
    if (!out) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        BSSelection *selection = [[BSSelection alloc] init];
        if (!BSRunOverlay(selection)) return 0;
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

#pragma mark - Capture and images

@interface BSAsyncResult : NSObject
@property(nonatomic) BOOL done;
@property(nonatomic, strong) id value;
@property(nonatomic, strong) NSError *error;
@end

@implementation BSAsyncResult
@end

typedef void (^BSFinish)(id value, NSError *error);

// Starts an asynchronous request and pumps the run loop until it completes or the deadline passes.
// The completion may arrive on any queue, and arriving late is harmless.
static id BSAwait(NSDate *deadline, void (^start)(BSFinish finish)) {
    BSAsyncResult *result = [[BSAsyncResult alloc] init];
    start(^(id value, NSError *error) {
      dispatch_async(dispatch_get_main_queue(), ^{
        result.value = value;
        result.error = error;
        result.done = YES;
        BSWake();
      });
    });
    while (!result.done && deadline.timeIntervalSinceNow > 0) BSPump(deadline);
    if (!result.value) {
        NSLog(@"bloodshot: capture failed: %@", result.done ? result.error.localizedDescription : @"timed out");
    }
    return result.value;
}

static NSDate *BSCaptureDeadline(void) {
    return [NSDate dateWithTimeIntervalSinceNow:BSCaptureTimeout];
}

static uint64_t BSStoreCapture(id image) {
    if (!image) {
        BSRestoreFrontApp();
        return 0;
    }
    return BSStore([[BSImage alloc] initWithCGImage:(__bridge CGImageRef)image]);
}

static SCShareableContent *BSShareableContent(NSDate *deadline) {
    return BSAwait(deadline, ^(BSFinish finish) {
      [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                                 onScreenWindowsOnly:YES
                                                   completionHandler:^(SCShareableContent *content, NSError *error) {
                                                     finish(content, error);
                                                   }];
    });
}

static id BSCaptureSized(SCContentFilter *filter, size_t width, size_t height, NSDate *deadline) {
    if (width == 0 || height == 0 || width > BSMaxSide || height > BSMaxSide) return nil;

    SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
    configuration.width = width;
    configuration.height = height;
    configuration.captureResolution = SCCaptureResolutionBest;
    configuration.showsCursor = NO;
    configuration.ignoreShadowsSingleWindow = YES;
    configuration.shouldBeOpaque = NO;
    configuration.backgroundColor = CGColorGetConstantColor(kCGColorClear);
    configuration.colorSpaceName = kCGColorSpaceSRGB;

    return BSAwait(deadline, ^(BSFinish finish) {
      [SCScreenshotManager captureImageWithFilter:filter
                                    configuration:configuration
                                completionHandler:^(CGImageRef image, NSError *error) {
                                  finish((__bridge id)image, error);
                                }];
    });
}

// Captures what the filter selects at the display's native pixel scale.
static id BSCaptureFiltered(SCContentFilter *filter, NSDate *deadline) {
    const CGRect content = filter.contentRect;
    const CGFloat scale = filter.pointPixelScale;
    return BSCaptureSized(filter, (size_t)llround(content.size.width * scale),
                          (size_t)llround(content.size.height * scale), deadline);
}

static NSScreen *BSScreenUnderPointer(void) {
    const NSPoint mouse = NSEvent.mouseLocation;
    for (NSScreen *screen in NSScreen.screens) {
        if (NSMouseInRect(mouse, screen.frame, NO)) return screen;
    }
    return NSScreen.screens.firstObject;
}

uint64_t bs_capture_wallpaper(uint32_t width, uint32_t height) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        const CGDirectDisplayID displayID =
            [BSScreenUnderPointer().deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        const CGRect bounds = CGDisplayBounds(displayID);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];  // a nicety: never keep the user waiting
        SCWindow *wallpaper = nil;
        for (SCWindow *window in BSShareableContent(deadline).windows) {
            if ([window.title hasPrefix:@"Wallpaper"] && CGRectEqualToRect(window.frame, bounds)) wallpaper = window;
        }
        if (!wallpaper) return 0;
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:wallpaper];
        id image = BSCaptureSized(filter, width, height, deadline);
        return image ? BSStore([[BSImage alloc] initWithCGImage:(__bridge CGImageRef)image]) : 0;
    }
}

uint64_t bs_capture_region(const BsRect *region) {
    if (!region) return 0;
    const BsRect r = *region;
    if (!isfinite(r.x) || !isfinite(r.y) || !isfinite(r.w) || !isfinite(r.h)) return 0;
    if (r.w < 1 || r.h < 1 || r.w > BSMaxSide || r.h > BSMaxSide) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        id image = BSAwait(BSCaptureDeadline(), ^(BSFinish finish) {
          if (@available(macOS 15.2, *)) {
          [SCScreenshotManager captureImageInRect:CGRectMake(r.x, r.y, r.w, r.h)
                                completionHandler:^(CGImageRef captured, NSError *error) {
                                  finish((__bridge id)captured, error);
                                }];
          } else {
              finish(nil, nil);
          }
        });
        return BSStoreCapture(image);
    }
}

uint64_t bs_capture_window(uint32_t window_id) {
    if (window_id == 0) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSDate *deadline = BSCaptureDeadline();
        SCWindow *target = nil;
        for (SCWindow *window in BSShareableContent(deadline).windows) {
            if (window.windowID == window_id) target = window;
        }
        if (!target) return BSStoreCapture(nil);
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
        return BSStoreCapture(BSCaptureFiltered(filter, deadline));
    }
}

uint64_t bs_capture_screen(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        // Read the pointer first: it can move while the request is in flight.
        const NSPoint mouse = NSEvent.mouseLocation;
        NSScreen *screen = NSScreen.screens.firstObject;
        for (NSScreen *candidate in NSScreen.screens) {
            if (NSMouseInRect(mouse, candidate.frame, NO)) screen = candidate;
        }
        const CGDirectDisplayID displayID = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];

        NSDate *deadline = BSCaptureDeadline();
        SCShareableContent *content = BSShareableContent(deadline);
        SCDisplay *display = nil;
        for (SCDisplay *candidate in content.displays) {
            if (candidate.displayID == displayID) display = candidate;
        }
        if (!display) return BSStoreCapture(nil);

        NSMutableArray<SCRunningApplication *> *own = [NSMutableArray array];
        for (SCRunningApplication *application in content.applications) {
            if (application.processID == NSProcessInfo.processInfo.processIdentifier) [own addObject:application];
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display
                                                     excludingApplications:own
                                                          exceptingWindows:@[]];
        return BSStoreCapture(BSCaptureFiltered(filter, deadline));
    }
}

uint32_t bs_image_width(uint64_t image) {
    @autoreleasepool {
        BSImage *entry = BSLookup(image, BSImage.class);
        return entry ? (uint32_t)CGImageGetWidth(entry.cgImage) : 0;
    }
}

uint32_t bs_image_height(uint64_t image) {
    @autoreleasepool {
        BSImage *entry = BSLookup(image, BSImage.class);
        return entry ? (uint32_t)CGImageGetHeight(entry.cgImage) : 0;
    }
}

uint64_t bs_image_copy_rgba(uint64_t image, uint8_t *out, size_t out_len) {
    @autoreleasepool {
        BSImage *entry = BSLookup(image, BSImage.class);
        if (!entry || !out) return 0;
        const size_t width = CGImageGetWidth(entry.cgImage);
        const size_t height = CGImageGetHeight(entry.cgImage);
        if (width == 0 || height == 0 || width > BSMaxSide || height > BSMaxSide) return 0;
        const uint64_t needed = (uint64_t)width * height * 4;
        if ((uint64_t)out_len < needed) return 0;

        memset(out, 0, (size_t)needed);
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef context = CGBitmapContextCreate(
            out, width, height, 8, width * 4, space,
            (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(space);
        if (!context) return 0;
        CGContextSetBlendMode(context, kCGBlendModeCopy);
        CGContextSetInterpolationQuality(context, kCGInterpolationNone);
        CGContextDrawImage(context, CGRectMake(0, 0, width, height), entry.cgImage);
        CGContextRelease(context);
        BSUnpremultiply(out, (size_t)needed);
        return needed;
    }
}

void bs_image_free(uint64_t image) {
    @autoreleasepool {
        BSRelease(image, BSImage.class);
    }
}

#pragma mark - OCR

uint64_t bs_ocr_run(const uint8_t *rgba, size_t len, uint32_t width, uint32_t height) {
    if (!BSValidPixels(rgba, len, width, height)) return 0;
    @autoreleasepool {
        CGImageRef image = BSCreateImage(rgba, len, width, height);
        if (!image) return 0;

        VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.usesLanguageCorrection = NO;
        request.recognitionLanguages = @[ @"en-US", @"es-ES" ];

        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
        NSError *error = nil;
        const BOOL ok = [handler performRequests:@[ request ] error:&error];
        CGImageRelease(image);
        if (!ok) {
            NSLog(@"bloodshot: OCR failed: %@", error.localizedDescription);
            return 0;
        }

        NSMutableArray<VNRecognizedText *> *lines = [NSMutableArray array];
        for (VNRecognizedTextObservation *observation in request.results) {
            VNRecognizedText *text = [observation topCandidates:1].firstObject;
            if (text) [lines addObject:text];
        }
        BSOcr *ocr = [[BSOcr alloc] init];
        ocr.lines = lines;
        ocr.width = width;
        ocr.height = height;
        return BSStore(ocr);
    }
}

uint32_t bs_ocr_line_count(uint64_t ocr) {
    @autoreleasepool {
        BSOcr *entry = BSLookup(ocr, BSOcr.class);
        return (uint32_t)entry.lines.count;
    }
}

uint64_t bs_ocr_line_copy(uint64_t ocr, uint32_t line, uint8_t *out, size_t out_len) {
    @autoreleasepool {
        BSOcr *entry = BSLookup(ocr, BSOcr.class);
        if (!entry || line >= entry.lines.count) return 0;
        NSData *utf8 = [entry.lines[line].string dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
        if (out && utf8.length > 0 && utf8.length <= out_len) memcpy(out, utf8.bytes, utf8.length);
        return utf8.length;
    }
}

// NO if [start, end) is empty, out of bounds or splits a code point.
static BOOL BSUtf16Range(NSString *string, uint64_t start, uint64_t end, NSRange *range) {
    NSData *utf8 = [string dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes = utf8.bytes;
    const uint64_t length = utf8.length;
    if (!bytes || start >= end || end > length) return NO;
    if ((bytes[start] & 0xC0) == 0x80 || (end < length && (bytes[end] & 0xC0) == 0x80)) return NO;

    NSString *head = [[NSString alloc] initWithBytes:bytes length:(NSUInteger)start encoding:NSUTF8StringEncoding];
    NSString *body = [[NSString alloc] initWithBytes:bytes + start
                                              length:(NSUInteger)(end - start)
                                            encoding:NSUTF8StringEncoding];
    if (!head || !body) return NO;
    *range = NSMakeRange(head.length, body.length);
    return NSMaxRange(*range) <= string.length;
}

int32_t bs_ocr_range_rect(uint64_t ocr, uint32_t line, uint64_t start, uint64_t end, BsRect *out) {
    if (!out) return 0;
    @autoreleasepool {
        BSOcr *entry = BSLookup(ocr, BSOcr.class);
        if (!entry || line >= entry.lines.count) return 0;
        VNRecognizedText *text = entry.lines[line];
        NSRange range;
        if (!BSUtf16Range(text.string, start, end, &range)) return 0;

        NSError *error = nil;
        VNRectangleObservation *box = [text boundingBoxForRange:range error:&error];
        if (!box) return 0;
        const CGRect n = box.boundingBox;
        const double width = entry.width;
        const double height = entry.height;
        // Round outwards so that a cover never ends up short by a fraction of a pixel.
        const double left = fmax(0, floor(CGRectGetMinX(n) * width));
        const double right = fmin(width, ceil(CGRectGetMaxX(n) * width));
        const double top = fmax(0, floor((1.0 - CGRectGetMaxY(n)) * height));
        const double bottom = fmin(height, ceil((1.0 - CGRectGetMinY(n)) * height));
        if (!(right > left && bottom > top)) return 0;
        *out = (BsRect){left, top, right - left, bottom - top};
        return 1;
    }
}

void bs_ocr_free(uint64_t ocr) {
    @autoreleasepool {
        BSRelease(ocr, BSOcr.class);
    }
}

#pragma mark - Preview

@interface BSPreviewWindow : NSWindow <NSWindowDelegate>
@property(nonatomic) int32_t decision;
@property(nonatomic) BOOL done;
@property(nonatomic) int32_t backdrop;  // -1 = none
@property(nonatomic, copy) NSArray *backdropImages;
@property(nonatomic, strong) CALayer *card;
@property(nonatomic, copy) NSArray<NSButton *> *swatches;  // the first one is "none"
- (void)showBackdrop:(int32_t)index;
- (void)pickBackdrop:(NSButton *)sender;
- (void)finish:(int32_t)decision;
- (void)copyCapture:(id)sender;
- (void)saveCapture:(id)sender;
- (void)discardCapture:(id)sender;
@end

@implementation BSPreviewWindow
- (BOOL)canBecomeKeyWindow {
    return YES;
}
- (void)finish:(int32_t)decision {
    if (self.done) return;
    self.decision = decision;
    self.done = YES;
    BSWake();
}
- (void)showBackdrop:(int32_t)index {
    self.backdrop = index;
    self.card.contents = index < 0 ? nil : self.backdropImages[(NSUInteger)index];  // cross-fades
    for (NSButton *swatch in self.swatches) {
        const BOOL chosen = swatch.tag == index;
        swatch.layer.borderWidth = chosen ? 2 : 0.5;
        swatch.layer.borderColor = [NSColor colorWithWhite:1 alpha:chosen ? 0.95 : 0.3].CGColor;
    }
}
- (void)pickBackdrop:(NSButton *)sender {
    [self showBackdrop:(int32_t)sender.tag];
}
- (void)copyCapture:(id)sender {
    (void)sender;
    [self finish:BS_PREVIEW_COPY];
}
- (void)saveCapture:(id)sender {
    (void)sender;
    [self finish:BS_PREVIEW_SAVE];
}
- (void)discardCapture:(id)sender {
    (void)sender;
    [self finish:BS_PREVIEW_DISCARD];
}
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    const NSEventModifierFlags modifiers =
        event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                               NSEventModifierFlagControl | NSEventModifierFlagShift);
    if (modifiers == NSEventModifierFlagCommand) {
        NSString *key = event.charactersIgnoringModifiers.lowercaseString;
        if ([key isEqualToString:@"c"]) {
            [self finish:BS_PREVIEW_COPY];
            return YES;
        }
        if ([key isEqualToString:@"s"]) {
            [self finish:BS_PREVIEW_SAVE];
            return YES;
        }
        if ([key isEqualToString:@"w"]) {
            [self finish:BS_PREVIEW_DISCARD];
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}
- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == kVK_Escape) {
        [self finish:BS_PREVIEW_DISCARD];
    } else if (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) {
        [self finish:BS_PREVIEW_COPY];
    } else if (event.keyCode == kVK_LeftArrow || event.keyCode == kVK_RightArrow) {
        const int32_t options = (int32_t)self.backdropImages.count + 1;
        const int32_t step = event.keyCode == kVK_RightArrow ? 1 : options - 1;
        [self showBackdrop:(self.backdrop + 1 + step) % options - 1];
    } else {
        [super keyDown:event];
    }
}
- (void)cancelOperation:(id)sender {
    (void)sender;
    [self finish:BS_PREVIEW_DISCARD];
}
- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [self finish:BS_PREVIEW_DISCARD];
}
@end

static NSString *BSHiddenLabel(uint32_t count) {
    if (count == 0) return @"No secrets found. Check before sharing.";
    return [NSString stringWithFormat:@"%u %@ hidden", count, count == 1 ? @"secret" : @"secrets"];
}

static NSButton *BSButton(NSString *title, NSString *key, NSEventModifierFlags modifiers, id target, SEL action) {
    NSButton *button = [NSButton buttonWithTitle:title target:target action:action];
    button.keyEquivalent = key;
    button.keyEquivalentModifierMask = modifiers;
    button.controlSize = NSControlSizeLarge;
    if (@available(macOS 26.0, *)) button.bezelStyle = NSBezelStyleGlass;
    [button sizeToFit];
    return button;
}

// A round button that shows a backdrop, or a slashed circle for "none".
static NSButton *BSSwatch(id image, int32_t index, BSPreviewWindow *window) {
    NSButton *swatch = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 24, 24)];
    swatch.bordered = NO;
    swatch.title = @"";
    swatch.tag = index;
    swatch.target = window;
    swatch.action = @selector(pickBackdrop:);
    swatch.refusesFirstResponder = YES;
    swatch.wantsLayer = YES;
    swatch.layer.cornerRadius = 12;
    swatch.layer.masksToBounds = YES;
    if (image) {
        // AppKit owns the button's layer contents, so the picture has to be its image.
        swatch.image = [[NSImage alloc] initWithCGImage:(__bridge CGImageRef)image size:NSMakeSize(24, 24)];
        swatch.imagePosition = NSImageOnly;
        swatch.imageScaling = NSImageScaleAxesIndependently;
        swatch.toolTip = @"Backdrop";
    } else {
        swatch.image = [NSImage imageWithSystemSymbolName:@"circle.slash" accessibilityDescription:@"No backdrop"];
        swatch.toolTip = @"No backdrop";
    }
    return swatch;
}

// Reveals `after` over the picture, one mark at a time from left to right, then drops the original.
static void BSAnimateMarks(CALayer *picture, CGImageRef after, const BsRect *marks, size_t count, CGFloat fit) {
    if (count == 0 || NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        picture.contents = (__bridge id)after;
        return;
    }
    const CGFloat bleed = 8;  // the glass reaches a few pixels past its mark
    const CFTimeInterval start = CACurrentMediaTime() + 0.35;
    const CFTimeInterval stagger = MIN(0.07, 0.8 / (double)count);
    CALayer *redacted = [CALayer layer];
    redacted.frame = picture.bounds;
    redacted.contents = (__bridge id)after;
    redacted.contentsGravity = kCAGravityResize;
    redacted.minificationFilter = kCAFilterTrilinear;
    CALayer *mask = [CALayer layer];
    mask.frame = picture.bounds;
    redacted.mask = mask;
    [picture addSublayer:redacted];

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
      redacted.mask = nil;
      picture.contents = redacted.contents;
    }];
    for (size_t i = 0; i < count; i++) {
        const CGFloat width = (marks[i].w + bleed * 2) * fit;
        const CGFloat height = (marks[i].h + bleed * 2) * fit;
        CALayer *pane = [CALayer layer];
        pane.backgroundColor = NSColor.blackColor.CGColor;
        pane.anchorPoint = CGPointMake(0, 0);
        pane.position = CGPointMake((marks[i].x - bleed) * fit,
                                    picture.bounds.size.height - (marks[i].y - bleed) * fit - height);
        pane.bounds = CGRectMake(0, 0, width, height);
        [mask addSublayer:pane];
        CABasicAnimation *slide = [CABasicAnimation animationWithKeyPath:@"bounds.size.width"];
        slide.fromValue = @0;
        slide.toValue = @(width);
        slide.beginTime = start + stagger * (double)i;
        slide.duration = 0.42;
        slide.fillMode = kCAFillModeBackwards;
        slide.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.2f:0.9f:0.25f:1.0f];
        [pane addAnimation:slide forKey:@"slide"];
    }
    [CATransaction commit];
}

// Builds the window without showing it. `visible` is the usable area of the target screen.
static BSPreviewWindow *BSCreatePreview(CGImageRef image, uint32_t hidden, NSRect visible, CGFloat scale,
                                        NSArray *backdropImages, const BsBackdrops *backdrops,
                                        CALayer **outPicture) {
    const CGFloat padding = 24;
    const CGFloat titleBar = 16;
    const CGFloat barHeight = 64;
    const CGFloat margin = 20;
    const CGFloat gap = 8;

    NSTextField *label = [NSTextField labelWithString:BSHiddenLabel(hidden)];
    label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    label.textColor = hidden == 0 ? NSColor.systemOrangeColor : NSColor.labelColor;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [label sizeToFit];

    BSPreviewWindow *window = [[BSPreviewWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 100, 100)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskFullSizeContentView
                    backing:NSBackingStoreBuffered
                      defer:YES];

    NSButton *discard = BSButton(@"Discard esc", @"\033", 0, window, @selector(discardCapture:));
    NSButton *save = BSButton(@"Save ⌘S", @"s", NSEventModifierFlagCommand, window, @selector(saveCapture:));
    NSButton *copy = BSButton(@"Copy ↩", @"\r", 0, window, @selector(copyCapture:));
    NSArray<NSButton *> *buttons = @[ discard, save, copy ];  // right to left: copy is outermost
    CGFloat buttonsWidth = gap * 2;
    for (NSButton *button in buttons) buttonsWidth += button.frame.size.width;

    NSMutableArray<NSButton *> *swatches = [NSMutableArray arrayWithObject:BSSwatch(nil, -1, window)];
    for (NSUInteger i = 0; i < backdropImages.count; i++) {
        [swatches addObject:BSSwatch(backdropImages[i], (int32_t)i, window)];
    }
    const CGFloat swatchesWidth = swatches.count * 32.0 - 8;
    const CGFloat minWidth = margin * 2 + label.frame.size.width + 24 + swatchesWidth + 24 + buttonsWidth;
    const CGFloat maxWidth = visible.size.width * 0.8 - padding * 2;
    const CGFloat maxHeight = visible.size.height * 0.8 - padding * 2 - barHeight - titleBar;
    const CGFloat pointsWide = (CGImageGetWidth(image) + backdrops->margin * 2.0) / scale;
    const CGFloat pointsHigh = (CGImageGetHeight(image) + backdrops->margin * 2.0) / scale;
    const CGFloat fit = MIN(1.0, MIN(maxWidth / pointsWide, maxHeight / pointsHigh));
    const NSSize shown = NSMakeSize(MAX(1, floor(pointsWide * fit)), MAX(1, floor(pointsHigh * fit)));
    const NSSize content = NSMakeSize(ceil(MAX(minWidth, shown.width + padding * 2)),
                                      ceil(shown.height + 8 + padding + barHeight + titleBar));

    window.releasedWhenClosed = NO;
    window.delegate = window;
    window.title = @"Bloodshot";
    window.titleVisibility = NSWindowTitleHidden;
    window.titlebarAppearsTransparent = YES;
    window.movableByWindowBackground = YES;
    window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    window.opaque = NO;
    window.backgroundColor = NSColor.clearColor;
    window.level = NSFloatingWindowLevel;
    window.hidesOnDeactivate = NO;
    window.collectionBehavior =
        NSWindowCollectionBehaviorMoveToActiveSpace | NSWindowCollectionBehaviorFullScreenAuxiliary;
    [window standardWindowButton:NSWindowMiniaturizeButton].hidden = YES;
    [window standardWindowButton:NSWindowZoomButton].hidden = YES;
    [window setContentSize:content];

    NSVisualEffectView *root =
        [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, content.width, content.height)];
    root.material = NSVisualEffectMaterialHUDWindow;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateActive;

    // `shown` is the whole card; the capture sits inside its margin.
    const NSRect cardFrame = NSMakeRect(floor((content.width - shown.width) / 2), barHeight + 8,
                                        shown.width, shown.height);
    const CGFloat pixel = fit / scale;
    const CGFloat inset = backdrops->margin * pixel;
    const NSRect imageFrame = NSInsetRect(cardFrame, inset, inset);
    NSView *cardView = [[NSView alloc] initWithFrame:cardFrame];
    CALayer *card = [CALayer layer];
    cardView.layer = card;
    cardView.wantsLayer = YES;
    card.contentsGravity = kCAGravityResize;
    card.cornerRadius = 10;
    card.masksToBounds = YES;
    [root addSubview:cardView];
    window.card = card;
    window.backdropImages = backdropImages;
    window.swatches = swatches;
    NSView *shadow = [[NSView alloc] initWithFrame:imageFrame];
    CALayer *shadowLayer = [CALayer layer];
    shadow.layer = shadowLayer;  // layer-hosting: assigned before wantsLayer
    shadow.wantsLayer = YES;
    shadowLayer.shadowColor = NSColor.blackColor.CGColor;
    shadowLayer.shadowOpacity = 0.4f;
    shadowLayer.shadowRadius = inset * 0.36;
    shadowLayer.shadowOffset = CGSizeMake(0, -inset * 0.16);
    CGPathRef path = CGPathCreateWithRect(CGRectMake(0, 0, imageFrame.size.width, imageFrame.size.height), NULL);
    shadowLayer.shadowPath = path;
    CGPathRelease(path);

    CALayer *picture = [CALayer layer];
    picture.frame = CGRectMake(0, 0, imageFrame.size.width, imageFrame.size.height);
    picture.contents = (__bridge id)image;
    picture.contentsGravity = kCAGravityResize;
    picture.minificationFilter = kCAFilterTrilinear;
    picture.cornerRadius = backdrops->radius * pixel;
    picture.masksToBounds = YES;
    [shadowLayer addSublayer:picture];
    *outPicture = picture;
    [root addSubview:shadow];

    [label setFrameOrigin:NSMakePoint(margin, floor((barHeight - label.frame.size.height) / 2))];
    [root addSubview:label];

    CGFloat left = NSMaxX(label.frame) + 24;
    for (NSButton *swatch in swatches) {
        [swatch setFrameOrigin:NSMakePoint(left, floor((barHeight - 24) / 2))];
        [root addSubview:swatch];
        left += 32;
    }

    CGFloat right = content.width - margin;
    for (NSButton *button in buttons.reverseObjectEnumerator) {
        const NSSize size = button.frame.size;
        right -= size.width;
        [button setFrameOrigin:NSMakePoint(right, floor((barHeight - size.height) / 2))];
        [root addSubview:button];
        right -= gap;
    }
    window.contentView = root;
    window.defaultButtonCell = copy.cell;
    return window;
}

int32_t bs_preview(const uint8_t *before, size_t before_len, const uint8_t *after, size_t after_len,
                   uint32_t width, uint32_t height, const BsRect *marks, size_t mark_count,
                   const uint8_t *backdrop_rgba, size_t backdrop_len, const BsBackdrops *backdrops, int32_t *backdrop) {
    if (!BSValidPixels(before, before_len, width, height)) return BS_PREVIEW_DISCARD;
    if (!BSValidPixels(after, after_len, width, height)) return BS_PREVIEW_DISCARD;
    if (!marks && mark_count > 0) return BS_PREVIEW_DISCARD;
    if (!backdrop_rgba || !backdrops || !backdrop) return BS_PREVIEW_DISCARD;
    const size_t each = (size_t)backdrops->width * backdrops->height * 4;
    if (each == 0 || backdrop_len != each * backdrops->count) return BS_PREVIEW_DISCARD;
    if (*backdrop < -1 || *backdrop >= (int32_t)backdrops->count) *backdrop = -1;
    @autoreleasepool {
        [NSApplication sharedApplication];
        CGImageRef image = BSCreateImage(before, before_len, width, height);
        CGImageRef redacted = BSCreateImage(after, after_len, width, height);
        NSScreen *screen = NSScreen.screens.firstObject;
        const NSPoint mouse = NSEvent.mouseLocation;
        for (NSScreen *candidate in NSScreen.screens) {
            if (NSMouseInRect(mouse, candidate.frame, NO)) screen = candidate;
        }
        if (!image || !redacted || !screen) {
            CGImageRelease(image);
            CGImageRelease(redacted);
            return BS_PREVIEW_DISCARD;
        }

        const NSRect visible = screen.visibleFrame;
        NSMutableArray *backdropImages = [NSMutableArray array];
        for (uint32_t i = 0; i < backdrops->count; i++) {
            CGImageRef one = BSCreateImage(backdrop_rgba + each * i, each, backdrops->width, backdrops->height);
            if (one) [backdropImages addObject:CFBridgingRelease(one)];
        }
        if (backdropImages.count != backdrops->count) *backdrop = -1;
        CALayer *picture = nil;
        BSPreviewWindow *window =
            BSCreatePreview(image, (uint32_t)mark_count, visible, screen.backingScaleFactor,
                            backdropImages, backdrops, &picture);
        [window showBackdrop:*backdrop];
        CGImageRelease(image);
        [window setFrameOrigin:NSMakePoint(floor(NSMidX(visible) - window.frame.size.width / 2),
                                           floor(NSMidY(visible) - window.frame.size.height / 2))];
        BSRememberFrontApp();
        BSActivate();
        [window makeKeyAndOrderFront:nil];
        [window orderFrontRegardless];
        BSAnimateMarks(picture, redacted, marks, mark_count, picture.bounds.size.width / width);
        CGImageRelease(redacted);

        while (!window.done && !BSPendingQuit) {
            BSPump(NSDate.distantFuture);
            if (BSPendingCapture) {  // One review at a time: bring this one back instead.
                BSPendingCapture = 0;
                BSActivate();
                [window makeKeyAndOrderFront:nil];
            }
        }

        const int32_t decision = window.done ? window.decision : BS_PREVIEW_DISCARD;
        *backdrop = window.backdrop;
        window.done = YES;
        [window orderOut:nil];
        [window close];
        BSRestoreFrontApp();
        return decision;
    }
}

int32_t bs_clipboard_write_png(const uint8_t *png, size_t len) {
    static const uint8_t signature[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
    if (!png || len <= sizeof signature || memcmp(png, signature, sizeof signature) != 0) return 0;
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:png length:len];
        if (!data) return 0;
        NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
        [pasteboard clearContents];
        return [pasteboard setData:data forType:NSPasteboardTypePNG] ? 1 : 0;
    }
}
