#!/usr/bin/env python3
"""Run the QUANT Mac fixtures against an existing app, without using live inputs."""
import argparse
import concurrent.futures
import json
import os
import platform
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "macos" / "Sources"
TARGET = f"{platform.machine()}-apple-macosx15.0"
# Processor tests compile without application panels. Only fixtures that
# exercise a view opt into its source and the shared AppKit/SwiftUI controls.
BRIDGE = ("Bridge*", "CameraPreview")
MEDIA = ("Media", "MediaCut", "MediaProbe", "VideoCover")
SUITES = {
    "CatalogContractTests": "SharedCatalog", "LibraryTests": "LibraryIndex",
    "TextTests": ("TextTools", "SharedEditorBuffer"), "UtilityTests": "Utilities",
    "ColorsTests": ("Colors", "ColorRendering"),
    "PictureTests": "Pictures", "OnlineTests": "Online", "ScreenTests": ("Screen", "VisionText"),
    "MediaTests": MEDIA, "VideoCoverTests": MEDIA,
    "MicrophoneTests": ("Microphone", "MicVirtual", "MicInstaller", "MicAI", "MicCalibration", "MicController", "MicNarration", "CaptureStorage"),
    "MixerTests": "Mixer", "PhoneTests": ("Phone", "PhonePage"), "BridgeFixtures": BRIDGE,
    "CaptureTests": ("Capture", "CaptureStorage"),
    "FileToolsTests": ("FileTools", "FilingRules", "VisualComparison", "MediaProbe"),
    "SystemToolsTests": ("ClickPlan", "DisplayAdjustment", "NetworkQuality"),
    "ClickerFlowTests": ("ClickPlan", "SharedInputAccess"), "ClickRateTests": ("ClickRate", "ClickKey"),
    "PaperTests": ("Paper", "PaperPDF", "VisionText"), "RecoveryTests": "Recovery",
    "TrafficTests": "TrafficPolicy",
    "LemurInstallerTests": ("LemurInstaller", "LemurFirstSource", "BridgeCameraRelay"),
    "PrivacyTests": ("Privacy", "LimitedDownload", "TrafficPolicy"), "CatalogTests": "*",
}

DEFAULT_SUITES = tuple(SUITES)
# No app, engine, staged tools or optional runtimes. Only the catalog fixture
# reads bundle data, from a link to the checkout's ui directory.
STANDALONE_SUITES = ("CatalogContractTests", "TextTests", "LibraryTests",
                     "ClickerFlowTests", "ClickRateTests", "TrafficTests")
# Includes real WebKit with generated frames, an ephemeral session and loopback only.
for suite in ("PhoneAudioTimingTests", "CameraStreamTests", "BridgeVideoDecoderTests",
              "CameraVideoTests", "CameraWebTests", "CameraJPEGRelayTests", "MirrorEncoderTests"):
    SUITES[suite] = BRIDGE
EXTENDED_SUITES = tuple(SUITES)
# Requires a GUI login. The fixture captures its own generated window only.
SUITES["WindowCaptureTests"] = SUITES["CaptureTests"] + SUITES["ScreenTests"]
# Keep scheduling-sensitive checks away from concurrent compilers in CI
# and local runs alike. Every extended or manual suite also runs alone.
SERIAL_SUITES = (set(SUITES) - set(DEFAULT_SUITES)) | {
    "MicrophoneTests", "MixerTests", "PrivacyTests", "CaptureTests", "BridgeFixtures",
}

def result(name, log, elapsed, failed=False):
    """Distinguish a missing optional check from a suite that never ran."""
    whole = "SKIP suite · "
    check = "SKIP check · "
    lines = log.splitlines()
    skipped = list(dict.fromkeys(line.split(" · ", 1)[1] for line in lines if line.startswith((whole, check))))
    if failed:
        status = "FAIL"
    elif any(line.startswith(whole) for line in lines):
        status = "SKIP"
    else:
        status = "PASS"
    return dict(suite=name, status=status, passed=status == "PASS", skipped=skipped,
                seconds=round(elapsed, 2), details=log.strip()[-65536:])

def meets_requirements(records, names, strict, allowances):
    """In CI a green job must account for every requested suite and check."""
    if sorted(r["suite"] for r in records) != sorted(names):
        return False
    if not any(r["passed"] for r in records):
        return False
    for record in records:
        if record["status"] == "FAIL" or (strict and not record["passed"]):
            return False
        if strict and record["skipped"] and record["suite"] not in allowances:
            return False
    return True


def report(record):
    print(record["status"], record["suite"], record["seconds"], flush=True)
    if record["status"] == "FAIL":
        print(record["details"][-5000:], flush=True)
    for reason in record["skipped"]:
        print("    Skipped ·", reason, flush=True)

