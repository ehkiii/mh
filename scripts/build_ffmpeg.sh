#!/usr/bin/env bash
# Builds a FULL, LGPL-only FFmpeg for iOS (device, arm64) as static libraries into ./ffmpeg-ios:
#   - every built-in decoder, encoder, muxer, demuxer, parser and filter (libavfilter, libswscale)
#   - Apple hardware codecs: h264_videotoolbox, hevc_videotoolbox (video) and AudioToolbox (audio)
#   - LAME (MP3 encoding) and libopus (Opus encoding)
# No GPL parts (no x264/x265) and no network code. The first build takes a while; CI caches the result.
#
#   FFMPEG_SERIES   release series to build (default 7.1; the newest 7.1.x is picked automatically)
#   FFMPEG_MIN_IOS  deployment target for the libraries (default 17.0)
set -euo pipefail
cd "$(dirname "$0")/.."

SERIES="${FFMPEG_SERIES:-7.1}"
MIN_IOS="${FFMPEG_MIN_IOS:-17.0}"
OUT="$PWD/ffmpeg-ios"

if [ -f "$OUT/lib/libavformat.a" ] && [ -f "$OUT/ffmpeg.xcconfig" ]; then
  echo "ffmpeg-ios already built, skipping"
  exit 0
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC_CMD="xcrun -sdk iphoneos clang"
ARCH_FLAGS="-arch arm64 -miphoneos-version-min=${MIN_IOS} -isysroot ${SDK}"
WORK="$(mktemp -d)"
JOBS="$(sysctl -n hw.ncpu)"
mkdir -p "$OUT"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------- small external codecs
# Both use autotools. Their config.guess is too old to know Apple silicon, so name the build machine.
build_autotools() {   # name  url  dir  [extra configure args...]
  local name="$1" url="$2" dir="$3"; shift 3
  cd "$WORK"
  curl -fL --retry 4 --retry-delay 3 -o "$name.tar.gz" "$url"
  tar xzf "$name.tar.gz"
  cd "$dir"
  ./configure \
    --build=x86_64-apple-darwin --host=arm-apple-darwin \
    --prefix="$OUT" --disable-shared --enable-static \
    CC="$CC_CMD" CFLAGS="$ARCH_FLAGS -O2" LDFLAGS="$ARCH_FLAGS" "$@"
  make -j"$JOBS"
  make install
}

WITH_LAME=1
if ! ( build_autotools lame "https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz" \
         lame-3.100 --disable-frontend --disable-decoder --disable-gtktest ) > "$WORK/lame.log" 2>&1; then
  echo "WARNING: LAME failed to build, continuing without MP3 encoding. End of its log:"
  tail -n 25 "$WORK/lame.log" || true
  WITH_LAME=0
fi

WITH_OPUS=1
if ! ( build_autotools opus "https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz" \
         opus-1.5.2 --disable-doc --disable-extra-programs ) > "$WORK/opus.log" 2>&1; then
  echo "WARNING: libopus failed to build, continuing without it. End of its log:"
  tail -n 25 "$WORK/opus.log" || true
  WITH_OPUS=0
fi

# ---------------------------------------------------------------------------- FFmpeg
cd "$WORK"
index="$(curl -fsSL --retry 3 https://ffmpeg.org/releases/)"
series_re="${SERIES//./\\.}"
VERSION="$(printf '%s' "$index" \
  | grep -oE "ffmpeg-${series_re}(\.[0-9]+)?\.tar\.xz" | sort -uV | tail -1 \
  | sed -E 's/^ffmpeg-(.*)\.tar\.xz$/\1/')"
[ -n "$VERSION" ] || { echo "error: no FFmpeg ${SERIES}.x release found on ffmpeg.org" >&2; exit 1; }
curl -fL --retry 4 --retry-delay 3 -o ffmpeg.tar.xz "https://ffmpeg.org/releases/ffmpeg-${VERSION}.tar.xz"
tar xf ffmpeg.tar.xz
cd "ffmpeg-${VERSION}"
SRC="$PWD"

