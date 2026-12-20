#pragma once
#include <stdint.h>
#include "channel_layout.h"
enum AVSampleFormat { AV_SAMPLE_FMT_S16, AV_SAMPLE_FMT_S16P, AV_SAMPLE_FMT_FLTP };
const char *av_get_sample_fmt_name(enum AVSampleFormat sample_fmt);
int av_samples_alloc_array_and_samples(uint8_t ***audio_data, int *linesize, int nb_channels, int nb_samples, enum AVSampleFormat fmt, int align);
