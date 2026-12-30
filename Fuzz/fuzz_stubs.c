// Globals and callback stubs the parsers reference but that live in the parts
// of moonlight-common-c a fuzz harness deliberately does not link (ControlStream,
// Connection, Misc). Kept minimal: enough to satisfy the linker and let the
// parser under test run against hostile input. Shared by the video and audio
// harnesses.
#include "Limelight-internal.h"

// Connection.c globals the depacketizer and queues read.
STREAM_CONFIGURATION StreamConfig;
CONNECTION_LISTENER_CALLBACKS ListenerCallbacks;
static void discardLogMessage(const char* format, ...) { (void)format; }
LiLogMessage LogMessageCb = discardLogMessage; // NULL would print to stdout
DECODER_RENDERER_CALLBACKS VideoCallbacks;
AUDIO_RENDERER_CALLBACKS AudioCallbacks;
int NegotiatedVideoFormat;
int AppVersionQuad[4];
int AudioPacketDuration;

// Control-stream callbacks: no-ops here; the parser's job is to survive the
// input, not to actually talk to a host.
void connectionSawFrame(uint32_t frameIndex) { (void)frameIndex; }
void connectionDetectedFrameLoss(uint32_t startFrame, uint32_t endFrame) { (void)startFrame; (void)endFrame; }
void connectionReceivedCompleteFrame(uint32_t frameIndex, bool frameIsLTR) { (void)frameIndex; (void)frameIsLTR; }
void connectionSendFrameFecStatus(PSS_FRAME_FEC_STATUS fecStatus) { (void)fecStatus; }

void LiRequestIdrFrame(void) {}
void notifyKeyFrameReceived(void) {}
bool LiGetCurrentHostDisplayHdrMode(void) { return false; }
bool isReferenceFrameInvalidationEnabled(void) { return false; }

// The video renderer callback the direct-submit path invokes. Accept every
// decode unit so the depacketizer walks its full reassembly/free path.
int fuzzSubmitDecodeUnit(PDECODE_UNIT decodeUnit) { (void)decodeUnit; return DR_OK; }

// enet init/deinit and the socket/low-latency helpers are referenced by
// Platform.c's initializePlatform/cleanupPlatform, which the harness never
// calls. Stub them so Platform.c links without pulling in enet or sockets.
int enet_initialize(void) { return 0; }
void enet_deinitialize(void) {}
int initializePlatformSockets(void) { return 0; }
void cleanupPlatformSockets(void) {}
void enterLowLatencyMode(void) {}
void exitLowLatencyMode(void) {}
