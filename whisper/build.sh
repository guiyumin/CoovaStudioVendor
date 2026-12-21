#!/usr/bin/env bash
# Builds whisper.cpp for macOS (Apple silicon) from pinned sources, as static libraries: the speech
# recognition of the app's plugin coova-whisper (plugins/whisper in the app repository), which
# links them. Beside them goes the speech finder whisper.cpp reads (Silero VAD in ggml form), which
# the plugin compiles into itself; the model that hears is no part of this: the app downloads it.
#
#   whisper/build.sh           # everything: fetch, build, check, package
#   whisper/build.sh build     # a single step: fetch build check package
#
# Output goes to dist/whisper/ (see README.md); intermediate files live in work/whisper/.
# Everything below the "pinned versions" block is mechanism. To upgrade, only that block changes
# (README.md, "Upgrading whisper.cpp").
set -euo pipefail

# ---- pinned versions ------------------------------------------------------------------
WHISPER_VERSION="1.9.6"
WHISPER_GIT="https://github.com/ggml-org/whisper.cpp.git"
WHISPER_COMMIT="96ec4d9823e9d0211944172da35f9f29134af990" # tag v1.9.6, 2026-11-23; ggml is in the same tree
# The speech finder: Silero VAD 6.2 in ggml form, as whisper.cpp's own project publishes it on
# Hugging Face (ggml-org/whisper-vad), at a revision of that repository.
VAD_FILE="ggml-silero-v6.2.0.bin"
VAD_URL="https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/$VAD_FILE"
VAD_SHA256="2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"
# Its licence, from Silero VAD's own repository at the tag v6.2 (the Hugging Face repository only
# names it, "license: mit").
SILERO_LICENSE_URL="https://raw.githubusercontent.com/snakers4/silero-vad/be95df9152c0d7618fa1edfeb296fc3dae32376f/LICENSE"
SILERO_LICENSE_SHA256="2e63e9a38b6e8fc0c7bc37ce174caca1862870856c6daf5697cfb785e925520b"

MACOS_MIN="12.0" # oldest macOS the libraries run on; keep in sync with the app's LSMinimumSystemVersion
ARCH="arm64"
# ---------------------------------------------------------------------------------------

HERE="$(cd "$(dirname "$0")" && pwd)" # whisper/
ROOT="$(cd "$HERE/.." && pwd)"
WORK="$ROOT/work/whisper"
SRC="$WORK/src/whisper.cpp"
DOWNLOADS="$WORK/downloads"
BUILD="$WORK/build"
INSTALL="$WORK/install" # what cmake --install writes; the package takes from it
PROBE="$WORK/probe"     # the check step's own program, linked against the libraries
LOGS="$WORK/logs"
DIST="$ROOT/dist/whisper"
PACKAGE="whisper-$WHISPER_VERSION-macos-$ARCH"
# What the package holds of what is installed: whisper.cpp and the ggml it is built on (Metal,
# the CPU with Accelerate). The installed parakeet library (another kind of model) is left out.
LIBRARIES="libwhisper.a libggml.a libggml-base.a libggml-cpu.a libggml-metal.a"
HEADERS="whisper.h ggml.h ggml-alloc.h ggml-backend.h ggml-cpu.h ggml-metal.h"
mkdir -p "$WORK/src" "$DOWNLOADS" "$LOGS"

export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN"
export CC=clang CXX=clang++

# How whisper.cpp is configured. Static libraries; Metal for the GPU with its shaders embedded in
# the library (macOS compiles them when the plugin first uses them, so no Metal compiler is needed
# here); Accelerate for the CPU's vector work. Off: the examples, tests and server, curl, SDL,
# Core ML, OpenVINO, OpenMP, the RPC backend, KleidiAI (which would be downloaded), ccache, and
# code for this machine's CPU only (GGML_NATIVE: every Apple-silicon Mac has to run it).
# Off too: ggml's BLAS backend. It calls Accelerate's cblas_sgemm through the interface of macOS
# 13.3 (ACCELERATE_NEW_LAPACK), which macOS 12.0 to 13.2 does not have: with this target the
# symbol is linked weakly and the call lands on nothing there. The CPU backend still uses
# Accelerate (vDSP), and whisper's model runs on Metal. FETCHCONTENT_FULLY_DISCONNECTED makes sure
# that nothing is downloaded at build time.
CMAKE_FLAGS=(
  -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_OSX_ARCHITECTURES="$ARCH"
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN"
  -DBUILD_SHARED_LIBS=OFF
  -DWHISPER_BUILD_IS_DEV=OFF
  -DWHISPER_BUILD_EXAMPLES=OFF
  -DWHISPER_BUILD_TESTS=OFF
  -DWHISPER_BUILD_SERVER=OFF
  -DWHISPER_CURL=OFF
  -DWHISPER_SDL2=OFF
  -DWHISPER_COREML=OFF
  -DWHISPER_OPENVINO=OFF
  -DGGML_METAL=ON
  -DGGML_METAL_EMBED_LIBRARY=ON
  -DGGML_ACCELERATE=ON
  -DGGML_BLAS=OFF
  -DGGML_OPENMP=OFF
  -DGGML_NATIVE=OFF
  -DGGML_BACKEND_DL=OFF
  -DGGML_CPU_KLEIDIAI=OFF
  -DGGML_LLAMAFILE=OFF
  -DGGML_RPC=OFF
  -DGGML_CCACHE=OFF
  -DFETCHCONTENT_FULLY_DISCONNECTED=ON
)

