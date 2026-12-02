#import "SPFFmpeg.h"

#if __has_include(<libavformat/avformat.h>)
#define SP_HAS_FFMPEG 1
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/mathematics.h>
#include <libavutil/samplefmt.h>
#include <libavutil/time.h>
#include <libswresample/swresample.h>
#include <stdio.h>
#include <string.h>
#else
#define SP_HAS_FFMPEG 0
#endif

const NSInteger SPFFmpegCancelledCode = 1000;

#if SP_HAS_FFMPEG

// ============================================================================
// The engine (plain C on top of libav*). Follows FFmpeg's own examples:
// remux.c (stream copy) and transcode_aac.c (decode -> resample -> encode).
// ============================================================================

#define SP_MAX_INPUTS 4
#define SP_MAX_STREAMS 64
#define SP_MIN(a, b) ((a) < (b) ? (a) : (b))

typedef struct SPCtx {
    char err[512];
    int (*progress_cb)(double fraction, void *ctx);   // returns non-zero to cancel
    void *progress_ctx;
    int64_t last_tick;
    double max_fraction;           // progress never steps backwards
    int cancelled;
} SPCtx;

static void sp_fail(SPCtx *c, const char *what, int code)
{
    char detail[128] = "";
    if (code < 0) av_strerror(code, detail, sizeof detail);
    if (detail[0])
        snprintf(c->err, sizeof c->err, "%s: %s", what, detail);
    else
        snprintf(c->err, sizeof c->err, "%s", what);
}

static int sp_progress(SPCtx *c, int64_t us, double total_us)
{
    if (!c->progress_cb) return 0;
    int64_t now = av_gettime_relative();
    if (now - c->last_tick < 100000) return 0;       // at most 10 updates a second
    c->last_tick = now;
    double f = total_us > 0 ? (double)us / total_us : 0.0;
    if (f < 0) f = 0;
    if (f > 0.999) f = 0.999;
    if (f < c->max_fraction) f = c->max_fraction;
    c->max_fraction = f;
    if (c->progress_cb(f, c->progress_ctx)) {
        c->cancelled = 1;
        return AVERROR_EXIT;
    }
    return 0;
}

// ---------------------------------------------------------------- inputs

typedef struct SPInput {
    AVFormatContext *ic;
    AVPacket *pkt;
    int has_head;                  // pkt holds the next packet of a mapped stream
    int eof;
    int map_of[SP_MAX_STREAMS];    // input stream index -> index into maps[], -1 = not used
} SPInput;

typedef struct SPMap {
    AVStream *ist;
    AVStream *ost;
} SPMap;

static int sp_fetch(SPInput *in)
{
    if (in->has_head) return 1;
    if (in->eof) return 0;
    for (;;) {
        if (av_read_frame(in->ic, in->pkt) < 0) {
            in->eof = 1;
            return 0;
        }
        int s = in->pkt->stream_index;
        if (s >= SP_MAX_STREAMS || in->map_of[s] < 0) {
            av_packet_unref(in->pkt);
            continue;
        }
        in->has_head = 1;
        return 1;
    }
}

static int64_t sp_head_us(SPInput *in)
{
    AVStream *st = in->ic->streams[in->pkt->stream_index];
    int64_t ts = in->pkt->dts != AV_NOPTS_VALUE ? in->pkt->dts : in->pkt->pts;
    if (ts == AV_NOPTS_VALUE) return 0;
    return av_rescale_q(ts, st->time_base, AV_TIME_BASE_Q);
}

// ---------------------------------------------------------------- audio transcoding

typedef struct SPTranscode {
    AVCodecContext *dec;
    AVCodecContext *enc;
    SwrContext *swr;
    AVAudioFifo *fifo;
    AVFrame *frame;
    AVPacket *opkt;
    AVStream *ost;
    int64_t next_pts;
} SPTranscode;

static int sp_lossy(const char *enc)
{
    return !strcmp(enc, "aac") || !strcmp(enc, "libmp3lame");
}

static enum AVSampleFormat sp_pick_fmt(const char *enc)
{
    if (!strcmp(enc, "aac")) return AV_SAMPLE_FMT_FLTP;
    if (!strcmp(enc, "libmp3lame")) return AV_SAMPLE_FMT_S16P;
    return AV_SAMPLE_FMT_S16;                        // flac, pcm_s16le
}

static int sp_pick_rate(const char *enc, int in_rate)
{
    static const int mp3_rates[] = {48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000};
    static const int aac_rates[] = {96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350};
    if (in_rate <= 0) return 44100;
    if (!strcmp(enc, "libmp3lame")) {
        for (size_t i = 0; i < sizeof mp3_rates / sizeof *mp3_rates; i++)
            if (mp3_rates[i] == in_rate) return in_rate;
        return in_rate > 48000 ? 48000 : 44100;
    }
    if (!strcmp(enc, "aac")) {
        for (size_t i = 0; i < sizeof aac_rates / sizeof *aac_rates; i++)
            if (aac_rates[i] == in_rate) return in_rate;
        return in_rate > 96000 ? 96000 : 44100;
    }
    return in_rate;
}

