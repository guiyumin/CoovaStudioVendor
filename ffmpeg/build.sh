#!/usr/bin/env bash
# Builds static ffmpeg + ffprobe for macOS (Apple silicon) from pinned upstream sources.
#
#   ffmpeg/build.sh          # everything: fetch, build every library, build ffmpeg, check, package
#   ffmpeg/build.sh x265     # a single step: fetch x264 x265 libvpx dav1d svtav1 ogg vorbis opus lame ffmpeg ffprobe check package
#
# Output goes to dist/ffmpeg/ (see README.md); intermediate files live in work/ffmpeg/.
# Everything below the "pinned versions" block is mechanism. To upgrade anything, only that block changes.
set -euo pipefail

# ---- pinned versions ------------------------------------------------------------------
FFMPEG_VERSION="9.0.3"
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"
FFMPEG_SHA256="ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da" # signed by the FFmpeg release key FCF986EA15E6E293A5644F10B4322F04D67658D8

X264_GIT="https://code.videolan.org/videolan/x264.git"
X264_COMMIT="b35605ace3ddf7c1a5d67a2eb553f034aef41d55" # head of the "stable" branch, 2026-09-07

X265_VERSION="4.2"
X265_URL="https://bitbucket.org/multicoreware/x265_git/downloads/x265_$X265_VERSION.tar.gz"
X265_SHA256="40b1ea0453e0309f0eba934e0ddf533f8f6295966679e8894e8f1c1c8d5e1210"

LIBVPX_VERSION="1.17.0"
LIBVPX_GIT="https://github.com/webmproject/libvpx.git"
LIBVPX_COMMIT="6df3ec34557879fff673706f4a1d9fbd0f3a6f0e" # tag v1.17.0

SVTAV1_VERSION="4.2.0"
SVTAV1_GIT="https://gitlab.com/AOMediaCodec/SVT-AV1.git"
SVTAV1_COMMIT="9292ec8e32bce26f781f277ec8739b53426c4300" # tag v4.2.0

DAV1D_VERSION="1.5.4"
DAV1D_URL="https://downloads.videolan.org/pub/videolan/dav1d/$DAV1D_VERSION/dav1d-$DAV1D_VERSION.tar.xz"
DAV1D_SHA256="686616b7c69eb88d44459391ab25cac13b6647a3b288835c5784e71c1514a5c5"

OPUS_VERSION="1.6.1"
OPUS_URL="https://downloads.xiph.org/releases/opus/opus-$OPUS_VERSION.tar.gz"
OPUS_SHA256="6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"

OGG_VERSION="1.3.6"
OGG_URL="https://downloads.xiph.org/releases/ogg/libogg-$OGG_VERSION.tar.xz"
OGG_SHA256="5c8253428e181840cd20d41f3ca16557a9cc04bad4a3d04cce84808677fa1061"

VORBIS_VERSION="1.3.7"
VORBIS_URL="https://downloads.xiph.org/releases/vorbis/libvorbis-$VORBIS_VERSION.tar.xz"
VORBIS_SHA256="b33cc4934322bcbf6efcbacf49e3ca01aadbea4114ec9589d1b1e9d20f72954b"

LAME_VERSION="4.0"
LAME_URL="https://downloads.sourceforge.net/project/lame/lame/$LAME_VERSION/lame-$LAME_VERSION.tar.gz"
LAME_SHA256="3df5124d5ad3a98312ffd7ba6a9b36230e4f8a3e66d3ce0f425e336c32d216eb"

MACOS_MIN="12.0" # oldest macOS the binaries run on; keep in sync with the app's LSMinimumSystemVersion
ARCH="arm64"
# ---------------------------------------------------------------------------------------

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/work/ffmpeg"
DOWNLOADS="$WORK/downloads"
SRC="$WORK/src"
PREFIX="$WORK/prefix" # static libraries land here
OUT="$WORK/out"       # ffmpeg's own install prefix
LOGS="$WORK/logs"
DIST="$ROOT/dist/ffmpeg"
JOBS="$(sysctl -n hw.ncpu)"
mkdir -p "$DOWNLOADS" "$SRC" "$PREFIX" "$LOGS"