# ---- helpers ---------------------------------------------------------------------------

log() { printf '\n==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required: $2"; }
sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }

# Check out exactly one commit (no branch or tag can move it later), with the submodules that
# commit pins.
fetch_git() { # name url commit
  local name=$1 url=$2 commit=$3 dir="$WORK/src/$1"
  [ -n "$commit" ] || die "no commit pinned for $name"
  if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ]; then
    git -C "$dir" submodule update -q --init --recursive --depth 1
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
  git -C "$dir" submodule update -q --init --recursive --depth 1
}

# Download a file once and check its SHA-256 every time (a copy that does not match is fetched
# again, and then it must match).
fetch_file() { # name url sha256
  local name=$1 url=$2 want=$3 file="$DOWNLOADS/$1"
  if [ -f "$file" ] && [ "$(sha256 "$file")" = "$want" ]; then
    return
  fi
  log "downloading $name"
  rm -f "$file"
  # --retry-all-errors: a download host can answer 504 after the transfer began, which plain
  # --retry does not count as passing.
  curl -fL --retry 3 --retry-all-errors --progress-bar -o "$file.part" "$url"
  [ "$(sha256 "$file.part")" = "$want" ] || die "$name: SHA-256 is $(sha256 "$file.part"), not the pinned $want"
  mv "$file.part" "$file"
}

# Run a build function in a subshell with its output in a log file; show the tail on failure.
run_logged() { # name function
  local name=$1 status
  log "building $name  (log: work/whisper/logs/$name.log)"
  set +e
  ( set -e; "$2" ) >"$LOGS/$name.log" 2>&1
  status=$?
  set -e
  if [ "$status" -ne 0 ]; then
    echo "--- $name failed (exit $status); last 60 lines of $LOGS/$name.log ---" >&2
    tail -60 "$LOGS/$name.log" >&2
    exit 1
  fi
}

# ---- steps ------------------------------------------------------------------------------

step_fetch() {
  need git "it comes with Xcode's command line tools"
  need curl "it comes with macOS"
  fetch_git whisper.cpp "$WHISPER_GIT" "$WHISPER_COMMIT"
  fetch_file "$VAD_FILE" "$VAD_URL" "$VAD_SHA256"
  fetch_file LICENSE-silero-vad "$SILERO_LICENSE_URL" "$SILERO_LICENSE_SHA256"
  log "all sources fetched and verified"
}

build_whisper() {
  rm -rf "$BUILD" "$INSTALL"
  cmake -S "$SRC" -B "$BUILD" "${CMAKE_FLAGS[@]}" -DCMAKE_INSTALL_PREFIX="$INSTALL"
  cmake --build "$BUILD" --parallel "$(sysctl -n hw.ncpu)"
  cmake --install "$BUILD"
}

step_build() {
  need cmake "brew install cmake"
  need ninja "brew install ninja"
  [ -f "$SRC/CMakeLists.txt" ] || die "no sources in work/whisper/src: run 'whisper/build.sh fetch' first"
  run_logged whisper build_whisper
  # A use of a system function newer than macOS 12.0 that is not asked for at run time first
  # (clang's -Wunguarded-availability) would stop the plugin on an older Mac.
  if grep -E "is only available on macOS|unguarded-availability" "$LOGS/whisper.log" >"$LOGS/availability.txt"; then
    cat "$LOGS/availability.txt" >&2
    die "the build uses functions newer than macOS $MACOS_MIN without asking first (above)"
  fi
}