static void sp_tc_free(SPTranscode *tc)
{
    avcodec_free_context(&tc->dec);
    avcodec_free_context(&tc->enc);
    swr_free(&tc->swr);
    if (tc->fifo) av_audio_fifo_free(tc->fifo);
    tc->fifo = NULL;
    av_frame_free(&tc->frame);
    av_packet_free(&tc->opkt);
}

static int sp_tc_open(SPTranscode *tc, AVStream *ist, AVStream *ost, AVFormatContext *oc,
                      const char *enc_name, int kbps, int want_rate, int want_channels, SPCtx *c)
{
    int ret;
    const AVCodec *decoder = avcodec_find_decoder(ist->codecpar->codec_id);
    if (!decoder) {
        sp_fail(c, "This audio format can't be decoded by the FFmpeg inside the app", AVERROR_DECODER_NOT_FOUND);
        return AVERROR_DECODER_NOT_FOUND;
    }
    tc->dec = avcodec_alloc_context3(decoder);
    if (!tc->dec) return AVERROR(ENOMEM);
    ret = avcodec_parameters_to_context(tc->dec, ist->codecpar);
    if (ret < 0) return ret;
    tc->dec->pkt_timebase = ist->time_base;
    ret = avcodec_open2(tc->dec, decoder, NULL);
    if (ret < 0) {
        sp_fail(c, "Couldn't start the audio decoder", ret);
        return ret;
    }

    const AVCodec *encoder = avcodec_find_encoder_by_name(enc_name);
    if (!encoder) {
        snprintf(c->err, sizeof c->err, "The encoder \"%s\" isn't included in this build", enc_name);
        return AVERROR_ENCODER_NOT_FOUND;
    }
    tc->enc = avcodec_alloc_context3(encoder);
    if (!tc->enc) return AVERROR(ENOMEM);

    int in_channels = tc->dec->ch_layout.nb_channels > 0 ? tc->dec->ch_layout.nb_channels : 2;
    av_channel_layout_default(&tc->enc->ch_layout,
                              want_channels > 0 ? want_channels : (in_channels == 1 ? 1 : 2));
    tc->enc->sample_rate = sp_pick_rate(enc_name, want_rate > 0 ? want_rate : tc->dec->sample_rate);
    tc->enc->sample_fmt = sp_pick_fmt(enc_name);
    tc->enc->time_base = (AVRational){1, tc->enc->sample_rate};
    if (kbps > 0 && sp_lossy(enc_name)) tc->enc->bit_rate = (int64_t)kbps * 1000;
    if (oc->oformat->flags & AVFMT_GLOBALHEADER) tc->enc->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;

    ret = avcodec_open2(tc->enc, encoder, NULL);
    if (ret < 0) {
        sp_fail(c, "Couldn't start the audio encoder", ret);
        return ret;
    }
    ret = avcodec_parameters_from_context(ost->codecpar, tc->enc);
    if (ret < 0) return ret;
    ost->time_base = tc->enc->time_base;

    AVChannelLayout in_layout = {0};
    ret = av_channel_layout_copy(&in_layout, &tc->dec->ch_layout);
    if (ret < 0) return ret;
    if (in_layout.order == AV_CHANNEL_ORDER_UNSPEC)
        av_channel_layout_default(&in_layout, in_layout.nb_channels > 0 ? in_layout.nb_channels : 2);
    ret = swr_alloc_set_opts2(&tc->swr,
                              &tc->enc->ch_layout, tc->enc->sample_fmt, tc->enc->sample_rate,
                              &in_layout, tc->dec->sample_fmt, tc->dec->sample_rate, 0, NULL);
    av_channel_layout_uninit(&in_layout);
    if (ret < 0) return ret;
    ret = swr_init(tc->swr);
    if (ret < 0) {
        sp_fail(c, "Couldn't set up the audio resampler", ret);
        return ret;
    }

    tc->fifo = av_audio_fifo_alloc(tc->enc->sample_fmt, tc->enc->ch_layout.nb_channels, 1);
    tc->frame = av_frame_alloc();
    tc->opkt = av_packet_alloc();
    if (!tc->fifo || !tc->frame || !tc->opkt) return AVERROR(ENOMEM);
    tc->ost = ost;
    tc->next_pts = 0;
    return 0;
}

static int sp_tc_write_packets(SPTranscode *tc, AVFormatContext *oc)
{
    for (;;) {
        int ret = avcodec_receive_packet(tc->enc, tc->opkt);
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) return 0;
        if (ret < 0) return ret;
        av_packet_rescale_ts(tc->opkt, tc->enc->time_base, tc->ost->time_base);
        tc->opkt->stream_index = tc->ost->index;
        ret = av_interleaved_write_frame(oc, tc->opkt);     // takes the packet's data
        if (ret < 0) return ret;
    }
}

static int sp_tc_encode(SPTranscode *tc, AVFormatContext *oc, AVFrame *frame /* NULL = flush */)
{
    int ret = avcodec_send_frame(tc->enc, frame);
    if (ret < 0 && ret != AVERROR_EOF) return ret;
    return sp_tc_write_packets(tc, oc);
}

