// The video editor: draws an edit that is decided elsewhere, and says what the user asks for.
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <Speech/Speech.h>

#include <stdatomic.h>

#import "anothershot_shared.h"

static const int32_t BSOutputRate = 60;
static const int32_t BSTimescale = 6000;
static const double BSExportBitsPerPixel = 0.07;
static const int32_t BSNoPointer = 8;
static const uint32_t BSNoteInk = 0xFA3338;

static CMTime BSTime(double seconds) {
    return CMTimeMakeWithSeconds(seconds, BSTimescale);
}

static double BSClipLength(BsClip clip) {
    return (clip.to - clip.from) / clip.speed;
}

#pragma mark - Pointer pictures

// A pointer drawn large: `spot` is where it points, as a fraction of the picture from the top left.
@interface BSPointerPicture : NSObject
@property(nonatomic, strong) CIImage *image;
@property(nonatomic) CGPoint spot;
@property(nonatomic) double height;  // compared with the arrow
@end
@implementation BSPointerPicture
@end

static const CGFloat BSPointerPixels = 384;

static BSPointerPicture *BSDrawPointer(NSString *folder, NSCursor *cursor) {
    // macOS keeps its pointers as vectors; NSCursor only gives small bitmaps of most of them.
    NSString *file = [NSString stringWithFormat:@"/System/Library/Frameworks/ApplicationServices.framework/Frameworks/"
                                                @"HIServices.framework/Resources/cursors/%@/cursor.pdf", folder];
    NSImage *vector = folder.length ? [[NSImage alloc] initWithContentsOfFile:file] : nil;
    NSImage *image = vector ?: cursor.image;
    const NSSize size = cursor.image.size;
    const CGFloat scale = BSPointerPixels / size.height;
    const size_t width = (size_t)ceil(size.width * scale), height = (size_t)BSPointerPixels;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!context) return nil;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
    NSGraphicsContext.currentContext.imageInterpolation = NSImageInterpolationHigh;
    if (vector) {
        CGColorRef shade = CGColorCreateSRGB(0, 0, 0, 0.45);
        CGContextSetShadowWithColor(context, CGSizeMake(0, -scale), 2 * scale, shade);
        CGColorRelease(shade);
    }
    [image drawInRect:NSMakeRect(0, 0, width, height)];
    [NSGraphicsContext restoreGraphicsState];
    CGImageRef drawn = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    BSPointerPicture *picture = [[BSPointerPicture alloc] init];
    picture.image = [CIImage imageWithCGImage:drawn];
    CGImageRelease(drawn);
    picture.spot = CGPointMake(cursor.hotSpot.x / size.width, cursor.hotSpot.y / size.height);
    picture.height = size.height / NSCursor.arrowCursor.image.size.height;
    return picture;
}

// In the order of the shapes that the recorder writes.
static NSArray<BSPointerPicture *> *BSPointerPictures(void) {
    static NSArray<BSPointerPicture *> *pictures = nil;
    if (pictures) return pictures;
    NSArray<NSArray *> *all = @[
        @[ @"", NSCursor.arrowCursor ], @[ @"ibeamhorizontal", NSCursor.IBeamCursor ],
        @[ @"pointinghand", NSCursor.pointingHandCursor ], @[ @"openhand", NSCursor.openHandCursor ],
        @[ @"closedhand", NSCursor.closedHandCursor ], @[ @"cross", NSCursor.crosshairCursor ],
        @[ @"resizeleftright", NSCursor.resizeLeftRightCursor ], @[ @"resizeupdown", NSCursor.resizeUpDownCursor ]
    ];
    NSMutableArray *drawn = [NSMutableArray array];
    for (NSArray *one in all) {
        BSPointerPicture *picture = BSDrawPointer(one[0], one[1]);
        if (!picture) return nil;
        [drawn addObject:picture];
    }
    pictures = drawn;
    return pictures;
}

#pragma mark - Scene

static CIImage *BSCanvasImage(BsCanvas canvas, BOOL alphaOnly, void (^draw)(CGContextRef context));

// The covers of a movie, found by the second.
@interface BSCovers : NSObject
@property(nonatomic, strong) NSData *covers;
@property(nonatomic, strong) NSArray<CIImage *> *panes;
@property(nonatomic, strong) NSArray<NSArray<NSNumber *> *> *bySecond;
@end

@implementation BSCovers
// One frame wider on both sides: a cover early or late by a frame is not seen, a secret is.
static const double BSCoverMargin = 1.0 / 60;

- (instancetype)initWithCovers:(NSData *)covers panes:(NSArray<CIImage *> *)panes seconds:(double)seconds {
    if (!(self = [super init])) return nil;
    _covers = covers;
    _panes = panes;
    const size_t count = (size_t)ceil(seconds) + 1;
    NSMutableArray<NSMutableArray *> *all = [NSMutableArray array];
    for (size_t i = 0; i < count; i++) [all addObject:[NSMutableArray array]];
    const BsCover *each = covers.bytes;
    for (size_t i = 0; i < covers.length / sizeof(BsCover); i++) {
        const size_t first = (size_t)MIN(MAX(0, each[i].from - BSCoverMargin), (double)(count - 1));
        const size_t last = (size_t)MIN(MAX(0, each[i].until + BSCoverMargin), (double)(count - 1));
        for (size_t second = first; second <= last; second++) [all[second] addObject:@(i)];
    }
    _bySecond = all;
    return self;
}

- (CIImage *)cover:(CIImage *)frame at:(double)second {
    const double height = frame.extent.size.height;
    const CGRect whole = frame.extent;
    const BsCover *each = self.covers.bytes;
    for (NSNumber *index in self.bySecond[(NSUInteger)MIN(MAX(0, second), (double)(self.bySecond.count - 1))]) {
        const BsCover cover = each[index.unsignedLongValue];
        if (second < cover.from - BSCoverMargin || second >= cover.until + BSCoverMargin) continue;
        CIImage *pane = self.panes[cover.pane];
        const CGAffineTransform place = CGAffineTransformMakeTranslation(cover.x, height - cover.y - pane.extent.size.height);
        frame = [[pane imageByApplyingTransform:place] imageByCompositingOverImage:frame];
    }
    return [frame imageByCroppingToRect:whole];
}
@end

// A note as it is drawn over the movie.
@interface BSNote : NSObject
@property(nonatomic) BsNote note;
@property(nonatomic, copy) NSString *text;
@property(nonatomic, strong) CIImage *image;
@property(nonatomic) CGRect area;  // movie pixels, from the top left
@end
@implementation BSNote
@end

@interface BSCaption : NSObject
@property(nonatomic) BsCaption caption;
@property(nonatomic, copy) NSString *text;
@end
@implementation BSCaption
@end

// Everything a frame needs. It never changes once made, because frames are drawn on other threads.
@interface BSScene : NSObject
@property(nonatomic) BsCanvas canvas;
@property(nonatomic) CGSize movie;
@property(nonatomic, strong) NSData *shots;
@property(nonatomic, strong) NSData *clips;
@property(nonatomic, strong) NSData *zooms;
@property(nonatomic, strong) CIImage *back;  // the backdrop with the shadow of the movie
@property(nonatomic, strong) CIImage *mask;  // the movie's rounded corners
@property(nonatomic, strong) NSArray<BSPointerPicture *> *pointers;
@property(nonatomic, strong) BSCovers *covers;  // nil = secrets are shown
@property(nonatomic, strong) NSArray<BSNote *> *notes;
@property(nonatomic, strong) NSArray<BSCaption *> *captions;
@property(nonatomic, strong) NSCache<NSNumber *, CIImage *> *captionImages;
@property(nonatomic, strong) CIImage *ring;    // shadow and edge of the camera's circle, on the canvas
@property(nonatomic, strong) CIImage *circle;  // its mask
@end

@implementation BSScene

- (size_t)captionsOfKind:(int32_t)kind {
    size_t count = 0;
    for (BSCaption *each in self.captions) count += each.caption.kind == kind;
    return count;
}

// From movie pixels to canvas pixels, both from the top left, with the camera where it is then.
- (CGAffineTransform)placeAt:(double)moment {
    const BsShot shot = [self shotAt:moment];
    const BsCanvas canvas = self.canvas;
    CGAffineTransform place = CGAffineTransformMakeTranslation(canvas.width / 2.0, canvas.height / 2.0);
    place = CGAffineTransformScale(place, canvas.scale * shot.scale, canvas.scale * shot.scale);
    return CGAffineTransformTranslate(place, -shot.x, -shot.y);
}

static CIImage *BSFade(CIImage *image, double alpha) {
    if (alpha >= 1) return image;
    return [image imageByApplyingFilter:@"CIColorMatrix" withInputParameters:@{@"inputAVector" : [CIVector vectorWithX:0 Y:0 Z:0 W:MAX(0, alpha)]}];
}

- (CIImage *)drawNotesOn:(CIImage *)picture at:(double)moment with:(CGAffineTransform)camera {
    for (BSNote *each in self.notes) {
        const BsNote note = each.note;
        // Half a frame early, so that a note shows where the playhead was when it was added.
        if (moment < note.from - 0.5 / BSOutputRate || moment >= note.to || !each.image) continue;
        CGAffineTransform put = CGAffineTransformMakeTranslation(each.area.origin.x, self.movie.height - CGRectGetMaxY(each.area));
        CIImage *drawn = [each.image imageByApplyingTransform:CGAffineTransformConcat(put, camera) highQualityDownsample:YES];
        picture = [BSFade(drawn, (note.to - moment) / 0.12) imageByCompositingOverImage:picture];
    }
    return picture;
}

- (CIImage *)imageOfCaption:(NSUInteger)index {
    CIImage *image = [self.captionImages objectForKey:@(index)];
    if (image) return image;
    BSCaption *caption = self.captions[index];
    const BOOL shortcut = caption.caption.kind == BS_CAPTION_SHORTCUT;
    const CGFloat side = MIN(self.canvas.width, self.canvas.height), size = side * (shortcut ? 0.052 : 0.042);
    NSMutableParagraphStyle *centred = [[NSMutableParagraphStyle alloc] init];
    centred.alignment = NSTextAlignmentCenter;
    NSAttributedString *text = [[NSAttributedString alloc]
        initWithString:caption.text
            attributes:@{NSFontAttributeName : [NSFont systemFontOfSize:size weight:NSFontWeightSemibold],
                         NSForegroundColorAttributeName : NSColor.whiteColor, NSParagraphStyleAttributeName : centred}];
    const NSStringDrawingOptions lines = NSStringDrawingUsesLineFragmentOrigin;
    const NSRect needed = [text boundingRectWithSize:NSMakeSize(self.canvas.width * 0.8, self.canvas.height) options:lines];
    const CGFloat wide = ceil(needed.size.width), high = ceil(needed.size.height), padX = ceil(size * 0.6), padY = ceil(size * 0.3);
    BsCanvas label = {.width = (uint32_t)(wide + padX * 2), .height = (uint32_t)(high + padY * 2)};
    image = BSCanvasImage(label, YES, ^(CGContextRef context) {
      const CGFloat radius = MIN(size * (shortcut ? 0.45 : 0.35), label.height / 2.0);
      CGPathRef path = CGPathCreateWithRoundedRect(CGRectMake(0, 0, label.width, label.height), radius, radius, NULL);
      CGContextAddPath(context, path);
      CGContextSetRGBFillColor(context, 0.05, 0.05, 0.07, shortcut ? 0.85 : 0.8);
      CGContextFillPath(context);
      CGPathRelease(path);
      [NSGraphicsContext saveGraphicsState];
      NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
      [text drawWithRect:NSMakeRect(padX, padY, wide, high) options:lines];
      [NSGraphicsContext restoreGraphicsState];
    });
    if (image) [self.captionImages setObject:image forKey:@(index)];
    return image;
}

// Centred at the bottom, over the camera's circle when they would touch.
- (CIImage *)drawCaptionsOn:(CIImage *)picture at:(double)moment {
    const BsCanvas canvas = self.canvas;
    double bottom = MIN(canvas.width, canvas.height) * 0.05;
    for (int32_t kind = BS_CAPTION_SUBTITLE; kind <= BS_CAPTION_SHORTCUT; kind++) {
        if (!(kind == BS_CAPTION_SUBTITLE ? canvas.subtitles : canvas.shortcuts)) continue;
        for (NSUInteger i = 0; i < self.captions.count; i++) {
            const BsCaption caption = self.captions[i].caption;
            if (caption.kind != kind || moment < caption.from || moment >= caption.to) continue;
            CIImage *image = [self imageOfCaption:i];
            if (!image) break;
            const CGSize size = image.extent.size;
            const double left = floor((canvas.width - size.width) / 2);
            const BOOL low = canvas.camera_side > 0 && canvas.camera_y > canvas.height / 2.0;
            if (low && left < canvas.camera_x + canvas.camera_side && left + size.width > canvas.camera_x) {
                bottom = MAX(bottom, canvas.height - canvas.camera_y + canvas.camera_side * 0.08);
            }
            CIImage *put = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(left, floor(bottom))];
            picture = [BSFade(put, kind == BS_CAPTION_SHORTCUT ? (caption.to - moment) / 0.15 : 1) imageByCompositingOverImage:picture];
            bottom += size.height * 1.2;
            break;
        }
    }
    return picture;
}

- (CIImage *)drawFace:(CIImage *)face on:(CIImage *)picture {
    const BsCanvas canvas = self.canvas;
    if (!face || !self.circle) return picture;
    const CGSize size = face.extent.size;
    const double scale = canvas.camera_side / MIN(size.width, size.height);
    CGAffineTransform put = CGAffineTransformMakeTranslation(canvas.camera_x - (size.width * scale - canvas.camera_side) / 2,
                                                             canvas.height - canvas.camera_y - canvas.camera_side - (size.height * scale - canvas.camera_side) / 2);
    face = [face imageByApplyingTransform:CGAffineTransformScale(put, scale, scale) highQualityDownsample:YES];
    picture = [self.ring imageByCompositingOverImage:picture];
    return [face imageByApplyingFilter:@"CIBlendWithAlphaMask"
                   withInputParameters:@{kCIInputBackgroundImageKey : picture, kCIInputMaskImageKey : self.circle}];
}

