// What the shim's own files share. Blood never sees this: its contract is anothershot_mac.h.
#ifndef ANOTHERSHOT_SHARED_H
#define ANOTHERSHOT_SHARED_H

#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include "anothershot_mac.h"

extern int32_t BSPendingCapture;
extern BOOL BSPendingQuit;
// While set, hotkeys go here instead of starting a capture.
extern void (^BSHotKeySink)(UInt32 identifier);
extern NSStatusItem *BSStatus;

// Keeps an image and returns its handle for Blood. 0 when `image` is nil.
uint64_t BSStoreImage(id image);
void BSWake(void);
void BSPump(NSDate *deadline);
void BSPumpFor(NSTimeInterval seconds);
void BSRememberFrontApp(void);
void BSRestoreFrontApp(void);
void BSActivate(void);
NSString *BSPath(const uint8_t *path, size_t len);

typedef NS_ENUM(NSInteger, BSPillStyle) { BSPillPlain, BSPillOn, BSPillRed };
// Drawn by hand: AppKit dims its own buttons in a window without the focus, as the bars are.
@interface BSPill : NSButton
- (void)showTitle:(NSString *)title symbol:(NSString *)symbol style:(BSPillStyle)style;
@end
BSPill *BSMakePill(NSString *title, NSString *symbol, BSPillStyle style, id target, SEL action);
// A round one, whose name is only its tooltip.
BSPill *BSRoundPill(NSString *symbol, NSString *name, BSPillStyle style, id target, SEL action);

// Enter and Esc as global keys, for panels that never take the focus.
enum { BS_KEY_DONE = 100, BS_KEY_CANCEL = 101 };
void BSTakeKeys(void);
void BSReleaseKeys(void);

NSScreen *BSScreenUnderPointer(void);
CGDirectDisplayID BSDisplayOf(NSScreen *screen);
// The part of `region` on the display that has its centre, in AppKit coordinates.
NSScreen *BSScreenOf(const BsRect *region, NSRect *area);
// The same area in points, relative to the display's top-left corner.
CGRect BSSourceRect(NSRect area, NSScreen *screen);

NSPanel *BSFloatingPanel(NSRect frame);
NSPanel *BSOutline(NSRect area);
// A rounded bar below the area, above it, or over its bottom edge when it fills the screen.
NSPanel *BSBar(NSSize size, NSRect area, NSRect visible);

CGImageRef BSCreateImage(const uint8_t *rgba, size_t len, uint32_t width, uint32_t height) CF_RETURNS_RETAINED;
// A round button with a backdrop, or with none when `image` is nil.
NSButton *BSSwatch(id image, int32_t index, id target, SEL action);

typedef void (^BSFinish)(id value, NSError *error);
// Pumps the run loop until `start` finishes or the deadline passes. nil = failure.
id BSAwait(NSDate *deadline, void (^start)(BSFinish finish));
NSDate *BSCaptureDeadline(void);
SCShareableContent *BSShareableContent(BOOL onScreenOnly, NSDate *deadline);
// Everything on a display except Anothershot's own windows.
SCContentFilter *BSDisplayFilter(SCShareableContent *content, CGDirectDisplayID displayID);

// All that the filter selects, at its native scale.
SCStreamConfiguration *BSStillConfiguration(SCContentFilter *filter);
// How long the window server may need to show the screen without a window that was closed.
extern const NSTimeInterval BSRepaintDelay;
// Makes ready what the first capture would have to wait for.
void BSWarmOverlay(void);
void BSWarmReader(void);
BOOL BSEditorIsShown(void);
// The picture of a movie at a moment, no larger than `side` pixels unless it is 0. NULL = failure.
CGImageRef BSCreateMoviePicture(NSURL *file, double second, CGFloat side) CF_RETURNS_RETAINED;

// Writes `data` where a drag can take it from. nil = failure.
NSURL *BSTemporaryFile(NSData *data, NSString *name);
// Starts dragging a file, with `picture` under the pointer, no larger than `side` points.
void BSDragFile(NSView<NSDraggingSource> *source, NSURL *file, NSImage *picture, CGFloat side, NSEvent *event);
// The setting "Keep captures in the corner". Turning it off empties the corner.
BOOL BSKeepsInCorner(void);
void BSToggleCorner(void);
BOOL BSWaitsInCorner(NSURL *file);

// Copies left by dragged captures: where they are, and the menu that says when they go.
NSURL *BSCopiesFolder(void);
void BSAddCopiesMenu(NSMenu *menu);
// An arrow, or a text on a label centred at its `from`, as the review draws them. `area` is where it
// goes, from the top left. NULL = nothing to draw.
CGImageRef BSCreateMarkImage(BsMark mark, NSString *text, CGFloat stroke, CGRect *area) CF_RETURNS_RETAINED;

#endif
