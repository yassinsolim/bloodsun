// Screen and system sound through ScreenCaptureKit, video through VideoToolbox's hardware encoder.
// Capture callbacks fill two bounded queues; the streaming threads wait on them.
#import <AppKit/AppKit.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include <dns_sd.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>

enum { MAX_FRAMES = 16, MAX_ENCODING = 3, SPEEDUP = 2, AUDIO_SECONDS = 1, SAMPLE_RATE = 48000, IDLE_MS = 50 };
enum { FLAG_KEYFRAME = 1 };

@interface FSFrame : NSObject
@property(nonatomic) NSMutableData *data;
@property(nonatomic) BOOL keyframe;
@property(nonatomic) uint64_t capturedNs;
@end
@implementation FSFrame
@end

@interface FSCapture : NSObject <SCStreamOutput, SCStreamDelegate>
@end

@implementation FSCapture {
    SCStream *_stream;
    VTCompressionSessionRef _encoder;
    dispatch_queue_t _videoQueue, _audioQueue;
    dispatch_source_t _idleTimer;
    CVPixelBufferRef _lastImage;
    uint64_t _lastSubmitNs;
    int64_t _nextPts;
    int _fps;
    atomic_int _encoding;
    BOOL _wantKeyframe;  // only touched on _videoQueue

    pthread_mutex_t _lock;
    pthread_cond_t _frameReady, _audioReady;
    NSMutableArray<FSFrame *> *_frames;
    float *_audio;  // interleaved stereo ring
    size_t _audioRead, _audioCount, _audioCap;
    BOOL _stopped, _failed, _skipToKeyframe;
}

static uint64_t nowNs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static BOOL waitUntil(pthread_cond_t *cond, pthread_mutex_t *lock, uint64_t deadline) {
    uint64_t now = nowNs();
    if (now >= deadline) return NO;
    struct timespec rel = {.tv_sec = (deadline - now) / 1000000000ull, .tv_nsec = (deadline - now) % 1000000000ull};
    pthread_cond_timedwait_relative_np(cond, lock, &rel);
    return YES;
}

- (instancetype)init {
    self = [super init];
    pthread_mutex_init(&_lock, NULL);
    pthread_cond_init(&_frameReady, NULL);
    pthread_cond_init(&_audioReady, NULL);
    _frames = [NSMutableArray array];
    _audioCap = AUDIO_SECONDS * SAMPLE_RATE * 2;
    _audio = calloc(_audioCap, sizeof(float));
    dispatch_queue_attr_t attr =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    _videoQueue = dispatch_queue_create("bloodsun.video", attr);
    _audioQueue = dispatch_queue_create("bloodsun.audio", attr);
    return self;
}

- (void)dealloc {
    if (_lastImage) CVPixelBufferRelease(_lastImage);
    if (_encoder) CFRelease(_encoder);
    free(_audio);
    pthread_cond_destroy(&_frameReady);
    pthread_cond_destroy(&_audioReady);
    pthread_mutex_destroy(&_lock);
}

static void appendParameterSets(CMFormatDescriptionRef format, BOOL hevc, NSMutableData *out) {
    static const uint8_t startCode[4] = {0, 0, 0, 1};
    size_t count = 0;
    if (hevc) {
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, 0, NULL, NULL, &count, NULL);
    } else {
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, NULL, NULL, &count, NULL);
    }
    for (size_t i = 0; i < count; i++) {
        const uint8_t *bytes = NULL;
        size_t size = 0;
        OSStatus err = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &bytes, &size, NULL, NULL)
                            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &bytes, &size, NULL, NULL);
        if (err != noErr) continue;
        [out appendBytes:startCode length:4];
        [out appendBytes:bytes length:size];
    }
}

// VideoToolbox writes each NAL unit after its length. Moonlight wants Annex B start codes.
static BOOL appendAnnexB(CMSampleBufferRef sample, NSMutableData *out) {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    if (!block) return NO;
    size_t total = CMBlockBufferGetDataLength(block), start = out.length;
    out.length = start + total;
    uint8_t *bytes = (uint8_t *)out.mutableBytes + start;
    if (CMBlockBufferCopyDataBytes(block, 0, total, bytes) != kCMBlockBufferNoErr) return NO;
    for (size_t at = 0; at + 4 <= total;) {
        uint32_t size = ((uint32_t)bytes[at] << 24) | (bytes[at + 1] << 16) | (bytes[at + 2] << 8) | bytes[at + 3];
        if (size > total - at - 4) return NO;
        bytes[at] = bytes[at + 1] = bytes[at + 2] = 0;
        bytes[at + 3] = 1;
        at += 4 + (size_t)size;
    }
    return YES;
}

