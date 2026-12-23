// libFuzzer entry point for moonlight-common-c's audio depacketizer
// (RtpAudioQueue): FEC reassembly and reordering of the RTP audio stream.
//
// Mirrors AudioStream.c's receive loop: take a datagram, byte-swap the RTP
// header, hand it to RtpaAddPacket, then drain any packets the queue makes
// ready. RtpaAddPacket copies packet bytes into its own storage, so the
// caller's buffer stays owned here.
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include "Limelight-internal.h"

extern int AudioPacketDuration;

static RTP_AUDIO_QUEUE q;
static bool inited = false;

int LLVMFuzzerInitialize(int *argc, char ***argv) {
    (void)argc; (void)argv;
    AudioPacketDuration = 5;
    return 0;
}

// A minimal QUEUED_AUDIO_PACKET-shaped header so RtpaGetQueuedPacket has room
// to prepend one, matching AudioStream.c's customHeaderLength.
typedef struct { uint8_t opaque[16]; } FUZZ_AUDIO_HEADER;

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < sizeof(RTP_PACKET) || size > 2048) return 0;

    if (!inited) {
        RtpaInitializeQueue(&q);
        inited = true;
    }

    uint8_t *pkt = (uint8_t *)malloc(size);
    if (!pkt) return 0;
    memcpy(pkt, data, size);

    PRTP_PACKET rtp = (PRTP_PACKET)pkt;
    rtp->sequenceNumber = ntohs(rtp->sequenceNumber);
    rtp->timestamp = ntohl(rtp->timestamp);
    rtp->ssrc = ntohl(rtp->ssrc);

    int status = RtpaAddPacket(&q, rtp, (uint16_t)size);
    free(pkt);

    if (RTPQ_PACKET_READY(status) || RTPQ_HANDLE_NOW(status)) {
        uint16_t length;
        PRTP_PACKET out;
        int guard = 0;
        while (guard++ < 64 &&
               (out = RtpaGetQueuedPacket(&q, sizeof(FUZZ_AUDIO_HEADER), &length)) != NULL) {
            free(out);
        }
    }

    // Periodically reset so the queue does not accrete unbounded state across
    // millions of unrelated inputs; the reset path is itself worth exercising.
    static int counter = 0;
    if (++counter >= 4096) {
        RtpaCleanupQueue(&q);
        RtpaInitializeQueue(&q);
        counter = 0;
    }
    return 0;
}
