# Third-party components

The MIT license in the project root covers original QUANT code. Third-party components keep their own licenses and copyright notices.

## Included source

- The modified copy of eframe 0.31.1 is in [vendor/eframe](https://github.com/noqter/QUANT/tree/main/vendor/eframe) with its [MIT notice](https://github.com/noqter/QUANT/blob/main/vendor/eframe/LICENSE-MIT).
- NVIDIA's [NVENC API header](https://github.com/noqter/QUANT/blob/main/src/native/nvEncodeAPI.h) contains its permission notice at the top of the file.
- [Cargo.lock](https://github.com/noqter/QUANT/blob/main/Cargo.lock) pins Rust dependencies. Run `cargo metadata --locked --format-version 1` for their declared licenses and upstream repositories.

## Runtime components

The Windows package includes license files in the tools directory for FFmpeg, Node.js, yt-dlp, ONNX Runtime and nnnoiseless. Copies are in the [source repository](https://github.com/noqter/QUANT/tree/main/tools). The Microsoft Visual C++ runtime, U-2-Net model and other third-party files remain subject to their own terms.

Some features fetch additional components on first use, including [WinDivert](https://github.com/basil00/WinDivert/releases/tag/v2.2.2) and [Spleeter models](https://github.com/k2-fsa/sherpa-onnx/releases/tag/source-separation-models). The assistant downloads the [Whisper small model](https://huggingface.co/ggerganov/whisper.cpp) under the MIT license when the user turns on speech. Review the applicable upstream terms before redistributing these components.

## Native macOS build

The native core includes the first-party Swift app, a PDF writer and a Rust helper built from this tree. The core uses the same [nnnoiseless](tools/nnnoiseless-LICENSE.txt) library as the other desktop builds for optional offline speech cleanup. Its notice is bundled in `Contents/Resources/licenses`. The core can also use compatible tools installed on the user's Mac. The optional [bundle stages](macos/build.sh) copy additional software, notices and provenance into the app. Check `Contents/Resources/licenses` in the actual bundle.

| Optional stage | Contents | Records |
| --- | --- | --- |
| [Phone and online helpers](macos/fetch-tools.sh) | Node.js and yt-dlp | `QUANT-Helper-Sources.txt` and bundled license files |
| [Voice Split](macos/fetch-onnx.sh) | ONNX Runtime for Apple silicon and the int8 Spleeter two-stem models from sherpa-onnx | `QUANT-Voice-Split-Sources.txt`, model notices and ONNX Runtime licenses |
| [Media tools](macos/stage-ffmpeg15.py) | FFmpeg, ffprobe and the required dynamic libraries from pinned Homebrew bottles | `FFmpeg/README.txt`, `FFmpeg/bottles.json` and the staged license files |
| [Local media alternative](macos/stage-ffmpeg.py) | A compatible local Homebrew toolchain with its dependency set | The notices and inventory produced for that specific build |

The expanded macOS recipe is for private local use. The media bundle's notice identifies GPL-enabled components and states that corresponding source is absent. Its recorded download locations and checksums alone do not provide that source. Review each binary, linked library, model, attribution and applicable source obligation before distributing any package. Code signing and notarization are separate release steps. LibreOffice, OBS Studio, microphone loopback devices and optional local voice-conversion servers are external installations.
