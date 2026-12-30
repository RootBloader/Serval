#ifndef CMOONLIGHT_H
#define CMOONLIGHT_H

// Public surface of moonlight-common-c exposed to Swift.
#include "../vendor/src/Limelight.h"

// PlatformCrypto.h takes a SOCKET, which PlatformSockets.h defines along with
// the rest of the core's private platform layer. This is that typedef alone.
typedef int SOCKET;
#include "../vendor/src/PlatformCrypto.h"

#endif
