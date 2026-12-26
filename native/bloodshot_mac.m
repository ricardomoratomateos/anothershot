// Thin macOS adapter for bloodshot_mac.h. No business logic lives here.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ServiceManagement/ServiceManagement.h>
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

@interface BSAppTarget : NSObject <NSMenuItemValidation>
- (void)capture:(NSMenuItem *)sender;
- (void)toggleLogin:(id)sender;
- (void)quit:(id)sender;
@end

@implementation BSAppTarget
- (void)capture:(NSMenuItem *)sender {
    BSRequest((int32_t)sender.tag);
}
- (void)toggleLogin:(id)sender {
    (void)sender;
    SMAppService *service = SMAppService.mainAppService;
    NSError *error = nil;
    const BOOL ok = service.status == SMAppServiceStatusEnabled ? [service unregisterAndReturnError:&error]
                                                                : [service registerAndReturnError:&error];
    if (!ok) NSLog(@"bloodshot: open at login: %@", error.localizedDescription);
    // macOS can hold the change until the user approves it there.
    if (!ok || service.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(toggleLogin:)) {
        item.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn
                                                                                     : NSControlStateValueOff;
    }
    return YES;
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
    {BS_EVENT_CAPTURE_SCROLL, kVK_ANSI_6, @"Capture scrolling area ⌥⇧6"},
};
static const size_t BSCommandCount = sizeof BSCommands / sizeof BSCommands[0];

static BSAppTarget *BSTarget = nil;
static NSStatusItem *BSStatus = nil;

// Set while a scrolling capture runs: hotkeys then only finish or cancel it.
static int32_t *BSScrollDecision = NULL;
static const UInt32 BSScrollDoneKey = 100;
static const UInt32 BSScrollCancelKey = 101;

static OSStatus BSHotKeyPressed(EventHandlerCallRef next, EventRef event, void *context) {
    (void)next;
    (void)context;
    @autoreleasepool {
        EventHotKeyID identifier;
        const OSStatus status = GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                                                  sizeof identifier, NULL, &identifier);
        if (status != noErr) return status;
        if (BSScrollDecision) {
            if (identifier.id == BSScrollDoneKey || identifier.id == BS_EVENT_CAPTURE_SCROLL) *BSScrollDecision = BS_SCROLL_DONE;
            if (identifier.id == BSScrollCancelKey) *BSScrollDecision = BS_SCROLL_CANCELLED;
            BSWake();
            return noErr;
        }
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
    if ([NSBundle.mainBundle.bundlePath hasSuffix:@".app"]) {
        NSMenuItem *login = [menu addItemWithTitle:@"Open at login" action:@selector(toggleLogin:) keyEquivalent:@""];
        login.target = BSTarget;
        [menu addItem:NSMenuItem.separatorItem];
    }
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

void bs_screen_access_open_settings(void) {
    @autoreleasepool {
        NSString *pane = @"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture";
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:pane]];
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

static SCShareableContent *BSShareableContent(BOOL onScreenOnly, NSDate *deadline) {
    return BSAwait(deadline, ^(BSFinish finish) {
      [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                                 onScreenWindowsOnly:onScreenOnly
                                                   completionHandler:^(SCShareableContent *content, NSError *error) {
                                                     finish(content, error);
                                                   }];
    });
}

// `source` is in points, relative to the filter's content. CGRectNull = all of it.
static id BSCaptureArea(SCContentFilter *filter, CGRect source, size_t width, size_t height, NSDate *deadline) {
    if (width == 0 || height == 0 || width > BSMaxSide || height > BSMaxSide) return nil;

    SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
    if (!CGRectIsNull(source)) configuration.sourceRect = source;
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

static id BSCaptureSized(SCContentFilter *filter, size_t width, size_t height, NSDate *deadline) {
    return BSCaptureArea(filter, CGRectNull, width, height, deadline);
}

// Everything on a display except Bloodshot's own windows.
static SCContentFilter *BSDisplayFilter(SCShareableContent *content, CGDirectDisplayID displayID) {
    SCDisplay *display = nil;
    for (SCDisplay *candidate in content.displays) {
        if (candidate.displayID == displayID) display = candidate;
    }
    if (!display) return nil;
    NSMutableArray<SCRunningApplication *> *own = [NSMutableArray array];
    for (SCRunningApplication *application in content.applications) {
        if (application.processID == NSProcessInfo.processInfo.processIdentifier) [own addObject:application];
    }
    return [[SCContentFilter alloc] initWithDisplay:display excludingApplications:own exceptingWindows:@[]];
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
        for (SCWindow *window in BSShareableContent(YES, deadline).windows) {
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
        for (SCWindow *window in BSShareableContent(NO, deadline).windows) {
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
        SCContentFilter *filter = BSDisplayFilter(BSShareableContent(YES, deadline), displayID);
        if (!filter) return BSStoreCapture(nil);
        return BSStoreCapture(BSCaptureFiltered(filter, deadline));
    }
}

#pragma mark - Scrolling capture

@interface BSScrollSession : NSObject
@property(nonatomic, strong) SCContentFilter *filter;
@property(nonatomic) CGRect source;  // points, relative to the display
@property(nonatomic) CGFloat scale;
@property(nonatomic, strong) NSPanel *outline;
@property(nonatomic, strong) NSPanel *bar;
@property(nonatomic, strong) NSTextField *status;
- (void)done:(id)sender;
- (void)cancel:(id)sender;
@end

static BSScrollSession *BSScroll = nil;
static int32_t BSScrollAnswer = BS_SCROLL_GO_ON;
static EventHotKeyRef BSScrollKeys[2] = {NULL, NULL};

@implementation BSScrollSession
- (void)done:(id)sender {
    (void)sender;
    BSScrollAnswer = BS_SCROLL_DONE;
}
- (void)cancel:(id)sender {
    (void)sender;
    BSScrollAnswer = BS_SCROLL_CANCELLED;
}
@end

static NSPanel *BSFloatingPanel(NSRect frame) {
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.releasedWhenClosed = NO;
    panel.level = NSStatusWindowLevel;
    panel.hidesOnDeactivate = NO;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    return panel;
}

// The outline runs just outside `area` (AppKit coordinates).
static NSPanel *BSScrollOutline(NSRect area) {
    NSPanel *panel = BSFloatingPanel(NSInsetRect(area, -4, -4));
    panel.ignoresMouseEvents = YES;
    NSView *view = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint, panel.frame.size}];
    view.wantsLayer = YES;
    view.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.9].CGColor;
    view.layer.borderWidth = 3;
    view.layer.cornerRadius = 6;
    panel.contentView = view;
    return panel;
}

// Below the area, above it, or over its bottom edge when it fills the screen.
static NSPanel *BSScrollBar(BSScrollSession *session, NSRect area, NSRect visible) {
    const NSSize size = NSMakeSize(430, 48);
    CGFloat y = NSMinY(area) - size.height - 14;
    if (y < NSMinY(visible)) y = NSMaxY(area) + 14;
    if (y + size.height > NSMaxY(visible)) y = MAX(NSMinY(visible), NSMinY(area)) + 14;
    const CGFloat x = MIN(MAX(NSMidX(area) - size.width / 2, NSMinX(visible) + 8), NSMaxX(visible) - size.width - 8);
    NSPanel *panel = BSFloatingPanel(NSMakeRect(floor(x), floor(y), size.width, size.height));
    NSVisualEffectView *root = [[NSVisualEffectView alloc] initWithFrame:(NSRect){NSZeroPoint, size}];
    root.material = NSVisualEffectMaterialHUDWindow;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateActive;
    root.wantsLayer = YES;
    root.layer.cornerRadius = size.height / 2;
    root.layer.masksToBounds = YES;

    CGFloat right = size.width - 10;
    NSArray<NSArray *> *actions = 
        @[ @[ @"Done ↩", @"done:" ], @[ @"Cancel esc", @"cancel:" ] ];
    for (NSArray<NSString *> *action in actions) {
        NSButton *button = [NSButton buttonWithTitle:action[0] target:session action:NSSelectorFromString(action[1])];
        if (@available(macOS 26.0, *)) button.bezelStyle = NSBezelStyleGlass;
        [button sizeToFit];
        right -= button.frame.size.width;
        [button setFrameOrigin:NSMakePoint(right, floor((size.height - button.frame.size.height) / 2))];
        [root addSubview:button];
        right -= 6;
    }
    NSTextField *status = [NSTextField labelWithString:@"Scroll down slowly"];
    status.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
    status.lineBreakMode = NSLineBreakByTruncatingTail;
    status.frame = NSMakeRect(20, floor((size.height - 17) / 2), right - 28, 17);
    [root addSubview:status];
    session.status = status;
    panel.contentView = root;
    panel.hasShadow = YES;
    return panel;
}

