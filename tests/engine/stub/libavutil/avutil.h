#pragma once
#include <stdint.h>
#include <errno.h>
#include <stddef.h>
typedef struct AVRational { int num, den; } AVRational;
#define AV_NOPTS_VALUE ((int64_t)0x8000000000000000LL)
#define AV_TIME_BASE 1000000
#define AV_TIME_BASE_Q ((AVRational){1, 1000000})
#define AV_LOG_ERROR 16
#define AVERROR(e) (-(e))
#define FFERRTAG(a,b,c,d) (-(int)((unsigned)(a)|((b)<<8)|((c)<<16)|((unsigned)(d)<<24)))
#define AVERROR_EOF FFERRTAG('E','O','F',' ')
#define AVERROR_EXIT FFERRTAG('E','X','I','T')
#define AVERROR_INVALIDDATA FFERRTAG('I','N','D','A')
#define AVERROR_UNKNOWN FFERRTAG('U','N','K','N')
#define AVERROR_DECODER_NOT_FOUND FFERRTAG(0xF8,'D','E','C')
#define AVERROR_ENCODER_NOT_FOUND FFERRTAG(0xF8,'E','N','C')
#define AVERROR_STREAM_NOT_FOUND FFERRTAG(0xF8,'S','T','R')
enum AVMediaType { AVMEDIA_TYPE_UNKNOWN=-1, AVMEDIA_TYPE_VIDEO, AVMEDIA_TYPE_AUDIO, AVMEDIA_TYPE_DATA, AVMEDIA_TYPE_SUBTITLE };
enum AVPixelFormat { AV_PIX_FMT_NONE = -1, AV_PIX_FMT_YUV420P };
enum AVPictureType { AV_PICTURE_TYPE_NONE = 0 };
const char *av_get_pix_fmt_name(enum AVPixelFormat pix_fmt);
char *av_strdup(const char *s);
const char *av_version_info(void);
void av_log_set_level(int);
int av_strerror(int errnum, char *errbuf, size_t errbuf_size);
void av_freep(void *ptr);
int64_t av_rescale_q(int64_t a, AVRational bq, AVRational cq);
