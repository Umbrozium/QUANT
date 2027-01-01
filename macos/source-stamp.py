"""Detect mixed source and binary revisions in local builds and CI."""
import hashlib
from pathlib import Path


def source_stamp(root, *, engine_only=False):
    # Include file names and bytes only. Worktrees, timestamps and local
    # developer settings must not affect the result. Unrelated docs and
    # tests can change without rebuilding the app.
    inputs = ["Cargo.toml", "Cargo.lock", "build.rs", "ui/en.json", "ui/converter.json", "ui/symbols.json",
              "macos/engine-env.sh"]
    patterns = ["src/**/*.rs"]
    if engine_only:
        # Cargo also caches tests that embed the catalog and shared fixtures.
        # A test-only change needs a fresh test executable, not a new app stamp.
        patterns.extend(["tests/**/*.rs", "tests/**/*.json"])
    else:
        inputs.extend(["icon.ico", "LICENSE", "THIRD_PARTY.md", "macos/build.sh", "macos/ax-sdk.sh",
                       "macos/Icon.swift", "macos/Info.plist",
                       "ui/icons.json", "ui/mark.png",
                       "ui/mobile.html", "ui/bridge.cjs", "ui/mac-rtsp.cjs", "ui/mac-camera.js", "ui/mac-mirror.js"])
        patterns.extend(["tools/*-LICENSE.txt", "macos/Helpers/*.swift", "macos/VirtualMic/*.c",
                         "macos/VirtualMic/*.sh", "macos/VirtualMic/Info.plist", "macos/Sources/*.[hm]",
                         "macos/Sources/*.swift", "macos/Resources/*.lproj/*.strings"])
    for pattern in patterns:
        inputs.extend(str(path.relative_to(root)) for path in root.glob(pattern))
    digest = hashlib.sha256()
    for name in sorted(inputs):
        digest.update(name.encode("utf-8") + b"\0")
        digest.update(hashlib.sha256((root / name).read_bytes()).digest())
    return digest.hexdigest()


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", action="store_true", help="Hash inputs to the Rust helper and its tests.")
    print(source_stamp(Path(__file__).resolve().parents[1], engine_only=parser.parse_args().engine))
