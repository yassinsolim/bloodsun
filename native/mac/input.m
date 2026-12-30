// Mouse and keyboard events. Only the control thread calls these, so plain statics are enough.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <math.h>
#include <stdint.h>

enum { LEFT = 1, MIDDLE = 2, RIGHT = 3, SIDE_BACK = 4, SIDE_FORWARD = 5, KEYS = 128 };

static CGEventSourceRef source;
static CGEventFlags modifiers;
static uint32_t buttonsDown;
static BOOL keysDown[KEYS];  // by Mac key code
static CGPoint clickPoint;
static double clickTime;
static int64_t clickCount;
static int32_t clickButton;

static CGEventSourceRef eventSource(void) {
    if (!source) {
        source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        // By default macOS ignores the real mouse for a moment after each of our events.
        CGEventSourceSetLocalEventsSuppressionInterval(source, 0);
    }
    return source;
}

static CGPoint cursor(void) {
    CGEventRef event = CGEventCreate(NULL);
    CGPoint at = CGEventGetLocation(event);
    CFRelease(event);
    return at;
}

static CGPoint clampToScreens(CGPoint to) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(to, 16, displays, &count) == kCGErrorSuccess && count > 0) return to;
    CGPoint from = cursor();
    if (CGGetDisplaysWithPoint(from, 16, displays, &count) != kCGErrorSuccess || count == 0) displays[0] = CGMainDisplayID();
    CGRect r = CGDisplayBounds(displays[0]);
    return CGPointMake(fmin(fmax(to.x, CGRectGetMinX(r)), CGRectGetMaxX(r) - 1),
                       fmin(fmax(to.y, CGRectGetMinY(r)), CGRectGetMaxY(r) - 1));
}

static CGMouseButton cgButton(int32_t button) {
    switch (button) {
        case LEFT: return kCGMouseButtonLeft;
        case RIGHT: return kCGMouseButtonRight;
        case MIDDLE: return kCGMouseButtonCenter;
        default: return (CGMouseButton)(button - 1);  // 3 is back, 4 is forward
    }
}

