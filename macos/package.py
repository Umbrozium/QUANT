#!/usr/bin/env python3
"""Archive a locally built QUANT.app with stable entry order, timestamps and modes."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile
import zipfile


def verify(app):
    if app.is_symlink() or app.name != "QUANT.app":
        raise ValueError("Expected a QUANT.app directory")
    with (app / "Contents/Info.plist").open("rb") as stream:
        if plistlib.load(stream)["CFBundleIdentifier"] != "org.quant-community.mac.alpha":
            raise ValueError("Expected the QUANT macOS bundle")
    subprocess.run(["codesign", "--verify", "--strict", "--deep", "--all-architectures", app], check=True)


def write_archive(app, target):
    # This project stages individual binaries and resources, never frameworks
    # or links. Reject new file types until we define their portable encoding.
    with zipfile.ZipFile(target, "x") as archive:
        for path in sorted(app.rglob("*")):
            mode = path.lstat().st_mode
            if stat.S_ISDIR(mode):
                continue
            if not stat.S_ISREG(mode):
                raise ValueError(f"Unexpected link or special file in app: {path.name}")
            item = zipfile.ZipInfo(path.relative_to(app.parent).as_posix())  # 1980-01-01 UTC
            item.create_system = 3
            item.compress_type = zipfile.ZIP_DEFLATED
            item.external_attr = (stat.S_IFREG | (0o755 if mode & 0o111 else 0o644)) << 16
            with path.open("rb") as src, archive.open(item, "w") as dest:
                shutil.copyfileobj(src, dest, length=1024 * 1024)


def package(app, output):
    verify(app)
    if output.suffix != ".zip" or app.resolve() in output.resolve().parents:
        raise ValueError("Choose a new ZIP path outside QUANT.app")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".package-") as directory:
        archive = Path(directory) / "QUANT.zip"
        write_archive(app, archive)
        # Verify the unpacked signature without launching the app.
        subprocess.run(["ditto", "-x", "-k", archive, directory], check=True)
        verify(Path(directory) / app.name)
        digest = hashlib.sha256()
        with archive.open("rb") as src:
            for chunk in iter(lambda: src.read(1024 * 1024), b""):
                digest.update(chunk)
        os.link(archive, output)  # Atomic, fails if another build created the file.
        return digest.hexdigest()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        print(f"{package(args.app, args.output)}  {args.output.name}")
    except (OSError, ValueError, KeyError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        parser.error(str(error))
