#!/usr/bin/env bash
# Builds a FULL FFmpeg for iOS (device, arm64) as static libraries into ./ffmpeg-ios:
#   - every built-in decoder, encoder, muxer, demuxer, parser and filter (libavfilter, libswscale)
#   - Apple hardware codecs: h264_videotoolbox, hevc_videotoolbox (video) and AudioToolbox (audio)
#   - audio:  LAME (MP3), libopus, libvorbis, libspeex, TwoLAME (MP2), OpenCORE AMR-NB/WB
#   - video:  libvpx (VP8/VP9), SVT-AV1 (AV1 encode), dav1d (fast AV1 decode), libtheora
#   - images: libwebp (WebP), OpenJPEG (JPEG 2000)
#   - GPL extras (on by default, see FFMPEG_GPL): x264 (H.264) and x265 (HEVC) software encoders
# No network code. The first build takes a while; CI caches the result. Every extra library is built on
# its own: if one fails, the rest still work and that codec is simply not offered.
#
#   FFMPEG_SERIES   release series to build (default 7.1; the newest 7.1.x is picked automatically)
#   FFMPEG_MIN_IOS  deployment target for the libraries (default 17.0)
#   FFMPEG_GPL      1 (default) = also build x264/x265 and enable FFmpeg's GPL/version3 parts. Fine for a
#                   personal sideloaded app; set 0 for an LGPL-only build you could redistribute.
set -euo pipefail
cd "$(dirname "$0")/.."

SERIES="${FFMPEG_SERIES:-7.1}"
MIN_IOS="${FFMPEG_MIN_IOS:-17.0}"
OUT="$PWD/ffmpeg-ios"

if [ -f "$OUT/lib/libavformat.a" ] && [ -f "$OUT/ffmpeg.xcconfig" ]; then
  echo "ffmpeg-ios already built, skipping"
  exit 0
fi

GPL="${FFMPEG_GPL:-1}"

for tool in pkg-config cmake meson ninja; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "installing $tool"
    brew install "$([ "$tool" = pkg-config ] && echo pkgconf || echo "$tool")" || echo "WARNING: could not install $tool"
  fi
done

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
  curl -fL --retry 4 --retry-delay 3 -o "$name.tar.gz" "$url" || return 1
  tar xzf "$name.tar.gz" || return 1
  cd "$dir" || return 1
  ./configure \
    --build=x86_64-apple-darwin --host=arm-apple-darwin \
    --prefix="$OUT" --disable-shared --enable-static \
    CC="$CC_CMD" CFLAGS="$ARCH_FLAGS -O2" LDFLAGS="$ARCH_FLAGS" "$@" || return 1
  make -j"$JOBS" || return 1
  make install || return 1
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

# libvpx: VP8 and VP9. "arm64-darwin-gcc" is libvpx's own iOS device target (see build/make/iosbuild.sh).
build_vpx() {
  cd "$WORK"
  local got=0
  for v in 1.15.2 1.15.1 1.15.0 1.14.1; do
    if curl -fL --retry 3 --retry-delay 3 -o vpx.tar.gz "https://github.com/webmproject/libvpx/archive/refs/tags/v${v}.tar.gz"; then
      got=1; break
    fi
  done
  [ "$got" = 1 ] || return 1
  mkdir vpx-src && tar xzf vpx.tar.gz -C vpx-src --strip-components=1
  cd vpx-src
  ./configure --prefix="$OUT" --target=arm64-darwin-gcc \
    --enable-static --disable-shared --enable-pic --enable-vp8 --enable-vp9 \
    --disable-examples --disable-tools --disable-docs --disable-unit-tests --disable-install-bins \
    --extra-cflags="-miphoneos-version-min=${MIN_IOS}"
  make -j"$JOBS"
  make install
}

# SVT-AV1: AV1 encoder (BSD licence plus the AOM patent licence)
build_svtav1() {
  cd "$WORK"
  local got=0
  for v in 3.1.2 3.1.1 3.1.0 3.0.2; do
    if curl -fL --retry 3 --retry-delay 3 -o svt.tar.gz "https://gitlab.com/AOMediaCodec/SVT-AV1/-/archive/v${v}/SVT-AV1-v${v}.tar.gz"; then
      got=1; break
    fi
  done
  [ "$got" = 1 ] || return 1
  mkdir svt-src && tar xzf svt.tar.gz -C svt-src --strip-components=1
  cmake -S svt-src -B svt-build -G "Unix Makefiles" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$OUT" \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_APPS=OFF -DBUILD_DEC=OFF -DBUILD_TESTING=OFF \
    -DENABLE_SVE=OFF -DENABLE_SVE2=OFF
  cmake --build svt-build -j"$JOBS"
  cmake --install svt-build
}

