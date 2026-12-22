// Runs the REAL engine code (engine.c, extracted from ObjC/SPFFmpeg.m by run.sh) against a mock of the libav API.
#include "engine.c"
#include <stdlib.h>
#include <stdint.h>
#include <stdio.h>

// ---------------------------------------------------------------- mock media model
typedef struct MPkt { int stream; int64_t pts, dts; int flags; int64_t duration; } MPkt;
typedef struct MFile {
    const char *name; int n_streams; enum AVMediaType type[2]; AVRational tb[2];
    int64_t start_time, duration_us; MPkt *pkts; int n_pkts;
} MFile;
static MFile mfiles[16]; static int n_mfiles;
typedef struct MCursor { MFile *f; int pos; } MCursor;

struct AVDictionary { int n; char *k[32]; char *v[32]; };

int64_t av_rescale_q(int64_t a, AVRational bq, AVRational cq) {
    __int128 num = (__int128)a * bq.num * cq.den, den = (__int128)bq.den * cq.num;
    __int128 r = (num >= 0 ? num + den / 2 : num - den / 2) / den;     // round to nearest, like AV_ROUND_NEAR_INF
    return (int64_t)r;
}
void av_packet_rescale_ts(AVPacket *p, AVRational s, AVRational d) {
    if (p->pts != AV_NOPTS_VALUE) p->pts = av_rescale_q(p->pts, s, d);
    if (p->dts != AV_NOPTS_VALUE) p->dts = av_rescale_q(p->dts, s, d);
    if (p->duration > 0) p->duration = av_rescale_q(p->duration, s, d);
}
AVPacket *av_packet_alloc(void) { return calloc(1, sizeof(AVPacket)); }
void av_packet_free(AVPacket **p) { if (p && *p) { free(*p); *p = NULL; } }
void av_packet_unref(AVPacket *p) { (void)p; }
AVPacket *av_packet_clone(const AVPacket *s) { AVPacket *p = malloc(sizeof *p); *p = *s; return p; }

int avformat_open_input(AVFormatContext **ps, const char *url, const void *fmt, AVDictionary **o) {
    (void)fmt; (void)o;
    const char *name = strncmp(url, "file:", 5) ? url : url + 5;
    for (int i = 0; i < n_mfiles; i++) if (!strcmp(mfiles[i].name, name)) {
        MFile *f = &mfiles[i];
        AVFormatContext *ic = calloc(1, sizeof *ic);
        ic->nb_streams = f->n_streams; ic->streams = calloc(f->n_streams, sizeof(AVStream *));
        for (int s = 0; s < f->n_streams; s++) {
            AVStream *st = calloc(1, sizeof *st); st->index = s;
            st->codecpar = calloc(1, sizeof *st->codecpar); st->codecpar->codec_type = f->type[s];
            if (f->type[s] == AVMEDIA_TYPE_VIDEO) { st->codecpar->width = 1920; st->codecpar->height = 1080; st->codecpar->format = 0; st->avg_frame_rate = (AVRational){24, 1}; }
            else { st->codecpar->sample_rate = 44100; st->codecpar->ch_layout.nb_channels = 2; st->codecpar->format = 1; }
            st->time_base = f->tb[s]; ic->streams[s] = st;
        }
        ic->duration = f->duration_us; ic->start_time = f->start_time;
        MCursor *c = calloc(1, sizeof *c); c->f = f; ic->priv = c; *ps = ic; return 0;
    }
    return AVERROR(ENOENT);
}
int avformat_find_stream_info(AVFormatContext *ic, AVDictionary **o) { (void)ic; (void)o; return 0; }
void avformat_close_input(AVFormatContext **ps) {
    AVFormatContext *ic = *ps; if (!ic) return;
    for (unsigned s = 0; s < ic->nb_streams; s++) { free(ic->streams[s]->codecpar); free(ic->streams[s]); }
    free(ic->streams); free(ic->priv); free(ic); *ps = NULL;
}
int av_read_frame(AVFormatContext *s, AVPacket *pkt) {
    MCursor *c = s->priv; if (c->pos >= c->f->n_pkts) return AVERROR_EOF;
    MPkt *p = &c->f->pkts[c->pos++];
    pkt->stream_index = p->stream; pkt->pts = p->pts; pkt->dts = p->dts; pkt->flags = p->flags;
    pkt->duration = p->duration; pkt->size = 1; pkt->pos = 0; return 0;
}
int av_seek_frame(AVFormatContext *s, int si, int64_t ts, int flags) {     // like mov/mkv: back to a keyframe of the default stream
    (void)si; (void)flags;
    MCursor *c = s->priv; MFile *f = c->f; int ds = 0;
    for (int i = 0; i < f->n_streams; i++) if (f->type[i] == AVMEDIA_TYPE_VIDEO) { ds = i; break; }
    int best = -1;
    for (int i = 0; i < f->n_pkts; i++) {
        MPkt *p = &f->pkts[i];
        if (p->stream != ds || !(p->flags & AV_PKT_FLAG_KEY)) continue;
        if (av_rescale_q(p->pts, f->tb[ds], AV_TIME_BASE_Q) <= ts) best = i;
    }
    c->pos = best < 0 ? 0 : best; return 0;
}
int av_find_best_stream(AVFormatContext *ic, enum AVMediaType t, int a, int b, const AVCodec **d, int fl) { (void)ic;(void)t;(void)a;(void)b;(void)d;(void)fl; return -1; }

