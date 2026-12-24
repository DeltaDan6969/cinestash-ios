#!/usr/bin/env bash
# Builds Vendor/FFAudio.framework: the FFmpeg parts Cinestash Player uses (LGPL 2.1, no GPL parts)
# plus the wrappers in Vendor/FFAudio, as one dynamic framework for iOS devices (arm64):
# TrueHD/DTS and other audio, image subtitles, other containers (AVI, TS…) and video decoders.
# The app loads it at runtime and builds without it (those formats then can't play).
#
#   scripts/build-ffaudio.sh            # iOS (needs Xcode)
#   FFAUDIO_TV=1 scripts/build-ffaudio.sh     # Apple TV, as Vendor/FFAudio-tvOS/FFAudio.framework
#   FFAUDIO_HOST=1 scripts/build-ffaudio.sh   # this machine, for testing the wrapper
set -euo pipefail

FFMPEG_VERSION="${FFMPEG_VERSION:-7.1.1}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${FFAUDIO_WORK:-$ROOT/build/ffaudio}"
OUT="$ROOT/Vendor/FFAudio.framework"
MIN_IOS=17.0
SDK_NAME=iphoneos; PLATFORM=iPhoneOS; MIN_FLAG=-miphoneos-version-min; NAME=ios
if [ "${FFAUDIO_TV:-0}" = "1" ]; then
  OUT="$ROOT/Vendor/FFAudio-tvOS/FFAudio.framework"
  SDK_NAME=appletvos; PLATFORM=AppleTVOS; MIN_FLAG=-mtvos-version-min; NAME=tvos
fi
mkdir -p "$WORK"
cd "$WORK"

if [ ! -d "FFmpeg-n$FFMPEG_VERSION" ]; then
  git -c advice.detachedHead=false clone -q --depth 1 --branch "n$FFMPEG_VERSION" \
    https://github.com/FFmpeg/FFmpeg.git "FFmpeg-n$FFMPEG_VERSION"
fi
SRC="$WORK/FFmpeg-n$FFMPEG_VERSION"
# A cached build made with a different list of parts is thrown away.
CONFIG_ID="$(cksum < "$ROOT/scripts/build-ffaudio.sh" | cut -d' ' -f1)"
if [ "$(cat "$WORK/config-id" 2>/dev/null)" != "$CONFIG_ID" ]; then
  rm -rf "$WORK/host" "$WORK/ios-arm64" "$WORK/tvos-arm64"
  echo "$CONFIG_ID" > "$WORK/config-id"
fi

# Everything Cinestash Player decodes or reads with FFmpeg (all LGPL; no GPL parts are enabled).
AUDIO=truehd,mlp,dca,flac,opus,vorbis,mp3,mp3float,mp2,mp2float,mp1,alac,aac,aac_latm,ac3,eac3,wmav1,wmav2,wmapro
AUDIO=$AUDIO,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_s32be,pcm_f32le,pcm_f32be,pcm_f64le,pcm_f64be
AUDIO=$AUDIO,pcm_u8,pcm_bluray,pcm_dvd
VIDEO=h264,hevc,mpeg1video,mpeg2video,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,h263,flv,vc1,wmv1,wmv2,wmv3,vp8,vp9,mjpeg,theora
SUBTITLES=pgssub,dvdsub,dvbsub
DEMUXERS=avi,mpegts,mpegtsraw,mpegps,mpegvideo,matroska,mov,flv,asf,ogg,wav,w64,flac,mp3,aac,ac3,eac3,dts,truehd,h264,hevc,m4v,vc1,ivf
PARSERS=h264,hevc,mpegvideo,mpeg4video,vc1,vp8,vp9,aac,aac_latm,ac3,dca,mlp,mpegaudio,flac,opus,vorbis,dvdsub,dvbsub,h263,mjpeg

COMMON=(
  --disable-everything --disable-programs --disable-doc --disable-debug
  --disable-avdevice --disable-avfilter --disable-network
  --disable-autodetect --disable-iconv
  --enable-static --disable-shared --enable-pic
  --enable-avformat --enable-swscale --enable-swresample
  --enable-decoder="$AUDIO,$VIDEO,$SUBTITLES" --enable-demuxer="$DEMUXERS" --enable-parser="$PARSERS"
)

