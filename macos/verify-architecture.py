#!/usr/bin/env python3
"""Check native macOS files before packaging them."""

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

MAGICS = {bytes.fromhex(value) for value in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe",
    "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
)}
ARCHES = {"arm64": {"arm64"}, "x86_64": {"x86_64"}, "universal": {"arm64", "x86_64"}}


def version(text):
    parts = tuple(map(int, text.split(".")))
    return (parts + (0, 0, 0))[:3]


def xcrun(*args):
    return subprocess.run(["xcrun", *map(str, args)], check=True, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout


def walk_error(error):
    raise error


def files(path):
    if path.is_symlink():
        raise ValueError(f"Nonportable symbolic link: {path}")
    if path.is_file():
        yield path
        return
    if not path.is_dir() or path.is_symlink():
        raise ValueError(f"Missing or invalid directory: {path}")
    root = path.resolve()
    for folder, dirs, names in os.walk(root, followlinks=False, onerror=walk_error):
        for name in sorted(dirs + names):
            item = Path(folder) / name
            if item.is_symlink():
                if item.readlink().is_absolute() or not item.resolve(strict=True).is_relative_to(root):
                    raise ValueError(f"Nonportable symbolic link: {item}")
            elif item.is_file():
                yield item


def check(path, arches, maximum):
    with path.open("rb") as stream:
        magic = stream.read(4)
    if magic not in MAGICS:
        if path.suffix in (".dylib", ".so") or os.access(path, os.X_OK):
            raise ValueError(f"Expected a Mach-O file: {path}")
        return False
    actual = set(xcrun("lipo", "-archs", path).split())
    if not arches <= actual:
        raise ValueError(f"{path}: missing architecture {', '.join(sorted(arches - actual))}")
    for arch in sorted(arches):
        build = xcrun("vtool", "-arch", arch, "-show-build", path)
        minimum = re.search(r"^\s*minos\s+([\d.]+)", build, re.M)
        if minimum is None:
            minimum = re.search(r"cmd LC_VERSION_MIN_MACOSX[\s\S]*?^\s*version\s+([\d.]+)", build, re.M)
        platform = re.search(r"^\s*platform\s+(\S+)", build, re.M)
        if not minimum or (platform and platform.group(1) not in ("MACOS", "1")):
            raise ValueError(f"{path} [{arch}]: missing macOS deployment information")
        if version(minimum.group(1)) > maximum:
            raise ValueError(f"{path} [{arch}]: requires macOS {minimum.group(1)}")
    return True


def ffmpeg_libraries(stage, arch):
    """Return only the staged libraries reachable from both FFmpeg tools."""
    pending = [stage / "tools" / name for name in ("ffmpeg", "ffprobe")]
    seen = set()
    while pending:
        path = pending.pop()
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"Missing or linked FFmpeg component: {path}")
        links = xcrun("otool", "-arch", "all" if arch == "universal" else arch, "-L", path)
        for line in links.splitlines():
            if " (compatibility version " not in line:
                continue
            name = line.strip().split(" (compatibility version ", 1)[0]
            if name.startswith(("/System/Library/", "/usr/lib/")):
                continue
            prefixes = ("@loader_path/", "@executable_path/../lib/")
            prefix = next((p for p in prefixes if name.startswith(p)), None)
            library = name[len(prefix):] if prefix else ""
            if (not library or "/" in library or not library.endswith(".dylib")
                    or (prefix == "@loader_path/" and path.parent == stage / "tools")):
                raise ValueError(f"Nonportable FFmpeg dependency in {path}: {name}")
            if library not in seen:
                seen.add(library)
                pending.append(stage / "lib" / library)
    return sorted(seen)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", required=True, choices=ARCHES)
    parser.add_argument("--max-macos", default="15.0")
    parser.add_argument("--ffmpeg-libraries", action="store_true",
                        help="List the reachable libraries in an FFmpeg stage.")
    parser.add_argument("paths", nargs="+", type=Path)
    args = parser.parse_args()
    if not re.fullmatch(r"\d+(?:\.\d+){0,2}", args.max_macos):
        parser.error("Invalid macOS version")
    try:
        if args.ffmpeg_libraries:
            if len(args.paths) != 1:
                parser.error("Pass one FFmpeg stage directory")
            print("\n".join(ffmpeg_libraries(args.paths[0], args.arch)))
            return 0
        count = 0
        seen = set()
        for root in args.paths:
            for path in files(root):
                key = path.resolve()
                if key not in seen:
                    seen.add(key)
                    count += check(path, ARCHES[args.arch], version(args.max_macos))
        if not count:
            raise ValueError("No native macOS files found")
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"Architecture check failed. {error}", file=sys.stderr)
        return 1
    print(f"Checked {count} native macOS files for {args.arch}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