int32_t bs_scroll_begin(const BsRect *region) {
    if (!region || BSScroll || !(region->w >= 1) || !(region->h >= 1)) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        const CGFloat primary = NSScreen.screens.firstObject.frame.size.height;
        const NSRect chosen = NSMakeRect(region->x, primary - region->y - region->h, region->w, region->h);
        // One display only: the one with the centre of the area.
        NSScreen *screen = nil;
        for (NSScreen *candidate in NSScreen.screens) {
            if (NSPointInRect(NSMakePoint(NSMidX(chosen), NSMidY(chosen)), candidate.frame)) screen = candidate;
        }
        if (!screen) return 0;
        const NSRect area = NSIntersectionRect(chosen, screen.frame);
        BSScrollSession *session = [[BSScrollSession alloc] init];
        session.source = CGRectMake(area.origin.x - screen.frame.origin.x, NSMaxY(screen.frame) - NSMaxY(area),
                                    area.size.width, area.size.height);
        session.outline = BSScrollOutline(area);
        session.bar = BSScrollBar(session, area, screen.visibleFrame);
        // Shown before the filter is made: Bloodshot is only excluded once it has windows on screen.
        [session.outline orderFrontRegardless];
        [session.bar orderFrontRegardless];
        BSRestoreFrontApp();  // the app below has to receive the scrolling
        BSPumpFor(BSRepaintDelay);
        const CGDirectDisplayID displayID = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        session.filter = BSDisplayFilter(BSShareableContent(YES, BSCaptureDeadline()), displayID);
        session.scale = session.filter.pointPixelScale;
        if (!session.filter) {
            [session.outline orderOut:nil];
            [session.bar orderOut:nil];
            return 0;
        }
        BSScroll = session;
        BSScrollAnswer = BS_SCROLL_GO_ON;
        BSScrollDecision = &BSScrollAnswer;
        // Plain keys, taken only while the capture runs, because Bloodshot has no focus.
        const UInt32 keys[2][2] = {{kVK_Return, BSScrollDoneKey}, {kVK_Escape, BSScrollCancelKey}};
        for (size_t i = 0; i < 2; i++) {
            const EventHotKeyID identifier = {.signature = 'BSht', .id = keys[i][1]};
            RegisterEventHotKey(keys[i][0], 0, identifier, GetApplicationEventTarget(), 0, &BSScrollKeys[i]);
        }
        return 1;
    }
}

uint64_t bs_scroll_capture(void) {
    if (!BSScroll) return 0;
    @autoreleasepool {
        id image = BSCaptureArea(BSScroll.filter, BSScroll.source,
                                 (size_t)llround(BSScroll.source.size.width * BSScroll.scale),
                                 (size_t)llround(BSScroll.source.size.height * BSScroll.scale), BSCaptureDeadline());
        return image ? BSStore([[BSImage alloc] initWithCGImage:(__bridge CGImageRef)image]) : 0;
    }
}

int32_t bs_scroll_poll(uint32_t rows, int32_t lost) {
    if (!BSScroll || BSPendingQuit) return BS_SCROLL_CANCELLED;
    @autoreleasepool {
        NSString *text = lost ? @"Too fast. Scroll back up"
                              : [NSString stringWithFormat:@"Scroll down · %u px", rows];
        if (![BSScroll.status.stringValue isEqualToString:text]) {
            BSScroll.status.stringValue = text;
            BSScroll.status.textColor = lost ? NSColor.systemOrangeColor : NSColor.labelColor;
        }
        BSPumpFor(0.01);
        BSPendingCapture = 0;  // one capture at a time
        return BSScrollAnswer;
    }
}

void bs_scroll_end(void) {
    if (!BSScroll) return;
    @autoreleasepool {
        BSScrollDecision = NULL;
        for (size_t i = 0; i < 2; i++) {
            if (BSScrollKeys[i]) UnregisterEventHotKey(BSScrollKeys[i]);
            BSScrollKeys[i] = NULL;
        }
        [BSScroll.outline orderOut:nil];
        [BSScroll.bar orderOut:nil];
        BSScroll = nil;
    }
}

#pragma mark - Images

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

static CGColorRef BSInkColor(uint32_t rgb, CGFloat alpha) CF_RETURNS_RETAINED {
    return CGColorCreateSRGB((rgb >> 16 & 255) / 255.0, (rgb >> 8 & 255) / 255.0, (rgb & 255) / 255.0, alpha);
}

static NSColor *BSInk(uint32_t rgb) {
    CGColorRef color = BSInkColor(rgb, 1);
    NSColor *ink = [NSColor colorWithCGColor:color];
    CGColorRelease(color);
    return ink;
}

// Black or white, whichever reads better on `rgb`.
static NSColor *BSContrast(uint32_t rgb) {
    const double light = 0.299 * (rgb >> 16 & 255) + 0.587 * (rgb >> 8 & 255) + 0.114 * (rgb & 255);
    return light > 170 ? NSColor.blackColor : NSColor.whiteColor;
}

// A solid arrow that widens from the tail to the head.
static CGPathRef BSArrowPath(CGPoint from, CGPoint to, CGFloat stroke) CF_RETURNS_RETAINED {
    const CGFloat length = MAX(1, hypot(to.x - from.x, to.y - from.y));
    const CGFloat head = MIN(stroke * 5, length * 0.6);
    const CGFloat ux = (to.x - from.x) / length, uy = (to.y - from.y) / length;
    CGPoint (^at)(CGFloat, CGFloat) = ^(CGFloat along, CGFloat side) {
      return CGPointMake(from.x + ux * along - uy * side, from.y + uy * along + ux * side);
    };
    const CGPoint points[7] = {at(0, stroke * 0.25),
                               at(length - head * 0.85, stroke * 0.7),
                               at(length - head, head * 0.5),
                               at(length, 0),
                               at(length - head, -head * 0.5),
                               at(length - head * 0.85, -stroke * 0.7),
                               at(0, -stroke * 0.25)};
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddLines(path, NULL, points, 7);
    CGPathCloseSubpath(path);
    return path;
}

static CGPathRef BSBoxPath(CGPoint from, CGPoint to, CGFloat stroke) CF_RETURNS_RETAINED {
    const CGRect rect = CGRectMake(MIN(from.x, to.x), MIN(from.y, to.y), fabs(to.x - from.x), fabs(to.y - from.y));
    const CGFloat radius = MIN(stroke * 2, MIN(rect.size.width, rect.size.height) / 2);
    return CGPathCreateWithRoundedRect(rect, radius, radius, NULL);
}

