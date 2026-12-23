# CoovaStudioVendor

[中文](README.zh-CN.md)

Third-party dependencies of Coova Studio (酷丸工作室), built here from source with pinned
versions and published as releases. The app repository only downloads what is published
here; nothing depends on what a user has installed.

ffmpeg, Skia and transcribe.cpp so far. Any future dependency follows the same pattern.

## ffmpeg

`ffmpeg/build.sh` builds statically linked `ffmpeg` and `ffprobe` for macOS on Apple silicon
from upstream sources.

- Every version, source URL and SHA-256 is pinned at the top of the script; upgrading means
  changing only that block.
- All third-party libraries are linked statically. The binaries depend only on libraries and
  frameworks that ship with macOS, and the script verifies that with `otool -L`.
- `ffprobe` is built on its own: the same decoders and demuxers as `ffmpeg`, but no encoders, no
  muxers and none of the encoder-only libraries (x264, x265, SVT-AV1, LAME), which static linking
  would otherwise put into it too. It only reads files, so it is about half the size. The check
  step makes sure both decode exactly the same codecs.
- Runs on macOS 12 and newer.
- GPL build (x264 and x265 included), with no nonfree components (no fdk-aac).
- No network protocols (`--disable-network`, since `ffmpeg-9.0.3`): the app reads and writes files
  and pipes of its own, so no file it is given can make either program reach out. The check step
  makes sure of it.

The first version includes x264, x265 (8-bit), libvpx, dav1d, opus, libogg + libvorbis and lame;
SVT-AV1 (AV1 encoding) joined in `ffmpeg-9.0.1-2`, and since `ffmpeg-9.0.1-3` x265 encodes 8, 10
and 12 bits (one library built three times, x265's multilib recipe).
Hardware encoding and decoding use the system's VideoToolbox; AAC uses ffmpeg's built-in encoder.

### Building locally

```sh
brew install cmake meson ninja pkgconf   # build tools only, nothing is needed at runtime
ffmpeg/build.sh
```

Output lands in `dist/ffmpeg/`:

- `ffmpeg-<version>-macos-arm64.tar.gz` with `ffmpeg`, `ffprobe` and the license text
- `SHA256SUMS`
- `BUILD-INFO.txt`: the version of every library and ffmpeg's configure line
- `sources/`: every source archive that went into the build (the GPL asks for it to travel
  with the binaries)

Intermediate files live in `work/`. Neither `work/` nor `dist/` is tracked by git.

### Releases from CI

GitHub Actions (`.github/workflows/ffmpeg.yml`) runs the same script on `macos-latest`
(Apple silicon). Pushing a tag such as `ffmpeg-9.0.1` builds and publishes a release with the
archive, the checksums and the sources; a manual run only builds.

The app repository's `scripts/fetch-ffmpeg.sh` points at a release here and pins its SHA-256.

### Upgrading ffmpeg or a library

1. Change the version and hash at the top of `ffmpeg/build.sh`.
2. Build locally, or push a tag and let CI build.
3. Update the release tag and hash in the app repository's `scripts/fetch-ffmpeg.sh`; every
   developer re-runs that script and gets the same binaries.

## Skia

Skia draws the app's window: Slint's Skia renderer, through the `skia-bindings` crate, which links
an archive of Skia's static libraries with the Rust bindings generated for them. rust-skia
publishes such an archive for every version of its crates and the crate downloads it by default;
`skia/build.sh` builds the same archive here from pinned sources, for macOS on Apple silicon, so
that nothing prebuilt by a third party goes into the app.

- Pinned at the top of the script: the `skia-bindings` version of the app's `Cargo.lock`, the
  commit of rust-skia it was published from (the archive is named by it), the commit of Skia that
  commit pins, the features Slint's Skia renderer asks for, and the archive's name. Skia's own
  third-party code (expat, libjpeg-turbo, libpng, zlib, wuffs) comes at the commits Skia's `DEPS`
  file names.
- `skia-bindings`' own build script does the work (gn, ninja, bindgen), through a crate of one line.
  `skia/Cargo.lock` pins the crates that build script uses.
- The script checks the archive's name and version, and that every object is built for macOS 12.0.

### Building locally

```sh
brew install ninja   # and Rust (rustup.rs); gn comes from Skia's own bin/fetch-gn
skia/build.sh
```

Output lands in `dist/skia/`:

- `skia-<skia-bindings version>-macos-arm64.tar.gz` with the archive `skia-bindings` asks for
  (`skia-binaries-<key>.tar.gz`), the licence of Skia and of everything linked into it, and
  `BUILD-INFO.txt`
- `SHA256SUMS`
- `BUILD-INFO.txt`: the commit of every source

Intermediate files live in `work/skia/`.

### Releases from CI

`.github/workflows/skia.yml` runs the same script on `macos-latest`. Pushing a tag such as
`skia-0.157.0-1` (the `skia-bindings` version, then a count of rebuilds) builds and publishes a
release; a manual run only builds.

The app repository's `scripts/fetch-skia.sh` points at a release here and pins its SHA-256. The
bindings a runner generates differ from another machine's in the names of a few of libc++'s
internal types, so the published package is the one to pin, not a local build.

### Upgrading Skia

A Slint upgrade that brings a new `skia-safe` needs a new build here first.

1. Change the pinned block at the top of `skia/build.sh`: the version, rust-skia's commit
   (`.cargo_vcs_info.json` in the published crate), Skia's commit and tag, and the archive's name.
2. Bring `skia/Cargo.lock` up to date for it (in `work/skia/crate`, after a build without
   `--locked`), and look at bindgen there: cargo may lock a pair of bindgen and prettyplease that
   does not compile together (`cargo update -p prettyplease` puts it right).
3. Build locally, or push a tag and let CI build.
4. Update the release tag and hash in the app repository's `scripts/fetch-skia.sh`, and the
   `skia-bindings` version in its `Cargo.toml`.

## transcribe.cpp

transcribe.cpp hears speech for the app's subtitles: the app's speech recognition plugin
`coova-transcribe` (`plugins/transcribe` in the app repository) links it. `transcribe/build.sh`
builds it here from pinned sources as static libraries for macOS on Apple silicon, with Metal for
the GPU and Accelerate for the CPU, and puts beside them the speech finder it reads (Silero VAD in
GGUF form), which the plugin compiles into itself. The model that hears is not part of it: the app
downloads that at first use.

- Pinned at the top of the script: transcribe.cpp's commit (its tag `v0.6.0`; ggml comes in the
  same tree), and the speech finder's file at a revision of `handy-computer/silero-vad-v6.2-gguf` on
  Hugging Face with its SHA-256. Nothing else is downloaded: the tests, examples and tools, OpenMP,
  KleidiAI (which would be downloaded) and the RPC backend are all off.