export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN"
export CC=clang CXX=clang++
export CFLAGS="-arch $ARCH -mmacosx-version-min=$MACOS_MIN -O2 -fPIC -I$PREFIX/include"
export CXXFLAGS="$CFLAGS"
export LDFLAGS="-arch $ARCH -mmacosx-version-min=$MACOS_MIN -L$PREFIX/lib"
# Only our own prefix is visible to pkg-config, so nothing installed by Homebrew can leak in.
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
unset PKG_CONFIG_PATH

# Shared by the two builds: everything that reads and decodes.
FFMPEG_COMMON=(
  --prefix="$OUT"
  --arch="$ARCH" --cc=clang
  --enable-gpl
  --enable-static --disable-shared
  --pkg-config-flags=--static
  --extra-cflags="-I$PREFIX/include"
  --extra-ldflags="-L$PREFIX/lib"
  --enable-libvpx --enable-libdav1d --enable-libopus --enable-libvorbis
  --enable-videotoolbox --enable-audiotoolbox
  --disable-sdl2 --disable-ffplay --disable-doc --disable-debug
  # The app reads and writes files on the disk and pipes of its own, nothing else: without the
  # network protocols (http, tcp, rtmp …) no file it is given can make either program reach out.
  --disable-network
)
# ffmpeg: all of it, the encoders and the libraries that only encode included.
FFMPEG_CONFIGURE=(
  "${FFMPEG_COMMON[@]}"
  --extra-libs=-lc++ # x265 is C++
  --enable-libx264 --enable-libx265 --enable-libsvtav1 --enable-libmp3lame
  --disable-ffprobe
)
# ffprobe only reads: the same decoders and demuxers, but no encoders, no muxers and none of the
# encoder-only libraries, which static linking would otherwise put into it too (a third its size).
FFPROBE_CONFIGURE=(
  "${FFMPEG_COMMON[@]}"
  --disable-ffmpeg
  --disable-encoders --disable-muxers
)

# ---- helpers ---------------------------------------------------------------------------

log() { printf '\n==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required: brew install $2"; }
sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }

# Download (if needed) and verify one tarball; prints its path.
fetch_tarball() { # url expected-sha256
  local url=$1 expected=$2 file="$DOWNLOADS/$(basename "$1")" actual
  [ -n "$expected" ] || die "no SHA-256 pinned for $url"
  if [ ! -f "$file" ] || [ "$(sha256 "$file")" != "$expected" ]; then
    log "downloading $(basename "$url")"
    curl -fL --retry 3 -o "$file.tmp" "$url"
    mv "$file.tmp" "$file"
  fi
  actual=$(sha256 "$file")
  [ "$actual" = "$expected" ] || die "SHA-256 mismatch for $file: expected $expected, got $actual"
  echo "$file"
}

# Fresh extraction of a tarball into a directory, dropping the top-level folder.
extract() { # tarball dest
  rm -rf "$2"
  mkdir -p "$2"
  tar -xf "$1" -C "$2" --strip-components=1
}

# Check out exactly one commit (no branch or tag can move it later).
fetch_git() { # name url commit
  local name=$1 url=$2 commit=$3 dir="$SRC/$1"
  [ -n "$commit" ] || die "no commit pinned for $name"
  if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ]; then
    return
  fi
  log "cloning $name @ $commit"
  rm -rf "$dir"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" remote add origin "$url"
  git -C "$dir" fetch -q --depth 1 origin "$commit"
  git -C "$dir" checkout -q FETCH_HEAD
  [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ] || die "$name: checked-out commit is not $commit"
}

# Run a build function in a subshell with its output in a log file; show the tail on failure.
run_logged() { # name function
  local name=$1 status
  log "building $name  (log: work/ffmpeg/logs/$name.log)"
  set +e
  ( set -e; "$2" ) >"$LOGS/$name.log" 2>&1
  status=$?
  set -e
  if [ "$status" -ne 0 ]; then
    echo "--- $name failed (exit $status); last 60 lines of $LOGS/$name.log ---" >&2
    tail -60 "$LOGS/$name.log" >&2
    if [ -f "$WORK/build-$name/ffbuild/config.log" ]; then
      echo "--- last 40 lines of ffbuild/config.log ---" >&2
      tail -40 "$WORK/build-$name/ffbuild/config.log" >&2
    fi
    exit 1
  fi
}

