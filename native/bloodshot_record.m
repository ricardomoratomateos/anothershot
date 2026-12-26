// Screen recording: what to record is decided elsewhere, this only talks to macOS.
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>

#include <poll.h>

#import "bloodshot_shared.h"

static const int32_t BSFrameRate = 60;
// The hardware H.264 encoder takes nothing larger.
static const double BSMaxVideoWidth = 4096;
static const double BSMaxVideoHeight = 2304;
static const double BSBitsPerPixel = 0.08;
static const double BSFragmentSeconds = 2;

static CMTime BSNow(void) {
    return CMClockGetTime(CMClockGetHostTimeClock());
}

NSString *BSPath(const uint8_t *path, size_t len) {
    return path && len ? [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding] : nil;
}

#pragma mark - Recorder

// Samples arrive on `queue`; everything below is only touched there, except where noted.
@interface BSRecorder : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) SCStream *stream;
@property(nonatomic, strong) AVAssetWriter *writer;
@property(nonatomic, strong) AVAssetWriterInput *video;
@property(nonatomic, strong) AVAssetWriterInput *system;
@property(nonatomic, strong) AVAssetWriterInput *microphone;
@property(nonatomic) BOOL started;
@property(nonatomic) CMTime startedAt;
@property(nonatomic) CMTime pausedAt;  // invalid while recording
@property(nonatomic) CMTime resumedAt;
@property(nonatomic) CMTime skipped;   // total length of the pauses
@property(nonatomic) uint64_t frames;
@property(nonatomic) uint64_t dropped;
@property(atomic) BOOL ended;  // read on the main thread
@property(nonatomic, strong) dispatch_source_t pointerTimer;
@property(nonatomic) FILE *pointerLog;
@property(nonatomic) CGRect area;  // what is recorded, in global points from the top left
@property(nonatomic) uint32_t windowID;  // 0 = not one window
@property(nonatomic) double pixelsPerPoint;
@property(nonatomic) uint64_t pointerTicks;
@property(nonatomic) CGPoint pointer;
@property(nonatomic) BOOL pressed;
@property(nonatomic) int shape;
@end

// The order of `PointerShape`.
enum { BSShapeArrow, BSShapeText, BSShapeHand, BSShapeOpenHand, BSShapeClosedHand, BSShapeCross, BSShapeHorizontal, BSShapeVertical, BSShapeHidden };

static int BSPointerShape(void) {
    static NSArray<NSCursor *> *known = nil;
    static NSMutableArray<NSData *> *pictures = nil;
    if (!known) {
        known = @[ NSCursor.arrowCursor, NSCursor.IBeamCursor, NSCursor.pointingHandCursor, NSCursor.openHandCursor,
                   NSCursor.closedHandCursor, NSCursor.crosshairCursor, NSCursor.resizeLeftRightCursor, NSCursor.resizeUpDownCursor ];
        pictures = [NSMutableArray array];
        for (NSCursor *cursor in known) [pictures addObject:cursor.image.TIFFRepresentation ?: NSData.data];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSCursor *now = NSCursor.currentSystemCursor;  // the only way to see another app's cursor
#pragma clang diagnostic pop
    if (!now) return BSShapeHidden;
    NSData *picture = nil;
    for (NSUInteger i = 0; i < known.count; i++) {
        if (!NSEqualPoints(known[i].hotSpot, now.hotSpot) || !NSEqualSizes(known[i].image.size, now.image.size)) continue;
        picture = picture ?: now.image.TIFFRepresentation;
        if ([picture isEqual:pictures[i]]) return (int)i;
    }
    return BSShapeArrow;
}

@implementation BSRecorder

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("bloodshot.record", DISPATCH_QUEUE_SERIAL);
        _pausedAt = kCMTimeInvalid;
        _resumedAt = kCMTimeInvalid;
        _skipped = kCMTimeZero;
    }
    return self;
}

- (AVAssetWriterInput *)audioInputWithChannels:(int)channels {
    AVAssetWriterInput *input = [AVAssetWriterInput
        assetWriterInputWithMediaType:AVMediaTypeAudio
                       outputSettings:@{
                           AVFormatIDKey : @(kAudioFormatMPEG4AAC),
                           AVSampleRateKey : @48000,
                           AVNumberOfChannelsKey : @(channels),
                           AVEncoderBitRateKey : @(96000 * channels),
                       }];
    input.expectsMediaDataInRealTime = YES;
    [self.writer addInput:input];
    return input;
}