static void moveTo(CGPoint to, double dx, double dy) {
    CGEventType type = kCGEventMouseMoved;
    CGMouseButton button = kCGMouseButtonLeft;
    if (buttonsDown & (1u << LEFT)) {
        type = kCGEventLeftMouseDragged;
    } else if (buttonsDown & (1u << RIGHT)) {
        type = kCGEventRightMouseDragged;
        button = kCGMouseButtonRight;
    } else if (buttonsDown) {
        type = kCGEventOtherMouseDragged;
        button = kCGMouseButtonCenter;
    }
    CGEventRef event = CGEventCreateMouseEvent(eventSource(), type, clampToScreens(to), button);
    if (!event) return;
    // Games read the movement, not the position.
    CGEventSetDoubleValueField(event, kCGMouseEventDeltaX, dx);
    CGEventSetDoubleValueField(event, kCGMouseEventDeltaY, dy);
    CGEventSetFlags(event, modifiers);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

void bs_mouse_move(int32_t dx, int32_t dy) {
    CGPoint at = cursor();
    moveTo(CGPointMake(at.x + dx, at.y + dy), dx, dy);
}

// `x` and `y` are positions in the client's `width` x `height` picture. The screen sits centred in
// it with bars where the shapes differ.
void bs_mouse_place(int32_t x, int32_t y, int32_t width, int32_t height) {
    if (width <= 0 || height <= 0) return;
    CGRect screen = CGDisplayBounds(CGMainDisplayID());
    double scale = fmin(width / screen.size.width, height / screen.size.height);
    double left = (width - screen.size.width * scale) / 2, top = (height - screen.size.height * scale) / 2;
    CGPoint to = CGPointMake(screen.origin.x + fmin(fmax((x - left) / scale, 0), screen.size.width - 1),
                             screen.origin.y + fmin(fmax((y - top) / scale, 0), screen.size.height - 1));
    CGPoint from = cursor();
    moveTo(to, to.x - from.x, to.y - from.y);
}

void bs_mouse_button(int32_t button, int32_t down) {
    if (button < LEFT || button > SIDE_FORWARD) return;
    CGPoint at = cursor();
    if (down) {
        double now = NSProcessInfo.processInfo.systemUptime;
        BOOL again = button == clickButton && now - clickTime < NSEvent.doubleClickInterval &&
                     hypot(at.x - clickPoint.x, at.y - clickPoint.y) < 5;
        clickCount = again ? clickCount + 1 : 1;
        clickButton = button;
        clickPoint = at;
        clickTime = now;
        buttonsDown |= 1u << button;
    } else {
        buttonsDown &= ~(1u << button);
    }
    CGEventType type = button == LEFT    ? (down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp)
                       : button == RIGHT ? (down ? kCGEventRightMouseDown : kCGEventRightMouseUp)
                                         : (down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp);
    CGEventRef event = CGEventCreateMouseEvent(eventSource(), type, at, cgButton(button));
    if (!event) return;
    CGEventSetIntegerValueField(event, kCGMouseEventClickState, button == clickButton ? clickCount : 1);
    CGEventSetFlags(event, modifiers);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

// 120 is one notch of a wheel.
void bs_mouse_scroll(int32_t vertical, int32_t horizontal) {
    const double pixelsPerNotch = 40;
    CGEventRef event = CGEventCreateScrollWheelEvent2(eventSource(), kCGScrollEventUnitPixel, 2,
                                                      (int32_t)lround(vertical * pixelsPerNotch / 120),
                                                      (int32_t)lround(-horizontal * pixelsPerNotch / 120), 0);
    if (!event) return;
    CGEventSetFlags(event, modifiers);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

static CGEventFlags flagFor(int32_t code) {
    switch (code) {
        case 0x38: return kCGEventFlagMaskShift | NX_DEVICELSHIFTKEYMASK;
        case 0x3C: return kCGEventFlagMaskShift | NX_DEVICERSHIFTKEYMASK;
        case 0x3B: return kCGEventFlagMaskControl | NX_DEVICELCTLKEYMASK;
        case 0x3E: return kCGEventFlagMaskControl | NX_DEVICERCTLKEYMASK;
        case 0x3A: return kCGEventFlagMaskAlternate | NX_DEVICELALTKEYMASK;
        case 0x3D: return kCGEventFlagMaskAlternate | NX_DEVICERALTKEYMASK;
        case 0x37: return kCGEventFlagMaskCommand | NX_DEVICELCMDKEYMASK;
        case 0x36: return kCGEventFlagMaskCommand | NX_DEVICERCMDKEYMASK;
        default: return 0;
    }
}

void bs_key(int32_t code, int32_t down) {
    if (code < 0 || code >= KEYS) return;
    keysDown[code] = down != 0;
    CGEventFlags flag = flagFor(code);
    if (flag) {
        static const CGEventFlags device[4] = {
            NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK, NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK,
            NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK, NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK};
        static const CGEventFlags general[4] = {kCGEventFlagMaskShift, kCGEventFlagMaskControl,
                                                kCGEventFlagMaskAlternate, kCGEventFlagMaskCommand};
        modifiers = down ? modifiers | flag : modifiers & ~flag;
        // Letting go of one Shift must not release the other.
        for (int i = 0; i < 4; i++) {
            if (modifiers & device[i]) modifiers |= general[i];
        }
    }
    CGEventRef event = CGEventCreateKeyboardEvent(eventSource(), (CGKeyCode)code, down != 0);
    if (!event) return;
    CGEventFlags extra = CGEventGetFlags(event) & (kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn);
    CGEventSetFlags(event, modifiers | extra);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

void bs_type_text(const uint8_t *text, size_t len) {
    @autoreleasepool {
        NSString *string = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (string.length == 0) return;
        UniChar units[64];
        NSUInteger count = MIN(string.length, (NSUInteger)64);
        [string getCharacters:units range:NSMakeRange(0, count)];
        for (int down = 1; down >= 0; down--) {
            CGEventRef event = CGEventCreateKeyboardEvent(eventSource(), 0, down);
            if (!event) return;
            CGEventSetFlags(event, 0);
            CGEventKeyboardSetUnicodeString(event, count, units);
            CGEventPost(kCGHIDEventTap, event);
            CFRelease(event);
        }
    }
}

// When a stream ends, nothing may stay pressed.
void bs_input_release(void) {
    for (int32_t button = LEFT; button <= SIDE_FORWARD; button++) {
        if (buttonsDown & (1u << button)) bs_mouse_button(button, 0);
    }
    for (int32_t code = 0; code < KEYS; code++) {
        if (keysDown[code]) bs_key(code, 0);
    }
    modifiers = 0;
}

int32_t bs_input_allowed(void) {
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge id)kAXTrustedCheckOptionPrompt : @YES});
}