built() { [ -f "$PREFIX/.built-$1" ]; }

# Build one library unless a stamp says this exact version is already in $PREFIX.
lib() { # name version build-function
  [ -d "$SRC/$1" ] || die "no source for $1 in work/ffmpeg/src: run 'ffmpeg/build.sh fetch' first"
  if built "$1-$2"; then
    log "$1 $2 already built, skipping"
    return
  fi
  run_logged "$1" "$3"
  touch "$PREFIX/.built-$1-$2"
}

# ---- steps ------------------------------------------------------------------------------

step_fetch() {
  need cmake cmake; need meson meson; need ninja ninja; need pkg-config pkgconf
  extract "$(fetch_tarball "$FFMPEG_URL" "$FFMPEG_SHA256")" "$SRC/ffmpeg"
  extract "$(fetch_tarball "$X265_URL" "$X265_SHA256")" "$SRC/x265"
  extract "$(fetch_tarball "$DAV1D_URL" "$DAV1D_SHA256")" "$SRC/dav1d"
  extract "$(fetch_tarball "$OPUS_URL" "$OPUS_SHA256")" "$SRC/opus"
  extract "$(fetch_tarball "$OGG_URL" "$OGG_SHA256")" "$SRC/ogg"
  extract "$(fetch_tarball "$VORBIS_URL" "$VORBIS_SHA256")" "$SRC/vorbis"
  extract "$(fetch_tarball "$LAME_URL" "$LAME_SHA256")" "$SRC/lame"
  fetch_git x264 "$X264_GIT" "$X264_COMMIT"
  fetch_git libvpx "$LIBVPX_GIT" "$LIBVPX_COMMIT"
  fetch_git svtav1 "$SVTAV1_GIT" "$SVTAV1_COMMIT"
  log "all sources fetched and verified"
}

build_x264() {
  cd "$SRC/x264"
  ./configure --prefix="$PREFIX" --enable-static --disable-shared --enable-pic \
    --disable-cli --disable-lavf --disable-swscale --disable-avs --disable-ffms --disable-gpac --disable-lsmash \
    --bit-depth=all --chroma-format=all
  make -j"$JOBS"
  make install
}

build_x265() {
  cd "$SRC/x265"
  # 8, 10 and 12 bits in one library, x265's own multilib recipe (build/linux/multilib.sh): the
  # 10- and 12-bit encoders are built without the public API and linked into the 8-bit one, which
  # picks by the bit depth asked for. Neon, DotProd and I8MM are chosen at run time; no SVE.
  local common=(
    -G Ninja -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN"
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    -DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_PIC=ON
    -DENABLE_SVE=OFF -DENABLE_SVE2=OFF
  )
  rm -rf build build-10 build-12
  cmake -S source -B build-12 "${common[@]}" -DHIGH_BIT_DEPTH=ON -DMAIN12=ON -DEXPORT_C_API=OFF
  ninja -C build-12
  cmake -S source -B build-10 "${common[@]}" -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF
  ninja -C build-10
  mkdir -p build
  cp build-10/libx265.a build/libx265_main10.a
  cp build-12/libx265.a build/libx265_main12.a
  cmake -S source -B build "${common[@]}" -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DEXTRA_LIB="x265_main10.a;x265_main12.a" -DEXTRA_LINK_FLAGS=-L. -DLINKED_10BIT=ON -DLINKED_12BIT=ON
  ninja -C build
  ninja -C build install
  # The installed library becomes all three together.
  libtool -static -o "$PREFIX/lib/libx265.a" build/libx265.a build/libx265_main10.a build/libx265_main12.a
}

build_libvpx() {
  cd "$SRC/libvpx"
  ./configure --prefix="$PREFIX" --target=arm64-darwin21-gcc \
    --disable-shared --enable-static --enable-pic \
    --disable-examples --disable-tools --disable-docs --disable-unit-tests \
    --enable-vp9-highbitdepth
  make -j"$JOBS"
  make install
}

build_dav1d() {
  cd "$SRC/dav1d"
  meson setup build --prefix="$PREFIX" --libdir=lib --buildtype=release --default-library=static \
    -Denable_tools=false -Denable_tests=false -Denable_examples=false
  ninja -C build
  ninja -C build install
}

