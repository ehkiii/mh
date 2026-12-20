#pragma once
#include "avfilter.h"
#include "../libavcodec/avcodec.h"
int av_buffersink_get_frame(AVFilterContext *ctx, AVFrame *frame);
AVRational av_buffersink_get_time_base(const AVFilterContext *ctx);
int av_buffersink_get_format(const AVFilterContext *ctx);
AVRational av_buffersink_get_frame_rate(const AVFilterContext *ctx);
int av_buffersink_get_w(const AVFilterContext *ctx);
int av_buffersink_get_h(const AVFilterContext *ctx);
AVRational av_buffersink_get_sample_aspect_ratio(const AVFilterContext *ctx);
int av_buffersink_get_sample_rate(const AVFilterContext *ctx);
int av_buffersink_get_ch_layout(const AVFilterContext *ctx, AVChannelLayout *ch_layout);
void av_buffersink_set_frame_size(AVFilterContext *ctx, unsigned frame_size);
