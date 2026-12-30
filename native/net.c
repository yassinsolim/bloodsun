// ENet for the control stream, Opus for sound. Only one thread may use an ENet host.
#include <enet/enet.h>
#include <fcntl.h>
#include <opus/opus_multistream.h>
#include <stdint.h>
#include <string.h>

enum { EVENT_NONE = 0, EVENT_CONNECT = 1, EVENT_DISCONNECT = 2, EVENT_RECEIVE = 3 };

uint64_t bs_enet_open(uint32_t port) {
    if (enet_initialize() != 0) return 0;
    ENetAddress address;
    struct sockaddr_in any;
    memset(&any, 0, sizeof any);
    any.sin_family = AF_INET;
    any.sin_addr.s_addr = htonl(INADDR_ANY);
    if (enet_address_set_address(&address, (struct sockaddr *)&any, sizeof any) != 0) return 0;
    enet_address_set_port(&address, (enet_uint16)port);
    ENetHost *host = enet_host_create(AF_INET, &address, 8, 0, 0, 0);
    // Helper processes must not keep the port.
    if (host) fcntl(host->socket, F_SETFD, FD_CLOEXEC);
    return (uint64_t)(uintptr_t)host;
}

// Waits for one event. A received message is copied to `out`; one that doesn't fit is dropped.
int32_t bs_enet_wait(uint64_t host, uint32_t timeout_ms, uint8_t *out, size_t cap, uint32_t *len, uint64_t *peer,
                     uint32_t *connect_data) {
    ENetEvent event;
    *len = 0;
    int got = enet_host_service((ENetHost *)(uintptr_t)host, &event, timeout_ms);
    if (got < 0) return -1;
    if (got == 0) return EVENT_NONE;
    *peer = (uint64_t)(uintptr_t)event.peer;
    *connect_data = event.data;
    switch (event.type) {
        case ENET_EVENT_TYPE_CONNECT:
            enet_peer_timeout(event.peer, 0, 10000, 10000);
            return EVENT_CONNECT;
        case ENET_EVENT_TYPE_DISCONNECT:
            return EVENT_DISCONNECT;
        case ENET_EVENT_TYPE_RECEIVE: {
            int fits = event.packet->dataLength <= cap;
            if (fits) {
                memcpy(out, event.packet->data, event.packet->dataLength);
                *len = (uint32_t)event.packet->dataLength;
            }
            enet_packet_destroy(event.packet);
            return fits ? EVENT_RECEIVE : EVENT_NONE;
        }
        default:
            return EVENT_NONE;
    }
}

int32_t bs_enet_send(uint64_t host, uint64_t peer, const uint8_t *data, size_t len) {
    ENetPacket *packet = enet_packet_create(data, len, ENET_PACKET_FLAG_RELIABLE);
    if (!packet) return -1;
    if (enet_peer_send((ENetPeer *)(uintptr_t)peer, 0, packet) != 0) {
        enet_packet_destroy(packet);
        return -1;
    }
    enet_host_flush((ENetHost *)(uintptr_t)host);
    return 0;
}

void bs_enet_drop(uint64_t peer) {
    enet_peer_disconnect_now((ENetPeer *)(uintptr_t)peer, 0);
}

void bs_enet_close(uint64_t host) {
    enet_host_destroy((ENetHost *)(uintptr_t)host);
}

uint64_t bs_opus_new(uint32_t channels, uint32_t streams, uint32_t coupled, const uint8_t *mapping, size_t mapping_len,
                     uint32_t bitrate) {
    if (mapping_len < channels) return 0;
    int err = 0;
    OpusMSEncoder *enc = opus_multistream_encoder_create(48000, (int)channels, (int)streams, (int)coupled, mapping,
                                                         OPUS_APPLICATION_RESTRICTED_LOWDELAY, &err);
    if (!enc || err != OPUS_OK) return 0;
    opus_multistream_encoder_ctl(enc, OPUS_SET_BITRATE((opus_int32)bitrate));
    // Error correction needs four packets of equal size, so the bitrate has to be constant.
    opus_multistream_encoder_ctl(enc, OPUS_SET_VBR(0));
    return (uint64_t)(uintptr_t)enc;
}

int32_t bs_opus_encode(uint64_t enc, const float *pcm, size_t samples, uint32_t frames, uint8_t *out, size_t cap) {
    if (samples < frames) return -1;
    return opus_multistream_encode_float((OpusMSEncoder *)(uintptr_t)enc, pcm, (int)frames, out, (opus_int32)cap);
}

void bs_opus_free(uint64_t enc) {
    opus_multistream_encoder_destroy((OpusMSEncoder *)(uintptr_t)enc);
}