build_svtav1() {
  cd "$SRC/svtav1"
  # AV1 encoding. Neon, DotProd and I8MM are picked at run time (sysctl), so M1 is safe; Apple
  # silicon has no SVE, so that code is left out. No link-time optimisation in a static library.
  cmake -S . -B build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_APPS=OFF -DBUILD_TESTING=OFF \
    -DENABLE_SVE=OFF -DENABLE_SVE2=OFF -DSVT_AV1_LTO=OFF -DNATIVE=OFF -DEXCLUDE_HASH=ON
  ninja -C build
  ninja -C build install
}

build_ogg() {
  cd "$SRC/ogg"
  ./configure --prefix="$PREFIX" --disable-shared --enable-static
  make -j"$JOBS"
  make install
}

build_vorbis() {
  cd "$SRC/vorbis"
  # Its configure adds -force_cpusubtype_ALL on Darwin; Xcode 26's linker rejects that flag.
  find . \( -name configure -o -name Makefile.in \) -exec sed -i '' 's/-force_cpusubtype_ALL//g' {} +
  ./configure --prefix="$PREFIX" --disable-shared --enable-static --disable-docs --disable-examples --disable-oggtest
  make -j"$JOBS"
  make install
}

build_opus() {
  cd "$SRC/opus"
  ./configure --prefix="$PREFIX" --disable-shared --enable-static --disable-doc --disable-extra-programs
  make -j"$JOBS"
  make install
}

build_lame() {
  cd "$SRC/lame"
  # Encoder only: the decoder would want libmpg123 since LAME 3.101.
  ./configure --prefix="$PREFIX" --disable-shared --enable-static --disable-frontend --disable-gtktest --disable-decoder
  make -j"$JOBS"
  make install
}

# Both are built outside the source tree, each in a folder of its own.
build_ffmpeg() {
  rm -rf "$OUT" "$WORK/build-ffmpeg"
  mkdir -p "$WORK/build-ffmpeg"
  cd "$WORK/build-ffmpeg"
  "$SRC/ffmpeg/configure" "${FFMPEG_CONFIGURE[@]}"
  make -j"$JOBS"
  make install
}

build_ffprobe() {
  rm -rf "$WORK/build-ffprobe"
  mkdir -p "$WORK/build-ffprobe"
  cd "$WORK/build-ffprobe"
  "$SRC/ffmpeg/configure" "${FFPROBE_CONFIGURE[@]}"
  make -j"$JOBS"
  install -m 755 ffprobe "$OUT/bin/ffprobe"
}

# What a program decodes: its list of decoders, as `ffmpeg -decoders` prints it.
decoder_list() {
  "$1" -hide_banner -decoders 2>/dev/null | awk 'seen { print } /^ ------/ { seen = 1 }'
}