- (size_t)clipCount {
    return self.clips.length / sizeof(BsClip);
}

- (BsClip)clipAt:(size_t)index {
    return ((const BsClip *)self.clips.bytes)[index];
}

- (size_t)zoomCount {
    return self.zooms.length / sizeof(BsZoom);
}

- (BsZoom)zoomAt:(size_t)index {
    return ((const BsZoom *)self.zooms.bytes)[index];
}

- (double)length {
    double sum = 0;
    for (size_t i = 0; i < self.clipCount; i++) sum += BSClipLength([self clipAt:i]);
    return sum;
}

- (double)startOfClip:(size_t)index {
    double sum = 0;
    for (size_t i = 0; i < index; i++) sum += BSClipLength([self clipAt:i]);
    return sum;
}

// The second of the movie shown at `second` of the edited video.
- (double)movieSecondAt:(double)second clip:(size_t *)index {
    const size_t count = self.clipCount;
    for (size_t i = 0; i < count; i++) {
        const BsClip clip = [self clipAt:i];
        const double length = BSClipLength(clip);
        if (second < length || i + 1 == count) {
            if (index) *index = i;
            return MIN(clip.to, clip.from + MAX(0, second) * clip.speed);
        }
        second -= length;
    }
    return 0;
}

// Where a second of the movie is now, or the nearest cut.
- (double)secondOfMovie:(double)moment {
    double sum = 0;
    for (size_t i = 0; i < self.clipCount; i++) {
        const BsClip clip = [self clipAt:i];
        if (moment < clip.to) return sum + MAX(0, moment - clip.from) / clip.speed;
        sum += BSClipLength(clip);
    }
    return sum;
}

- (BsShot)shotAt:(double)second {
    const BsShot *shots = self.shots.bytes;
    const size_t count = self.shots.length / sizeof(BsShot);
    const double at = MIN(MAX(0, second * BSOutputRate), (double)(count - 1));
    const size_t before = (size_t)at, after = MIN(before + 1, count - 1);
    const double t = at - (double)before;
    BsShot shot = shots[before];
    const BsShot next = shots[after];
    shot.x += (next.x - shot.x) * t;
    shot.y += (next.y - shot.y) * t;
    shot.scale += (next.scale - shot.scale) * t;
    shot.press += (next.press - shot.press) * t;
    if (shot.shape != BSNoPointer && next.shape != BSNoPointer) {
        shot.pointer_x += (next.pointer_x - shot.pointer_x) * t;
        shot.pointer_y += (next.pointer_y - shot.pointer_y) * t;
    }
    return shot;
}

// `face` is what the camera saw, or nil.
- (CIImage *)draw:(CIImage *)frame face:(CIImage *)face at:(double)second {
    const BsCanvas canvas = self.canvas;
    const double moment = [self movieSecondAt:second clip:NULL];
    const BsShot shot = [self shotAt:moment];
    if (self.covers) frame = [self.covers cover:frame at:moment];
    const CGRect whole = CGRectMake(0, 0, canvas.width, canvas.height);
    const double zoom = shot.scale;

    // Core Image counts from the bottom left.
    CGAffineTransform place = CGAffineTransformMakeTranslation(canvas.x, canvas.height - canvas.y - self.movie.height * canvas.scale);
    place = CGAffineTransformScale(place, canvas.scale, canvas.scale);
    const CGPoint centre = CGPointMake(canvas.x + shot.x * canvas.scale, canvas.height - (canvas.y + shot.y * canvas.scale));
    CGAffineTransform camera = CGAffineTransformMakeTranslation(canvas.width / 2.0, canvas.height / 2.0);
    camera = CGAffineTransformScale(camera, zoom, zoom);
    camera = CGAffineTransformTranslate(camera, -centre.x, -centre.y);

    CIImage *movie = [frame imageByApplyingTransform:CGAffineTransformConcat(place, camera) highQualityDownsample:YES];
    CIImage *back = [[self.back imageByClampingToExtent] imageByApplyingTransform:camera];
    CIImage *mask = [self.mask imageByApplyingTransform:camera];
    CIImage *picture = [movie imageByApplyingFilter:@"CIBlendWithAlphaMask"
                                withInputParameters:@{kCIInputBackgroundImageKey : back, kCIInputMaskImageKey : mask}];
    picture = [self drawNotesOn:picture at:moment with:CGAffineTransformConcat(place, camera)];
    if (shot.shape >= 0 && shot.shape < BSNoPointer) {
        BSPointerPicture *pointer = self.pointers[(NSUInteger)shot.shape];
        const CGPoint at = CGPointApplyAffineTransform(
            CGPointMake(canvas.x + shot.pointer_x * canvas.scale, canvas.height - (canvas.y + shot.pointer_y * canvas.scale)), camera);
        const double arrow = 0.072 * MIN(canvas.height, canvas.width * 0.75) * (0.55 + 0.45 * zoom);
        if (shot.press > 0) {
            const double radius = arrow * (0.35 + 0.35 * shot.press);
            CIColor *inner = [CIColor colorWithRed:1 green:1 blue:1 alpha:0.42 * shot.press];
            CIColor *outer = [CIColor colorWithRed:1 green:1 blue:1 alpha:0];
            CIImage *glow = [CIFilter filterWithName:@"CIRadialGradient"
                                 withInputParameters:@{
                                     kCIInputCenterKey : [CIVector vectorWithX:at.x Y:at.y],
                                     @"inputRadius0" : @(radius), @"inputRadius1" : @(radius + 2),
                                     @"inputColor0" : inner, @"inputColor1" : outer
                                 }].outputImage;
            CIColor *dark = [CIColor colorWithRed:0 green:0 blue:0 alpha:0.30 * shot.press];
            CIImage *rim = [CIFilter filterWithName:@"CIRadialGradient"
                                withInputParameters:@{
                                    kCIInputCenterKey : [CIVector vectorWithX:at.x Y:at.y],
                                    @"inputRadius0" : @(radius + 2), @"inputRadius1" : @(radius + 5),
                                    @"inputColor0" : dark, @"inputColor1" : [CIColor colorWithRed:0 green:0 blue:0 alpha:0]
                                }].outputImage;
            const CGRect around = CGRectInset(CGRectMake(at.x, at.y, 0, 0), -radius - 6, -radius - 6);
            picture = [[rim imageByCroppingToRect:around] imageByCompositingOverImage:picture];
            picture = [[glow imageByCroppingToRect:around] imageByCompositingOverImage:picture];
        }
        const double height = arrow * pointer.height * (1 - 0.16 * shot.press);
        const double scale = height / pointer.image.extent.size.height;
        const CGSize size = pointer.image.extent.size;
        CGAffineTransform put = CGAffineTransformMakeTranslation(at.x - pointer.spot.x * size.width * scale,
                                                                 at.y - (1 - pointer.spot.y) * size.height * scale);
        put = CGAffineTransformScale(put, scale, scale);
        picture = [[pointer.image imageByApplyingTransform:put highQualityDownsample:YES] imageByCompositingOverImage:picture];
    }
    picture = [self drawFace:face on:picture];
    picture = [self drawCaptionsOn:picture at:moment];
    return [picture imageByCroppingToRect:whole];
}
@end

#pragma mark - Compositor

@interface BSInstruction : NSObject <AVVideoCompositionInstruction>
@property(nonatomic) CMTimeRange timeRange;
@property(nonatomic) BOOL enablePostProcessing;
@property(nonatomic) BOOL containsTweening;
@property(nonatomic, strong) NSArray<NSValue *> *requiredSourceTrackIDs;
@property(nonatomic) CMPersistentTrackID passthroughTrackID;
@property(nonatomic, strong) BSScene *scene;
@property(nonatomic) CMPersistentTrackID screen, face;
@property(nonatomic) double scale;  // of the finished picture, 1 = the canvas
@end
@implementation BSInstruction
@end

// Draws the scene on the GPU. Several frames are drawn at once, because each one only waits.
@interface BSCompositor : NSObject <AVVideoCompositing>
@end

@implementation BSCompositor {
    CIContext *_context;
    CGColorSpaceRef _space;
    dispatch_queue_t _queue;
    _Atomic uint64_t _round;  // a new one makes the requests of the last one useless
}

- (instancetype)init {
    if ((self = [super init])) {
        _context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates : @NO, kCIContextName : @"anothershot"}];
        _space = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
        _queue = dispatch_queue_create("anothershot.draw", DISPATCH_QUEUE_CONCURRENT);
    }
    return self;
}

- (void)dealloc {
    CGColorSpaceRelease(_space);
}

- (NSDictionary<NSString *, id> *)sourcePixelBufferAttributes {
    return @{(id)kCVPixelBufferPixelFormatTypeKey : @[ @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ], (id)kCVPixelBufferMetalCompatibilityKey : @YES};
}

- (NSDictionary<NSString *, id> *)requiredPixelBufferAttributesForRenderContext {
    return self.sourcePixelBufferAttributes;
}

- (void)renderContextChanged:(AVVideoCompositionRenderContext *)context {
    (void)context;
}

- (void)cancelAllPendingVideoCompositionRequests {
    _round++;
}

- (void)startVideoCompositionRequest:(AVAsynchronousVideoCompositionRequest *)request {
    const uint64_t round = _round;
    dispatch_async(_queue, ^{
      @autoreleasepool {
          if (round != self->_round) {
              [request finishCancelledRequest];
              return;
          }
          BSInstruction *instruction = (BSInstruction *)request.videoCompositionInstruction;
          CVPixelBufferRef screen = [request sourceFrameByTrackID:instruction.screen];
          CVPixelBufferRef face = instruction.face ? [request sourceFrameByTrackID:instruction.face] : NULL;
          CVPixelBufferRef out = [request.renderContext newPixelBuffer];
          if (!screen || !out) {
              if (out) CVPixelBufferRelease(out);
              [request finishWithError:[NSError errorWithDomain:@"anothershot" code:1 userInfo:nil]];
              return;
          }
          CIImage *drawn = [instruction.scene draw:[CIImage imageWithCVPixelBuffer:screen]
                                              face:face ? [CIImage imageWithCVPixelBuffer:face] : nil
                                                at:CMTimeGetSeconds(request.compositionTime)];
          if (instruction.scale != 1) {
              drawn = [[drawn imageByClampingToExtent] imageByApplyingTransform:CGAffineTransformMakeScale(instruction.scale, instruction.scale)
                                                          highQualityDownsample:YES];
          }
          const CGRect whole = CGRectMake(0, 0, CVPixelBufferGetWidth(out), CVPixelBufferGetHeight(out));
          [self->_context render:drawn toCVPixelBuffer:out bounds:whole colorSpace:self->_space];
          [request finishWithComposedVideoFrame:out];
          CVPixelBufferRelease(out);
      }
    });
}
@end

#pragma mark - Pictures

static CIImage *BSCanvasImage(BsCanvas canvas, BOOL alphaOnly, void (^draw)(CGContextRef context)) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, canvas.width, canvas.height, 8, 0, space,
                                                 (CGBitmapInfo)(alphaOnly ? kCGImageAlphaPremultipliedLast : kCGImageAlphaNoneSkipLast));
    CGColorSpaceRelease(space);
    if (!context) return nil;
    draw(context);
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    CIImage *result = [CIImage imageWithCGImage:image];
    CGImageRelease(image);
    return result;
}

static void BSAddMoviePath(CGContextRef context, BsCanvas canvas, CGSize movie) {
    const CGRect rect = CGRectMake(canvas.x, canvas.height - canvas.y - movie.height * canvas.scale,
                                   movie.width * canvas.scale, movie.height * canvas.scale);
    CGPathRef path = CGPathCreateWithRoundedRect(rect, canvas.radius, canvas.radius, NULL);
    CGContextAddPath(context, path);
    CGPathRelease(path);
}

#pragma mark - Timeline

typedef NS_ENUM(NSInteger, BSPicked) { BSPickedNothing, BSPickedClip, BSPickedZoom, BSPickedNote };
typedef NS_ENUM(NSInteger, BSGrip) { BSGripNone, BSGripHead, BSGripStart, BSGripEnd, BSGripBody };

static const CGFloat BSTimelinePad = 20;
static const CGFloat BSClipTop = 22, BSClipHigh = 52, BSZoomTop = 82, BSZoomHigh = 28, BSNoteTop = 116, BSNoteHigh = 26;

@class BSEditorWindow;

@interface BSTimeline : NSView
@property(nonatomic, weak) BSEditorWindow *owner;
@property(nonatomic, strong) BSScene *scene;
@property(nonatomic, strong) NSMutableArray *thumbnails;  // spread evenly over the movie
@property(nonatomic) double movieSeconds;
@property(nonatomic) double head;  // second of the edited video
@property(nonatomic) BSPicked picked;
@property(nonatomic) size_t index;
@property(nonatomic) BSGrip grip;
@property(nonatomic) double grabbed;      // second of the edited video where the drag began
@property(nonatomic) double from, to;     // what is being dragged, in movie seconds
@property(nonatomic) double firstFrom, firstTo;
@end

// What the user did, with the text they typed for it.
@interface BSAsk : NSObject
@property(nonatomic) BsEdit edit;
@property(nonatomic, copy) NSString *text;
@end
@implementation BSAsk
@end

@class BSBoard;

@interface BSEditorWindow : NSWindow <NSWindowDelegate>
@property(nonatomic, strong) NSMutableArray<BSAsk *> *asked;
@property(nonatomic, strong) BSBoard *board;
@property(nonatomic, strong) BSTimeline *timeline;
@property(nonatomic, strong) NSView *stage;
@property(nonatomic, strong) AVPlayerLayer *picture;
@property(nonatomic, strong) NSTextField *clock;
@property(nonatomic, strong) BSPill *play, *split, *speed, *zoom, *amount, *remove, *undo, *discard, *save, *secrets;
@property(nonatomic, strong) BSPill *write, *arrow, *silences, *subtitles, *camera, *shortcuts, *gif;
@property(nonatomic) double heard;  // 0..1 while it listens, 1 = has the words
@property(nonatomic) BOOL listening;
@property(nonatomic, strong) NSArray<NSButton *> *swatches;
@property(nonatomic, strong) NSSegmentedControl *formats;
@property(nonatomic, strong) id clockObserver;
@property(nonatomic) BOOL cancelExport;
@property(nonatomic) double searched;  // 0..1, 1 = done, -1 = failed
@property(nonatomic) uint32_t found;
@property(nonatomic) BOOL waitsToExport;
- (void)ask:(int32_t)kind index:(int32_t)index from:(double)from to:(double)to;
- (void)ask:(BsEdit)edit text:(NSString *)text;
- (void)showTools;
- (void)seek:(double)second;
- (void)showSelection;
@end