- (BOOL)openMovie:(NSString *)path width:(size_t)width height:(size_t)height options:(BsRecordOptions)options {
    NSError *error = nil;
    self.writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeQuickTimeMovie error:&error];
    if (!self.writer) {
        NSLog(@"bloodshot: record: %@", error.localizedDescription);
        return NO;
    }
    // Written in pieces, so that a crash loses the last seconds and not the recording.
    self.writer.movieFragmentInterval = CMTimeMakeWithSeconds(BSFragmentSeconds, 600);
    self.writer.initialMovieFragmentInterval = CMTimeMakeWithSeconds(1, 600);
    self.video = [AVAssetWriterInput
        assetWriterInputWithMediaType:AVMediaTypeVideo
                       outputSettings:@{
                           AVVideoCodecKey : AVVideoCodecTypeH264,
                           AVVideoWidthKey : @(width),
                           AVVideoHeightKey : @(height),
                           AVVideoColorPropertiesKey : @{
                               AVVideoColorPrimariesKey : AVVideoColorPrimaries_ITU_R_709_2,
                               AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
                               AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_709_2,
                           },
                           AVVideoCompressionPropertiesKey : @{
                               AVVideoAverageBitRateKey : @((double)width * height * BSFrameRate * BSBitsPerPixel),
                               AVVideoExpectedSourceFrameRateKey : @(BSFrameRate),
                               AVVideoMaxKeyFrameIntervalDurationKey : @2,
                               AVVideoAllowFrameReorderingKey : @NO,
                               AVVideoProfileLevelKey : AVVideoProfileLevelH264HighAutoLevel,
                           },
                       }];
    self.video.expectsMediaDataInRealTime = YES;
    if (![self.writer canAddInput:self.video]) return NO;
    [self.writer addInput:self.video];
    if (options.system_audio) self.system = [self audioInputWithChannels:2];
    if (options.microphone) self.microphone = [self audioInputWithChannels:1];
    if ([self.writer startWriting]) return YES;
    NSLog(@"bloodshot: record: %@", self.writer.error.localizedDescription);
    return NO;
}

// The sample moved back by the pauses before it, or NULL if it was taken during one.
- (CMSampleBufferRef)copyWithoutPauses:(CMSampleBufferRef)sample CF_RETURNS_RETAINED {
    const CMTime at = CMSampleBufferGetPresentationTimeStamp(sample);
    if (CMTIME_IS_VALID(self.pausedAt) && CMTimeCompare(at, self.pausedAt) >= 0) return NULL;
    if (CMTIME_IS_VALID(self.resumedAt) && CMTimeCompare(at, self.resumedAt) < 0) return NULL;
    if (CMTimeCompare(self.skipped, kCMTimeZero) == 0) return (CMSampleBufferRef)CFRetain(sample);

    CMItemCount count = 0;
    CMSampleBufferGetSampleTimingInfoArray(sample, 0, NULL, &count);
    if (count == 0) return NULL;
    CMSampleTimingInfo *timing = calloc((size_t)count, sizeof *timing);
    CMSampleBufferGetSampleTimingInfoArray(sample, count, timing, &count);
    for (CMItemCount i = 0; i < count; i++) {
        timing[i].presentationTimeStamp = CMTimeSubtract(timing[i].presentationTimeStamp, self.skipped);
        if (CMTIME_IS_VALID(timing[i].decodeTimeStamp)) {
            timing[i].decodeTimeStamp = CMTimeSubtract(timing[i].decodeTimeStamp, self.skipped);
        }
    }
    CMSampleBufferRef moved = NULL;
    CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sample, count, timing, &moved);
    free(timing);
    return moved;
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    (void)stream;
    if (self.ended || !CMSampleBufferIsValid(sample) || self.writer.status != AVAssetWriterStatusWriting) return;
    const BOOL isVideo = type == SCStreamOutputTypeScreen;
    if (isVideo) {
        // macOS also reports idle moments, which carry no picture.
        NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, NO);
        NSNumber *status = attachments.firstObject[SCStreamFrameInfoStatus];
        if (status.integerValue != SCFrameStatusComplete || !CMSampleBufferGetImageBuffer(sample)) return;
    } else if (!self.started) {
        return;  // the movie starts with its first picture
    }
    CMSampleBufferRef kept = [self copyWithoutPauses:sample];
    if (!kept) return;
    if (!self.started) {
        self.startedAt = CMSampleBufferGetPresentationTimeStamp(kept);
        [self.writer startSessionAtSourceTime:self.startedAt];
        self.started = YES;
    }
    AVAssetWriterInput *input = isVideo ? self.video : type == SCStreamOutputTypeAudio ? self.system : self.microphone;
    const BOOL ok = input.readyForMoreMediaData && [input appendSampleBuffer:kept];
    if (isVideo) {
        if (ok) self.frames++; else self.dropped++;
    }
    CFRelease(kept);
    if (self.writer.status == AVAssetWriterStatusFailed) {
        NSLog(@"bloodshot: record: %@", self.writer.error.localizedDescription);
        self.ended = YES;
        BSWakeMain();
    }
}

