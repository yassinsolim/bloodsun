// A Moonlight client without a window. It uses Moonlight's own core library, saves the video and
// the sound, and logs when each frame arrived.
#include <Limelight.h>
#include <errno.h>
#include <opus/opus_multistream.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static FILE *video, *sound, *frames;
static OpusMSDecoder *decoder;
static int channels, samplesPerFrame;
static atomic_int ended, endCode, soundPackets;
static int lossPercent;
static atomic_int lost;

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// The core library's own calls land here, which lets us lose some of the video.
ssize_t recvfrom(int fd, void *buffer, size_t size, int flags, struct sockaddr *from, socklen_t *fromLen) {
    for (;;) {
        struct iovec part = {.iov_base = buffer, .iov_len = size};
        struct msghdr message = {.msg_name = from, .msg_namelen = fromLen ? *fromLen : 0, .msg_iov = &part, .msg_iovlen = 1};
        ssize_t got = recvmsg(fd, &message, flags);
        if (fromLen) *fromLen = message.msg_namelen;
        if (got > 1000 && lossPercent > 0 && (int)arc4random_uniform(100) < lossPercent) {
            lost++;
            continue;
        }
        return got;
    }
}
ssize_t recv(int fd, void *buffer, size_t size, int flags) { return recvfrom(fd, buffer, size, flags, NULL, NULL); }

static int videoSetup(int format, int width, int height, int fps, void *context, int flags) {
    printf("video format=0x%x size=%dx%d fps=%d\n", format, width, height, fps);
    return 0;
}
static int submit(PDECODE_UNIT unit) {
    for (PLENTRY e = unit->bufferList; e; e = e->next) fwrite(e->data, 1, (size_t)e->length, video);
    fprintf(frames, "%d,%d,%d,%llu,%u,%llu\n", unit->frameNumber, unit->frameType == FRAME_TYPE_IDR, unit->fullLength,
            now(), unit->frameHostProcessingLatency, unit->enqueueTimeUs - unit->receiveTimeUs);
    return DR_OK;
}
static int soundSetup(int config, const POPUS_MULTISTREAM_CONFIGURATION opus, void *context, int flags) {
    int err;
    channels = opus->channelCount;
    samplesPerFrame = opus->samplesPerFrame;
    decoder = opus_multistream_decoder_create(opus->sampleRate, channels, opus->streams, opus->coupledStreams, opus->mapping, &err);
    printf("sound channels=%d streams=%d coupled=%d samples=%d\n", channels, opus->streams, opus->coupledStreams, samplesPerFrame);
    return err;
}
static void play(char *data, int length) {
    static short pcm[8 * 480];
    int got = opus_multistream_decode(decoder, (unsigned char *)data, length, pcm, samplesPerFrame, 0);
    if (got <= 0) return;
    if (data) soundPackets++;
    fwrite(pcm, sizeof(short) * (size_t)channels, (size_t)got, sound);
}
static void terminated(int code) {
    endCode = code;
    ended = 1;
}
static void failed(int stage, int code) { printf("failed stage=\"%s\" code=%d\n", LiGetStageName(stage), code); }
static void logLine(const char *format, ...) {
    if (!getenv("VERBOSE")) return;
    va_list args;
    va_start(args, format);
    vprintf(format, args);
    va_end(args);
}