static NSFont *BSNoteFont(CGFloat stroke) {
    NSFont *font = [NSFont systemFontOfSize:stroke * 4.5 weight:NSFontWeightSemibold];
    NSFontDescriptor *rounded = [font.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
    return (rounded ? [NSFont fontWithDescriptor:rounded size:font.pointSize] : nil) ?: font;
}

static NSSize BSNotePadding(CGFloat stroke) {
    return NSMakeSize(stroke * 2, stroke * 0.9);
}

// Puts a premultiplied layer over straight RGBA pixels. Both have a top-left origin.
static void BSComposite(uint8_t *rgba, uint32_t width, const uint8_t *layer, size_t row_bytes, CGRect area) {
    const size_t left = (size_t)area.origin.x, top = (size_t)area.origin.y;
    for (size_t y = 0; y < (size_t)area.size.height; y++) {
        const uint8_t *over = layer + y * row_bytes;
        uint8_t *under = rgba + ((top + y) * width + left) * 4;
        for (size_t x = 0; x < (size_t)area.size.width; x++, over += 4, under += 4) {
            if (over[3] == 0) continue;
            const double keep = under[3] / 255.0 * (255 - over[3]) / 255.0;
            const double alpha = over[3] / 255.0 + keep;
            for (int c = 0; c < 3; c++) under[c] = (uint8_t)MIN(255, lround((over[c] + under[c] * keep) / alpha));
            under[3] = (uint8_t)MIN(255, lround(alpha * 255));
        }
    }
}

static NSAttributedString *BSNote(const BsMark *mark, NSString *text, CGFloat stroke) {
    const BOOL plain = mark->tool == BS_TOOL_TEXT && !mark->filled;
    NSMutableDictionary *look = [@{NSFontAttributeName : BSNoteFont(stroke),
                                   NSForegroundColorAttributeName : plain ? BSInk(mark->rgb) : BSContrast(mark->rgb)} mutableCopy];
    if (plain) {  // a halo keeps it readable on any capture
        NSShadow *halo = [[NSShadow alloc] init];
        halo.shadowColor = [BSContrast(mark->rgb) isEqual:NSColor.whiteColor] && mark->rgb == 0x1C1C1E
                               ? [NSColor colorWithWhite:1 alpha:0.8]
                               : [NSColor colorWithWhite:0 alpha:0.55];
        halo.shadowBlurRadius = stroke * 0.8;
        look[NSShadowAttributeName] = halo;
    }
    NSString *words = mark->tool == BS_TOOL_STEP ? [NSString stringWithFormat:@"%u", mark->number] : text;
    return [[NSAttributedString alloc] initWithString:words ?: @"" attributes:look];
}

// The outline in image pixels. For plain text it is only the area that a click can hit.
static CGPathRef BSMarkPath(const BsMark *mark, NSSize note, CGFloat stroke) CF_RETURNS_RETAINED {
    const CGPoint from = CGPointMake(mark->from_x, mark->from_y);
    const CGPoint to = CGPointMake(mark->to_x, mark->to_y);
    if (mark->tool == BS_TOOL_ARROW) return BSArrowPath(from, to, stroke);
    if (mark->tool == BS_TOOL_BOX) return BSBoxPath(from, to, stroke);
    if (mark->tool == BS_TOOL_STEP) {
        const CGFloat radius = MAX(note.height, note.width + stroke * 2) / 2 + stroke * 0.4;
        return CGPathCreateWithEllipseInRect(CGRectMake(from.x - radius, from.y - radius, radius * 2, radius * 2), NULL);
    }
    const NSSize pad = BSNotePadding(stroke);
    const CGRect label = CGRectMake(from.x, from.y, note.width + pad.width * 2, note.height + pad.height * 2);
    return CGPathCreateWithRoundedRect(label, stroke * 1.6, stroke * 1.6, NULL);
}

// Draws one annotation on a transparent bitmap that covers `area` (image pixels, returned).
// NULL when nothing of it is inside `limit`.
static CGContextRef BSDrawMark(const BsMark *mark, NSString *text, CGFloat base, CGRect limit, CGRect *area) {
    const CGFloat stroke = base * mark->scale;
    NSAttributedString *note = BSNote(mark, text, stroke);
    const NSSize size = note.size;
    CGPathRef path = BSMarkPath(mark, size, stroke);
    const CGRect shape = CGPathGetBoundingBox(path);
    *area = CGRectIntersection(CGRectIntegral(CGRectInset(shape, -stroke * 4, -stroke * 4)), limit);
    CGContextRef context = NULL;
    if (!CGRectIsEmpty(*area)) {
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        context = CGBitmapContextCreate(NULL, (size_t)area->size.width, (size_t)area->size.height, 8, 0, space,
                                        (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(space);
    }
    if (!context) {
        CGPathRelease(path);
        return NULL;
    }
    CGContextTranslateCTM(context, 0, area->size.height);
    CGContextScaleCTM(context, 1, -1);
    CGContextTranslateCTM(context, -area->origin.x, -area->origin.y);
    if (mark->tool != BS_TOOL_TEXT || mark->filled) {
        CGColorRef shade = CGColorCreateSRGB(0, 0, 0, 0.4);
        CGColorRef ink = BSInkColor(mark->rgb, 1);
        CGContextSaveGState(context);
        CGContextSetShadowWithColor(context, CGSizeMake(0, -stroke * 0.4), stroke * 1.4, shade);
        CGContextAddPath(context, path);
        if (mark->tool == BS_TOOL_BOX) {
            CGContextSetStrokeColorWithColor(context, ink);
            CGContextSetLineWidth(context, stroke);
            CGContextStrokePath(context);
        } else {
            CGContextSetFillColorWithColor(context, ink);
            CGContextFillPath(context);
        }
        CGContextRestoreGState(context);
        CGColorRelease(shade);
        CGColorRelease(ink);
    }
    CGPathRelease(path);
    if (note.length > 0) {
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:YES];
        [note drawAtPoint:NSMakePoint(CGRectGetMidX(shape) - size.width / 2, CGRectGetMidY(shape) - size.height / 2)];
        [NSGraphicsContext restoreGraphicsState];
    }
    return context;
}

// An annotation in the review: its own layer, so that it can be dragged.
@interface BSItem : NSObject
@property(nonatomic) BsMark mark;
@property(nonatomic, copy) NSString *text;
@property(nonatomic, strong) CALayer *layer;
@end

@implementation BSItem
@end

// nil when the marks or their texts make no sense.
static NSArray<BSItem *> *BSReadItems(const BsMark *marks, size_t count, const uint8_t *text, size_t text_len) {
    if (!marks && count > 0) return nil;
    NSMutableArray<BSItem *> *items = [NSMutableArray array];
    size_t used = 0;
    for (size_t i = 0; i < count; i++) {
        BSItem *item = [[BSItem alloc] init];
        item.mark = marks[i];
        item.text = @"";
        const size_t length = marks[i].text_len;
        if (marks[i].tool < BS_TOOL_ARROW || marks[i].tool > BS_TOOL_TEXT || !(marks[i].scale > 0)) return nil;
        if (length > text_len - used) return nil;
        if (length > 0) item.text = [[NSString alloc] initWithBytes:text + used length:length encoding:NSUTF8StringEncoding];
        if (!item.text) return nil;
        used += length;
        [items addObject:item];
    }
    return items;
}

int32_t bs_draw_marks(uint8_t *rgba, size_t len, uint32_t width, uint32_t height, const BsMark *marks,
                      size_t mark_count, const uint8_t *text, size_t text_len, double stroke) {
    if (!BSValidPixels(rgba, len, width, height) || !(stroke > 0)) return 0;
    @autoreleasepool {
        NSArray<BSItem *> *items = BSReadItems(marks, mark_count, text, text_len);
        if (!items) return 0;
        for (BSItem *item in items) {
            const BsMark mark = item.mark;
            CGRect area;
            CGContextRef drawn = BSDrawMark(&mark, item.text, stroke, CGRectMake(0, 0, width, height), &area);
            if (!drawn) continue;
            BSComposite(rgba, width, CGBitmapContextGetData(drawn), CGBitmapContextGetBytesPerRow(drawn), area);
            CGContextRelease(drawn);
        }
        return 1;
    }
}

static const uint32_t BSPalette[] = {0xFA3338, 0xFF9500, 0xFFD60A, 0x34C759, 0x0A84FF, 0xFFFFFF, 0x1C1C1E};
static const size_t BSPaletteCount = sizeof BSPalette / sizeof BSPalette[0];
static const double BSScales[] = {0.7, 1.0, 1.6};

@interface BSPreviewWindow : NSWindow <NSWindowDelegate, NSTextFieldDelegate>
@property(nonatomic) int32_t decision;
@property(nonatomic) BOOL done;
@property(nonatomic) BsMark mark;
@property(nonatomic) int32_t queued;    // decided while a text was open: delivered after its mark. -1 = none
@property(nonatomic) CGFloat stroke;    // image pixels
@property(nonatomic) CGFloat pointsPerPixel;
@property(nonatomic, strong) NSSegmentedControl *tools;
@property(nonatomic, copy) NSArray<NSButton *> *inks;
@property(nonatomic, strong) NSSegmentedControl *sizes;
@property(nonatomic, strong) NSButton *fill;
@property(nonatomic) BsMark style;  // rgb, scale and filled for the next annotation
@property(nonatomic, weak) NSView *board;            // the picture view
@property(nonatomic, strong) CALayer *marksLayer;    // annotations, over the picture
@property(nonatomic, copy) NSArray<BSItem *> *items;
@property(nonatomic) NSInteger selected;             // an index in items, or -1
@property(nonatomic) BOOL selectsNew;                // the next update brings a new annotation
@property(nonatomic, strong) CAShapeLayer *halo;     // around the selected one
@property(nonatomic, strong) NSTextField *note;      // the text being typed
@property(nonatomic) CGPoint notePoint;              // image pixels
@property(nonatomic) NSInteger noteIndex;            // the annotation being rewritten, or -1
@property(nonatomic, copy) NSString *noteText;       // goes with the next MARK or EDIT
@property(nonatomic, strong) CALayer *picture;
@property(nonatomic, strong) NSTextField *label;
@property(nonatomic) int32_t backdrop;  // -1 = none
@property(nonatomic, copy) NSArray *backdropImages;
@property(nonatomic, strong) CALayer *card;
@property(nonatomic, copy) NSArray<NSButton *> *swatches;  // the first one is "none"
- (void)showBackdrop:(int32_t)index;
- (void)pickBackdrop:(NSButton *)sender;
- (void)finish:(int32_t)decision;
- (void)copyCapture:(id)sender;
- (void)saveCapture:(id)sender;
- (void)copyText:(id)sender;
- (void)pinCapture:(id)sender;
- (void)discardCapture:(id)sender;
- (void)undoMark:(id)sender;
- (void)openNoteAt:(NSPoint)point;
- (void)rewrite:(NSInteger)index;
- (NSInteger)itemAt:(NSPoint)point;
- (void)select:(NSInteger)index;
- (void)deleteSelected;
- (void)moveSelected:(NSSize)offset commit:(BOOL)commit;
- (void)showItems:(NSArray<BSItem *> *)items;
- (void)showStyle;
- (void)pickTool:(id)sender;
- (void)pickInk:(NSButton *)sender;
- (void)pickSize:(id)sender;
- (void)toggleFill:(id)sender;
- (void)closeNote:(BOOL)keep;
@end

static NSString *const BSToolKeys = @"harnt";  // in BS_TOOL_* order

@implementation BSPreviewWindow
- (BOOL)canBecomeKeyWindow {
    return YES;
}
- (void)finish:(int32_t)decision {
    if (self.note) {
        const BOOL keep = decision != BS_PREVIEW_DISCARD;
        [self closeNote:keep];
        if (self.done) {  // the text goes first
            if (decision != BS_PREVIEW_MARK) self.queued = decision;
            return;
        }
    }
    if (self.done) return;
    self.decision = decision;
    self.done = YES;
    BSWake();
}
- (void)undoMark:(id)sender {
    (void)sender;
    if (self.note) {
        [self closeNote:NO];
    } else {
        self.selected = -1;
        [self finish:BS_PREVIEW_UNDO];
    }
}
// Looks and size of the text being typed, as it will end up in the capture.
- (void)styleNote {
    BsMark mark = self.style;
    mark.tool = BS_TOOL_TEXT;
    const CGFloat stroke = self.stroke * mark.scale * self.pointsPerPixel;
    const NSSize pad = BSNotePadding(stroke);
    NSString *typed = self.note.currentEditor.string ?: self.note.stringValue;
    NSString *hint = @"Text";
    const NSSize size = BSNote(&mark, typed.length > 0 ? typed : hint, stroke).size;
    NSColor *ink = mark.filled ? BSContrast(mark.rgb) : BSInk(mark.rgb);
    self.note.font = BSNoteFont(stroke);
    self.note.textColor = ink;
    self.note.placeholderAttributedString =
        [[NSAttributedString alloc] initWithString:hint
                                        attributes:@{NSFontAttributeName : self.note.font,
                                                     NSForegroundColorAttributeName : [ink colorWithAlphaComponent:0.5]}];
    NSTextView *editor = (NSTextView *)self.note.currentEditor;
    editor.textColor = ink;
    editor.font = self.note.font;
    editor.insertionPointColor = ink;
    NSView *label = self.note.superview;
    const CGFloat height = size.height + pad.height * 2;
    const CGFloat x = self.notePoint.x * self.pointsPerPixel;
    const CGFloat top = self.board.bounds.size.height - self.notePoint.y * self.pointsPerPixel;
    // A little spare width, or the field scrolls while typing.
    label.frame = NSMakeRect(x, top - height, size.width + pad.width * 2 + 6, height);
    self.note.frame = NSMakeRect(pad.width - 2, pad.height, size.width + 10, size.height);
    label.layer.backgroundColor = mark.filled ? BSInk(mark.rgb).CGColor : [NSColor colorWithWhite:0.5 alpha:0.18].CGColor;
    label.layer.cornerRadius = stroke * 1.6;
}
- (void)controlTextDidChange:(NSNotification *)notification {
    (void)notification;
    [self styleNote];
}
- (void)openNote:(NSString *)text {
    NSView *label = [[NSView alloc] init];
    label.wantsLayer = YES;
    NSTextField *note = [NSTextField textFieldWithString:text];
    note.bezeled = NO;
    note.drawsBackground = NO;
    note.focusRingType = NSFocusRingTypeNone;
    note.delegate = self;
    [label addSubview:note];
    [self.board addSubview:label];
    self.note = note;
    [self styleNote];
    [self makeFirstResponder:note];
    [self styleNote];  // the editor exists now
}
- (void)openNoteAt:(NSPoint)point {
    const CGFloat stroke = self.stroke * self.style.scale;
    const NSSize pad = BSNotePadding(stroke);
    const CGFloat height = [[NSAttributedString alloc] initWithString:@"X"
                                                           attributes:@{NSFontAttributeName : BSNoteFont(stroke)}].size.height;
    // The text starts at the click, centred on it.
    self.notePoint = CGPointMake(point.x / self.pointsPerPixel - pad.width,
                                 (self.board.bounds.size.height - point.y) / self.pointsPerPixel - pad.height - height / 2);
    self.noteIndex = -1;
    [self openNote:@""];
}
- (void)rewrite:(NSInteger)index {
    BSItem *item = self.items[(NSUInteger)index];
    self.notePoint = CGPointMake(item.mark.from_x, item.mark.from_y);
    self.noteIndex = index;
    item.layer.hidden = YES;
    self.halo.hidden = YES;
    [self openNote:item.text];
}
- (void)closeNote:(BOOL)keep {
    NSTextField *note = self.note;
    if (!note) return;
    self.note = nil;  // first: resigning calls back
    NSString *text = [note.currentEditor.string ?: note.stringValue
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    [self makeFirstResponder:nil];
    [note.superview removeFromSuperview];
    const NSInteger index = self.noteIndex;
    if (index >= 0) {
        self.items[(NSUInteger)index].layer.hidden = NO;
        self.halo.hidden = NO;
    }
    if (!keep || (text.length == 0 && index < 0)) return;
    if (text.length == 0) {
        [self deleteSelected];
        return;
    }
    BsMark mark = self.style;
    mark.from_x = mark.to_x = self.notePoint.x;
    mark.from_y = mark.to_y = self.notePoint.y;
    mark.tool = BS_TOOL_TEXT;
    mark.index = (uint32_t)MAX(0, index);
    self.mark = mark;
    self.noteText = text;
    self.selectsNew = index < 0;
    [self finish:index < 0 ? BS_PREVIEW_MARK : BS_PREVIEW_EDIT];
}
- (NSPoint)viewPoint:(CGPoint)pixel {
    return NSMakePoint(pixel.x * self.pointsPerPixel, self.board.bounds.size.height - pixel.y * self.pointsPerPixel);
}
// The topmost annotation under a point of the board, or -1.
- (NSInteger)itemAt:(NSPoint)point {
    const CGPoint pixel = CGPointMake(point.x / self.pointsPerPixel,
                                      (self.board.bounds.size.height - point.y) / self.pointsPerPixel);
    const CGFloat reach = 12 / self.pointsPerPixel;  // thin lines need some help
    for (NSInteger i = (NSInteger)self.items.count - 1; i >= 0; i--) {
        BSItem *item = self.items[(NSUInteger)i];
        const BsMark mark = item.mark;
        const CGFloat stroke = self.stroke * mark.scale;
        CGPathRef path = BSMarkPath(&mark, BSNote(&mark, item.text, stroke).size, stroke);
        CGPathRef edge = CGPathCreateCopyByStrokingPath(path, NULL, MAX(reach, stroke), kCGLineCapRound, kCGLineJoinRound, 2);
        const BOOL hit = CGPathContainsPoint(edge, NULL, pixel, false) ||
                         (mark.tool != BS_TOOL_BOX && CGPathContainsPoint(path, NULL, pixel, false));
        CGPathRelease(edge);
        CGPathRelease(path);
        if (hit) return i;
    }
    return -1;
}
- (void)showStyle {
    const BsMark style = self.style;
    for (NSButton *ink in self.inks) {
        const BOOL chosen = BSPalette[ink.tag] == style.rgb;
        ink.layer.borderWidth = chosen ? 2.5 : 0.5;
        ink.layer.borderColor = [NSColor colorWithWhite:1 alpha:chosen ? 1 : 0.35].CGColor;
    }
    for (NSInteger i = 0; i < 3; i++) {
        if (fabs(BSScales[i] - style.scale) < 0.01) self.sizes.selectedSegment = i;
    }
    self.fill.state = style.filled ? NSControlStateValueOn : NSControlStateValueOff;
    const BOOL text = self.selected >= 0 ? self.items[(NSUInteger)self.selected].mark.tool == BS_TOOL_TEXT
                                         : self.tools.selectedSegment == BS_TOOL_TEXT;
    const BOOL draws = self.tools.selectedSegment != BS_TOOL_HIDE || self.selected >= 0;
    self.fill.enabled = text;
    self.sizes.enabled = draws;
    for (NSButton *ink in self.inks) ink.alphaValue = draws ? 1 : 0.35;
}
- (void)drawHalo:(NSSize)offset {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (self.selected < 0) {
        self.halo.path = NULL;
    } else {
        BSItem *item = self.items[(NSUInteger)self.selected];
        const BsMark mark = item.mark;
        const CGFloat stroke = self.stroke * mark.scale;
        CGPathRef path = BSMarkPath(&mark, BSNote(&mark, item.text, stroke).size, stroke);
        const CGRect box = CGPathGetBoundingBox(path);
        CGPathRelease(path);
        const CGFloat k = self.pointsPerPixel;
        const NSPoint low = [self viewPoint:CGPointMake(box.origin.x, CGRectGetMaxY(box))];
        CGPathRef frame = CGPathCreateWithRoundedRect(
            CGRectMake(low.x + offset.width - 5, low.y + offset.height - 5, box.size.width * k + 10, box.size.height * k + 10), 5, 5, NULL);
        self.halo.path = frame;
        CGPathRelease(frame);
    }
    [CATransaction commit];
}
- (void)select:(NSInteger)index {
    self.selected = index;
    if (index >= 0) {  // the controls show the style of the selected one
        BsMark style = self.style;
        const BsMark mark = self.items[(NSUInteger)index].mark;
        style.rgb = mark.rgb;
        style.scale = mark.scale;
        if (mark.tool == BS_TOOL_TEXT) style.filled = mark.filled;
        self.style = style;
    }
    [self showStyle];
    [self drawHalo:NSZeroSize];
}
// Sends the selected annotation back with changes.
- (void)commitSelected:(BsMark)mark {
    mark.index = (uint32_t)self.selected;
    self.noteText = self.items[(NSUInteger)self.selected].text;
    self.mark = mark;
    [self finish:BS_PREVIEW_EDIT];
}
- (void)moveSelected:(NSSize)offset commit:(BOOL)commit {
    if (self.selected < 0) return;
    BSItem *item = self.items[(NSUInteger)self.selected];
    if (commit) {
        BsMark mark = item.mark;
        const CGFloat dx = offset.width / self.pointsPerPixel, dy = -offset.height / self.pointsPerPixel;
        mark.from_x += dx;
        mark.to_x += dx;
        mark.from_y += dy;
        mark.to_y += dy;
        [self commitSelected:mark];
        return;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    item.layer.affineTransform = CGAffineTransformMakeTranslation(offset.width, offset.height);
    [CATransaction commit];
    [self drawHalo:offset];
}
- (void)deleteSelected {
    if (self.selected < 0) return;
    BsMark mark = self.items[(NSUInteger)self.selected].mark;
    mark.index = (uint32_t)self.selected;
    self.mark = mark;
    self.selected = -1;
    [self finish:BS_PREVIEW_DELETE];
}
- (void)showItems:(NSArray<BSItem *> *)items {
    const CGFloat k = self.pointsPerPixel;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.marksLayer.sublayers = nil;
    for (BSItem *item in items) {
        const BsMark mark = item.mark;
        CGRect area;
        CGContextRef drawn = BSDrawMark(&mark, item.text, self.stroke, CGRectInfinite, &area);
        if (!drawn) continue;
        CGImageRef image = CGBitmapContextCreateImage(drawn);
        CGContextRelease(drawn);
        CALayer *layer = [CALayer layer];
        const NSPoint low = [self viewPoint:CGPointMake(area.origin.x, CGRectGetMaxY(area))];
        layer.frame = CGRectMake(low.x, low.y, area.size.width * k, area.size.height * k);
        layer.contents = CFBridgingRelease(image);
        layer.minificationFilter = kCAFilterTrilinear;
        [self.marksLayer addSublayer:layer];
        item.layer = layer;
    }
    [CATransaction commit];
    self.items = items;
    NSInteger index = self.selectsNew ? (NSInteger)items.count - 1 : self.selected;
    if (index >= (NSInteger)items.count) index = -1;
    self.selectsNew = NO;
    [self select:index];
}
- (void)pickTool:(id)sender {
    (void)sender;
    if (self.note) [self closeNote:YES];
    [self select:-1];
}
// A new style goes to the text being typed, or to the selected annotation, and to the next ones.
- (void)useStyle:(BsMark)style {
    self.style = style;
    [NSUserDefaults.standardUserDefaults setObject:@[ @(style.rgb), @(style.scale), @(style.filled) ] forKey:@"annotationStyle"];
    [self showStyle];
    if (self.note) {
        [self styleNote];
    } else if (self.selected >= 0) {
        BsMark mark = self.items[(NSUInteger)self.selected].mark;
        mark.rgb = style.rgb;
        mark.scale = style.scale;
        mark.filled = style.filled;
        [self commitSelected:mark];
    }
}
- (void)pickInk:(NSButton *)sender {
    BsMark style = self.style;
    style.rgb = BSPalette[sender.tag];
    [self useStyle:style];
}
- (void)pickSize:(id)sender {
    (void)sender;
    BsMark style = self.style;
    style.scale = BSScales[self.sizes.selectedSegment];
    [self useStyle:style];
}
- (void)toggleFill:(id)sender {
    (void)sender;
    BsMark style = self.style;
    style.filled = self.fill.state == NSControlStateValueOn;
    [self useStyle:style];
}
- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)command {
    (void)control;
    (void)textView;
    if (command == @selector(insertNewline:)) {
        [self closeNote:YES];
        return YES;
    }
    if (command == @selector(cancelOperation:)) {
        [self closeNote:NO];
        return YES;
    }
    return NO;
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
- (void)copyText:(id)sender {
    (void)sender;
    [self finish:BS_PREVIEW_COPY_TEXT];
}
- (void)pinCapture:(id)sender {
    (void)sender;
    [self finish:BS_PREVIEW_PIN];
}
- (void)discardCapture:(id)sender {
    (void)sender;
    // The first Esc only drops the selection.
    if (self.selected >= 0 && NSApp.currentEvent.type == NSEventTypeKeyDown) {
        [self select:-1];
        return;
    }
    [self finish:BS_PREVIEW_DISCARD];
}
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    const NSEventModifierFlags modifiers =
        event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                               NSEventModifierFlagControl | NSEventModifierFlagShift);
    if (modifiers == NSEventModifierFlagCommand) {
        NSString *key = event.charactersIgnoringModifiers.lowercaseString;
        if (self.note) {  // no Edit menu, so the text needs these from here
            NSDictionary<NSString *, NSString *> *edits =
                @{@"c" : @"copy:", @"v" : @"paste:", @"x" : @"cut:", @"a" : @"selectAll:"};
            if (edits[key]) {
                [self.firstResponder tryToPerform:NSSelectorFromString(edits[key]) with:self];
                return YES;
            }
        }
        if ([key isEqualToString:@"z"]) {
            [self undoMark:nil];
            return YES;
        }
        if ([key isEqualToString:@"c"]) {
            [self finish:BS_PREVIEW_COPY];
            return YES;
        }
        if ([key isEqualToString:@"s"]) {
            [self finish:BS_PREVIEW_SAVE];
            return YES;
        }
        if ([key isEqualToString:@"t"]) {
            [self finish:BS_PREVIEW_COPY_TEXT];
            return YES;
        }
        if ([key isEqualToString:@"p"]) {
            [self finish:BS_PREVIEW_PIN];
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
        [self discardCapture:nil];
    } else if (self.selected >= 0 && (event.keyCode == kVK_Delete || event.keyCode == kVK_ForwardDelete)) {
        [self deleteSelected];
    } else if (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) {
        [self finish:BS_PREVIEW_COPY];
    } else if (event.keyCode == kVK_LeftArrow || event.keyCode == kVK_RightArrow) {
        const int32_t options = (int32_t)self.backdropImages.count + 1;
        const int32_t step = event.keyCode == kVK_RightArrow ? 1 : options - 1;
        [self showBackdrop:(self.backdrop + 1 + step) % options - 1];
    } else if ([BSToolKeys containsString:event.charactersIgnoringModifiers.lowercaseString]) {
        self.tools.selectedSegment =
            (NSInteger)[BSToolKeys rangeOfString:event.charactersIgnoringModifiers.lowercaseString].location;
        [self pickTool:nil];
    } else {
        [super keyDown:event];
    }
}
- (void)cancelOperation:(id)sender {
    [self discardCapture:sender];
}
- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [self finish:BS_PREVIEW_DISCARD];
}
@end

static NSString *BSHiddenLabel(uint32_t count) {
    if (count == 0) return @"No secrets hidden";
    if (count == 1) return @"1 secret hidden";
    return [NSString stringWithFormat:@"%u secrets hidden", count];
}

// The shortcut follows the title, dimmed.
static NSButton *BSButton(NSString *title, NSString *shortcut, NSString *key, NSEventModifierFlags modifiers, id target, SEL action) {
    NSButton *button = [NSButton buttonWithTitle:title target:target action:action];
    NSFont *font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    NSMutableAttributedString *words = [[NSMutableAttributedString alloc]
        initWithString:title
            attributes:@{NSFontAttributeName : font, NSForegroundColorAttributeName : NSColor.whiteColor}];
    [words appendAttributedString:[[NSAttributedString alloc]
                                      initWithString:[@"  " stringByAppendingString:shortcut]
                                          attributes:@{NSFontAttributeName : [NSFont systemFontOfSize:11],
                                                       NSForegroundColorAttributeName : [NSColor colorWithWhite:1 alpha:0.55]}]];
    button.attributedTitle = words;
    button.keyEquivalent = key;
    button.keyEquivalentModifierMask = modifiers;
    button.controlSize = NSControlSizeLarge;
    if (@available(macOS 26.0, *)) button.bezelStyle = NSBezelStyleGlass;
    [button sizeToFit];
    return button;
}

// Holds the capture and turns clicks and drags into marks for the chosen tool.
@interface BSPictureView : NSView
@property(nonatomic, weak) BSPreviewWindow *owner;
@property(nonatomic) NSPoint anchor;
@property(nonatomic, strong) CAShapeLayer *band;  // what the drag will leave
@property(nonatomic) BOOL moving;                 // the drag moves the selected annotation
@end

@implementation BSPictureView
- (BOOL)mouseDownCanMoveWindow {
    return NO;
}
- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.crosshairCursor];
}
- (NSPoint)pointOf:(NSEvent *)event {
    const NSPoint at = [self convertPoint:event.locationInWindow fromView:nil];
    return NSMakePoint(MIN(MAX(at.x, 0), self.bounds.size.width), MIN(MAX(at.y, 0), self.bounds.size.height));
}
- (void)mouseDown:(NSEvent *)event {
    if (self.owner.note) {  // a click outside the text keeps it
        [self.owner closeNote:YES];
        return;
    }
    const NSInteger tool = self.owner.tools.selectedSegment;
    self.anchor = [self pointOf:event];
    if (tool != BS_TOOL_HIDE) {
        const NSInteger hit = [self.owner itemAt:self.anchor];
        const BOOL again = hit >= 0 && hit == self.owner.selected;
        [self.owner select:hit];
        if (hit >= 0) {
            const BOOL text = self.owner.items[(NSUInteger)hit].mark.tool == BS_TOOL_TEXT;
            if (text && again && event.clickCount >= 2) {
                [self.owner rewrite:hit];
            } else {
                self.moving = YES;
            }
            return;
        }
    }
    if (tool == BS_TOOL_TEXT) {
        [self.owner openNoteAt:self.anchor];
        return;
    }
    const BsMark style = self.owner.style;
    self.band = [CAShapeLayer layer];
    self.band.lineWidth = tool == BS_TOOL_BOX ? self.owner.stroke * style.scale * self.owner.pointsPerPixel : 1;
    self.band.fillColor = tool == BS_TOOL_ARROW ? BSInk(style.rgb).CGColor : NULL;
    self.band.strokeColor = tool == BS_TOOL_BOX ? BSInk(style.rgb).CGColor : NULL;
    if (tool == BS_TOOL_HIDE) {
        self.band.fillColor = [NSColor colorWithWhite:1 alpha:0.22].CGColor;
        self.band.strokeColor = [NSColor colorWithWhite:1 alpha:0.7].CGColor;
    }
    [self.layer addSublayer:self.band];
}
- (void)mouseDragged:(NSEvent *)event {
    const NSInteger tool = self.owner.tools.selectedSegment;
    if (self.moving) [self.owner moveSelected:[self offsetOf:event] commit:NO];
    if (!self.band || tool == BS_TOOL_STEP) return;
    const CGFloat stroke = self.owner.stroke * self.owner.style.scale * self.owner.pointsPerPixel;
    CGPathRef path = tool == BS_TOOL_ARROW ? BSArrowPath(self.anchor, [self pointOf:event], stroke)
                                           : BSBoxPath(self.anchor, [self pointOf:event], stroke);
    self.band.path = path;
    CGPathRelease(path);
}
- (NSSize)offsetOf:(NSEvent *)event {
    const NSPoint at = [self pointOf:event];
    return NSMakeSize(at.x - self.anchor.x, at.y - self.anchor.y);
}
- (void)mouseUp:(NSEvent *)event {
    if (self.moving) {
        self.moving = NO;
        const NSSize offset = [self offsetOf:event];
        const BOOL moved = hypot(offset.width, offset.height) >= 2;
        [self.owner moveSelected:moved ? offset : NSZeroSize commit:moved];
        return;
    }
    if (!self.band) return;
    [self.band removeFromSuperlayer];
    self.band = nil;
    const int32_t tool = (int32_t)self.owner.tools.selectedSegment;
    NSPoint from = self.anchor;
    NSPoint to = [self pointOf:event];
    const CGFloat across = fabs(to.x - from.x), down = fabs(to.y - from.y);
    if (tool == BS_TOOL_ARROW && hypot(across, down) < 8) return;
    if (tool == BS_TOOL_BOX && (across < 4 || down < 4)) return;
    if (tool == BS_TOOL_HIDE && (across < 4 || down < 4)) to = from;
    if (tool == BS_TOOL_STEP) from = to;
    const CGFloat k = self.owner.pointsPerPixel, height = self.bounds.size.height;
    BsMark mark = self.owner.style;
    mark.from_x = from.x / k;
    mark.from_y = (height - from.y) / k;
    mark.to_x = to.x / k;
    mark.to_y = (height - to.y) / k;
    mark.tool = tool;
    self.owner.mark = mark;
    self.owner.noteText = @"";
    self.owner.selectsNew = tool != BS_TOOL_HIDE;
    [self.owner finish:BS_PREVIEW_MARK];
}
@end

