# QUANT for macOS

**Native SwiftUI · Beta 1** · macOS 15 deployment target · English and German

Combine photos into a PDF, cover a private area in a video or connect a phone to your Mac. The port uses the [QUANT 1.27.0](https://github.com/noqter/QUANT/tree/v1.27.0) catalog, icons, Rust engine and phone pages. All 103 active tools have a Mac route across 19 panel families. Some features require extra components or have [different behavior on macOS](#scope-and-permissions).

Apple silicon is the primary tested platform. [Native CI](../.github/workflows/macos.yml) builds and exercises the core app on Apple silicon and Intel. Hardware, permission and third-party app checks still require hands-on testing. Universal builds are experimental. See [architecture, tests and build profiles](macos-development.md).

![Native QUANT tool browser in the classic dark appearance](macos-tools.png)

## Build

Start on an Apple silicon Mac with full Xcode, Swift 6.2 or newer, a macOS 26 or newer SDK, Rust via rustup and Python 3.9 or later. This configuration was built with Xcode 27.3 and Rust 1.101.0. The ONNX bindings declare Rust 1.92 as their minimum. Cargo downloads missing locked crates. Start at the repository root.

The build and test scripts honor `DEVELOPER_DIR`. With it unset they prefer `/Applications/Xcode.app` when present, even if `xcode-select` points elsewhere. For a different installation, set the path inside that bundle in your shell before checking the version. Keep the same shell for the build and tests.

```sh
# Adjust this path for a different installation.
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
xcodebuild -version
xcrun --sdk macosx --show-sdk-version
```

To match [the CI Rust version](../.github/workflows/macos.yml), run `rustup toolchain install 1.101.0 --profile minimal` if needed and `export RUSTUP_TOOLCHAIN=1.101.0` in this shell. Then build and verify the app.

```sh
(
  set -e
  macos/build.sh
  app=dist/macos/QUANT.app
  "$app/Contents/MacOS/QUANT" --check-package
  open "$app"
)
```

The build produces an ad hoc signed local app. If you have an Apple Development signing identity, you can explicitly set `QUANT_SIGN_IDENTITY` to its signing name or fingerprint when building locally. Using a consistent identity can help macOS recognize subsequent builds. The script never selects a personal certificate automatically. See [Apple's notes on code signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements). Use `--list-tools` to print the catalog, panel IDs and selected platform notes. A plain Cargo build creates the command-line helper. The graphical front end needs `macos/build.sh`.

Builds are assembled and verified in a temporary directory on the destination volume. An update exchanges the previous QUANT bundle and the finished one atomically. If the volume cannot perform an exchange, choose a new output directory on a local volume, for example `macos/build.sh dist/another-build`. The build refuses to replace an unrelated app or a symbolic link.

### Optional tools

The core can use compatible tools in standard installation directories. **Settings → Local tools** and `--check-package` use the same list. Hold the pointer over a status to see the path. Choose **Check again** after installing an optional tool. If the QUANT media engine or PDF export is missing, rebuild the app or replace it with a complete copy. Start with the core for native utilities, then add only the components your workload needs.

| What you want to do | Additional software |
| --- | --- |
| Convert video or audio | FFmpeg and ffprobe |
| Pair a phone for camera, microphone, remote touchpad, mirroring or speaker | Node.js |
| Download media from a supported service | yt-dlp and, depending on the operation, Node.js and media tools |
| Split vocals and accompaniment locally | ONNX Runtime and the two Spleeter models |
| Import complex Office documents | A separate LibreOffice installation |
| Send live voice effects to another app | [QUANT Microphone](../macos/VirtualMic/README.md) or a compatible 48 kHz virtual audio cable |
| Use a paired camera in a meeting app | [LemurCam](https://github.com/steelbrain/LemurCam/releases/tag/v1.8) or OBS Studio and its virtual camera |

For the expanded **private Apple silicon build**, use three fresh staging directories. These commands fetch pinned public packages and validate their digests. The media script relocates dynamic libraries and checks the result. The expanded package is for local use only. Its FFmpeg stage lacks corresponding source. Review [third-party obligations](../THIRD_PARTY.md#native-macos-build), signing and notarization separately before any distribution.

```sh
(
  set -e
  export QUANT_ARCH=arm64
  export QUANT_HELPERS="$PWD/dist/stage/helpers"
  export QUANT_ONNX="$PWD/dist/stage/onnx"
  export QUANT_FFMPEG="$PWD/dist/stage/ffmpeg"
  macos/fetch-tools.sh "$QUANT_HELPERS"
  macos/fetch-onnx.sh "$QUANT_ONNX"
  /usr/bin/python3 macos/stage-ffmpeg15.py "$QUANT_FFMPEG"
  QUANT_CHECK_STRINGS=1 macos/build.sh dist/macos-expanded
)
```

The expanded copy is `dist/macos-expanded/QUANT.app`. Keep it separate from the core copy under `dist/macos`. To [rebuild and run the extended checks](macos-development.md#extended-and-instrumented-checks), reuse the existing stages. For a local archive use `python3 macos/package.py dist/macos-expanded/QUANT.app dist/macos-expanded/QUANT.zip`. The optional `macos/dmg.sh` also accepts a bundle path and a new destination path. Both protect existing output files. See [offline staging and reproducibility](macos-development.md#reproducing-a-local-package).

## First launch

Start the copy of QUANT you plan to keep. **Set up permissions** opens on first launch, including the first time you upgrade from the old guide. Choose **Maybe later** if you only want to work with local files. Reopen the sheet from **Settings → Permissions…** or **Help → Permissions…**. The app follows your macOS language preference and falls back to English.

| If you want to… | Choose | What macOS allows |
| --- | --- | --- |
| Listen to your Mac on a phone or read part of the screen with Live OCR | **Screen & System Audio Recording** | The top list in Privacy & Security allows screen and sound capture. Wi-Fi Speaker sends only sound. The audio-only list is insufficient for this tool. |
| Use Remote Touchpad or repeat a click or key press | **Mouse and keyboard control** | This allows clicks, pointer movement and key presses across apps. An approval limited to one app may leave these controls blocked. Only allow it for software you trust. |
| Record your voice, use Voice Changer or include a microphone in a recording | **Microphone** | Audio from the Mac’s input device can be used when you start the tool. |

1. Select **Request access…** beside the feature you need. Opening the sheet does not trigger a system request, start a recording, pair a device or send input.
2. Respond to macOS. If you have already declined, choose **Open Settings…** and follow the instructions in the row. For pointer control, review **System & App Protection Override** on macOS 27.3 or later and **Accessibility** on earlier systems.
3. Return to QUANT. The sheet checks again automatically. You can also select **Check again**. If macOS asks to quit and reopen, use the same copy. **Allowed** reflects the current system check. Opening the linked tool leaves starting the session up to you.

If another QUANT build is already listed, **Show in Finder** identifies the running copy for screen or pointer access. Check the build and path before changing an entry. **Restricted** means macOS or a device policy limits access. No change to another app is needed.

**Optional device setup** takes you to Voice Changer or Virtual Camera. Opening either tool leaves your audio devices, camera extensions and pairing choices unchanged. You can skip both and come back later.

**Other permissions** explains the requests that happen during use. Pick the specific window or display for Recording and Mirror Display. App Mixer can request system audio when you start mixing. A phone connection may trigger a local network request. Compare the pairing codes before approving a phone.

## Usage

- **⌘K** focuses search. Use **↑** and **↓** to select a result and **Return** to open it. **⌘/** opens an example on supported tools.
- **⌘1–4** open Tools, Favorites, Recent and Library. **⌘D** toggles the current favorite. **⌘[** goes back. **⇧⌘L** switches between the compact launcher and the grid. Opening a tool expands the window.
- **⌘,** opens Settings. Choose System, Light or Dark. On a new installation macOS 26 and later use [Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views) for navigation and selected controls. On older systems Classic is the default and the optional glass style uses frosted material. Reduce Transparency takes priority. Change the style in Settings or Navigate. **Glass tint** adjusts the accent on navigation surfaces. Increased contrast suppresses this tint.
- Exports default to `~/Movies/QUANT`. Change the folder in Settings. **⇧⌘O** opens it in Finder. Library lists up to 500 recent files and offers Quick Look on supported formats.
- **Trim video** in Library saves a separate copy. Move either slider or enter a start and end such as `0.25` and `1:03.500`. Commas also work. The bar shows the selected portion. Choose at least half a second with some video in a local file up to 24 hours long. **Reset times** selects the entire file. The default H.264 MP4 keeps the first picture and audio tracks, reduces color to 8 bits and leaves out subtitles. Boundaries follow the output frame rate. Fast copy for MP4, MOV, MKV and WebM keeps video, audio and subtitle tracks. It skips chapter markers and data tracks. It can include footage on either side of the selection. Check both ends before sharing. Both modes require FFmpeg and ffprobe.
- **Clipping → History → Up to 2 minutes** limits capture to 30 fps, a 1,280-pixel long edge and 921,600 pixels in total. A 16∶9 display can reach 1280 × 720, a square window 960 × 960. The available duration depends on motion and audio settings. Check the buffer time before saving. For more detail choose 60 seconds or less.
- **⌃⌥⌘S** saves a clip or finishes a recording while capture is active. Choose **Shortcut** before you start to switch to **⌃⌥⌘R**, **⌃⌥⌘C** or **Off**. Both tools remember this choice. These shortcuts use the physical S, R and C positions on US and German keyboards. If another app owns a shortcut, use the button in QUANT. Leaving Recording stops it. Leaving Clipping normally stops buffering and discards unsaved history.
- **Keep clipping in the background** is optional. Turn it on in Clipping before starting the buffer. After capture begins you can switch tools or close the window. Choose **Clips** in the menu bar to save, reopen QUANT or stop the session. Save before stopping. Quitting QUANT, sleep or an inactive session ends capture. QUANT never restarts it automatically.

### Examples from 1.25

- To cover a fixed address in a recording, open **Video frame**, choose one file and select **Cover areas**. Drag a rectangle or use **Add area** and edit its coordinates. Choose **Save covered copy**. For sensitive text, use opaque black and check the whole MP4. Up to eight areas stay fixed throughout the clip. They cannot follow moving text.
- To group your starred tools, open **Favorites → New folder**. Control-click a favorite and select **Favorites folder**. Removing a folder keeps its tools starred.
- In **Disk map**, select **Size on disk** before scanning to use allocated bytes where available. Shared disk blocks can be counted more than once.
- **YouTube → MP4** includes 144p, 240p, 480p and 1440p alongside the previous four limits. The selected height is a ceiling. Source availability can lower the result.

## Finding tools and keeping work in progress

Press ⌘K to search Tools, move with ↑ and ↓ and press Return to open a result. Exact names and tool IDs take priority. You can also try `iPhone-Kamera`, `QR-Code`, `Stimme ändern` or `Woerter zaehlen`. Use the search field in Favorites or Recent to filter just that list. Press ⌘[ to return to the list.

For **Live OCR** and **Live Translator**, choose **Live → One window** to read a window selected in the macOS picker. QUANT uses that window alone. Cancelling leaves the reader idle. Subtitles appear on the display where you started the reader. Both live modes use local text recognition, with no microphone or system audio.

For a small region, choose **Live → Screen area**. This mode needs screen recording access. Drag across the text, or move the selection with the arrow keys. Hold Shift to resize from the lower-right corner. Option changes the step from ten points to one. Press Return to start reading a keyboard selection or Esc to cancel. A mouse drag starts reading on release.

If you leave a tool during an export, download, restore or file move, QUANT asks whether to stop. **Stay** keeps the job running. With **Stop and Leave**, completed files remain in place. A move to the Trash must finish before you leave. Live capture and phone sessions keep their own stop behavior. Quitting the app initiates shutdown even when work is in progress.

Restored copies, media downloads, pictures, screenshots, QR codes and colour exports use a private folder on the destination volume. An exclusive rename protects existing items. Media downloads and the direct download limiter apply macOS download metadata before publication. Select another output folder if a volume cannot perform this operation. If you replace a restore destination, choose it again before copying files. The converter treats a selected still image such as `Photo %03d.png` as a single file, even if a numbered series exists next to it.

## Scope and permissions

| Area | Behavior in this build |
| --- | --- |
| Recording and clips | Select a display or window with the macOS picker. Audio can be off, system only, microphone only or both. Clips start on a keyframe within the requested history. Allow up to a second for alignment. The 160 MiB limit on buffered media can shorten the clip further. Finalizing long static sections can temporarily require space for another copy of the recording. If the encoder reorders the last pictures, QUANT can keep the original and warn about a shortened hold. No background capture starts at launch. |
| Images and OCR | Vision provides foreground isolation and text recognition. Still-image exports use the first frame. The image pipeline supports Display P3 for wide-gamut inputs. WebP output uses sRGB. Under Rosetta, OCR uses fast recognition with fewer languages. Apple Translation may need a language pack. |
| Documents | PDFKit, Vision and native text import cover PDFs, scans and basic Word layouts. Download the whole file before opening it. QUANT checks for a PDF header within the first KiB and for the final cross-reference pointer and end marker within the last 4 KiB. If a reader has repaired a damaged document, save a new copy there first. For a stack of photos, choose **Convert to PDF → Combine images into one PDF**. Pages follow the file list. Choose A4 (default), Letter or Match image and check the orientation. PDF compression offers 72–300 DPI. When a scanned page also has a selectable header or footer, use **OCR on every page** and check important numbers. Choose **Table rows (OCR)** for photographed grids. It compensates for slight tilt and separates recognized entries with tabs. Compare identifiers and amounts against the scan. A missing digit or merged cell can shift the following columns. Use LibreOffice for complex layouts, spreadsheets and presentations. Merging remaps internal page links and bookmarks. Check the result before sharing. Zoom and destination views may change, and accessibility tags can be lost. Making form pages read-only flattens their annotations. |
| Voice and mixing | Voice Changer uses the real-time AUPitch effect on microphone input. With a [virtual audio device](#checking-voice-changer), you can send live effects to another app. File exports use a separate time-pitch converter. Monitor volume has no effect on the recorded 48 kHz mono WAV. Optional AI processing is opt-in per file and uses a separately running w-okada service on 127.0.0.1. The application mixer uses the default stereo output. |
| Phone transfers | File and clipboard tools use short-lived HTTP links on private IPv4 networks. Traffic is unencrypted. Use a trusted network. Clipboard transfer is manual. |
| Phone audio, video, input and mirroring | Check the pairing code before approving. The temporary HTTPS certificate can prevent some browsers from accessing camera or microphone. Mirroring shares one window by default. Display mode includes notifications. For video calls, use LemurCam or OBS. Routing phone audio to another app may require a separate loopback audio device. |
| Display and privacy | Display colour can temporarily apply a curve on a compatible display. The tool backs up the current values, verifies the write and reverts after 15 seconds unless you choose Keep. Choose Restore colours or leave the tool to revert a kept adjustment. Existing ICC profiles stay in place. Display Cover is visible locally, and a separately shared window can bypass it. Verify the receiving view before relying on the cover. |
| Duplicate finder | Exact matches and visual suggestions are separate. The optional visual scan compares photo thumbnails or three video frames. MOV, MP4 and M4V use AVFoundation. MKV, AVI and WebM can also use local FFmpeg and ffprobe for SDR files up to 8 GiB and 24 hours. Some color formats and incomplete clips cannot be compared. Review every suggestion before acting. A match can miss a change between the three sampled frames. |
| Files | App Inspector can move a confirmed closed third-party application to the Trash. Related files stay in place. Restore files opens the Trash in Finder for Put Back. For backups, choose or drop the files into the upper area. Choose or drop a destination folder onto Copy to. The default is Downloads. Only the Copy button writes files, and existing names are preserved. Auto Sorter previews moves and stores undo information. Choose a sorting profile and put exceptions first. The first matching rule wins. Use * for every extension. Group into subfolders by type or by the local month or year of the last modification. Age counts completed 24-hour periods. One MiB equals 1,048,576 bytes. |
| Networking and input | Direct file downloads work with the included limiter. [Other scopes](#download-limits) depend on the build and require approval. The separate speed test transfers real data. Auto clicker supports five mouse buttons, single keyboard keys and a separate mode for accessible buttons. Online tools depend on third-party site availability. |

macOS may request Screen & System Audio Recording, microphone, Accessibility, local network or folder access when the corresponding action is used. Grant only the access needed. Rebuilding an ad hoc signed application can trigger new permission requests.

## Video and audio exports

Video edits use the first video track and, when retained, the first audio track. Your player may prefer a different language or angle. Additional tracks and embedded subtitles are left out. Only the first item in a batch receives a preview.

New MP4 renders omit original container tags and chapter titles. **Fast copy** in Library keeps track labels and other metadata. It asks FFmpeg to drop the common `location`, `location-eng` and `com.apple.quicktime.location.ISO6709` fields. Other tags, filenames, attachments or information inside a track can identify the source. Review a copy before sharing it.

To save subtitles separately, open **Mega Converter** and select SRT, WebVTT or ASS. QUANT uses the first text subtitle track, skipping graphic subtitles such as PGS. It preserves the language of that track even if a later track is marked as the default. Extraction requires a decoder for that first text track. Verify the end times on older FLV files, which sometimes lack cue durations.

Frame extraction samples the picture held at the selected time, including the final still of a slideshow. If the soundtrack starts before the picture, the clock includes that lead. Before the first picture, the preview shows the first available frame. QUANT may need to read MPEG program and transport streams, Ogg video and FLV from the start. Seeking near the end of long clips in those formats can take longer.

**Mute video** can copy a compatible H.264 or HEVC video track directly into a silent MP4. Leave **Keep HEVC when possible** on to preserve the original quality of supported phone clips. Turn it off for H.264 playback on older devices. Direct HEVC copy requires an `hvc1` track, 8-bit or 10-bit 4:2:0 and matching frame rates. QUANT uses H.264 when copying is unavailable. Both paths omit source container tags such as title and location. Information embedded inside the picture or video stream may remain.

For videos tagged as PQ or HLG, QUANT adjusts the preview for a standard display. A PNG can retain HDR color tags. Re-encoded video uses 8-bit color, so check gradients and bright areas in the finished copy. Keep the original for HDR mastering and multi-track work.

## Image exports

For transparent images, switch the preview between checkerboard, white and black to inspect the edges. This only changes the background behind the previews. For a large PNG, WebP or JPG conversion, choose **Compare detail** or click a point on either picture. Use **Option + arrow keys** or the arrow buttons to move both views together. **Fit images** restores the whole picture.

The preview comes from the encoded file. Still-image exports use the first frame and 8 bits per channel. For single upright 8-bit sRGB images, conversions between PNG and WebP can preserve color even where opacity is zero. The same applies to Display P3 PNG exports. Crop or remove sensitive pixels before sharing. Transparency alone can leave those pixels recoverable.

JPEG uses a white background for transparency. Blending happens in encoded color space, so partially transparent dark edges can look darker than in a linear-light editor. WebP conversion uses sRGB. Keep the original for layered, animated, high-depth or wide-gamut work.

Mega uses the macOS image codecs to read AVIF at its visible dimensions, including any separate opacity layer. It also uses them to write AVIF when the source may have transparency or the AV1 encoder cannot handle the size. Available formats depend on the OS. Use PNG if the Mac cannot write AVIF or you need lossless opacity.

## Audio exports

**Voice Split** offers two methods. Stereo dialogue works best for a centered speaker and can include other sounds in the center. A voice that is louder on one side may almost disappear. In that case try **Spleeter → Voice and background** with the optional local models. Play both FLAC tracks before using either.

Use **Extract → WAV** or **FLAC** when you need the original channel count. MP3 exports can downmix surround audio and omit the low-frequency effects channel. Mixing opposite-phase stereo channels into mono can cancel the signal.

**Normalize** needs a measurable integrated level. Very short or nearly silent recordings can have no valid reading. QUANT leaves the original in place and stops before saving that output. Controls that limit peaks operate before MP3 encoding. Decoded samples can exceed that level.

**Shorten pauses** trims leading silence and reduces long gaps to about 0.7 seconds. The detection window can add roughly 20 milliseconds. Try −50 dB for quiet speech and listen for soft syllables before replacing any recording.

**Tempo** preserves pitch while adjusting playback speed. Short clips can differ from the requested duration by several tens of milliseconds. On very brief sounds, the end of a transient can be quieter or missing. Check both ends before using the export for precise synchronization.

## Input and display controls

**Remote Touchpad** lets you create and scan a QR code before granting input access. Choose a trusted local network and **Create pairing QR code**. On your phone, check the temporary certificate and compare the six digits with the Mac. The Mac must have permission to send pointer events before you can approve control. Granting access alone never approves a phone. Typing starts off. Secure input and held modifiers can pause control. Revoking permission ends an authorized session.

If control stays locked, use **Check again**. From macOS 27.3, review [System & App Protection Override](https://support.apple.com/en-us/149699) in Privacy & Security. Earlier versions use Accessibility. Access to an individual app can be sufficient for advanced button sequences while system-wide pointer events remain unavailable. **Request access…** asks macOS for the relevant permission. Only allow control by an app you trust. Full Disk Access is unnecessary. Check the build number and **Show in Finder** under the access controls. If a locally rebuilt app looks enabled but is still denied, expand **Already enabled in Settings?** for instructions to reselect that copy. On a pending request, **Set up pointer access…** asks for system access only. Compare the code again before approving the phone. The optional **Test pointer** check in the unpaired view moves the pointer 12 points and back without clicking. Keep the mouse still while testing. Quit prior copies and reopen the correct one if needed. The phone request expires after three minutes or when QUANT quits.

**Auto clicker** repeats a mouse click or a single key press 1–30 times per second or 1–1,800 times per minute. Use **Stop after** for a fixed count. Hold Control, move the pointer away or press **Stop** to end a run. The counter reports events sent. The receiving app may ignore them.

- **Mouse** supports the left (default), right, middle, fourth and fifth buttons. Press **Start** and hover over the target in another app within three seconds. The first click may activate the window. Opening a context menu can change the target and stop the run.
- **Keyboard** → **Choose key…** reads one key while the control has focus. Escape cancels selection. Choose Escape, F1–F20, navigation keys or individual modifiers from **Special keys**. Selection works before granting input access. QUANT uses the physical key, so changing keyboard layouts can change the resulting character. Shortcuts, Caps Lock, Fn alone, media keys, power and Touch ID are outside this mode.
- To try it, open a blank document, choose **E**, set one press per second and **Stop after** to 3. Press **Start**, click in the document within three seconds and keep the pointer still. QUANT sends press and release events to that app only. Switching apps, holding a modifier or enabling secure keyboard input stops the run. Avoid sensitive fields and actions with side effects.

**Advanced button sequences** offers a practice counter under **Try a demo**. For a sequence, use **App buttons**, select an open app and choose **Pick button**. Hover over the button until the countdown ends. Review the sequence before starting. This mode supports up to six labelled push buttons in one standard window and 30 total presses.

**Display colour** starts in preview mode. Move a slider or load a preset, then choose **Apply to display**. The saved preset contains slider values only. Keep the tool open for the duration of a confirmed adjustment. If the driver rejects an adjustment or the display is mirrored, use the preview and macOS Displays settings. A new external change to the profile or colour curves takes precedence over a stale backup.

## Download limits

- **One file** works in the standard build. Paste a direct HTTPS link, choose a speed and save to the configured output folder. This limits just that download.
- For **One app** and **This Mac** in a distributed app, use the [optional Developer ID build](../macos/TrafficFilter/README.md) with a Network Extension. The standard build explains the requirement. In the signed build, choose **Set up network filter**, review the macOS prompts and choose **Start limiting**. Start a new connection after activation. Existing connections, including reused browser connections, can keep their previous behavior.
- This is a shared target rate for inbound TCP and UDP data. Separate helper processes may not be attributed to the selected app. Heavy load can exceed the target. Stopping, leaving the tool or quitting QUANT releases the limit. **Disable network filter** turns off the installed filter. This integration still needs a signed, on-device transfer test.

### Local experiment with administrator approval

The opt-in build described in the [traffic filter notes](../macos/TrafficFilter/README.md#temporary-local-experiment) uses PF and dummynet, an approach inspired by [@pytrck's macOS port](https://github.com/noqter/QUANT/pull/72). The experiment is excluded from normal builds. It can affect other network tools and users of the Mac. Apple [advises against distributing apps that rely on PF](https://developer.apple.com/documentation/technotes/tn3165-packet-filter-is-not-api).

Choose **Allow for this session** to start multiple limits with one macOS approval. Stopping a limit removes its rules. **End approval** also closes the helper. The approval expires when QUANT closes, the user switches or the Mac or display sleeps. **Allow just once** is available for a single run. QUANT never stores your administrator password.

## Checking Record Voice

For a starting level, choose **Measure gain**. Speak normally for five seconds and leave a brief pause. QUANT keeps playback off and saves no recording. The same Rust calculation used by the desktop recorder receives one peak and 500 short level measurements. Choose **Apply gain** to accept the suggestion or leave your setting unchanged. A clipped input needs a lower microphone level first.

Choose **Record Voice**, use **Test input** to check your level and record a short sentence with a pause. After **Stop & save**, keep the original and choose **Save noise-reduced copy** to try speech cleanup. Compare the two files, especially the beginning of each word. The filter can soften quiet syllables. It works offline and needs no model download. It processes the saved take once, separately from live monitoring.

## Checking Voice Changer

The microphone graph cannot contain a format converter such as AVAudioUnitTimePitch, including when bypassed. The live path uses a fixed-rate pitch effect. MicrophoneTests checks the graph, writes a synthetic WAV from a manual input node, exercises pitch changes through zero and verifies that muting the monitor preserves the recorded signal. The build also compiles a small Objective-C wrapper for synchronous exceptions raised by AVFAudio at live startup. A fake engine exercises that failure path.

To check a physical input, open **Voice Changer**, leave **Monitor** off, select the input, then choose **Test input**. The meter should respond to speech. Use **Stop input** to finish without recording. Choosing **Record WAV** instead writes the processed voice to the configured output folder until **Stop & save**. Check **Natural**, **Deep** and **Tiny** while recording and compare the saved audio. Use headphones for monitoring.

### Send live effects to a call

1. Use a compatible 48 kHz virtual cable or set up [QUANT Microphone](../macos/VirtualMic/README.md). Local builds made with `QUANT_MIC_INSTALLER=1` offer **Open microphone installer…** in **Voice Changer → Microphone → Virtual microphone**. This optional, unsigned test package affects all users. Review it in macOS Installer and approve only if you trust the build. Restart the Mac and select **Refresh devices**. The standard build omits the package.
2. Open **Voice Changer**, choose a physical microphone and an effect. Under **Virtual microphone** choose **QUANT Microphone** or the cable and select **Start sending**. Keep the receiving call muted until you have tested the route.
3. Choose the same virtual device as the microphone in the receiving app. Other apps with permission to record from that device can hear the mix. Turning off monitoring and pausing a WAV do not mute the cable. Stop sending or leave Voice Changer to end the stream.

This route sends live effects. The optional AI file processor remains separate. Live device discovery, timing and receiving-app compatibility need confirmation on a Mac with the driver installed.

## Checking a phone connection

For **Wi-Fi Speaker**, check **Recording access available** on the Mac. The ScreenCaptureKit source requires the top **Screen & System Audio Recording** section in Privacy & Security. Only audio leaves the Mac. Use **Request recording access…** before pairing or **Set up recording access…** while comparing codes. If macOS requests a restart, reopen the same app and generate a new QR code. Pair the phone, allow audio sharing and tap **Play** in the browser. Play a source outside QUANT. Inspect **Mac audio** and **Phone playback** separately. If the browser reports playback but there is no sound, try **Test phone sound** on the phone first. Check media volume and Bluetooth or AirPlay routing. With playback running, use **Send test tone** on the Mac to test the connection without relying on system capture data. This briefly replaces stream audio with a generated tone. Stop on the Mac to end sharing. The phone sends only a bounded status, peak, buffer length and sequence number back to this session. A running browser clock cannot confirm audible output.

### Mirror Display

1. Open **Mirror Display** and choose **Window** to show just one app window, or **Display** to include the whole screen and its notifications.
2. Create and scan the QR code on a trusted network. Check that the codes match, then choose the source to share in the [macOS picker](https://developer.apple.com/documentation/screencapturekit/sccontentsharingpicker).
3. Confirm the picture on the phone and try **Full screen**. Sound stays on the Mac. **Stop** ends the share. To switch sources, start a new session.

Cancelling the picker leaves the phone waiting for approval. The app never falls back from a closed window to a display. Mirror Display uses an existing source. It cannot extend the desktop onto a new virtual monitor.

Keep the phone page visible. When requests stop, QUANT pauses encoding after about three to four seconds. The Mac still captures the selected source and keeps the latest frame so a still window can reappear when you return. The session ends after about 20 seconds of inactivity. Choose **Stop** to end sharing immediately.

On a compatible phone, the H.264 picture starts small and can sharpen after a moment, even when the window stays still. Its longest side can reach 1,280 pixels. If delivery falls behind, QUANT lowers the encoding rate and picture size together and tries a larger picture again after the link settles. The capture target stays at up to 30 frames per second. Actual motion depends on the source, network and phone. Browsers without a compatible video decoder can use JPEG.

### Virtual Camera

Open **Virtual Camera** (`wificam` or `Handykamera`) and choose an output. QUANT remembers this choice.

| Output | Best for | Setup |
| --- | --- | --- |
| **OBS** (default) | Scenes, overlays or just the QUANT preview | For video calls, add the local OBS URL as a Browser source in OBS Studio and start its virtual camera. Previewing in QUANT needs neither app. |
| **LemurCam** | Selecting a webcam directly in another app without OBS | Set up the separate LemurCam app once as described below. This output carries video only. |

**First time with LemurCam**

1. Choose **Download LemurCam and show in Finder** if the app is missing. QUANT downloads [the official v1.8 archive](https://github.com/steelbrain/LemurCam/releases/tag/v1.8) and checks the archive, app and extension. In Finder, drag **LemurCam** onto **Applications** within three minutes. Keep this panel open. QUANT checks the installed copy and opens it. An existing verified installation in `/Applications` skips this step.
2. In LemurCam, click **Enable Camera** or **Open System Settings**. Approve its camera extension under **General → Login Items & Extensions** when prompted. QUANT also links there with **Open extension settings**. Choose **Skip for Now** for the optional microphone. QUANT checks for the camera again when you return.
3. On a fresh install through QUANT, look for **QUANT saved in LemurCam**. If LemurCam is already installed and has no saved camera list, click **Add QUANT to LemurCam**. This may restart LemurCam once, interrupting its preview. You can decline its quit prompt.
4. Choose **LemurCam** as the camera in Photo Booth or your meeting app. If its preview did not recover after the restart, reopen the preview.

<details>
<summary>Existing cameras, manual setup and troubleshooting</summary>

If Photo Booth shows **No camera available in LemurCam**, right-click the webcam in the menu bar (expand **«** if hidden). In **Settings → Cameras → Active Camera**, choose **QUANT**. If it is missing, use the button in step 3 when offered.

For an existing list or a different LemurCam release, open **Manual setup** in QUANT if collapsed. Click **Copy address and open LemurCam**. In **Settings → Cameras**, choose **Add Manually** for an empty list or **+** for a populated list. Paste into **RTSP URL or ONVIF URL**, leave **Requires Authentication** off and click **Connect**. Name the source **QUANT**, click **Add** and select it under **Active Camera**. If you have replaced the address, edit the existing QUANT entry instead.

Automatic setup targets the [LemurCam 1.8 storage format](https://github.com/steelbrain/LemurCam/blob/v1.8/App/Sources/SourceStorage.swift) (build 11). The app reads its list at launch. QUANT creates a private `~/Library/Application Support/LemurCam/sources.json` only when absent and LemurCam is closed. It never replaces an existing list or changes the saved camera selection. The address stays on this Mac. Changing the selection to **None** in LemurCam disables the camera until you select a source again.

</details>

**Each session** — Pair on the same trusted network, compare the code, approve the phone on the Mac and tap **Start** on the phone. Keep its browser tab visible. QUANT launches LemurCam in the background if needed. Open a preview or a meeting to request video. Stop the session in QUANT when finished. Leaving the tool also stops the feed.

The LemurCam address is reusable and only listens on this Mac after approval. Keep it private. Other local apps with the address can receive the active stream. If exposed or if the port is busy, stop the session, choose **New camera address** and replace the saved URL in LemurCam. The OBS URL is a separate address for that session.

If LemurCam reports **Move LemurCam with Finder**, quit LemurCam, use Finder to move it out of **Applications** and back, then reopen it. Leave macOS download protections enabled.

**Picture quality**

* **Auto** targets up to 30 fps. For 16∶9 H.264 it starts at up to 720p and can move up to 1080p. It varies bitrate and resolution to keep up with the link. Fixed sizes are upper bounds. The device can deliver a smaller image, and a high setting can reduce frame rate.
* The preview badge shows the short edge of the received image. Both 1920 × 1080 and 1080 × 1920 show **1080p**. **Received** counts frames arriving at the Mac. **Preview** counts updates to the preview layer, which can slow down if another window covers it. The bitrate measures compressed picture data and excludes transport overhead.
* Choose **10s motion test** and point the phone at the moving dot. The result shows one bar per second, average preview fps, the longest pause and the most frequent resolution. **Copy result** includes these measurements and frame counts. The test saves no video and copies no device or network identifiers.
* When the browser or encoder cannot supply H.264, the phone can send JPEG. The Mac shows the reason when available. JPEG Auto starts at up to 960 × 540 for 16∶9 and can reduce image quality and size. Fixed JPEG output is limited to 720p at that aspect ratio. A transient upload failure can trigger a fresh keyframe or a later retry of H.264.

OBS receives JPEG over loopback at stream resolution. The LemurCam output forwards H.264 without another encoding pass. For JPEG phones, QUANT converts the preview to H.264 on demand, with a maximum long edge of 960 pixels. The format and resolution offered to a meeting app depend on LemurCam and the app.

## Verification and development

For a quick check after a core build, run the catalog tests from the same checkout.

```sh
app=dist/macos/QUANT.app
codesign --verify --strict --deep --all-architectures "$app"
/usr/bin/python3 macos/test.py "$app" --only CatalogContractTests CatalogTests --strict
```

See the [developer guide](macos-development.md) for the architecture, adding a tool, investigating upstream changes, optional components, offline checks, device gaps and producing a repeatable local archive.

The original [MIT license](../LICENSE) and [third-party notices](../THIRD_PARTY.md) apply.
