#pragma once
#include "../libavutil/avutil.h"
#include "../libavutil/dict.h"
typedef struct AVFilter AVFilter;
typedef struct AVFilterContext AVFilterContext;
typedef struct AVFilterGraph AVFilterGraph;
typedef struct AVFilterInOut { char *name; AVFilterContext *filter_ctx; int pad_idx; struct AVFilterInOut *next; } AVFilterInOut;
const AVFilter *avfilter_get_by_name(const char *name);
AVFilterGraph *avfilter_graph_alloc(void);
void avfilter_graph_free(AVFilterGraph **graph);
int avfilter_graph_create_filter(AVFilterContext **filt_ctx, const AVFilter *filt, const char *name, const char *args, void *opaque, AVFilterGraph *graph_ctx);
int avfilter_graph_parse_ptr(AVFilterGraph *graph, const char *filters, AVFilterInOut **inputs, AVFilterInOut **outputs, void *log_ctx);
int avfilter_graph_config(AVFilterGraph *graphctx, void *log_ctx);
AVFilterInOut *avfilter_inout_alloc(void);
void avfilter_inout_free(AVFilterInOut **inout);