// ---- output side: record what the muxer would receive
typedef struct Out { int stream; int64_t pts, dts; int flags; } Out;
static Out outlog[400000]; static int n_out; static enum AVMediaType out_type[4]; static int out_n_streams;
static const AVOutputFormat OF_MP4 = {"mp4", AVFMT_GLOBALHEADER}, OF_MKV = {"matroska", AVFMT_GLOBALHEADER},
                            OF_IPOD = {"ipod", AVFMT_GLOBALHEADER}, OF_MP3 = {"mp3", 0};
int avformat_alloc_output_context2(AVFormatContext **ctx, const void *f, const char *fmtname, const char *fn) {
    (void)f; (void)fmtname;
    AVFormatContext *oc = calloc(1, sizeof *oc);
    const char *dot = strrchr(fn, '.'); const char *e = dot ? dot + 1 : "";
    oc->oformat = !strcmp(e, "mkv") ? &OF_MKV : !strcmp(e, "m4a") ? &OF_IPOD : !strcmp(e, "mp3") ? &OF_MP3 : &OF_MP4;
    n_out = 0; out_n_streams = 0; *ctx = oc; return 0;
}
AVStream *avformat_new_stream(AVFormatContext *s, const AVCodec *c) {
    (void)c;
    s->streams = realloc(s->streams, (s->nb_streams + 1) * sizeof(AVStream *));
    AVStream *st = calloc(1, sizeof *st); st->codecpar = calloc(1, sizeof *st->codecpar);
    st->index = (int)s->nb_streams; s->streams[s->nb_streams++] = st; return st;
}
int avformat_write_header(AVFormatContext *s, AVDictionary **o) {
    (void)o;
    out_n_streams = (int)s->nb_streams;
    for (unsigned i = 0; i < s->nb_streams; i++) { s->streams[i]->time_base = (AVRational){1, 1000}; out_type[i] = s->streams[i]->codecpar->codec_type; }
    return 0;                                              // the muxer picks its own time base, like mp4 does
}
int av_interleaved_write_frame(AVFormatContext *s, AVPacket *p) {
    (void)s; outlog[n_out++] = (Out){p->stream_index, p->pts, p->dts, p->flags}; return 0;
}
int av_write_trailer(AVFormatContext *s) { (void)s; return 0; }
void avformat_free_context(AVFormatContext *s) {
    for (unsigned i = 0; i < s->nb_streams; i++) { free(s->streams[i]->codecpar); free(s->streams[i]); }
    free(s->streams); free(s);
}
int avio_open(AVIOContext **s, const char *u, int f) { (void)u; (void)f; *s = (AVIOContext *)1; return 0; }
int avio_closep(AVIOContext **s) { *s = NULL; return 0; }
int avcodec_parameters_copy(AVCodecParameters *d, const AVCodecParameters *s) { *d = *s; return 0; }

// ---- small things
int av_dict_set(AVDictionary **pm, const char *k, const char *v, int fl) { (void)fl; if (!*pm) *pm = calloc(1, sizeof **pm); (*pm)->k[(*pm)->n] = strdup(k); (*pm)->v[(*pm)->n++] = strdup(v); return 0; }
int av_dict_copy(AVDictionary **d, const AVDictionary *s, int fl) { if (s) for (int i = 0; i < s->n; i++) av_dict_set(d, s->k[i], s->v[i], fl); return 0; }
void av_dict_free(AVDictionary **m) { if (*m) { for (int i = 0; i < (*m)->n; i++) { free((*m)->k[i]); free((*m)->v[i]); } free(*m); *m = NULL; } }
AVDictionaryEntry *av_dict_get(const AVDictionary *m, const char *k, const AVDictionaryEntry *p, int f) { (void)m;(void)k;(void)p;(void)f; return NULL; }
void av_log_set_level(int l) { (void)l; }
int av_strerror(int e, char *b, size_t n) { snprintf(b, n, "error %d", e); return 0; }
int64_t av_gettime_relative(void) { static int64_t t; return t += 200000; }     // every call is "200 ms later"
void av_freep(void *p) { void **pp = p; free(*pp); *pp = NULL; }

