// A small bar in the corner of the screen that shows the time in milliseconds as black and white
// cells. Reading it back from the video gives the delay from drawing to arrival. A height over 16
// fills the rest with noise, to make the encoder work.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <time.h>

enum { CELLS = 26, CELL = 8 };

@interface Bar : NSView
@end
@implementation Bar {
    CADisplayLink *_link;
}
- (void)viewDidMoveToWindow {
    _link = [self displayLinkWithTarget:self selector:@selector(tick)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)tick { self.needsDisplay = YES; }
- (void)drawRect:(NSRect)rect {
    // A white cell, a black cell, then 24 bits.
    uint32_t ms = (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000) & 0xFFFFFF;
    uint32_t bits = (1u << 25) | ms;
    for (int i = 0; i < CELLS; i++) {
        [(bits >> (CELLS - 1 - i)) & 1 ? NSColor.whiteColor : NSColor.blackColor setFill];
        NSRectFill(NSMakeRect(i * CELL, 0, CELL, 16));
    }
    // Noise, which no encoder can shrink much.
    for (int y = 16; y < self.bounds.size.height; y += 4) {
        for (int x = 0; x < self.bounds.size.width; x += 4) {
            [[NSColor colorWithWhite:(arc4random() & 255) / 255.0 alpha:1] setFill];
            NSRectFill(NSMakeRect(x, y, 4, 4));
        }
    }
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        NSScreen *screen = NSScreen.screens.firstObject;
        NSRect frame = NSMakeRect(0, 0, CELLS * CELL, argc > 2 ? atoi(argv[2]) : 16);
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
                                                    styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        panel.level = NSScreenSaverWindowLevel;
        panel.ignoresMouseEvents = YES;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        panel.contentView = [[Bar alloc] initWithFrame:frame];
        [panel orderFrontRegardless];
        // Stay in the corner when a stream gives the desktop another shape.
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(NSNotification *note) { [panel setFrameOrigin:NSZeroPoint]; }];
        printf("%g %g\n", screen.frame.size.width, screen.frame.size.height);
        fflush(stdout);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (argc > 1 ? atoi(argv[1]) : 10) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
          [app terminate:nil];
        });
        [app run];
    }
}
