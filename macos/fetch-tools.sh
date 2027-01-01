#!/bin/sh
# Stage pinned official binaries and notices for a local macOS build.
# Usage: macos/fetch-tools.sh [--verify] STAGING_DIRECTORY
# QUANT_ARCH selects arm64, x86_64 or universal. The default is the host.
# Verification works offline. No downloaded program is executed. You can set
# QUANT_ARCHIVES to an absolute directory of files under their upstream names.
# When set, every file is required and staging never uses the network.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
umask 022

arm_archive=6c0bb15defe2f5ce840456c1fbb47a9e53a5783ae6a6da0014b73bb81f0d2d20
x86_archive=ebe87985d5839d0a8e44eadaab59b7beb8c06e5f76edd492c3f00c4859311fc9
arm_node=7bc30ef77e903a8c55b5a37593066215598f18069d0f054d4b90db5011749470
x86_node=e1c662e6fbcaa462bebf5aad30346e71c77ee18fb4b82cce2acdef5613985bda

helper_sources() (
    case "$1" in
        arm64)
            platform='Apple Silicon'
            origin='bin/node from the official darwin-arm64 archive.'
            archives='https://nodejs.org/dist/v26.15.1/node-v26.15.1-darwin-arm64.tar.xz'
            checksums="$arm_archive"
            ;;
        x86_64)
            platform='Intel x86_64'
            origin='bin/node from the official darwin-x64 archive.'
            archives='https://nodejs.org/dist/v26.15.1/node-v26.15.1-darwin-x64.tar.xz'
            checksums="$x86_archive"
            ;;
        universal)
            platform='Apple Silicon and Intel'
            origin='a universal binary made with lipo from the two unmodified upstream slices.'
            archives='https://nodejs.org/dist/v26.15.1/node-v26.15.1-darwin-arm64.tar.xz
https://nodejs.org/dist/v26.15.1/node-v26.15.1-darwin-x64.tar.xz'
            checksums="arm64 $arm_archive
SHA-256  x86_64 $x86_archive"
            ;;
        *) echo "Unsupported Node architecture: $1" >&2; exit 1 ;;
    esac
    cat <<NOTICES
QUANT for macOS
Additional command-line helpers

QUANT invokes the following unmodified upstream programs as separate processes.
The programs and their bundled dependencies retain their own licenses.

Node.js v26.15.1 LTS for $platform

The file named node is $origin
The MIT license and bundled component notices are in node-LICENSE.txt.
Release and SHA-256 checksums
https://nodejs.org/en/blog/release/v26.15.1
https://nodejs.org/dist/v26.15.1/SHASUMS256.txt
Binary archive
$archives
SHA-256  $checksums
Source
https://nodejs.org/dist/v26.15.1/node-v26.15.1.tar.xz

yt-dlp 2026.12.12 for macOS

The file named yt-dlp is the universal yt-dlp_macos executable. The combined
PyInstaller build is available under GPL version 3 or later. See
yt-dlp-GPL-3.0.txt for its terms. The core project's Unlicense appears in
yt-dlp-LICENSE.txt. The additional notices and upstream source locations
for bundled components appear in yt-dlp-THIRD_PARTY_LICENSES.txt.
Release and SHA-256 checksums
https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.12
https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/SHA2-256SUMS
Executable
https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos
SHA-256  1f5896e8d8f6a29c97ce1b9831923284cbe852d086a52b9d7286065e5bbed619
Source and build instructions
https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp.tar.gz
https://github.com/yt-dlp/yt-dlp/tree/2026.12.12#compiling
https://github.com/yt-dlp/yt-dlp/blob/2026.12.12/THIRD_PARTY_LICENSES.txt
NOTICES
)

verify_node() (
    case "$(lipo -archs tools/node)" in
        arm64)
            arch=arm64
            echo "$arm_node  tools/node" | shasum -a 256 -c
            ;;
        x86_64)
            arch=x86_64
            echo "$x86_node  tools/node" | shasum -a 256 -c
            ;;
        'x86_64 arm64'|'arm64 x86_64')
            arch=universal
            scratch=$(mktemp -d "${TMPDIR:-/tmp}/quant-node.XXXXXXXX")
            trap 'rm -rf "$scratch"' EXIT
            trap 'exit 1' HUP INT TERM
            for slice in arm64 x86_64; do
                lipo tools/node -thin "$slice" -output "$scratch/$slice"
                case "$slice" in
                    arm64) hash=$arm_node ;;
                    x86_64) hash=$x86_node ;;
                esac
                echo "$hash  $scratch/$slice" | shasum -a 256 -c
            done
            ;;
        *) echo "Unsupported Node architectures." >&2; exit 1 ;;
    esac
    codesign --verify --strict --all-architectures -R='anchor apple generic and certificate leaf[subject.OU] = "HX7739G8FX" and identifier "node"' tools/node
    if [ -n "${1:-}" ] && [ "$arch" != "$1" ]; then
        echo "Expected $1 Node, found $arch." >&2
        exit 1
    fi
    helper_sources "$arch" | cmp - licenses/QUANT-Helper-Sources.txt
)