static void encoded(void *refcon, void *frameRefcon, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    FSCapture *self = (__bridge FSCapture *)refcon;
    uint64_t captured = (uint64_t)(uintptr_t)frameRefcon;
    atomic_fetch_sub(&self->_encoding, 1);
    if (status != noErr || (flags & kVTEncodeInfo_FrameDropped) || !sample) return;

    BOOL keyframe = YES;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFBooleanRef notSync = CFDictionaryGetValue(CFArrayGetValueAtIndex(attachments, 0), kCMSampleAttachmentKey_NotSync);
        keyframe = !notSync || !CFBooleanGetValue(notSync);
    }
    NSMutableData *data = [NSMutableData dataWithCapacity:CMSampleBufferGetTotalSampleSize(sample) + 256];
    if (keyframe) {
        CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
        appendParameterSets(format, CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC, data);
    }
    if (!appendAnnexB(sample, data)) return;

    FSFrame *frame = [FSFrame new];
    frame.data = data;
    frame.keyframe = keyframe;
    frame.capturedNs = captured;
    pthread_mutex_lock(&self->_lock);
    if (self->_frames.count >= MAX_FRAMES) {
        [self->_frames removeAllObjects];
        self->_skipToKeyframe = YES;
    }
    // After a gap only a keyframe can be decoded.
    if (keyframe) self->_skipToKeyframe = NO;
    BOOL skipped = self->_skipToKeyframe;
    if (!skipped) [self->_frames addObject:frame];
    pthread_cond_signal(&self->_frameReady);
    pthread_mutex_unlock(&self->_lock);
    if (skipped) [self requestKeyframe];
}

static void setInt(VTCompressionSessionRef s, CFStringRef key, int64_t value) {
    VTSessionSetProperty(s, key, (__bridge CFNumberRef) @(value));
}

- (int)startEncoder:(BOOL)hevc width:(int)width height:(int)height kbps:(int)kbps bt709:(BOOL)bt709 {
    // Low-latency rate control sounds right, but on Apple silicon it picks a separate encoder for
    // video calls that takes about twice as long. The standard encoder sets its clock by the frame
    // rate it's told, so it's told twice the real one, and its time and bit rate run at double speed
    // to match. Sunshine's developers worked this out.
    NSDictionary *spec = @{(__bridge id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES};
    CMVideoCodecType codec = hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    OSStatus err = VTCompressionSessionCreate(NULL, width, height, codec, (__bridge CFDictionaryRef)spec, NULL, NULL,
                                              encoded, (__bridge void *)self, &_encoder);
    if (err != noErr) return -1;
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_ProfileLevel,
                         hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel);
    int64_t bitsPerSecond = (int64_t)kbps * 1000 * SPEEDUP;
    int declared = _fps * SPEEDUP;
    // H.264 level 5.2, the highest most decoders take, allows this many blocks a second.
    if (!hevc) declared = MIN(declared, MAX(2073600 / (((width + 15) / 16) * ((height + 15) / 16)), 1));
    setInt(_encoder, kVTCompressionPropertyKey_AverageBitRate, bitsPerSecond);
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_DataRateLimits,
                         (__bridge CFArrayRef) @[ @(bitsPerSecond * 3 / 2 / 8), @1 ]);
    setInt(_encoder, kVTCompressionPropertyKey_ExpectedFrameRate, declared);
    setInt(_encoder, kVTCompressionPropertyKey_MaxKeyFrameInterval, INT32_MAX);
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_ColorPrimaries,
                         bt709 ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_SMPTE_C);
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_YCbCrMatrix,
                         bt709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4);
    return VTCompressionSessionPrepareToEncodeFrames(_encoder) == noErr ? 0 : -1;
}

