#!/usr/bin/env bash
# Builds transcribe.cpp for macOS (Apple silicon) from pinned sources, as static libraries: the
# speech recognition of the app's plugin coova-transcribe (plugins/transcribe in the app
# repository), which links them. Beside them goes the speech finder it reads (Silero VAD in GGUF
# form), which the plugin compiles into itself; the model that hears is no part of this: the app
# downloads it.
#
#   transcribe/build.sh           # everything: fetch, build, check, package
#   transcribe/build.sh build     # a single step: fetch build check package
#
# Output goes to dist/transcribe/ (see README.md); intermediate files live in work/transcribe/.
# Everything below the "pinned versions" block is mechanism. To upgrade, only that block and the
# patches change (README.md, "Upgrading transcribe.cpp").
set -euo pipefail

# ---- pinned versions ------------------------------------------------------------------
TRANSCRIBE_VERSION="0.6.0"
TRANSCRIBE_GIT="https://github.com/handy-computer/transcribe.cpp.git"
TRANSCRIBE_COMMIT="fcdf11ce393741db1bf7a84c9d3b6d74c6684866" # tag v0.6.0, 2026-12-07; ggml is in the same tree
# The speech finder: Silero VAD 6.2 in GGUF form, as transcribe.cpp's own project publishes it on
# Hugging Face (handy-computer/silero-vad-v6.2-gguf), at a revision of that repository.
VAD_FILE="silero-vad-v6.2-F32.gguf"
VAD_URL="https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/resolve/a9b2d61c20ae4ddf3644edb34969e8185a485448/$VAD_FILE"
VAD_SHA256="0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6"

MACOS_MIN="12.0" # oldest macOS the libraries run on; keep in sync with the app's LSMinimumSystemVersion
ARCH="arm64"
# ---------------------------------------------------------------------------------------

HERE="$(cd "$(dirname "$0")" && pwd)" # transcribe/
ROOT="$(cd "$HERE/.." && pwd)"
WORK="$ROOT/work/transcribe"
SRC="$WORK/src/transcribe.cpp"
PATCHES="$HERE/patches" # ours, applied to the sources in the order of their names
DOWNLOADS="$WORK/downloads"
BUILD="$WORK/build"
INSTALL="$WORK/install" # what cmake --install writes; the package takes from it
PROBE="$WORK/probe"     # the check step's own program, linked against the libraries
LOGS="$WORK/logs"
DIST="$ROOT/dist/transcribe"
PACKAGE="transcribe-$TRANSCRIBE_VERSION-macos-$ARCH"
# What the package holds of what is installed: transcribe.cpp and the ggml it is built on (Metal,
# the CPU with Accelerate), and the two headers the plugin includes (they include no others).
LIBRARIES="libtranscribe.a libggml.a libggml-base.a libggml-cpu.a libggml-metal.a"
HEADERS="transcribe.h transcribe/vad.h"
mkdir -p "$WORK/src" "$DOWNLOADS" "$LOGS"

export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN"
export CC=clang CXX=clang++

# How transcribe.cpp is configured. Static libraries; Metal for the GPU with its shaders embedded
# in the library (macOS compiles them when the plugin first uses them, so no Metal compiler is
# needed here); Accelerate for the CPU's vector work. Off: the tests, examples and tools, OpenMP,
# a BLAS of the system's own, the RPC backend, KleidiAI (which would be downloaded), ccache, and
# code for this machine's CPU only (GGML_NATIVE: every Apple-silicon Mac has to run it).
# transcribe.cpp itself keeps ggml's BLAS backend off (it calls Accelerate through the interface
# of macOS 13.3, which macOS 12.0 to 13.2 does not have) and ggml's llamafile kernels on.
# FETCHCONTENT_FULLY_DISCONNECTED makes sure that nothing is downloaded at build time.
CMAKE_FLAGS=(
  -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_OSX_ARCHITECTURES="$ARCH"
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN"
  -DTRANSCRIBE_BUILD_SHARED=OFF
  -DTRANSCRIBE_BUILD_TESTS=OFF
  -DTRANSCRIBE_BUILD_EXAMPLES=OFF
  -DTRANSCRIBE_BUILD_TOOLS=OFF
  -DTRANSCRIBE_INSTALL=ON
  -DTRANSCRIBE_METAL=ON
  -DTRANSCRIBE_USE_OPENMP=OFF
  -DTRANSCRIBE_USE_SYSTEM_BLAS=OFF
  -DGGML_METAL_EMBED_LIBRARY=ON
  -DGGML_ACCELERATE=ON
  -DGGML_NATIVE=OFF
  -DGGML_BACKEND_DL=OFF
  -DGGML_CPU_KLEIDIAI=OFF
  -DGGML_RPC=OFF
  -DGGML_CCACHE=OFF
  -DFETCHCONTENT_FULLY_DISCONNECTED=ON
)