# A small program of our own against the libraries as the plugin links them: it says the version,
# loads the speech finder from memory (as the plugin does) and finds no speech in a second of
# silence. Proof that the libraries are complete and work, with no example of whisper.cpp built.
probe_source() {
  cat <<'CPP'
#include "whisper.h"
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <vector>

struct bytes { std::vector<char> data; size_t at = 0; };

int main(int argc, char ** argv) {
    if (argc != 2) return 2;
    std::ifstream in(argv[1], std::ios::binary);
    bytes file;
    file.data.assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
    whisper_model_loader loader = {};
    loader.context = &file;
    loader.read = [](void * ctx, void * out, size_t n) {
        bytes * b = (bytes *) ctx;
        size_t k = std::min(n, b->data.size() - b->at);
        std::memcpy(out, b->data.data() + b->at, k);
        std::memset((char *) out + k, 0, n - k);
        b->at += k;
        return n;
    };
    loader.eof = [](void * ctx) { bytes * b = (bytes *) ctx; return b->at >= b->data.size(); };
    loader.close = [](void *) {};
    whisper_vad_context_params params = whisper_vad_default_context_params();
    params.n_threads = 1;
    whisper_vad_context * vad = whisper_vad_init_with_params(&loader, params);
    if (!vad) { std::printf("the speech finder did not load\n"); return 1; }
    std::vector<float> silence(16000, 0.0f);
    whisper_vad_segments * found = whisper_vad_segments_from_samples(vad, whisper_vad_default_params(), silence.data(), (int) silence.size());
    if (!found) { std::printf("the speech finder did not run\n"); return 1; }
    std::printf("whisper.cpp %s; speech finder: %d chunks looked at, %d stretches of speech in a second of silence\n%s\n",
                whisper_version(), whisper_vad_n_probs(vad), whisper_vad_segments_n_segments(found), whisper_print_system_info());
    const int stretches = whisper_vad_segments_n_segments(found);
    whisper_vad_free_segments(found);
    whisper_vad_free(vad);
    return stretches == 0 ? 0 : 1;
}
CPP
}

step_check() {
  local library archs oldest weak name said symbols kinds
  [ -f "$INSTALL/lib/libwhisper.a" ] || die "nothing built: run 'whisper/build.sh build' first"
  log "checking the libraries"
  for library in $LIBRARIES; do
    [ -f "$INSTALL/lib/$library" ] || die "$library is missing"
    archs="$(lipo -archs "$INSTALL/lib/$library")"
    [ "$archs" = "$ARCH" ] || die "$library is for $archs, not $ARCH"
    # Every object in the library says the oldest macOS it runs on.
    oldest="$(otool -l "$INSTALL/lib/$library" | awk '$1 == "minos" { print $2 }' | sort -u | tr '\n' ' ')"
    [ "$oldest" = "$MACOS_MIN " ] || die "$library is built for macOS $oldest, not $MACOS_MIN"
    # What is linked weakly is newer than macOS 12.0, and must be asked for before it is used.
    weak="$(nm -m "$INSTALL/lib/$library" | awk '/\(undefined\) weak external/ { print $NF }' | sort -u | tr '\n' ' ')"
    printf '  %s: %s, macOS %s and newer, %s bytes%s\n' "$library" "$archs" "$MACOS_MIN" \
      "$(stat -f %z "$INSTALL/lib/$library")" "${weak:+; linked weakly (newer than macOS $MACOS_MIN): $weak}"
  done
  for name in $HEADERS; do
    [ -f "$INSTALL/include/$name" ] || die "include/$name is missing"
  done
  # Accelerate's interface of macOS 13.3, OpenMP's runtime (not on macOS): neither may be used.
  # (Here-strings, not pipes into grep: with pipefail, a grep that stops early fails the pipe.)
  symbols="$(for library in $LIBRARIES; do nm -u "$INSTALL/lib/$library"; done)"
  if grep -E 'NEWLAPACK|_omp_|__kmpc' <<<"$symbols" >"$LOGS/forbidden.txt"; then
    sort -u "$LOGS/forbidden.txt" >&2
    die "the libraries call functions macOS $MACOS_MIN does not have (above)"
  fi
  # The Metal shaders are in the library, as source macOS compiles.
  symbols="$(nm -U "$INSTALL/lib/libggml-metal.a")"
  kinds="$(grep -c '_ggml_metallib_.*_start$' <<<"$symbols" || true)"
  [ "$kinds" -gt 0 ] || die "libggml-metal.a holds no Metal shaders"
  printf '  Metal shaders: %s kinds, embedded as source\n' "$kinds"
  [ "$(sha256 "$DOWNLOADS/$VAD_FILE")" = "$VAD_SHA256" ] || die "$VAD_FILE does not match its pinned SHA-256"

  log "linking and running a program against them"
  rm -rf "$PROBE"
  mkdir -p "$PROBE"
  probe_source >"$PROBE/probe.cpp"
  clang++ -std=c++17 -O1 -arch "$ARCH" -mmacosx-version-min="$MACOS_MIN" -I "$INSTALL/include" \
    "$PROBE/probe.cpp" -o "$PROBE/probe" -L "$INSTALL/lib" \
    -lwhisper -lggml -lggml-base -lggml-cpu -lggml-metal \
    -framework Metal -framework Foundation -framework Accelerate
  said="$("$PROBE/probe" "$DOWNLOADS/$VAD_FILE" 2>"$LOGS/probe.log")" || { cat "$LOGS/probe.log" >&2; die "the program linked against the libraries failed: $said"; }
  printf '  %s\n' "$said"
  grep -q "whisper.cpp $WHISPER_VERSION;" <<<"$said" || die "the libraries say another version than $WHISPER_VERSION"
  grep -q 'MTL : EMBED_LIBRARY = 1' <<<"$said" || die "the libraries are without Metal"
  grep -q 'ACCELERATE = 1' <<<"$said" || die "the libraries are without Accelerate"
}

