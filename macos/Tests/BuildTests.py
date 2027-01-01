"""Check app publication and phone fixture selection using disposable folders."""
import concurrent.futures
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

MAC = Path(__file__).resolve().parents[1]
DRIVER = runpy.run_path(str(MAC / "test.py"))
CHECK = DRIVER["check_phone_files"]
WRITE_ZIP = runpy.run_path(str(MAC / "package.py"))["write_archive"]


class BuildTests(unittest.TestCase):
    def test_registered_suites(self):
        mains = {path.stem for path in (MAC / "Tests").glob("*.swift")
                 if re.search(r"^\s*@main\b", path.read_text(), re.MULTILINE)}
        self.assertSetEqual(mains, set(DRIVER["SUITES"]))
        self.assertLessEqual(DRIVER["SERIAL_SUITES"], mains)
        self.assertLessEqual(set(DRIVER["STANDALONE_SUITES"]), mains)

    def test_explicit_standalone_scope(self):
        for flags, message in [
                ([], "Pass QUANT.app"),
                (["--standalone", "--only", "CatalogTests"], "supports only"),
                (["--standalone", "--extended"], "runs without an app"),
                (["QUANT.app", "--standalone"], "runs without an app")]:
            with self.subTest(flags=flags):
                result = subprocess.run([sys.executable, MAC / "test.py", *flags],
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 2)
                self.assertIn(message, result.stderr)

    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory(prefix="quant build ")
        cls.addClassCleanup(scratch.cleanup)
        cls.publish = Path(scratch.name) / "publish"
        subprocess.run(["xcrun", "swiftc", MAC / "PublishApp.swift", "-o", cls.publish], check=True)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="quant output ")
        self.addCleanup(temp.cleanup)
        self.output = Path(temp.name)
        self.target = self.output / "QUANT.app"

    def stage(self, version):
        directory = self.output / (".quant." + version)
        contents = directory / "QUANT.app" / "Contents"
        contents.mkdir(parents=True)
        shutil.copyfile(MAC / "Info.plist", contents / "Info.plist")
        (contents / "marker").write_text(version)
        return directory

    def install(self, directory):
        subprocess.run([self.publish, directory], check=True)

    def test_incomplete_archives_stay_offline(self):
        cache = self.output / "empty cache"
        cache.mkdir()
        for name in ("tools", "onnx"):
            # Never contact a remote host, even if a future regression calls curl.
            source = (MAC / f"fetch-{name}.sh").read_text()
            script = source.replace("set -eu", "set -eu\ncurl() { echo unexpected-request >&2; exit 97; }", 1)
            dest = self.output / name
            result = subprocess.run(["/bin/sh", "-s", "--", str(dest)], input=script, text=True,
                                    env=dict(os.environ, QUANT_ARCHIVES=str(cache), QUANT_ARCH="arm64"),
                                    capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("unexpected-request", result.stderr)
            self.assertIn(str(cache), result.stderr)
            self.assertFalse(any(path.is_file() for path in dest.rglob("*")))

    def test_strict_build_stamp_detects_stale_helpers(self):
        stamp = runpy.run_path(str(MAC / "source-stamp.py"))["source_stamp"]
        matches = DRIVER["matching_build"]
        self.assertFalse(matches(self.output, os.environ))
        original = stamp(MAC.parent)
        (self.output / "build-inputs.sha256").write_text(original + "\n")
        self.assertTrue(matches(self.output, os.environ))
        tree = self.output / "other checkout"
        for name in ["Cargo.toml", "Cargo.lock", "build.rs", "icon.ico", "LICENSE", "THIRD_PARTY.md"]:
            tree.mkdir(exist_ok=True)
            shutil.copyfile(MAC.parent / name, tree / name)
        (tree / "tools").mkdir()
        for license_file in (MAC.parent / "tools").glob("*-LICENSE.txt"):
            shutil.copyfile(license_file, tree / "tools" / license_file.name)
        for folder in ["src", "ui", "macos", "tests"]:
            shutil.copytree(MAC.parent / folder, tree / folder, ignore=shutil.ignore_patterns("Tests", "__pycache__"))
        self.assertEqual(stamp(tree), original)
        # A shared Cargo cache can see two archives with identical timestamps.
        # The engine key follows Rust and its tables, independently of Swift.
        engine = stamp(tree, engine_only=True)
        shared = self.output / "shared cache"
        script = ('source macos/engine-env.sh; echo "$CARGO_TARGET_DIR"; '
                  'echo "$QUANT_MAC_ENGINE_STAMP"; echo "$MACOSX_DEPLOYMENT_TARGET"')
        prepared = subprocess.check_output(["/bin/bash", "-eu", "-c", script], cwd=tree, text=True,
                                           env=dict(os.environ, CARGO_TARGET_DIR=str(shared)))
        self.assertEqual(prepared.splitlines(), [str(shared / "quant-mac"), engine, "15.0"])
        for name in ["src/extras.rs", "build.rs", "ui/converter.json", "ui/symbols.json", "ui/en.json",
                     "tests/mac_engine.rs", "tests/public_links.json", "macos/Info.plist"]:
            item = tree / name
            before, times = item.read_bytes(), item.stat()
            item.write_bytes(before + b"changed")
            os.utime(item, ns=(times.st_atime_ns, times.st_mtime_ns))
            self.assertEqual(stamp(tree, engine_only=True) == engine, name == "macos/Info.plist", name)
            self.assertEqual(stamp(tree) == original, name.startswith("tests/"), name)
            item.write_bytes(before)
        self.assertEqual(stamp(tree, engine_only=True), engine)
        for name in ["icon.ico", "THIRD_PARTY.md", "tools/node-LICENSE.txt"]:
            item = tree / name
            saved = item.read_bytes()
            item.write_bytes(saved + b"changed")
            self.assertNotEqual(stamp(tree), original, name)
            item.write_bytes(saved)
        (tree / "src/engine/new.rs").write_text("// new filter")
        self.assertNotEqual(stamp(tree), original)
        (self.output / "build-inputs.sha256").write_text(stamp(tree))
        self.assertFalse(matches(self.output, os.environ))

    def test_archive_has_fixed_metadata_and_rejects_links(self):
        app = self.stage("one") / "QUANT.app"
        marker = app / "Contents/marker"
        first, second = self.output / "first.zip", self.output / "second.zip"
        marker.chmod(0o700)
        WRITE_ZIP(app, first)
        marker.chmod(0o755)
        marker.touch()
        WRITE_ZIP(app, second)
        self.assertEqual(first.read_bytes(), second.read_bytes())
        with zipfile.ZipFile(first) as archive:
            item = archive.getinfo("QUANT.app/Contents/marker")
            self.assertEqual(item.date_time, (1980, 1, 1, 0, 0, 0))
            self.assertEqual(item.external_attr >> 16, 0o100755)
            self.assertEqual(archive.read(item), b"one")
        with self.assertRaises(FileExistsError):
            WRITE_ZIP(app, first)
        (marker.parent / "link").symlink_to(marker)
        with self.assertRaisesRegex(ValueError, "Unexpected link"):
            WRITE_ZIP(app, self.output / "links.zip")

    def test_required_coverage(self):
        record = DRIVER["result"]
        meets = DRIVER["meets_requirements"]
        full = record("A", "ok", 1)
        partial = record("B", "SKIP check · Missing decoder", 1)
        skipped = record("B", "SKIP suite · Missing decoder", 1)
        failed = record("B", "broken", 1, failed=True)
        for incomplete in ([full], [full, full], [full, skipped], [full, failed]):
            self.assertFalse(meets(incomplete, ["A", "B"], True, ["B"]))
        self.assertTrue(meets([full, partial], ["A", "B"], False, []))
        self.assertFalse(meets([full, partial], ["A", "B"], True, []))
        self.assertTrue(meets([full, partial], ["A", "B"], True, ["B"]))

    def test_create_and_exchange(self):
        self.install(self.stage("one"))
        update = self.stage("two")
        self.install(update)
        self.assertEqual((self.target / "Contents/marker").read_text(), "two")
        self.assertEqual((update / "QUANT.app/Contents/marker").read_text(), "one")

    def test_unrelated_bundle_and_link_are_preserved(self):
        candidate = self.stage("candidate")
        self.target.mkdir()
        (self.target / "Contents").mkdir()
        info = self.target / "Contents/Info.plist"
        other = plistlib.dumps({"CFBundleIdentifier": "example.other"})
        info.write_bytes(other)
        self.assertNotEqual(subprocess.run([self.publish, candidate], capture_output=True).returncode, 0)
        self.assertEqual(info.read_bytes(), other)
        self.target.rename(self.output / "other")
        self.target.symlink_to(self.stage("elsewhere") / "QUANT.app")
        self.assertNotEqual(subprocess.run([self.publish, candidate], capture_output=True).returncode, 0)
        self.assertTrue(self.target.is_symlink())
        self.assertEqual((self.target / "Contents/marker").read_text(), "elsewhere")
        self.assertTrue((candidate / "QUANT.app").is_dir())

    def test_simultaneous_builds_never_nest(self):
        stages = [self.stage(str(i)) for i in range(6)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            list(pool.map(self.install, stages))
        markers = list(self.output.rglob("marker"))
        self.assertEqual(sorted(p.read_text() for p in markers), list("012345"))
        self.assertTrue((self.target / "Contents/marker").is_file())
        self.assertFalse(any(self.target.rglob("QUANT.app")))

    def test_phone_fixture_uses_matching_bundle(self):
        ui = self.output / "ui"
        ui.mkdir()
        for name in ("mobile.html", "bridge.cjs", "mac-rtsp.cjs", "mac-camera.js", "mac-mirror.js"):
            shutil.copyfile(MAC.parent / "ui" / name, ui / name)
        CHECK("BridgeFixtures", self.output)
        (ui / "mac-mirror.js").unlink()
        with self.assertRaisesRegex(RuntimeError, "mac-mirror.js"):
            CHECK("BridgeFixtures", self.output)
        CHECK("CameraWebTests", self.output)
        (ui / "mobile.html").write_text("stale")
        for suite in ("CameraStreamTests", "CameraVideoTests", "CameraWebTests", "BridgeFixtures"):
            with self.assertRaisesRegex(RuntimeError, "mobile.html"):
                CHECK(suite, self.output)
        CHECK("TextTests", self.output)


if __name__ == "__main__":
    unittest.main()