@implementation BSTimeline

- (BOOL)isFlipped { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (double)perSecond {
    return (self.bounds.size.width - BSTimelinePad * 2) / MAX(0.01, self.scene.length);
}

- (CGFloat)xAt:(double)second {
    return BSTimelinePad + second * self.perSecond;
}

- (double)secondAt:(CGFloat)x {
    return MIN(MAX(0, (x - BSTimelinePad) / self.perSecond), self.scene.length);
}

- (NSRect)clipRect:(size_t)index {
    const double start = [self.scene startOfClip:index];
    const CGFloat x = [self xAt:start];
    return NSMakeRect(x + 1, BSClipTop, MAX(3, BSClipLength([self.scene clipAt:index]) * self.perSecond - 2), BSClipHigh);
}

// How many zooms or notes there are, and the seconds of the movie that one takes.
- (size_t)countOf:(BSPicked)kind {
    return kind == BSPickedZoom ? self.scene.zoomCount : self.scene.notes.count;
}

- (BsZoom)rangeOf:(BSPicked)kind at:(size_t)index {
    if (kind == BSPickedZoom) return [self.scene zoomAt:index];
    const BsNote note = self.scene.notes[index].note;
    return (BsZoom){.from = note.from, .to = note.to};
}

// It is a range of the movie, so a cut can leave several pieces of it.
- (void)piecesOf:(BSPicked)kind at:(size_t)index each:(void (^)(NSRect rect))use {
    BsZoom zoom = [self rangeOf:kind at:index];
    if (self.picked == kind && self.index == index && self.grip > BSGripHead) {
        zoom.from = self.from;
        zoom.to = self.to;
    }
    const CGFloat top = kind == BSPickedZoom ? BSZoomTop : BSNoteTop, high = kind == BSPickedZoom ? BSZoomHigh : BSNoteHigh;
    for (size_t i = 0; i < self.scene.clipCount; i++) {
        const BsClip clip = [self.scene clipAt:i];
        const double from = MAX(zoom.from, clip.from), to = MIN(zoom.to, clip.to);
        if (to <= from) continue;
        const double start = [self.scene startOfClip:i] + (from - clip.from) / clip.speed;
        const CGFloat x = [self xAt:start];
        use(NSMakeRect(x, top, MAX(4, (to - from) / clip.speed * self.perSecond), high));
    }
}

static void BSDrawText(NSString *text, NSPoint at, CGFloat size, NSColor *color) {
    [text drawAtPoint:at withAttributes:@{
        NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightMedium],
        NSForegroundColorAttributeName : color
    }];
}

static NSString *BSSpeedText(double value) {
    return [NSString stringWithFormat:@"%g×", round(value * 100) / 100];
}

- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    if (!self.scene) return;
    NSColor *faint = [NSColor colorWithWhite:1 alpha:0.45];
    // The ruler, with as many labels as fit.
    const double steps[] = {0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800};
    double step = steps[11];
    for (size_t i = 0; i < 12; i++) if (steps[i] * self.perSecond >= 64) { step = steps[i]; break; }
    for (double t = 0; t <= self.scene.length && [self xAt:t] < self.bounds.size.width - 30; t += step) {
        const long whole = (long)t;
        NSString *label = step < 1 ? [NSString stringWithFormat:@"%.1f", t] : [NSString stringWithFormat:@"%ld:%02ld", whole / 60, whole % 60];
        BSDrawText(label, NSMakePoint([self xAt:t], 4), 10, faint);
    }
    for (size_t i = 0; i < self.scene.clipCount; i++) {
        BsClip clip = [self.scene clipAt:i];
        NSRect rect = [self clipRect:i];
        const BOOL chosen = self.picked == BSPickedClip && self.index == i;
        if (chosen && (self.grip == BSGripStart || self.grip == BSGripEnd)) {
            rect.origin.x += (self.from - clip.from) / clip.speed * self.perSecond;
            rect.size.width = MAX(3, (self.to - self.from) / clip.speed * self.perSecond - 2);
            clip.from = self.from;
            clip.to = self.to;
        }
        [NSGraphicsContext saveGraphicsState];
        NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:8 yRadius:8];
        [[NSColor colorWithWhite:1 alpha:0.12] setFill];
        [shape fill];
        [shape addClip];
        const CGFloat aspect = self.scene.movie.width / self.scene.movie.height;
        const CGFloat wide = MAX(24, BSClipHigh * aspect);
        for (CGFloat x = rect.origin.x; x < NSMaxX(rect) && self.thumbnails.count; x += wide) {
            const double second = clip.from + (x - rect.origin.x + wide / 2) / self.perSecond * clip.speed;
            const NSInteger nearest = (NSInteger)(second / self.movieSeconds * self.thumbnails.count);
            NSImage *picture = self.thumbnails[(NSUInteger)MIN(MAX(0, nearest), (NSInteger)self.thumbnails.count - 1)];
            [picture drawInRect:NSMakeRect(x, rect.origin.y, wide, BSClipHigh) fromRect:NSZeroRect
                      operation:NSCompositingOperationSourceOver fraction:0.8 respectFlipped:YES hints:nil];
        }
        [NSGraphicsContext restoreGraphicsState];
        if (clip.speed != 1 && rect.size.width > 34) {
            const NSRect tag = NSMakeRect(rect.origin.x + 6, rect.origin.y + 6, 34, 18);
            [[NSColor colorWithWhite:0 alpha:0.7] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:tag xRadius:5 yRadius:5] fill];
            BSDrawText(BSSpeedText(clip.speed), NSMakePoint(tag.origin.x + 5, tag.origin.y + 2), 11, NSColor.whiteColor);
        }
        NSBezierPath *edge = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(rect, 1, 1) xRadius:7 yRadius:7];
        edge.lineWidth = chosen ? 2.5 : 1;
        [[NSColor colorWithWhite:1 alpha:chosen ? 0.95 : 0.18] setStroke];
        [edge stroke];
    }
    [[NSColor colorWithWhite:1 alpha:0.05] setFill];
    const CGFloat across = self.bounds.size.width - BSTimelinePad * 2;
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(BSTimelinePad, BSZoomTop, across, BSZoomHigh) xRadius:7 yRadius:7] fill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(BSTimelinePad, BSNoteTop, across, BSNoteHigh) xRadius:7 yRadius:7] fill];
    if (self.scene.notes.count == 0) {
        BSDrawText(@"No notes. Press T for a text or A for an arrow, then point at the video.", NSMakePoint(BSTimelinePad + 10, BSNoteTop + 6), 11, faint);
    }
    for (size_t i = 0; i < self.scene.notes.count; i++) {
        BSNote *note = self.scene.notes[i];
        [self drawBlock:BSPickedNote at:i title:note.note.kind == BS_NOTE_ARROW ? @"↗ Arrow" : note.text
                  color:[NSColor colorWithSRGBRed:0.17 green:0.42 blue:0.86 alpha:1]];
    }
    if (self.scene.zoomCount == 0) {
        BSDrawText(@"No zooms. Move the playhead and press Z to add one.", NSMakePoint(BSTimelinePad + 10, BSZoomTop + 7), 11, faint);
    }
    for (size_t i = 0; i < self.scene.zoomCount; i++) {
        [self drawBlock:BSPickedZoom at:i title:BSSpeedText([self.scene zoomAt:i].scale)
                  color:[NSColor colorWithSRGBRed:0.86 green:0.12 blue:0.23 alpha:1]];
    }
    const CGFloat x = round([self xAt:self.head]);
    [NSColor.whiteColor setFill];
    NSRectFill(NSMakeRect(x - 1, 14, 2, BSNoteTop + BSNoteHigh - 12));
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x - 5, 8, 10, 12) xRadius:3 yRadius:3] fill];
}

- (void)drawBlock:(BSPicked)kind at:(size_t)index title:(NSString *)title color:(NSColor *)color {
    const BOOL chosen = self.picked == kind && self.index == index;
    [self piecesOf:kind at:index each:^(NSRect rect) {
      NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(rect, 0.5, 0) xRadius:7 yRadius:7];
      [(chosen ? color : [color blendedColorWithFraction:0.28 ofColor:NSColor.blackColor]) setFill];
      [shape fill];
      if (chosen) {
          shape.lineWidth = 2;
          [NSColor.whiteColor setStroke];
          [shape stroke];
      }
      if (rect.size.width <= 40) return;
      [NSGraphicsContext saveGraphicsState];
      NSRectClip(NSInsetRect(rect, 8, 0));
      BSDrawText(title, NSMakePoint(rect.origin.x + 10, NSMidY(rect) - 7), 11, NSColor.whiteColor);
      [NSGraphicsContext restoreGraphicsState];
    }];
}

// Picks what is under the pointer, and which part of it.
- (BSGrip)pickAt:(NSPoint)point {
    __block BSGrip grip = BSGripNone;
    BSGrip (^part)(NSRect) = ^BSGrip(NSRect rect) {
      const CGFloat edge = MIN(8, rect.size.width / 4);
      return point.x < rect.origin.x + edge ? BSGripStart : point.x > NSMaxX(rect) - edge ? BSGripEnd : BSGripBody;
    };
    for (BSPicked kind = BSPickedZoom; kind <= BSPickedNote; kind++) {
        // The last one drawn is on top.
        for (size_t left = [self countOf:kind]; left > 0 && !grip; left--) {
            [self piecesOf:kind at:left - 1 each:^(NSRect rect) {
              if (grip || !NSPointInRect(point, rect)) return;
              grip = part(rect);
              self.picked = kind;
              self.index = left - 1;
            }];
        }
    }
    for (size_t i = 0; i < self.scene.clipCount && !grip; i++) {
        const NSRect rect = [self clipRect:i];
        if (!NSPointInRect(point, rect)) continue;
        grip = part(rect);
        self.picked = BSPickedClip;
        self.index = i;
    }
    return grip;
}

- (void)mouseDown:(NSEvent *)event {
    const NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    self.picked = BSPickedNothing;
    self.grip = BSGripNone;
    self.grip = [self pickAt:point];
    if (self.picked == BSPickedClip) {
        self.firstFrom = [self.scene clipAt:self.index].from;
        self.firstTo = [self.scene clipAt:self.index].to;
    } else if (self.picked != BSPickedNothing) {
        self.firstFrom = [self rangeOf:self.picked at:self.index].from;
        self.firstTo = [self rangeOf:self.picked at:self.index].to;
    }
    self.from = self.firstFrom;
    self.to = self.firstTo;
    self.grabbed = [self secondAt:point.x];
    // The body of a clip and the empty space move the playhead.
    if (self.picked < BSPickedZoom && (self.grip == BSGripBody || self.grip == BSGripNone)) {
        self.grip = BSGripHead;
        [self.owner seek:self.grabbed];
    }
    [self.owner showSelection];
    self.needsDisplay = YES;
}

- (void)mouseDragged:(NSEvent *)event {
    const double second = [self secondAt:[self convertPoint:event.locationInWindow fromView:nil].x];
    if (self.grip == BSGripHead) {
        [self.owner seek:second];
        return;
    }
    if (self.grip == BSGripNone) return;
    double speed = 1;
    if (self.picked == BSPickedClip) {
        speed = [self.scene clipAt:self.index].speed;
    } else {
        size_t clip = 0;
        [self.scene movieSecondAt:self.grabbed clip:&clip];
        speed = [self.scene clipAt:clip].speed;
    }
    double moved = (second - self.grabbed) * speed;
    const double least = 0.2;
    if (self.grip == BSGripBody) {
        moved = MIN(MAX(moved, -self.firstFrom), self.movieSeconds - self.firstTo);
        self.from = self.firstFrom + moved;
        self.to = self.firstTo + moved;
    } else if (self.grip == BSGripStart) {
        self.from = MIN(MAX(0, self.firstFrom + moved), self.firstTo - least);
    } else {
        self.to = MAX(MIN(self.movieSeconds, self.firstTo + moved), self.firstFrom + least);
    }
    self.needsDisplay = YES;
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    const BOOL changed = self.grip > BSGripHead && (self.from != self.firstFrom || self.to != self.firstTo);
    if (changed) {
        const int32_t kind = self.picked == BSPickedClip ? BS_EDIT_TRIM : self.picked == BSPickedZoom ? BS_EDIT_ZOOM_MOVE : BS_EDIT_NOTE_MOVE;
        [self.owner ask:kind index:(int32_t)self.index from:self.from to:self.to];
    }
    self.grip = BSGripNone;
    self.needsDisplay = YES;
}

- (void)resetCursorRects {
    [super resetCursorRects];
    for (size_t i = 0; i < self.scene.clipCount; i++) [self addEdges:[self clipRect:i]];
    for (BSPicked kind = BSPickedZoom; kind <= BSPickedNote; kind++) {
        for (size_t i = 0; i < [self countOf:kind]; i++) [self piecesOf:kind at:i each:^(NSRect rect) { [self addEdges:rect]; }];
    }
}

- (void)addEdges:(NSRect)rect {
    const CGFloat edge = MIN(8, rect.size.width / 4);
    NSCursor *cursor = NSCursor.resizeLeftRightCursor;
    [self addCursorRect:NSMakeRect(rect.origin.x, rect.origin.y, edge, rect.size.height) cursor:cursor];
    [self addCursorRect:NSMakeRect(NSMaxX(rect) - edge, rect.origin.y, edge, rect.size.height) cursor:cursor];
}
@end

#pragma mark - Voice

static const double BSVoiceRate = 16000;