static void BSWakeMain(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ BSWake(); });
}

// The user stopped it from the menu bar, or the window or display is gone.
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    (void)stream;
    NSLog(@"bloodshot: record: stopped by macOS: %@", error.localizedDescription);
    self.ended = YES;
    BSWakeMain();
}

// The pointer is written next to the movie instead of into it, so that it can be drawn later:
// larger, smoother and with the camera on it. Runs on `queue`, which owns the clock.
- (void)followPointerInto:(NSString *)path {
    self.pointerLog = fopen(path.fileSystemRepresentation, "w");
    self.pointer = CGPointMake(-1, -1);
    if (!self.pointerLog) return;
    self.pointerTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(self.pointerTimer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 120, NSEC_PER_MSEC);
    __weak BSRecorder *weak = self;
    dispatch_source_set_event_handler(self.pointerTimer, ^{ @autoreleasepool { [weak logPointer]; } });
    dispatch_resume(self.pointerTimer);
}

- (void)logPointer {
    if (!self.started || self.ended || CMTIME_IS_VALID(self.pausedAt)) return;
    const uint64_t tick = self.pointerTicks++;
    if (self.windowID && tick % 12 == 0) {
        NSArray<NSDictionary *> *found = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, self.windowID));
        NSDictionary *bounds = found.firstObject[(__bridge NSString *)kCGWindowBounds];
        CGRect area;
        if (bounds && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &area)) self.area = area;
    }
    CGEventRef event = CGEventCreate(NULL);
    if (!event) return;
    const CGPoint at = CGEventGetLocation(event);
    CFRelease(event);
    const BOOL pressed = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft);
    const int shape = !CGRectContainsPoint(self.area, at) ? BSShapeHidden : tick % 4 == 0 ? BSPointerShape() : self.shape;
    const char kind = pressed == self.pressed ? 'm' : pressed ? 'd' : 'u';
    if (kind == 'm' && shape == self.shape && CGPointEqualToPoint(at, self.pointer)) return;
    // A click outside, on Bloodshot's own bar for one, is not part of the recording.
    const char written = kind == 'd' && shape == BSShapeHidden ? 'm' : kind;
    const CMTime time = CMTimeSubtract(CMTimeSubtract(BSNow(), self.skipped), self.startedAt);
    fprintf(self.pointerLog, "%c %.4f %.1f %.1f %d\n", written, MAX(0, CMTimeGetSeconds(time)),
            (at.x - self.area.origin.x) * self.pixelsPerPoint, (at.y - self.area.origin.y) * self.pixelsPerPoint, shape);
    self.pointer = at;
    self.pressed = pressed;
    self.shape = shape;
    if (tick % 120 < 4) fflush(self.pointerLog);
}

// The three below are called on the main thread.
- (void)togglePause {
    const CMTime now = BSNow();
    dispatch_sync(self.queue, ^{
      if (CMTIME_IS_VALID(self.pausedAt)) {
          self.skipped = CMTimeAdd(self.skipped, CMTimeSubtract(now, self.pausedAt));
          self.resumedAt = now;
          self.pausedAt = kCMTimeInvalid;
      } else {
          self.pausedAt = now;
      }
    });
}

- (NSTimeInterval)elapsed {
    __block NSTimeInterval seconds = 0;
    dispatch_sync(self.queue, ^{
      if (!self.started) return;
      const CMTime now = CMTIME_IS_VALID(self.pausedAt) ? self.pausedAt : BSNow();
      seconds = CMTimeGetSeconds(CMTimeSubtract(CMTimeSubtract(now, self.skipped), self.startedAt));
    });
    return MAX(0, seconds);
}

- (BOOL)finish {
    const CMTime now = BSNow();
    BSAwait(BSCaptureDeadline(), ^(BSFinish finish) {
      [self.stream stopCaptureWithCompletionHandler:^(NSError *error) { finish(@YES, error); }];
    });
    __block BOOL usable = NO;
    dispatch_sync(self.queue, ^{
      self.ended = YES;
      if (self.pointerTimer) dispatch_source_cancel(self.pointerTimer);
      if (self.pointerLog) fclose(self.pointerLog);
      self.pointerLog = NULL;
      usable = self.started && self.writer.status == AVAssetWriterStatusWriting;
      if (!usable) return;
      // A still screen sends no frames, so the last one has to last until now.
      const CMTime end = CMTIME_IS_VALID(self.pausedAt) ? self.pausedAt : now;
      [self.video markAsFinished];
      [self.system markAsFinished];
      [self.microphone markAsFinished];
      [self.writer endSessionAtSourceTime:CMTimeSubtract(end, self.skipped)];
    });
    if (!usable) {
        if (self.writer.status == AVAssetWriterStatusWriting) [self.writer cancelWriting];
        return NO;
    }
    BSAwait([NSDate dateWithTimeIntervalSinceNow:60], ^(BSFinish finish) {
      [self.writer finishWritingWithCompletionHandler:^{ finish(@YES, nil); }];
    });
    NSLog(@"bloodshot: recorded %llu frames, %llu dropped", self.frames, self.dropped);
    if (self.writer.status == AVAssetWriterStatusCompleted) return YES;
    NSLog(@"bloodshot: record: %@", self.writer.error.localizedDescription);
    return NO;
}
@end

