#!/usr/bin/env bash
# Builds Vendor/FFAudio.framework: FFmpeg's TrueHD/MLP and DTS audio decoders (LGPL 2.1, no GPL
# parts) plus Vendor/FFAudio/ffaudio.c, as one dynamic framework for iOS devices (arm64).
# Cinestash Player loads it at runtime to play TrueHD and DTS soundtracks; the app builds and
# runs without it (those tracks then go to another player).
#
#   scripts/build-ffaudio.sh            # iOS (needs Xcode)
#   FFAUDIO_HOST=1 scripts/build-ffaudio.sh   # this machine, for testing the wrapper
set -euo pipefail

FFMPEG_VERSION="${FFMPEG_VERSION:-7.1.1}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${FFAUDIO_WORK:-$ROOT/build/ffaudio}"
OUT="$ROOT/Vendor/FFAudio.framework"
MIN_IOS=17.0
mkdir -p "$WORK"
cd "$WORK"

if [ ! -d "FFmpeg-n$FFMPEG_VERSION" ]; then
  git -c advice.detachedHead=false clone -q --depth 1 --branch "n$FFMPEG_VERSION" \
    https://github.com/FFmpeg/FFmpeg.git "FFmpeg-n$FFMPEG_VERSION"
fi
SRC="$WORK/FFmpeg-n$FFMPEG_VERSION"

COMMON=(
  --disable-everything --disable-programs --disable-doc --disable-debug
  --disable-avdevice --disable-avformat --disable-swscale --disable-swresample
  --disable-avfilter --disable-network --disable-autodetect --disable-iconv
  --enable-static --disable-shared --enable-pic
  --enable-decoder=truehd,mlp,dca --enable-parser=mlp,dca
)

if [ "${FFAUDIO_HOST:-0}" = "1" ]; then
  PREFIX="$WORK/host"
  if [ ! -f "$PREFIX/lib/libavcodec.a" ]; then
    rm -rf "$WORK/build-host" && mkdir -p "$WORK/build-host" && cd "$WORK/build-host"
    "$SRC/configure" --prefix="$PREFIX" "${COMMON[@]}"
    make -j"$(nproc)" >/dev/null && make install >/dev/null
  fi
  cc -O2 -shared -fPIC -fvisibility=hidden -I"$PREFIX/include" "$ROOT/Vendor/FFAudio/ffaudio.c" \
     -Wl,--whole-archive "$PREFIX/lib/libavcodec.a" "$PREFIX/lib/libavutil.a" -Wl,--no-whole-archive \
     -Wl,-Bsymbolic -lm -o "$WORK/libffaudio.so"
  echo "Built $WORK/libffaudio.so"
  exit 0
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos -f clang)"
FLAGS="-arch arm64 -isysroot $SDK -miphoneos-version-min=$MIN_IOS"
PREFIX="$WORK/ios-arm64"
build_ios() {
  rm -rf "$WORK/build-ios" "$PREFIX" && mkdir -p "$WORK/build-ios" && cd "$WORK/build-ios"
  "$SRC/configure" --prefix="$PREFIX" "${COMMON[@]}" "$@" \
    --enable-cross-compile --target-os=darwin --arch=aarch64 \
    --cc="$CC" --as="$CC" --sysroot="$SDK" \
    --extra-cflags="$FLAGS" --extra-ldflags="$FLAGS" >/dev/null \
    && make -j"$(sysctl -n hw.ncpu)" >/dev/null && make install >/dev/null
}
if [ ! -f "$PREFIX/lib/libavcodec.a" ]; then
  # The ARM assembly is faster; plain C is the fallback if this toolchain won't take it.
  build_ios || { echo "Retrying without assembly"; build_ios --disable-asm; }
fi

rm -rf "$OUT" && mkdir -p "$OUT"
# Only ffa_* is exported, so these FFmpeg symbols never meet VLCKit's own copy of FFmpeg.
cat > "$WORK/exports.txt" <<'SYMS'
_ffa_version
_ffa_open
_ffa_decode
_ffa_flush
_ffa_close
SYMS
"$CC" $FLAGS -O2 -dynamiclib -fvisibility=hidden -I"$PREFIX/include" "$ROOT/Vendor/FFAudio/ffaudio.c" \
  -Wl,-all_load "$PREFIX/lib/libavcodec.a" "$PREFIX/lib/libavutil.a" \
  -Wl,-exported_symbols_list,"$WORK/exports.txt" \
  -install_name @rpath/FFAudio.framework/FFAudio -o "$OUT/FFAudio"
cat > "$OUT/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>FFAudio</string>
  <key>CFBundleIdentifier</key><string>com.cinestash.ffaudio</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>FFAudio</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$FFMPEG_VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
  <key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict>
</plist>
PLIST
xcrun --sdk iphoneos -f strip >/dev/null && xcrun strip -x "$OUT/FFAudio"
echo "Built $OUT ($(du -h "$OUT/FFAudio" | cut -f1))"