step_check() {
  local bin deps bad tmp
  log "checking the binaries"
  for bin in ffmpeg ffprobe; do
    deps=$(otool -L "$OUT/bin/$bin" | tail -n +2 | awk '{print $1}')
    bad=$(printf '%s\n' "$deps" | grep -vE '^(/usr/lib/|/System/Library/)' || true)
    [ -z "$bad" ] || die "$bin links libraries that are not part of macOS:
$bad"
    printf '  %s %s, %s dynamic libraries, all from macOS\n' "$bin" \
      "$("$OUT/bin/$bin" -version | head -1 | cut -d' ' -f3)" "$(printf '%s\n' "$deps" | wc -l | tr -d ' ')"
  done
  local encoders decoders x265 e d
  encoders=$("$OUT/bin/ffmpeg" -hide_banner -encoders 2>/dev/null)
  decoders=$("$OUT/bin/ffmpeg" -hide_banner -decoders 2>/dev/null)
  x265=$("$OUT/bin/ffmpeg" -hide_banner -h encoder=libx265 2>/dev/null)
  # Here-strings, not pipes: with pipefail, grep -q leaving early would fail the writer.
  for e in libx264 libx265 libvpx libvpx-vp9 libsvtav1 libopus libvorbis libmp3lame aac h264_videotoolbox hevc_videotoolbox; do
    grep -qw -- "$e" <<<"$encoders" || die "encoder $e is missing"
  done
  for d in libdav1d h264 hevc vp9 aac mp3 opus vorbis; do
    grep -qw -- "$d" <<<"$decoders" || die "decoder $d is missing"
  done
  grep -q 'yuv420p10le.*yuv420p12le' <<<"$x265" || die "libx265 takes no 10- and 12-bit pictures"
  echo "  all expected encoders and decoders present"
  # ffprobe has no encoders, and exactly ffmpeg's decoders: the app asks ffprobe what ffmpeg can
  # decode.
  local probe_encoders
  probe_encoders=$("$OUT/bin/ffprobe" -hide_banner -encoders 2>/dev/null | awk 'seen { print } /^ ------/ { seen = 1 }')
  [ -z "$probe_encoders" ] || die "ffprobe has encoders:
$probe_encoders"
  diff <(decoder_list "$OUT/bin/ffmpeg") <(decoder_list "$OUT/bin/ffprobe") >&2 \
    || die "ffprobe does not decode exactly what ffmpeg decodes (above: < ffmpeg, > ffprobe)"
  printf '  ffprobe: no encoders, the same %s decoders as ffmpeg\n' "$(decoder_list "$OUT/bin/ffprobe" | wc -l | tr -d ' ')"
  # Files and pipes, and no way onto a network, in either program.
  local protocols p
  for bin in ffmpeg ffprobe; do
    protocols=$("$OUT/bin/$bin" -hide_banner -protocols 2>/dev/null)
    for p in file pipe; do
      grep -qw -- "$p" <<<"$protocols" || die "$bin lacks the protocol $p"
    done
    for p in http https tcp udp tls rtmp rtp ftp; do
      ! grep -qw -- "$p" <<<"$protocols" || die "$bin has the network protocol $p"
    done
  done
  echo "  files and pipes only: no network protocols"
  # Smoke test: one second of test video + tone through x264/aac, probe it, then x265 (8, 10 and
  # 12 bits), vp9, av1, mp3 and opus.
  tmp=$(mktemp -d)
  "$OUT/bin/ffmpeg" -hide_banner -loglevel error -y \
    -f lavfi -i testsrc2=size=320x240:rate=30:duration=1 -f lavfi -i sine=frequency=440:duration=1 \
    -c:v libx264 -preset ultrafast -c:a aac "$tmp/test.mp4"
  printf '  probe: %s\n' "$("$OUT/bin/ffprobe" -v error -show_entries stream=codec_name -of csv=p=0 "$tmp/test.mp4" | tr '\n' ' ')"
  "$OUT/bin/ffmpeg" -hide_banner -loglevel error -i "$tmp/test.mp4" -c:v libx265 -preset ultrafast -f null -
  "$OUT/bin/ffmpeg" -hide_banner -loglevel error -i "$tmp/test.mp4" -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -f null -
  "$OUT/bin/ffmpeg" -hide_banner -loglevel error -i "$tmp/test.mp4" -c:v libx265 -preset ultrafast -pix_fmt yuv420p12le -f null -
  "$OUT/bin/ffmpeg" -hide_banner -loglevel error -i "$tmp/test.mp4" -c:v libvpx-vp9 -deadline realtime -f null -
  "$OUT/bin/ffmpeg" -hide_banner -loglevel error -i "$tmp/test.mp4" -c:v libsvtav1 -preset 12 -f null -
  "$OUT/bin/ffmpeg" -hide_banner -loglevel error -i "$tmp/test.mp4" -c:a libmp3lame -f null -
  "$OUT/bin/ffmpeg" -hide_banner -loglevel error -i "$tmp/test.mp4" -c:a libopus -f null -
  rm -rf "$tmp"
  echo "  smoke test passed"
}