// ---- fake codecs and filters: 1 packet in = 1 frame = 1 packet out, with delays like real B-frame codecs
struct AVFilter { int audio; };
struct AVFilterGraph { struct AVFilterContext *src, *sink; int64_t q[20000]; int head, tail, eof; };
struct AVFilterContext { struct AVFilterGraph *g; int audio; int is_sink; };
typedef struct FakeCtx { int64_t q[20000]; int head, tail, flushed, delay, is_enc; } FakeCtx;
static int DEC_V, DEC_A, ENC_V, ENC_A;
static char last_chain[2048], last_src_args[2][512], last_opts[256];
const AVCodec *avcodec_find_decoder(enum AVCodecID i) { (void)i; return (const AVCodec *)&DEC_V; }
const AVCodec *avcodec_find_encoder_by_name(const char *n) { if (!n || !strcmp(n, "missing")) return NULL; return (const AVCodec *)(strstr(n, "aenc") ? &ENC_A : &ENC_V); }
AVCodecContext *avcodec_alloc_context3(const AVCodec *c) {
    if (!c) return NULL;
    AVCodecContext *x = calloc(1, sizeof *x); FakeCtx *f = calloc(1, sizeof *f); x->priv = f;
    f->is_enc = (c == (const AVCodec *)&ENC_V || c == (const AVCodec *)&ENC_A);
    f->delay = (c == (const AVCodec *)&DEC_V) ? 2 : (c == (const AVCodec *)&ENC_V || c == (const AVCodec *)&ENC_A) ? 1 : 0;
    return x;
}
void avcodec_free_context(AVCodecContext **c) { if (*c) { free((*c)->priv); free(*c); *c = NULL; } }
int avcodec_open2(AVCodecContext *c, const AVCodec *d, AVDictionary **o) {
    (void)c; (void)d; last_opts[0] = 0;
    if (o && *o) for (int i = 0; i < (*o)->n; i++) { size_t l = strlen(last_opts); snprintf(last_opts + l, sizeof last_opts - l, "%s=%s;", (*o)->k[i], (*o)->v[i]); }
    return 0;
}
int avcodec_parameters_from_context(AVCodecParameters *p, const AVCodecContext *c) { p->codec_type = c->width > 0 ? AVMEDIA_TYPE_VIDEO : AVMEDIA_TYPE_AUDIO; return 0; }
int avcodec_parameters_to_context(AVCodecContext *c, const AVCodecParameters *p) { (void)c; (void)p; return 0; }
int avcodec_send_packet(AVCodecContext *c, const AVPacket *p) { FakeCtx *f = c->priv; if (p) f->q[f->tail++] = p->pts != AV_NOPTS_VALUE ? p->pts : p->dts; else f->flushed = 1; return 0; }
int avcodec_receive_frame(AVCodecContext *c, AVFrame *fr) {
    FakeCtx *f = c->priv; int avail = f->tail - f->head;
    if (avail > f->delay || (f->flushed && avail > 0)) { fr->pts = AV_NOPTS_VALUE; fr->best_effort_timestamp = f->q[f->head++]; fr->nb_samples = 1024; return 0; }
    return f->flushed ? AVERROR_EOF : AVERROR(EAGAIN);
}
int avcodec_send_frame(AVCodecContext *c, const AVFrame *fr) { FakeCtx *f = c->priv; if (fr) f->q[f->tail++] = fr->pts; else f->flushed = 1; return 0; }
int avcodec_receive_packet(AVCodecContext *c, AVPacket *p) {
    FakeCtx *f = c->priv; int avail = f->tail - f->head;
    if (avail > f->delay || (f->flushed && avail > 0)) { p->pts = p->dts = f->q[f->head]; p->flags = f->head == 0 ? AV_PKT_FLAG_KEY : 0; p->size = 1; p->duration = 1; f->head++; return 0; }
    return f->flushed ? AVERROR_EOF : AVERROR(EAGAIN);
}
void avcodec_flush_buffers(AVCodecContext *c) { (void)c; }
const char *avcodec_get_name(enum AVCodecID i) { (void)i; return "fakecodec"; }
const AVFilter *avfilter_get_by_name(const char *n) { static AVFilter f[4] = {{0}, {0}, {1}, {1}}; return !strcmp(n, "buffer") ? &f[0] : !strcmp(n, "buffersink") ? &f[1] : !strcmp(n, "abuffer") ? &f[2] : &f[3]; }
AVFilterGraph *avfilter_graph_alloc(void) { return calloc(1, sizeof(AVFilterGraph)); }
void avfilter_graph_free(AVFilterGraph **g) { if (*g) { free((*g)->src); free((*g)->sink); free(*g); *g = NULL; } }
int avfilter_graph_create_filter(AVFilterContext **ctx, const AVFilter *f, const char *name, const char *args, void *o, AVFilterGraph *g) {
    (void)o; AVFilterContext *x = calloc(1, sizeof *x); x->g = g; x->audio = f->audio; x->is_sink = !strcmp(name, "out");
    if (x->is_sink) g->sink = x; else { g->src = x; snprintf(last_src_args[x->audio], 512, "%s", args ? args : ""); }
    *ctx = x; return 0;
}
int avfilter_graph_parse_ptr(AVFilterGraph *g, const char *f, AVFilterInOut **i, AVFilterInOut **o, void *l) { (void)g;(void)i;(void)o;(void)l; snprintf(last_chain, sizeof last_chain, "%s", f); return strstr(f, "BADFILTER") ? AVERROR(EINVAL) : 0; }
int avfilter_graph_config(AVFilterGraph *g, void *l) { (void)g; (void)l; return 0; }
AVFilterInOut *avfilter_inout_alloc(void) { return calloc(1, sizeof(AVFilterInOut)); }
void avfilter_inout_free(AVFilterInOut **p) { while (*p) { AVFilterInOut *n = (*p)->next; free((*p)->name); free(*p); *p = n; } }
int av_buffersrc_add_frame_flags(AVFilterContext *s, AVFrame *f, int fl) { (void)fl; AVFilterGraph *g = s->g; if (f) g->q[g->tail++] = f->pts; else g->eof = 1; return 0; }
int av_buffersink_get_frame(AVFilterContext *s, AVFrame *f) { AVFilterGraph *g = s->g; if (g->head < g->tail) { f->pts = g->q[g->head++]; f->nb_samples = 1024; return 0; } return g->eof ? AVERROR_EOF : AVERROR(EAGAIN); }
AVRational av_buffersink_get_time_base(const AVFilterContext *c) { return c->audio ? (AVRational){1, 44100} : (AVRational){1, 1000}; }
int av_buffersink_get_format(const AVFilterContext *c) { (void)c; return 0; }
AVRational av_buffersink_get_frame_rate(const AVFilterContext *c) { (void)c; return (AVRational){24, 1}; }
int av_buffersink_get_w(const AVFilterContext *c) { (void)c; return 1280; }
int av_buffersink_get_h(const AVFilterContext *c) { (void)c; return 720; }
AVRational av_buffersink_get_sample_aspect_ratio(const AVFilterContext *c) { (void)c; return (AVRational){1, 1}; }
int av_buffersink_get_sample_rate(const AVFilterContext *c) { (void)c; return 44100; }
int av_buffersink_get_ch_layout(const AVFilterContext *c, AVChannelLayout *l) { (void)c; l->nb_channels = 2; return 0; }
void av_buffersink_set_frame_size(AVFilterContext *c, unsigned n) { (void)c; (void)n; }
const char *av_get_pix_fmt_name(enum AVPixelFormat f) { (void)f; return "yuv420p"; }
const char *av_get_sample_fmt_name(enum AVSampleFormat f) { (void)f; return "fltp"; }
int av_channel_layout_describe(const AVChannelLayout *l, char *b, size_t n) { (void)l; return snprintf(b, n, "stereo"); }
int av_dict_parse_string(AVDictionary **pm, const char *s, const char *k, const char *p, int f) { (void)k;(void)p;(void)f; if (s && *s) av_dict_set(pm, "parsed", s, 0); return 0; }
char *av_strdup(const char *s) { return strdup(s); }
AVFrame *av_frame_alloc(void) { return calloc(1, sizeof(AVFrame)); }
void av_frame_free(AVFrame **f) { if (f && *f) { free(*f); *f = NULL; } }
void av_frame_unref(AVFrame *f) { (void)f; }
int av_frame_get_buffer(AVFrame *f, int a) { (void)f;(void)a; return -1; }
void av_channel_layout_default(AVChannelLayout *l, int n) { l->nb_channels = n; }
int av_channel_layout_copy(AVChannelLayout *d, const AVChannelLayout *s) { *d = *s; return 0; }
void av_channel_layout_uninit(AVChannelLayout *l) { (void)l; }
int av_samples_alloc_array_and_samples(uint8_t ***a, int *l, int c, int n, enum AVSampleFormat f, int al) { (void)a;(void)l;(void)c;(void)n;(void)f;(void)al; return -1; }
AVAudioFifo *av_audio_fifo_alloc(enum AVSampleFormat f, int c, int n) { (void)f;(void)c;(void)n; return NULL; }
void av_audio_fifo_free(AVAudioFifo *a) { (void)a; }
int av_audio_fifo_write(AVAudioFifo *a, void *const *d, int n) { (void)a;(void)d;(void)n; return -1; }
int av_audio_fifo_read(AVAudioFifo *a, void *const *d, int n) { (void)a;(void)d;(void)n; return -1; }
int av_audio_fifo_size(AVAudioFifo *a) { (void)a; return 0; }
int swr_alloc_set_opts2(SwrContext **p, const AVChannelLayout *a, enum AVSampleFormat b, int c, const AVChannelLayout *d, enum AVSampleFormat e, int f, int g, void *h) { (void)p;(void)a;(void)b;(void)c;(void)d;(void)e;(void)f;(void)g;(void)h; return -1; }
int swr_init(SwrContext *s) { (void)s; return -1; }
void swr_free(SwrContext **s) { *s = NULL; }
int swr_get_out_samples(SwrContext *s, int n) { (void)s;(void)n; return -1; }
int swr_convert(SwrContext *s, uint8_t *const *o, int oc, const uint8_t *const *i, int ic) { (void)s;(void)o;(void)oc;(void)i;(void)ic; return -1; }
const char *av_version_info(void) { return "mock"; }