WITH_VPX=1
if ! ( build_vpx ) > "$WORK/vpx.log" 2>&1; then
  echo "WARNING: libvpx (VP8/VP9) failed to build, continuing without it. End of its log:"
  tail -n 25 "$WORK/vpx.log" || true
  WITH_VPX=0
fi

WITH_SVT=1
if ! ( build_svtav1 ) > "$WORK/svt.log" 2>&1; then
  echo "WARNING: SVT-AV1 failed to build, continuing without AV1 encoding. End of its log:"
  tail -n 25 "$WORK/svt.log" || true
  WITH_SVT=0
fi

# ---------------------------------------------------------------------------- more codecs
# Each one is optional: a failure prints a warning and that codec is simply left out.
export PKG_CONFIG_LIBDIR="$OUT/lib/pkgconfig"     # find only the libraries we build, never the Mac's

fetch_first() {   # outfile url [url...]  (first URL that downloads wins)
  local out="$1"; shift
  local u
  for u in "$@"; do
    if curl -fL --retry 3 --retry-delay 3 -o "$out" "$u"; then return 0; fi
  done
  return 1
}

cmake_ios() {   # srcdir builddir [extra cmake args...]
  local src="$1" bld="$2"; shift 2
  cmake -S "$src" -B "$bld" -G "Unix Makefiles" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$OUT" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_SHARED_LIBS=OFF "$@"
  cmake --build "$bld" -j"$JOBS"
  cmake --install "$bld"
}

# Runs a build function, logs it, and sets WITH_<NAME>=1 or 0.
try_lib() {   # NAME  description  function
  local name="$1" what="$2" fn="$3" rc
  set +e                                         # (set -e is ignored inside "if (...)", so run it plainly)
  ( set -e; "$fn" ) > "$WORK/$name.log" 2>&1
  rc=$?
  set -e
  if [ "$rc" = 0 ]; then
    eval "WITH_$name=1"
  else
    echo "WARNING: $what failed to build, continuing without it. End of its log:"
    tail -n 25 "$WORK/$name.log" || true
    eval "WITH_$name=0"
  fi
}

# Ogg + Vorbis + Theora (Xiph). Vorbis and Theora both need libogg.
build_ogg()    { build_autotools ogg "https://downloads.xiph.org/releases/ogg/libogg-1.3.5.tar.gz" libogg-1.3.5; }
build_vorbis() {
  build_autotools vorbis "https://downloads.xiph.org/releases/vorbis/libvorbis-1.3.7.tar.gz" libvorbis-1.3.7 \
    --with-ogg="$OUT" --disable-examples --disable-docs --disable-oggtest
}
build_theora() {
  local ver
  for ver in 1.2.0 1.1.1; do
    if build_autotools theora "https://downloads.xiph.org/releases/theora/libtheora-${ver}.tar.gz" "libtheora-${ver}" \
         --with-ogg="$OUT" --with-vorbis="$OUT" --disable-examples --disable-spec --disable-doc \
         --disable-oggtest --disable-vorbistest --disable-sdltest --disable-asm; then
      return 0
    fi
  done
  return 1
}
build_speex()  {
  build_autotools speex "https://downloads.xiph.org/releases/speex/speex-1.2.1.tar.gz" speex-1.2.1 --disable-binaries
}
build_twolame() {
  build_autotools twolame "https://github.com/njh/twolame/releases/download/0.4.0/twolame-0.4.0.tar.gz" twolame-0.4.0 \
    --disable-sndfile
}
build_amr() {
  build_autotools amr "https://downloads.sourceforge.net/project/opencore-amr/opencore-amr/opencore-amr-0.1.6.tar.gz" \
    opencore-amr-0.1.6 --disable-examples
}