verify_helpers() (
    cd -- "$1"
    # ditto preserves links. Hashing their current targets would accept
    # an app that breaks when its original staging directory disappears.
    special=$(find -P tools licenses ! -type d ! -type f -print)
    if [ -n "$special" ]; then
        echo "Package the actual helper files. Symbolic links and special files cannot be bundled." >&2
        exit 1
    fi
    shasum -a 256 -c <<'HASHES'
1f5896e8d8f6a29c97ce1b9831923284cbe852d086a52b9d7286065e5bbed619  tools/yt-dlp
1566d3e45ef9276ddbf693d9eb7e4fa60d25261c13f9feebb800158294d88cc8  licenses/node-LICENSE.txt
3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986  licenses/yt-dlp-GPL-3.0.txt
7e12e5df4bae12cb21581ba157ced20e1986a0508dd10d0e8a4ab9a4cf94e85c  licenses/yt-dlp-LICENSE.txt
510233b06ab5222b087d3384ac82ee3f369fde9991fb71e08175d88b72383584  licenses/yt-dlp-THIRD_PARTY_LICENSES.txt
HASHES
    for helper in tools/node tools/yt-dlp; do
        if [ ! -x "$helper" ]; then
            echo "$helper must be executable." >&2
            exit 1
        fi
    done
    verify_node "${2:-}"
    codesign --verify --strict --all-architectures tools/yt-dlp
)

download_helper() {
    # An explicit archive directory selects offline staging. A missing file
    # must fail here so staging never silently contacts a remote host.
    if [ -n "${QUANT_ARCHIVES:-}" ]; then
        cp "$QUANT_ARCHIVES/${1##*/}" "$2"
        return
    fi
    curl -q --fail --silent --show-error --location --retry 2 --connect-timeout 20 \
        --max-time 300 --proto '=https' --proto-redir '=https' --output "$2" "$1"
}

extract_node() (
    case "$1" in
        arm64) platform=arm64; hash=$arm_archive ;;
        x86_64) platform=x64; hash=$x86_archive ;;
        *) exit 1 ;;
    esac
    node="node-v26.15.1-darwin-$platform"
    download_helper "https://nodejs.org/dist/v26.15.1/$node.tar.xz" "$node.tar.xz"
    echo "$hash  $node.tar.xz" | shasum -a 256 -c
    tar -xJf "$node.tar.xz" "$node/bin/node" "$node/LICENSE"
)

if [ "$#" = 2 ] && [ "$1" = --verify ]; then
    verify_helpers "$2" "${QUANT_ARCH:-}"
    exit 0
fi
if [ "$#" != 1 ] || [ -z "$1" ] || [ "$1" = --verify ]; then
    echo "Usage: $0 [--verify] STAGING_DIRECTORY" >&2
    exit 2
fi
arch=${QUANT_ARCH:-$(uname -m)}
case "$arch" in
    arm64|x86_64|universal) ;;
    *) echo "QUANT_ARCH must be arm64, x86_64 or universal." >&2; exit 2 ;;
esac
mkdir -p -- "$1"
cd -- "$1"
for folder in tools licenses; do
    if [ -L "$folder" ]; then
        echo "Refusing symbolic link $folder" >&2
        exit 1
    fi
    mkdir -p "$folder"
done
stage=$(mktemp -d .quant-tools.XXXXXXXX)
trap 'rm -r "$stage"' EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$stage/tools" "$stage/licenses"
(
    cd "$stage"
    case "$arch" in
        arm64|x86_64)
            extract_node "$arch"
            case "$arch" in arm64) platform=arm64 ;; x86_64) platform=x64 ;; esac
            node="node-v26.15.1-darwin-$platform"
            mv "$node/bin/node" tools/node
            mv "$node/LICENSE" licenses/node-LICENSE.txt
            ;;
        universal)
            extract_node arm64
            extract_node x86_64
            arm=node-v26.15.1-darwin-arm64
            x86=node-v26.15.1-darwin-x64
            cmp "$arm/LICENSE" "$x86/LICENSE"
            lipo -create "$arm/bin/node" "$x86/bin/node" -output tools/node
            mv "$arm/LICENSE" licenses/node-LICENSE.txt
            ;;
    esac
    base=https://raw.githubusercontent.com/yt-dlp/yt-dlp/2026.12.12
    download_helper https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos tools/yt-dlp
    download_helper "$base/LICENSE" licenses/yt-dlp-LICENSE.txt
    download_helper "$base/THIRD_PARTY_LICENSES.txt" licenses/yt-dlp-THIRD_PARTY_LICENSES.txt
    download_helper https://www.gnu.org/licenses/gpl-3.0.txt licenses/yt-dlp-GPL-3.0.txt
    chmod 755 tools/node tools/yt-dlp
    helper_sources "$arch" > licenses/QUANT-Helper-Sources.txt
)
verify_helpers "$stage" "$arch"
for src in "$stage"/tools/* "$stage"/licenses/*; do
    dest=${src#*/}
    if [ -L "$dest" ] || { [ -e "$dest" ] && ! cmp -s "$src" "$dest"; }; then
        echo "Refusing to overwrite $dest. Choose a fresh staging directory." >&2
        exit 1
    fi
done
for src in "$stage"/tools/* "$stage"/licenses/*; do
    dest=${src#*/}
    if [ ! -e "$dest" ]; then mv "$src" "$dest"; fi
done
verify_helpers . "$arch"
