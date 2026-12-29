#ifndef BURROW_VOICE_H
#define BURROW_VOICE_H

#include "opus.h"

static inline int burrow_voice_configure(OpusEncoder *encoder, opus_int32 bitrate, opus_int32 complexity, opus_int32 loss_percent) {
    int error = opus_encoder_ctl(encoder, OPUS_SET_BITRATE(bitrate));
    if (error == OPUS_OK) error = opus_encoder_ctl(encoder, OPUS_SET_VBR(0));
    if (error == OPUS_OK) error = opus_encoder_ctl(encoder, OPUS_SET_DTX(0));
    if (error == OPUS_OK) error = opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(complexity));
    if (error == OPUS_OK) error = opus_encoder_ctl(encoder, OPUS_SET_PACKET_LOSS_PERC(loss_percent));
    return error;
}

#endif
