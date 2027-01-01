#!/bin/bash
# Builds only. Never installs the driver or changes audio settings.
set -euo pipefail
[[ $# == 1 && -n "$1" ]] || { echo "Usage: $0 OUTPUT_DIRECTORY" >&2; exit 2; }
case "${QUANT_ARCH:-$(uname -m)}" in
    arm64) arch=(-arch arm64) ;;
    x86_64) arch=(-arch x86_64) ;;
    universal) arch=(-arch arm64 -arch x86_64) ;;
    *) echo 'QUANT_ARCH must be arm64, x86_64 or universal.' >&2; exit 2 ;;
esac
mkdir -p "$1"
out="$(cd "$1" && pwd -P)"
case "$out/" in
    /Library/Audio/*|/System/Library/Audio/*|"$HOME"/Library/Audio/*)
        echo 'Choose a private build directory outside the audio plug-in folders.' >&2
        exit 2 ;;
esac
cd "$(dirname "$0")"
bundle=QUANTMicrophone.driver
[[ ! -e "$out/$bundle" && ! -L "$out/$bundle" ]] || {
    echo 'Choose an output directory without an existing QUANTMicrophone.driver.' >&2
    exit 1
}
stage="$(mktemp -d "$out/.virtualmic.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
contents="$stage/$bundle/Contents"
mkdir -p "$contents/MacOS"
cp Info.plist "$contents/"
plutil -lint "$contents/Info.plist"
flags=(-std=c11 -O2 -Wall -Wextra -Werror -Wno-unused-parameter -mmacosx-version-min=15.0 -framework CoreFoundation)
xcrun --sdk macosx clang "${arch[@]}" "${flags[@]}" -bundle -fvisibility=hidden Driver.c -o "$contents/MacOS/QUANTMicrophone"
codesign --force --sign "${QUANT_MIC_SIGN_IDENTITY:--}" --timestamp=none "$stage/$bundle"
codesign --verify --strict --all-architectures "$stage/$bundle"
xcrun --sdk macosx clang "${flags[@]}" Smoke.c -o "$stage/smoke"
if lipo "$contents/MacOS/QUANTMicrophone" -verify_arch "$(uname -m)"; then
    "$stage/smoke" "$stage/$bundle"
else
    echo 'Cross-build only. Run the smoke test on a matching host.' >&2
fi
mv "$stage/$bundle" "$out/"
echo "$out/$bundle"