build_webp() {
  cd "$WORK"
  fetch_first webp.tar.gz "https://github.com/webmproject/libwebp/archive/refs/tags/v1.5.0.tar.gz" \
                          "https://github.com/webmproject/libwebp/archive/refs/tags/v1.4.0.tar.gz" || return 1
  mkdir webp-src && tar xzf webp.tar.gz -C webp-src --strip-components=1
  cmake_ios webp-src webp-build \
    -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF -DWEBP_BUILD_GIF2WEBP=OFF \
    -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF \
    -DWEBP_BUILD_EXTRAS=OFF
}

build_openjpeg() {
  cd "$WORK"
  fetch_first ojp.tar.gz "https://github.com/uclouvain/openjpeg/archive/refs/tags/v2.5.3.tar.gz" \
                         "https://github.com/uclouvain/openjpeg/archive/refs/tags/v2.5.2.tar.gz" || return 1
  mkdir ojp-src && tar xzf ojp.tar.gz -C ojp-src --strip-components=1
  cmake_ios ojp-src ojp-build -DBUILD_CODEC=OFF -DBUILD_TESTING=OFF -DBUILD_DOC=OFF \
    -DBUILD_PKGCONFIG_FILES=ON -DBUILD_STATIC_LIBS=ON
}

# dav1d: the fast AV1 *decoder* (FFmpeg's own AV1 decoder only works with hardware decoding).
build_dav1d() {
  cd "$WORK"
  fetch_first dav1d.tar.gz \
    "https://code.videolan.org/videolan/dav1d/-/archive/1.5.1/dav1d-1.5.1.tar.gz" \
    "https://code.videolan.org/videolan/dav1d/-/archive/1.5.0/dav1d-1.5.0.tar.gz" \
    "https://code.videolan.org/videolan/dav1d/-/archive/1.4.3/dav1d-1.4.3.tar.gz" || return 1
  mkdir dav1d-src && tar xzf dav1d.tar.gz -C dav1d-src --strip-components=1
  cat > dav1d-cross.txt <<CROSS
[binaries]
c = ['xcrun', '-sdk', 'iphoneos', 'clang']
ar = ['xcrun', '-sdk', 'iphoneos', 'ar']
strip = ['xcrun', '-sdk', 'iphoneos', 'strip']

[built-in options]
c_args = ['-arch', 'arm64', '-miphoneos-version-min=${MIN_IOS}', '-isysroot', '${SDK}']
c_link_args = ['-arch', 'arm64', '-miphoneos-version-min=${MIN_IOS}', '-isysroot', '${SDK}']

[host_machine]
system = 'darwin'
subsystem = 'ios'
kernel = 'xnu'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
CROSS
  meson setup dav1d-build dav1d-src --cross-file dav1d-cross.txt --prefix="$OUT" --libdir=lib \
    --default-library=static --buildtype=release -Denable_tools=false -Denable_tests=false -Denable_examples=false
  ninja -C dav1d-build
  ninja -C dav1d-build install
}

# GPL software encoders. Skipped when FFMPEG_GPL=0.
build_x264() {
  cd "$WORK"
  fetch_first x264.tar.gz "https://code.videolan.org/videolan/x264/-/archive/stable/x264-stable.tar.gz" || return 1
  mkdir x264-src && tar xzf x264.tar.gz -C x264-src --strip-components=1
  cd x264-src
  CC="$CC_CMD" ./configure --prefix="$OUT" --host=aarch64-apple-darwin \
    --enable-static --enable-pic --disable-cli --disable-opencl --disable-avs --disable-swscale \
    --disable-lavf --disable-ffms --disable-gpac --disable-lsmash --bit-depth=all \
    --extra-cflags="$ARCH_FLAGS" --extra-ldflags="$ARCH_FLAGS" --extra-asflags="$ARCH_FLAGS"
  make -j"$JOBS"
  make install
}

build_x265() {
  cd "$WORK"
  fetch_first x265.tar.gz "https://bitbucket.org/multicoreware/x265_git/downloads/x265_4.1.tar.gz" \
                          "https://github.com/videolan/x265/archive/refs/tags/4.1.tar.gz" || return 1
  mkdir x265-src && tar xzf x265.tar.gz -C x265-src --strip-components=1
  # Assembly is off on purpose: x265's ARM assembly is written for Linux and is a common iOS build breaker.
  cmake_ios x265-src/source x265-build -DCMAKE_SYSTEM_PROCESSOR=aarch64 -DENABLE_SHARED=OFF -DENABLE_CLI=OFF \
    -DENABLE_ASSEMBLY=OFF -DENABLE_LIBNUMA=OFF
}

