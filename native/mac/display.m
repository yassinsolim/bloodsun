// A screen in the client's shape. macOS has no public way to add one, so this uses the private
// classes that virtual display apps such as DeskPad use. They're looked up by name: if a new macOS
// drops them, streaming goes on with the Mac's own screen.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic, strong) NSArray *modes;
@property(nonatomic) uint32_t hiDPI;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic) uint32_t vendorID, productID, serialNum, maxPixelsWide, maxPixelsHigh;
@property(nonatomic, strong) NSString *name;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(nonatomic, strong) dispatch_queue_t queue;
@end
@interface CGVirtualDisplay : NSObject
@property(nonatomic, readonly) uint32_t displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

enum { MAX_SCREENS = 16, WAIT_MS = 3000 };

// The screen exists for as long as this object does.
static CGVirtualDisplay *held;

static uint32_t screens(CGDirectDisplayID *ids) {
    uint32_t count = 0;
    return CGGetOnlineDisplayList(MAX_SCREENS, ids, &count) == kCGErrorSuccess ? count : 0;
}

static BOOL waitFor(BOOL (^ready)(void)) {
    for (int waited = 0; waited < WAIT_MS; waited += 10) {
        if (ready()) return YES;
        usleep(10000);
    }
    return NO;
}

static CGVirtualDisplay *create(uint32_t width, uint32_t height, uint32_t scale, uint32_t fps) {
    CGVirtualDisplayDescriptor *d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    CGVirtualDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    CGVirtualDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:width
                                                                                            height:height
                                                                                       refreshRate:fps];
    if (!d || !settings || !mode) return nil;
    uint32_t wide = width * scale, high = height * scale;
    d.name = @"Blood Sun";
    // macOS remembers what someone chooses in System Settings by these numbers, so each size keeps its own.
    d.vendorID = 0x4253;
    d.productID = (wide * 31 + high) & 0xFFFF;
    d.serialNum = wide << 16 | high;
    d.maxPixelsWide = wide;
    d.maxPixelsHigh = high;
    d.sizeInMillimeters = CGSizeMake(width * 25.4 / 110, height * 25.4 / 110);
    d.redPrimary = CGPointMake(0.64, 0.33);
    d.greenPrimary = CGPointMake(0.30, 0.60);
    d.bluePrimary = CGPointMake(0.15, 0.06);
    d.whitePoint = CGPointMake(0.3127, 0.3290);
    d.queue = dispatch_queue_create("bloodsun.display", NULL);
    CGVirtualDisplay *display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
    settings.hiDPI = scale > 1;
    settings.modes = @[ mode ];
    return [display applySettings:settings] ? display : nil;
}

// Makes the other screens mirror `main`, which moves the desktop onto it.
static BOOL mirrorOnto(CGDirectDisplayID main) {
    CGDirectDisplayID ids[MAX_SCREENS];
    uint32_t count = screens(ids);
    CGDisplayConfigRef change;
    if (CGBeginDisplayConfiguration(&change) != kCGErrorSuccess) return NO;
    for (uint32_t i = 0; i < count; i++) {
        if (ids[i] != main && CGConfigureDisplayMirrorOfDisplay(change, ids[i], main) != kCGErrorSuccess) {
            CGCancelDisplayConfiguration(change);
            return NO;
        }
    }
    // For this process only: macOS puts everything back when it ends, however it ends.
    return CGCompleteDisplayConfiguration(change, kCGConfigureForAppOnly) == kCGErrorSuccess;
}

// Adds a screen of `width` by `height` points and moves the desktop onto it. Returns its number, or
// 0 when macOS won't. A process that has rearranged the screens no longer sees them change, so this
// has to run in a process of its own.
uint32_t bs_display_hold(uint32_t width, uint32_t height, uint32_t scale, uint32_t fps) {
    @autoreleasepool {
        held = create(width, height, scale, fps);
        CGDirectDisplayID id = held.displayID;
        if (id == 0) return 0;
        BOOL online = waitFor(^BOOL {
          CGDirectDisplayID ids[MAX_SCREENS];
          uint32_t count = screens(ids);
          for (uint32_t i = 0; i < count; i++) {
              if (ids[i] == id) return YES;
          }
          return NO;
        });
        return online && mirrorOnto(id) && waitFor(^BOOL { return CGMainDisplayID() == id; }) ? id : 0;
    }
}
