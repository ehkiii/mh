#pragma once
#include "../libavutil/channel_layout.h"
#include "../libavutil/samplefmt.h"
typedef struct SwrContext SwrContext;
int swr_alloc_set_opts2(SwrContext **ps, const AVChannelLayout *out_ch_layout, enum AVSampleFormat out_sample_fmt, int out_sample_rate, const AVChannelLayout *in_ch_layout, enum AVSampleFormat in_sample_fmt, int in_sample_rate, int log_offset, void *log_ctx);
int swr_init(SwrContext *s); void swr_free(SwrContext **s);
int swr_get_out_samples(SwrContext *s, int in_samples);
int swr_convert(SwrContext *s, uint8_t * const *out, int out_count, const uint8_t * const *in, int in_count);