def run(args, env, timeout=180):
    p = subprocess.run(args, cwd=ROOT, env=env, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, text=True, errors="replace", timeout=timeout)
    if p.returncode:
        raise RuntimeError(f"{Path(args[0]).name} exited with {p.returncode}\n{p.stdout[-5000:]}")
    return p.stdout

def matching_build(resources, env):
    stamp = resources / "build-inputs.sha256"
    expected = run([sys.executable, ROOT / "macos/source-stamp.py"], env).strip()
    return stamp.is_file() and stamp.read_bytes().strip() == expected.encode("ascii")

def check_phone_files(name, resources):
    # Swift is compiled from this checkout, while the relay and browser code
    # are loaded from the app. Avoid reporting a pass on an earlier sender.
    if name not in ("BridgeFixtures", "CameraStreamTests", "CameraVideoTests", "CameraWebTests"):
        return
    files = ("mobile.html", "bridge.cjs", "mac-rtsp.cjs", "mac-camera.js")
    if name == "BridgeFixtures":
        files += ("mac-mirror.js",)
    for file in files:
        relative = Path("ui") / file
        try:
            if (resources / relative).read_bytes() == (ROOT / relative).read_bytes():
                continue
        except OSError as error:
            raise RuntimeError(f"Cannot read {relative}. Rebuild QUANT.app with macos/build.sh. {error}") from error
        raise RuntimeError(f"Bundled {relative} differs from the checkout. Rebuild QUANT.app with macos/build.sh.")

