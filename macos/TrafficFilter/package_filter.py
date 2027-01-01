"""Add the optional traffic filter to a fresh copy of the ordinary QUANT app."""

import argparse
from datetime import datetime, timezone
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
MACOS = HERE.parent
HOST_ID = "org.quant-community.mac.alpha"
FILTER_ID = HOST_ID + ".traffic-filter"
NETWORK = "com.apple.developer.networking.networkextension"
INSTALL = "com.apple.developer.system-extension.install"


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE).stdout


def template(name, team):
    return plistlib.loads((HERE / name).read_bytes().replace(b"$(TEAM_ID)", team.encode()))


def compile_filter(stage, host, target):
    archs = run("xcrun", "lipo", "-archs", host).decode().split()
    if not archs or not set(archs) <= {"arm64", "x86_64"}:
        raise ValueError("Expected arm64, x86_64 or universal QUANT.")
    header = stage / "Audit.h"
    header.write_text("#include <bsm/libbsm.h>\n")
    slices = []
    for arch in archs:
        binary = stage / arch
        run("xcrun", "--sdk", "macosx", "swiftc", "-target", arch + "-apple-macosx15.0",
            "-O", "-swift-version", "5", "-strict-concurrency=complete", "-warnings-as-errors",
            "-module-name", "QUANTTrafficFilter", "-import-objc-header", header, "-lbsm",
            "-Xlinker", "-no_adhoc_codesign", MACOS / "Sources/TrafficPolicy.swift",
            HERE / "DownloadFilter.swift", HERE / "main.swift", "-o", binary)
        slices.append(binary)
    run("xcrun", "lipo", "-create", *slices, "-output", target)
    run(sys.executable, MACOS / "verify-architecture.py", "--arch",
        "universal" if len(archs) == 2 else archs[0], target)


def signing_settings():
    keys = ("QUANT_TEAM_ID", "QUANT_SIGN_IDENTITY", "QUANT_HOST_PROFILE", "QUANT_FILTER_PROFILE")
    for key in keys:
        if not os.environ.get(key):
            raise ValueError(f"--sign requires {key}.")
    team, identity, host, provider = (os.environ[key] for key in keys)
    if not re.fullmatch("[A-Z0-9]{10}", team) or not re.fullmatch("[A-Fa-f0-9]{40}", identity):
        raise ValueError("Use a ten-character Team ID and the certificate's 40-digit SHA-1 fingerprint.")
    if not all(Path(p).is_file() for p in (host, provider)):
        raise ValueError("Supply both local Developer ID provisioning profiles.")
    return team, identity.lower(), Path(host), Path(provider)


def provision(bundle, profile, entitlements, identity):
    # Decode only the explicitly supplied profiles, and only in --sign mode.
    embedded = bundle / "Contents/embedded.provisionprofile"
    shutil.copyfile(profile, embedded)
    metadata = plistlib.loads(run("/usr/bin/security", "cms", "-D", "-i", embedded))
    allowed = metadata["Entitlements"]
    if (metadata["ExpirationDate"] <= datetime.now(timezone.utc).replace(tzinfo=None)
            or metadata.get("ProvisionsAllDevices") is not True
            or entitlements["com.apple.developer.team-identifier"] not in metadata["TeamIdentifier"]
            or allowed.get("com.apple.application-identifier") != entitlements["com.apple.application-identifier"]
            or not set(entitlements[NETWORK]) <= set(allowed.get(NETWORK, []))
            or (INSTALL in entitlements and allowed.get(INSTALL) is not True)
            or not any(hashlib.sha1(der).hexdigest() == identity for der in metadata["DeveloperCertificates"])):
        raise ValueError(f"Check the Developer ID profile, certificate and capabilities for {bundle.name}.")


