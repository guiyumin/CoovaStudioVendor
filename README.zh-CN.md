# CoovaStudioVendor

[English](README.md)

酷丸工作室（Coova Studio）用到的第三方依赖，全部在这里从源码构建、锁定版本、发布成品。
App 仓库只下载这里发布的二进制，不依赖用户机器上的任何东西。

目前有 ffmpeg、Skia 和 transcribe.cpp，以后其他依赖也照此办理。

## ffmpeg

`ffmpeg/build.sh` 从上游源码构建静态链接的 `ffmpeg` 和 `ffprobe`（macOS，Apple Silicon）。

- 所有版本号、源码地址、SHA-256 写死在脚本顶部，升级只改那里。
- 第三方库全部静态链接，成品只依赖 macOS 自带的系统库和框架，脚本会用 `otool -L` 检查。
- `ffprobe` 单独构建：解码器和解封装器与 `ffmpeg` 相同，但不带编码器、写文件的封装器，也不链接只做编码的库
  （x264、x265、SVT-AV1、LAME），否则静态链接会把它们也打包进去。它只读文件，这样体积大约减半。
  自检会确认两者能解的编码完全一致。
- 最低系统版本 macOS 12。
- GPL 构建（含 x264、x265），不含任何 nonfree 组件（没有 fdk-aac）。
- 不带网络协议（`--disable-network`，`ffmpeg-9.0.3` 起）：app 只读写本地文件和自己的管道，
  所以任何拿到的文件都没法让这两个程序去连网络。自检会确认这一点。

第一版包含：x264、x265（8-bit）、libvpx、dav1d、opus、libogg + libvorbis、lame；
`ffmpeg-9.0.1-2` 起加入 SVT-AV1（AV1 编码）；`ffmpeg-9.0.1-3` 起 x265 能编 8、10、12 bit
（按 x265 的 multilib 做法，同一个库编三遍再合成一个）。
硬件编解码走系统 VideoToolbox，AAC 用 ffmpeg 内置编码器。

### 本地构建

```sh
brew install cmake meson ninja pkgconf   # 只是构建工具，和运行时无关
ffmpeg/build.sh
```

产物在 `dist/ffmpeg/`：

- `ffmpeg-<版本>-macos-arm64.tar.gz`：里面是 `ffmpeg`、`ffprobe` 和许可证文件
- `SHA256SUMS`
- `BUILD-INFO.txt`：每个库的版本和 ffmpeg 的 configure 参数
- `sources/`：构建用到的全部源码包（GPL 要求随二进制一起提供）

中间文件在 `work/`，`work/` 和 `dist/` 都不进 git。

### CI 发布

GitHub Actions（`.github/workflows/ffmpeg.yml`）在 `macos-latest`（Apple Silicon）上跑同一个脚本。
打 `ffmpeg-*` 的 tag（比如 `ffmpeg-9.0.1`）会构建并把产物和源码包发到 Release；手动触发只构建不发布。

App 仓库的 `scripts/fetch-ffmpeg.sh` 指向这里的 Release 地址并锁定 SHA-256。

### 升级 ffmpeg 或某个库

1. 改 `ffmpeg/build.sh` 顶部的版本号和哈希。
2. 本地跑通，或者直接打 tag 让 CI 构建。
3. 在 app 仓库更新 `scripts/fetch-ffmpeg.sh` 里的地址和哈希，所有人重新跑一次脚本即可。

## Skia

App 的窗口由 Skia 来画：Slint 的 Skia 渲染器通过 `skia-bindings` 这个 crate 链接一个归档包，
里面是 Skia 的静态库和为它生成的 Rust 绑定。rust-skia 给每个版本都发布这样的归档包，crate 默认会去下载；
`skia/build.sh` 在这里从锁定的源码构建同样的归档包（macOS，Apple Silicon），
这样 app 里没有任何第三方预编译的东西。

- 写死在脚本顶部的：app 的 `Cargo.lock` 里的 `skia-bindings` 版本、发布该版本的 rust-skia 提交
  （归档包按它命名）、该提交锁定的 Skia 提交、Slint 的 Skia 渲染器要的特性、归档包的名字。
  Skia 自带的第三方代码（expat、libjpeg-turbo、libpng、zlib、wuffs）取 Skia 的 `DEPS` 文件指定的提交。
- 活是 `skia-bindings` 自己的构建脚本干的（gn、ninja、bindgen），通过一个只有一行依赖的 crate。
  `skia/Cargo.lock` 锁定那个构建脚本用到的 crate。
- 脚本会检查归档包的名字和版本，以及每个目标文件都是为 macOS 12.0 构建的。

### 本地构建

```sh
brew install ninja   # 还需要 Rust（rustup.rs）；gn 由 Skia 自己的 bin/fetch-gn 取来
skia/build.sh
```

产物在 `dist/skia/`：

- `skia-<skia-bindings 版本>-macos-arm64.tar.gz`：里面是 `skia-bindings` 要的归档包
  （`skia-binaries-<key>.tar.gz`）、Skia 和链接进去的每个库的许可证，以及 `BUILD-INFO.txt`
- `SHA256SUMS`
- `BUILD-INFO.txt`：每份源码的提交

中间文件在 `work/skia/`。

### CI 发布

`.github/workflows/skia.yml` 在 `macos-latest` 上跑同一个脚本。打 `skia-*` 的 tag
（比如 `skia-0.157.0-1`：`skia-bindings` 的版本，后面是重编的次数）会构建并发到 Release；手动触发只构建不发布。