// Runs on _videoQueue.
- (void)submit:(CVPixelBufferRef)image {
    // When the encoder can't keep up, skip pictures instead of falling behind.
    if (!_encoder || atomic_load(&_encoding) >= MAX_ENCODING) return;
    NSDictionary *options = _wantKeyframe ? @{(__bridge id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
    uint64_t now = nowNs();
    OSStatus err = VTCompressionSessionEncodeFrame(_encoder, image, CMTimeMake(_nextPts++, _fps * SPEEDUP), kCMTimeInvalid,
                                                   (__bridge CFDictionaryRef)options, (void *)(uintptr_t)now, NULL);
    if (err == noErr) {
        atomic_fetch_add(&_encoding, 1);
        _wantKeyframe = NO;
    }
    _lastSubmitNs = now;
}

- (NSError *)startStream:(SCContentFilter *)filter config:(SCStreamConfiguration *)config {
    __block NSError *error = nil;
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
    if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_videoQueue error:&error]) return error;
    if (config.capturesAudio &&
        ![stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:_audioQueue error:&error]) {
        return error;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [stream startCaptureWithCompletionHandler:^(NSError *startError) {
        error = startError;
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (!error) _stream = stream;
    return error;
}

- (int)startDisplay:(CGDirectDisplayID)wanted
              width:(int)width
             height:(int)height
                fps:(int)fps
               kbps:(int)kbps
               hevc:(BOOL)hevc
                csc:(int)csc {
    _fps = MAX(fps, 1);
    _wantKeyframe = YES;
    BOOL fullRange = csc & 1, bt709 = (csc >> 1) != 0;

    __block SCShareableContent *content = nil;
    SCDisplay *display = nil;
    // A screen that was just added can take a moment to show up here.
    for (int attempt = 0; attempt < 20 && !display; attempt++) {
        if (attempt > 0) usleep(100000);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *error) {
            content = c;
            dispatch_semaphore_signal(done);
        }];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        for (SCDisplay *d in content.displays) {
            if (d.displayID == (wanted ? wanted : CGMainDisplayID())) display = d;
        }
        if (!wanted) break;
    }
    if (!display) display = content.displays.firstObject;
    if (!display) return -2;
    if ([self startEncoder:hevc width:width height:height kbps:kbps bt709:bt709] != 0) return -3;

    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.width = width;
    config.height = height;
    config.pixelFormat =
        fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    config.colorMatrix = bt709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4;
    config.captureResolution = SCCaptureResolutionBest;
    config.preservesAspectRatio = YES;
    config.showsCursor = YES;
    // Slightly shorter than a frame, so that jitter doesn't halve the frame rate.
    config.minimumFrameInterval = CMTimeMake(9, _fps * 10);
    config.queueDepth = 6;
    config.sampleRate = SAMPLE_RATE;
    config.channelCount = 2;

    // macOS now and then refuses to start sound. A picture without sound beats no picture.
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    NSError *error = nil;
    for (int attempt = 0; attempt < 4; attempt++) {
        config.capturesAudio = attempt < 3;
        error = [self startStream:filter config:config];
        if (!error) break;
        usleep(200000);
    }
    if (error) {
        NSLog(@"screen capture didn't start: %@", error.localizedDescription);
        return -4;
    }
    if (!config.capturesAudio) NSLog(@"streaming without sound, because macOS didn't let us capture it");

    // ScreenCaptureKit is silent while nothing changes. Sending the last image again sharpens it
    // and answers keyframe requests.
    __weak FSCapture *weak = self;
    _idleTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _videoQueue);
    dispatch_source_set_timer(_idleTimer, DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC, NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_idleTimer, ^{
        FSCapture *me = weak;
        if (!me || !me->_lastImage) return;
        uint64_t idle = nowNs() - me->_lastSubmitNs;
        uint64_t limit = me->_wantKeyframe ? NSEC_PER_SEC / (uint64_t)me->_fps : IDLE_MS * NSEC_PER_MSEC;
        if (idle >= limit) [me submit:me->_lastImage];
    });
    dispatch_resume(_idleTimer);
    return 0;
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (!CMSampleBufferIsValid(sample)) return;
    if (type == SCStreamOutputTypeScreen) {
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
        if (!image) return;
        CVPixelBufferRetain(image);
        if (_lastImage) CVPixelBufferRelease(_lastImage);
        _lastImage = image;
        [self submit:image];
    } else if (type == SCStreamOutputTypeAudio) {
        [self storeAudio:sample];
    }
}

