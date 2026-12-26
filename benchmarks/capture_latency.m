// Time from pressing the capture shortcut to the first frame on screen that shows the overlay.
// Usage: capture_latency PID [RUNS]. Needs Screen Recording and Accessibility for the terminal.
// It presses Option+Shift+4 and Esc like a keyboard and reads the frames that macOS displays.
#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <libproc.h>
#include <mach/mach_time.h>

static double Milliseconds(uint64_t from, uint64_t to) {
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    return (double)((int64_t)to - (int64_t)from) * base.numer / base.denom / 1e6;
}

static void Key(CGKeyCode code, CGEventFlags flags) {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    for (int down = 1; down >= 0; down--) {
        CGEventRef event = CGEventCreateKeyboardEvent(source, code, down);
        CGEventSetFlags(event, flags);
        CGEventPost(kCGHIDEventTap, event);
        CFRelease(event);
    }
    CFRelease(source);
}

// When a full-screen window of `pid` is up, how much brighter or darker the screen is does not
// matter: the first complete frame with most of the display changed is the one that shows it.
@interface Frames : NSObject <SCStreamOutput>
@property(atomic) uint64_t pressed, seen;
@end
@implementation Frames
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || !self.pressed || self.seen) return;
    NSDictionary *info = [(__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false) firstObject];
    if ([info[SCStreamFrameInfoStatus] intValue] != SCFrameStatusComplete) return;
    const uint64_t shown = [info[SCStreamFrameInfoDisplayTime] unsignedLongLongValue];
    double area = 0;
    for (NSDictionary *each in info[SCStreamFrameInfoDirtyRects]) {
        CGRect rect;
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)each, &rect);
        area = MAX(area, rect.size.width * rect.size.height);
    }
    CVImageBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
    if (shown > self.pressed && area > CVPixelBufferGetWidth(pixels) * CVPixelBufferGetHeight(pixels) * 0.5) self.seen = shown;
}
@end

static BOOL HasOverlay(pid_t pid) {
    const CGRect display = CGDisplayBounds(CGMainDisplayID());
    for (NSDictionary *window in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID))) {
        CGRect bounds;
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge id)kCGWindowBounds], &bounds);
        if ([window[(__bridge id)kCGWindowOwnerPID] intValue] == pid && bounds.size.width * bounds.size.height > display.size.width * display.size.height / 2) return YES;
    }
    return NO;
}

static double Footprint(pid_t pid) {
    struct rusage_info_v4 info = {0};
    proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&info);
    return info.ri_phys_footprint / 1048576.0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        const pid_t pid = argc > 1 ? atoi(argv[1]) : 0;
        const int runs = argc > 2 ? atoi(argv[2]) : 21;
        if (!AXIsProcessTrusted()) { puts("Accessibility is not granted"); return 1; }
        printf("idle memory %.1f MiB\n", Footprint(pid));
        __block SCStream *stream = nil;
        Frames *frames = [Frames new];
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
          if (error) exit(2);
          SCDisplay *display = content.displays.firstObject;
          for (SCDisplay *each in content.displays) if (each.displayID == CGMainDisplayID()) display = each;
          SCStreamConfiguration *configuration = [SCStreamConfiguration new];
          configuration.width = display.width / 4;
          configuration.height = display.height / 4;
          configuration.minimumFrameInterval = CMTimeMake(1, 240);
          configuration.queueDepth = 8;
          configuration.showsCursor = NO;
          stream = [[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]] configuration:configuration delegate:nil];
          [stream addStreamOutput:frames type:SCStreamOutputTypeScreen sampleHandlerQueue:dispatch_queue_create("frames", 0) error:nil];
          [stream startCaptureWithCompletionHandler:^(NSError *failure) { if (failure) exit(3); dispatch_semaphore_signal(ready); }];
        }];
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        usleep(800000);
        NSMutableArray<NSNumber *> *times = [NSMutableArray array];
        for (int i = 0; i < runs; i++) {
            frames.seen = 0;
            const uint64_t pressed = mach_absolute_time();
            frames.pressed = pressed;
            Key(21, kCGEventFlagMaskAlternate | kCGEventFlagMaskShift);
            usleep(450000);
            const BOOL up = HasOverlay(pid);
            const double took = Milliseconds(pressed, frames.seen);
            if (up && frames.seen) {
                if (i == 0) printf("first press %.1f ms\n", took);
                else [times addObject:@(took)];
            } else printf("run %d: overlay %d frame %d\n", i, up, frames.seen != 0);
            frames.pressed = 0;
            if (up) Key(53, 0);
            usleep(700000 + arc4random_uniform(16000));
        }
        [times sortUsingSelector:@selector(compare:)];
        if (times.count) printf("median %.1f ms (%.1f to %.1f), %lu presses\n", times[times.count / 2].doubleValue, times.firstObject.doubleValue, times.lastObject.doubleValue, times.count);
        printf("memory after %.1f MiB\n", Footprint(pid));
    }
}