static NSButton *BSIconButton(NSString *symbol, NSString *help, id target, SEL action) {
    NSImage *icon = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:help];
    NSButton *button = [NSButton buttonWithImage:icon target:target action:action];
    button.toolTip = help;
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

static CGFloat BSToolbarWidth(NSView *tools, NSView *undo, NSView *sizes, NSView *fill, CGFloat inks) {
    return tools.frame.size.width + 16 + inks + 16 + sizes.frame.size.width + 6 + fill.frame.size.width + 16 + undo.frame.size.width;
}

// Builds the window without showing it. `visible` is the usable area of the target screen.
static BSPreviewWindow *BSCreatePreview(CGImageRef image, uint32_t hidden, NSRect visible, CGFloat scale, CGFloat stroke,
                                        NSArray *backdropImages, const BsBackdrops *backdrops,
                                        CALayer **outPicture) {
    const CGFloat padding = 24;
    const CGFloat titleBar = 40;  // close button and tools
    const CGFloat barHeight = 64;
    const CGFloat margin = 20;
    const CGFloat gap = 8;

    NSTextField *label = [NSTextField labelWithString:BSHiddenLabel(hidden)];
    label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    label.textColor = hidden == 0 ? NSColor.systemOrangeColor : NSColor.labelColor;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [label sizeToFit];
    // Room for any later count.
    [label setFrameSize:NSMakeSize(label.frame.size.width + 24, label.frame.size.height)];

    BSPreviewWindow *window = [[BSPreviewWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 100, 100)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskFullSizeContentView
                    backing:NSBackingStoreBuffered
                      defer:YES];

    NSButton *discard = BSButton(@"Cancel", @"esc", @"\033", 0, window, @selector(discardCapture:));
    NSButton *save = BSButton(@"Save", @"⌘S", @"s", NSEventModifierFlagCommand, window, @selector(saveCapture:));
    NSButton *copy = BSButton(@"Copy", @"↩", @"\r", 0, window, @selector(copyCapture:));
    NSButton *text = BSIconButton(@"text.viewfinder", @"Copy text (⌘T)", window, @selector(copyText:));
    NSButton *pin = BSIconButton(@"pin", @"Pin on screen (⌘P)", window, @selector(pinCapture:));
    NSArray<NSButton *> *buttons = @[ text, pin, discard, save, copy ];  // copy is outermost
    CGFloat buttonsWidth = gap * (buttons.count - 1);
    for (NSButton *button in buttons) buttonsWidth += button.frame.size.width;

    NSMutableArray<NSButton *> *swatches = [NSMutableArray arrayWithObject:BSSwatch(nil, -1, window)];
    for (NSUInteger i = 0; i < backdropImages.count; i++) {
        [swatches addObject:BSSwatch(backdropImages[i], (int32_t)i, window)];
    }
    const CGFloat swatchesWidth = swatches.count * 32.0 - 8;
    // The toolbar needs about 600 pt, next to the close button on one side.
    const CGFloat minWidth = MAX(720, margin * 2 + label.frame.size.width + swatchesWidth + 24 + buttonsWidth);
    const CGFloat maxWidth = visible.size.width * 0.8 - padding * 2;
    const CGFloat maxHeight = visible.size.height * 0.8 - padding * 2 - barHeight - titleBar;
    const CGFloat pointsWide = (CGImageGetWidth(image) + backdrops->margin * 2.0) / scale;
    const CGFloat pointsHigh = (CGImageGetHeight(image) + backdrops->margin * 2.0) / scale;
    // A tall capture keeps a readable width and scrolls: nobody can check a thumbnail for secrets.
    const BOOL scrolls = pointsHigh > maxHeight && pointsHigh > pointsWide * 1.8;
    const CGFloat fit = MIN(1.0, scrolls ? MIN(maxWidth, 820) / pointsWide : MIN(maxWidth / pointsWide, maxHeight / pointsHigh));
    const NSSize shown = NSMakeSize(MAX(1, floor(pointsWide * fit)), MAX(1, floor(pointsHigh * fit)));
    const NSSize content = NSMakeSize(ceil(MAX(minWidth, shown.width + padding * 2)),
                                      ceil((scrolls ? maxHeight : shown.height) + 8 + padding + barHeight + titleBar));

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
    NSView *stage = root;
    if (scrolls) {
        NSScrollView *scroll = [[NSScrollView alloc]
            initWithFrame:NSMakeRect(floor((content.width - shown.width) / 2), barHeight + 8, shown.width, maxHeight)];
        scroll.drawsBackground = NO;
        scroll.hasVerticalScroller = YES;
        scroll.scrollerStyle = NSScrollerStyleOverlay;
        scroll.wantsLayer = YES;
        scroll.layer.cornerRadius = 10;
        scroll.layer.masksToBounds = YES;
        stage = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint, shown}];
        scroll.documentView = stage;
        [root addSubview:scroll];
        [scroll.contentView scrollToPoint:NSMakePoint(0, shown.height - maxHeight)];  // the top
        [scroll reflectScrolledClipView:scroll.contentView];
    }
    const NSRect cardFrame = scrolls ? (NSRect){NSZeroPoint, shown}
                                     : NSMakeRect(floor((content.width - shown.width) / 2), barHeight + 8,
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
    [stage addSubview:cardView];
    window.card = card;
    window.backdropImages = backdropImages;
    window.swatches = swatches;
    BSPictureView *shadow = [[BSPictureView alloc] initWithFrame:imageFrame];
    shadow.owner = window;
    window.pointsPerPixel = pixel;
    window.stroke = stroke;
    window.queued = -1;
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
    window.picture = picture;
    window.label = label;
    [stage addSubview:shadow];

    [label setFrameOrigin:NSMakePoint(margin, floor((barHeight - label.frame.size.height) / 2))];
    [root addSubview:label];

    CGFloat left = NSMaxX(label.frame);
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
    NSArray<NSArray<NSString *> *> *kinds = @[
        @[ @"eye.slash", @"Hide: drag to cover, click a pane to remove it (H)" ],
        @[ @"arrow.up.right", @"Arrow (A)" ],
        @[ @"rectangle", @"Rectangle (R)" ],
        @[ @"1.circle", @"Numbered step (N)" ],
        @[ @"textformat", @"Text (T)" ],
    ];
    NSSegmentedControl *tools = [[NSSegmentedControl alloc] init];
    tools.segmentCount = (NSInteger)kinds.count;
    tools.trackingMode = NSSegmentSwitchTrackingSelectOne;
    tools.controlSize = NSControlSizeLarge;
    tools.refusesFirstResponder = YES;
    for (NSInteger i = 0; i < tools.segmentCount; i++) {
        NSArray<NSString *> *kind = kinds[(NSUInteger)i];
        [tools setImage:[NSImage imageWithSystemSymbolName:kind[0] accessibilityDescription:kind[1]] forSegment:i];
        [tools setToolTip:kind[1] forSegment:i];
        [tools setWidth:38 forSegment:i];
    }
    tools.selectedSegment = BS_TOOL_HIDE;
    [tools sizeToFit];
    NSButton *undo = BSIconButton(@"arrow.uturn.backward", @"Undo (⌘Z)", window, @selector(undoMark:));
    undo.refusesFirstResponder = YES;
    tools.target = window;
    tools.action = @selector(pickTool:);

    NSMutableArray<NSButton *> *inks = [NSMutableArray array];
    for (size_t i = 0; i < BSPaletteCount; i++) {
        NSButton *ink = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 18, 18)];
        ink.bordered = NO;
        ink.title = @"";
        ink.tag = (NSInteger)i;
        ink.target = window;
        ink.action = @selector(pickInk:);
        ink.refusesFirstResponder = YES;
        ink.toolTip = @"Color";
        ink.wantsLayer = YES;
        ink.layer.backgroundColor = BSInk(BSPalette[i]).CGColor;
        ink.layer.cornerRadius = 9;
        [inks addObject:ink];
    }
    NSSegmentedControl *sizes = [[NSSegmentedControl alloc] init];
    sizes.segmentCount = 3;
    sizes.trackingMode = NSSegmentSwitchTrackingSelectOne;
    sizes.controlSize = NSControlSizeLarge;
    sizes.refusesFirstResponder = YES;
    sizes.target = window;
    sizes.action = @selector(pickSize:);
    NSArray<NSString *> *sizeNames = @[ @"Small", @"Medium", @"Large" ];
    for (NSInteger i = 0; i < 3; i++) {
        NSImage *dot = [NSImage imageWithSystemSymbolName:@"circle.fill" accessibilityDescription:sizeNames[(NSUInteger)i]];
        [sizes setImage:[dot imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:5 + i * 4
                                                                                                         weight:NSFontWeightRegular]]
             forSegment:i];
        [sizes setToolTip:sizeNames[(NSUInteger)i] forSegment:i];
        [sizes setWidth:28 forSegment:i];
    }
    [sizes sizeToFit];
    NSButton *fill = BSIconButton(@"a.square.fill", @"Text on a label", window, @selector(toggleFill:));
    [fill setButtonType:NSButtonTypePushOnPushOff];
    fill.refusesFirstResponder = YES;

    const CGFloat inksWidth = inks.count * 24.0 - 6;
    const CGFloat middle = content.height - 12 - tools.frame.size.height / 2;
    CGFloat at = floor((content.width - BSToolbarWidth(tools, undo, sizes, fill, inksWidth)) / 2);
    void (^place)(NSView *, CGFloat) = ^(NSView *view, CGFloat x) {
      [view setFrameOrigin:NSMakePoint(x, floor(middle - view.frame.size.height / 2))];
      [root addSubview:view];
    };
    place(tools, at);
    at += tools.frame.size.width + 16;
    for (NSButton *ink in inks) {
        place(ink, at);
        at += 24;
    }
    at += 10;
    place(sizes, at);
    at += sizes.frame.size.width + 6;
    place(fill, at);
    at += fill.frame.size.width + 16;
    place(undo, at);
    window.tools = tools;
    window.inks = inks;
    window.sizes = sizes;
    window.fill = fill;
    window.board = shadow;
    window.selected = -1;
    window.noteIndex = -1;
    window.items = @[];
    CALayer *marksLayer = [CALayer layer];
    marksLayer.frame = picture.bounds;
    marksLayer.zPosition = 1;  // over the reveal
    [picture addSublayer:marksLayer];
    window.marksLayer = marksLayer;
    CAShapeLayer *halo = [CAShapeLayer layer];
    halo.fillColor = NULL;
    halo.strokeColor = [NSColor colorWithWhite:1 alpha:0.9].CGColor;
    halo.lineWidth = 1.5;
    halo.lineDashPattern = @[ @5, @4 ];
    halo.shadowOpacity = 0.6f;
    halo.shadowRadius = 1.5;
    halo.shadowOffset = CGSizeZero;
    [shadowLayer addSublayer:halo];
    window.halo = halo;
    BsMark style = {.scale = 1, .rgb = BSPalette[0]};
    NSArray<NSNumber *> *saved = [NSUserDefaults.standardUserDefaults arrayForKey:@"annotationStyle"];
    if (saved.count == 3) {
        for (size_t i = 0; i < BSPaletteCount; i++) {
            if (BSPalette[i] == saved[0].unsignedIntValue) style.rgb = BSPalette[i];
        }
        for (size_t i = 0; i < 3; i++) {
            if (fabs(BSScales[i] - saved[1].doubleValue) < 0.01) style.scale = BSScales[i];
        }
        style.filled = saved[2].boolValue;
    }
    window.style = style;
    [window showStyle];
    window.contentView = root;
    window.defaultButtonCell = copy.cell;
    return window;
}