write_build_info() {
  cat <<INFO
$PACKAGE.tar.gz: whisper.cpp $WHISPER_VERSION as static libraries for macOS $ARCH, with Metal and
Accelerate (runs on macOS $MACOS_MIN and newer), and the speech finder it reads
built $(date -u +%Y-%m-%dT%H:%M:%SZ) on macOS $(sw_vers -productVersion), $(xcodebuild -version 2>/dev/null | head -1 | tr -d '\n'), $(clang --version | head -1), $(cmake --version | head -1)

statically linked (lib/: $LIBRARIES):
  whisper.cpp and ggml  git $WHISPER_COMMIT (tag v$WHISPER_VERSION), MIT (LICENSE-whisper.cpp.txt)
  configured with: ${CMAKE_FLAGS[*]}
  The Metal shaders are in libggml-metal.a as source, which macOS compiles when they are first used.
  A program links them with: -lwhisper -lggml -lggml-base -lggml-cpu -lggml-metal -framework Metal
    -framework Foundation -framework Accelerate -lc++, and clang's runtime (libclang_rt.osx.a, which
    clang adds by itself and rustc does not: the Metal code asks which macOS it runs on).

beside them:
  $VAD_FILE  Silero VAD 6.2 in ggml form, MIT (LICENSE-silero-vad.txt, from github.com/snakers4/silero-vad
    at the tag v6.2), from $VAD_URL
    sha256 $VAD_SHA256
INFO
}

step_package() {
  local stage="$WORK/stage" name
  [ -f "$INSTALL/lib/libwhisper.a" ] || die "nothing to package: run 'whisper/build.sh build' first"
  rm -rf "$DIST" "$stage"
  mkdir -p "$DIST" "$stage/lib" "$stage/include"
  for name in $LIBRARIES; do cp "$INSTALL/lib/$name" "$stage/lib/"; done
  for name in $HEADERS; do cp "$INSTALL/include/$name" "$stage/include/"; done
  cp "$DOWNLOADS/$VAD_FILE" "$stage/"
  cp "$SRC/LICENSE" "$stage/LICENSE-whisper.cpp.txt"
  cp "$DOWNLOADS/LICENSE-silero-vad" "$stage/LICENSE-silero-vad.txt"
  write_build_info >"$stage/BUILD-INFO.txt"
  cp "$stage/BUILD-INFO.txt" "$DIST/"
  COPYFILE_DISABLE=1 tar -czf "$DIST/$PACKAGE.tar.gz" -C "$stage" .
  (cd "$DIST" && shasum -a 256 "$PACKAGE.tar.gz" >SHA256SUMS)
  log "done: $DIST"
  ls -l "$DIST" | tail -n +2 | awk '{print "  " $NF, $5}'
  head -1 "$DIST/SHA256SUMS"
}

# ---- main --------------------------------------------------------------------------------

ALL_STEPS="fetch build check package"
for step in ${*:-$ALL_STEPS}; do
  case $step in
    fetch)   step_fetch ;;
    build)   step_build ;;
    check)   step_check ;;
    package) step_package ;;
    *) die "unknown step: $step (valid: $ALL_STEPS)" ;;
  esac
done
