#!/bin/bash
# Build the native macOS app and shared Rust helper.
# QUANT_ARCH selects arm64, x86_64 or universal. Helper stages are optional.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == Darwin ]] || { echo 'Build this target on macOS.' >&2; exit 1; }
host="$(uname -m)"
QUANT_ARCH="${QUANT_ARCH:-$host}"
case "$host" in arm64|x86_64) ;; *) echo "Unsupported macOS host: $host" >&2; exit 1 ;; esac
case "$QUANT_ARCH" in
    arm64) arches=(arm64) ;;
    x86_64) arches=(x86_64) ;;
    universal) arches=(arm64 x86_64) ;;
    *) echo 'QUANT_ARCH must be arm64, x86_64 or universal.' >&2; exit 1 ;;
esac
export QUANT_ARCH
if [[ "${QUANT_EXPERIMENTAL_LIMITER:-0}" == 1 && "${QUANT_SIGN_IDENTITY:--}" != "-" ]]; then
    echo "The temporary PF limiter is only for local, ad hoc builds." >&2
    exit 1
fi
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

if [[ "${QUANT_MIC_INSTALLER:-0}" == 1 && "${QUANT_SIGN_IDENTITY:--}" != "-" ]]; then
    echo "The unsigned microphone test package is only for local, ad hoc builds." >&2
    exit 1
fi

# Check installed targets before building. Use CARGO_NET_OFFLINE=true with a prepared cache.
export RUSTUP_AUTO_INSTALL=0
source macos/engine-env.sh
for cpu in "${arches[@]}"; do
    case "$cpu" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
    esac
    libdir="$(rustc --print target-libdir --target "$target")"
    if ! compgen -G "$libdir/libstd-*.rlib" >/dev/null; then
        echo "Rust target $target is missing. Prepare it before building." >&2
        exit 1
    fi
done

out="${1:-$PWD/dist/macos}"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
stage="$(mktemp -d "$out/.quant.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/QUANT.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources/"{ui,tools,licenses} "$stage/QUANT.iconset"
python3 macos/source-stamp.py > "$resources/build-inputs.sha256"
cp macos/Info.plist "$app/Contents/"
if [[ "${QUANT_EXPERIMENTAL_LIMITER:-0}" == 1 ]]; then
    plutil -insert QUANTExperimentalLimiter -bool YES "$app/Contents/Info.plist"
fi
if [[ "${QUANT_MIC_INSTALLER:-0}" == 1 ]]; then
    macos/VirtualMic/package.sh "$resources"
    digest="$(shasum -a 256 "$resources/QUANTMicrophone.pkg" | awk '{print $1}')"
    plutil -insert QUANTMicPackageSHA256 -string "$digest" "$app/Contents/Info.plist"
