// libFuzzer entry point for moonlight-common-c's RtspParser.
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include "Rtsp.h"

// The Limelog macro in Platform.h reads ListenerCallbacks; RtspParser.c never
// calls Limelog, but define the symbol so any future path links.
#include "Limelight.h"
CONNECTION_LISTENER_CALLBACKS ListenerCallbacks;

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size == 0) return 0;
    RTSP_MESSAGE msg;
    memset(&msg, 0, sizeof(msg));
    // parseRtspMessage takes a mutable char* of the given length.
    char *buf = (char *)malloc(size);
    if (!buf) return 0;
    memcpy(buf, data, size);
    if (parseRtspMessage(&msg, buf, (int)size) == RTSP_ERROR_SUCCESS) {
        int outLen = 0;
        char *ser = serializeRtspMessage(&msg, &outLen);
        if (ser) free(ser);
        freeMessage(&msg);
    }
    free(buf);
    return 0;
}
