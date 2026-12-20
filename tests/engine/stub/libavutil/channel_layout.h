#pragma once
enum AVChannelOrder { AV_CHANNEL_ORDER_UNSPEC };
typedef struct AVChannelLayout { enum AVChannelOrder order; int nb_channels; } AVChannelLayout;
int av_channel_layout_describe(const AVChannelLayout *channel_layout, char *buf, size_t buf_size);
void av_channel_layout_default(AVChannelLayout *, int nb);
int av_channel_layout_copy(AVChannelLayout *dst, const AVChannelLayout *src);
void av_channel_layout_uninit(AVChannelLayout *);
