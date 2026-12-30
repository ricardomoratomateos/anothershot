// The corner: finished captures and videos that wait there to be dragged into another app.
#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

#include <math.h>

#include "anothershot_mac.h"
#import "anothershot_shared.h"

static NSString *const BSCornerKey = @"KeepsInCorner";
static const CGFloat BSCardWidth = 176;
static const CGFloat BSCardMargin = 20;
static const CGFloat BSCardGap = 12;
static const CGFloat BSCrossSide = 22;

#pragma mark - Files

NSURL *BSTemporaryFile(NSData *data, NSString *name) {
    // A real file, because terminals and browsers want one. It outlives the drag;
    // anothershot_cleanup.m deletes it later.
    NSURL *folder = BSCopiesFolder();
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *file = [folder URLByAppendingPathComponent:name];
    return [data writeToURL:file atomically:YES] ? file : nil;
}

void BSDragFile(NSView<NSDraggingSource> *source, NSURL *file, NSImage *picture, CGFloat side, NSEvent *event) {
    const CGFloat fit = MIN(1, side / MAX(1, MAX(picture.size.width, picture.size.height)));
    const NSSize size = NSMakeSize(MAX(1, picture.size.width * fit), MAX(1, picture.size.height * fit));
    const NSPoint here = [source convertPoint:event.locationInWindow fromView:nil];
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:file];
    [item setDraggingFrame:NSMakeRect(here.x - size.width / 2, here.y - size.height / 2, size.width, size.height) contents:picture];
    [source beginDraggingSessionWithItems:@[ item ] event:event source:source];
}

// Small enough to keep: a whole capture can take 60 MB of memory.
static NSImage *BSThumbnail(NSURL *file) {
    CGImageRef picture = NULL;
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)file, NULL);
    if (source) {
        picture = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
            (id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize : @(BSCardWidth * 3),
        });
        CFRelease(source);
    }
    if (!picture) picture = BSCreateMoviePicture(file, 0, BSCardWidth * 3);
    if (!picture) return nil;
    NSImage *image = [[NSImage alloc] initWithCGImage:picture size:NSZeroSize];
    CGImageRelease(picture);
    return image;
}

#pragma mark - Cards

static NSMutableArray<NSPanel *> *BSCards = nil;  // the newest first, at the bottom

static void BSLayOutCards(NSRect visible, BOOL animated) {
    CGFloat bottom = NSMinY(visible) + BSCardMargin;
    for (NSPanel *card in BSCards) {
        const NSRect frame = {{NSMaxX(visible) - BSCardMargin - card.frame.size.width, bottom}, card.frame.size};
        if (animated) {
            [card.animator setFrame:frame display:YES];
        } else {
            [card setFrame:frame display:YES];
        }
        bottom += frame.size.height + BSCardGap;
    }
}

static void BSRemoveCard(NSPanel *card) {
    const NSRect visible = (card.screen ?: NSScreen.mainScreen).visibleFrame;
    [card orderOut:nil];
    [BSCards removeObject:card];
    BSLayOutCards(visible, YES);
}

@interface BSCardView : NSView <NSDraggingSource>
@property(nonatomic, strong) NSURL *file;
@property(nonatomic, strong) NSImage *picture;
@property(nonatomic) NSPoint pressed;
@property(nonatomic) BOOL dragged;
@end

@implementation BSCardView
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}
- (BOOL)mouseDownCanMoveWindow {
    return NO;
}
- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.openHandCursor];
}
- (void)removeCard:(id)sender {
    (void)sender;
    BSRemoveCard((NSPanel *)self.window);
}
// The user can move or delete a saved file while its card waits here.
- (BOOL)hasFile {
    if ([self.file checkResourceIsReachableAndReturnError:nil]) return YES;
    NSBeep();
    [self removeCard:nil];
    return NO;
}
- (void)mouseDown:(NSEvent *)event {
    self.pressed = event.locationInWindow;
    self.dragged = NO;
}
- (void)mouseUp:(NSEvent *)event {
    if (event.clickCount == 2 && !self.dragged && [self hasFile]) [NSWorkspace.sharedWorkspace openURL:self.file];
}
- (void)mouseDragged:(NSEvent *)event {
    const NSPoint at = event.locationInWindow;
    if (self.dragged || hypot(at.x - self.pressed.x, at.y - self.pressed.y) < 4) return;
    self.dragged = YES;
    if ([self hasFile]) BSDragFile(self, self.file, self.picture, BSCardWidth, event);
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)session sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void)session;
    (void)context;
    return NSDragOperationCopy;
}
@end