#pragma mark - Bar

@implementation BSPill {
    NSColor *_fill;
    NSColor *_hover;
}
- (NSSize)intrinsicContentSize {
    const CGFloat height = 30;
    if (self.imagePosition == NSImageOnly) return NSMakeSize(height, height);
    return NSMakeSize(ceil(super.intrinsicContentSize.width) + 24, height);
}
// AppKit lays buttons out by an inner rectangle, which would make the round ones oval.
- (NSEdgeInsets)alignmentRectInsets {
    return NSEdgeInsetsZero;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *area in self.trackingAreas.copy) {
        if (area.owner == self) [self removeTrackingArea:area];
    }
    const NSTrackingAreaOptions options = NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect;
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:options owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    if (self.enabled) self.layer.backgroundColor = _hover.CGColor;
}
- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.layer.backgroundColor = _fill.CGColor;
}
- (void)showTitle:(NSString *)title symbol:(NSString *)symbol style:(BSPillStyle)style {
    NSColor *ink = [NSColor colorWithWhite:1 alpha:style == BSPillPlain ? 0.85 : 1];
    if (style == BSPillRed) {
        _fill = [NSColor colorWithSRGBRed:0.93 green:0.20 blue:0.24 alpha:1];
        _hover = [NSColor colorWithSRGBRed:1 green:0.32 blue:0.35 alpha:1];
    } else {
        _fill = [NSColor colorWithWhite:1 alpha:style == BSPillOn ? 0.24 : 0.07];
        _hover = [NSColor colorWithWhite:1 alpha:style == BSPillOn ? 0.32 : 0.16];
    }
    self.bordered = NO;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 15;
    self.layer.backgroundColor = _fill.CGColor;

    // The shortcut comes after two spaces and is quieter than the name.
    const NSRange gap = [title rangeOfString:@"  "];
    NSString *name = gap.length ? [title substringToIndex:gap.location] : title;
    NSMutableAttributedString *words = [[NSMutableAttributedString alloc]
        initWithString:symbol && name.length ? [@" " stringByAppendingString:name] : name
            attributes:@{
                NSForegroundColorAttributeName : ink,
                NSFontAttributeName : [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
            }];
    if (gap.length) {
        [words appendAttributedString:[[NSAttributedString alloc]
                                          initWithString:[@"  " stringByAppendingString:[title substringFromIndex:NSMaxRange(gap)]]
                                              attributes:@{
                                                  NSForegroundColorAttributeName : [NSColor colorWithWhite:1 alpha:0.5],
                                                  NSFontAttributeName : [NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
                                              }]];
    }
    self.attributedTitle = words;
    NSImageSymbolConfiguration *look = [[NSImageSymbolConfiguration configurationWithPointSize:12 weight:NSFontWeightSemibold]
        configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[ ink ]]];
    self.image = symbol ? [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] imageWithSymbolConfiguration:look] : nil;
    self.imagePosition = !symbol ? NSNoImage : title.length ? NSImageLeading : NSImageOnly;
    self.imageHugsTitle = YES;
    [self invalidateIntrinsicContentSize];
}
@end

BSPill *BSMakePill(NSString *title, NSString *symbol, BSPillStyle style, id target, SEL action) {
    BSPill *pill = [[BSPill alloc] init];
    pill.target = target;
    pill.action = action;
    [pill showTitle:title symbol:symbol style:style];
    return pill;
}

// A round button without a name on it.
BSPill *BSRoundPill(NSString *symbol, NSString *name, BSPillStyle style, id target, SEL action) {
    BSPill *pill = BSMakePill(@"", symbol, style, target, action);
    pill.toolTip = name;
    pill.accessibilityLabel = name;
    [pill setFrameSize:pill.intrinsicContentSize];
    return pill;
}

static NSView *BSDivider(void) {
    NSView *line = [[NSView alloc] init];
    line.wantsLayer = YES;
    line.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
    [line.widthAnchor constraintEqualToConstant:1].active = YES;
    [line.heightAnchor constraintEqualToConstant:18].active = YES;
    return line;
}

