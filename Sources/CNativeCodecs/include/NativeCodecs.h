#ifndef ZMC_NATIVE_CODECS_H
#define ZMC_NATIVE_CODECS_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZMCVideoEncoder ZMCVideoEncoder;
typedef struct ZMCVideoDecoder ZMCVideoDecoder;
typedef struct ZMCAudioEncoder ZMCAudioEncoder;
typedef struct ZMCAudioDecoder ZMCAudioDecoder;
typedef struct {
  uint8_t *data;
  size_t length;
  int64_t timestamp;
  int width;
  int height;
  int keyframe;
} ZMCBuffer;

void zmc_buffer_free(ZMCBuffer *buffer);
ZMCVideoEncoder *zmc_video_encoder_create(int width, int height, int fps, int bitrate, int high_profile);
void zmc_video_encoder_free(ZMCVideoEncoder *encoder);
/* timestamp is in 90 kHz units; input is contiguous BGRA with stride >= width*4. */
int zmc_video_encoder_send(ZMCVideoEncoder *encoder, const uint8_t *bgra, size_t length,
                           int stride, int64_t timestamp, int force_keyframe);
/* 1 packet available, 0 no packet, negative codec error. Caller frees output. */
int zmc_video_encoder_receive(ZMCVideoEncoder *encoder, ZMCBuffer *output);
ZMCVideoDecoder *zmc_video_decoder_create(void);
void zmc_video_decoder_free(ZMCVideoDecoder *decoder);
int zmc_video_decoder_send(ZMCVideoDecoder *decoder, const uint8_t *annexb,
                           size_t length, int64_t timestamp);
/* Produces contiguous BGRA. Timestamp remains in 90 kHz units. */
int zmc_video_decoder_receive(ZMCVideoDecoder *decoder, ZMCBuffer *output);

ZMCAudioEncoder *zmc_audio_encoder_create(int channels, int bitrate);
void zmc_audio_encoder_free(ZMCAudioEncoder *encoder);
/* 48 kHz interleaved signed 16-bit PCM; exactly 960 samples/channel (20 ms). */
int zmc_audio_encoder_encode(ZMCAudioEncoder *encoder, const int16_t *pcm,
                             size_t sample_count, ZMCBuffer *output);
ZMCAudioDecoder *zmc_audio_decoder_create(int channels);
void zmc_audio_decoder_free(ZMCAudioDecoder *decoder);
/* Up to 120 ms of decoded PCM; empty packet requests 20 ms packet-loss concealment. */
int zmc_audio_decoder_decode(ZMCAudioDecoder *decoder, const uint8_t *packet,
                             size_t length, ZMCBuffer *output);
#ifdef __cplusplus
}
#endif
#endif
