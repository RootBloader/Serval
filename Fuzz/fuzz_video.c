// libFuzzer entry point for moonlight-common-c's video path: RtpVideoQueue
// (FEC reassembly, reordering) feeding the VideoDepacketizer (NAL reassembly
// into decode units). One datagram in, exercised end to end.
//
// Mirrors VideoStream.c's receive loop: a single malloc holds the packet and,
// at a fixed offset past the max payload, the RTPV_QUEUE_ENTRY the queue reuses.
// On RTPF_RET_QUEUED the queue owns the buffer; otherwise the caller frees it.
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include "Limelight-internal.h"

extern STREAM_CONFIGURATION StreamConfig;
extern DECODER_RENDERER_CALLBACKS VideoCallbacks;
extern int NegotiatedVideoFormat;
extern int AppVersionQuad[4];
int fuzzSubmitDecodeUnit(PDECODE_UNIT decodeUnit);

#define FUZZ_PACKET_SIZE 1024

static RTP_VIDEO_QUEUE q;
static int decryptedSize;
static bool inited = false;

int LLVMFuzzerInitialize(int *argc, char ***argv) {
    (void)argc; (void)argv;
    StreamConfig.packetSize = FUZZ_PACKET_SIZE;
    StreamConfig.colorSpace = COLORSPACE_REC_709;
    NegotiatedVideoFormat = VIDEO_FORMAT_H264;
    AppVersionQuad[0] = 7; AppVersionQuad[1] = 1; AppVersionQuad[2] = 431; AppVersionQuad[3] = 0;
    VideoCallbacks.capabilities = CAPABILITY_DIRECT_SUBMIT;
    VideoCallbacks.submitDecodeUnit = fuzzSubmitDecodeUnit;
    decryptedSize = StreamConfig.packetSize + MAX_RTP_HEADER_SIZE;
    return 0;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < sizeof(RTP_PACKET)) return 0;
    if (size > (size_t)decryptedSize) size = decryptedSize;

    if (!inited) {
        initializeVideoDepacketizer(StreamConfig.packetSize);
        RtpvInitializeQueue(&q);
        inited = true;
    }

    int bufferSize = decryptedSize + sizeof(RTPV_QUEUE_ENTRY);
    char *buffer = (char *)malloc(bufferSize);
    if (!buffer) return 0;
    memcpy(buffer, data, size);

    PRTP_PACKET packet = (PRTP_PACKET)buffer;
    packet->sequenceNumber = ntohs(packet->sequenceNumber);
    packet->timestamp = ntohl(packet->timestamp);
    packet->ssrc = ntohl(packet->ssrc);

    int status = RtpvAddPacket(&q, packet, (int)size, (PRTPV_QUEUE_ENTRY)&buffer[decryptedSize]);
    if (status != RTPF_RET_QUEUED) {
        // The queue did not take the buffer; we own it.
        free(buffer);
    }

    // Bound accreted state across unrelated inputs and exercise the reset paths.
    static int counter = 0;
    if (++counter >= 4096) {
        stopVideoDepacketizer();
        RtpvCleanupQueue(&q);
        destroyVideoDepacketizer();
        initializeVideoDepacketizer(StreamConfig.packetSize);
        RtpvInitializeQueue(&q);
        counter = 0;
    }
    return 0;
}
