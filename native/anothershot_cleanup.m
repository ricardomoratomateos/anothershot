// Dragging a capture leaves a copy in a temporary folder that macOS can take days to empty.
#import <AppKit/AppKit.h>

#import "anothershot_shared.h"

static NSString *const BSCopiesKey = @"DeletesCopiesAfter";
static const NSTimeInterval BSCopiesDefault = 24 * 3600;

NSURL *BSCopiesFolder(void) {
    return [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:@"Anothershot"];
}

// Seconds. 0 means never.
static NSTimeInterval BSCopiesLife(void) {
    NSNumber *life = [NSUserDefaults.standardUserDefaults objectForKey:BSCopiesKey];
    return [life isKindOfClass:NSNumber.class] ? life.doubleValue : BSCopiesDefault;
}

// Deletes only plain PNG files directly in our own folder, and none that waits in the corner.
static void BSDeleteCopies(NSTimeInterval olderThan) {
    NSArray<NSURLResourceKey> *keys = @[ NSURLIsRegularFileKey, NSURLContentModificationDateKey ];
    NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:BSCopiesFolder() includingPropertiesForKeys:keys options:0 error:nil];
    for (NSURL *file in files) {
        NSDictionary<NSURLResourceKey, id> *facts = [file resourceValuesForKeys:keys error:nil];
        NSDate *modified = facts[NSURLContentModificationDateKey];
        if (![facts[NSURLIsRegularFileKey] boolValue] || ![file.pathExtension isEqual:@"png"] || !modified) continue;
        if (-modified.timeIntervalSinceNow < olderThan || BSWaitsInCorner(file)) continue;
        NSError *error = nil;
        if (![NSFileManager.defaultManager removeItemAtURL:file error:&error]) NSLog(@"anothershot: copy not deleted: %@", error.localizedDescription);
    }
}

static void BSDeleteOldCopies(void) {
    if (BSCopiesLife() > 0) BSDeleteCopies(BSCopiesLife());
}

@interface BSCopiesTarget : NSObject <NSMenuItemValidation>
@end

@implementation BSCopiesTarget
- (void)setLife:(NSMenuItem *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.tag forKey:BSCopiesKey];
    BSDeleteOldCopies();
}
- (void)deleteNow:(id)sender {
    (void)sender;
    BSDeleteCopies(0);
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(setLife:)) item.state = item.tag == (NSInteger)BSCopiesLife() ? NSControlStateValueOn : NSControlStateValueOff;
    return YES;
}
@end

void BSAddCopiesMenu(NSMenu *menu) {
    static BSCopiesTarget *target = nil;
    target = [[BSCopiesTarget alloc] init];
    NSMenu *choices = [[NSMenu alloc] init];
    const struct { __unsafe_unretained NSString *title; NSInteger life; } lives[] = {
        {@"After 1 hour", 3600}, {@"After 1 day", 24 * 3600}, {@"After 1 week", 7 * 24 * 3600}, {@"Never", 0}};
    for (size_t i = 0; i < sizeof(lives) / sizeof(lives[0]); i++) {
        NSMenuItem *item = [choices addItemWithTitle:lives[i].title action:@selector(setLife:) keyEquivalent:@""];
        item.target = target;
        item.tag = lives[i].life;
    }
    [choices addItem:NSMenuItem.separatorItem];
    [choices addItemWithTitle:@"Delete them now" action:@selector(deleteNow:) keyEquivalent:@""].target = target;
    [menu addItemWithTitle:@"Delete dragged captures" action:nil keyEquivalent:@""].submenu = choices;

    BSDeleteOldCopies();
    NSTimer *sweep = [NSTimer scheduledTimerWithTimeInterval:15 * 60 repeats:YES block:^(NSTimer *timer) {
      (void)timer;
      BSDeleteOldCopies();
    }];
    sweep.tolerance = 120;
}