- (void)storeAudio:(CMSampleBufferRef)sample {
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    const AudioStreamBasicDescription *asbd =
        CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sample));
    if (!asbd || !(asbd->mFormatFlags & kAudioFormatFlagIsFloat) || asbd->mBitsPerChannel != 32 || frames <= 0) return;
    struct {
        AudioBufferList list;
        AudioBuffer second;
    } buffers;
    CMBlockBufferRef block = NULL;
    if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, NULL, &buffers.list, sizeof buffers, NULL, NULL,
                                                                kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                                                                &block) != noErr) {
        return;
    }
    BOOL planar = asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved;
    const float *left = buffers.list.mBuffers[0].mData;
    const float *right = planar && buffers.list.mNumberBuffers > 1 ? buffers.list.mBuffers[1].mData : left;
    size_t stride = planar ? 1 : asbd->mChannelsPerFrame;
    if (!planar && asbd->mChannelsPerFrame > 1) right = left + 1;

    pthread_mutex_lock(&_lock);
    for (CMItemCount i = 0; i < frames; i++) {
        if (_audioCount + 2 > _audioCap) {  // drop the oldest sound rather than fall behind
            _audioRead = (_audioRead + 2) % _audioCap;
            _audioCount -= 2;
        }
        size_t at = (_audioRead + _audioCount) % _audioCap;
        _audio[at] = left[(size_t)i * stride];
        _audio[at + 1] = right[(size_t)i * stride];
        _audioCount += 2;
    }
    pthread_cond_signal(&_audioReady);
    pthread_mutex_unlock(&_lock);
    CFRelease(block);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    if (stream != _stream) return;  // an attempt that never started
    NSLog(@"screen capture stopped: %@", error.localizedDescription);
    pthread_mutex_lock(&_lock);
    _failed = YES;
    pthread_cond_broadcast(&_frameReady);
    pthread_cond_broadcast(&_audioReady);
    pthread_mutex_unlock(&_lock);
}

- (void)requestKeyframe {
    dispatch_async(_videoQueue, ^{ self->_wantKeyframe = YES; });
}

// 1: a frame. 0: timed out. -1: capture ended. -2: the frame doesn't fit.
- (int)nextFrame:(uint8_t *)out cap:(size_t)cap len:(uint32_t *)len flags:(uint32_t *)flags at:(uint64_t *)at
         timeout:(uint32_t)ms {
    uint64_t deadline = nowNs() + ms * 1000000ull;
    pthread_mutex_lock(&_lock);
    while (_frames.count == 0 && !_stopped && !_failed && waitUntil(&_frameReady, &_lock, deadline)) {
    }
    FSFrame *frame = _frames.firstObject;
    if (frame) [_frames removeObjectAtIndex:0];
    BOOL ended = _stopped || _failed;
    pthread_mutex_unlock(&_lock);
    if (!frame) return ended ? -1 : 0;
    if (frame.data.length > cap) {
        [self requestKeyframe];
        return -2;
    }
    memcpy(out, frame.data.bytes, frame.data.length);
    *len = (uint32_t)frame.data.length;
    *flags = frame.keyframe ? FLAG_KEYFRAME : 0;
    *at = frame.capturedNs;
    return 1;
}

- (int)nextAudio:(float *)out samples:(size_t)samples timeout:(uint32_t)ms {
    uint64_t deadline = nowNs() + ms * 1000000ull;
    pthread_mutex_lock(&_lock);
    while (_audioCount < samples && !_stopped && !_failed && waitUntil(&_audioReady, &_lock, deadline)) {
    }
    int result = _stopped || _failed ? -1 : 0;
    if (_audioCount >= samples) {
        for (size_t i = 0; i < samples; i++) out[i] = _audio[(_audioRead + i) % _audioCap];
        _audioRead = (_audioRead + samples) % _audioCap;
        _audioCount -= samples;
        result = 1;
    }
    pthread_mutex_unlock(&_lock);
    return result;
}

- (void)stop {
    pthread_mutex_lock(&_lock);
    _stopped = YES;
    pthread_cond_broadcast(&_frameReady);
    pthread_cond_broadcast(&_audioReady);
    pthread_mutex_unlock(&_lock);
    if (_stream) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [_stream stopCaptureWithCompletionHandler:^(NSError *error) { dispatch_semaphore_signal(done); }];
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    }
    dispatch_sync(_videoQueue, ^{
        if (self->_idleTimer) dispatch_source_cancel(self->_idleTimer);
        if (self->_encoder) {
            VTCompressionSessionCompleteFrames(self->_encoder, kCMTimeInvalid);
            VTCompressionSessionInvalidate(self->_encoder);
            CFRelease(self->_encoder);
            self->_encoder = NULL;
        }
    });
}
@end

// Returns 0 and writes the reason to `err` when capture can't start.
uint64_t bs_capture_start(uint32_t display, uint32_t width, uint32_t height, uint32_t fps, uint32_t kbps, uint32_t hevc,
                          uint32_t csc, int32_t *err) {
    @autoreleasepool {
        FSCapture *capture = [FSCapture new];
        *err = [capture startDisplay:display
                               width:(int)width
                              height:(int)height
                                 fps:(int)fps
                                kbps:(int)kbps
                                hevc:hevc != 0
                                 csc:(int)csc];
        if (*err != 0) {
            [capture stop];
            return 0;
        }
        return (uint64_t)(uintptr_t)CFBridgingRetain(capture);
    }
}

