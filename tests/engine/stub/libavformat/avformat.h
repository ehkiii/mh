#pragma once
#include "../libavcodec/avcodec.h"
#include "../libavutil/dict.h"
#define AV_DISPOSITION_DEFAULT 1
#define AV_DISPOSITION_ATTACHED_PIC (1 << 10)
#define AVFMT_NOFILE 1
#define AVFMT_GLOBALHEADER 0x40
#define AVIO_FLAG_WRITE 2
#define AVSEEK_FLAG_BACKWARD 1
typedef struct AVIOContext AVIOContext;
typedef struct AVStream { int index; AVCodecParameters *codecpar; AVRational time_base, avg_frame_rate, r_frame_rate, sample_aspect_ratio; int disposition; AVPacket attached_pic; } AVStream;
typedef struct AVOutputFormat { const char *name; int flags; } AVOutputFormat;
typedef struct AVInputFormat { const char *name; } AVInputFormat;
typedef struct AVFormatContext { unsigned nb_streams; AVStream **streams; int64_t duration; int64_t start_time; int64_t bit_rate; AVDictionary *metadata; const AVInputFormat *iformat; const AVOutputFormat *oformat; AVIOContext *pb; void *priv; } AVFormatContext;
int avformat_open_input(AVFormatContext **ps, const char *url, const void *fmt, AVDictionary **options);
int avformat_find_stream_info(AVFormatContext *ic, AVDictionary **options);
int av_find_best_stream(AVFormatContext *ic, enum AVMediaType type, int wanted, int related, const AVCodec **decoder_ret, int flags);
int av_seek_frame(AVFormatContext *s, int stream_index, int64_t timestamp, int flags);
int av_read_frame(AVFormatContext *s, AVPacket *pkt);
void avformat_close_input(AVFormatContext **s);
int avformat_alloc_output_context2(AVFormatContext **ctx, const void *oformat, const char *format_name, const char *filename);
void avformat_free_context(AVFormatContext *s);
AVStream *avformat_new_stream(AVFormatContext *s, const AVCodec *c);
int avio_open(AVIOContext **s, const char *url, int flags);
int avio_closep(AVIOContext **s);
int avformat_write_header(AVFormatContext *s, AVDictionary **options);
int av_interleaved_write_frame(AVFormatContext *s, AVPacket *pkt);
int av_write_trailer(AVFormatContext *s);