static BSPreviewWindow *BSReview = nil;

int32_t bs_review_open(const uint8_t *before, size_t before_len, const uint8_t *after, size_t after_len,
                       uint32_t width, uint32_t height, const BsRect *marks, size_t mark_count,
                       const uint8_t *backdrop_rgba, size_t backdrop_len, const BsBackdrops *backdrops,
                       int32_t backdrop, double stroke) {
    if (BSReview || !(stroke > 0)) return 0;
    if (!BSValidPixels(before, before_len, width, height)) return 0;
    if (!BSValidPixels(after, after_len, width, height)) return 0;
    if (!marks && mark_count > 0) return 0;
    if (!backdrop_rgba || !backdrops) return 0;
    const size_t each = (size_t)backdrops->width * backdrops->height * 4;
    if (each == 0 || backdrop_len != each * backdrops->count) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSScreen *screen = BSScreenUnderPointer();
        CGImageRef image = BSCreateImage(before, before_len, width, height);
        CGImageRef redacted = BSCreateImage(after, after_len, width, height);
        if (!image || !redacted || !screen) {
            CGImageRelease(image);
            CGImageRelease(redacted);
            return 0;
        }
        NSMutableArray *backdropImages = [NSMutableArray array];
        for (uint32_t i = 0; i < backdrops->count; i++) {
            CGImageRef one = BSCreateImage(backdrop_rgba + each * i, each, backdrops->width, backdrops->height);
            if (one) [backdropImages addObject:CFBridgingRelease(one)];
        }
        if (backdropImages.count != backdrops->count || backdrop < -1 || backdrop >= (int32_t)backdrops->count) {
            backdrop = -1;
        }
        const NSRect visible = screen.visibleFrame;
        CALayer *picture = nil;
        BSPreviewWindow *window =
            BSCreatePreview(image, (uint32_t)mark_count, visible, screen.backingScaleFactor, stroke,
                            backdropImages, backdrops, &picture);
        CGImageRelease(image);
        [window showBackdrop:backdrop];
        [window setFrameOrigin:NSMakePoint(floor(NSMidX(visible) - window.frame.size.width / 2),
                                           floor(NSMidY(visible) - window.frame.size.height / 2))];
        BSRememberFrontApp();
        BSActivate();
        [window makeKeyAndOrderFront:nil];
        [window orderFrontRegardless];
        BSAnimateMarks(picture, redacted, marks, mark_count, picture.bounds.size.width / width);
        CGImageRelease(redacted);
        BSReview = window;
        return 1;
    }
}