def sign(stage, app, extension, team, identity, host_profile, filter_profile):
    host = template("Host.entitlements", team)
    provider = template("Filter.entitlements", team)
    provision(app, host_profile, host, identity)
    provision(extension, filter_profile, provider, identity)
    command = ["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp", "--options", "runtime"]
    resources = app / "Contents/Resources"
    # Sign leaf code before the outer bundle seals its resources.
    for folder in ("lib", "tools"):
        for path in sorted((resources / folder).glob("*")):
            if path.name == "node":
                # Preserve the upstream signature and runtime entitlements verified by fetch-tools.sh.
                run("/usr/bin/codesign", "--verify", "--strict", "--all-architectures",
                    '-R=anchor apple generic and certificate leaf[subject.OU] = "HX7739G8FX" and identifier "node"', path)
            elif path.is_file() and (path.suffix == ".dylib" or os.access(path, os.X_OK)):
                run(*command, path)
    for bundle, entitlements in ((extension, provider), (app, host)):
        path = stage / (bundle.name + ".entitlements")
        path.write_bytes(plistlib.dumps(entitlements))
        run(*command, "--entitlements", path, bundle)
        run("/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures",
            f'-R=anchor apple generic and certificate leaf[subject.OU] = "{team}" and '
            'certificate leaf[field.1.2.840.113635.100.6.1.13] exists', bundle)


def build(source, destination, signed):
    if destination.suffix != ".app" or destination.exists() or destination.is_symlink():
        raise ValueError("Choose a new output .app path.")
    source = source.resolve(strict=True)
    destination = destination.resolve()
    if source in destination.parents:
        raise ValueError("Output must be outside the input app.")
    settings = signing_settings() if signed else None
    team = settings[0] if settings else "UNSIGNED00"
    info = plistlib.loads((source / "Contents/Info.plist").read_bytes())
    if (info["CFBundleIdentifier"] != HOST_ID or info["CFBundleExecutable"] != "QUANT"
            or info.get("QUANTExperimentalLimiter")
            or (source / "Contents/Library/SystemExtensions").exists()
            or any(p.is_symlink() or p.suffix == ".provisionprofile" for p in source.rglob("*"))):
        raise ValueError("Use an ordinary QUANT.app from macos/build.sh.")
    if signed:
        run("/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures", source)
        stamp = source / "Contents/Resources/build-inputs.sha256"
        if stamp.read_bytes() != run(sys.executable, MACOS / "source-stamp.py"):
            raise ValueError("Rebuild QUANT.app from this source tree before signing.")

    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".traffic-", dir=destination.parent) as tmp:
        stage = Path(tmp)
        app = stage / "QUANT.app"
        shutil.copytree(source, app)
        if not signed and (app / "Contents/_CodeSignature").exists():
            run("/usr/bin/codesign", "--remove-signature", app)
        extension = app / "Contents/Library/SystemExtensions" / (FILTER_ID + ".systemextension")
        contents = extension / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        provider = template("Info.plist", team)
        for key in ("CFBundleVersion", "CFBundleShortVersionString"):
            provider[key] = info[key]
        info["QUANTTrafficGroup"] = provider["QUANTTrafficGroup"]
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        (contents / "Info.plist").write_bytes(plistlib.dumps(provider))
        german = contents / "Resources/de.lproj"
        german.mkdir(parents=True)
        (german / "InfoPlist.strings").write_text(
            '"CFBundleDisplayName" = "QUANT Netzwerkfilter";\n'
            '"NSSystemExtensionUsageDescription" = "Begrenze die Downloadgeschwindigkeit '
            'für eine App oder diesen Mac, solange ein QUANT-Limit aktiv ist.";\n')
        compile_filter(stage, app / "Contents/MacOS/QUANT", contents / "MacOS" / provider["CFBundleExecutable"])
        if signed:
            sign(stage, app, extension, *settings)
        else:
            # Exercise the actual dispatch rules and read metadata without
            # launching either staged binary or registering an extension.
            check = stage / "FilterTests"
            run("xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5",
                "-strict-concurrency=complete", "-warnings-as-errors",
                "-import-objc-header", stage / "Audit.h", "-lbsm",
                MACOS / "Sources/TrafficPolicy.swift", HERE / "DownloadFilter.swift",
                HERE / "Tests.swift", "-o", check)
            subprocess.run([check, app], check=True)
        app.rename(destination)
    print("Signed, pending notarization." if signed else "Unsigned inspection copy only.", destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--stage", action="store_true", help="Compile and inspect without signing.")
    mode.add_argument("--sign", action="store_true", help="Use explicit Developer ID settings from README.md.")
    parser.add_argument("input", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        build(args.input, args.output, args.sign)
    except (OSError, KeyError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        parser.error(str(error))
