#pragma once
#include "avfilter.h"
#include "../libavcodec/avcodec.h"
#define AV_BUFFERSRC_FLAG_PUSH 4
int av_buffersrc_add_frame_flags(AVFilterContext *buffer_src, AVFrame *frame, int flags);