// The voice of the movie as 16 bit samples: the microphone, or the Mac's sound without one.
static NSData *BSReadVoice(AVAsset *asset, NSArray<AVAssetTrack *> *sounds) {
    AVAssetTrack *voice = sounds.firstObject;
    for (AVAssetTrack *track in sounds) {
        CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
        const AudioStreamBasicDescription *about = format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
        if (about && about->mChannelsPerFrame == 1) voice = track;
    }
    AVAssetReader *reader = voice ? [AVAssetReader assetReaderWithAsset:asset error:nil] : nil;
    if (!reader) return nil;
    AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput
        assetReaderTrackOutputWithTrack:voice
                         outputSettings:@{
                             AVFormatIDKey : @(kAudioFormatLinearPCM), AVSampleRateKey : @(BSVoiceRate), AVNumberOfChannelsKey : @1,
                             AVLinearPCMBitDepthKey : @16, AVLinearPCMIsFloatKey : @NO, AVLinearPCMIsBigEndianKey : @NO, AVLinearPCMIsNonInterleaved : @NO
                         }];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) return nil;
    [reader addOutput:output];
    if (![reader startReading]) return nil;
    NSMutableData *samples = [NSMutableData data];
    CMSampleBufferRef buffer = NULL;
    while ((buffer = [output copyNextSampleBuffer])) {
        // The place in the movie, because a track can start late.
        const double at = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer));
        const size_t start = (size_t)MAX(0, llround(at * BSVoiceRate)) * 2;
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(buffer);
        const size_t length = block ? CMBlockBufferGetDataLength(block) : 0;
        if (length) {
            if (samples.length < start + length) samples.length = start + length;
            CMBlockBufferCopyDataBytes(block, 0, length, (uint8_t *)samples.mutableBytes + start);
        }
        CFRelease(buffer);
    }
    return reader.status == AVAssetReaderStatusCompleted ? samples : nil;
}

// Listens to one piece of the voice after another: macOS forgets what came before a long pause.
@interface BSListener : NSObject
@property(nonatomic, strong) NSData *voice;
@property(nonatomic, strong) SFSpeechRecognizer *recognizer;
@property(nonatomic, strong) SFSpeechRecognitionTask *task;
@property(nonatomic, strong) NSArray<NSValue *> *pieces;  // ranges of samples
@property(nonatomic) NSUInteger next;
@property(nonatomic, strong) NSMutableString *words;
@property(nonatomic, copy) void (^progress)(double done);  // 1 = the end
@end

@implementation BSListener

- (void)listenOn {
    if (self.next >= self.pieces.count) {
        self.progress(1);
        return;
    }
    self.progress((double)self.next / self.pieces.count);
    const NSRange piece = self.pieces[self.next++].rangeValue;
    AVAudioFormat *format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16 sampleRate:BSVoiceRate channels:1 interleaved:YES];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:(AVAudioFrameCount)piece.length];
    buffer.frameLength = (AVAudioFrameCount)piece.length;
    memcpy(buffer.int16ChannelData[0], (const int16_t *)self.voice.bytes + piece.location, piece.length * 2);
    SFSpeechAudioBufferRecognitionRequest *request = [[SFSpeechAudioBufferRecognitionRequest alloc] init];
    request.requiresOnDeviceRecognition = YES;  // nothing leaves the Mac
    request.shouldReportPartialResults = NO;
    request.addsPunctuation = YES;
    [request appendAudioPCMBuffer:buffer];
    [request endAudio];
    __weak BSListener *weak = self;
    __block BOOL ended = NO;
    self.task = [self.recognizer recognitionTaskWithRequest:request resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
      if (ended || (!result.isFinal && !error)) return;
      ended = YES;
      // A piece without words is an error for macOS, and nothing to stop for.
      [weak keep:result.bestTranscription.segments from:piece.location / BSVoiceRate];
      dispatch_async(dispatch_get_main_queue(), ^{ [weak listenOn]; });
    }];
}

- (void)keep:(NSArray<SFTranscriptionSegment *> *)segments from:(double)start {
    for (SFTranscriptionSegment *segment in segments) {
        // One segment can hold several words, which share its time.
        NSArray<NSString *> *words = [segment.substring componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        const double each = segment.duration / MAX(1, words.count);
        for (NSUInteger i = 0; i < words.count; i++) {
            if (words[i].length == 0) continue;
            const double from = start + segment.timestamp + each * i;
            [self.words appendFormat:@"%.3f %.3f %@\n", from, from + each, words[i]];
        }
    }
}
@end

// The languages that macOS can write down without help from a server.
static NSArray<NSLocale *> *BSSubtitleLanguages(void) {
    NSMutableArray<NSLocale *> *found = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *name in [NSLocale.preferredLanguages arrayByAddingObject:@"en-US"]) {
        NSLocale *locale = [NSLocale localeWithLocaleIdentifier:name];
        if (!locale.languageCode || [seen containsObject:locale.languageCode]) continue;
        if (![[SFSpeechRecognizer alloc] initWithLocale:locale].supportsOnDeviceRecognition) continue;
        [seen addObject:locale.languageCode];
        [found addObject:locale];
    }
    return found;
}

#pragma mark - Editor

// The edited video, picture by picture.
@interface BSStills : NSObject
@property(nonatomic, strong) AVAssetReader *reader;
@property(nonatomic, strong) AVAssetReaderVideoCompositionOutput *output;
@property(nonatomic) CGSize size;
@end
@implementation BSStills
@end

@interface BSEditor : NSObject
@property(nonatomic, strong) AVURLAsset *asset;
@property(nonatomic, strong) AVAssetTrack *picture;
@property(nonatomic, strong) AVAssetTrack *face;  // the camera, or nil
@property(nonatomic, strong) NSArray<AVAssetTrack *> *sounds;
@property(nonatomic, strong) NSArray<BSNote *> *notes;
@property(nonatomic, strong) NSArray<BSCaption *> *captions;
@property(nonatomic, strong) NSData *voice;
@property(nonatomic, strong) BSListener *listener;
@property(nonatomic, copy) NSString *text;  // that came with the last edit
@property(nonatomic, strong) BSStills *stills;
@property(nonatomic) CGSize movie;
@property(nonatomic) double seconds;
@property(nonatomic, strong) NSArray *backdrops;
@property(nonatomic, strong) BSScene *scene;
@property(nonatomic, strong) AVPlayer *player;
@property(nonatomic, strong) BSEditorWindow *window;
@property(nonatomic, strong) BSCovers *covers;
@property(nonatomic, strong) AVAssetReader *frames;
@property(nonatomic, strong) AVAssetReaderTrackOutput *framesOutput;
@property(nonatomic) CMSampleBufferRef frame;
@property(nonatomic) CMSampleBufferRef following;
@end

static BSEditor *BSEditing = nil;

BOOL BSEditorIsShown(void) {
    return BSEditing.window != nil;
}

@implementation BSEditor

- (void)dealloc {
    if (_frame) CFRelease(_frame);
    if (_following) CFRelease(_following);
}

- (CMSampleBufferRef)readFrame CF_RETURNS_RETAINED {
    CMSampleBufferRef sample = NULL;
    // Buffers without a picture only mark an edit.
    while ((sample = [self.framesOutput copyNextSampleBuffer]) && !CMSampleBufferGetImageBuffer(sample)) CFRelease(sample);
    return sample;
}

- (BOOL)nextFrame {
    if (!self.frames) {
        self.frames = [AVAssetReader assetReaderWithAsset:self.asset error:nil];
        self.framesOutput = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:self.picture
                                                                       outputSettings:@{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)}];
        self.framesOutput.alwaysCopiesSampleData = NO;
        if (!self.frames || ![self.frames canAddOutput:self.framesOutput]) return NO;
        [self.frames addOutput:self.framesOutput];
        if (![self.frames startReading]) return NO;
        self.following = [self readFrame];
    }
    if (self.frame) CFRelease(self.frame);
    self.frame = self.following;
    self.following = self.frame ? [self readFrame] : NULL;
    return self.frame != NULL;
}

// The clips one after another, each at its speed.
- (AVMutableComposition *)cutMovie {
    AVMutableComposition *cut = [AVMutableComposition composition];
    NSMutableArray<AVAssetTrack *> *sources = [NSMutableArray arrayWithObject:self.picture];
    if (self.face) [sources addObject:self.face];
    [sources addObjectsFromArray:self.sounds];
    for (AVAssetTrack *source in sources) {
        AVMutableCompositionTrack *track = [cut addMutableTrackWithMediaType:source.mediaType preferredTrackID:kCMPersistentTrackID_Invalid];
        double at = 0;
        for (size_t i = 0; i < self.scene.clipCount; i++) {
            const BsClip clip = [self.scene clipAt:i];
            // A sound can start later than the picture, or end before it.
            const CMTimeRange wanted = CMTimeRangeFromTimeToTime(BSTime(clip.from), BSTime(clip.to));
            const CMTimeRange found = CMTimeRangeGetIntersection(wanted, source.timeRange);
            if (CMTIMERANGE_IS_EMPTY(found) || !CMTIMERANGE_IS_VALID(found)) { at += BSClipLength(clip); continue; }
            const double late = CMTimeGetSeconds(CMTimeSubtract(found.start, wanted.start)) / clip.speed;
            NSError *error = nil;
            if (![track insertTimeRange:found ofTrack:source atTime:BSTime(at + late) error:&error]) {
                NSLog(@"anothershot: editor: %@", error.localizedDescription);
                return nil;
            }
            if (clip.speed != 1) {
                [track scaleTimeRange:CMTimeRangeMake(BSTime(at + late), found.duration)
                           toDuration:BSTime(CMTimeGetSeconds(found.duration) / clip.speed)];
            }
            at += BSClipLength(clip);
        }
    }
    return cut;
}

- (AVVideoComposition *)drawingFor:(AVMutableComposition *)cut scale:(double)scale rate:(int32_t)rate {
    NSArray<AVAssetTrack *> *pictures = [cut tracksWithMediaType:AVMediaTypeVideo];
    BSInstruction *instruction = [[BSInstruction alloc] init];
    // A little longer than the sounds, whose last sample can go past the last picture.
    instruction.timeRange = CMTimeRangeMake(kCMTimeZero, CMTimeAdd(cut.duration, BSTime(1)));
    instruction.containsTweening = YES;
    instruction.passthroughTrackID = kCMPersistentTrackID_Invalid;
    instruction.scene = self.scene;
    instruction.scale = scale;
    instruction.screen = pictures[0].trackID;
    instruction.face = pictures.count > 1 && self.scene.canvas.camera_side > 0 ? pictures[1].trackID : kCMPersistentTrackID_Invalid;
    instruction.requiredSourceTrackIDs = instruction.face ? @[ @(instruction.screen), @(instruction.face) ] : @[ @(instruction.screen) ];
    AVMutableVideoComposition *drawing = [AVMutableVideoComposition videoComposition];
    drawing.customVideoCompositorClass = BSCompositor.class;
    drawing.instructions = @[ instruction ];
    const BsCanvas canvas = self.scene.canvas;
    drawing.renderSize = CGSizeMake(floor(canvas.width * scale / 2) * 2, floor(canvas.height * scale / 2) * 2);
    // A still screen has almost no frames, and the camera moves over it all the same.
    drawing.frameDuration = CMTimeMake(1, rate);
    drawing.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid;
    drawing.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
    drawing.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2;
    drawing.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;
    return drawing;
}

- (BOOL)showSceneAt:(double)second {
    AVMutableComposition *cut = [self cutMovie];
    AVVideoComposition *drawing = cut ? [self drawingFor:cut scale:1 rate:BSOutputRate] : nil;
    if (!drawing) return NO;
    const BOOL playing = self.player.rate > 0;
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:cut];
    item.videoComposition = drawing;
    item.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
    [self.player replaceCurrentItemWithPlayerItem:item];
    [self.player seekToTime:BSTime(MIN(second, self.scene.length)) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    if (playing) [self.player play];
    return YES;
}
@end

#pragma mark - Board

typedef NS_ENUM(NSInteger, BSBoardTool) { BSBoardPicks, BSBoardWrites, BSBoardPoints };

// Lies over the picture: notes are added, moved and written on it.
@interface BSBoard : NSView <NSTextFieldDelegate>
@property(nonatomic, weak) BSEditorWindow *owner;
@property(nonatomic) BSBoardTool tool;
@property(nonatomic, strong) CAShapeLayer *guide;
@property(nonatomic, strong) NSTextField *field;
@property(nonatomic) NSInteger writing;  // the note in the field, -1 = a new one
@property(nonatomic) CGPoint first, last;  // movie pixels
@property(nonatomic) BOOL dragging;
@end

@implementation BSBoard