write_build_info() {
  cat <<INFO
ffmpeg $FFMPEG_VERSION, static build for macOS $ARCH (runs on macOS $MACOS_MIN and newer)
built $(date -u +%Y-%m-%dT%H:%M:%SZ) on macOS $(sw_vers -productVersion), $(xcodebuild -version 2>/dev/null | head -1 | tr -d '\n'), $(clang --version | head -1)
license: GPL v2 or later (--enable-gpl; no nonfree components)

libraries (all statically linked):
  x264     git $X264_COMMIT (stable branch)
  x265     $X265_VERSION (8, 10 and 12-bit)
  libvpx   $LIBVPX_VERSION (git $LIBVPX_COMMIT)
  dav1d    $DAV1D_VERSION
  SVT-AV1  $SVTAV1_VERSION (git $SVTAV1_COMMIT)
  opus     $OPUS_VERSION
  libogg   $OGG_VERSION
  libvorbis $VORBIS_VERSION
  lame     $LAME_VERSION
  VideoToolbox / AudioToolbox from the macOS SDK

ffprobe is built on its own, with ffmpeg's decoders and demuxers but no encoders or muxers.

configure (ffmpeg):
  ./configure ${FFMPEG_CONFIGURE[*]}

configure (ffprobe):
  ./configure ${FFPROBE_CONFIGURE[*]}
INFO
}

step_package() {
  local name="ffmpeg-$FFMPEG_VERSION-macos-$ARCH" stage="$WORK/stage" url
  rm -rf "$DIST" "$stage"
  mkdir -p "$DIST/sources" "$stage"
  cp "$OUT/bin/ffmpeg" "$OUT/bin/ffprobe" "$SRC/ffmpeg/COPYING.GPLv2" "$stage/"
  write_build_info > "$stage/BUILD-INFO.txt"
  cp "$stage/BUILD-INFO.txt" "$DIST/"
  tar -czf "$DIST/$name.tar.gz" -C "$stage" ffmpeg ffprobe COPYING.GPLv2 BUILD-INFO.txt
  # Ship exactly the sources that were built, as the GPL asks.
  for url in "$FFMPEG_URL" "$X265_URL" "$DAV1D_URL" "$OPUS_URL" "$OGG_URL" "$VORBIS_URL" "$LAME_URL"; do
    cp "$DOWNLOADS/$(basename "$url")" "$DIST/sources/"
  done
  git -C "$SRC/x264" archive --format=tar.gz --prefix="x264-$X264_COMMIT/" -o "$DIST/sources/x264-$X264_COMMIT.tar.gz" HEAD
  git -C "$SRC/libvpx" archive --format=tar.gz --prefix="libvpx-$LIBVPX_VERSION/" -o "$DIST/sources/libvpx-$LIBVPX_VERSION.tar.gz" HEAD
  git -C "$SRC/svtav1" archive --format=tar.gz --prefix="SVT-AV1-$SVTAV1_VERSION/" -o "$DIST/sources/SVT-AV1-$SVTAV1_VERSION.tar.gz" HEAD
  (cd "$DIST" && shasum -a 256 "$name.tar.gz" sources/* > SHA256SUMS)
  log "done: $DIST"
  ls -la "$DIST" | tail -n +2 | awk '{print "  " $NF, $5}'
  cat "$DIST/SHA256SUMS" | head -1
}

# ---- main --------------------------------------------------------------------------------

ALL_STEPS="fetch x264 x265 libvpx dav1d svtav1 ogg vorbis opus lame ffmpeg ffprobe check package"
for step in ${*:-$ALL_STEPS}; do
  case $step in
    fetch)   step_fetch ;;
    x264)    lib x264   "$X264_COMMIT"    build_x264 ;;
    x265)    lib x265   "$X265_VERSION-multilib" build_x265 ;;
    libvpx)  lib libvpx "$LIBVPX_VERSION" build_libvpx ;;
    dav1d)   lib dav1d  "$DAV1D_VERSION"  build_dav1d ;;
    svtav1)  lib svtav1 "$SVTAV1_VERSION" build_svtav1 ;;
    ogg)     lib ogg    "$OGG_VERSION"    build_ogg ;;
    vorbis)  lib vorbis "$VORBIS_VERSION" build_vorbis ;;
    opus)    lib opus   "$OPUS_VERSION"   build_opus ;;
    lame)    lib lame   "$LAME_VERSION"   build_lame ;;
    ffmpeg)  run_logged ffmpeg build_ffmpeg ;;
    ffprobe) run_logged ffprobe build_ffprobe ;;
    check)   step_check ;;
    package) step_package ;;
    *) die "unknown step: $step (valid: $ALL_STEPS)" ;;
  esac
done
