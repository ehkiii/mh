#pragma once
typedef struct AVDictionary AVDictionary;
#define AV_DICT_IGNORE_SUFFIX 2
typedef struct AVDictionaryEntry { char *key; char *value; } AVDictionaryEntry;
AVDictionaryEntry *av_dict_get(const AVDictionary *m, const char *key, const AVDictionaryEntry *prev, int flags);
int av_dict_parse_string(AVDictionary **pm, const char *str, const char *key_val_sep, const char *pairs_sep, int flags);
int av_dict_copy(AVDictionary **dst, const AVDictionary *src, int flags);
int av_dict_set(AVDictionary **pm, const char *key, const char *value, int flags);
void av_dict_free(AVDictionary **m);