- (BOOL)isFlipped { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (double)moment {
    return [BSEditing.scene movieSecondAt:self.owner.timeline.head clip:NULL];
}

// From movie pixels to points of this view.
- (CGAffineTransform)place {
    BSScene *scene = BSEditing.scene;
    const CGRect video = self.owner.picture.videoRect;
    const double scale = video.size.width / scene.canvas.width;
    CGAffineTransform show = CGAffineTransformMakeTranslation(video.origin.x, self.bounds.size.height - CGRectGetMaxY(video));
    return CGAffineTransformConcat([scene placeAt:self.moment], CGAffineTransformScale(show, scale, scale));
}

- (CGPoint)movieAt:(NSEvent *)event {
    const NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    return CGPointApplyAffineTransform(point, CGAffineTransformInvert(self.place));
}

- (NSInteger)noteAt:(CGPoint)point {
    NSArray<BSNote *> *notes = BSEditing.scene.notes;
    const double moment = self.moment;
    for (NSInteger i = (NSInteger)notes.count - 1; i >= 0; i--) {
        const BsNote note = notes[(NSUInteger)i].note;
        if (moment >= note.from && moment < note.to && CGRectContainsPoint(notes[(NSUInteger)i].area, point)) return i;
    }
    return -1;
}

- (void)arm:(BSBoardTool)tool {
    [self endWriting:YES];
    self.tool = self.tool == tool ? BSBoardPicks : tool;
    if (self.tool != BSBoardPicks) [BSEditing.player pause];
    [self.window invalidateCursorRectsForView:self];
    [self.owner showTools];
}

- (void)resetCursorRects {
    if (self.tool != BSBoardPicks) [self addCursorRect:self.bounds cursor:self.tool == BSBoardWrites ? NSCursor.IBeamCursor : NSCursor.crosshairCursor];
}

- (void)showGuide {
    CGMutablePathRef path = CGPathCreateMutable();
    const CGAffineTransform place = self.place;
    const NSInteger index = (NSInteger)self.owner.timeline.index;
    if (self.dragging && self.tool == BSBoardPoints) {
        CGPathMoveToPoint(path, &place, self.first.x, self.first.y);
        CGPathAddLineToPoint(path, &place, self.last.x, self.last.y);
    } else if (self.owner.timeline.picked == BSPickedNote && index < (NSInteger)BSEditing.scene.notes.count) {
        CGRect area = CGRectInset(BSEditing.scene.notes[(NSUInteger)index].area, 0, 0);
        if (self.dragging) area = CGRectOffset(area, self.last.x - self.first.x, self.last.y - self.first.y);
        const BsNote note = BSEditing.scene.notes[(NSUInteger)index].note;
        if (self.moment >= note.from && self.moment < note.to) CGPathAddRect(path, &place, area);
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.guide.path = path;
    [CATransaction commit];
    CGPathRelease(path);
}

- (void)mouseDown:(NSEvent *)event {
    const BOOL wasWriting = self.field != nil;
    [self endWriting:YES];
    if (wasWriting) return;
    self.first = self.last = [self movieAt:event];
    if (self.tool == BSBoardWrites) {
        [self write:-1 text:@"" at:self.first];
        return;
    }
    BSTimeline *timeline = self.owner.timeline;
    if (self.tool == BSBoardPicks) {
        const NSInteger found = [self noteAt:self.first];
        timeline.picked = found < 0 ? BSPickedNothing : BSPickedNote;
        if (found >= 0) timeline.index = (size_t)found;
        timeline.needsDisplay = YES;
        [self.owner showSelection];
        if (found < 0) return;
        [BSEditing.player pause];
        BSNote *note = BSEditing.scene.notes[(NSUInteger)found];
        if (event.clickCount == 2 && note.note.kind == BS_NOTE_TEXT) {
            [self write:found text:note.text at:CGPointMake(note.note.x, note.note.y)];
            return;
        }
    }
    self.dragging = YES;
    [self showGuide];
}

- (void)mouseDragged:(NSEvent *)event {
    if (!self.dragging) return;
    self.last = [self movieAt:event];
    [self showGuide];
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (!self.dragging) return;
    self.dragging = NO;
    const CGPoint from = self.first, to = self.last;
    const double moved = hypot(to.x - from.x, to.y - from.y) * BSEditing.scene.canvas.scale;
    if (self.tool == BSBoardPoints) {
        if (moved > 12) {
            const double second = self.moment;
            [self.owner ask:(BsEdit){.kind = BS_EDIT_NOTE_ADD, .index = BS_NOTE_ARROW, .from = second, .to = second, .x = from.x, .y = from.y, .end_x = to.x, .end_y = to.y} text:@""];
            [self arm:BSBoardPoints];
        }
    } else if (moved > 2) {
        const BsNote note = BSEditing.scene.notes[self.owner.timeline.index].note;
        const double x = to.x - from.x, y = to.y - from.y;
        [self.owner ask:(BsEdit){.kind = BS_EDIT_NOTE_PLACE, .index = (int32_t)self.owner.timeline.index, .x = note.x + x, .y = note.y + y,
                                 .end_x = note.end_x + x, .end_y = note.end_y + y} text:@""];
    }
    [self showGuide];
}

- (void)write:(NSInteger)index text:(NSString *)text at:(CGPoint)place {
    self.writing = index;
    self.first = place;
    const CGPoint centre = CGPointApplyAffineTransform(place, self.place);
    const CGFloat wide = 340, high = 34;
    const CGFloat x = MIN(MAX(8, centre.x - wide / 2), self.bounds.size.width - wide - 8);
    const CGFloat y = MIN(MAX(8, centre.y - high / 2), self.bounds.size.height - high - 8);
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(x, y, wide, high)];
    field.stringValue = text;
    field.placeholderString = @"Type, then ↩";
    field.font = [NSFont systemFontOfSize:19 weight:NSFontWeightSemibold];
    field.alignment = NSTextAlignmentCenter;
    field.bezelStyle = NSTextFieldRoundedBezel;
    field.focusRingType = NSFocusRingTypeNone;
    field.delegate = self;
    self.field = field;
    [self addSubview:field];
    [self.window makeFirstResponder:field];
}

- (void)endWriting:(BOOL)keeps {
    NSTextField *field = self.field;
    if (!field) return;
    self.field = nil;  // removing it ends its editing, which comes back here
    NSString *text = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    [field removeFromSuperview];
    [self.window makeFirstResponder:self.window];
    if (self.tool == BSBoardWrites) [self arm:BSBoardWrites];
    if (!keeps || (self.writing < 0 && text.length == 0)) return;
    const double second = self.moment;
    const BsEdit edit = self.writing < 0
                            ? (BsEdit){.kind = BS_EDIT_NOTE_ADD, .index = BS_NOTE_TEXT, .from = second, .to = second, .x = self.first.x, .y = self.first.y, .end_x = self.first.x, .end_y = self.first.y}
                            : (BsEdit){.kind = BS_EDIT_NOTE_WRITE, .index = (int32_t)self.writing};
    [self.owner ask:edit text:text];
}

- (void)controlTextDidEndEditing:(NSNotification *)note {
    (void)note;
    [self endWriting:YES];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)view doCommandBySelector:(SEL)command {
    (void)control, (void)view;
    if (command != @selector(cancelOperation:)) return NO;
    [self endWriting:NO];
    return YES;
}
@end

@implementation BSEditorWindow

- (BOOL)canBecomeKeyWindow { return YES; }

- (void)writeNote:(id)sender {
    (void)sender;
    [self.board arm:BSBoardWrites];
}

- (void)pointNote:(id)sender {
    (void)sender;
    [self.board arm:BSBoardPoints];
}

- (void)cutSilences:(id)sender {
    (void)sender;
    [self ask:BS_EDIT_SILENCES index:0];
}

- (void)moveCamera:(id)sender {
    (void)sender;
    [self ask:BS_EDIT_CAMERA index:0];
}

- (void)toggleShortcuts:(id)sender {
    (void)sender;
    [self ask:BS_EDIT_SHORTCUTS index:0];
}

- (void)exportGif:(id)sender {
    (void)sender;
    [BSEditing.player pause];
    self.waitsToExport = YES;
    [self ask:BS_EDIT_GIF index:0];
}

// The language is asked for once per recording, when there is more than one to choose.
- (void)toggleSubtitles:(id)sender {
    (void)sender;
    if (self.listening) return;
    if (self.heard >= 1 || BSEditing.scene.canvas.subtitles) {
        [self ask:BS_EDIT_SUBTITLES index:0];
        return;
    }
    NSArray<NSLocale *> *languages = BSSubtitleLanguages();
    if (languages.count == 0) {
        self.subtitles.toolTip = @"Turn on Dictation in System Settings, Keyboard, to have subtitles.";
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.Keyboard-Settings.extension"]];
        return;
    }
    NSMenu *menu = [[NSMenu alloc] init];
    for (NSLocale *locale in languages) {
        NSString *name = [[NSLocale localeWithLocaleIdentifier:@"en-US"] localizedStringForLanguageCode:locale.languageCode];
        NSMenuItem *item = [menu addItemWithTitle:[@"Subtitles in " stringByAppendingString:name] action:@selector(pickLanguage:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = locale.localeIdentifier;
    }
    if (languages.count == 1) [self pickLanguage:menu.itemArray[0]];
    else [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, self.subtitles.bounds.size.height + 6) inView:self.subtitles];
}

- (void)pickLanguage:(NSMenuItem *)item {
    [NSUserDefaults.standardUserDefaults setObject:item.representedObject forKey:@"subtitleLanguage"];
    [self ask:BS_EDIT_SUBTITLES index:0];
}

- (void)showTools {
    const BsCanvas canvas = BSEditing.scene.canvas;
    [self.write showTitle:@"" symbol:@"textformat" style:self.board.tool == BSBoardWrites ? BSPillOn : BSPillPlain];
    [self.arrow showTitle:@"" symbol:@"arrow.up.right" style:self.board.tool == BSBoardPoints ? BSPillOn : BSPillPlain];
    [self.subtitles showTitle:self.listening ? [NSString stringWithFormat:@"%.0f%%", self.heard * 100] : @""
                       symbol:canvas.subtitles ? @"captions.bubble.fill" : @"captions.bubble"
                        style:canvas.subtitles ? BSPillOn : BSPillPlain];
    [self.camera showTitle:@"" symbol:@"person.fill" style:canvas.camera_side > 0 ? BSPillOn : BSPillPlain];
    [self.shortcuts showTitle:@"" symbol:@"command" style:canvas.shortcuts ? BSPillOn : BSPillPlain];
    self.camera.hidden = !BSEditing.face;
    self.subtitles.hidden = self.silences.hidden = BSEditing.sounds.count == 0;
    self.shortcuts.hidden = [BSEditing.scene captionsOfKind:BS_CAPTION_SHORTCUT] == 0;
}

- (void)ask:(int32_t)kind index:(int32_t)index from:(double)from to:(double)to {
    [self ask:(BsEdit){.kind = kind, .index = index, .from = from, .to = to} text:@""];
}

- (void)ask:(BsEdit)edit text:(NSString *)text {
    BSAsk *one = [[BSAsk alloc] init];
    one.edit = edit;
    one.text = text;
    [self.asked addObject:one];
    BSWake();
}

- (void)ask:(int32_t)kind index:(int32_t)index {
    [self ask:kind index:index from:0 to:0];
}

- (void)seek:(double)second {
    [BSEditing.player pause];
    [self showHead:second];
    // A scrub asks for more pictures than can be drawn: the newest one replaces the rest.
    [BSEditing.player.currentItem cancelPendingSeeks];
    [BSEditing.player seekToTime:BSTime(second) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
}

- (void)showHead:(double)second {
    self.timeline.head = second;
    self.timeline.needsDisplay = YES;
    [self.board showGuide];
    const double whole = BSEditing.scene.length;
    self.clock.stringValue = [NSString stringWithFormat:@"%ld:%04.1f / %ld:%04.1f", (long)second / 60, fmod(second, 60),
                                                        (long)whole / 60, fmod(whole, 60)];
}

- (void)showPlaying {
    const BOOL playing = BSEditing.player.rate > 0;
    [self.play showTitle:playing ? @"Pause" : @"Play" symbol:playing ? @"pause.fill" : @"play.fill" style:BSPillPlain];
}

- (size_t)clipInUse {
    if (self.timeline.picked == BSPickedClip) return self.timeline.index;
    size_t clip = 0;
    [BSEditing.scene movieSecondAt:self.timeline.head clip:&clip];
    return clip;
}

- (void)showSelection {
    BSTimeline *timeline = self.timeline;
    const BOOL zoom = timeline.picked == BSPickedZoom;
    self.amount.hidden = !zoom;
    if (zoom) {
        NSString *title = [@"Zoom " stringByAppendingString:BSSpeedText([BSEditing.scene zoomAt:timeline.index].scale)];
        [self.amount showTitle:title symbol:@"plus.magnifyingglass" style:BSPillPlain];
    }
    const double speed = [BSEditing.scene clipAt:self.clipInUse].speed;
    [self.speed showTitle:[@"Speed " stringByAppendingString:BSSpeedText(speed)] symbol:@"gauge.with.needle" style:BSPillPlain];
    self.remove.enabled = zoom || timeline.picked == BSPickedNote || (timeline.picked == BSPickedClip && BSEditing.scene.clipCount > 1);
    self.remove.alphaValue = self.remove.enabled ? 1 : 0.4;
    [self.board showGuide];
}

- (void)showSecrets {
    const BOOL hides = BSEditing.scene.canvas.hides_secrets != 0;
    if (self.searched < 0) {
        [self.secrets showTitle:@"Secrets were not checked" symbol:@"exclamationmark.triangle" style:BSPillPlain];
    } else if (!hides) {
        [self.secrets showTitle:@"Secrets are visible" symbol:@"eye" style:BSPillPlain];
    } else if (self.searched < 1) {
        [self.secrets showTitle:[NSString stringWithFormat:@"Looking for secrets %.0f%%", self.searched * 100] symbol:@"eye.slash" style:BSPillPlain];
    } else {
        NSString *title = self.found == 0 ? @"No secrets found" : self.found == 1 ? @"1 secret hidden" : [NSString stringWithFormat:@"%u secrets hidden", self.found];
        [self.secrets showTitle:title symbol:@"eye.slash" style:self.found ? BSPillOn : BSPillPlain];
    }
    [self.secrets setFrameSize:self.secrets.intrinsicContentSize];
}

- (void)toggleSecrets:(id)sender {
    (void)sender;
    [self ask:BS_EDIT_SECRETS index:0];
}

- (void)togglePlay:(id)sender {
    (void)sender;
    AVPlayer *player = BSEditing.player;
    if (player.rate > 0) {
        [player pause];
    } else {
        if (CMTimeGetSeconds(player.currentTime) >= BSEditing.scene.length - 0.05) [player seekToTime:kCMTimeZero];
        [player play];
    }
}

- (void)splitClip:(id)sender {
    (void)sender;
    size_t clip = 0;
    const double second = [BSEditing.scene movieSecondAt:self.timeline.head clip:&clip];
    [self ask:BS_EDIT_SPLIT index:(int32_t)clip from:second to:second];
}

- (void)changeSpeed:(id)sender {
    (void)sender;
    [self ask:BS_EDIT_SPEED index:(int32_t)self.clipInUse];
}

- (void)addZoom:(id)sender {
    (void)sender;
    const double second = [BSEditing.scene movieSecondAt:self.timeline.head clip:NULL];
    [self ask:BS_EDIT_ZOOM_ADD index:0 from:second to:second];
}

- (void)changeAmount:(id)sender {
    (void)sender;
    if (self.timeline.picked == BSPickedZoom) [self ask:BS_EDIT_ZOOM_SCALE index:(int32_t)self.timeline.index];
}

- (void)removePicked:(id)sender {
    (void)sender;
    if (!self.remove.enabled) return;
    const BSPicked picked = self.timeline.picked;
    [self ask:picked == BSPickedZoom ? BS_EDIT_ZOOM_CUT : picked == BSPickedNote ? BS_EDIT_NOTE_CUT : BS_EDIT_CUT index:(int32_t)self.timeline.index];
    self.timeline.picked = BSPickedNothing;
}

- (void)undoEdit:(id)sender {
    (void)sender;
    self.timeline.picked = BSPickedNothing;
    [self ask:BS_EDIT_UNDO index:0];
}

- (void)pickBackdrop:(NSButton *)sender {
    [self ask:BS_EDIT_BACKDROP index:(int32_t)sender.tag];
}

- (void)pickFormat:(NSSegmentedControl *)sender {
    [self ask:BS_EDIT_FORMAT index:(int32_t)sender.selectedSegment];
}

- (void)exportMovie:(id)sender {
    (void)sender;
    [BSEditing.player pause];
    // The search for secrets ends first, and the button says so.
    self.waitsToExport = YES;
    [self ask:BS_EDIT_EXPORT index:0];
}

// Minutes of recording cannot be repeated, so losing them takes two steps.
- (void)discardMovie:(id)sender {
    (void)sender;
    self.cancelExport = YES;
    [BSEditing.player pause];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Discard this recording?";
    alert.informativeText = @"It has not been exported, and it cannot be recovered.";
    [alert addButtonWithTitle:@"Keep editing"];
    [alert addButtonWithTitle:@"Discard"].hasDestructiveAction = YES;
    [alert beginSheetModalForWindow:self completionHandler:^(NSModalResponse answer) {
      if (answer == NSAlertSecondButtonReturn) [self ask:BS_EDIT_DISCARD index:0];
    }];
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    [self discardMovie:nil];
    return NO;
}

- (void)keyDown:(NSEvent *)event {
    const BOOL command = (event.modifierFlags & NSEventModifierFlagCommand) != 0;
    NSString *key = event.charactersIgnoringModifiers.lowercaseString;
    const unichar code = key.length ? [key characterAtIndex:0] : 0;
    if (command && [key isEqualToString:@"z"]) [self undoEdit:nil];
    else if (command && ([key isEqualToString:@"s"] || [key isEqualToString:@"e"])) [self exportMovie:nil];
    else if (command && [key isEqualToString:@"w"]) [self discardMovie:nil];
    else if (command) [super keyDown:event];
    else if (code == ' ') [self togglePlay:nil];
    else if (code == 's') [self splitClip:nil];
    else if (code == 'z') [self addZoom:nil];
    else if (code == 't') [self writeNote:nil];
    else if (code == 'a') [self pointNote:nil];
    else if (code == 27 && self.board.tool != BSBoardPicks) [self.board arm:self.board.tool];
    else if (code == NSDeleteCharacter || code == NSBackspaceCharacter || code == NSDeleteFunctionKey) [self removePicked:nil];
    else if (code == NSLeftArrowFunctionKey) [self seek:MAX(0, self.timeline.head - 1.0 / BSOutputRate)];
    else if (code == NSRightArrowFunctionKey) [self seek:MIN(BSEditing.scene.length, self.timeline.head + 1.0 / BSOutputRate)];
    else if (code == 27) [self discardMovie:nil];
    else [super keyDown:event];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if ([super performKeyEquivalent:event]) return YES;
    // The app has no menu bar, so its commands arrive here.
    if (event.type != NSEventTypeKeyDown || !(event.modifierFlags & NSEventModifierFlagCommand)) return NO;
    if (![@[ @"z", @"s", @"e", @"w" ] containsObject:event.charactersIgnoringModifiers.lowercaseString]) return NO;
    [self keyDown:event];
    return YES;
}

- (void)layOut {
    const NSSize size = self.contentView.bounds.size;
    const CGFloat timelineHigh = 156, barHigh = 60, toolsHigh = 48;
    self.timeline.frame = NSMakeRect(0, barHigh, size.width, timelineHigh);
    const CGFloat below = barHigh + timelineHigh + toolsHigh;
    self.stage.frame = NSMakeRect(20, below, size.width - 40, size.height - below - 40);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.picture.frame = self.stage.bounds;
    [CATransaction commit];
    self.board.frame = self.stage.frame;
    self.board.guide.frame = self.board.bounds;
    CGFloat (^line)(NSArray<NSView *> *, CGFloat, CGFloat, BOOL) = ^CGFloat(NSArray<NSView *> *views, CGFloat x, CGFloat middle, BOOL leftwards) {
      for (NSView *view in views) {
          if (view.hidden) continue;
          const NSSize fit = [view isKindOfClass:NSSegmentedControl.class] || view.tag > -2 ? view.frame.size : view.fittingSize;
          if (leftwards) x -= fit.width;
          view.frame = NSMakeRect(floor(x), floor(middle - fit.height / 2), fit.width, fit.height);
          x += leftwards ? -8 : fit.width + 8;
      }
      return x;
    };
    for (BSPill *pill in @[ self.play, self.split, self.speed, self.zoom, self.amount, self.remove, self.undo, self.discard, self.save, self.secrets,
                              self.write, self.arrow, self.silences, self.subtitles, self.camera, self.shortcuts, self.gif ]) {
        [pill setFrameSize:pill.intrinsicContentSize];
    }
    [self.play setFrameSize:NSMakeSize(92, 30)];
    [self.clock setFrameSize:NSMakeSize(136, 18)];
    const CGFloat tools = barHigh + timelineHigh + toolsHigh / 2;
    line(@[ self.play, self.clock, self.secrets ], 20, tools, NO);
    const CGFloat rest = line(@[ self.undo, self.remove ], size.width - 20, tools, YES) - 12;
    const CGFloat adds = line(@[ self.shortcuts, self.camera, self.subtitles, self.silences, self.arrow, self.write ], rest, tools, YES) - 12;
    line(@[ self.zoom, self.speed, self.split, self.amount ], adds, tools, YES);
    const CGFloat after = line(self.swatches, 20, barHigh / 2, NO);
    line(@[ self.formats ], after + 16, barHigh / 2, NO);
    line(@[ self.save, self.gif, self.discard ], size.width - 20, barHigh / 2, YES);
}

- (void)windowDidResize:(NSNotification *)note {
    (void)note;
    [self layOut];
}
@end

static BSEditorWindow *BSMakeEditorWindow(BSEditor *editor) {
    NSScreen *screen = BSScreenUnderPointer();
    const NSRect visible = screen.visibleFrame;
    const NSSize size = NSMakeSize(MIN(1240, visible.size.width * 0.9), MIN(860, visible.size.height * 0.92));
    BSEditorWindow *window = [[BSEditorWindow alloc]
        initWithContentRect:NSMakeRect(floor(NSMidX(visible) - size.width / 2), floor(NSMidY(visible) - size.height / 2), size.width, size.height)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
                    backing:NSBackingStoreBuffered
                      defer:YES];
    window.releasedWhenClosed = NO;
    window.delegate = window;
    window.title = @"Anothershot";
    window.titleVisibility = NSWindowTitleHidden;
    window.titlebarAppearsTransparent = YES;
    window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    window.minSize = NSMakeSize(1140, 600);
    window.movableByWindowBackground = YES;
    window.asked = [NSMutableArray array];
    // Opaque and neutral: colours are judged against it.
    window.backgroundColor = [NSColor colorWithSRGBRed:0.105 green:0.105 blue:0.118 alpha:1];
    NSView *root = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint, size}];
    window.contentView = root;

    window.stage = [[NSView alloc] init];
    window.stage.layer = [CALayer layer];
    window.stage.wantsLayer = YES;
    window.picture = [AVPlayerLayer playerLayerWithPlayer:editor.player];
    window.picture.videoGravity = AVLayerVideoGravityResizeAspect;
    window.stage.layer.cornerRadius = 8;
    [window.stage.layer addSublayer:window.picture];
    window.board = [[BSBoard alloc] init];
    window.board.owner = window;
    window.board.wantsLayer = YES;
    window.board.guide = [CAShapeLayer layer];
    window.board.guide.fillColor = NULL;
    window.board.guide.strokeColor = NSColor.whiteColor.CGColor;
    window.board.guide.lineWidth = 2;
    window.board.guide.lineDashPattern = @[ @6, @4 ];
    window.board.guide.geometryFlipped = NO;
    [window.board.layer addSublayer:window.board.guide];
    window.timeline = [[BSTimeline alloc] init];
    window.timeline.owner = window;
    window.timeline.movieSeconds = editor.seconds;
    window.timeline.thumbnails = [NSMutableArray array];
    window.clock = [NSTextField labelWithString:@""];
    window.clock.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
    window.clock.textColor = NSColor.secondaryLabelColor;
    window.play = BSMakePill(@"Play", @"play.fill", BSPillPlain, window, @selector(togglePlay:));
    window.split = BSMakePill(@"Split  S", @"scissors", BSPillPlain, window, @selector(splitClip:));
    window.speed = BSMakePill(@"Speed 1×", @"gauge.with.needle", BSPillPlain, window, @selector(changeSpeed:));
    window.zoom = BSMakePill(@"Add zoom  Z", @"plus.magnifyingglass", BSPillPlain, window, @selector(addZoom:));
    window.amount = BSMakePill(@"Zoom", nil, BSPillPlain, window, @selector(changeAmount:));
    window.remove = BSRoundPill(@"trash", @"Delete (⌫)", BSPillPlain, window, @selector(removePicked:));
    window.undo = BSRoundPill(@"arrow.uturn.backward", @"Undo (⌘Z)", BSPillPlain, window, @selector(undoEdit:));
    window.write = BSRoundPill(@"textformat", @"Text (T)", BSPillPlain, window, @selector(writeNote:));
    window.arrow = BSRoundPill(@"arrow.up.right", @"Arrow (A)", BSPillPlain, window, @selector(pointNote:));
    window.silences = BSRoundPill(@"waveform.badge.minus", @"Cut out the silences", BSPillPlain, window, @selector(cutSilences:));
    window.subtitles = BSRoundPill(@"captions.bubble", @"Subtitles from your voice, written on this Mac", BSPillPlain, window, @selector(toggleSubtitles:));
    window.camera = BSRoundPill(@"person.fill", @"Camera: next corner", BSPillPlain, window, @selector(moveCamera:));
    window.shortcuts = BSRoundPill(@"command", @"Show the shortcuts pressed", BSPillPlain, window, @selector(toggleShortcuts:));
    window.gif = BSMakePill(@"GIF", nil, BSPillPlain, window, @selector(exportGif:));
    window.gif.toolTip = @"Export as a GIF, without sound";
    window.secrets = BSMakePill(@"Looking for secrets", @"eye.slash", BSPillPlain, window, @selector(toggleSecrets:));
    window.discard = BSMakePill(@"Discard", nil, BSPillPlain, window, @selector(discardMovie:));
    window.save = BSMakePill(@"Export  ⌘S", @"square.and.arrow.up", BSPillRed, window, @selector(exportMovie:));

    NSMutableArray<NSButton *> *swatches = [NSMutableArray array];
    for (NSInteger i = -1; i < (NSInteger)editor.backdrops.count; i++) {
        [swatches addObject:BSSwatch(i < 0 ? nil : editor.backdrops[(NSUInteger)i], (int32_t)i, window, @selector(pickBackdrop:))];
    }
    window.swatches = swatches;
    window.formats = [NSSegmentedControl segmentedControlWithLabels:@[ @"Original", @"16:9", @"1:1", @"9:16" ]
                                                       trackingMode:NSSegmentSwitchTrackingSelectOne
                                                             target:window
                                                             action:@selector(pickFormat:)];
    window.formats.controlSize = NSControlSizeLarge;
    window.formats.refusesFirstResponder = YES;
    window.formats.selectedSegmentBezelColor = [NSColor colorWithWhite:1 alpha:0.3];
    [window.formats sizeToFit];
    NSArray<NSView *> *all = [@[ window.stage, window.board, window.write, window.arrow, window.silences, window.subtitles, window.camera,
                                 window.shortcuts, window.gif, window.timeline, window.clock, window.play, window.split, window.speed, window.zoom,
                                 window.amount, window.remove, window.undo, window.discard, window.save, window.secrets, window.formats ]
        arrayByAddingObjectsFromArray:swatches];
    for (NSView *view in all) {
        if ([view isKindOfClass:NSButton.class]) ((NSButton *)view).refusesFirstResponder = YES;
        [root addSubview:view];
    }
    [window layOut];

    __weak BSEditorWindow *weak = window;
    window.clockObserver = [editor.player addPeriodicTimeObserverForInterval:CMTimeMake(1, 30) queue:dispatch_get_main_queue() usingBlock:^(CMTime time) {
      if (BSEditing.player.rate > 0) [weak showHead:CMTimeGetSeconds(time)];
      [weak showPlaying];
    }];
    return window;
}

static void BSLoadThumbnails(BSEditor *editor) {
    const NSUInteger count = (NSUInteger)MIN(24, MAX(4, editor.seconds));
    AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:editor.asset];
    generator.maximumSize = CGSizeMake(320, 120);
    generator.requestedTimeToleranceBefore = BSTime(2);
    generator.requestedTimeToleranceAfter = BSTime(2);
    NSMutableArray *times = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; i++) [times addObject:[NSValue valueWithCMTime:BSTime(editor.seconds * (i + 0.5) / count)]];
    NSMutableArray *pictures = editor.window.timeline.thumbnails;
    __weak BSTimeline *timeline = editor.window.timeline;
    [generator generateCGImagesAsynchronouslyForTimes:times completionHandler:^(CMTime asked, CGImageRef image, CMTime actual,
                                                                               AVAssetImageGeneratorResult result, NSError *error) {
      (void)asked, (void)actual, (void)error, (void)generator;
      if (result != AVAssetImageGeneratorSucceeded) return;
      NSImage *picture = [[NSImage alloc] initWithCGImage:image size:NSZeroSize];
      dispatch_async(dispatch_get_main_queue(), ^{
        [pictures addObject:picture];
        timeline.needsDisplay = YES;
      });
    }];
}