int32_t bs_review_wait(BsMark *mark) {
    if (!BSReview || !mark) return BS_PREVIEW_DISCARD;
    @autoreleasepool {
        while (!BSReview.done && !BSPendingQuit) {
            BSPump(NSDate.distantFuture);
            if (BSPendingCapture) {  // One review at a time: bring this one back instead.
                BSPendingCapture = 0;
                BSActivate();
                [BSReview makeKeyAndOrderFront:nil];
            }
        }
        if (!BSReview.done) return BS_PREVIEW_DISCARD;  // quitting
        const int32_t decision = BSReview.decision;
        if (decision >= BS_PREVIEW_MARK) {  // the review goes on
            *mark = BSReview.mark;
            BSReview.done = NO;
            if (BSReview.queued >= 0) {
                BSReview.decision = BSReview.queued;
                BSReview.queued = -1;
                BSReview.done = YES;
            }
        }
        return decision;
    }
}

uint64_t bs_review_text(uint8_t *out, size_t out_len) {
    @autoreleasepool {
        NSData *data = [BSReview.noteText dataUsingEncoding:NSUTF8StringEncoding];
        if (out && data.length > 0 && data.length <= out_len) memcpy(out, data.bytes, data.length);
        return data.length;
    }
}

int32_t bs_review_update(const uint8_t *after, size_t after_len, uint32_t width, uint32_t height,
                         uint32_t hidden_count, const BsMark *marks, size_t mark_count,
                         const uint8_t *text, size_t text_len) {
    if (!BSReview || !BSValidPixels(after, after_len, width, height)) return 0;
    @autoreleasepool {
        NSArray<BSItem *> *items = BSReadItems(marks, mark_count, text, text_len);
        if (!items) return 0;
        CGImageRef image = BSCreateImage(after, after_len, width, height);
        if (!image) return 0;
        // Ends a running reveal: its layer would show the previous covers.
        for (CALayer *layer in [BSReview.picture.sublayers copy]) {
            if (layer != BSReview.marksLayer) [layer removeFromSuperlayer];
        }
        BSReview.picture.contents = (__bridge id)image;
        CGImageRelease(image);
        [BSReview showItems:items];
        BSReview.label.stringValue = BSHiddenLabel(hidden_count);
        BSReview.label.textColor = hidden_count == 0 ? NSColor.systemOrangeColor : NSColor.labelColor;
        return 1;
    }
}