// The bar has two lives: choosing the sounds, and controlling the recording.
@interface BSRecordBar : NSObject
@property(nonatomic) BsRecordOptions options;
@property(nonatomic) NSRect area;
@property(nonatomic) NSRect visible;
@property(nonatomic, strong) NSPanel *panel;
@property(nonatomic, strong) NSPanel *outline;
@property(nonatomic, strong) BSPill *microphoneButton;
@property(nonatomic, strong) BSPill *systemButton;
@property(nonatomic, strong) BSPill *pauseButton;
@property(nonatomic, strong) NSTextField *clock;
@property(nonatomic, strong) NSView *light;  // red while it records
@property(nonatomic) BOOL done;
@property(nonatomic) BOOL cancelled;
@property(nonatomic) BOOL paused;
@end

static BSRecorder *BSRecording = nil;
static BSRecordBar *BSControls = nil;

@implementation BSRecordBar

- (void)showViews:(NSArray<NSView *> *)views {
    NSStackView *row = [NSStackView stackViewWithViews:views];
    row.spacing = 8;
    // A round end needs the same air around the last button as above it.
    row.edgeInsets = NSEdgeInsetsMake(0, [views.firstObject isKindOfClass:BSPill.class] ? 7 : 16, 0, 7);
    const NSSize size = NSMakeSize(ceil(row.fittingSize.width), 44);
    [self.panel orderOut:nil];
    self.panel = BSBar(size, self.area, self.visible);
    row.frame = (NSRect){NSZeroPoint, size};
    row.translatesAutoresizingMaskIntoConstraints = YES;
    self.panel.allowsToolTipsWhenApplicationIsInactive = YES;
    [self.panel.contentView addSubview:row];
    [self.panel orderFrontRegardless];
}

- (void)showSounds {
    const BOOL microphone = self.options.microphone != 0, system = self.options.system_audio != 0;
    [self.microphoneButton showTitle:@"Mic"
                              symbol:microphone ? @"mic.fill" : @"mic.slash.fill"
                               style:microphone ? BSPillOn : BSPillPlain];
    [self.systemButton showTitle:@"Mac sound"
                          symbol:system ? @"speaker.wave.2.fill" : @"speaker.slash.fill"
                           style:system ? BSPillOn : BSPillPlain];
}

- (void)showSetup {
    self.microphoneButton = BSMakePill(@"Mic", nil, BSPillPlain, self, @selector(toggleMicrophone:));
    self.systemButton = BSMakePill(@"Mac sound", nil, BSPillPlain, self, @selector(toggleSystem:));
    // Room for the wider of the two icons, so that the bar does not move when a sound is turned on.
    const BsRecordOptions chosen = self.options;
    CGFloat microphone = 0, system = 0;
    for (int32_t on = 0; on < 2; on++) {
        _options.microphone = _options.system_audio = on;
        [self showSounds];
        microphone = MAX(microphone, self.microphoneButton.intrinsicContentSize.width);
        system = MAX(system, self.systemButton.intrinsicContentSize.width);
    }
    [self.microphoneButton.widthAnchor constraintEqualToConstant:microphone].active = YES;
    [self.systemButton.widthAnchor constraintEqualToConstant:system].active = YES;
    self.options = chosen;
    [self showSounds];
    [self showViews:@[
        self.microphoneButton, self.systemButton, BSDivider(),
        BSRoundPill(@"xmark", @"Cancel (esc)", BSPillPlain, self, @selector(cancel:)),
        BSMakePill(@"Record", @"record.circle", BSPillRed, self, @selector(finish:))
    ]];
}

- (void)showLive {
    self.light = [[NSView alloc] init];
    self.light.wantsLayer = YES;
    self.light.layer.cornerRadius = 4.5;
    [self.light.widthAnchor constraintEqualToConstant:9].active = YES;
    [self.light.heightAnchor constraintEqualToConstant:9].active = YES;
    self.clock = [NSTextField labelWithString:@"00:00"];
    self.clock.font = [NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightSemibold];
    [self.clock.widthAnchor constraintGreaterThanOrEqualToConstant:46].active = YES;
    self.pauseButton = BSRoundPill(@"pause.fill", @"Pause", BSPillPlain, self, @selector(pause:));
    NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObjects:self.light, self.clock, nil];
    if (self.options.agent) {
        NSTextField *who = [NSTextField labelWithString:@"Your agent is recording"];
        who.font = [NSFont systemFontOfSize:13];
        who.textColor = [NSColor colorWithWhite:1 alpha:0.7];
        [views addObject:who];
    }
    BSPill *stop = BSRoundPill(@"stop.fill", self.options.agent ? @"Stop" : @"Stop (⌥⇧5)", BSPillRed, self, @selector(finish:));
    [views addObjectsFromArray:@[ BSDivider(), self.pauseButton, stop ]];
    [self showViews:views];
    [self tick];
}