#pragma mark - Contract

int32_t bs_editor_open(const uint8_t *path, size_t path_len, int32_t with_window, const uint8_t *backdrop_rgba,
                       size_t backdrop_len, const BsBackdrops *backdrops, BsMovieInfo *info) {
    if (BSEditing || !info || !backdrops || !backdrop_rgba) return 0;
    const size_t each = (size_t)backdrops->width * backdrops->height * 4;
    if (each == 0 || backdrop_len != each * backdrops->count) return 0;
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSString *file = BSPath(path, path_len);
        if (!file) return 0;
        BSEditor *editor = [[BSEditor alloc] init];
        editor.asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:file] options:@{AVURLAssetPreferPreciseDurationAndTimingKey : @YES}];
        NSArray<AVAssetTrack *> *(^tracks)(AVMediaType) = ^NSArray<AVAssetTrack *> *(AVMediaType type) {
          return BSAwait([NSDate dateWithTimeIntervalSinceNow:30], ^(BSFinish finish) {
            [editor.asset loadTracksWithMediaType:type
                                completionHandler:^(NSArray<AVAssetTrack *> *found, NSError *error) { finish(found, error); }];
          });
        };
        NSArray<AVAssetTrack *> *pictures = tracks(AVMediaTypeVideo);
        editor.picture = pictures.firstObject;
        editor.face = pictures.count > 1 ? pictures[1] : nil;
        editor.sounds = tracks(AVMediaTypeAudio) ?: @[];
        if (!editor.picture) return 0;
        editor.movie = editor.picture.naturalSize;
        editor.seconds = CMTimeGetSeconds(CMTimeRangeGetEnd(editor.picture.timeRange));
        if (!(editor.seconds > 0) || !BSPointerPictures()) return 0;
        NSMutableArray *images = [NSMutableArray array];
        for (uint32_t i = 0; i < backdrops->count; i++) {
            CGImageRef one = BSCreateImage(backdrop_rgba + each * i, each, backdrops->width, backdrops->height);
            if (!one) return 0;
            [images addObject:CFBridgingRelease(one)];
        }
        editor.backdrops = images;
        editor.player = [[AVPlayer alloc] init];
        *info = (BsMovieInfo){.seconds = editor.seconds, .width = (uint32_t)editor.movie.width, .height = (uint32_t)editor.movie.height,
                               .has_camera = editor.face != nil, .has_sound = editor.sounds.count > 0};
        BSEditing = editor;
        if (with_window) {
            editor.window = BSMakeEditorWindow(editor);
            BSLoadThumbnails(editor);
        }
        return 1;
    }
}