// ---------------------------------------------------------------- test data
static const AVRational MS = {1, 1000}, A44 = {1, 44100};
static MPkt *gen_video(int seconds, int *n) {     // 24 fps, keyframe every 2 s, pts runs 84 ms ahead of dts (B-frame delay)
    int frames = seconds * 24; MPkt *p = calloc(frames, sizeof *p);
    for (int i = 0; i < frames; i++) {
        int64_t dts = (int64_t)(i * 1000.0 / 24 + 0.5);
        p[i] = (MPkt){0, dts + 84, dts, (i % 48 == 0) ? AV_PKT_FLAG_KEY : 0, 42};
    }
    *n = frames; return p;
}
static MPkt *gen_audio(int seconds, int64_t offset_ticks, int stream, int *n) {    // AAC: 1024 samples per packet at 44.1 kHz
    int count = (int)((int64_t)seconds * 44100 / 1024); MPkt *p = calloc(count, sizeof *p);
    for (int k = 0; k < count; k++) { int64_t t = offset_ticks + (int64_t)k * 1024; p[k] = (MPkt){stream, t, t, AV_PKT_FLAG_KEY, 1024}; }
    *n = count; return p;
}
static int64_t dts_us(const MPkt *p, const AVRational *tbs) { return av_rescale_q(p->dts, tbs[p->stream], AV_TIME_BASE_Q); }
static void sort_by_dts(MPkt *p, int n, const AVRational *tbs) {          // insertion sort (stable); portable, no qsort_r
    for (int i = 1; i < n; i++) {
        MPkt x = p[i]; int j = i - 1;
        while (j >= 0 && (dts_us(&p[j], tbs) > dts_us(&x, tbs) || (dts_us(&p[j], tbs) == dts_us(&x, tbs) && p[j].stream > x.stream))) { p[j + 1] = p[j]; j--; }
        p[j + 1] = x;
    }
}
static void add_file(const char *name, int n_streams, enum AVMediaType t0, AVRational tb0, enum AVMediaType t1, AVRational tb1,
                     int64_t start_us, int seconds, MPkt *pkts, int n) {
    MFile *f = &mfiles[n_mfiles++]; f->name = name; f->n_streams = n_streams; f->type[0] = t0; f->tb[0] = tb0;
    f->type[1] = t1; f->tb[1] = tb1; f->start_time = start_us; f->duration_us = (int64_t)seconds * 1000000; f->pkts = pkts; f->n_pkts = n;
}

