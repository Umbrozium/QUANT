# Working on the native Mac port

[Run QUANT](macos.md) · [Build job](../.github/workflows/macos.yml) · [Component notices](../THIRD_PARTY.md)

The goal is to keep a tool's decisions with the code that owns them. SwiftUI handles interaction, AppKit handles Mac-specific behavior and the existing Rust engine owns portable conversion and download policies. A contributor changing an encoding preset should be able to work in the engine and its catalog without learning Swift layout.

## Where a change belongs

```mermaid
flowchart TD
    Store["ui/en.json and ui/icons.json"] --> Index["MacTool and MacWorkspace"]
    Choices["ui/converter.json"] --> Registry["build.rs · generated Rust converter tables"]
    Choices --> MacChoices["Swift media options"]
    Symbols["ui/symbols.json"] --> DesktopSymbols["build.rs · Rust symbol groups"]
    Symbols --> MacSymbols["UtilitySymbol · Core Text glyph filtering"]
    MacSymbols --> UI
    MacChoices --> UI
    Store -. CLI catalog tests .-> Engine
    Index --> UI["Router and SwiftUI panels"]
    UI --> Native["Swift services · AppKit, AVFoundation, Vision, PDFKit"]
    UI --> Run["QEngine and managed subprocesses"]
    UI --> Pair["Pairing session and media controllers"]
    Run --> Engine["quant-mac-engine"]
    Registry --> Shared
    Engine --> Shared["Shared Rust planner, media engine and QR encoder"]
    Shared --> Media["Installed or staged media tools"]
    Pair --> Node["Node bridge and shared phone page"]
    Node --> Browser["Paired browser on a trusted network"]
    Native --> Files["Private staging and exclusive publication"]
    Run --> Files
```

| If the change affects | Start here | Check |
| --- | --- | --- |
| Names, controls, defaults and icons | [English catalog](../ui/en.json), [artwork](../ui/icons.json), [Mac catalog](../macos/Sources/Catalog.swift) | CatalogContractTests, CatalogTests and both locales |
| First launch and permission recovery | [Permission checks](../macos/Sources/GuideAccess.swift), [sheet](../macos/Sources/QuickGuide.swift), [launch state](../macos/Sources/Workspace.swift) | [QuickGuideTests](../macos/Tests/QuickGuideTests.swift) run inside CatalogTests. Check real grants separately on a test Mac. |
| Navigation, focus and outstanding jobs | [Workspace](../macos/Sources/Workspace.swift), [Router](../macos/Sources/Router.swift), [session lifetime](../macos/Sources/SharedSession.swift) | Cancel a job and leave the panel. Reopen it and check selection and focus. |
| Batch presets and output choices | [Preset data](../ui/converter.json), [generator](../build.rs), [Rust converter](../src/mega.rs) | The converter contract in Rust and MediaTests |
| Record Voice | [Shared narration DSP and WAV writer](../src/narration_core.rs), [Core Audio take](../macos/Sources/Microphone.swift), [optional copy](../macos/Sources/MicNarration.swift) | MicrophoneTests, narration_core tests, cli_narration |
| Geometry, media previews and timing | [Shared transforms](../src/extras.rs), [Mac adapter](../src/engine/mac_media.rs), [Mac media service](../macos/Sources/Media.swift) | Compare a decoded frame to an exported frame at a nonzero offset. Include a transport stream. |
| Link validation and download planning | [Engine](../src/engine.rs), [download planner](../src/engine/download.rs), [online service](../macos/Sources/Online.swift) | [Shared link cases](../tests/public_links.json), [Rust contract](../src/engine/public_links.rs) and OnlineTests |
| A portable command | [Rust entry point](../src/mac_main.rs), [Swift boundary](../macos/Sources/SharedEngine.swift), [process owner](../macos/Sources/Shared.swift) | [CLI fixtures](../tests/mac_engine.rs) and a Swift consumer test |
| Native text and image processing | [Text operations](../macos/Sources/TextTools.swift), [images](../macos/Sources/Pictures.swift) | TextTests, PictureTests and the [shared text contract](../tests/fixtures/text-transforms.json) |
| File transfer and media pairing | [Network selection](../macos/Sources/SharedLAN.swift), [file server](../macos/Sources/Phone.swift), [session](../macos/Sources/Bridge.swift) | PhoneTests, BridgeFixtures, including code comparison and expired choices |
| Source consent and size | [System picker](../macos/Sources/SharedSourcePicker.swift), [recording](../macos/Sources/Capture.swift), [mirroring](../macos/Sources/BridgeMedia.swift) | CaptureTests, BridgeFixtures, window closure and cancelled selections |
| Repeated pointer events | [Button mapping](../macos/Sources/ClickRate.swift), [target lifetime](../macos/Sources/PointerClicker.swift) | ClickRateTests and ClickerFlowTests. Verify side buttons in a willing test app. |
| Background replay | [Capture owner and menu](../macos/Sources/CapturePanel.swift), [app lifecycle](../macos/Sources/QuantApp.swift) | CaptureTests. In a live session try closing the window, saving, reopening and stopping. |
| Virtual voice output | [Device and buffer](../macos/Sources/MicVirtual.swift), [setup checks](../macos/Sources/MicInstaller.swift), [optional driver](../macos/VirtualMic/README.md) | MicrophoneTests and the standalone driver test. Verify a separate receiver with consent. |
| Download scopes | [Direct](../macos/Sources/LimitedDownload.swift), [budget](../macos/Sources/TrafficPolicy.swift), [optional filter](../macos/TrafficFilter/README.md) | PrivacyTests, TrafficTests and the unsigned packaging check. Validate activation and actual rates on a provisioned Mac. |
| The phone page | [Shared page](../ui/mobile.html), [bridge](../ui/bridge.cjs), [Mac transport](../macos/Sources/BridgeIO.swift) | Both default and Mac senders, BridgeFixtures, synthetic WebKit and the appropriate camera or audio suite |
| Native Mac copy | [German resources](../macos/Resources/de.lproj), [translation checks](../macos/check-localizations.py) | Build with `QUANT_CHECK_STRINGS=1`. Exercise English and German at the minimum window size. |