if [ "${FFAUDIO_HOST:-0}" = "1" ]; then
  PREFIX="$WORK/host"
  if [ ! -f "$PREFIX/lib/libavcodec.a" ]; then
    rm -rf "$WORK/build-host" && mkdir -p "$WORK/build-host" && cd "$WORK/build-host"
    "$SRC/configure" --prefix="$PREFIX" "${COMMON[@]}"
    make -j"$(nproc)" >/dev/null && make install >/dev/null
  fi
  cc -O2 -shared -fPIC -fvisibility=hidden -I"$PREFIX/include" "$ROOT/Vendor/FFAudio/ffaudio.c" \
     "$ROOT/Vendor/FFAudio/ffmedia.c" -Wl,--whole-archive "$PREFIX/lib/libavformat.a" "$PREFIX/lib/libavcodec.a" \
     "$PREFIX/lib/libswscale.a" "$PREFIX/lib/libswresample.a" "$PREFIX/lib/libavutil.a" -Wl,--no-whole-archive \
     -Wl,-Bsymbolic -lm -lpthread -o "$WORK/libffaudio.so"
  echo "Built $WORK/libffaudio.so"
  exit 0
fi

SDK="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
CC="$(xcrun --sdk "$SDK_NAME" -f clang)"
FLAGS="-arch arm64 -isysroot $SDK $MIN_FLAG=$MIN_IOS"
PREFIX="$WORK/$NAME-arm64"
build_ios() {
  rm -rf "$WORK/build-$NAME" "$PREFIX" && mkdir -p "$WORK/build-$NAME" && cd "$WORK/build-$NAME"
  "$SRC/configure" --prefix="$PREFIX" "${COMMON[@]}" "$@" \
    --enable-videotoolbox \
    --enable-hwaccel=h264_videotoolbox,hevc_videotoolbox,mpeg1_videotoolbox,mpeg2_videotoolbox,mpeg4_videotoolbox,vp9_videotoolbox \
    --enable-cross-compile --target-os=darwin --arch=aarch64 \
    --cc="$CC" --as="$CC" --sysroot="$SDK" \
    --extra-cflags="$FLAGS" --extra-ldflags="$FLAGS" >/dev/null \
    && make -j"$(sysctl -n hw.ncpu)" >/dev/null && make install >/dev/null
}
if [ ! -f "$PREFIX/lib/libavcodec.a" ]; then
  # The ARM assembly is faster; plain C is the fallback if this toolchain won't take it.
  build_ios || { echo "Retrying without assembly"; build_ios --disable-asm; } \
    || { echo "Retrying without VideoToolbox"; build_ios --disable-asm --disable-videotoolbox --disable-hwaccels; }
fi

rm -rf "$OUT" && mkdir -p "$OUT"
# Only our own functions are exported, so FFmpeg's symbols can't clash with another library's.
cat > "$WORK/exports.txt" <<'SYMS'
_ffa_version
_ffa_open
_ffa_decode
_ffa_flush
_ffa_close
_ffa_open_codec
_ffa_decode_codec
_ffa_flush_codec
_ffa_close_codec
_ffs_open
_ffs_decode
_ffs_rect
_ffs_canvas
_ffs_flush
_ffs_close
_ffd_open
_ffd_format
_ffd_streams
_ffd_duration
_ffd_stream
_ffd_read
_ffd_seek
_ffd_close
_ffv_open
_ffv_send
_ffv_frame
_ffv_copy
_ffv_is_hardware
_ffv_effort
_ffv_flush
_ffv_close
SYMS
"$CC" $FLAGS -O2 -dynamiclib -fvisibility=hidden -I"$PREFIX/include" "$ROOT/Vendor/FFAudio/ffaudio.c" \
  "$ROOT/Vendor/FFAudio/ffmedia.c" -Wl,-all_load "$PREFIX/lib/libavformat.a" "$PREFIX/lib/libavcodec.a" \
  "$PREFIX/lib/libswscale.a" "$PREFIX/lib/libswresample.a" "$PREFIX/lib/libavutil.a" \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation \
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
  <key>CFBundleSupportedPlatforms</key><array><string>$PLATFORM</string></array>
  <key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict>
</plist>
PLIST
xcrun --sdk "$SDK_NAME" -f strip >/dev/null && xcrun strip -x "$OUT/FFAudio"
echo "Built $OUT ($(du -h "$OUT/FFAudio" | cut -f1))"