static NSButton *BSCross(BSCardView *view) {
    NSImage *symbol = [NSImage imageWithSystemSymbolName:@"xmark" accessibilityDescription:@"Remove from the corner"];
    symbol = [symbol imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:10 weight:NSFontWeightBold]];
    NSButton *cross = [NSButton buttonWithImage:symbol target:view action:@selector(removeCard:)];
    cross.bordered = NO;
    cross.contentTintColor = NSColor.whiteColor;
    cross.toolTip = @"Remove from the corner";
    cross.frame = NSMakeRect(view.bounds.size.width - BSCrossSide - 6, view.bounds.size.height - BSCrossSide - 6, BSCrossSide, BSCrossSide);
    cross.wantsLayer = YES;
    cross.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.65].CGColor;
    cross.layer.cornerRadius = BSCrossSide / 2;
    return cross;
}

static int32_t BSKeepCard(NSURL *file) {
    NSImage *picture = file ? BSThumbnail(file) : nil;
    NSScreen *screen = BSScreenUnderPointer();
    if (!picture || !screen) return 0;
    const NSRect visible = screen.visibleFrame;
    const CGFloat shape = picture.size.height / MAX(1, picture.size.width);
    const NSSize size = NSMakeSize(BSCardWidth, floor(BSCardWidth * MIN(0.9, MAX(0.4, shape))));

    BSCardView *view = [[BSCardView alloc] initWithFrame:(NSRect){NSZeroPoint, size}];
    view.file = file;
    view.picture = picture;
    view.toolTip = @"Drag it anywhere. Double-click to open.";
    view.layer = [CALayer layer];
    view.wantsLayer = YES;
    view.layer.contents = picture;
    view.layer.contentsGravity = kCAGravityResizeAspectFill;
    view.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:1].CGColor;
    view.layer.cornerRadius = 10;
    view.layer.masksToBounds = YES;
    view.layer.borderWidth = 1;
    view.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.35].CGColor;
    [view addSubview:BSCross(view)];

    NSPanel *card = BSFloatingPanel(NSMakeRect(NSMaxX(visible), NSMinY(visible) + BSCardMargin, size.width, size.height));
    card.level = NSFloatingWindowLevel;
    card.hasShadow = YES;
    card.contentView = view;
    if (!BSCards) BSCards = [NSMutableArray array];
    [BSCards insertObject:card atIndex:0];

    // The oldest ones leave when there is no room for more.
    CGFloat height = BSCardMargin;
    NSUInteger fitting = 0;
    for (NSPanel *kept in BSCards) {
        height += kept.frame.size.height + BSCardGap;
        if (height > visible.size.height) break;
        fitting++;
    }
    while (BSCards.count > MAX(1, fitting)) {
        [BSCards.lastObject orderOut:nil];
        [BSCards removeLastObject];
    }
    [card orderFrontRegardless];
    BSLayOutCards(visible, YES);
    return 1;
}

#pragma mark - Contract

BOOL BSWaitsInCorner(NSURL *file) {
    for (NSPanel *card in BSCards) {
        if ([((BSCardView *)card.contentView).file.lastPathComponent isEqual:file.lastPathComponent]) return YES;
    }
    return NO;
}

BOOL BSKeepsInCorner(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:BSCornerKey];
}

void BSToggleCorner(void) {
    const BOOL keeps = !BSKeepsInCorner();
    [NSUserDefaults.standardUserDefaults setBool:keeps forKey:BSCornerKey];
    if (keeps) return;
    for (NSPanel *card in BSCards) [card orderOut:nil];
    [BSCards removeAllObjects];
}

int32_t bs_corner_enabled(void) {
    @autoreleasepool {
        return BSKeepsInCorner() ? 1 : 0;
    }
}

int32_t bs_corner_keep_png(const uint8_t *png, size_t png_len, const uint8_t *name, size_t name_len) {
    @autoreleasepool {
        NSString *title = BSPath(name, name_len);
        if (!png || png_len == 0 || title.length == 0) return 0;
        NSData *data = [NSData dataWithBytes:png length:png_len];
        return BSKeepCard(BSTemporaryFile(data, [title stringByAppendingPathExtension:@"png"]));
    }
}

int32_t bs_corner_keep_file(const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        NSString *file = BSPath(path, path_len);
        return file ? BSKeepCard([NSURL fileURLWithPath:file]) : 0;
    }
}