// AppKit takes the signal and does nothing with it, because the app never runs its loop.
static void BSListenToQuit(void) {
    static dispatch_source_t source = nil;
    if (source) return;
    source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
      BSPendingQuit = YES;
      BSWake();
    });
    dispatch_resume(source);
}

int32_t bs_editor_update(const BsCanvas *canvas, const BsShot *shots, size_t shot_count, const BsClip *clips,
                         size_t clip_count, const BsZoom *zooms, size_t zoom_count) {
    BSEditor *editor = BSEditing;
    if (!editor || !canvas || !shots || shot_count == 0 || !clips || clip_count == 0 || (!zooms && zoom_count > 0)) return 0;
    if (canvas->width < 2 || canvas->height < 2 || canvas->backdrop >= (int32_t)editor.backdrops.count) return 0;
    @autoreleasepool {
        BSScene *scene = [[BSScene alloc] init];
        const BsCanvas made = *canvas;
        scene.canvas = made;
        scene.movie = editor.movie;
        scene.shots = [NSData dataWithBytes:shots length:shot_count * sizeof *shots];
        scene.clips = [NSData dataWithBytes:clips length:clip_count * sizeof *clips];
        scene.zooms = zoom_count ? [NSData dataWithBytes:zooms length:zoom_count * sizeof *zooms] : NSData.data;
        scene.pointers = BSPointerPictures();
        scene.covers = made.hides_secrets ? editor.covers : nil;
        const CGSize movie = editor.movie;
        id behind = made.backdrop >= 0 ? editor.backdrops[(NSUInteger)made.backdrop] : nil;
        scene.back = BSCanvasImage(made, NO, ^(CGContextRef context) {
          CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
          if (behind) CGContextDrawImage(context, CGRectMake(0, 0, made.width, made.height), (__bridge CGImageRef)behind);
          if (!behind) return;
          const CGFloat margin = MIN(made.x, made.y);
          CGColorRef shade = CGColorCreateSRGB(0, 0, 0, 0.5);
          CGContextSetShadowWithColor(context, CGSizeMake(0, -margin * 0.18), margin * 0.7, shade);
          CGColorRelease(shade);
          BSAddMoviePath(context, made, movie);
          CGContextFillPath(context);
        });
        scene.mask = BSCanvasImage(made, YES, ^(CGContextRef context) {
          CGContextSetRGBFillColor(context, 1, 1, 1, 1);
          BSAddMoviePath(context, made, movie);
          CGContextFillPath(context);
        });
        if (!scene.back || !scene.mask) return 0;
        scene.notes = editor.notes ?: @[];
        scene.captions = editor.captions ?: @[];
        scene.captionImages = [[NSCache alloc] init];
        scene.captionImages.countLimit = 16;
        if (made.camera_side > 0) {
            const CGRect circle = CGRectMake(made.camera_x, made.height - made.camera_y - made.camera_side, made.camera_side, made.camera_side);
            const CGFloat edge = MAX(2, made.camera_side * 0.014);
            scene.ring = BSCanvasImage(made, YES, ^(CGContextRef context) {
              CGColorRef shade = CGColorCreateSRGB(0, 0, 0, 0.45);
              CGContextSetShadowWithColor(context, CGSizeMake(0, -edge * 2), made.camera_side * 0.09, shade);
              CGColorRelease(shade);
              CGContextSetRGBFillColor(context, 1, 1, 1, 1);
              CGContextFillEllipseInRect(context, circle);
            });
            scene.circle = BSCanvasImage(made, YES, ^(CGContextRef context) {
              CGContextSetRGBFillColor(context, 1, 1, 1, 1);
              CGContextFillEllipseInRect(context, CGRectInset(circle, edge, edge));
            });
            if (!scene.ring || !scene.circle) return 0;
        }
        editor.scene = scene;
        BSEditorWindow *window = editor.window;
        if (!window) return 1;
        BSScene *before = window.timeline.scene;
        const double head = before ? [scene secondOfMovie:[before movieSecondAt:window.timeline.head clip:NULL]] : 0;
        window.timeline.scene = scene;
        if (window.timeline.picked == BSPickedClip && window.timeline.index >= clip_count) window.timeline.picked = BSPickedNothing;
        if (window.timeline.picked == BSPickedZoom && window.timeline.index >= zoom_count) window.timeline.picked = BSPickedNothing;
        if (window.timeline.picked == BSPickedNote && window.timeline.index >= scene.notes.count) window.timeline.picked = BSPickedNothing;
        if (![editor showSceneAt:head]) return 0;
        for (NSButton *swatch in window.swatches) {
            const BOOL chosen = swatch.tag == made.backdrop;
            swatch.layer.borderWidth = chosen ? 2 : 0.5;
            swatch.layer.borderColor = [NSColor colorWithWhite:1 alpha:chosen ? 0.95 : 0.3].CGColor;
        }
        window.formats.selectedSegment = made.format;
        [window showHead:head];
        [window showSelection];
        [window showSecrets];
        [window showTools];
        [window layOut];
        [window invalidateCursorRectsForView:window.timeline];
        if (!window.visible) {
            BSRememberFrontApp();
            BSActivate();
            [window makeKeyAndOrderFront:nil];
            [window orderFrontRegardless];
            [editor.player play];
            BSListenToQuit();
        }
        return 1;
    }
}

void bs_editor_wait(BsEdit *edit, int32_t busy) {
    if (!edit) return;
    *edit = (BsEdit){.kind = BS_EDIT_DISCARD};
    BSEditorWindow *window = BSEditing.window;
    if (!window) return;
    @autoreleasepool {
        if (busy) {
            // As many turns as a drag sends in the time that one picture takes.
            for (int i = 0; i < 12 && window.asked.count == 0 && !BSPendingQuit; i++) BSPump(NSDate.distantPast);
            if (window.asked.count == 0 && !BSPendingQuit) {
                edit->kind = 0;
                return;
            }
        }
        while (window.asked.count == 0 && !BSPendingQuit) BSPump(NSDate.distantFuture);
        if (window.asked.count == 0) {
            // Quitting keeps the work: it is exported as it is.
            edit->kind = BS_EDIT_EXPORT;
            return;
        }
        *edit = window.asked.firstObject.edit;
        BSEditing.text = window.asked.firstObject.text;
        [window.asked removeObjectAtIndex:0];
        BSPendingCapture = 0;
    }
}

static uint64_t BSCopyText(NSString *text, uint8_t *out, size_t out_len) {
    NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (out && bytes.length <= out_len) memcpy(out, bytes.bytes, bytes.length);
    return bytes.length;
}

uint64_t bs_editor_text(uint8_t *out, size_t out_len) {
    @autoreleasepool { return BSCopyText(BSEditing.text, out, out_len); }
}

uint64_t bs_editor_words(uint8_t *out, size_t out_len) {
    @autoreleasepool { return BSCopyText(BSEditing.listener.words, out, out_len); }
}

// The next `length` bytes of a text shared by several items, or nil.
static NSString *BSNextText(const uint8_t *text, size_t text_len, size_t *used, uint32_t length) {
    if (length > text_len - *used) return nil;
    NSString *found = length ? [[NSString alloc] initWithBytes:text + *used length:length encoding:NSUTF8StringEncoding] : @"";
    *used += length;
    return found;
}

int32_t bs_editor_overlays(const BsNote *notes, size_t note_count, const uint8_t *note_text, size_t note_text_len,
                           const BsCaption *captions, size_t caption_count, const uint8_t *caption_text,
                           size_t caption_text_len) {
    BSEditor *editor = BSEditing;
    if (!editor || (note_count && !notes) || (caption_count && !captions)) return 0;
    @autoreleasepool {
        const CGFloat stroke = MAX(editor.movie.width, editor.movie.height) / 260;
        NSMutableArray<BSNote *> *drawn = [NSMutableArray array];
        size_t used = 0;
        for (size_t i = 0; i < note_count; i++) {
            BSNote *note = [[BSNote alloc] init];
            note.note = notes[i];
            note.text = BSNextText(note_text, note_text_len, &used, notes[i].text_len);
            if (!note.text) return 0;
            const BsMark mark = {.from_x = notes[i].x, .from_y = notes[i].y, .to_x = notes[i].end_x, .to_y = notes[i].end_y,
                                 .scale = notes[i].kind == BS_NOTE_ARROW ? 1.7 : 1,
                                 .tool = notes[i].kind == BS_NOTE_ARROW ? BS_TOOL_ARROW : BS_TOOL_TEXT, .rgb = BSNoteInk, .filled = 1};
            CGRect area;
            CGImageRef image = BSCreateMarkImage(mark, note.text, stroke, &area);
            if (image) {
                note.image = [CIImage imageWithCGImage:image];
                note.area = area;
                CGImageRelease(image);
            }
            [drawn addObject:note];
        }
        NSMutableArray<BSCaption *> *shown = [NSMutableArray array];
        used = 0;
        for (size_t i = 0; i < caption_count; i++) {
            BSCaption *caption = [[BSCaption alloc] init];
            caption.caption = captions[i];
            caption.text = BSNextText(caption_text, caption_text_len, &used, captions[i].text_len);
            if (!caption.text) return 0;
            [shown addObject:caption];
        }
        editor.notes = drawn;
        editor.captions = shown;
        return 1;
    }
}

uint64_t bs_editor_levels(double step, double *out, size_t count) {
    BSEditor *editor = BSEditing;
    if (!editor || !(step > 0)) return 0;
    @autoreleasepool {
        editor.voice = editor.voice ?: BSReadVoice(editor.asset, editor.sounds);
        const size_t samples = editor.voice.length / 2, each = (size_t)MAX(1, step * BSVoiceRate), found = samples / each;
        if (!out || count < found) return found;
        const int16_t *voice = editor.voice.bytes;
        for (size_t i = 0; i < found; i++) {
            double sum = 0;
            for (size_t j = 0; j < each; j++) sum += (double)voice[i * each + j] * voice[i * each + j];
            out[i] = MAX(-120, 10 * log10(sum / each / (32768.0 * 32768.0) + 1e-12));
        }
        return found;
    }
}

static BOOL BSSpeechAllowed(void) {
    // Without this text in the bundle macOS ends the app instead of asking.
    if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSSpeechRecognitionUsageDescription"]) return NO;
    if (SFSpeechRecognizer.authorizationStatus == SFSpeechRecognizerAuthorizationStatusNotDetermined) {
        BSAwait([NSDate dateWithTimeIntervalSinceNow:120], ^(BSFinish finish) {
          [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus status) { finish(@(status), nil); }];
        });
    }
    if (SFSpeechRecognizer.authorizationStatus == SFSpeechRecognizerAuthorizationStatusAuthorized) return YES;
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"]];
    return NO;
}

int32_t bs_editor_listen(const double *cuts, size_t count) {
    BSEditor *editor = BSEditing;
    if (!editor.window || (count && !cuts)) return 0;
    @autoreleasepool {
        NSString *language = [NSUserDefaults.standardUserDefaults stringForKey:@"subtitleLanguage"] ?: @"en-US";
        editor.voice = editor.voice ?: BSReadVoice(editor.asset, editor.sounds);
        SFSpeechRecognizer *recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:language]];
        if (!editor.voice.length || !recognizer.supportsOnDeviceRecognition || !BSSpeechAllowed()) return 0;
        BSListener *listener = [[BSListener alloc] init];
        listener.voice = editor.voice;
        listener.recognizer = recognizer;
        listener.words = [NSMutableString string];
        // Pieces end at the silences, and a long one without any is cut all the same.
        const NSUInteger samples = editor.voice.length / 2, longest = (NSUInteger)(BSVoiceRate * 50);
        NSMutableArray<NSValue *> *pieces = [NSMutableArray array];
        NSUInteger at = 0;
        for (size_t i = 0; i <= count; i++) {
            const NSUInteger end = i < count ? MIN(samples, (NSUInteger)(MAX(0, cuts[i]) * BSVoiceRate)) : samples;
            while (at < end) {
                const NSUInteger length = MIN(longest, end - at);
                [pieces addObject:[NSValue valueWithRange:NSMakeRange(at, length)]];
                at += length;
            }
        }
        listener.pieces = pieces;
        __weak BSEditorWindow *window = editor.window;
        listener.progress = ^(double done) {
          window.heard = done;
          window.listening = done < 1;
          [window showTools];
          [window layOut];
          if (done >= 1) [window ask:BS_EDIT_HEARD index:0];
        };
        editor.listener = listener;
        [listener listenOn];
        return 1;
    }
}