fi
plutil -lint "$app/Contents/Info.plist"
cp ui/{en.json,converter.json,symbols.json,icons.json,mark.png,mobile.html,bridge.cjs,mac-rtsp.cjs,mac-camera.js,mac-mirror.js} "$resources/ui/"
for localization in macos/Resources/*.lproj; do
    plutil -lint "$localization"/*.strings
    cp -R "$localization" "$resources/"
done
cp LICENSE THIRD_PARTY.md "$resources/licenses/"
cp tools/*-LICENSE.txt "$resources/licenses/"

for stagevar in QUANT_HELPERS QUANT_ONNX QUANT_FFMPEG; do
    source_path="${!stagevar:-}"
    [[ -z "$source_path" ]] && continue
    max_macos=15.0
    case "$stagevar" in
        QUANT_HELPERS)
            macos/fetch-tools.sh --verify "$source_path"
            [[ -x "$source_path/tools/node" && -x "$source_path/tools/yt-dlp" ]]
            ;;
        QUANT_ONNX)
            macos/fetch-onnx.sh --verify "$source_path"
            [[ -f "$source_path/tools/libonnxruntime.dylib" ]]
            ;;
        QUANT_FFMPEG)
            [[ -x "$source_path/tools/ffmpeg" && -x "$source_path/tools/ffprobe" && -d "$source_path/lib" ]]
            [[ -f "$source_path/licenses/FFmpeg/minimum-macos.txt" ]]
            if [[ "$(cut -d. -f1 "$source_path/licenses/FFmpeg/minimum-macos.txt")" == 27 ]]; then
                # Both the Swift and Rust helper lookup gate this optional build.
                max_macos=27.0
                touch "$resources/tools/ffmpeg.macos27"
            fi
            ;;
    esac
    # Verify the supplied native files, then copy only the named components.
    python3 macos/verify-architecture.py --arch "$QUANT_ARCH" --max-macos "$max_macos" "$source_path/tools"
    for folder in lib Frameworks; do
        [[ -d "$source_path/$folder" ]] || continue
        python3 macos/verify-architecture.py --arch "$QUANT_ARCH" --max-macos "$max_macos" "$source_path/$folder"
    done
    [[ ! -d "$source_path/Frameworks" ]] || { echo 'Unlisted framework directory.' >&2; exit 1; }
    case "$stagevar" in
        QUANT_HELPERS)
            [[ ! -d "$source_path/lib" ]] || { echo 'Unlisted helper libraries.' >&2; exit 1; }
            cp "$source_path"/licenses/{QUANT-Helper-Sources,node-LICENSE,yt-dlp-GPL-3.0,yt-dlp-LICENSE,yt-dlp-THIRD_PARTY_LICENSES}.txt "$resources/licenses/"
            for name in node yt-dlp; do ditto "$source_path/tools/$name" "$resources/tools/$name"; done
            ;;
        QUANT_ONNX)
            [[ ! -d "$source_path/lib" ]] || { echo 'Unlisted ONNX libraries.' >&2; exit 1; }
            cp "$source_path"/licenses/{QUANT-Voice-Split-Sources,Spleeter-LICENSE,onnxruntime-LICENSE,onnxruntime-ThirdPartyNotices,sherpa-onnx-LICENSE}.txt "$resources/licenses/"
            ditto "$source_path/tools/libonnxruntime.dylib" "$resources/tools/libonnxruntime.dylib"
            model=sherpa-onnx-spleeter-2stems-int8
            mkdir -p "$resources/tools/$model"
            for name in vocals.int8.onnx accompaniment.int8.onnx; do
                ditto "$source_path/tools/$model/$name" "$resources/tools/$model/$name"
            done
            ;;
        QUANT_FFMPEG)
            [[ -z "$(find -P "$source_path/licenses/FFmpeg" ! -type d ! -type f -print -quit)" ]] || {
                echo 'Unexpected link or special file in FFmpeg notices.' >&2; exit 1
            }
            ditto "$source_path/licenses/FFmpeg" "$resources/licenses/FFmpeg"
            for name in ffmpeg ffprobe; do ditto "$source_path/tools/$name" "$resources/tools/$name"; done
            libraries="$(python3 macos/verify-architecture.py --arch "$QUANT_ARCH" --ffmpeg-libraries "$source_path")"
            mkdir -p "$resources/lib"
            while IFS= read -r name; do
                [[ -n "$name" ]] || continue
                ditto "$source_path/lib/$name" "$resources/lib/$name"
            done <<< "$libraries"
            ;;
    esac
done
cp -R macos/Sources "$stage/Sources"
xcrun swift macos/Icon.swift icon.ico "$stage/QUANT.iconset"
iconutil -c icns "$stage/QUANT.iconset" -o "$resources/QUANT.icns"

# Keep local paths out of Rust panic strings. Respect explicit compiler flags.
# Encoded flags preserve spaces in paths.
if [[ -z "${CARGO_ENCODED_RUSTFLAGS:-}" && -z "${RUSTFLAGS:-}" ]]; then
    flags="--remap-path-prefix=$HOME=/user"
    cargo_home="${CARGO_HOME:-$HOME/.cargo}"
    if [[ -d "$cargo_home" ]]; then
        flags+=$'\x1f'"--remap-path-prefix=$(cd "$cargo_home" && pwd -P)=/cargo"
    fi
    flags+=$'\x1f'"--remap-path-prefix=$(pwd -P)=/quant"
    export CARGO_ENCODED_RUSTFLAGS="$flags"
fi
rust_host="$(rustc -vV | sed -n 's/^host: //p')"
target_dir="$CARGO_TARGET_DIR"
[[ "$target_dir" == /* ]] || target_dir="$PWD/$target_dir"
export CARGO_TARGET_DIR="$target_dir"
ax_flag="$(bash macos/ax-sdk.sh)"
engines=()
pdf_helpers=()
uis=()
strings=()
# SwiftUI emits many long local names. Omit those at link time, before
# signing. Keep them for debugging and opt-in symbolized release builds.
# Diagnose crossings at the SDK boundary without changing language mode.
# Local builds may use a newer SDK with newly deprecated APIs.
swift_checks=(-swift-version 5 -strict-concurrency=complete)
if [[ "${QUANT_EXPERIMENTAL_LIMITER:-0}" == 1 ]]; then
    swift_checks+=(-D QUANT_EXPERIMENTAL_LIMITER)
fi
if [[ "${QUANT_WARNINGS_AS_ERRORS:-0}" == 1 ]]; then
    swift_checks+=(-warnings-as-errors)
fi
swift_link=()
if [[ "${QUANT_KEEP_SYMBOLS:-0}" != 1 && "${SWIFT_OPT:--O}" != -Onone ]]; then
    swift_link=(-Xlinker -x)
fi
if [[ "${QUANT_CHECK_STRINGS:-0}" == 1 ]]; then
    mkdir "$stage/strings"
    strings=(-emit-localized-strings -emit-localized-strings-path "$stage/strings")
fi
# Give the compiler stable object names in batch mode. Without this map
# the driver can point the linker at different temporary files.
python3 - "$stage" > "$stage/objects.json" <<'PY'
import json, pathlib, sys
stage = pathlib.Path(sys.argv[1])
print(json.dumps({str(p): {"object": str(stage / (p.stem + ".o"))}
                  for p in (stage / "Sources").glob("*.swift")}))
PY
for cpu in "${arches[@]}"; do
    case "$cpu" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
    esac
    if [[ "$QUANT_ARCH" == "$host" && "$rust_host" == "$target" && -z "${CARGO_BUILD_TARGET:-}" ]]; then
        # Preserve Cargo's native release output for the default build.
        cargo build --locked --release --bin quant-mac-engine
        engines+=("$target_dir/release/quant-mac-engine")
    else
        cargo build --locked --release --target "$target" --bin quant-mac-engine
        engines+=("$target_dir/$target/release/quant-mac-engine")
    fi
    xcrun swiftc "${swift_checks[@]}" -target "$cpu-apple-macosx15.0" -parse-as-library -O \
        ${swift_link[@]+"${swift_link[@]}"} macos/Helpers/RewritePDF.swift "$stage/Sources/PaperPDF.swift" \
        -o "$stage/quant-mac-pdf-$cpu"
    pdf_helpers+=("$stage/quant-mac-pdf-$cpu")
    xcrun clang -target "$cpu-apple-macosx15.0" -fobjc-arc -fobjc-exceptions -fobjc-arc-exceptions \
        -O2 -c "$stage/Sources/MicEngineGuard.m" -o "$stage/MicEngineGuard-$cpu.o"
    xcrun swiftc ${strings[@]+"${strings[@]}"} -D "$ax_flag" "${swift_checks[@]}" -target "$cpu-apple-macosx15.0" -parse-as-library \
        -import-objc-header "$stage/Sources/MicEngineGuard.h" "$stage/MicEngineGuard-$cpu.o" \
        ${swift_link[@]+"${swift_link[@]}"} -enable-batch-mode -output-file-map "$stage/objects.json" \
        -module-name QUANT -j "${SWIFT_JOBS:-6}" "${SWIFT_OPT:--O}" \
        "$stage"/Sources/*.swift -o "$stage/QUANT-$cpu"
    uis+=("$stage/QUANT-$cpu")
    if [[ "${#strings[@]}" -gt 0 ]]; then
        python3 macos/check-localizations.py "$stage/strings"
        strings=()
    fi
done
if [[ "$QUANT_ARCH" == universal ]]; then
    xcrun lipo -create "${engines[@]}" -output "$resources/tools/quant-mac-engine"
    xcrun lipo -create "${pdf_helpers[@]}" -output "$resources/tools/quant-mac-pdf"
    xcrun lipo -create "${uis[@]}" -output "$app/Contents/MacOS/QUANT"
else
    cp "${engines[0]}" "$resources/tools/quant-mac-engine"
    cp "${pdf_helpers[0]}" "$resources/tools/quant-mac-pdf"
    cp "${uis[0]}" "$app/Contents/MacOS/QUANT"
fi
python3 macos/source-stamp.py | cmp -s - "$resources/build-inputs.sha256" || {
    echo 'Source files changed during the build. Build again before publishing.' >&2
    exit 1
}
python3 macos/verify-architecture.py --arch "$QUANT_ARCH" \
    "$resources/tools/quant-mac-engine" "$resources/tools/quant-mac-pdf" "$app/Contents/MacOS/QUANT"
codesign --force --sign - --timestamp=none "$resources/tools/quant-mac-engine" "$resources/tools/quant-mac-pdf"
# Local builds are ad hoc signed unless a developer explicitly selects an
# identity. Never choose a key automatically or fall back on failure.
codesign --force --sign "${QUANT_SIGN_IDENTITY:--}" --timestamp=none "$app"
codesign --verify --strict --deep --all-architectures "$app"
if [[ "$QUANT_ARCH" == universal || "$QUANT_ARCH" == "$host" ]]; then
    "$app/Contents/MacOS/QUANT" --check-package
else
    echo "Package launch check skipped for $QUANT_ARCH on $host. Run it on a matching Mac."
fi
xcrun swift macos/PublishApp.swift "$stage"
echo "Ready: $out/QUANT.app"