# ---- helpers ---------------------------------------------------------------------------

log() { printf '\n==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required: $2"; }
sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }

# Check out exactly one commit (no branch or tag can move it later), as it was committed: what an
# earlier run patched is put back first.
fetch_git() { # name url commit
  local name=$1 url=$2 commit=$3 dir="$WORK/src/$1"
  [ -n "$commit" ] || die "no commit pinned for $name"
  if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ]; then
    git -C "$dir" checkout -q --force HEAD
    git -C "$dir" clean -qfdx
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
  log "building $name  (log: work/transcribe/logs/$name.log)"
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
  local patch
  need git "it comes with Xcode's command line tools"
  need curl "it comes with macOS"
  fetch_git transcribe.cpp "$TRANSCRIBE_GIT" "$TRANSCRIBE_COMMIT"
  # A patch that no longer fits the sources ends the build here: it is to be looked at, not skipped.
  for patch in "$PATCHES"/*.patch; do
    [ -f "$patch" ] || continue
    git -C "$SRC" apply --check "$patch" || die "$(basename "$patch") does not fit transcribe.cpp $TRANSCRIBE_VERSION"
    git -C "$SRC" apply "$patch"
    printf '  patched: %s\n' "$(basename "$patch")" >&2
  done
  fetch_file "$VAD_FILE" "$VAD_URL" "$VAD_SHA256"
  log "all sources fetched and verified"
}

build_transcribe() {
  rm -rf "$BUILD" "$INSTALL"
  cmake -S "$SRC" -B "$BUILD" "${CMAKE_FLAGS[@]}" -DCMAKE_INSTALL_PREFIX="$INSTALL"
  cmake --build "$BUILD" --parallel "$(sysctl -n hw.ncpu)"
  cmake --install "$BUILD"
}

step_build() {
  need cmake "brew install cmake"
  need ninja "brew install ninja"
  [ -f "$SRC/CMakeLists.txt" ] || die "no sources in work/transcribe/src: run 'transcribe/build.sh fetch' first"
  run_logged transcribe build_transcribe
  # A use of a system function newer than macOS 12.0 that is not asked for at run time first
  # (clang's -Wunguarded-availability) would stop the plugin on an older Mac.
  if grep -E "is only available on macOS|unguarded-availability" "$LOGS/transcribe.log" >"$LOGS/availability.txt"; then
    cat "$LOGS/availability.txt" >&2
    die "the build uses functions newer than macOS $MACOS_MIN without asking first (above)"
  fi
}

# A small program of our own against the libraries as the plugin links them: it says the version,
# loads the speech finder and finds no speech in a second of silence, and says whether Metal is in.
# Proof that the libraries are complete and work, with no example of transcribe.cpp built.
probe_source() {
  cat <<'CPP'
#include "transcribe.h"
#include "transcribe/vad.h"
#include <cstdio>
#include <vector>

int main(int argc, char ** argv) {
    if (argc != 2) return 2;
    transcribe_log_set([](transcribe_log_level, const char * line, void *) { std::fputs(line, stderr); }, nullptr);
    if (transcribe_init_backends_default() != TRANSCRIBE_OK) { std::printf("no backends\n"); return 1; }
    transcribe_model_load_params load;
    transcribe_model_load_params_init(&load);
    load.backend = TRANSCRIBE_BACKEND_CPU;
    transcribe_model * finder = nullptr;
    transcribe_status status = transcribe_model_load_file(argv[1], &load, &finder);
    if (status != TRANSCRIBE_OK) { std::printf("the speech finder did not load: %s\n", transcribe_status_string(status)); return 1; }
    transcribe_vad_session * session = nullptr;
    status = transcribe_vad_session_init(finder, nullptr, &session);
    if (status != TRANSCRIBE_OK) { std::printf("the speech finder did not start: %s\n", transcribe_status_string(status)); return 1; }
    std::vector<float> silence(16000, 0.0f);
    status = transcribe_vad_run(session, silence.data(), (int) silence.size(), nullptr);
    if (status != TRANSCRIBE_OK) { std::printf("the speech finder did not run: %s\n", transcribe_status_string(status)); return 1; }
    transcribe_vad_result found;
    transcribe_vad_result_init(&found);
    if (transcribe_vad_get_result(session, &found) != TRANSCRIBE_OK) { std::printf("the speech finder gave nothing\n"); return 1; }
    std::printf("transcribe.cpp %s; speech finder: %d chunks looked at, %d stretches of speech in a second of silence; Metal: %s\n",
                transcribe_version(), found.n_probs, found.n_segments, transcribe_backend_available(TRANSCRIBE_BACKEND_METAL) ? "yes" : "no");
    transcribe_vad_session_free(session);
    transcribe_model_free(finder);
    return found.n_segments == 0 ? 0 : 1;
}
CPP
}

step_check() {
  local library archs oldest weak name said symbols kinds
  [ -f "$INSTALL/lib/libtranscribe.a" ] || die "nothing built: run 'transcribe/build.sh build' first"
  log "checking the libraries"
  for library in $LIBRARIES; do
    [ -f "$INSTALL/lib/$library" ] || die "$library is missing"
    archs="$(lipo -archs "$INSTALL/lib/$library")"
    [ "$archs" = "$ARCH" ] || die "$library is for $archs, not $ARCH"
    # Every object in the library says the oldest macOS it runs on.
    oldest="$(otool -l "$INSTALL/lib/$library" | awk '$1 == "minos" { print $2 }' | sort -u | tr '\n' ' ')"
    [ "$oldest" = "$MACOS_MIN " ] || die "$library is built for macOS $oldest, not $MACOS_MIN"
    # What is linked weakly is newer than macOS 12.0, and must be asked for before it is used.
    weak="$(nm -m "$INSTALL/lib/$library" 2>/dev/null | awk '/\(undefined\) weak external/ { print $NF }' | sort -u | tr '\n' ' ')"
    printf '  %s: %s, macOS %s and newer, %s bytes%s\n' "$library" "$archs" "$MACOS_MIN" \
      "$(stat -f %z "$INSTALL/lib/$library")" "${weak:+; linked weakly (newer than macOS $MACOS_MIN): $weak}"
  done
  for name in $HEADERS; do
    [ -f "$INSTALL/include/$name" ] || die "include/$name is missing"
  done
  # Accelerate's interface of macOS 13.3, OpenMP's runtime (not on macOS): neither may be used.
  # (Here-strings, not pipes into grep: with pipefail, a grep that stops early fails the pipe.)
  symbols="$(for library in $LIBRARIES; do nm -u "$INSTALL/lib/$library" 2>/dev/null; done)"
  if grep -E 'NEWLAPACK|_omp_|__kmpc' <<<"$symbols" >"$LOGS/forbidden.txt"; then
    sort -u "$LOGS/forbidden.txt" >&2
    die "the libraries call functions macOS $MACOS_MIN does not have (above)"
  fi
  # The Metal shaders are in the library, as source macOS compiles.
  symbols="$(nm -U "$INSTALL/lib/libggml-metal.a" 2>/dev/null)"
  kinds="$(grep -c '_ggml_metallib_.*start$' <<<"$symbols" || true)"
  [ "$kinds" -gt 0 ] || die "libggml-metal.a holds no Metal shaders"
  printf '  Metal shaders: %s kinds, embedded as source\n' "$kinds"
  [ "$(sha256 "$DOWNLOADS/$VAD_FILE")" = "$VAD_SHA256" ] || die "$VAD_FILE does not match its pinned SHA-256"

  log "linking and running a program against them"
  rm -rf "$PROBE"
  mkdir -p "$PROBE"
  probe_source >"$PROBE/probe.cpp"
  clang++ -std=c++17 -O1 -arch "$ARCH" -mmacosx-version-min="$MACOS_MIN" -I "$INSTALL/include" \
    "$PROBE/probe.cpp" -o "$PROBE/probe" -L "$INSTALL/lib" \
    -ltranscribe -lggml -lggml-base -lggml-cpu -lggml-metal \
    -framework Metal -framework MetalKit -framework Foundation -framework Accelerate
  said="$("$PROBE/probe" "$DOWNLOADS/$VAD_FILE" 2>"$LOGS/probe.log")" || { cat "$LOGS/probe.log" >&2; die "the program linked against the libraries failed: $said"; }
  printf '  %s\n' "$said"
  grep -q "transcribe.cpp $TRANSCRIBE_VERSION;" <<<"$said" || die "the libraries say another version than $TRANSCRIBE_VERSION"
  grep -q 'Metal: yes' <<<"$said" || die "the libraries are without Metal"
}

write_build_info() {
  local patch
  cat <<INFO
$PACKAGE.tar.gz: transcribe.cpp $TRANSCRIBE_VERSION as static libraries for macOS $ARCH, with Metal and
Accelerate (runs on macOS $MACOS_MIN and newer), and the speech finder it reads
built $(date -u +%Y-%m-%dT%H:%M:%SZ) on macOS $(sw_vers -productVersion), $(xcodebuild -version 2>/dev/null | head -1 | tr -d '\n'), $(clang --version | head -1), $(cmake --version | head -1)

statically linked (lib/: $LIBRARIES):
  transcribe.cpp and ggml  git $TRANSCRIBE_COMMIT (tag v$TRANSCRIBE_VERSION), MIT (LICENSE-transcribe.cpp.txt,
    with those of ggml, miniz, Silero VAD's code and the llamafile kernels in ggml, all MIT, below it)
INFO
  for patch in "$PATCHES"/*.patch; do
    [ -f "$patch" ] && printf '  changed by our patch: %s (%s)\n' "$(basename "$patch")" "$(head -1 "$patch")"
  done
  cat <<INFO
  configured with: ${CMAKE_FLAGS[*]}
  The Metal shaders are in libggml-metal.a as source, which macOS compiles when they are first used.
  A program links them with: -ltranscribe -lggml -lggml-base -lggml-cpu -lggml-metal -framework Metal
    -framework MetalKit -framework Foundation -framework Accelerate -lc++, and clang's runtime
    (libclang_rt.osx.a, which clang adds by itself and rustc does not: the Metal code asks which macOS
    it runs on).

beside them:
  $VAD_FILE  Silero VAD 6.2 in GGUF form, MIT (LICENSE-silero-vad.txt),
    from $VAD_URL
    sha256 $VAD_SHA256
INFO
}

# transcribe.cpp's licence, and below it those of what is linked into it, each under its name.
write_licenses() {
  cat "$SRC/LICENSE"
  printf '\n\n---- ggml (ggml/LICENSE)\n\n'
  cat "$SRC/ggml/LICENSE"
  printf '\n\n---- the llamafile kernels in ggml (ggml/src/ggml-cpu/llamafile/sgemm.cpp)\n\n'
  # The notice is the comment the file begins with.
  awk '/^\/\// { sub(/^\/\/ ?/, ""); print; next } { exit }' "$SRC/ggml/src/ggml-cpu/llamafile/sgemm.cpp"
  printf '\n\n---- miniz (src/third_party/miniz/LICENSE)\n\n'
  cat "$SRC/src/third_party/miniz/LICENSE"
  printf '\n\n---- Silero VAD (src/third_party/silero_vad/LICENSE)\n\n'
  cat "$SRC/src/third_party/silero_vad/LICENSE"
}

step_package() {
  local stage="$WORK/stage" name
  [ -f "$INSTALL/lib/libtranscribe.a" ] || die "nothing to package: run 'transcribe/build.sh build' first"
  rm -rf "$DIST" "$stage"
  mkdir -p "$DIST" "$stage/lib" "$stage/include/transcribe"
  for name in $LIBRARIES; do cp "$INSTALL/lib/$name" "$stage/lib/"; done
  for name in $HEADERS; do cp "$INSTALL/include/$name" "$stage/include/$name"; done
  cp "$DOWNLOADS/$VAD_FILE" "$stage/"
  write_licenses >"$stage/LICENSE-transcribe.cpp.txt"
  grep -q "Mozilla Foundation" "$stage/LICENSE-transcribe.cpp.txt" || die "the notice of the llamafile kernels was not found in their source"
  cp "$SRC/src/third_party/silero_vad/LICENSE" "$stage/LICENSE-silero-vad.txt"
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
