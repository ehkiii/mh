#!/usr/bin/env bash
# Runs the REAL engine code (the C part of ObjC/SPFFmpeg.m) against a mock of the libav API.
# The mock models files as timestamped packets, so merge / trim / re-encode / cancel logic really executes,
# under AddressSanitizer + UndefinedBehaviorSanitizer. It cannot check FFmpeg's real signatures or real codecs.
# Needs gcc or clang (Linux or macOS) and python3.   Run:  bash tests/engine/run.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

HERE="$HERE" WORK="$WORK" python3 - <<'EOF'
import os
s = open(os.path.join(os.environ['HERE'], '../../ObjC/SPFFmpeg.m')).read()
a = s.index('#if SP_HAS_FFMPEG\n\n// ====')
b = s.index('static int sp_trampoline')
head = """#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/mathematics.h>
#include <libavutil/mem.h>
#include <libavutil/pixdesc.h>
#include <libavutil/samplefmt.h>
#include <libavutil/time.h>
#include <libswresample/swresample.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
"""
open(os.path.join(os.environ['WORK'], 'engine.c'), 'w').write(head + s[a + len('#if SP_HAS_FFMPEG\n'):b])
EOF

CC="${CC:-cc}"
echo "== syntax check with all warnings"
$CC -std=gnu11 -fsyntax-only -Wall -Wextra -Wshadow -Wno-unused-parameter -I"$HERE/stub" "$WORK/engine.c"
echo "== mock tests (ASan + UBSan)"
$CC -std=gnu11 -g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer \
    -Wall -Wextra -Wno-implicit-function-declaration -Wno-unused-function -Wno-unused-parameter \
    -I"$WORK" -I"$HERE/stub" "$HERE/mock_test.c" -o "$WORK/mock_test"
ASAN_OPTIONS=detect_leaks=0 "$WORK/mock_test"