// client ADDRESS URL CODECS KEY KEYID WIDTH HEIGHT FPS KBPS SECONDS FOLDER, and options from the environment
int main(int argc, char **argv) {
    if (argc != 12) return 2;
    setvbuf(stdout, NULL, _IOLBF, 0);
    char path[1024];
    snprintf(path, sizeof path, "%s/video.bin", argv[11]);
    video = fopen(path, "wb");
    snprintf(path, sizeof path, "%s/sound.pcm", argv[11]);
    sound = fopen(path, "wb");
    snprintf(path, sizeof path, "%s/frames.csv", argv[11]);
    frames = fopen(path, "w");

    SERVER_INFORMATION server;
    LiInitializeServerInformation(&server);
    server.address = argv[1];
    server.serverInfoAppVersion = "7.1.431.-1";
    server.serverInfoGfeVersion = "3.23.0.74";
    server.rtspSessionUrl = argv[2];
    server.serverCodecModeSupport = atoi(argv[3]);

    STREAM_CONFIGURATION config;
    LiInitializeStreamConfiguration(&config);
    for (int i = 0; i < 16; i++) {
        unsigned byte;
        sscanf(argv[4] + 2 * i, "%2x", &byte);
        config.remoteInputAesKey[i] = (char)byte;
    }
    uint32_t keyId = htonl((uint32_t)atoi(argv[5]));
    memcpy(config.remoteInputAesIv, &keyId, 4);
    config.width = atoi(argv[6]);
    config.height = atoi(argv[7]);
    config.fps = atoi(argv[8]);
    config.bitrate = atoi(argv[9]);
    config.packetSize = 1392;
    config.streamingRemotely = STREAM_CFG_LOCAL;
    config.audioConfiguration = getenv("SURROUND") ? AUDIO_CONFIGURATION_51_SURROUND : AUDIO_CONFIGURATION_STEREO;
    config.supportedVideoFormats = getenv("H264") ? VIDEO_FORMAT_H264 : VIDEO_FORMAT_H264 | VIDEO_FORMAT_H265;
    config.encryptionFlags = getenv("PLAIN") ? ENCFLG_NONE : ENCFLG_ALL;
    config.colorSpace = COLORSPACE_REC_709;
    if (getenv("LOSS")) lossPercent = atoi(getenv("LOSS"));

    CONNECTION_LISTENER_CALLBACKS listener;
    LiInitializeConnectionCallbacks(&listener);
    listener.connectionTerminated = terminated;
    listener.stageFailed = failed;
    LiSetLoggingCallback(logLine);
    DECODER_RENDERER_CALLBACKS renderer;
    LiInitializeVideoCallbacks(&renderer);
    renderer.setup = videoSetup;
    renderer.submitDecodeUnit = submit;
    renderer.capabilities = CAPABILITY_DIRECT_SUBMIT;
    AUDIO_RENDERER_CALLBACKS player;
    LiInitializeAudioCallbacks(&player);
    player.init = soundSetup;
    player.decodeAndPlaySample = play;

    uint64_t start = now();
    int err = LiStartConnection(&server, &config, &listener, &renderer, &player, NULL, 0, NULL, 0);
    if (err != 0) {
        printf("connection failed: %d\n", err);
        return 1;
    }
    printf("connected in %llu ms\n", (now() - start) / 1000000);
    int seconds = atoi(argv[10]);
    for (int i = 0; i < seconds * 20 && !ended; i++) {
        usleep(50000);
        if (getenv("PLACE") && i == 60) LiSendMousePositionEvent(config.width * 3 / 4, config.height / 4, config.width, config.height);
        if (getenv("HOLD") && i == 20) LiSendKeyboardEvent((short)0x807C, KEY_ACTION_DOWN, 0);  // F13, never let go
        if (getenv("INPUT") && i == 20) {
            // Moves the mouse a little and back, and presses F13, which does nothing.
            LiSendMouseMoveEvent(40, 0);
            usleep(200000);
            LiSendMouseMoveEvent(-40, 0);
            LiSendKeyboardEvent((short)0x807C, KEY_ACTION_DOWN, 0);
            LiSendKeyboardEvent((short)0x807C, KEY_ACTION_UP, 0);
        }
    }
    RTP_VIDEO_STATS stats;
    LiGetRTPVideoStats(&stats);
    uint32_t rtt = 0, variance = 0;
    LiGetEstimatedRttInfo(&rtt, &variance);
    printf("packets=%u parity=%u lost=%d invalid=%u sound=%d rtt=%u ended=%d code=%d\n",
           stats.packetCountVideo, stats.packetCountFec, lost, stats.packetCountInvalid, soundPackets, rtt, ended, endCode);
    if (getenv("VANISH")) _exit(0);  // as if the network had gone away
    LiStopConnection();
    fclose(video);
    fclose(sound);
    fclose(frames);
    return 0;
}