int32_t bs_capture_frame(uint64_t capture, uint32_t timeout_ms, uint8_t *out, size_t cap, uint32_t *len, uint32_t *flags,
                         uint64_t *captured_ns) {
    @autoreleasepool {
        return [(__bridge FSCapture *)(void *)(uintptr_t)capture nextFrame:out
                                                                       cap:cap
                                                                       len:len
                                                                     flags:flags
                                                                        at:captured_ns
                                                                   timeout:timeout_ms];
    }
}

int32_t bs_capture_audio(uint64_t capture, uint32_t timeout_ms, float *out, size_t samples) {
    return [(__bridge FSCapture *)(void *)(uintptr_t)capture nextAudio:out samples:samples timeout:timeout_ms];
}

void bs_capture_keyframe(uint64_t capture) {
    [(__bridge FSCapture *)(void *)(uintptr_t)capture requestKeyframe];
}

// Wakes both waiting threads. Call it before they are joined, then `bs_capture_free` after.
void bs_capture_stop(uint64_t capture) {
    @autoreleasepool {
        [(__bridge FSCapture *)(void *)(uintptr_t)capture stop];
    }
}

void bs_capture_free(uint64_t capture) {
    CFRelease((CFTypeRef)(uintptr_t)capture);
}

uint64_t bs_clock_ns(void) { return nowNs(); }

int32_t bs_screen_allowed(void) {
    if (CGPreflightScreenCaptureAccess()) return 1;
    CGRequestScreenCaptureAccess();
    return 0;
}

// Keeps the display on while someone is watching.
static IOPMAssertionID displayAssertion = kIOPMNullAssertionID;

void bs_keep_awake(int32_t on) {
    if (on && displayAssertion == kIOPMNullAssertionID) {
        IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertionLevelOn,
                                    CFSTR("Blood Sun is streaming"), &displayAssertion);
        IOPMAssertionID activity = kIOPMNullAssertionID;
        IOPMAssertionDeclareUserActivity(CFSTR("Blood Sun is streaming"), kIOPMUserActiveLocal, &activity);
    } else if (!on && displayAssertion != kIOPMNullAssertionID) {
        IOPMAssertionRelease(displayAssertion);
        displayAssertion = kIOPMNullAssertionID;
    }
}

// Silences the speakers, while ScreenCaptureKit still hears everything. A tap alone only silences
// programs that start after it; with a device around it, macOS also silences the ones already
// running. Both have to be private: macOS removes those when this process ends, however it ends,
// but a shared tap would stay and keep the Mac silent.
static AudioObjectID tap = kAudioObjectUnknown, tapDevice = kAudioObjectUnknown;

int32_t bs_quiet(int32_t on) {
    @autoreleasepool {
        if (tapDevice != kAudioObjectUnknown) AudioHardwareDestroyAggregateDevice(tapDevice);
        if (tap != kAudioObjectUnknown) AudioHardwareDestroyProcessTap(tap);
        tapDevice = tap = kAudioObjectUnknown;
        if (!on) return 0;
        CATapDescription *all = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
        all.name = @"Blood Sun";
        all.privateTap = YES;
        all.muteBehavior = CATapMuted;
        if (AudioHardwareCreateProcessTap(all, &tap) != noErr) return -1;
        NSDictionary *device = @{
            @kAudioAggregateDeviceNameKey : @"Blood Sun",
            @kAudioAggregateDeviceUIDKey : NSUUID.UUID.UUIDString,
            @kAudioAggregateDeviceIsPrivateKey : @YES,
            @kAudioAggregateDeviceTapListKey : @[ @{@kAudioSubTapUIDKey : all.UUID.UUIDString} ],
        };
        if (AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)device, &tapDevice) == noErr) return 0;
        bs_quiet(0);
        return -1;
    }
}

// Lets Moonlight find this computer by itself.
int32_t bs_announce(const uint8_t *name, size_t len, uint32_t port) {
    static DNSServiceRef service;
    char label[64];
    if (len >= sizeof label) len = sizeof label - 1;
    memcpy(label, name, len);
    label[len] = 0;
    return DNSServiceRegister(&service, 0, 0, label, "_nvstream._tcp", NULL, NULL, htons((uint16_t)port), 0, NULL, NULL,
                              NULL);
}