Native services should be usable without constructing a SwiftUI view. Keep input parsing, file identity, conversion, format selection and permission policy in the service. A panel owns ephemeral presentation state, progress, keyboard actions and a cancel path. Do CPU or blocking work off the main actor. Apply the result only to the active request. See the [media panel](../macos/Sources/MediaPanel.swift) and [image panel](../macos/Sources/PicturePanel.swift) for examples.

### Keep callbacks inside their owner

The app and PDF helper use Swift 5 language mode with complete concurrency checking. Use Swift 6.2 or newer for [actor-isolated cleanup](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0371-isolated-synchronous-deinit.md). The pinned CI build sets `QUANT_WARNINGS_AS_ERRORS=1` for both Swift product code and the Swift test fixtures. Use the same setting locally before changing SDKs.

- A delegate can run after a window closes. Return a value to the main actor and check the session generation before updating the UI. Recording delegates carry the generation. Local file transfers look up the connection ID on their server queue.
- Speaker and mirror sample mutation stays on the capture queue. Test inputs use the same queue. Replay and speaker conversion share `SharedPCM.swift`. The conversion callback can claim a borrowed buffer once, within the synchronous Core Media borrow.
- Keep any SDK exceptions narrow. The AX option is read-only in QUANT, a reviewed button goes back to one worker, and the video thumbnail generator is fully configured before cancellation can reach it. Recheck the individual imports when updating SDKs. Compiler checks cannot prove the behavior of Objective-C callbacks.

## Add a tool or change an existing one

1. **Declare the upstream behavior.** Start with a stable ID in the existing catalog. Keep translated catalogs in sync with upstream. Add the expected icon, category, input type, option labels, enabled state and valid default. Avoid introducing a separate Mac list of active tools. A Mac-specific scope difference belongs alongside the route and in [the usage guide](macos.md).
2. **Pick the smallest implementation.** A new choice that already maps to a Rust operation may need only preset data and a fixture. For a portable action, implement the logic once in Rust and reuse it through the engine. A native API belongs behind a Swift service with a small request and result. Keep an existing panel whenever it expresses the interaction cleanly.
3. **Wire routing explicitly.** Inspect `MacTool.panel` and the family in `Router.swift`. File-based media jobs dispatch through the catalog. For a new picture operation, add a case to `PictureOperation`, implement the exhaustive transform and cover option validation. That same case identifies the picture panel. For a text transform, extend `QTextOperation`. New families need a panel case and router branch. A new ID must not silently open an unrelated tool.
4. **Protect the user's data.** Validate limits before allocating, reject an invalid choice before starting work, cancel subprocesses when leaving and publish files only when complete. Use the existing export stage and a unique final name. Restrict recordings and other sensitive outputs to the owner. Never require access solely to show a tutorial. Add a privacy description if the feature introduces an access request.
5. **Cover presentation.** Translate Mac-specific catalog copy in `Catalog.strings` and native controls in `Localizable.strings`. Use the shared phone labels when adding phone UI. Keep service diagnostics separate from translated UI. Provide an accessible button name, keyboard route, progress and an actionable error. For a tool with a non-obvious workflow, add a brief example to [ToolHelp](../macos/Sources/ToolHelp.swift). The catalog test requires an example for URL tools and the bridge, recording, files and phone panels.
6. **Prove it.** Extend the nearest suite with a known result, invalid input, cancellation and repeated use. Check output contents and preservation of the input. If adding a source file to a standalone service test, update its file list in [test.py](../macos/test.py). Register a new Swift test entry point in that driver. BuildTests checks the inventory and the default set runs in CI. Add a Rust fixture for new cross-platform behavior. Rebuild and run the changed suites and the catalog contracts. Test optional components both present and absent.

