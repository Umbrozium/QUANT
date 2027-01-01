# QUANT Microphone (experimental, macOS 15+)

This optional Core Audio plug-in provides one duplex device named **QUANT Microphone**.
QUANT sends audio to its output by UID `org.quant-community.mac.virtual-mic`.
Select the matching input in a recording or call app. Both streams use interleaved
stereo Float32 PCM at 48 kHz. Neither stream is eligible as a system default.

**Shared audio.** Any app that writes to this output can contribute to the mix.
Any permitted recorder selecting this input can receive the mix. Keep a physical
microphone selected as QUANT's source to avoid feedback. Apps that only open
the system default microphone cannot use this device.

## Build and test

With Xcode selected, run from the repository root in a fresh output directory.

```sh
out="$(mktemp -d)"
QUANT_ARCH=universal macos/VirtualMic/build.sh "$out"
```

Omit `QUANT_ARCH` for the host architecture, or select `arm64` or `x86_64`.
The build signs locally with an ad hoc signature unless `QUANT_MIC_SIGN_IDENTITY`
names a local signing identity. It verifies the bundle and runs a synthetic
in-process test on a matching host architecture. The test loads the actual
CFPlugIn factory with a simulated host. It opens no live devices. A successful
test leaves `$out/QUANTMicrophone.driver` for manual evaluation. Cross-builds
without a native slice skip execution.

## Test the optional Installer flow

Use one of these commands from the repository root. The first builds just
the package. The second includes it in a local ad hoc app.

```sh
macos/VirtualMic/package.sh "$(mktemp -d)"
QUANT_MIC_INSTALLER=1 macos/build.sh dist/mic-test
```

The standard build omits the package. Building and running the tests never
changes HAL. The installer package is unsigned and has no install scripts.
The build expands it, verifies that its only payload matches the driver,
and checks the target directory and bundle signature. It records a SHA-256
digest in the app so a missing or changed package fails before launch.
This consistency check does not authenticate the publisher.

In the local app open **Voice Changer → Microphone → Virtual microphone**.
If another cable is available, expand **QUANT Microphone setup**. With the
destination free, choose **Open microphone installer…** to review the package
in macOS Installer. Cancel to leave the machine unchanged. QUANT never asks
for a password itself. If the destination is occupied, QUANT will not offer
to overwrite it. Check the existing driver before deciding whether to remove it.

## Optional system installation and removal

Installation is separate from the app. It requires administrator access and
affects all users. Only install a build you trust. Local signing provides no
notarization. macOS or organizational policy may reject the driver. Leave
system protections enabled.

1. Quit audio apps. Complete the installer above and restart the Mac.
   Alternatively, in Finder use **Go → Go to Folder** to open
   `/Library/Audio/Plug-Ins/HAL/`. Copy the complete `QUANTMicrophone.driver`
   bundle there, authenticate as requested and restart the Mac.
2. Check both streams in Audio MIDI Setup. In QUANT, click **Refresh devices**.
   Select a physical input, start sending to QUANT Microphone and select
   **QUANT Microphone** as input in the receiving app. Verify that stopping
   the sender leaves silence when no other app is writing to the device.
3. To remove it, stop sending and choose **Remove the driver → Show driver in Finder**.
   Quit audio apps, move only `QUANTMicrophone.driver` out of that HAL folder,
   authenticate and restart. Removing QUANT alone leaves the driver installed.

The plug-in matches input and output by frame on a shared Mach clock. Its
16,384-frame ring bounds storage, with no extra fixed playback delay.
Unwritten, overwritten and invalidated frames return silence. The driver counts starts
per registered client. Stopping a running client or losing it invalidates
queued audio for the mix and can cause a short gap. An unmatched stop or
removing an idle client leaves the live mix untouched.
The hostless test cannot establish system loading, app compatibility or live latency.
See [Apple’s driver guide](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in).