def test_one(name, env, resources, temp, snapshots, ax_flag, layouts, thread_sanitizer):
    stamp = time.monotonic()
    pattern = SUITES[name]
    folder = temp / name
    folder.mkdir()
    target = folder / name
    # Hosted runners install Node on PATH, outside the app's fixed search
    # directories. Expose that same executable to the loopback fixture only.
    standalone = name in STANDALONE_SUITES
    tools = resources / "tools"
    node = tools / "node"
    log_node = ""
    if not standalone:
        if name == "BridgeFixtures" and not node.exists() and (host_node := shutil.which("node")):
            (folder / "tools").mkdir()
            for helper in tools.iterdir():
                (folder / "tools" / helper.name).symlink_to(helper)
            node = folder / "tools" / "node"
            node.symlink_to(Path(host_node).resolve())
            log_node = "Using Node from PATH for loopback fixtures.\n"
        else:
            (folder / "tools").symlink_to(tools)
        (folder / "lib").symlink_to(resources / "lib")
    if not standalone or name == "CatalogContractTests":
        (folder / "ui").symlink_to(resources / "ui")
    scratch = folder / "test files"
    scratch.mkdir()
    env = dict(env, TMPDIR=str(scratch) + "/", ORT_DISABLE_TELEMETRY="1")
    sources = temp / "Sources"
    patterns = (pattern,) if isinstance(pattern, str) else pattern
    # These fixtures compile without the app shell or its command launcher.
    files = {sources / "SharedError.swift"} if standalone else {
        source for source in sources.glob("Shared*.swift") if not source.name.endswith("Views.swift")
    }
    for glob in patterns:
        files.update(sources.glob(glob + ".swift"))
    if name in ("FileToolsTests", "CaptureTests", "MicrophoneTests", "OnlineTests", "RecoveryTests"):
        files.add(temp / "Tests" / "ACLFixture.swift")
    if name == "CatalogTests":
        files.add(temp / "Tests" / "QuickGuideTests.swift")
    files.add(temp / "Tests" / (name + ".swift"))
    camera_video = name in ("CameraVideoTests", "CameraWebTests")
    if camera_video:
        files.add(temp / "Tests" / "CameraStreamTests.swift")
    files = sorted(files - {sources / "QuantApp.swift"})
    # As in build.sh, give the batch compiler and linker the same object paths.
    # Each suite has a private folder, even when it shares sources with others.
    objects = folder / "objects.json"
    objects.write_text(json.dumps({str(p): {"object": str(folder / f"{i}.o")}
                                   for i, p in enumerate(files)}))
    cmd = ["xcrun", "swiftc", "-D", ax_flag, "-swift-version", "5", "-target", TARGET,
           "-parse-as-library", "-enable-batch-mode", "-output-file-map", objects,
           "-j", "2"] + files + ["-o", target]
    if env.get("QUANT_WARNINGS_AS_ERRORS") == "1":
        cmd.insert(2, "-warnings-as-errors")
    if camera_video:
        cmd[2:2] = ["-D", "CAMERA_VIDEO_TESTS"]
    if name in SERIAL_SUITES:
        cmd.insert(2, "-O")
    if thread_sanitizer:
        cmd[2:2] = ["-sanitize=thread", "-g"]
    try:
        log = "Thread Sanitizer enabled for this fixture.\n" if thread_sanitizer else ""
        expected = {
            "CatalogTests": ("en.json", "converter.json", "symbols.json"),
            "MediaTests": ("en.json", "converter.json"), "OnlineTests": ("en.json", "converter.json"),
            "CatalogContractTests": ("en.json",), "UtilityTests": ("symbols.json",),
        }
        for file in expected.get(name, ()):
            relative = Path("ui", file)
            if (resources / relative).read_bytes() != (ROOT / relative).read_bytes():
                raise RuntimeError(f"Bundled {relative} differs from the checkout. Rebuild QUANT.app.")
        check_phone_files(name, resources)
        if sources / "Microphone.swift" in files:
            guard = folder / "MicEngineGuard.o"
            clang = ["xcrun", "clang", "-target", TARGET, "-fobjc-arc",
                     "-fobjc-exceptions", "-fobjc-arc-exceptions", "-O2"]
            if thread_sanitizer:
                clang += ["-fsanitize=thread", "-g"]
            log += run(clang + ["-c", sources / "MicEngineGuard.m", "-o", guard], env)
            cmd += ["-import-objc-header", sources / "MicEngineGuard.h", guard]
            if name == "MicrophoneTests":
                probe = folder / "MicEngineGuardTests"
                log += run(clang + ["-I", sources, temp / "Tests" / "MicEngineGuardTests.m",
                                    guard, "-framework", "Foundation", "-o", probe], env)
                log += run([probe], env)
        log += run(cmd, env, timeout=420)
        params = []
        if name == "FileToolsTests":
            params = [scratch]
        elif name == "PictureTests": params = ["-outputDirectory", scratch]
        elif name == "MediaTests":
            if (resources / "tools" / "libonnxruntime.dylib").exists(): params += ["--models"]
            else: log += "SKIP check · Stem separation requires the local ONNX models.\n"
        elif name == "PaperTests": params = [scratch, "--ocr"]
        elif name in ["RecoveryTests", "PhoneTests", "MicrophoneTests", "ColorsTests", "CaptureTests", "ScreenTests", "WindowCaptureTests"]:
            params = [scratch]
        elif name == "CatalogTests":
            params = ["-outputDirectory", scratch, "-completedPermissionSetup", "YES", "-AppleLanguages", "(en)"]
            if snapshots: params += ["--snapshots", snapshots]
        if name in ("CatalogTests", "PhoneTests"):
            for folder_name in ("de.lproj", "en.lproj"):
                for file in (ROOT / "macos" / "Resources" / folder_name).glob("*.strings"):
                    if (resources / folder_name / file.name).read_bytes() != file.read_bytes():
                        raise RuntimeError(f"Stale {folder_name}/{file.name}. Rebuild QUANT.app.")
                (folder / folder_name).symlink_to(resources / folder_name)
        # Do not let a fixture load a real sorter journal, preferences or previous output.
        home = folder / "home"
        home.mkdir()
        env.update(HOME=str(home), CFFIXED_USER_HOME=str(home))
        if name == "PhoneTests":
            log += run([target, "--german-pages", "-AppleLanguages", "(de)", "-AppleLocale", "de_DE"], env)
            params += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        log += run([target] + params, env)
        if name == "CatalogTests":
            for language in ("en", "de"):
                # Check both packaged languages on every run. Do not let a
                # previous guide replay determine the next fixture's defaults.
                isolated = folder / ("home-" + language)
                isolated.mkdir()
                env.update(HOME=str(isolated), CFFIXED_USER_HOME=str(isolated))
                flags = ["-AppleLanguages", f"({language})", "-AppleLocale", language + ("_DE" if language == "de" else "_US")]
                flags += ["-outputDirectory", scratch, "--language", language]
                if layouts:
                    flags.append("--layouts")
                log += run([target] + flags, env, timeout=360)
        if name == "BridgeFixtures":
            log += log_node
            if node.exists():
                for script, resource in (("CameraSenderTests.cjs", "mac-camera.js"), ("SpeakerClientTests.cjs", "mobile.html"),
                                         ("CameraRTSPTests.cjs", "mac-rtsp.cjs")):
                    log += run([node, temp / "Tests" / script, resources / "ui" / resource], env)
            else:
                log += "SKIP check · Browser sender and speaker tests require Node.js.\n"
        return result(name, log, time.monotonic() - stamp)
    except Exception as err:
        return result(name, log + "\n" + str(err), time.monotonic() - stamp, failed=True)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, nargs="?", help="QUANT.app built with macos/build.sh")
    parser.add_argument("--standalone", action="store_true",
                        help="Test local Swift logic without building the app. Covers " + ", ".join(STANDALONE_SUITES))
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--json", type=Path)
    parser.add_argument("--thread-sanitizer", action="store_true",
                        help="Instrument Swift and Objective-C test binaries for data races")
    parser.add_argument("--strict", action="store_true", help="Fail if any suite or optional check was skipped")
    parser.add_argument("--allow-optional", action="append", default=[], choices=SUITES, metavar="SUITE",
                        help="Allow missing optional checks in one strict-mode suite. The suite itself must pass.")
    parser.add_argument("--snapshots", type=Path, help="Optional directory for offscreen panel renders")
    parser.add_argument("--layouts", action="store_true", help="Render every panel offscreen in English and German at both sizes in four appearances")
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--only", choices=SUITES, nargs="+")
    selection.add_argument("--extended", action="store_true",
                           help="Also test camera, mirror and audio timing serially, using synthetic inputs")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if args.standalone:
        if args.app or args.extended or args.snapshots:
            parser.error("--standalone runs without an app, --extended or --snapshots")
        if not set(args.only or ()) <= set(STANDALONE_SUITES):
            parser.error("--standalone supports only " + ", ".join(STANDALONE_SUITES))
        names = tuple(dict.fromkeys(args.only or STANDALONE_SUITES))
    else:
        if not args.app:
            parser.error("Pass QUANT.app or use --standalone to run the Swift-only checks")
        names = tuple(dict.fromkeys(args.only or (EXTENDED_SUITES if args.extended else DEFAULT_SUITES)))
    if args.allow_optional and (not args.strict or not set(args.allow_optional) <= set(names)):
        parser.error("--allow-optional requires --strict and a selected suite")
    if args.layouts and "CatalogTests" not in names:
        parser.error("--layouts requires CatalogTests")
    env = os.environ.copy()
    if args.thread_sanitizer:
        env["TSAN_OPTIONS"] = "halt_on_error=1:exitcode=66"
        print("Thread Sanitizer enabled. Exclude these timings from performance results.")
    if Path("/Applications/Xcode.app/Contents/Developer").is_dir():
        env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    ax_flag = run(["/bin/bash", "macos/ax-sdk.sh"], env).strip()
    if args.standalone:
        resources = ROOT
        print("Standalone fixtures use the checkout. App packaging and helper binaries are outside this run.")
    else:
        resources = args.app.resolve() / "Contents" / "Resources"
        if not (resources / "tools" / "quant-mac-engine").is_file(): parser.error("Build QUANT.app first")
        if not matching_build(resources, env):
            message = "App and checkout may differ. Rebuild with macos/build.sh before testing the bundled helpers."
            if args.strict: parser.error(message)
            print(f"Warning: {message}", file=sys.stderr)
    if args.snapshots: args.snapshots.mkdir(parents=True, exist_ok=True)
    records = []
    with tempfile.TemporaryDirectory(prefix="quant-fixtures-") as directory:
        # All suites see the same version, even if an editor saves during compilation.
        shutil.copytree(SOURCES, Path(directory) / "Sources")
        shutil.copytree(SOURCES.parent / "Tests", Path(directory) / "Tests")
        inputs = (env, resources, Path(directory).resolve(), args.snapshots.resolve() if args.snapshots else None,
                  ax_flag, args.layouts, args.thread_sanitizer)
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            jobs = [pool.submit(test_one, name, *inputs) for name in names if name not in SERIAL_SUITES]
            for job in concurrent.futures.as_completed(jobs):
                records.append(job.result())
                report(records[-1])
        # A compiler or another encoder can distort frame and audio timings.
        for name in names:
            if name in SERIAL_SUITES:
                records.append(test_one(name, *inputs))
                report(records[-1])
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(sorted(records, key=lambda x: x["suite"]), indent=2))
    passed = sum(r["passed"] for r in records)
    skipped = sum(r["status"] == "SKIP" for r in records)
    checks = sum(len(r["skipped"]) for r in records if r["status"] == "PASS")
    print(f"{passed} of {len(records)} suites passed. Skipped {skipped} suites and {checks} optional checks.")
    ok = meets_requirements(records, names, args.strict, args.allow_optional)
    if not ok and args.strict:
        print("Required coverage was not reached. Check the failures and omissions above.", file=sys.stderr)
    return 0 if ok else 1
if __name__ == "__main__":
    sys.exit(main())