For example, to prototype a PNG inversion, use a temporary file-type record in the image category, one icon, its localized copy and a case in `PictureOperation`. Return the inverted pixels in the transform, preserving alpha. Add a tiny colored PNG with transparent, white and black pixels to PictureTests. Compare decoded output and preview, reject invalid settings and remove the prototype before submitting unrelated changes. There is no additional central Mac routing table to edit for this family.

### Add a text command without a menu

For a quick text action like word count, use the same ID in both upstream catalogs and the shared icon table. Add the Windows and Linux cases in the respective `transform` functions in [tools.rs](../src/tools.rs) and [linux_app.rs](../src/linux_app.rs). When upstream already implements the command, inspect both definitions before choosing portable examples. Review the active-count assertions in [headless.rs](../src/headless.rs) and Linux's catalog tests whenever the number of enabled tools changes.

On the Mac, add the ID to `QTextOperation` and implement its exhaustive conversion. An empty mode list leaves the existing editor in charge and supplies the internal default. In [text-transforms.json](../tests/fixtures/text-transforms.json) use `"mode": ""` for that case. Use the exact English mode name for a tool with a menu. The shared vectors run in the Windows and Swift tests. Include a Linux assertion for a new transform. Keep platform-specific pluralization and line breaks in focused tests.

Add the German title and description in [Catalog.strings](../macos/Resources/de.lproj/Catalog.strings). A missing entry can silently display the English fallback. The emitted-string check covers controls, so also run `TextTests`, `CatalogContractTests` and `CatalogTests` against a fresh build. Check the actual title and search in both languages.

### Add a symbol

Edit [the symbol list](../ui/symbols.json) once. Put one Unicode scalar in its first applicable group and keep the order intentional. Names in English and Czech are search aliases. For a new category, also localize its label in German. The [build script](../build.rs) generates the Rust groups, and the [Mac implementation](../macos/Sources/Utilities.swift) reads the same data. The two apps check font coverage locally, so the number of visible symbols can differ. Adding a composed sequence would need matching changes to both renderers, code point search and the checks.

Run UtilityTests on a rebuilt Mac app. On Windows or Linux, also run the symbol search test in [symbols.rs](../src/symbols.rs). Check the new character, its group, and a search for the character itself.

## Keep up with changes upstream

From a Git checkout, choose the last upstream revision you reviewed and a local ref for the next one. Use `git branch -r` to see your existing tracking refs. A normal upstream clone can use `origin/main`. For a fork, use a current `upstream/main` or the corresponding ref. An offline checkout can use a locally available commit or tag. Comparing the same two revisions gives an empty diff.

```sh
base=a02497c606b4b1e39222a0539a49b61e6e3a9e15
next=upstream/main  # replace with the desired ref or commit
git diff --stat "$base" "$next" -- ui src Cargo.toml Cargo.lock build.rs tests
git diff "$base" "$next" -- ui/en.json ui/cs.json ui/icons.json ui/mobile.html ui/bridge.cjs
```

Record the reviewed revision when you finish. To get newer upstream history online, check `git remote -v` first. If the upstream remote is absent, add it with `git remote add upstream https://github.com/noqter/QUANT.git`. Then run `git fetch upstream main` and repeat the comparison against the fetched revision.