App 仓库的 `scripts/fetch-skia.sh` 指向这里的 Release 并锁定 SHA-256。CI 机器生成的绑定和别的机器相比，
有几个 libc++ 内部类型的名字不同，所以要锁定的是发布出来的包，不是本地构建的。

### 升级 Skia

Slint 升级如果带来新的 `skia-safe`，要先在这里出一个新的构建。

1. 改 `skia/build.sh` 顶部的锁定块：版本、rust-skia 的提交（已发布 crate 里的 `.cargo_vcs_info.json`）、
   Skia 的提交和 tag、归档包的名字。
2. 把 `skia/Cargo.lock` 更新到对应的版本（在 `work/skia/crate` 里，去掉 `--locked` 构建一次之后拿过来），
   并看一眼其中的 bindgen：cargo 可能锁到一对编不到一起的 bindgen 和 prettyplease
   （`cargo update -p prettyplease` 可以纠正）。
3. 本地跑通，或者直接打 tag 让 CI 构建。
4. 在 app 仓库更新 `scripts/fetch-skia.sh` 里的 tag 和哈希，以及 `Cargo.toml` 里 `skia-bindings` 的版本。

## transcribe.cpp

App 做字幕时由 transcribe.cpp 来听语音：app 的语音识别插件 `coova-transcribe`（app 仓库里的 `plugins/transcribe`）链接它。
`transcribe/build.sh` 在这里从锁定的源码把它构建成静态库（macOS，Apple Silicon），GPU 用 Metal，CPU 用 Accelerate，
并在旁边放上它读的语音检测文件（GGUF 格式的 Silero VAD），插件把它编译进自己里面。
负责听写的模型不在其中：app 在第一次用到时自己下载。

- 写死在脚本顶部的：transcribe.cpp 的提交（它的 tag `v0.6.0`；ggml 在同一棵源码树里），
  以及 Hugging Face 上 `handy-computer/silero-vad-v6.2-gguf` 某个修订版里的语音检测文件，带 SHA-256。
  除此之外什么都不下载：测试、示例和工具、OpenMP、KleidiAI（它会去下载）和 RPC 后端都关掉。
- `transcribe/patches/` 里是我们对源码的改动，一个文件一处，理由写在最上面。目前只有一处：
  模型词表里没有的汉字（苹、软、户……）也像别的字一样得到时间。补丁对不上源码时，构建会停下来。
- Metal 的着色器以源码形式放在库里，插件第一次用到时由 macOS 编译：构建时不需要 Metal 编译器。
- 代码面向所有 Apple Silicon 的 Mac（`GGML_NATIVE=OFF`），不只是构建那台机器的 CPU。
- ggml 的 BLAS 后端关着，transcribe.cpp 自己就是这么定的：它通过 macOS 13.3 的接口调用 Accelerate 的 `cblas_sgemm`，
  macOS 12.0 到 13.2 没有这个接口。CPU 后端照样用 Accelerate（vDSP）。
- 脚本会检查每个目标文件都是为 macOS 12.0 构建的，并列出因为更新而弱链接的符号
  （Metal 的 residency set，只在 macOS 15 及以后才用），检查没有任何地方调用 OpenMP 或那个 BLAS 接口、
  着色器都在，还会链接并运行一个小程序：加载语音检测文件，在一秒静音上跑一遍。

2026 年 12 月以前这里是 whisper.cpp，给 app 的 0.31 和 0.32 版用。它的 Release `whisper-1.9.6-1` 留着：
重新构建那几个版本时还要下载它。

### 本地构建

```sh
brew install cmake ninja   # 只是构建工具
transcribe/build.sh
```

产物在 `dist/transcribe/`：

- `transcribe-<版本>-macos-arm64.tar.gz`：里面是 `lib/`（五个静态库）、`include/`（`transcribe.h` 和 `transcribe/vad.h`）、
  语音检测文件 `silero-vad-v6.2-F32.gguf`、transcribe.cpp 和链接进去的各部分以及 Silero VAD 的许可证，还有 `BUILD-INFO.txt`
- `SHA256SUMS`
- `BUILD-INFO.txt`：每份源码的提交或地址、我们的补丁、cmake 的选项，以及程序链接这些库要加的参数

中间文件在 `work/transcribe/`。整个构建大约二十秒。

### CI 发布

`.github/workflows/transcribe.yml` 在 `macos-latest` 上跑同一个脚本。打 `transcribe-*` 的 tag
（比如 `transcribe-0.6.0-1`：transcribe.cpp 的版本，后面是重编的次数）会构建并发到 Release；手动触发只构建不发布。

App 仓库的 `scripts/fetch-transcribe.sh` 指向这里的 Release 并锁定 SHA-256。

### 升级 transcribe.cpp

1. 改 `transcribe/build.sh` 顶部的锁定块：版本和它的 tag 所在的提交（换语音检测文件的话，还有文件名、修订版和 SHA-256）。
   如果 transcribe.cpp 安装出来的库和以前不同，`LIBRARIES` 决定哪些进包。
2. 看一遍 `transcribe/patches/` 里的补丁：还需不需要，还对不对得上。
3. 本地跑通，或者直接打 tag 让 CI 构建。
4. 在 app 仓库更新 `scripts/fetch-transcribe.sh` 里的 tag 和哈希。插件的 `build.rs` 写着它链接哪些库，以及语音检测文件的名字。
