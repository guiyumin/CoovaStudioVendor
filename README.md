# CoovaStudioVendor

[中文](README.zh-CN.md)

Third-party dependencies of Coova Studio (酷丸工具箱), built here from source with pinned
versions and published as releases. The app repository only downloads what is published
here; nothing depends on what a user has installed.

ffmpeg and Skia so far. Any future dependency follows the same pattern.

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