export PKG_CONFIG_LIBDIR="$OUT/lib/pkgconfig"     # find only the libraries we just built, never the Mac's

# build_ffmpeg <asm: on|off> <external libs: yes|no>
build_ffmpeg() {
  local asm="$1" ext="$2"
  cd "$SRC"
  make distclean >/dev/null 2>&1 || true
  local args=(
    --prefix="$OUT"
    --enable-cross-compile --target-os=darwin --arch=arm64
    --cc="$CC_CMD"
    --extra-cflags="$ARCH_FLAGS -I$OUT/include"
    --extra-ldflags="$ARCH_FLAGS -L$OUT/lib"
    --enable-static --disable-shared --enable-pic
    --disable-programs --disable-doc --disable-debug
    --disable-autodetect --enable-zlib --enable-iconv
    --enable-videotoolbox --enable-audiotoolbox
    --disable-avdevice     # capture devices: macOS-only code (AudioDeviceID...) that can't compile for iOS
    --disable-network
  )
  [ "$asm" = off ] && args+=(--disable-asm)
  if [ "$ext" = yes ]; then
    [ "$WITH_LAME" = 1 ] && args+=(--enable-libmp3lame)
    [ "$WITH_OPUS" = 1 ] && args+=(--enable-libopus)
  fi
  echo "==== FFmpeg ${VERSION}: asm=${asm}, external codecs=${ext} (LAME ${WITH_LAME}, Opus ${WITH_OPUS})"
  if ! ./configure "${args[@]}"; then
    echo "---- ./configure failed. End of ffbuild/config.log:"
    tail -n 60 ffbuild/config.log || true
    return 1
  fi
  if ! make -j"$JOBS" > "$WORK/make.log" 2>&1; then
    echo "---- make failed. First compiler errors:"
    grep -m 12 -B1 -A4 -E "error:|Error [0-9]" "$WORK/make.log" || tail -n 40 "$WORK/make.log"
    return 1
  fi
  make install > "$WORK/install.log" 2>&1 || { tail -n 30 "$WORK/install.log"; return 1; }
}

if   build_ffmpeg on  yes; then USED_EXT=yes
elif build_ffmpeg off yes; then USED_EXT=yes
elif build_ffmpeg off no;  then USED_EXT=no
else echo "error: FFmpeg could not be built in any configuration" >&2; exit 1
fi

# ---------------------------------------------------------------------------- tell Xcode how to link it
LIBS="-lavfilter -lavformat -lavcodec -lswscale -lswresample -lavutil"
if [ "$USED_EXT" = yes ]; then
  [ "$WITH_LAME" = 1 ] && LIBS="$LIBS -lmp3lame"
  [ "$WITH_OPUS" = 1 ] && LIBS="$LIBS -lopus"
fi
cat > "$OUT/ffmpeg.xcconfig" <<XCCONFIG
// Generated by scripts/build_ffmpeg.sh (FFmpeg ${VERSION}, LAME ${WITH_LAME}, Opus ${WITH_OPUS}, external codecs ${USED_EXT})
HEADER_SEARCH_PATHS = \$(inherited) \$(SRCROOT)/ffmpeg-ios/include
LIBRARY_SEARCH_PATHS = \$(inherited) \$(SRCROOT)/ffmpeg-ios/lib
OTHER_LDFLAGS = \$(inherited) ${LIBS} -lz -liconv -framework VideoToolbox -framework AudioToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation
XCCONFIG

echo "---- built:"
ls -la "$OUT/lib"/*.a
lipo -archs "$OUT/lib/libavformat.a"
grep -E "^#define CONFIG_(H264_VIDEOTOOLBOX|HEVC_VIDEOTOOLBOX|LIBMP3LAME|LIBOPUS|AAC)_ENCODER " "$SRC/config.h" || true
echo "OK: FFmpeg ${VERSION} ready in ffmpeg-ios/"
