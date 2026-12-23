#ifndef COPUS_H
#define COPUS_H

// Public surface of libopus exposed to Swift.
//
// Two things are used from Swift. The multistream decoder decodes surround,
// which arrives as several coupled Opus streams and which Core Audio cannot
// handle. The plain encoder encodes the microphone, which travels the other
// way as one mono stream. The rest of the library is compiled so those two
// have the codec beneath them, but Swift never calls it directly.
#include "../vendor/include/opus.h"
#include "../vendor/include/opus_multistream.h"

// libopus configures an encoder through opus_encoder_ctl, which is a C
// variadic function. Swift cannot call one at all, so every setting the mic
// path needs gets a non-variadic wrapper here. The bodies are in shim.c and
// do nothing but forward the matching OPUS_SET_* request, so the vendored
// libopus checkout stays unedited.
int copus_encoder_set_bitrate(OpusEncoder *encoder, opus_int32 bitrate);
int copus_encoder_set_inband_fec(OpusEncoder *encoder, opus_int32 enabled);
int copus_encoder_set_packet_loss_perc(OpusEncoder *encoder, opus_int32 percent);
int copus_encoder_set_complexity(OpusEncoder *encoder, opus_int32 complexity);
int copus_encoder_set_signal(OpusEncoder *encoder, opus_int32 signal);

#endif
