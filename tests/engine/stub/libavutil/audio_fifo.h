#pragma once
#include "samplefmt.h"
typedef struct AVAudioFifo AVAudioFifo;
AVAudioFifo *av_audio_fifo_alloc(enum AVSampleFormat sample_fmt, int channels, int nb_samples);
void av_audio_fifo_free(AVAudioFifo *af);
int av_audio_fifo_write(AVAudioFifo *af, void * const *data, int nb_samples);
int av_audio_fifo_read(AVAudioFifo *af, void * const *data, int nb_samples);
int av_audio_fifo_size(AVAudioFifo *af);
