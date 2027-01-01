# Technical test report · Build 12

[Release measurements](benchmarks.md) · [Change list](changes.md) · [Integration notes](maintenance.md)

This report covers the native Apple silicon candidate at `b4fe47c`. [Recorded checks and revision IDs](data/checks.json) identify the exact inputs.

## Common engine checks after the 1.25 integration

This set ran on macOS 27.3.1, arm64, against the 1.25 engine and the native candidate. It used Rust tests and a small caller. See the [app benchmark](benchmarks.md) for measurements of the native candidate. The Windows application was unavailable.

| Same check | Original 1.25 | #71 local |
| --- | --- | --- |
| Video cover saves a separate copy and rejects bad areas | Pass | Pass |
| Landscape then portrait photos in a Letter PDF, repeated save and cancellation | Pass | Pass |
| YouTube resolution ceilings, offline | Pass | Pass |
| English error text scan | Pass | Pass |
| `Photo.png` → WebP, normal quality | Pass | Pass |
| Identical bytes under `Photo %03d.png` → WebP | Missing file | Pass |

**Why the last row differs.** A generated 64 × 48 PNG was saved twice under different names. The same full FFmpeg 9.1 executable processed every case. The baseline image output path expands `%03d` into `001`, so the exporter cannot find the requested filename. In a direct control FFmpeg returned success with that different name. The Mac WebP branch uses `-f image2 -update 1` for a single image. It returned the requested literal name. All successful outputs decoded to 9,216 RGB bytes and had the same WebP file hash. Repeating the successful jobs created numbered copies and preserved the first files. [Output checks and hashes](data/webp.json)

This is one filename edge case under a specified FFmpeg build. The four common tests and this input pair cover only the listed behaviors.

## Mac-specific evidence

- The extracted app passed signature verification and the package check. Both the extracted source tree and the checkout reproduced the build input hash. [103 English routes](data/catalog-en.tsv) · [103 German routes](data/catalog-de.tsv)
- 41 targeted Rust tests passed, including the four shared checks. Ten separate build-script tests passed. Nine selected Mac suites passed with zero skips. They included real media exports, PDF page order and DPI, allocated file size, offline resolution selection, loopback pairing and consent logic. [Test identifiers](data/checks.json)
- The native sheet was rendered 32 times across English and German, two window sizes, two appearances and four simulated permission states. A test button style exercised the three actual SwiftUI request actions in both languages inside a hidden window. Simulated responses covered denial, return from Settings and manual recheck. Separate tests covered revoked rights, restart and restrictions. [Six button cases](data/setup.txt)
- The catalog test opened all 103 tool views. That verifies routing and rendering. The complete device workflows behind every tool were outside this short update.

## Remaining checks

1. On a test Mac, use one copy for first launch, decline, grant, quit and reopen, then revoke access. Check that the touchpad cannot control the Mac until confirmed and the speaker sends audio only after pairing.
2. Run an actual iPhone session, microphone capture and OBS workflow on this exact revision. Retest on physical Intel hardware, macOS 15 and Windows before extending compatibility claims.
3. Closing the final Mac window still quits the app and ends active sharing. This build has no equivalent of the Windows tray preference. LibreOffice is optional and was absent on this host. These are local ad hoc builds. Release signing and notarization remain separate.

## Repeating the targeted Mac checks

Use the expanded optional components described in the [Mac guide](../macos.md#optional-tools) and the build environment used to stage the helper binaries. From the extracted source directory, with `app` set to the absolute path of the matching QUANT.app, run the following.

~~~sh
macos/test-rust.sh
macos/test-rust.sh --media
python3 macos/test.py "$app" --strict --only CatalogContractTests CatalogTests ClickerFlowTests BridgeFixtures OnlineTests FileToolsTests VideoCoverTests PaperTests MediaTests --jobs 3
~~~

These engine checks used generated files. There were no real permission prompts, live downloads, public uploads or paired user devices during these checks.