// ---------------------------------------------------------------- helpers
static int failures, checks;
#define CHECK(cond, ...) do { checks++; if (!(cond)) { failures++; printf("   FAIL: "); printf(__VA_ARGS__); printf("\n"); } } while (0)
static int count_stream(int s) { int c = 0; for (int i = 0; i < n_out; i++) if (outlog[i].stream == s) c++; return c; }
static int first_of(int s) { for (int i = 0; i < n_out; i++) if (outlog[i].stream == s) return i; return -1; }
static int last_of(int s) { for (int i = n_out - 1; i >= 0; i--) if (outlog[i].stream == s) return i; return -1; }
static int64_t us_of(const Out *o) { return av_rescale_q(o->dts, MS, AV_TIME_BASE_Q); }
static int interleaved_in_time(void) { for (int i = 1; i < n_out; i++) if (us_of(&outlog[i]) < us_of(&outlog[i - 1]) - 100000) return 0; return 1; }
static const char *INPUTS2[] = {"vid", "aud"};
static int g_cancel_after, g_calls; static double g_last_fraction = -1; static int g_monotonic;
static int progress_cb(double f, void *ctx) { (void)ctx; g_calls++; if (f + 1e-9 < g_last_fraction) g_monotonic = 0; g_last_fraction = f; return g_cancel_after && g_calls >= g_cancel_after; }
static int ends_with(const char *s, const char *suffix) { size_t a = strlen(s), b = strlen(suffix); return a >= b && !strcmp(s + a - b, suffix); }

static int run(const char *const *inputs, int n_in, const char *out, double start, double end, int dv, int da, SPCtx *c) {
    SPJob j; memset(&j, 0, sizeof j); j.inputs = inputs; j.n_inputs = n_in; j.output = out; j.start_sec = start; j.end_sec = end; j.drop_video = dv; j.drop_audio = da;
    memset(c, 0, sizeof *c); c->progress_cb = progress_cb; g_calls = 0; g_last_fraction = -1; g_monotonic = 1;
    return sp_run(&j, c);
}