- (void)tick {
    const long seconds = (long)BSRecording.elapsed;
    NSString *time = seconds < 3600
                         ? [NSString stringWithFormat:@"%02ld:%02ld", seconds / 60, seconds % 60]
                         : [NSString stringWithFormat:@"%ld:%02ld:%02ld", seconds / 3600, seconds / 60 % 60, seconds % 60];
    self.clock.stringValue = time;
    self.clock.textColor = [NSColor colorWithWhite:1 alpha:self.paused ? 0.5 : 1];
    self.light.layer.backgroundColor = (self.paused ? [NSColor colorWithWhite:1 alpha:0.35] : NSColor.systemRedColor).CGColor;
    BSStatus.button.title = [@" " stringByAppendingString:time];
}

- (void)close {
    [self.panel orderOut:nil];
    [self.outline orderOut:nil];
}

- (void)toggleSystem:(id)sender {
    (void)sender;
    _options.system_audio = !_options.system_audio;
    [self showSounds];
}

- (void)toggleMicrophone:(id)sender {
    (void)sender;
    if (!_options.microphone && !BSMicrophoneAllowed()) return;
    _options.microphone = !_options.microphone;
    [self showSounds];
}

static BOOL BSMicrophoneAllowed(void) {
    const AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (status == AVAuthorizationStatusAuthorized) return YES;
    if (status == AVAuthorizationStatusNotDetermined) {
        id allowed = BSAwait([NSDate dateWithTimeIntervalSinceNow:120], ^(BSFinish finish) {
          [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                   completionHandler:^(BOOL granted) { finish(@(granted), nil); }];
        });
        return [allowed boolValue];
    }
    NSString *pane = @"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone";
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:pane]];
    return NO;
}

- (void)pause:(id)sender {
    (void)sender;
    [BSRecording togglePause];
    self.paused = !self.paused;
    self.pauseButton.toolTip = self.paused ? @"Resume" : @"Pause";
    self.pauseButton.accessibilityLabel = self.pauseButton.toolTip;
    [self.pauseButton showTitle:@""
                         symbol:self.paused ? @"play.fill" : @"pause.fill"
                          style:self.paused ? BSPillOn : BSPillPlain];
    [self tick];
}

- (void)finish:(id)sender {
    (void)sender;
    self.done = YES;
}

- (void)cancel:(id)sender {
    (void)sender;
    self.cancelled = YES;
}

// 3, 2, 1 over the area. NO if the user cancels.
- (BOOL)countDown {
    const CGFloat side = 150;
    NSPanel *panel = BSFloatingPanel(NSMakeRect(floor(NSMidX(self.area) - side / 2), floor(NSMidY(self.area) - side / 2), side, side));
    panel.ignoresMouseEvents = YES;
    NSView *circle = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, side, side)];
    circle.wantsLayer = YES;
    circle.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.85].CGColor;
    circle.layer.cornerRadius = side / 2;
    NSTextField *number = [NSTextField labelWithString:@"3"];
    number.font = [NSFont monospacedDigitSystemFontOfSize:84 weight:NSFontWeightBold];
    number.textColor = NSColor.whiteColor;
    number.alignment = NSTextAlignmentCenter;
    number.frame = NSMakeRect(0, 24, side, 102);
    [circle addSubview:number];
    panel.contentView = circle;
    [panel orderFrontRegardless];
    for (int left = 3; left > 0 && !self.cancelled && !BSPendingQuit; left--) {
        number.stringValue = [NSString stringWithFormat:@"%d", left];
        NSDate *next = [NSDate dateWithTimeIntervalSinceNow:0.8];
        while (next.timeIntervalSinceNow > 0 && !self.cancelled && !BSPendingQuit) BSPump(next);
    }
    [panel orderOut:nil];
    [CATransaction flush];
    return !self.cancelled && !BSPendingQuit;
}
@end

#pragma mark - Contract

int32_t bs_record_setup(const BsTarget *target, BsRecordOptions *options) {
    if (!target || !options || BSControls) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSRect area;
        NSScreen *screen = BSScreenOf(&target->area, &area);
        if (!screen) return 0;
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        BSRecordBar *bar = [[BSRecordBar alloc] init];
        bar.area = area;
        bar.visible = screen.visibleFrame;
        // A permission removed since the last time would record silence.
        const BOOL microphone = [defaults boolForKey:@"recordMicrophone"] &&
                                [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
        bar.options = (BsRecordOptions){.microphone = microphone, .system_audio = [defaults boolForKey:@"recordSystemAudio"]};
        // A window can move, and the whole screen needs no outline.
        if (target->kind == BS_TARGET_AREA) bar.outline = BSOutline(area);
        [bar.outline orderFrontRegardless];
        [bar showSetup];
        BSRestoreFrontApp();
        BSControls = bar;
        __weak BSRecordBar *weak = bar;
        BSHotKeySink = ^(UInt32 key) {
          if (key == BS_KEY_DONE || key == BS_EVENT_RECORD) weak.done = YES;
          if (key == BS_KEY_CANCEL) weak.cancelled = YES;
        };
        BSTakeKeys();
        while (!bar.done && !bar.cancelled && !BSPendingQuit) {
            BSPump(NSDate.distantFuture);
            if (BSPendingCapture == BS_EVENT_RECORD) bar.done = YES;
            BSPendingCapture = 0;
        }
        BOOL go = bar.done && !bar.cancelled && !BSPendingQuit;
        [bar.panel orderOut:nil];
        if (go) go = [bar countDown];
        BSReleaseKeys();
        if (!go) {
            BSHotKeySink = nil;
            [bar close];
            BSControls = nil;
            return 0;
        }
        *options = bar.options;
        [defaults setBool:options->microphone != 0 forKey:@"recordMicrophone"];
        [defaults setBool:options->system_audio != 0 forKey:@"recordSystemAudio"];
        return 1;
    }
}

