// Non-variadic wrappers around opus_encoder_ctl.
//
// opus_encoder_ctl is `int opus_encoder_ctl(OpusEncoder *, int request, ...)`.
// Swift has no way to call a C variadic function, so each request the mic
// encoder uses is forwarded from here instead. Every function is one line and
// adds no behaviour: the OPUS_SET_* macros expand to the request constant plus
// libopus's own argument type check, which is exactly what a direct call would
// have passed.

#include "include/COpus.h"

int copus_encoder_set_bitrate(OpusEncoder *encoder, opus_int32 bitrate) {
    return opus_encoder_ctl(encoder, OPUS_SET_BITRATE(bitrate));
}

int copus_encoder_set_inband_fec(OpusEncoder *encoder, opus_int32 enabled) {
    return opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(enabled));
}

int copus_encoder_set_packet_loss_perc(OpusEncoder *encoder, opus_int32 percent) {
    return opus_encoder_ctl(encoder, OPUS_SET_PACKET_LOSS_PERC(percent));
}

int copus_encoder_set_complexity(OpusEncoder *encoder, opus_int32 complexity) {
    return opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(complexity));
}

int copus_encoder_set_signal(OpusEncoder *encoder, opus_int32 signal) {
    return opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(signal));
}