Read changed defaults, disabled entries and renamed IDs first. Then run the contracts. CatalogContractTests mutates defaults and invalid values, CatalogTests requires a complete route for the current catalog, and the CLI fixtures exercise the actual filter planner. Swift and Rust both use the same link cases. The converter generator also runs during a normal Cargo build. A changed image, a different translation or a newly permitted service can still be semantically wrong even if the types agree. Review the user-visible result and update the focused fixture.

A source change across targets needs native jobs on each target. In particular, check the plain phone page as well as Mac mode and run the Windows tests for the shared text cases. The Mac-only binary and its loader are separate from the desktop entry points. Keep desktop changes in independently reviewable commits and share the fixtures as early as possible.

### Reviewing the 1.25 update

The new YouTube choices came from the catalog. A stale test rejected 480p, and the longer list needed a menu. **Video frame** now sends rectangles to the existing Rust exporter so the Mac UI only has to translate coordinates. The native PDF writer and Favorites store needed separate changes. See [the Mac examples](macos.md#examples-from-125) and [the frame export fixture](../macos/Tests/VideoCoverTests.swift). The Windows tray setting has no equivalent in this build. Closing the final Mac window still quits QUANT and ends live sharing.

For permission work, keep the guide’s checks in step with the service that uses each right. A previously requested permission helps select a row after restart. Never treat it as approval. Use simulated checks in CI. On a test Mac, follow [First launch](macos.md#first-launch), verify decline, return from Settings, revocation and any required relaunch using the same signed bundle. Confirm that skipping leaves file tools usable and that granting alone never starts a session.

## Build profiles

The [basic build](macos.md#build) targets the build Mac's architecture and macOS 15. It creates a signed local app, a Rust helper and a short-lived native PDF writer. Optional stages are copied into the app. A clean shell with no `QUANT_HELPERS`, `QUANT_ONNX` or `QUANT_FFMPEG` selects the core. System tools in standard installation locations may still be discovered at runtime.

| Build profile | Minimum configuration | What remains to verify |
| --- | --- | --- |
| Native arm64 core | Rust arm64 standard library and Apple SDK | Oldest macOS runtime, device and permission matrix |
| Expanded arm64 | Add the [pinned components](macos.md#optional-tools) | Service availability, physical devices, component review before distribution |
| x86_64 or universal core | Add the target libraries for all requested slices | Interactive use on Intel hardware, GPU and media paths, power use and both slices of a universal app |
| Universal with Node.js and yt-dlp | Stage both slices with `fetch-tools.sh` | Real Intel browser pairing and helper startup |
| Extra media or voice runtimes | Supply compatible binaries and all matching dependencies | The supplied FFmpeg 15 and ONNX Runtime recipes are arm64 only |

On Apple silicon, the following commands prepare the Rust target and a universal app. They require a full installation of Xcode. Use the same Rust toolchain for both targets. Run in a fresh shell from the repository root. Omit the two helper lines to build just the core. These commands fetch public dependencies.

```sh
(
  set -e
  rustup target add x86_64-apple-darwin
  export QUANT_ARCH=universal
  unset QUANT_ONNX QUANT_FFMPEG
  export QUANT_HELPERS="$PWD/dist/stage/universal-helpers"
  macos/fetch-tools.sh "$QUANT_HELPERS"
  QUANT_CHECK_STRINGS=1 macos/build.sh dist/universal
  app=dist/universal/QUANT.app
  xcrun lipo -archs "$app/Contents/MacOS/QUANT"
  codesign --verify --strict --deep --all-architectures "$app"
  "$app/Contents/MacOS/QUANT" --check-package
)
```

For Intel-only compilation, set `QUANT_ARCH=x86_64` before both staging and building. A cross-build can skip the app launch check. Run it on a matching machine. The package check inspects the installed files and bundled helpers. It cannot certify hardware support. On Apple silicon with Rosetta already installed, compare `arch -arm64` and `arch -x86_64` runs of the app executable with `--list-tools`. The OCR path uses fast recognition under translation, where accurate recognition can fail. The fast mode can recognize fewer languages. Test accuracy, language availability and actual performance again on Intel hardware.

The deployment target stays at 15. Newer UI materials and input APIs are availability-checked. Earlier SDKs lack required capture, translation or Swift features. A build for macOS 14 would need additional fallback work. An optional local Homebrew FFmpeg stage can itself require a newer system. Check the stage minimum version before relying on it.

## Verification

For a first contribution, run the standalone Swift checks before building the app. They use the checkout, Apple’s toolchain and Python. They cover the catalog contract, text commands, library indexing, click planning and shared traffic budgets. Click tests construct events without posting them. Traffic tests use a virtual clock. No Rust build, optional tools or permission grants are required.

```sh
/usr/bin/python3 macos/test.py --standalone --strict
/usr/bin/python3 macos/test.py --standalone --only TextTests
```

Use the packaged tests below to check the app, localized resources and helpers together.

**Reusing build output.** The Mac scripts keep Cargo output under `quant-mac` inside the target directory (normally `target/quant-mac`). They check the contents of the Rust sources, build script, manifests, generated-table inputs and embedded test fixtures. Comparing archives with preserved timestamps can otherwise reuse an old helper or test executable. Swift-only edits can reuse the engine. Add any new embedded Rust inputs to [the stamp](../macos/source-stamp.py). Use separate target directories for simultaneous builds of different revisions.

**If the compiler stops immediately.** On the tested Mac, Swift exited with signal 5 when a custom `TMPDIR` contained a non-ASCII character. A checkout with spaces, accents and Japanese characters passed with the normal macOS temporary directory. If this matches your setup, try `env TMPDIR="$(getconf DARWIN_USER_TEMP_DIR)" /usr/bin/python3 macos/test.py --standalone --strict`. This changes the temporary folder for that command only.

Run the following from the source root. These commands exercise the Rust contracts, build guards and Swift catalog. For the entire core profile, the authoritative list and narrowly scoped optional checks are in [the workflow](../.github/workflows/macos.yml).

```sh
(
  set -e
  macos/test-rust.sh
  /usr/bin/python3 macos/Tests/ArchitectureTests.py
  /usr/bin/python3 macos/Tests/BuildTests.py
  QUANT_CHECK_STRINGS=1 macos/build.sh
  /usr/bin/python3 macos/test.py dist/macos/QUANT.app --only CatalogContractTests CatalogTests --strict
)
```

The [Rust check](../macos/test-rust.sh) runs the core CI selection and requires a passing result from every named group. A missing filter match fails even when Cargo exits successfully.

### Changes to media or the phone client

- For media changes run `macos/test-rust.sh --media` in addition to the core checks. This runs the decoded media cases, including timestamp, transparency and silent audio regressions. Cargo's test executable must be able to find both FFmpeg and ffprobe. Use a fresh checkout with the default Cargo target directory for the same lookup as CI.
- To repeat these checks with fixed codec versions, select the media option in the manual **Native macOS** workflow on a reviewed revision. The Apple silicon job stages verified Sequoia bottles, runs the Rust media tests and checks file matching and media processing against a separate app. Expect the optional stem model check to be skipped. Use the expanded tests below for model changes. Ordinary pull requests stay on the core path.
- For changes to the shared phone pages require both the Mac fixtures and the existing Windows `connect::paired_loopback_only` test. [Windows CI](../.github/workflows/check.yml) temporarily stages the runner's Node executable in the checkout. The desktop test uses a loopback connection, generated media and a temporary portal folder. A physical phone is still needed for browser and device permissions.

#### Use the same FFmpeg as CI

The expanded build copies staged codecs into the app. A Cargo test executable runs outside the app and looks in the checkout’s `tools` directory first when built under `target`. An installed Homebrew version may otherwise take priority over a staged directory on `PATH`.

On Apple silicon, start from a fresh checkout after [staging FFmpeg](macos.md#optional-tools). This example runs from the project root and removes the two temporary links on exit. Existing files or links stop the setup.

```sh
(
  set -eu
  unset CARGO_TARGET_DIR
  codecs="$PWD/dist/stage/ffmpeg/tools"
  for name in ffmpeg ffprobe; do
    test -x "$codecs/$name"
    test ! -e "tools/$name" && test ! -L "tools/$name" || exit 1
  done
  ln -s "$codecs/ffmpeg" tools/ffmpeg
  trap 'unlink tools/ffmpeg' EXIT
  ln -s "$codecs/ffprobe" tools/ffprobe
  trap 'unlink tools/ffmpeg; unlink tools/ffprobe' EXIT
  macos/test-rust.sh --media
)
```

### Extended and instrumented checks

Use the expanded app in a logged-in graphical session. For an Apple silicon source build, [stage the optional dependencies once](macos.md#optional-tools) and reuse those same three directories. Keep the core build separate.

```sh
(
  export QUANT_ARCH=arm64
  export QUANT_HELPERS="$PWD/dist/stage/helpers"
  export QUANT_ONNX="$PWD/dist/stage/onnx"
  export QUANT_FFMPEG="$PWD/dist/stage/ffmpeg"
  QUANT_CHECK_STRINGS=1 macos/build.sh dist/macos-expanded
)
```

If you already have the matching expanded app, set `app` below to its path and skip building. For a strict run with no skips, the extended and Thread Sanitizer commands below need macOS 26 or later and the English–German translation pair already installed. The extended run also needs a working isolated `networkQuality` fixture. It uses a local configuration with networking disabled. Window capture needs an awake display.

On other hosts, add `--allow-optional ScreenTests` to the extended and Thread Sanitizer commands for a missing offline translation check. For the extended run only, add `--allow-optional SystemToolsTests` if the isolated network fixture is unavailable. These flags permit optional skips in those suites. Failures and missing suites still fail the run. Review each reported skip before treating the result as evidence.

```sh
app=dist/macos-expanded/QUANT.app
/usr/bin/python3 macos/test.py "$app" --extended --strict --jobs 3 --json dist/macos-expanded/extended-results.json
/usr/bin/python3 macos/test.py "$app" --only CatalogTests --layouts --strict
/usr/bin/python3 macos/test.py "$app" --only WindowCaptureTests --strict
```

For changes to callback ownership, run a focused Thread Sanitizer pass with the expanded app. It instruments the Swift fixtures and their Objective-C guard. The Rust, browser and helper processes remain separate. Use the ordinary build for timings.

```sh
app=dist/macos-expanded/QUANT.app
/usr/bin/python3 macos/test.py "$app" --strict --thread-sanitizer --jobs 2 \
  --only CaptureTests PhoneTests PhoneAudioTimingTests MicrophoneTests BridgeFixtures \
         FileToolsTests PaperTests ScreenTests PrivacyTests
```

- **Default** runs the service, controller, catalog, package consumption and offline integration suites. Select a subset with `--only`. A stale input stamp is an error under `--strict`. Without strict mode, inspect skipped suites and optional checks in the log or JSON.
- **Extended** adds serial media and timing suites. The default profile already isolates scheduling-sensitive tests from other compilers. Generated video travels through WebKit and a loopback connection with physical camera access denied. Tests exercise upload recovery, camera switching and the page used by OBS. This path excludes Wi-Fi, a physical camera, display scanout and OBS Studio itself.
- **Layouts** renders every active panel at two sizes in English and German under four appearance combinations. Rendering detects failures to construct or lay out a panel. It cannot judge clipping, speech output or interaction quality on every display. Review the focused panels and keyboard path separately. Inspect optional `--snapshots DIRECTORY` results for paths and addresses before sharing.
- **Owned-window capture** is opt-in. Run it in a GUI session with an awake display. The suite captures a generated window belonging to the test process without sound. It checks live text changes, cancellation, saved frames and replay. A sleeping display can supply a still frame without updates, so the suite reports a skipped check and strict mode fails in that case. The system picker and user-selected sources need a separate interactive test.
- **Hardware checks** include a clean install, permission allow, refusal and revocation, actual microphones, system audio, screen selection, external displays, a paired phone, service availability, translation packs, VoiceOver and older systems. Use disposable files for Trash, restore and move operations. Keep screenshots and private data out of test logs.

### Optional microphone setup

The [driver checks](../macos/VirtualMic/README.md) load the real plug-in into a simulated audio host. The app tests use scratch files for missing, altered and linked packages, an occupied destination and an existing driver. The opt-in CI build checks the installer digest and ensures that the standard package excludes it. None of these checks installs the driver.

For a separate device test, use a test Mac and a consenting user. Check cancellation first. After installation and a restart, select a physical source and send an effect to a local recording app through QUANT Microphone. With monitoring off, verify pitch, left and right channels, and silence after stopping. Repeat with two receivers and disconnect one. Remove the driver, restart and verify that the device disappears and the system defaults are unchanged.

### Optional LemurCam output

The phone, confirmation and OBS feed use the existing bridge. Only an approved Virtual Camera session with **LemurCam** selected starts the RTSP server in [mac-rtsp.cjs](../ui/mac-rtsp.cjs). It uses the packaged Node runtime and binds to IPv4 loopback on a random saved port. H.264 access units go directly to RTP over TCP. A local JPEG viewer request starts [BridgeJPEGRelay](../macos/Sources/BridgeJPEGRelay.swift), which reuses the mirror encoder. Session teardown ends the helper and its sockets.

[BridgeCameraRelay](../macos/Sources/BridgeCameraRelay.swift) keeps the reusable address in a private file under Application Support. Keep that URL out of logs, issues, command lines and screenshots. Treat the playback indicator as a local client request. It cannot confirm what another meeting participant sees.

[LemurInstaller](../macos/Sources/LemurInstaller.swift) pins the archive digest, signing team and bundle identifiers. To update the download, verify the upstream release and both signatures. Retest the Finder move, actual launch location and CoreMediaIO device UID in [LemurCamera](../macos/Sources/LemurCamera.swift). LemurCam ships separately. QUANT leaves extension consent and adding sources to the user.

Run these checks against an expanded build with Node and FFmpeg. Set `LEMURCAM_TEST_ARCHIVE` to a local official v1.8 ZIP to include the real signature and modified-bundle checks. The installer fixture never installs or launches anything.

```sh
python3 macos/test.py dist/macos-expanded/QUANT.app --strict \
  --only LemurInstallerTests BridgeFixtures CameraJPEGRelayTests CameraVideoTests CameraWebTests CatalogTests
```

For a manual check, start with no installed copy, then test cancellation, the Finder move, user approval, a saved source and a second session with LemurCam closed. Check camera selection, motion and stop in a meeting app. Recheck OBS separately. The automated fixtures use generated pictures and cannot verify system extension activation or a physical phone.

### Continuous integration

The [GitHub Actions workflow](../.github/workflows/macos.yml) uses read-only repository access, a pinned checkout action, Xcode 26.3 and Rust 1.101.0. It builds the core app on macOS 26 (Apple silicon) and macOS 15 (Intel). Each job uploads its ZIP as a test artifact before the app tests run. Check the job results before using an artifact. These builds do not create a release.

The workflow also tests the virtual microphone with a simulated host and inspects a staged network filter. Neither component is installed or activated. A manual run can include pinned FFmpeg checks on Apple silicon. Check [runner image availability](https://github.com/actions/runner-images) before changing labels. Record translated and native runs separately.

## Reproducing a local package

Use a clean checkout and record `git rev-parse HEAD`, `xcodebuild -version`, `xcrun swiftc --version`, `rustc -Vv`, the target architecture, Python version, staging checksums and signing profile. Keep the Cargo lockfile and identical stage contents. Leave custom Rust and Swift flags and personal signing identities unset. Use a disposable destination. Local rebuilds can atomically exchange an existing QUANT app at the same path.

```sh
(
  set -e
  out=dist/verify
  QUANT_CHECK_STRINGS=1 macos/build.sh "$out"
  python3 macos/package.py "$out/QUANT.app" "$out/QUANT.zip"
  shasum -a 256 "$out/QUANT.zip"
)
```

The packager normalizes ZIP order, timestamps and permissions, extracts the archive into a temporary directory, validates the extracted signature and publishes without overwriting an existing file. Build a second time in a separate clean checkout and compare the two archives with `cmp`. Byte equivalence is a claim for a tested toolchain and dependency set. Different compilers, signing services, architectures or compressor versions can change the bytes. The shorter source stamp checks first-party inputs. It does not attest optional binaries or replace code signing.

Optimized Swift links omit non-global symbols to reduce the size of the app and PDF helper. For local stack traces, build with `QUANT_KEEP_SYMBOLS=1` and keep those exact binaries with the report. A `SWIFT_OPT=-Onone` build also keeps the symbols. These options change the binaries and their checksums. Neither produces a distribution signature.

For offline staging set `QUANT_ARCHIVES` to an absolute directory containing every archive and notice named by the two fetch scripts. Pass `--bottles DIRECTORY` with the pinned `NAME.tar.gz` bottles to `stage-ffmpeg15.py`. Set `CARGO_NET_OFFLINE=true` only once the locked crates, Rust targets and toolchain are available locally. Missing inputs should fail the build. Use `fetch-tools.sh --verify DIRECTORY` and `fetch-onnx.sh --verify DIRECTORY` for existing stages. The pinned FFmpeg script checks bottle digests and relocation during staging. The app build verifies slices and linked media libraries. License inventory and binary release gates are in [THIRD_PARTY.md](../THIRD_PARTY.md).