static void BSEndControls(void) {
    BSHotKeySink = nil;
    [BSControls close];
    BSControls = nil;
    BSPendingCapture = 0;
    BSStatus.button.title = @"";
    BSStatus.button.imagePosition = NSImageOnly;
    BSStatus.button.contentTintColor = nil;
    BSStatus.length = NSSquareStatusItemLength;
}

int32_t bs_record_begin(const BsTarget *target, const BsRecordOptions *options, const uint8_t *path, size_t path_len) {
    if (!target || !options || BSRecording) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSString *file = BSPath(path, path_len);
        NSRect area;
        NSScreen *screen = BSScreenOf(&target->area, &area);
        if (!file || !screen) {
            BSEndControls();
            return 0;
        }
        if (!BSControls) {  // no setup before: an agent started it
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
            BSControls = [[BSRecordBar alloc] init];
            BSControls.area = area;
            BSControls.visible = screen.visibleFrame;
        }
        BSControls.options = *options;
        // Shown before the filter is made: Bloodshot is only excluded once it has windows on screen.
        [BSControls showLive];
        BSPumpFor(0.12);
        NSDate *deadline = BSCaptureDeadline();
        SCShareableContent *content = BSShareableContent(target->kind != BS_TARGET_WINDOW, deadline);
        SCContentFilter *filter = nil;
        if (target->kind == BS_TARGET_WINDOW) {
            for (SCWindow *window in content.windows) {
                if (window.windowID == target->window_id) filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
            }
        } else {
            filter = BSDisplayFilter(content, BSDisplayOf(screen));
        }
        const CGRect source = target->kind == BS_TARGET_AREA ? BSSourceRect(area, screen) : CGRectNull;
        const CGSize points = CGRectIsNull(source) ? filter.contentRect.size : source.size;
        const double scale = MIN(filter.pointPixelScale, MIN(BSMaxVideoWidth / points.width, BSMaxVideoHeight / points.height));
        // 4:2:0 video needs even sides.
        const size_t width = (size_t)(points.width * scale / 2) * 2;
        const size_t height = (size_t)(points.height * scale / 2) * 2;

        SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
        if (!CGRectIsNull(source)) configuration.sourceRect = source;
        configuration.width = width;
        configuration.height = height;
        configuration.minimumFrameInterval = CMTimeMake(1, BSFrameRate);
        configuration.queueDepth = 8;
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        configuration.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
        configuration.colorSpaceName = kCGColorSpaceITUR_709;
        configuration.captureResolution = SCCaptureResolutionBest;
        configuration.showsCursor = NO;
        configuration.ignoreShadowsSingleWindow = YES;
        configuration.capturesAudio = options->system_audio != 0;
        configuration.sampleRate = 48000;
        configuration.channelCount = 2;
        configuration.excludesCurrentProcessAudio = YES;
        configuration.captureMicrophone = options->microphone != 0;

        BSRecorder *recorder = [[BSRecorder alloc] init];
        BOOL ok = filter && width >= 2 && height >= 2 && [recorder openMovie:file width:width height:height options:*options];
        if (ok) {
            recorder.stream = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:recorder];
            NSError *error = nil;
            ok = [recorder.stream addStreamOutput:recorder type:SCStreamOutputTypeScreen sampleHandlerQueue:recorder.queue error:&error];
            if (ok && options->system_audio) {
                ok = [recorder.stream addStreamOutput:recorder type:SCStreamOutputTypeAudio sampleHandlerQueue:recorder.queue error:&error];
            }
            if (ok && options->microphone) {
                ok = [recorder.stream addStreamOutput:recorder type:SCStreamOutputTypeMicrophone sampleHandlerQueue:recorder.queue error:&error];
            }
            if (!ok) NSLog(@"bloodshot: record: %@", error.localizedDescription);
            ok = ok && [BSAwait(deadline, ^(BSFinish finish) {
                   [recorder.stream startCaptureWithCompletionHandler:^(NSError *failure) { finish(failure ? nil : @YES, failure); }];
                 }) boolValue];
        }
        if (!ok) {
            if (recorder.writer.status == AVAssetWriterStatusWriting) [recorder.writer cancelWriting];
            BSEndControls();
            return 0;
        }
        const CGRect displayBounds = CGDisplayBounds(BSDisplayOf(screen));
        recorder.windowID = target->kind == BS_TARGET_WINDOW ? target->window_id : 0;
        recorder.area = target->kind == BS_TARGET_SCREEN ? displayBounds
                        : target->kind == BS_TARGET_AREA ? CGRectOffset(source, displayBounds.origin.x, displayBounds.origin.y)
                                                         : CGRectMake(target->area.x, target->area.y, target->area.w, target->area.h);
        recorder.pixelsPerPoint = scale;
        dispatch_sync(recorder.queue, ^{ [recorder followPointerInto:[file stringByAppendingString:@".pointer"]]; });
        BSRecording = recorder;
        BSControls.done = NO;
        BSPendingCapture = 0;
        return 1;
    }
}