int32_t bs_review_close(void) {
    if (!BSReview) return -1;
    @autoreleasepool {
        BSPreviewWindow *window = BSReview;
        BSReview = nil;
        window.done = YES;
        [window orderOut:nil];
        [window close];
        BSRestoreFrontApp();
        return window.backdrop;
    }
}

#pragma mark - Pins

static NSMutableArray<NSPanel *> *BSPins = nil;

@interface BSPinPanel : NSPanel
@end

@implementation BSPinPanel
- (BOOL)canBecomeKeyWindow {
    return YES;
}
- (void)unpin {
    [self orderOut:nil];
    [BSPins removeObject:self];
}
- (void)sendEvent:(NSEvent *)event {
    if (event.type == NSEventTypeLeftMouseDown && event.clickCount == 2) {
        [self unpin];
        return;
    }
    [super sendEvent:event];
}
- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == kVK_Escape) {
        [self unpin];
    } else {
        [super keyDown:event];
    }
}
@end

int32_t bs_pin_image(const uint8_t *rgba, size_t len, uint32_t width, uint32_t height) {
    if (!BSValidPixels(rgba, len, width, height)) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSScreen *screen = BSScreenUnderPointer();
        CGImageRef image = BSCreateImage(rgba, len, width, height);
        if (!image || !screen) {
            CGImageRelease(image);
            return 0;
        }
        const NSRect visible = screen.visibleFrame;
        const CGFloat wide = width / screen.backingScaleFactor;
        const CGFloat high = height / screen.backingScaleFactor;
        const CGFloat fit = MIN(1.0, MIN(visible.size.width * 0.5 / wide, visible.size.height * 0.5 / high));
        const NSSize size = NSMakeSize(MAX(24, floor(wide * fit)), MAX(24, floor(high * fit)));
        BSPinPanel *panel = [[BSPinPanel alloc]
            initWithContentRect:NSMakeRect(NSMaxX(visible) - size.width - 24, NSMaxY(visible) - size.height - 24,
                                           size.width, size.height)
                      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                        backing:NSBackingStoreBuffered
                          defer:NO];
        panel.releasedWhenClosed = NO;
        panel.level = NSFloatingWindowLevel;
        panel.hidesOnDeactivate = NO;
        panel.opaque = NO;
        panel.backgroundColor = NSColor.clearColor;
        panel.hasShadow = YES;
        panel.movableByWindowBackground = YES;
        panel.collectionBehavior =
            NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSView *view = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint, size}];
        CALayer *layer = [CALayer layer];
        layer.contents = (__bridge id)image;
        layer.contentsGravity = kCAGravityResize;
        layer.minificationFilter = kCAFilterTrilinear;
        layer.cornerRadius = 10;
        layer.masksToBounds = YES;
        view.layer = layer;
        view.wantsLayer = YES;
        view.toolTip = @"Drag to move. Double-click to close.";
        CGImageRelease(image);
        panel.contentView = view;
        if (!BSPins) BSPins = [NSMutableArray array];
        [BSPins addObject:panel];
        [panel orderFrontRegardless];
        return 1;
    }
}

