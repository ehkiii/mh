#!/usr/bin/env bash
# Builds OpenSSL + libtorrent (static, iOS arm64) into ./torrent-ios. Boost is used headers-only.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$PWD/torrent-ios"
[ -f "$OUT/torrent.xcconfig" ] && { echo "libtorrent already built"; exit 0; }
LT=2.0.11; BOOST=1.86.0; SSL=3.0.15
command -v cmake >/dev/null || brew install cmake
work="$(mktemp -d)"; cd "$work"
get() { curl -fsSL --retry 3 "$1" | tar -xz; }
get "https://archives.boost.io/release/$BOOST/source/boost_${BOOST//./_}.tar.gz"
get "https://github.com/openssl/openssl/releases/download/openssl-$SSL/openssl-$SSL.tar.gz"
get "https://github.com/arvidn/libtorrent/releases/download/v$LT/libtorrent-rasterbar-$LT.tar.gz"
mkdir -p "$OUT/include"
cp -R "boost_${BOOST//./_}/boost" "$OUT/include/"

(cd "openssl-$SSL"
 ./Configure ios64-xcrun no-shared no-tests -miphoneos-version-min=26.0 --prefix="$OUT" --libdir=lib
 make -j"$(sysctl -n hw.ncpu)" build_libs
 make install_dev)

cmake -S "libtorrent-rasterbar-$LT" -B lt-build \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DCMAKE_CXX_STANDARD=17 \
  -DCMAKE_INSTALL_PREFIX="$OUT" -DCMAKE_INSTALL_LIBDIR=lib \
  -DCMAKE_POLICY_DEFAULT_CMP0167=OLD -DBoost_INCLUDE_DIR="$OUT/include" \
  -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH \
  -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH \
  -DOPENSSL_ROOT_DIR="$OUT" -DOPENSSL_INCLUDE_DIR="$OUT/include" \
  -DOPENSSL_CRYPTO_LIBRARY="$OUT/lib/libcrypto.a" -DOPENSSL_SSL_LIBRARY="$OUT/lib/libssl.a"
cmake --build lt-build -j"$(sysctl -n hw.ncpu)"
cmake --install lt-build

# the app must compile with the same defines as the library
defines="$(grep '^Cflags:' "$OUT/lib/pkgconfig/libtorrent-rasterbar.pc" | tr ' ' '\n' | grep '^-D' | tr '\n' ' ')"
cat > "$OUT/torrent.xcconfig" <<X
TORRENT_HEADERS = "$OUT/include"
TORRENT_DEFINES = $defines
TORRENT_LDFLAGS = "$OUT/lib/libtorrent-rasterbar.a" "$OUT/lib/libssl.a" "$OUT/lib/libcrypto.a" -lc++ -framework SystemConfiguration -framework CoreFoundation
X
echo "OK: libtorrent $LT ready"