WITH_OGG=0; WITH_VORBIS=0; WITH_THEORA=0
try_lib OGG    "libogg"             build_ogg
if [ "$WITH_OGG" = 1 ]; then
  try_lib VORBIS "libvorbis (Vorbis)" build_vorbis
  try_lib THEORA "libtheora (Theora)" build_theora
fi
try_lib SPEEX    "libspeex (Speex)"        build_speex
try_lib TWOLAME  "TwoLAME (MP2 encoding)"  build_twolame
try_lib AMR      "OpenCORE AMR"            build_amr
try_lib WEBP     "libwebp (WebP)"          build_webp
try_lib OPENJPEG "OpenJPEG (JPEG 2000)"    build_openjpeg
try_lib DAV1D    "dav1d (AV1 decoding)"    build_dav1d
WITH_X264=0; WITH_X265=0
if [ "$GPL" = 1 ]; then
  try_lib X264 "x264 (H.264 software encoder)" build_x264
  try_lib X265 "x265 (HEVC software encoder)"  build_x265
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

# External libraries grouped in tiers, so a fallback can drop the newest ones first:
#   base = LAME + Opus      core = base + VPx + SVT-AV1 (the original set)      all = core + everything else
ext_enabled() {   # tier  lib  -> success if this library is part of the tier and was built
  local tier="$1" lib="$2" built=0
  eval "built=\${WITH_${lib}:-0}"
  [ "$built" = 1 ] || return 1
  case "$lib" in
    LAME|OPUS)        [ "$tier" != no ] ;;
    VPX|SVT)          [ "$tier" = core ] || [ "$tier" = all ] ;;
    *)                [ "$tier" = all ] ;;
  esac
}