- `transcribe/patches/` holds what we change in the sources, one patch per file, each with its reason
  on top. So far one: Chinese and Japanese characters outside the model's vocabulary (苹, 软, 户 …)
  get a time as every other does. A patch that no longer fits ends the build.
- The Metal shaders are in the library as source, which macOS compiles when the plugin first uses
  them: no Metal compiler is needed to build.
- Code for every Apple-silicon Mac (`GGML_NATIVE=OFF`), not only for the CPU of the one that builds.
- ggml's BLAS backend is off, as transcribe.cpp itself has it: it calls Accelerate's `cblas_sgemm`
  through the interface of macOS 13.3, which macOS 12.0 to 13.2 does not have. The CPU backend still
  uses Accelerate (vDSP).
- The script checks that every object is built for macOS 12.0 and names what is linked weakly
  because it is newer (Metal's residency sets, only used from macOS 15 on), that nothing calls
  OpenMP or that BLAS interface, that the shaders are there, and links and runs a program against
  the libraries that loads the speech finder and runs it over a second of silence.

Until December 2026 it was whisper.cpp, for the app's versions 0.31 and 0.32. Its release
`whisper-1.9.6-1` stays: building one of those versions again downloads it.

### Building locally

```sh
brew install cmake ninja   # build tools only
transcribe/build.sh
```

Output lands in `dist/transcribe/`:

- `transcribe-<version>-macos-arm64.tar.gz` with `lib/` (the five static libraries), `include/`
  (`transcribe.h` and `transcribe/vad.h`), the speech finder `silero-vad-v6.2-F32.gguf`, the
  licences of transcribe.cpp, of what is linked into it and of Silero VAD, and `BUILD-INFO.txt`
- `SHA256SUMS`
- `BUILD-INFO.txt`: the commit or address of every source, our patches, cmake's options, and what a
  program links the libraries with

Intermediate files live in `work/transcribe/`. The whole build takes a third of a minute or so.

### Releases from CI

`.github/workflows/transcribe.yml` runs the same script on `macos-latest`. Pushing a tag such as
`transcribe-0.6.0-1` (transcribe.cpp's version, then a count of rebuilds) builds and publishes a
release; a manual run only builds.

The app repository's `scripts/fetch-transcribe.sh` points at a release here and pins its SHA-256.

### Upgrading transcribe.cpp

1. Change the pinned block at the top of `transcribe/build.sh`: the version and the commit of its
   tag (and for another speech finder, its file, revision and SHA-256). If transcribe.cpp installs
   other libraries than before, `LIBRARIES` says which go into the package.
2. Look at each patch in `transcribe/patches/`: is it still needed, and does it still fit?
3. Build locally, or push a tag and let CI build.
4. Update the release tag and hash in the app repository's `scripts/fetch-transcribe.sh`. The
   plugin's `build.rs` names the libraries it links, and the speech finder's file.