#pragma mark - Agents

static NSString *BSField(NSString *text) {
    NSCharacterSet *breaks = [NSCharacterSet characterSetWithCharactersInString:@"\t\n\r\v\f\u0085\u2028\u2029"];
    return [[text componentsSeparatedByCharactersInSet:breaks] componentsJoinedByString:@" "];
}

uint64_t bs_window_list(uint8_t *out, size_t out_len) {
    @autoreleasepool {
        NSArray<NSDictionary *> *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
            kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        const pid_t own = NSProcessInfo.processInfo.processIdentifier;
        NSMutableString *rows = [NSMutableString string];
        for (NSDictionary *window in windows) {
            CGRect bounds = CGRectZero;
            CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(id)kCGWindowBounds], &bounds);
            if ([window[(id)kCGWindowLayer] intValue] != 0 || [window[(id)kCGWindowOwnerPID] intValue] == own) continue;
            if (bounds.size.width < 40 || bounds.size.height < 40) continue;
            // Stage Manager parks windows past the edge; macOS refuses to capture those.
            uint32_t displays = 0;
            CGGetDisplaysWithRect(bounds, 0, NULL, &displays);
            const BOOL visible = displays > 0 && [window[(id)kCGWindowIsOnscreen] boolValue];
            // Off screen, untitled windows are helpers that apps keep around.
            if (!visible && [window[(id)kCGWindowName] length] == 0) continue;
            [rows appendFormat:@"%u\t%d\t%@\t%@\n", [window[(id)kCGWindowNumber] unsignedIntValue], visible,
                               BSField(window[(id)kCGWindowOwnerName] ?: @""), BSField(window[(id)kCGWindowName] ?: @"")];
        }
        NSData *data = [rows dataUsingEncoding:NSUTF8StringEncoding];
        if (out && data.length > 0 && data.length <= out_len) memcpy(out, data.bytes, data.length);
        return data.length;
    }
}

void bs_flash_notice(const uint8_t *text, size_t len, int32_t kind) {
    static NSPanel *panel = nil;
    if (!text || len == 0) return;
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSScreen *screen = BSScreenUnderPointer();
        NSString *message = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!screen || !message) return;
        [panel orderOut:nil];

        NSTextField *label = [NSTextField labelWithString:message];
        label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        [label sizeToFit];
        NSImageView *icon = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:kind == BS_NOTICE_AGENT ? @"eye" : @"exclamationmark.triangle"
                                                                     accessibilityDescription:nil]];
        icon.contentTintColor = NSColor.labelColor;
        const CGFloat height = 40;
        const CGFloat width = ceil(label.frame.size.width) + 62;
        icon.frame = NSMakeRect(16, 10, 20, 20);
        [label setFrameOrigin:NSMakePoint(44, floor((height - label.frame.size.height) / 2))];

        const NSRect visible = screen.visibleFrame;
        panel = BSFloatingPanel(NSMakeRect(floor(NSMidX(visible) - width / 2), NSMaxY(visible) - height - 12, width, height));
        panel.ignoresMouseEvents = YES;
        // Drawn with a plain layer: a visual effect view would outlive the fade.
        NSView *pill = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
        pill.wantsLayer = YES;
        pill.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:0.92].CGColor;
        pill.layer.cornerRadius = height / 2;
        [pill addSubview:icon];
        [pill addSubview:label];
        panel.contentView = pill;
        [panel orderFrontRegardless];
        [panel displayIfNeeded];

        // The window server runs this, so it finishes while the caller is blocked reading a pipe.
        CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        fade.values = @[ @0, @1, @1, @0 ];
        fade.keyTimes = @[ @0, @0.08, @0.8, @1 ];
        fade.duration = kind == BS_NOTICE_AGENT ? 2.4 : 5;
        pill.layer.opacity = 0;
        [pill.layer addAnimation:fade forKey:@"fade"];
        [CATransaction flush];
        BSPumpFor(0.05);
    }
}

int32_t bs_clipboard_write_text(const uint8_t *text, size_t len) {
    if (!text && len > 0) return 0;
    @autoreleasepool {
        NSString *string = [[NSString alloc] initWithBytes:text ?: (const uint8_t *)"" length:len encoding:NSUTF8StringEncoding];
        if (!string) return 0;
        [NSPasteboard.generalPasteboard clearContents];
        return [NSPasteboard.generalPasteboard setString:string forType:NSPasteboardTypeString] ? 1 : 0;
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
