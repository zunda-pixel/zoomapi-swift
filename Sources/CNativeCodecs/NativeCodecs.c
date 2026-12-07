#include "NativeCodecs.h"
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <errno.h>
#include <libavcodec/avcodec.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
#include <opus.h>

struct ZMCVideoEncoder { AVCodecContext *codec; AVFrame *frame; struct SwsContext *scale; };
struct ZMCVideoDecoder { AVCodecContext *codec; AVFrame *frame; struct SwsContext *scale; };
struct ZMCAudioEncoder { OpusEncoder *codec; int channels; };
struct ZMCAudioDecoder { OpusDecoder *codec; int channels; };

void zmc_buffer_free(ZMCBuffer *buffer) {
  if (buffer) { free(buffer->data); memset(buffer, 0, sizeof(*buffer)); }
}
static int copy_output(ZMCBuffer *out, const void *bytes, size_t length) {
  out->data = malloc(length);
  if (!out->data) return AVERROR(ENOMEM);
  memcpy(out->data, bytes, length); out->length = length; return 1;
}
void zmc_video_encoder_free(ZMCVideoEncoder *e) {
  if (!e) return;
  sws_freeContext(e->scale); av_frame_free(&e->frame); avcodec_free_context(&e->codec); free(e);
}
ZMCVideoEncoder *zmc_video_encoder_create(int width, int height, int fps, int bitrate, int high_profile) {
  if (width < 2 || height < 2 || width > 4096 || height > 4096 || width%2 || height%2 ||
      fps < 1 || fps > 120 || bitrate < 10000) return NULL;
  const AVCodec *codec = avcodec_find_encoder_by_name("libx264");
  if (!codec) return NULL; /* deterministic software H264, fail explicitly if unavailable */
  ZMCVideoEncoder *e = calloc(1,sizeof(*e));
  if (!e) return NULL;
  e->codec = avcodec_alloc_context3(codec); e->frame = av_frame_alloc();
  if (!e->codec || !e->frame) goto fail;
  e->codec->width=width; e->codec->height=height; e->codec->pix_fmt=AV_PIX_FMT_YUV420P;
  e->codec->time_base=(AVRational){1,90000}; e->codec->framerate=(AVRational){fps,1};
  e->codec->bit_rate=bitrate; e->codec->gop_size=fps*2; e->codec->max_b_frames=0;
  e->codec->thread_count=1;
  av_opt_set(e->codec->priv_data,"preset","ultrafast",0);
  av_opt_set(e->codec->priv_data,"tune","zerolatency",0);
  av_opt_set(e->codec->priv_data,"profile",high_profile ? "high" : "baseline",0);
  av_opt_set(e->codec->priv_data,"x264-params",high_profile ? "repeat-headers=1:annexb=1:scenecut=0:cabac=1:8x8dct=1" : "repeat-headers=1:annexb=1:scenecut=0",0);
  if (avcodec_open2(e->codec,codec,NULL)<0) goto fail;
  e->frame->format=e->codec->pix_fmt; e->frame->width=width; e->frame->height=height;
  if (av_frame_get_buffer(e->frame,32)<0) goto fail;
  e->scale=sws_getContext(width,height,AV_PIX_FMT_BGRA,width,height,AV_PIX_FMT_YUV420P,
                          SWS_BILINEAR,NULL,NULL,NULL);
  if (!e->scale) goto fail;
  return e;
fail: zmc_video_encoder_free(e); return NULL;
}
int zmc_video_encoder_send(ZMCVideoEncoder *e,const uint8_t *bgra,size_t len,int stride,
                           int64_t ts,int force_keyframe) {
  if (!e || !bgra || stride < e->codec->width*4 ||
      len < (size_t)stride*(size_t)e->codec->height) return AVERROR(EINVAL);
  int r=av_frame_make_writable(e->frame); if(r<0) return r;
  const uint8_t *src[4]={bgra,NULL,NULL,NULL}; int lines[4]={stride,0,0,0};
  if (sws_scale(e->scale,src,lines,0,e->codec->height,e->frame->data,e->frame->linesize)<=0)
    return AVERROR(EINVAL);
  e->frame->pts=ts;
  e->frame->pict_type=force_keyframe ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
  return avcodec_send_frame(e->codec,e->frame);
}
int zmc_video_encoder_receive(ZMCVideoEncoder *e,ZMCBuffer *out) {
  if (!e || !out) return AVERROR(EINVAL);
  memset(out,0,sizeof(*out)); AVPacket *p=av_packet_alloc(); if(!p) return AVERROR(ENOMEM);
  int r=avcodec_receive_packet(e->codec,p);
  if(r==AVERROR(EAGAIN) || r==AVERROR_EOF) r=0;
  else if(r>=0) { r=copy_output(out,p->data,p->size); out->timestamp=p->pts;
    out->keyframe=(p->flags&AV_PKT_FLAG_KEY)!=0; }
  av_packet_free(&p); return r;
}
void zmc_video_decoder_free(ZMCVideoDecoder *d) {
  if(!d) return;
  sws_freeContext(d->scale); av_frame_free(&d->frame); avcodec_free_context(&d->codec); free(d);
}
ZMCVideoDecoder *zmc_video_decoder_create(void) {
  const AVCodec *codec=avcodec_find_decoder(AV_CODEC_ID_H264); if(!codec) return NULL;
  ZMCVideoDecoder *d=calloc(1,sizeof(*d)); if(!d) return NULL;
  d->codec=avcodec_alloc_context3(codec); d->frame=av_frame_alloc();
  if(!d->codec || !d->frame) goto fail;
  d->codec->thread_count=1; d->codec->pkt_timebase=(AVRational){1,90000};
  if(avcodec_open2(d->codec,codec,NULL)<0) goto fail;
  return d;
fail: zmc_video_decoder_free(d); return NULL;
}
int zmc_video_decoder_send(ZMCVideoDecoder *d,const uint8_t *bytes,size_t len,int64_t ts) {
  if(!d || !bytes || !len || len>4*1024*1024) return AVERROR(EINVAL);
  AVPacket *p=av_packet_alloc(); if(!p) return AVERROR(ENOMEM);
  int r=av_new_packet(p,(int)len);
  if(r>=0) { memcpy(p->data,bytes,len); p->pts=ts; p->dts=ts; r=avcodec_send_packet(d->codec,p); }
  av_packet_free(&p); return r;
}
int zmc_video_decoder_receive(ZMCVideoDecoder *d,ZMCBuffer *out) {
  if(!d || !out) return AVERROR(EINVAL);
  memset(out,0,sizeof(*out));
  int r=avcodec_receive_frame(d->codec,d->frame);
  if(r==AVERROR(EAGAIN) || r==AVERROR_EOF) return 0;
  if(r<0) return r;
  int w=d->frame->width,h=d->frame->height;
  if(w<1 || h<1 || w>4096 || h>4096) { av_frame_unref(d->frame); return AVERROR(EINVAL); }
  d->scale=sws_getCachedContext(d->scale,w,h,(enum AVPixelFormat)d->frame->format,
                               w,h,AV_PIX_FMT_BGRA,SWS_BILINEAR,NULL,NULL,NULL);
  if(!d->scale) { av_frame_unref(d->frame); return AVERROR(ENOMEM); }
  size_t size=(size_t)w*(size_t)h*4;
  out->data=malloc(size); if(!out->data) { av_frame_unref(d->frame); return AVERROR(ENOMEM); }
  uint8_t *dst[4]={out->data,NULL,NULL,NULL}; int lines[4]={w*4,0,0,0};
  r=sws_scale(d->scale,(const uint8_t *const *)d->frame->data,d->frame->linesize,0,h,dst,lines);
  out->length=size; out->width=w; out->height=h; out->timestamp=d->frame->pts;
  av_frame_unref(d->frame);
  if(r<=0) { zmc_buffer_free(out); return AVERROR(EINVAL); }
  return 1;
}
ZMCAudioEncoder *zmc_audio_encoder_create(int channels,int bitrate) {
  if((channels!=1 && channels!=2) || bitrate<6000 || bitrate>512000) return NULL;
  ZMCAudioEncoder *e=calloc(1,sizeof(*e)); if(!e) return NULL;
  int error; e->codec=opus_encoder_create(48000,channels,OPUS_APPLICATION_VOIP,&error);
  if(!e->codec || error!=OPUS_OK) { free(e); return NULL; }
  e->channels=channels;
  if(opus_encoder_ctl(e->codec,OPUS_SET_BITRATE(bitrate))!=OPUS_OK) {
    opus_encoder_destroy(e->codec); free(e); return NULL; }
  return e;
}
void zmc_audio_encoder_free(ZMCAudioEncoder *e) {
  if(e) { opus_encoder_destroy(e->codec); free(e); }
}
int zmc_audio_encoder_encode(ZMCAudioEncoder *e,const int16_t *pcm,size_t count,ZMCBuffer *out) {
  if(!e || !pcm || !out || count != (size_t)960*e->channels) return OPUS_BAD_ARG;
  memset(out,0,sizeof(*out)); uint8_t packet[1276];
  int n=opus_encode(e->codec,pcm,960,packet,sizeof(packet));
  if(n<0) return n;
  return copy_output(out,packet,(size_t)n);
}
ZMCAudioDecoder *zmc_audio_decoder_create(int channels) {
  if(channels!=1 && channels!=2) return NULL;
  ZMCAudioDecoder *d=calloc(1,sizeof(*d)); if(!d) return NULL;
  int error; d->codec=opus_decoder_create(48000,channels,&error);
  if(!d->codec || error!=OPUS_OK) { free(d); return NULL; }
  d->channels=channels; return d;
}
void zmc_audio_decoder_free(ZMCAudioDecoder *d) {
  if(d) { opus_decoder_destroy(d->codec); free(d); }
}
int zmc_audio_decoder_decode(ZMCAudioDecoder *d,const uint8_t *packet,size_t len,ZMCBuffer *out) {
  if(!d || !out || len>1276 || (len && !packet)) return OPUS_BAD_ARG;
  memset(out,0,sizeof(*out));
  int16_t pcm[5760*2];
  int n=opus_decode(d->codec,packet,(opus_int32)len,pcm,len ? 5760 : 960,0);
  if(n<0) return n;
  int r=copy_output(out,pcm,(size_t)n*d->channels*sizeof(int16_t));
  out->width=d->channels; out->height=n; return r;
}
