#!/bin/bash
# Build a script-free local test package. Never run Installer or touch HAL.
set -euo pipefail
[[ $# == 1 && -n "$1" ]] || { echo "Usage: $0 OUTPUT_DIRECTORY" >&2; exit 2; }
mkdir -p "$1"
out="$(cd "$1" && pwd -P)"
case "$out/" in
    /Library/Audio/*|/System/Library/Audio/*|"$HOME"/Library/Audio/*)
        echo "Use a build folder outside the audio plug-in folders." >&2; exit 2 ;;
esac
pkg="$out/QUANTMicrophone.pkg"
[[ ! -e "$pkg" && ! -L "$pkg" ]] || { echo "Choose a fresh output folder." >&2; exit 1; }
stage="$(mktemp -d "$out/.microphone.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
cd "$(dirname "$0")"
./build.sh "$stage/root"
bundle=QUANTMicrophone.driver
# No relocation, no downgrade, no unrelated plug-in replacement. The parent
# HAL directory isn't part of the payload. Only the driver is installed.
python3 - "$stage/components.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'wb') as f:
    plistlib.dump([dict(RootRelativeBundlePath="QUANTMicrophone.driver",
                        BundleIsRelocatable=False, BundleIsVersionChecked=True,
                        BundleHasStrictIdentifier=True, BundleOverwriteAction="upgrade")], f)
PY
version="$(plutil -extract CFBundleVersion raw -o - Info.plist)"
/usr/bin/pkgbuild --root "$stage/root" --component-plist "$stage/components.plist" \
    --identifier org.quant-community.mac.virtual-mic.pkg --version "$version" \
    --ownership recommended --install-location /Library/Audio/Plug-Ins/HAL "$stage/microphone.pkg"
# Check the actual archived payload, not just the staging tree.
/usr/sbin/pkgutil --expand-full "$stage/microphone.pkg" "$stage/expanded"
python3 - "$stage/expanded" "$bundle" <<'PY'
import pathlib, sys, xml.etree.ElementTree as ET
root, bundle = pathlib.Path(sys.argv[1]), sys.argv[2]
pkg = ET.parse(root / "PackageInfo").getroot()
if (pkg.get("install-location") != "/Library/Audio/Plug-Ins/HAL"
        or pkg.get("identifier") != "org.quant-community.mac.virtual-mic.pkg"
        or pkg.get("auth") != "root" or pkg.get("relocatable") != "false"
        or pkg.find("strict-identifier/bundle[@id='org.quant-community.mac.virtual-mic.driver']") is None
        or pkg.find("scripts") is not None or (root / "Scripts").exists()
        or pkg.find("relocate/bundle") is not None):
    raise SystemExit("Unexpected microphone installation policy")
payload = root / "Payload"
if [p.name for p in payload.iterdir()] != [bundle] or any(p.is_symlink() for p in payload.rglob("*")):
    raise SystemExit("Unexpected microphone payload")
PY
codesign --verify --strict --all-architectures "$stage/expanded/Payload/$bundle"
diff -r "$stage/root/$bundle" "$stage/expanded/Payload/$bundle"
ln "$stage/microphone.pkg" "$pkg"
echo "Verified optional microphone package (no installation)."