int32_t bs_editor_next_frame(uint8_t *luma, size_t len, double *from, double *until) {
    BSEditor *editor = BSEditing;
    if (!editor || !luma || !from || !until) return -1;
    @autoreleasepool {
        if (![editor nextFrame]) return editor.frames.status == AVAssetReaderStatusCompleted ? 0 : -1;
        CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(editor.frame);
        const size_t width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels);
        if (len != width * height) return -1;
        *from = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(editor.frame));
        *until = editor.following ? CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(editor.following)) : editor.seconds;
        CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
        const uint8_t *base = CVPixelBufferGetBaseAddress(pixels);
        const size_t stride = CVPixelBufferGetBytesPerRow(pixels);
        for (size_t y = 0; y < height; y++) {
            const uint8_t *row = base + y * stride;
            uint8_t *out = luma + y * width;
            for (size_t x = 0; x < width; x++) out[x] = (uint8_t)((row[x * 4] + 2 * row[x * 4 + 1] + row[x * 4 + 2]) / 4);
        }
        CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
        return 1;
    }
}

uint32_t bs_editor_width(void) {
    return (uint32_t)BSEditing.movie.width;
}

int32_t bs_editor_frame_rows(uint32_t top, uint32_t bottom, uint8_t *rgba, size_t len) {
    BSEditor *editor = BSEditing;
    if (!editor.frame || !rgba) return 0;
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(editor.frame);
    const size_t width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels);
    if (top >= bottom || bottom > height || len != (size_t)(bottom - top) * width * 4) return 0;
    CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    const uint8_t *base = CVPixelBufferGetBaseAddress(pixels);
    const size_t stride = CVPixelBufferGetBytesPerRow(pixels);
    for (size_t y = top; y < bottom; y++) {
        const uint8_t *row = base + y * stride;
        uint8_t *out = rgba + (y - top) * width * 4;
        for (size_t x = 0; x < width; x++) {
            out[x * 4] = row[x * 4 + 2];
            out[x * 4 + 1] = row[x * 4 + 1];
            out[x * 4 + 2] = row[x * 4];
            out[x * 4 + 3] = 255;
        }
    }
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    return 1;
}

int32_t bs_editor_covers(const BsCover *covers, size_t cover_count, const BsPane *panes, size_t pane_count,
                         const uint8_t *rgba, size_t rgba_len, uint32_t found) {
    BSEditor *editor = BSEditing;
    if (!editor || (cover_count && !covers) || (pane_count && (!panes || !rgba))) return 0;
    @autoreleasepool {
        NSMutableArray<CIImage *> *images = [NSMutableArray array];
        for (size_t i = 0; i < pane_count; i++) {
            const size_t size = (size_t)panes[i].width * panes[i].height * 4;
            if (panes[i].offset > rgba_len || size > rgba_len - panes[i].offset) return 0;
            CGImageRef image = BSCreateImage(rgba + panes[i].offset, size, panes[i].width, panes[i].height);
            if (!image) return 0;
            [images addObject:[CIImage imageWithCGImage:image]];
            CGImageRelease(image);
        }
        for (size_t i = 0; i < cover_count; i++) if (covers[i].pane >= pane_count) return 0;
        editor.covers = [[BSCovers alloc] initWithCovers:cover_count ? [NSData dataWithBytes:covers length:cover_count * sizeof *covers] : NSData.data
                                                   panes:images
                                                 seconds:editor.seconds];
        editor.window.found = found;
        return 1;
    }
}

void bs_editor_progress(double done) {
    BSEditorWindow *window = BSEditing.window;
    if (!window || (done >= 0 && done < 1 && (int)(done * 100) == (int)(window.searched * 100))) return;
    @autoreleasepool {
        window.searched = done;
        [window showSecrets];
        if (window.waitsToExport) [window.save showTitle:[NSString stringWithFormat:@"Checking %.0f%%", MAX(0, done) * 100] symbol:nil style:BSPillRed];
    }
}

int32_t bs_editor_export(const uint8_t *path, size_t path_len) {
    BSEditor *editor = BSEditing;
    NSString *target = BSPath(path, path_len);
    if (!editor.scene || !target) return 0;
    @autoreleasepool {
        AVMutableComposition *cut = [editor cutMovie];
        AVVideoComposition *drawing = cut ? [editor drawingFor:cut scale:1 rate:BSOutputRate] : nil;
        NSError *error = nil;
        AVAssetReader *reader = cut ? [AVAssetReader assetReaderWithAsset:cut error:&error] : nil;
        AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:target] fileType:AVFileTypeMPEG4 error:&error];
        if (!drawing || !reader || !writer) return 0;
        writer.shouldOptimizeForNetworkUse = YES;
        const BsCanvas canvas = editor.scene.canvas;
        const double length = editor.scene.length;

        NSMutableArray<NSArray *> *copies = [NSMutableArray array];
        AVAssetReaderVideoCompositionOutput *frames = [AVAssetReaderVideoCompositionOutput
            assetReaderVideoCompositionOutputWithVideoTracks:[cut tracksWithMediaType:AVMediaTypeVideo]
                                               videoSettings:@{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)}];
        frames.videoComposition = drawing;
        AVAssetWriterInput *video = [AVAssetWriterInput
            assetWriterInputWithMediaType:AVMediaTypeVideo
                           outputSettings:@{
                               AVVideoCodecKey : AVVideoCodecTypeH264,
                               AVVideoWidthKey : @(canvas.width),
                               AVVideoHeightKey : @(canvas.height),
                               AVVideoColorPropertiesKey : @{
                                   AVVideoColorPrimariesKey : AVVideoColorPrimaries_ITU_R_709_2,
                                   AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
                                   AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_709_2,
                               },
                               AVVideoCompressionPropertiesKey : @{
                                   AVVideoAverageBitRateKey : @((double)canvas.width * canvas.height * BSOutputRate * BSExportBitsPerPixel),
                                   AVVideoExpectedSourceFrameRateKey : @(BSOutputRate),
                                   AVVideoProfileLevelKey : AVVideoProfileLevelH264HighAutoLevel,
                               },
                           }];
        [copies addObject:@[ frames, video ]];
        NSArray<AVAssetTrack *> *sounds = [[cut tracksWithMediaType:AVMediaTypeAudio]
            filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(AVAssetTrack *track, NSDictionary *bindings) {
              (void)bindings;
              return !CMTIMERANGE_IS_EMPTY(track.timeRange);
            }]];
        if (sounds.count) {
            // Many players only play the first sound track, so they are mixed into one.
            AVAssetReaderAudioMixOutput *mix = [AVAssetReaderAudioMixOutput
                assetReaderAudioMixOutputWithAudioTracks:sounds
                                           audioSettings:@{
                                               AVFormatIDKey : @(kAudioFormatLinearPCM),
                                               AVSampleRateKey : @48000,
                                               AVNumberOfChannelsKey : @2,
                                           }];
            mix.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
            AVAssetWriterInput *audio = [AVAssetWriterInput
                assetWriterInputWithMediaType:AVMediaTypeAudio
                               outputSettings:@{
                                   AVFormatIDKey : @(kAudioFormatMPEG4AAC),
                                   AVSampleRateKey : @48000,
                                   AVNumberOfChannelsKey : @2,
                                   AVEncoderBitRateKey : @192000,
                               }];
            [copies addObject:@[ mix, audio ]];
        }
        for (NSArray *copy in copies) {
            if (![reader canAddOutput:copy[0]] || ![writer canAddInput:copy[1]]) return 0;
            ((AVAssetReaderOutput *)copy[0]).alwaysCopiesSampleData = NO;
            [reader addOutput:copy[0]];
            [writer addInput:copy[1]];
        }
        if (![reader startReading] || ![writer startWriting]) return 0;
        [writer startSessionAtSourceTime:kCMTimeZero];

        __block _Atomic double written = 0;
        __block _Atomic int left = (int)copies.count;
        for (NSArray *copy in copies) {
            AVAssetReaderOutput *output = copy[0];
            AVAssetWriterInput *input = copy[1];
            const BOOL counts = output == frames;
            __block BOOL finished = NO;
            [input requestMediaDataWhenReadyOnQueue:dispatch_queue_create("anothershot.export", DISPATCH_QUEUE_SERIAL)
                                         usingBlock:^{
                                           while (!finished && input.readyForMoreMediaData) {
                                               CMSampleBufferRef sample = [output copyNextSampleBuffer];
                                               const BOOL more = sample && [input appendSampleBuffer:sample];
                                               if (more && counts) written = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample));
                                               if (sample) CFRelease(sample);
                                               if (more) continue;
                                               finished = YES;
                                               [input markAsFinished];
                                               left--;
                                           }
                                         }];
        }
        BSEditorWindow *window = editor.window;
        window.cancelExport = NO;
        window.waitsToExport = NO;
        BOOL cancelled = NO;
        while (left > 0) {
            @autoreleasepool {
                [window.save showTitle:[NSString stringWithFormat:@"Exporting %.0f%%", written / length * 100] symbol:nil style:BSPillRed];
                BSPumpFor(0.05);
                if (window.cancelExport && !cancelled) {
                    cancelled = YES;
                    [reader cancelReading];
                }
            }
        }
        [window.save showTitle:@"Export  ⌘S" symbol:@"square.and.arrow.up" style:BSPillRed];
        [window.asked removeAllObjects];
        if (!cancelled && reader.status == AVAssetReaderStatusCompleted) {
            [writer endSessionAtSourceTime:BSTime(length)];
            BSAwait(NSDate.distantFuture, ^(BSFinish finish) {
              [writer finishWritingWithCompletionHandler:^{ finish(@YES, nil); }];
            });
        } else {
            [writer cancelWriting];
        }
        if (writer.status == AVAssetWriterStatusCompleted) return 1;
        if (cancelled) return -1;
        NSLog(@"anothershot: export: %@ %@", reader.error.localizedDescription, writer.error.localizedDescription);
        return 0;
    }
}

int32_t bs_editor_stills_begin(uint32_t width, uint32_t rate, BsSize *out) {
    BSEditor *editor = BSEditing;
    if (!editor.scene || !out || width < 2 || rate == 0) return 0;
    @autoreleasepool {
        AVMutableComposition *cut = [editor cutMovie];
        BSStills *stills = [[BSStills alloc] init];
        stills.reader = cut ? [AVAssetReader assetReaderWithAsset:cut error:nil] : nil;
        if (!stills.reader) return 0;
        AVVideoComposition *drawing = [editor drawingFor:cut scale:MIN(1, (double)width / editor.scene.canvas.width) rate:(int32_t)rate];
        stills.output = [AVAssetReaderVideoCompositionOutput
            assetReaderVideoCompositionOutputWithVideoTracks:[cut tracksWithMediaType:AVMediaTypeVideo]
                                               videoSettings:@{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)}];
        stills.output.videoComposition = drawing;
        stills.output.alwaysCopiesSampleData = NO;
        stills.size = drawing.renderSize;
        if (![stills.reader canAddOutput:stills.output]) return 0;
        [stills.reader addOutput:stills.output];
        if (![stills.reader startReading]) return 0;
        *out = (BsSize){.width = (uint32_t)stills.size.width, .height = (uint32_t)stills.size.height};
        editor.stills = stills;
        editor.window.cancelExport = NO;
        editor.window.waitsToExport = NO;
        return 1;
    }
}

int32_t bs_editor_stills_next(uint8_t *rgba, size_t len) {
    BSEditor *editor = BSEditing;
    BSStills *stills = editor.stills;
    const size_t width = (size_t)stills.size.width, height = (size_t)stills.size.height;
    if (!stills || !rgba || len != width * height * 4) return -1;
    @autoreleasepool {
        while (editor.window && [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:nil inMode:NSDefaultRunLoopMode dequeue:NO]) BSPump(NSDate.distantPast);
        if (editor.window.cancelExport) return -2;
        CMSampleBufferRef sample = [stills.output copyNextSampleBuffer];
        if (!sample) return stills.reader.status == AVAssetReaderStatusCompleted ? 0 : -1;
        const double at = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample));
        CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
        const BOOL fits = pixels && CVPixelBufferGetWidth(pixels) == width && CVPixelBufferGetHeight(pixels) == height;
        if (fits) {
            CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
            const uint8_t *base = CVPixelBufferGetBaseAddress(pixels);
            const size_t stride = CVPixelBufferGetBytesPerRow(pixels);
            for (size_t y = 0; y < height; y++) {
                const uint8_t *row = base + y * stride;
                uint8_t *to = rgba + y * width * 4;
                for (size_t x = 0; x < width; x++) {
                    to[x * 4] = row[x * 4 + 2];
                    to[x * 4 + 1] = row[x * 4 + 1];
                    to[x * 4 + 2] = row[x * 4];
                    to[x * 4 + 3] = 255;
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
        }
        CFRelease(sample);
        [editor.window.gif showTitle:[NSString stringWithFormat:@"%.0f%%", at / editor.scene.length * 100] symbol:nil style:BSPillOn];
        return fits ? 1 : -1;
    }
}

void bs_editor_stills_end(void) {
    BSEditor *editor = BSEditing;
    [editor.stills.reader cancelReading];
    editor.stills = nil;
    [editor.window.gif showTitle:@"GIF" symbol:nil style:BSPillPlain];
    [editor.window.asked removeAllObjects];
}

void bs_editor_close(void) {
    @autoreleasepool {
        BSEditor *editor = BSEditing;
        if (!editor) return;
        [editor.listener.task cancel];
        [editor.player pause];
        if (editor.window.clockObserver) [editor.player removeTimeObserver:editor.window.clockObserver];
        [editor.player replaceCurrentItemWithPlayerItem:nil];
        const BOOL shown = editor.window != nil;
        [editor.window orderOut:nil];
        BSEditing = nil;
        if (shown) BSRestoreFrontApp();
    }
}
