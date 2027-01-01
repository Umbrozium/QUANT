"""Offline checks for the macOS packaging architecture guard."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

MAC = Path(__file__).resolve().parents[1]
CHECK = MAC / "verify-architecture.py"


class ArchitectureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="quant-arch-")
        cls.addClassCleanup(cls.temp.cleanup)
        cls.root = Path(cls.temp.name)
        source = cls.root / "main.c"
        source.write_text("int main(void) { return 0; }\n")
        for arch in ("arm64", "x86_64"):
            subprocess.run(["xcrun", "clang", "-target", f"{arch}-apple-macosx15.0",
                            source, "-o", cls.root / arch], check=True)
        subprocess.run(["xcrun", "lipo", "-create", cls.root / "arm64", cls.root / "x86_64",
                        "-output", cls.root / "universal"], check=True)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="quant-arch-case-")
        self.addCleanup(self.temp.cleanup)
        self.case = Path(self.temp.name)
        self.files = self.case / "tools"
        self.files.mkdir()

    def check(self, arch, *args):
        return subprocess.run([sys.executable, CHECK, "--arch", arch, *args, self.files],
                              text=True, capture_output=True)

    def test_slices_and_minimum(self):
        shutil.copy2(self.root / "universal", self.files / "tool")
        for arch in ("arm64", "x86_64", "universal"):
            self.assertEqual(self.check(arch).returncode, 0)
        self.assertNotEqual(self.check("arm64", "--max-macos", "14.4").returncode, 0)

    def test_thin_file_rejected_for_other_architectures(self):
        shutil.copy2(self.root / "arm64", self.files / "tool")
        self.assertEqual(self.check("arm64").returncode, 0)
        self.assertNotEqual(self.check("x86_64").returncode, 0)
        self.assertNotEqual(self.check("universal").returncode, 0)

    def test_non_native_and_links_rejected(self):
        shutil.copy2(self.root / "arm64", self.files / "tool")
        bad = self.files / "bad.dylib"
        bad.write_text("not a library")
        self.assertNotEqual(self.check("arm64").returncode, 0)
        bad.unlink()
        (self.files / "external").symlink_to(self.root / "arm64")
        self.assertNotEqual(self.check("arm64").returncode, 0)

    def test_ffmpeg_library_closure_omits_extras_and_rejects_missing(self):
        stage = self.case / "stage"
        tools, lib = stage / "tools", stage / "lib"
        tools.mkdir(parents=True)
        lib.mkdir()
        library = self.case / "library.c"
        library.write_text("int fixture(void) { return 0; }\n")
        main = self.case / "main.c"
        main.write_text("extern int fixture(void); int main(void) { return fixture(); }\n")
        linked = lib / "libfixture.dylib"
        subprocess.run(["xcrun", "clang", "-target", "arm64-apple-macosx15.0",
                        "-dynamiclib", "-install_name", "@executable_path/../lib/libfixture.dylib",
                        library, "-o", linked], check=True)
        for name in ("ffmpeg", "ffprobe"):
            subprocess.run(["xcrun", "clang", "-target", "arm64-apple-macosx15.0",
                            main, linked, "-o", tools / name], check=True)
        shutil.copy2(linked, lib / "unlisted.dylib")

        def closure():
            return subprocess.run([sys.executable, CHECK, "--arch", "arm64",
                                   "--ffmpeg-libraries", stage], text=True, capture_output=True)

        result = closure()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "libfixture.dylib")
        linked.unlink()
        self.assertNotEqual(closure().returncode, 0)

    def test_invalid_selection_fails_before_build(self):
        env = dict(os.environ, QUANT_ARCH="invalid")
        result = subprocess.run([MAC / "build.sh", self.case / "output"], env=env,
                                text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("QUANT_ARCH", result.stderr)
        self.assertFalse((self.case / "output").exists())


if __name__ == "__main__":
    unittest.main()