static int sp_tc_drain_fifo(SPTranscode *tc, AVFormatContext *oc, int flush)
{
    int frame_size = tc->enc->frame_size > 0 ? tc->enc->frame_size : 4096;
    while (av_audio_fifo_size(tc->fifo) >= frame_size || (flush && av_audio_fifo_size(tc->fifo) > 0)) {
        int n = SP_MIN(av_audio_fifo_size(tc->fifo), frame_size);
        AVFrame *f = av_frame_alloc();
        if (!f) return AVERROR(ENOMEM);
        f->nb_samples = n;
        f->format = tc->enc->sample_fmt;
        f->sample_rate = tc->enc->sample_rate;
        int ret = av_channel_layout_copy(&f->ch_layout, &tc->enc->ch_layout);
        if (ret >= 0) ret = av_frame_get_buffer(f, 0);
        if (ret >= 0 && av_audio_fifo_read(tc->fifo, (void **)f->data, n) < n) ret = AVERROR_UNKNOWN;
        if (ret >= 0) {
            f->pts = tc->next_pts;
            tc->next_pts += n;
            ret = sp_tc_encode(tc, oc, f);
        }
        av_frame_free(&f);
        if (ret < 0) return ret;
    }
    return 0;
}

/// Resample a decoded frame (or, with NULL, whatever the resampler still holds) into the FIFO.
static int sp_tc_feed(SPTranscode *tc, AVFrame *in)
{
    int in_n = in ? in->nb_samples : 0;
    int max_out = swr_get_out_samples(tc->swr, in_n);
    if (max_out < 0) return max_out;
    if (max_out == 0) return 0;

    uint8_t **conv = NULL;
    int ret = av_samples_alloc_array_and_samples(&conv, NULL, tc->enc->ch_layout.nb_channels,
                                                 max_out, tc->enc->sample_fmt, 0);
    if (ret < 0) return ret;
    int n = swr_convert(tc->swr, conv, max_out, in ? (const uint8_t **)in->extended_data : NULL, in_n);
    if (n < 0) {
        ret = n;
    } else if (n > 0) {
        int w = av_audio_fifo_write(tc->fifo, (void **)conv, n);
        ret = w < 0 ? w : (w < n ? AVERROR(ENOMEM) : 0);
    } else {
        ret = 0;
    }
    av_freep(&conv[0]);
    av_freep(&conv);
    return ret;
}

static int sp_tc_decode(SPTranscode *tc, AVFormatContext *oc, AVPacket *pkt /* NULL = flush */)
{
    int ret = avcodec_send_packet(tc->dec, pkt);
    if (ret == AVERROR_INVALIDDATA) return 0;               // a damaged packet: skip it, like the ffmpeg tool
    if (ret < 0 && ret != AVERROR_EOF) return ret;
    for (;;) {
        ret = avcodec_receive_frame(tc->dec, tc->frame);
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) return 0;
        if (ret < 0) return ret;
        ret = sp_tc_feed(tc, tc->frame);
        av_frame_unref(tc->frame);
        if (ret < 0) return ret;
        ret = sp_tc_drain_fifo(tc, oc, 0);
        if (ret < 0) return ret;
    }
}

static int sp_transcode(SPInput *in, int audio_stream, SPTranscode *tc, AVFormatContext *oc,
                        double span_us, int64_t start_us, int64_t end_us, int64_t base_us, SPCtx *c)
{
    AVStream *ist = in->ic->streams[audio_stream];
    int ret;

    if (start_us > 0) {                       // jump close to the start; audio packets are all key packets
        ret = av_seek_frame(in->ic, -1, start_us + base_us, AVSEEK_FLAG_BACKWARD);
        if (ret < 0) {
            sp_fail(c, "Couldn't jump to the start time", ret);
            return ret;
        }
    }
    for (;;) {
        if (av_read_frame(in->ic, in->pkt) < 0) break;
        if (in->pkt->stream_index == audio_stream) {
            int64_t ts = in->pkt->pts != AV_NOPTS_VALUE ? in->pkt->pts : in->pkt->dts;
            int64_t rel = 0, dur = 0;
            if (ts != AV_NOPTS_VALUE) {
                rel = av_rescale_q(ts, ist->time_base, AV_TIME_BASE_Q) - base_us;
                if (in->pkt->duration > 0) dur = av_rescale_q(in->pkt->duration, ist->time_base, AV_TIME_BASE_Q);
                if (end_us > 0 && rel >= end_us) { av_packet_unref(in->pkt); break; }
                if (start_us > 0 && rel + dur <= start_us) { av_packet_unref(in->pkt); continue; }
                ret = sp_progress(c, rel - (start_us > 0 ? start_us : 0), span_us);
                if (ret < 0) { av_packet_unref(in->pkt); return ret; }
            }
            ret = sp_tc_decode(tc, oc, in->pkt);
            if (ret < 0) { av_packet_unref(in->pkt); return ret; }
        }
        av_packet_unref(in->pkt);
    }
    ret = sp_tc_decode(tc, oc, NULL);        // flush decoder
    if (ret < 0) return ret;
    ret = sp_tc_feed(tc, NULL);              // flush resampler
    if (ret < 0) return ret;
    ret = sp_tc_drain_fifo(tc, oc, 1);       // last, possibly short, frame
    if (ret < 0) return ret;
    return sp_tc_encode(tc, oc, NULL);       // flush encoder
}