void bs_record_wait(void) {
    if (!BSRecording || !BSControls) return;
    @autoreleasepool {
        BSRecordBar *bar = BSControls;
        BSHotKeySink = ^(UInt32 key) {
          if (key == BS_EVENT_RECORD) bar.done = YES;
        };
        BSStatus.length = NSVariableStatusItemLength;
        BSStatus.button.imagePosition = NSImageLeading;
        BSStatus.button.contentTintColor = NSColor.systemRedColor;
        while (!bar.done && !BSRecording.ended && !BSPendingQuit) {
            [bar tick];
            BSPump([NSDate dateWithTimeIntervalSinceNow:0.2]);
            if (BSPendingCapture == BS_EVENT_RECORD) bar.done = YES;  // from the menu
            BSPendingCapture = 0;
        }
    }
}

int32_t bs_record_target(uint32_t window_id, BsTarget *out) {
    if (!out) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        CGRect area = CGDisplayBounds(BSDisplayOf(BSScreenUnderPointer()));
        if (window_id) {
            NSArray<NSDictionary *> *found = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, window_id));
            NSDictionary *bounds = found.firstObject[(__bridge NSString *)kCGWindowBounds];
            if (!bounds || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, &area)) return 0;
        }
        *out = (BsTarget){.area = {area.origin.x, area.origin.y, area.size.width, area.size.height},
                          .kind = window_id ? BS_TARGET_WINDOW : BS_TARGET_SCREEN,
                          .window_id = window_id};
        return 1;
    }
}

int32_t bs_record_pause(int32_t paused) {
    if (!BSRecording || !BSControls) return 0;
    @autoreleasepool {
        if (BSControls.paused != (paused != 0)) [BSControls pause:nil];
        return 1;
    }
}

int32_t bs_record_ended(void) {
    return BSRecording && (BSRecording.ended || BSControls.done) ? 1 : 0;
}

int32_t bs_record_wait_input(void) {
    if (!NSThread.isMainThread) return 1;
    struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN};
    while (BSRecording) {
        @autoreleasepool {
            if (bs_record_ended()) return 0;
            if (poll(&input, 1, 0) != 0) return 1;  // data, the end of the pipe, or an error that reading reports
            [BSControls tick];
            BSPumpFor(0.05);
        }
    }
    return 1;
}

int32_t bs_record_end(void) {
    if (!BSRecording) return 0;
    @autoreleasepool {
        const BOOL ok = [BSRecording finish];
        BSRecording = nil;
        BSEndControls();
        return ok ? 1 : 0;
    }
}

#pragma mark - Movies

uint64_t bs_movie_frame(const uint8_t *path, size_t path_len, double second) {
    NSString *file = BSPath(path, path_len);
    if (!file || !isfinite(second) || second < 0) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        AVURLAsset *asset = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:file]];
        AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        generator.appliesPreferredTrackTransform = YES;
        generator.requestedTimeToleranceBefore = kCMTimeZero;
        generator.requestedTimeToleranceAfter = kCMTimeZero;
        id image = BSAwait([NSDate dateWithTimeIntervalSinceNow:20], ^(BSFinish finish) {
          [generator generateCGImageAsynchronouslyForTime:CMTimeMakeWithSeconds(second, 600)
                                        completionHandler:^(CGImageRef picture, CMTime actual, NSError *error) {
                                          (void)actual;
                                          finish((__bridge id)picture, error);
                                        }];
        });
        return BSStoreImage(image);
    }
}

void bs_reveal_file(const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        NSString *file = BSPath(path, path_len);
        if (file) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:file] ]];
    }
}
