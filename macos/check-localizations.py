"""Verify Swift's emitted phrases against the German table without Xcode projects."""

import json
from pathlib import Path
import re
import subprocess
import sys


def table(path):
    data = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(path)])
    return json.loads(data)


def formats(text):
    return re.findall(r"%[\d.$+-]*(?:ll|l|z)?[udi@fgecs%]", text)


def verify(directory, translated):
    keys = set()
    for path in directory.glob("*.stringsdata"):
        for entries in json.loads(path.read_bytes())["tables"].values():
            keys.update(entry["key"] for entry in entries)
    if not keys:
        raise SystemExit("No localization keys emitted. Check the Swift build flags.")
    missing = keys.difference(translated)
    invalid = {k for k, v in translated.items() if not v.strip() or formats(k) != formats(v)}
    for label, problems in (("Missing translation", missing), ("Check format arguments", invalid)):
        for key in sorted(problems):
            print(f"{label} · {key}")
    if missing or invalid:
        raise SystemExit(1)
    print(f"Checked {len(keys)} Swift strings and {len(translated)} German translations.")


if __name__ == "__main__":
    mac = Path(__file__).resolve().parent
    verify(Path(sys.argv[1]), table(mac / "Resources/de.lproj/Localizable.strings"))
    phone = table(mac / "Resources/de.lproj/Phone.strings")
    html = (mac.parent / "ui/mobile.html").read_text(encoding="utf-8")
    # Match the shared Czech/English t(...) pairs and any Mac-only label(...).
    phrases = re.findall(r"\b(?:t\('(?:\\.|[^'\\])*',\s*|label\()'((?:\\.|[^'\\])*)'\)", html)
    if not phrases or html.count("/*__QUANT_HOST__*/") != 1:
        raise SystemExit("Check the shared phone template.")
    for key in phrases:
        if not phone.get(key.replace(r"\n", "\n"), "").strip():
            raise SystemExit(f"Missing German phone label for {key}")
    print(f"Checked {len(phone)} German phone labels.")
    prompts = table(mac / "Resources/de.lproj/InfoPlist.strings")
    for key in table(mac / "Info.plist"):
        if key.endswith("UsageDescription") and not prompts.get(key, "").strip():
            raise SystemExit(f"Missing German permission description for {key}")