// ---------------------------------------------------------------- the job

static int sp_cover_supported(const AVFormatContext *oc)
{
    const char *n = oc->oformat->name;
    return !strcmp(n, "mp4") || !strcmp(n, "ipod") || !strcmp(n, "mov") || !strcmp(n, "mp3");
}

static int sp_is_mov_family(const AVFormatContext *oc)
{
    const char *n = oc->oformat->name;
    return !strcmp(n, "mp4") || !strcmp(n, "ipod") || !strcmp(n, "mov");
}

typedef struct SPJob {
    const char *const *inputs;
    int n_inputs;
    const char *output;
    const char *audio_encoder;       // NULL = copy
    int bitrate_kbps;
    int sample_rate;                 // 0 = keep (audio conversion only)
    int channels;                    // 0 = keep, 1 = mono, 2 = stereo
    const char *cover_path;
    const char *const *meta;         // NULL-terminated key, value, key, value...
    int copy_metadata;               // start from the first input's tags and cover art
    int drop_video;
    int drop_audio;
    double start_sec;                // trim: 0 = from the start
    double end_sec;                  // trim: <= 0 = until the end
} SPJob;

/// Copying video can only begin on a keyframe. Open the file a second time just to find the
/// keyframe at or before `start_us` (relative to the file's own start).
static int64_t sp_find_origin(const char *file, int stream, int64_t start_us)
{
    AVFormatContext *ic = NULL;
    AVPacket *pkt = av_packet_alloc();
    int64_t origin = start_us;
    char path[4096];
    snprintf(path, sizeof path, "file:%s", file);
    if (pkt && avformat_open_input(&ic, path, NULL, NULL) >= 0 &&
        avformat_find_stream_info(ic, NULL) >= 0 && stream < (int)ic->nb_streams) {
        int64_t base = ic->start_time != AV_NOPTS_VALUE ? ic->start_time : 0;
        if (av_seek_frame(ic, -1, start_us + base, AVSEEK_FLAG_BACKWARD) >= 0) {
            while (av_read_frame(ic, pkt) >= 0) {
                int64_t ts = pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts;
                int is_key = pkt->stream_index == stream && (pkt->flags & AV_PKT_FLAG_KEY);
                if (is_key && ts != AV_NOPTS_VALUE) {
                    origin = av_rescale_q(ts, ic->streams[stream]->time_base, AV_TIME_BASE_Q) - base;
                    av_packet_unref(pkt);
                    break;
                }
                av_packet_unref(pkt);
            }
        }
    }
    av_packet_free(&pkt);
    avformat_close_input(&ic);
    return origin < 0 ? 0 : origin;
}

