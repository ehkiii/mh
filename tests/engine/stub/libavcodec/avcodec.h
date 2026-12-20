#pragma once
#include <stdint.h>
#include "../libavutil/avutil.h"
#include "../libavutil/channel_layout.h"
#include "../libavutil/samplefmt.h"
#include "../libavutil/dict.h"
enum AVCodecID { AV_CODEC_ID_NONE, AV_CODEC_ID_MJPEG, AV_CODEC_ID_PNG, AV_CODEC_ID_HEVC };
#ifndef MKTAG
#define MKTAG(a,b,c,d) ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))
#endif
#define AV_CODEC_FLAG_GLOBAL_HEADER (1 << 22)
#define AV_PKT_FLAG_KEY 1
typedef struct AVCodec AVCodec;
typedef struct AVCodecParameters { enum AVMediaType codec_type; enum AVCodecID codec_id; uint32_t codec_tag; int width, height; int format; AVRational sample_aspect_ratio; int64_t bit_rate; int sample_rate; AVChannelLayout ch_layout; } AVCodecParameters;
typedef struct AVCodecContext { AVChannelLayout ch_layout; int sample_rate; enum AVSampleFormat sample_fmt; AVRational time_base, pkt_timebase, framerate, sample_aspect_ratio; int64_t bit_rate; int flags; int frame_size; int width, height; enum AVPixelFormat pix_fmt; void *priv; } AVCodecContext;
typedef struct AVPacket { int64_t pts, dts; int size; int stream_index; int flags; int64_t duration; int64_t pos; } AVPacket;
typedef struct AVFrame { uint8_t *data[8]; uint8_t **extended_data; int nb_samples; int format; int sample_rate; AVChannelLayout ch_layout; int64_t pts; int64_t best_effort_timestamp; enum AVPictureType pict_type; } AVFrame;
AVPacket *av_packet_clone(const AVPacket *src); const char *avcodec_get_name(enum AVCodecID id); void avcodec_flush_buffers(AVCodecContext *);
AVPacket *av_packet_alloc(void); void av_packet_free(AVPacket **); void av_packet_unref(AVPacket *);
void av_packet_rescale_ts(AVPacket *pkt, AVRational src, AVRational dst);
AVFrame *av_frame_alloc(void); void av_frame_free(AVFrame **); void av_frame_unref(AVFrame *); int av_frame_get_buffer(AVFrame *, int align);
const AVCodec *avcodec_find_decoder(enum AVCodecID id);
const AVCodec *avcodec_find_encoder_by_name(const char *name);
AVCodecContext *avcodec_alloc_context3(const AVCodec *codec);
void avcodec_free_context(AVCodecContext **);
int avcodec_open2(AVCodecContext *, const AVCodec *, AVDictionary **);
int avcodec_parameters_copy(AVCodecParameters *dst, const AVCodecParameters *src);
int avcodec_parameters_from_context(AVCodecParameters *par, const AVCodecContext *codec);
int avcodec_parameters_to_context(AVCodecContext *codec, const AVCodecParameters *par);
int avcodec_send_packet(AVCodecContext *, const AVPacket *);
int avcodec_receive_frame(AVCodecContext *, AVFrame *);
int avcodec_send_frame(AVCodecContext *, const AVFrame *);
int avcodec_receive_packet(AVCodecContext *, AVPacket *);