int main(void) {
    int n; AVRational tbs[2] = {MS, A44};
    MPkt *v = gen_video(12, &n); int nv = n; add_file("vid", 1, AVMEDIA_TYPE_VIDEO, MS, 0, MS, 0, 12, v, nv);
    MPkt *a = gen_audio(12, 0, 0, &n); int na = n; add_file("aud", 1, AVMEDIA_TYPE_AUDIO, A44, 0, MS, 0, 12, a, na);
    MPkt *mix = calloc(nv + na, sizeof *mix); memcpy(mix, v, nv * sizeof *v);
    for (int i = 0; i < na; i++) { mix[nv + i] = a[i]; mix[nv + i].stream = 1; }
    sort_by_dts(mix, nv + na, tbs);
    add_file("mixed", 2, AVMEDIA_TYPE_VIDEO, MS, AVMEDIA_TYPE_AUDIO, A44, 0, 12, mix, nv + na);
    MPkt *a2 = gen_audio(12, 309, 0, &n); int na2 = n; add_file("aud2", 1, AVMEDIA_TYPE_AUDIO, A44, 0, MS, 7007, 12, a2, na2);
    SPCtx c; int r;
    const char *mixed[] = {"mixed"}, *only_a[] = {"aud"};
    printf("data: video %d packets, audio %d packets\n", nv, na);

    printf("1) merge two files, no trim\n");
    r = run(INPUTS2, 2, "o.mp4", 0, 0, 0, 0, &c);
    CHECK(r == 0, "run returned %d (%s)", r, c.err);
    CHECK(out_n_streams == 2 && out_type[0] == AVMEDIA_TYPE_VIDEO && out_type[1] == AVMEDIA_TYPE_AUDIO, "stream layout");
    CHECK(count_stream(0) == nv && count_stream(1) == na, "counts %d/%d, expected %d/%d", count_stream(0), count_stream(1), nv, na);
    CHECK(interleaved_in_time(), "output not interleaved in time order");
    CHECK(outlog[first_of(0)].pts == 84 && outlog[first_of(0)].dts == 0, "first video timestamps untouched");
    CHECK(g_monotonic && g_calls > 0, "progress callback (%d calls)", g_calls);

    printf("2) merge two files, trim 5.3 s .. 9.0 s\n");
    r = run(INPUTS2, 2, "o.mp4", 5.3, 9.0, 0, 0, &c);
    CHECK(r == 0, "run returned %d (%s)", r, c.err);
    int exp_v = 0, exp_a = 0;
    for (int i = 0; i < nv; i++) { int64_t u = av_rescale_q(v[i].pts, MS, AV_TIME_BASE_Q); if (u >= 4084000 && u < 9000000) exp_v++; }
    for (int i = 0; i < na; i++) { int64_t u = av_rescale_q(a[i].pts, A44, AV_TIME_BASE_Q); if (u >= 4084000 && u < 9000000) exp_a++; }
    CHECK(count_stream(0) == exp_v && count_stream(1) == exp_a, "counts %d/%d, expected %d/%d", count_stream(0), count_stream(1), exp_v, exp_a);
    CHECK(outlog[first_of(0)].flags & AV_PKT_FLAG_KEY, "video must begin on a keyframe");
    CHECK(outlog[first_of(0)].pts == 0 && outlog[first_of(0)].dts == -84, "cut starts at the keyframe at 4.084 s (pts %lld dts %lld)", (long long)outlog[first_of(0)].pts, (long long)outlog[first_of(0)].dts);
    CHECK(outlog[first_of(1)].pts >= 0 && outlog[first_of(1)].pts < 24, "audio starts right at the cut (pts %lld ms)", (long long)outlog[first_of(1)].pts);
    CHECK(outlog[last_of(0)].pts < 4916 && outlog[last_of(1)].pts < 4916, "nothing after the end");
    CHECK(interleaved_in_time(), "output not interleaved");
    CHECK(g_monotonic && g_last_fraction > 0.9 && g_last_fraction < 1.0, "progress ends near 100%% (%.3f) and never goes back", g_last_fraction);

    printf("3) audio only, trim 1.0 .. 2.0 s\n");
    r = run(only_a, 1, "o.m4a", 1.0, 2.0, 0, 0, &c);
    CHECK(r == 0, "run returned %d (%s)", r, c.err);
    int exp = 0; for (int i = 0; i < na; i++) { int64_t u = av_rescale_q(a[i].pts, A44, AV_TIME_BASE_Q); if (u >= 1000000 && u < 2000000) exp++; }
    CHECK(count_stream(0) == exp, "count %d, expected %d", count_stream(0), exp);
    CHECK(outlog[first_of(0)].pts >= 0 && outlog[first_of(0)].pts < 24, "starts at 0");

    printf("4) file whose clock starts at 7.007 s, trim 1.0 .. 2.0 s\n");
    const char *only_a2[] = {"aud2"};
    r = run(only_a2, 1, "o.m4a", 1.0, 2.0, 0, 0, &c);
    exp = 0; for (int i = 0; i < na2; i++) { int64_t u = av_rescale_q(a2[i].pts, A44, AV_TIME_BASE_Q) - 7007; if (u >= 1000000 && u < 2000000) exp++; }
    CHECK(r == 0 && count_stream(0) == exp, "r=%d count %d, expected %d", r, count_stream(0), exp);

    printf("5) one file with both streams: drop video / drop audio\n");
    r = run(mixed, 1, "o.m4a", 0, 0, 1, 0, &c);
    CHECK(r == 0 && out_n_streams == 1 && out_type[0] == AVMEDIA_TYPE_AUDIO && count_stream(0) == na, "drop video");
    r = run(mixed, 1, "o.mp4", 0, 0, 0, 1, &c);
    CHECK(r == 0 && out_n_streams == 1 && out_type[0] == AVMEDIA_TYPE_VIDEO && count_stream(0) == nv, "drop audio");
    r = run(mixed, 1, "o.mp4", 0, 0, 1, 1, &c);
    CHECK(r < 0 && c.err[0], "dropping both fails with a message (\"%s\")", c.err);

    printf("6) trim a single interleaved file 5.3 .. 9.0 s\n");
    r = run(mixed, 1, "o.mp4", 5.3, 9.0, 0, 0, &c);
    CHECK(r == 0 && count_stream(0) == exp_v && count_stream(1) == exp_a, "counts %d/%d, expected %d/%d", count_stream(0), count_stream(1), exp_v, exp_a);
    CHECK(outlog[first_of(0)].flags & AV_PKT_FLAG_KEY && outlog[first_of(0)].pts == 0, "begins on the keyframe");

    printf("7) only an end time (keep the first 3 s)\n");
    r = run(mixed, 1, "o.mp4", 0, 3.0, 0, 0, &c);
    exp_v = exp_a = 0;
    for (int i = 0; i < nv; i++) if (av_rescale_q(v[i].pts, MS, AV_TIME_BASE_Q) < 3000000) exp_v++;
    for (int i = 0; i < na; i++) if (av_rescale_q(a[i].pts, A44, AV_TIME_BASE_Q) < 3000000) exp_a++;
    CHECK(r == 0 && count_stream(0) == exp_v && count_stream(1) == exp_a, "counts %d/%d expected %d/%d", count_stream(0), count_stream(1), exp_v, exp_a);

    printf("8) cancel from the progress callback\n");
    g_cancel_after = 3; r = run(INPUTS2, 2, "o.mp4", 0, 0, 0, 0, &c); g_cancel_after = 0;
    CHECK(r == 1 && c.cancelled, "cancel returns 1 (r=%d)", r);

    printf("9) missing file\n");
    const char *nope[] = {"does-not-exist"};
    r = run(nope, 1, "o.mp4", 0, 0, 0, 0, &c);
    CHECK(r < 0 && strstr(c.err, "Couldn't open"), "error is reported: \"%s\"", c.err);

    printf("10) re-encode video (fake encoder), copy audio, with a filter\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mp4";
        j.video_encoder = "fake-venc"; j.video_filter = "scale=-2:720"; j.video_bitrate_kbps = 2500;
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r == 0, "run returned %d (%s)", r, c.err);
        CHECK(count_stream(0) == nv && count_stream(1) == na, "every frame survives the decode delay + flush: %d/%d expected %d/%d", count_stream(0), count_stream(1), nv, na);
        CHECK(!strcmp(last_chain, "scale=-2:720,format=pix_fmts=yuv420p"), "filter chain: \"%s\"", last_chain);
        CHECK(strstr(last_src_args[0], "video_size=1920x1080") && strstr(last_src_args[0], "frame_rate=24/1"), "source args: %s", last_src_args[0]);
        int ordered = 1; int64_t prev = -1; for (int i = 0; i < n_out; i++) if (outlog[i].stream == 0) { if (outlog[i].pts < prev) ordered = 0; prev = outlog[i].pts; }
        CHECK(ordered, "video timestamps stay in order");
    }
    printf("11) re-encode video AND audio, fps change and audio filter\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mkv";
        j.video_encoder = "fake-venc"; j.fps = 30; j.audio_encoder = "fake-aenc"; j.audio_filter = "volume=2"; j.bitrate_kbps = 192; j.channels = 1;
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r == 0 && count_stream(0) == nv && count_stream(1) == na, "r=%d counts %d/%d expected %d/%d (%s)", r, count_stream(0), count_stream(1), nv, na, c.err);
        CHECK(strstr(last_chain, "volume=2,aformat=sample_fmts=fltp:sample_rates=44100:channel_layouts=mono"), "audio chain: \"%s\"", last_chain);
    }
    printf("12) trim 5.3 .. 9.0 s while re-encoding the video (exact cut), audio copied\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mp4";
        j.video_encoder = "fake-venc"; j.start_sec = 5.3; j.end_sec = 9.0;
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r == 0, "run returned %d (%s)", r, c.err);
        int ev = 0, ea = 0;
        for (int i = 0; i < nv; i++) { int64_t u = av_rescale_q(v[i].pts, MS, AV_TIME_BASE_Q); if (u >= 5300000 && u < 9000000) ev++; }
        for (int i = 0; i < na; i++) { int64_t u = av_rescale_q(a[i].pts, A44, AV_TIME_BASE_Q); if (u >= 5300000 && u < 9000000) ea++; }
        CHECK(count_stream(0) == ev && count_stream(1) == ea, "counts %d/%d expected %d/%d", count_stream(0), count_stream(1), ev, ea);
        CHECK(outlog[first_of(0)].pts >= 0 && outlog[first_of(0)].pts < 42, "re-encoded video starts exactly at the cut (pts %lld ms)", (long long)outlog[first_of(0)].pts);
        CHECK(outlog[last_of(0)].pts < 3700 && outlog[last_of(1)].pts < 3700, "nothing past the end");
    }
    printf("13) audio-only file: filter + re-encode goes through the filter path\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = only_a; j.n_inputs = 1; j.output = "o.m4a";
        j.audio_encoder = "fake-aenc"; j.audio_filter = "atempo=1.25";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r == 0 && count_stream(0) == na && out_n_streams == 1, "r=%d count=%d expected %d (%s)", r, count_stream(0), na, c.err);
    }
    printf("14) errors are reported, not crashed on\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mp4"; j.video_filter = "scale=-2:720";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r < 0 && strstr(c.err, "re-encoded"), "filter without encoder: \"%s\"", c.err);
        memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mp4"; j.video_encoder = "fake-venc"; j.video_filter = "BADFILTER=1";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r < 0 && strstr(c.err, "A filter couldn't be applied") && strstr(c.err, "BADFILTER"), "bad filter: \"%s\"", c.err);
        memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mp4"; j.video_encoder = "missing";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r < 0 && strstr(c.err, "isn't included in this build"), "missing encoder: \"%s\"", c.err);
        memset(&j, 0, sizeof j); j.inputs = only_a; j.n_inputs = 1; j.output = "o.mp4"; j.video_encoder = "fake-venc";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r < 0 && strstr(c.err, "no video"), "no video to convert: \"%s\"", c.err);
    }
    printf("15) cancel while re-encoding\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mp4"; j.video_encoder = "fake-venc";
        memset(&c, 0, sizeof c); c.progress_cb = progress_cb; g_calls = 0; g_cancel_after = 4; r = sp_run(&j, &c); g_cancel_after = 0;
        CHECK(r == 1 && c.cancelled, "cancel returns 1 (r=%d)", r);
    }

    printf("16) animated GIF: palette chain keeps its own pixel format (pal8)\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.gif"; j.drop_audio = 1; j.video_encoder = "gif";
        j.video_filter = "fps=15,scale=480:-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r == 0 && count_stream(0) == nv && out_n_streams == 1, "r=%d frames %d expected %d (%s)", r, count_stream(0), nv, c.err);
        CHECK(ends_with(last_chain, "paletteuse,format=pix_fmts=pal8"), "chain: \"%s\"", last_chain);
    }
    printf("17) pixel format override and encoder options\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mov"; j.video_encoder = "prores_ks";
        j.video_pix_fmt = "yuv444p10le"; j.video_opts = "profile=4444:vendor=apl0";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r == 0, "run returned %d (%s)", r, c.err);
        CHECK(ends_with(last_chain, "format=pix_fmts=yuv444p10le"), "override used: \"%s\"", last_chain);
        CHECK(strstr(last_opts, "profile=4444:vendor=apl0"), "encoder options passed on: \"%s\"", last_opts);
        memset(&j, 0, sizeof j); j.inputs = mixed; j.n_inputs = 1; j.output = "o.mov"; j.video_encoder = "prores_ks";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(ends_with(last_chain, "format=pix_fmts=yuv422p10le"), "ProRes default is 10-bit 4:2:2: \"%s\"", last_chain);
    }
    printf("18) audio encoders the simple converter doesn't know are routed through the filter path\n");
    {
        SPJob j; memset(&j, 0, sizeof j); j.inputs = only_a; j.n_inputs = 1; j.output = "o.ac3"; j.audio_encoder = "ac3"; j.bitrate_kbps = 448;
        last_chain[0] = 0;
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r == 0 && count_stream(0) == na, "r=%d count %d expected %d (%s)", r, count_stream(0), na, c.err);
        CHECK(!strcmp(last_chain, "aformat=sample_fmts=fltp:sample_rates=44100:channel_layouts=stereo"), "ac3 chain: \"%s\"", last_chain);
        memset(&j, 0, sizeof j); j.inputs = only_a; j.n_inputs = 1; j.output = "o.ogg"; j.audio_encoder = "vorbis";
        memset(&c, 0, sizeof c); r = sp_run(&j, &c);
        CHECK(r == 0 && strstr(last_opts, "strict=-2"), "native vorbis gets -strict -2: \"%s\"", last_opts);
    }
    printf("19) small decisions: encoder routing, sample rates, formats\n");
    CHECK(sp_legacy_audio_encoder("aac") && sp_legacy_audio_encoder("libmp3lame") && sp_legacy_audio_encoder("flac") && sp_legacy_audio_encoder("libopus"), "legacy set");
    CHECK(!sp_legacy_audio_encoder("ac3") && !sp_legacy_audio_encoder("vorbis") && !sp_legacy_audio_encoder("alac") && !sp_legacy_audio_encoder(NULL), "everything else uses the filter path");
    CHECK(sp_pick_rate("ac3", 44100) == 44100 && sp_pick_rate("ac3", 96000) == 48000 && sp_pick_rate("ac3", 22050) == 48000, "ac3 rates");
    CHECK(sp_pick_rate("mp2", 44100) == 44100 && sp_pick_rate("mp2", 96000) == 44100, "mp2 rates");
    CHECK(sp_pick_rate("libopus", 44100) == 48000 && sp_pick_rate("libopus", 16000) == 16000, "opus rates");
    CHECK(!strcmp(sp_audio_fmt_name("pcm_s24le"), "s32") && !strcmp(sp_audio_fmt_name("libopus"), "flt") &&
          !strcmp(sp_audio_fmt_name("vorbis"), "fltp") && !strcmp(sp_audio_fmt_name("pcm_s16be"), "s16") &&
          !strcmp(sp_audio_fmt_name("libmp3lame"), "s16p") && !strcmp(sp_audio_fmt_name("alac"), "s16p"), "sample formats");
    CHECK(!strcmp(sp_video_pix_fmt("gif"), "pal8") && !strcmp(sp_video_pix_fmt("mjpeg"), "yuvj420p") && !strcmp(sp_video_pix_fmt("libsvtav1"), "yuv420p"), "pixel formats");
    CHECK(sp_lossy("ac3") && sp_lossy("vorbis") && sp_lossy("mp2") && !sp_lossy("flac") && !sp_lossy("alac"), "which encoders take a bitrate");

    printf("\n%d checks, %d failed\n", checks, failures);
    return failures ? 1 : 0;
}