static int sp_run(const SPJob *job, SPCtx *c)
{
    int ret = 0;
    SPInput in[SP_MAX_INPUTS];
    int64_t base[SP_MAX_INPUTS];                 // each file's own start time
    SPMap maps[2];
    int n_maps = 0;
    AVFormatContext *oc = NULL;
    AVFormatContext *cover_ic = NULL;
    AVPacket *cover_pkt = NULL;                  // new cover art, read from a picture file
    AVPacket *carried = NULL;                    // cover art carried over from the first input
    AVStream *cover_ost = NULL;
    AVDictionary *mux_opts = NULL;
    SPTranscode tc;
    double total_us = 0, span_us = 0;
    int header_written = 0;
    int output_opened = 0;
    int audio_in = -1, audio_stream = -1;
    int video_in = -1, video_stream = -1;
    int n_inputs = job->n_inputs;
    int64_t start_us = job->start_sec > 0 ? (int64_t)(job->start_sec * 1e6) : 0;
    int64_t end_us = job->end_sec > 0 ? (int64_t)(job->end_sec * 1e6) : 0;
    int trimming = start_us > 0 || end_us > 0;
    int64_t origin_us = 0;
    int done_flag[2] = {0, 0};
    char path[4096];

    memset(in, 0, sizeof in);
    memset(base, 0, sizeof base);
    memset(&tc, 0, sizeof tc);
    av_log_set_level(AV_LOG_ERROR);

    if (n_inputs < 1 || n_inputs > SP_MAX_INPUTS) {
        sp_fail(c, "Wrong number of input files", AVERROR(EINVAL));
        return AVERROR(EINVAL);
    }

    for (int i = 0; i < n_inputs; i++) {
        for (int k = 0; k < SP_MAX_STREAMS; k++) in[i].map_of[k] = -1;
        in[i].pkt = av_packet_alloc();
        if (!in[i].pkt) { ret = AVERROR(ENOMEM); goto end; }
        snprintf(path, sizeof path, "file:%s", job->inputs[i]);   // "file:" keeps names with ':' from being read as URLs
        ret = avformat_open_input(&in[i].ic, path, NULL, NULL);
        if (ret < 0) { sp_fail(c, "Couldn't open a file", ret); goto end; }
        ret = avformat_find_stream_info(in[i].ic, NULL);
        if (ret < 0) { sp_fail(c, "Couldn't read a file", ret); goto end; }
        if (in[i].ic->start_time != AV_NOPTS_VALUE) base[i] = in[i].ic->start_time;
        if (in[i].ic->duration > 0 && (double)in[i].ic->duration > total_us)
            total_us = (double)in[i].ic->duration;               // AV_TIME_BASE is microseconds
    }

    ret = avformat_alloc_output_context2(&oc, NULL, NULL, job->output);
    if (ret < 0 || !oc) {
        sp_fail(c, "This output file type isn't supported", ret < 0 ? ret : AVERROR(EINVAL));
        if (ret >= 0) ret = AVERROR(EINVAL);
        goto end;
    }

    // ---- choose streams: first video (not cover art) and first audio, across all inputs
    {
        int have_video = 0, have_audio = 0;
        int want_video = job->audio_encoder == NULL && !job->drop_video;
        int want_audio = !job->drop_audio;
        for (int i = 0; i < n_inputs; i++) {
            AVFormatContext *ic = in[i].ic;
            for (unsigned s = 0; s < ic->nb_streams && s < SP_MAX_STREAMS; s++) {
                AVStream *st = ic->streams[s];
                enum AVMediaType t = st->codecpar->codec_type;
                int take = 0;
                if (t == AVMEDIA_TYPE_VIDEO && want_video && !have_video &&
                    !(st->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
                    take = 1;
                    have_video = 1;
                    video_in = i;
                    video_stream = (int)s;
                } else if (t == AVMEDIA_TYPE_AUDIO && want_audio && !have_audio) {
                    take = 1;
                    have_audio = 1;
                }
                if (!take) continue;

                AVStream *ost = avformat_new_stream(oc, NULL);
                if (!ost) { ret = AVERROR(ENOMEM); goto end; }
                in[i].map_of[s] = n_maps;
                maps[n_maps].ist = st;
                maps[n_maps].ost = ost;
                n_maps++;

                if (t == AVMEDIA_TYPE_AUDIO && job->audio_encoder) {
                    audio_in = i;
                    audio_stream = (int)s;
                    ret = sp_tc_open(&tc, st, ost, oc, job->audio_encoder, job->bitrate_kbps,
                                     job->sample_rate, job->channels, c);
                    if (ret < 0) goto end;
                } else {
                    ret = avcodec_parameters_copy(ost->codecpar, st->codecpar);
                    if (ret < 0) goto end;
                    ost->codecpar->codec_tag = 0;
                    ost->time_base = st->time_base;
                    ost->avg_frame_rate = st->avg_frame_rate;
                    ost->r_frame_rate = st->r_frame_rate;
                    ost->sample_aspect_ratio = st->sample_aspect_ratio;
                }
                ost->disposition = AV_DISPOSITION_DEFAULT;
            }
        }
        if (!have_video && !have_audio) {
            sp_fail(c, "The files contain no audio or video to use", AVERROR_STREAM_NOT_FOUND);
            ret = AVERROR_STREAM_NOT_FOUND;
            goto end;
        }
        if (job->audio_encoder && audio_in < 0) {
            sp_fail(c, "There is no audio to convert", AVERROR_STREAM_NOT_FOUND);
            ret = AVERROR_STREAM_NOT_FOUND;
            goto end;
        }
    }

    // ---- tags: the first file's own (when editing a file), then ours on top
    if (job->copy_metadata) av_dict_copy(&oc->metadata, in[0].ic->metadata, 0);
    for (int i = 0; job->meta && job->meta[i] && job->meta[i + 1]; i += 2)
        av_dict_set(&oc->metadata, job->meta[i], job->meta[i + 1], 0);

    // ---- cover art: a new picture, or the one the first file already has
    if (job->cover_path && sp_cover_supported(oc)) {
        snprintf(path, sizeof path, "file:%s", job->cover_path);
        if (avformat_open_input(&cover_ic, path, NULL, NULL) >= 0 &&
            avformat_find_stream_info(cover_ic, NULL) >= 0) {
            int ci = av_find_best_stream(cover_ic, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
            cover_pkt = av_packet_alloc();
            if (ci >= 0 && cover_pkt && av_read_frame(cover_ic, cover_pkt) >= 0 && cover_pkt->stream_index == ci) {
                AVCodecParameters *cp = cover_ic->streams[ci]->codecpar;
                if (cp->width > 0 && cp->height > 0 &&
                    (cp->codec_id == AV_CODEC_ID_MJPEG || cp->codec_id == AV_CODEC_ID_PNG)) {
                    cover_ost = avformat_new_stream(oc, NULL);
                    if (cover_ost && avcodec_parameters_copy(cover_ost->codecpar, cp) >= 0) {
                        cover_ost->codecpar->codec_tag = 0;
                        cover_ost->disposition = AV_DISPOSITION_ATTACHED_PIC;
                        cover_ost->time_base = (AVRational){1, 25};
                    } else {
                        cover_ost = NULL;      // couldn't set it up: carry on without a cover
                    }
                }
            }
        }
    } else if (job->copy_metadata && !job->cover_path && sp_cover_supported(oc)) {
        AVFormatContext *ic = in[0].ic;
        for (unsigned s = 0; s < ic->nb_streams; s++) {
            AVStream *st = ic->streams[s];
            if ((st->disposition & AV_DISPOSITION_ATTACHED_PIC) && st->attached_pic.size > 0 &&
                (st->codecpar->codec_id == AV_CODEC_ID_MJPEG || st->codecpar->codec_id == AV_CODEC_ID_PNG)) {
                cover_ost = avformat_new_stream(oc, NULL);
                if (cover_ost && avcodec_parameters_copy(cover_ost->codecpar, st->codecpar) >= 0) {
                    cover_ost->codecpar->codec_tag = 0;
                    cover_ost->disposition = AV_DISPOSITION_ATTACHED_PIC;
                    cover_ost->time_base = (AVRational){1, 25};
                    carried = av_packet_clone(&st->attached_pic);
                    if (!carried) cover_ost = NULL;
                } else {
                    cover_ost = NULL;
                }
                break;
            }
        }
    }

    // ---- trimming: find where the cut really starts, and jump every input there
    if (trimming && !job->audio_encoder) {
        origin_us = start_us;
        if (start_us > 0 && video_in >= 0)
            origin_us = sp_find_origin(job->inputs[video_in], video_stream, start_us);
        if (origin_us > 0) {
            for (int i = 0; i < n_inputs; i++) {
                ret = av_seek_frame(in[i].ic, -1, origin_us + base[i], AVSEEK_FLAG_BACKWARD);
                if (ret < 0) { sp_fail(c, "Couldn't jump to the start time", ret); goto end; }
            }
        }
    }
    if (trimming) {                                  // length of the result, for the progress bar
        double upper = (end_us > 0 && (total_us <= 0 || (double)end_us < total_us)) ? (double)end_us : total_us;
        double from = job->audio_encoder ? (double)start_us : (double)origin_us;
        span_us = upper > from ? upper - from : 0;
    } else {
        span_us = total_us;
    }

    // ---- open the output file and write the header
    if (!(oc->oformat->flags & AVFMT_NOFILE)) {
        snprintf(path, sizeof path, "file:%s", job->output);
        ret = avio_open(&oc->pb, path, AVIO_FLAG_WRITE);
        if (ret < 0) { sp_fail(c, "Couldn't create the output file", ret); goto end; }
        output_opened = 1;
    }
    if (sp_is_mov_family(oc)) av_dict_set(&mux_opts, "movflags", "+faststart", 0);
    if (!strcmp(oc->oformat->name, "mp3")) av_dict_set(&mux_opts, "id3v2_version", "3", 0);
    ret = avformat_write_header(oc, &mux_opts);
    if (ret < 0) { sp_fail(c, "Couldn't write the file header", ret); goto end; }
    header_written = 1;

    if (cover_ost) {
        AVPacket *art = cover_pkt ? cover_pkt : carried;
        art->stream_index = cover_ost->index;
        art->pts = 0;
        art->dts = 0;
        art->flags |= AV_PKT_FLAG_KEY;
        ret = av_interleaved_write_frame(oc, art);
        if (ret < 0) { sp_fail(c, "Couldn't add the cover art", ret); goto end; }
    }

    // ---- move the data
    if (job->audio_encoder) {
        ret = sp_transcode(&in[audio_in], audio_stream, &tc, oc, span_us, start_us, end_us,
                           base[audio_in], c);
        if (ret < 0) {
            if (!c->cancelled && c->err[0] == '\0') sp_fail(c, "Converting the audio failed", ret);
            goto end;
        }
    } else {
        for (;;) {
            int best = -1;
            int64_t best_us = 0;
            for (int i = 0; i < n_inputs; i++) {
                if (!sp_fetch(&in[i])) continue;
                int64_t us = sp_head_us(&in[i]);
                if (best < 0 || us < best_us) { best = i; best_us = us; }   // keep the streams interleaved in time order
            }
            if (best < 0) break;

            SPInput *src = &in[best];
            AVPacket *pkt = src->pkt;
            src->has_head = 0;
            int mi = src->map_of[pkt->stream_index];
            SPMap *m = &maps[mi];
            int64_t shown_us = best_us;
            if (trimming) {
                int64_t ts = pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts;
                int64_t rel = ts == AV_NOPTS_VALUE ? origin_us
                            : av_rescale_q(ts, m->ist->time_base, AV_TIME_BASE_Q) - base[best];
                if (rel < origin_us) { av_packet_unref(pkt); continue; }          // before the cut
                if (end_us > 0 && rel >= end_us) {                                // after the cut
                    av_packet_unref(pkt);
                    done_flag[mi] = 1;
                    if (done_flag[0] && (n_maps < 2 || done_flag[1])) break;
                    continue;
                }
                int64_t shift = av_rescale_q(origin_us + base[best], AV_TIME_BASE_Q, m->ist->time_base);
                if (pkt->pts != AV_NOPTS_VALUE) pkt->pts -= shift;                // the cut starts at 0
                if (pkt->dts != AV_NOPTS_VALUE) pkt->dts -= shift;
                shown_us = rel - origin_us;
            }
            av_packet_rescale_ts(pkt, m->ist->time_base, m->ost->time_base);
            pkt->stream_index = m->ost->index;
            pkt->pos = -1;
            ret = av_interleaved_write_frame(oc, pkt);
            if (ret < 0) { sp_fail(c, "Couldn't write the file", ret); goto end; }
            ret = sp_progress(c, shown_us, span_us);
            if (ret < 0) goto end;
        }
    }

    ret = av_write_trailer(oc);
    header_written = 0;
    if (ret < 0) { sp_fail(c, "Couldn't finish the file", ret); goto end; }
    ret = 0;

end:
    if (header_written && ret < 0 && oc) av_write_trailer(oc);   // lets muxers release what they hold
    sp_tc_free(&tc);
    for (int i = 0; i < n_inputs; i++) {
        av_packet_free(&in[i].pkt);
        avformat_close_input(&in[i].ic);
    }
    av_packet_free(&cover_pkt);
    av_packet_free(&carried);
    avformat_close_input(&cover_ic);
    av_dict_free(&mux_opts);
    if (oc) {
        if (output_opened) avio_closep(&oc->pb);
        avformat_free_context(oc);
    }
    if (ret < 0 && output_opened) remove(job->output);          // never leave a broken file behind
    if (ret < 0 && c->err[0] == '\0') sp_fail(c, "FFmpeg failed", ret);
    return c->cancelled ? 1 : (ret < 0 ? ret : 0);
}

static int sp_trampoline(double fraction, void *ctx)
{
    BOOL (^block)(double) = (__bridge BOOL (^)(double))ctx;
    return block(fraction) ? 0 : 1;
}

#endif  // SP_HAS_FFMPEG

// ============================================================================
// Objective-C face
// ============================================================================

#if SP_HAS_FFMPEG
static NSString *sp_nsstring(const char *c)
{
    if (!c) return @"";
    NSString *s = [NSString stringWithUTF8String:c];
    return s ? s : @"";
}
#endif

@implementation SPFFmpeg

+ (BOOL)isAvailable
{
    return SP_HAS_FFMPEG ? YES : NO;
}

+ (NSString *)versionString
{
#if SP_HAS_FFMPEG
    return [NSString stringWithFormat:@"FFmpeg %s", av_version_info()];
#else
    return @"FFmpeg isn't part of this build";
#endif
}

+ (BOOL)hasEncoder:(NSString *)name
{
#if SP_HAS_FFMPEG
    return avcodec_find_encoder_by_name(name.UTF8String) != NULL;
#else
    return NO;
#endif
}

+ (BOOL)processInputs:(NSArray<NSString *> *)inputs
               output:(NSString *)output
         audioEncoder:(NSString *)audioEncoder
              bitrate:(NSInteger)bitrate
                cover:(NSString *)cover
             metadata:(NSDictionary<NSString *, NSString *> *)metadata
             progress:(BOOL (^)(double))progress
                error:(NSError **)error
{
    NSMutableDictionary *job = [NSMutableDictionary dictionary];
    job[@"inputs"] = inputs;
    job[@"output"] = output;
    if (audioEncoder) job[@"audioEncoder"] = audioEncoder;
    job[@"bitrate"] = @(bitrate);
    if (cover) job[@"cover"] = cover;
    if (metadata) job[@"metadata"] = metadata;
    return [self runJob:job progress:progress error:error];
}

+ (BOOL)runJob:(NSDictionary<NSString *, id> *)job
      progress:(BOOL (^)(double))progress
         error:(NSError **)error
{
#if SP_HAS_FFMPEG
    NSArray<NSString *> *inputs = job[@"inputs"];
    NSString *output = job[@"output"];
    NSString *audioEncoder = job[@"audioEncoder"];
    NSString *cover = job[@"cover"];
    NSDictionary<NSString *, NSString *> *metadata = job[@"metadata"];

    const char *ins[SP_MAX_INPUTS];
    NSUInteger n = MIN(inputs.count, (NSUInteger)SP_MAX_INPUTS);
    for (NSUInteger i = 0; i < n; i++) ins[i] = inputs[i].fileSystemRepresentation;

    const char **tags = calloc(metadata.count * 2 + 1, sizeof(char *));
    NSUInteger t = 0;
    for (NSString *key in metadata) {
        tags[t++] = key.UTF8String;
        tags[t++] = metadata[key].UTF8String;
    }

    SPJob j;
    memset(&j, 0, sizeof j);
    j.inputs = ins;
    j.n_inputs = (int)n;
    j.output = output.fileSystemRepresentation;
    j.audio_encoder = audioEncoder.UTF8String;
    j.bitrate_kbps = [job[@"bitrate"] intValue];
    j.sample_rate = [job[@"sampleRate"] intValue];
    j.channels = [job[@"channels"] intValue];
    j.cover_path = cover.fileSystemRepresentation;
    j.meta = tags;
    j.copy_metadata = [job[@"copyMetadata"] boolValue];
    j.drop_video = [job[@"dropVideo"] boolValue];
    j.drop_audio = [job[@"dropAudio"] boolValue];
    j.start_sec = [job[@"start"] doubleValue];
    j.end_sec = [job[@"end"] doubleValue];

    SPCtx ctx;
    memset(&ctx, 0, sizeof ctx);
    if (progress) {
        ctx.progress_cb = sp_trampoline;
        ctx.progress_ctx = (__bridge void *)progress;
    }

    int ret = sp_run(&j, &ctx);
    free(tags);
    if (ret == 0) return YES;
    if (error) {
        BOOL cancelled = ret == 1;
        *error = [NSError errorWithDomain:@"SPFFmpeg"
                                     code:cancelled ? SPFFmpegCancelledCode : ret
                                 userInfo:@{NSLocalizedDescriptionKey:
                                                cancelled ? @"Cancelled" : [NSString stringWithUTF8String:ctx.err]}];
    }
    return NO;
#else
    if (error) {
        *error = [NSError errorWithDomain:@"SPFFmpeg" code:-1
                                 userInfo:@{NSLocalizedDescriptionKey: @"FFmpeg isn't part of this build"}];
    }
    return NO;
#endif
}

+ (NSDictionary<NSString *, id> *)probeFile:(NSString *)path error:(NSError **)error
{
#if SP_HAS_FFMPEG
    AVFormatContext *ic = NULL;
    char url[4096];
    snprintf(url, sizeof url, "file:%s", path.fileSystemRepresentation);
    int ret = avformat_open_input(&ic, url, NULL, NULL);
    if (ret >= 0) ret = avformat_find_stream_info(ic, NULL);
    if (ret < 0) {
        char detail[128] = "";
        av_strerror(ret, detail, sizeof detail);
        if (ic) avformat_close_input(&ic);
        if (error) {
            *error = [NSError errorWithDomain:@"SPFFmpeg" code:ret
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    [NSString stringWithFormat:@"Couldn't read this file: %s", detail]}];
        }
        return nil;
    }

    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"format"] = sp_nsstring(ic->iformat ? ic->iformat->name : NULL);
    info[@"duration"] = @(ic->duration > 0 ? (double)ic->duration / AV_TIME_BASE : 0.0);
    info[@"bitrate"] = @((long long)ic->bit_rate);

    NSMutableDictionary *tags = [NSMutableDictionary dictionary];
    const AVDictionaryEntry *entry = NULL;
    while ((entry = av_dict_get(ic->metadata, "", entry, AV_DICT_IGNORE_SUFFIX))) {
        NSString *key = sp_nsstring(entry->key);
        if (key.length) tags[key] = sp_nsstring(entry->value);
    }
    info[@"tags"] = tags;

    NSMutableArray *streams = [NSMutableArray array];
    for (unsigned i = 0; i < ic->nb_streams; i++) {
        AVStream *st = ic->streams[i];
        AVCodecParameters *par = st->codecpar;
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        NSString *type = @"other";
        if (par->codec_type == AVMEDIA_TYPE_VIDEO) type = @"video";
        else if (par->codec_type == AVMEDIA_TYPE_AUDIO) type = @"audio";
        else if (par->codec_type == AVMEDIA_TYPE_SUBTITLE) type = @"subtitle";
        d[@"type"] = type;
        d[@"codec"] = sp_nsstring(avcodec_get_name(par->codec_id));
        d[@"bitrate"] = @((long long)par->bit_rate);
        d[@"attachedPic"] = @((st->disposition & AV_DISPOSITION_ATTACHED_PIC) ? YES : NO);
        if (par->codec_type == AVMEDIA_TYPE_VIDEO) {
            d[@"width"] = @(par->width);
            d[@"height"] = @(par->height);
            double fps = st->avg_frame_rate.den > 0 ? (double)st->avg_frame_rate.num / st->avg_frame_rate.den : 0.0;
            d[@"fps"] = @(fps);
        } else if (par->codec_type == AVMEDIA_TYPE_AUDIO) {
            d[@"sampleRate"] = @(par->sample_rate);
            d[@"channels"] = @(par->ch_layout.nb_channels);
        }
        [streams addObject:d];
    }
    info[@"streams"] = streams;
    avformat_close_input(&ic);
    return info;
#else
    if (error) {
        *error = [NSError errorWithDomain:@"SPFFmpeg" code:-1
                                 userInfo:@{NSLocalizedDescriptionKey: @"FFmpeg isn't part of this build"}];
    }
    return nil;
#endif
}

@end