# build_ffmpeg <asm: on|off> <external libs: all|core|base|no>
build_ffmpeg() {
  local asm="$1" ext="$2"
  cd "$SRC"
  make distclean >/dev/null 2>&1 || true
  local cflags="$ARCH_FLAGS -I$OUT/include"
  ext_enabled "$ext" TWOLAME && cflags="$cflags -DLIBTWOLAME_STATIC"
  local args=(
    --prefix="$OUT"
    --enable-cross-compile --target-os=darwin --arch=arm64
    --cc="$CC_CMD"
    --extra-cflags="$cflags"
    --extra-ldflags="$ARCH_FLAGS -L$OUT/lib"
    --enable-static --disable-shared --enable-pic
    --disable-programs --disable-doc --disable-debug
    --disable-autodetect --enable-zlib --enable-iconv
    --enable-videotoolbox --enable-audiotoolbox
    --disable-avdevice     # capture devices: macOS-only code (AudioDeviceID...) that can't compile for iOS
    --disable-network
  )
  [ "$asm" = off ] && args+=(--disable-asm)
  [ "$ext" = all ] && args+=(--pkg-config-flags=--static)    # static libs need their own dependencies listed
  ext_enabled "$ext" LAME     && args+=(--enable-libmp3lame)
  ext_enabled "$ext" OPUS     && args+=(--enable-libopus)
  ext_enabled "$ext" VPX      && args+=(--enable-libvpx)
  ext_enabled "$ext" SVT      && args+=(--enable-libsvtav1)
  ext_enabled "$ext" VORBIS   && args+=(--enable-libvorbis)
  ext_enabled "$ext" THEORA   && args+=(--enable-libtheora)
  ext_enabled "$ext" SPEEX    && args+=(--enable-libspeex)
  ext_enabled "$ext" TWOLAME  && args+=(--enable-libtwolame)
  ext_enabled "$ext" AMR      && args+=(--enable-libopencore-amrnb --enable-libopencore-amrwb --enable-version3)
  ext_enabled "$ext" WEBP     && args+=(--enable-libwebp)
  ext_enabled "$ext" OPENJPEG && args+=(--enable-libopenjpeg)
  ext_enabled "$ext" DAV1D    && args+=(--enable-libdav1d)
  ext_enabled "$ext" X264     && args+=(--enable-gpl --enable-libx264)
  ext_enabled "$ext" X265     && args+=(--enable-gpl --enable-libx265)
  echo "==== FFmpeg ${VERSION}: asm=${asm}, external codecs=${ext}"
  echo "     built libs: LAME ${WITH_LAME} Opus ${WITH_OPUS} VPx ${WITH_VPX} SVT-AV1 ${WITH_SVT} Vorbis ${WITH_VORBIS} Theora ${WITH_THEORA}" \
       "Speex ${WITH_SPEEX} TwoLAME ${WITH_TWOLAME} AMR ${WITH_AMR} WebP ${WITH_WEBP} OpenJPEG ${WITH_OPENJPEG} dav1d ${WITH_DAV1D} x264 ${WITH_X264} x265 ${WITH_X265}"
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

# Try the richest build first; each fallback drops something that could be the problem.
if   build_ffmpeg on  all;  then USED_EXT=all
elif build_ffmpeg off all;  then USED_EXT=all
elif build_ffmpeg off core; then USED_EXT=core
elif build_ffmpeg off base; then USED_EXT=base
elif build_ffmpeg off no;   then USED_EXT=no
else echo "error: FFmpeg could not be built in any configuration" >&2; exit 1
fi

# ---------------------------------------------------------------------------- tell Xcode how to link it
LIBS="-lavfilter -lavformat -lavcodec -lswscale -lswresample -lavutil"
USED_LIST=""
add_lib() {   # LIB  linker flags...
  local lib="$1"; shift
  if ext_enabled "$USED_EXT" "$lib"; then
    LIBS="$LIBS $*"
    USED_LIST="$USED_LIST $lib"
  fi
}
add_lib LAME     -lmp3lame
add_lib OPUS     -lopus
add_lib VPX      -lvpx
add_lib SVT      -lSvtAv1Enc
add_lib VORBIS   -lvorbisenc -lvorbis
add_lib THEORA   -ltheoraenc -ltheoradec
if ext_enabled "$USED_EXT" VORBIS || ext_enabled "$USED_EXT" THEORA; then LIBS="$LIBS -logg"; fi
add_lib SPEEX    -lspeex
add_lib TWOLAME  -ltwolame
add_lib AMR      -lopencore-amrnb -lopencore-amrwb
add_lib WEBP     -lwebpmux -lwebp -lsharpyuv
add_lib OPENJPEG -lopenjp2
add_lib DAV1D    -ldav1d
add_lib X264     -lx264
add_lib X265     -lx265 -lc++
LICENCE="LGPL"
if grep -q "^#define FFMPEG_LICENSE \"GPL" "$SRC/config.h" 2>/dev/null; then LICENCE="GPL"; fi
cat > "$OUT/ffmpeg.xcconfig" <<XCCONFIG
// Generated by scripts/build_ffmpeg.sh (FFmpeg ${VERSION}, ${LICENCE}, libraries:${USED_LIST:- none})
HEADER_SEARCH_PATHS = \$(inherited) \$(SRCROOT)/ffmpeg-ios/include
LIBRARY_SEARCH_PATHS = \$(inherited) \$(SRCROOT)/ffmpeg-ios/lib
OTHER_LDFLAGS = \$(inherited) ${LIBS} -lz -liconv -lm -framework VideoToolbox -framework AudioToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation
XCCONFIG

echo "---- built:"
ls -la "$OUT/lib"/*.a
lipo -archs "$OUT/lib/libavformat.a"
grep -E "^#define CONFIG_(H264_VIDEOTOOLBOX|HEVC_VIDEOTOOLBOX|LIBMP3LAME|LIBOPUS|LIBVPX_VP9|LIBSVTAV1|LIBVORBIS|LIBTHEORA|LIBSPEEX|LIBTWOLAME|LIBOPENCORE_AMRNB|LIBWEBP|LIBOPENJPEG|LIBX264|LIBX265|PRORES_KS|AAC)_ENCODER |^#define CONFIG_LIBDAV1D_DECODER " "$SRC/config.h" || true
echo "OK: FFmpeg ${VERSION} (${LICENCE}) ready in ffmpeg-ios/ with:${USED_LIST:- no external libraries}"
