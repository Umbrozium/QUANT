# QUANT 1.25 for Mac · Build 12 measurements

With the Tools window open, the main process used **41.9 MiB of physical memory** and **0.022% of one CPU core** at idle. The first window appeared in 319 ms on a warm launch. A video export used substantially more memory because it launched FFmpeg.

These are measurements from one Apple M4 Pro with 12 CPU cores and 24 GiB of RAM, plugged in and running macOS 27.3.1 (26C91). The tested release was Alpha 3.4, Build 12, arm64, from `b4fe47c`. The [full source ID and method](apps.md) identify the source tree before the review documents were added.

## Opening the app and leaving it running

| Measurement | Median | Conditions |
| --- | ---: | --- |
| First window, configured profile | **319 ms** | Six new processes, 287–369 ms |
| First window, new profile | 364 ms | Four starts with setup open, 359–382 ms |
| Main process at idle | **41.9 MiB** | Physical footprint, four 15-second observations |
| Main process CPU at idle | **0.022%** | One core equals 100%, same four observations |

The actual app ran in Classic mode with the tool browser open at 865 × 720 points for the idle tests. Measurement began three seconds after the window appeared. The resident set size was 108.2 MiB. macOS accounts for shared and private memory differently in these two metrics. The installed files totaled 322.21 MiB, including 260.94 MiB of helpers and 50.05 MiB of audio models. [Launch times, memory counters and file list](apps.md)

Neither startup test followed a reboot. Seeing a window is an earlier milestone than completing a task. After the new-profile tests, the harness needed a fallback to quit with setup still open. Configured instances exited normally.

## Typical work

| Task | Result | Scope |
| --- | ---: | --- |
| Resize a 4,800 × 3,200 PNG | 257 ms | 1,600 × 1,067 output |
| Turn a photo into a PDF | 652 ms | One landscape A4 page |
| Compress 8 seconds of 1080p video | 713 ms | 192 H.264 frames and AAC |
| Scan 20,000 files | 353 ms | Native preview with destination checks |
| Scan, sort and undo | **3.903 s** | 17,144 moves, restored paths and hashes verified |
| Peak resident memory while sorting | 96.6 MiB | Sorter process |
| Peak physical footprint during video export | 372.8 MiB | Engine and child process sampled together |
| Observed process energy during video export | 14.43 J | Lower bound, excludes the rest of the system |

Each row shows the median of three runs. Sorting used the production Swift routines on local APFS storage. The export tests timed the packaged helper and checked the outputs separately. The six types of export produced byte-identical results to the [original 1.25 engine](https://github.com/noqter/QUANT/commit/a02497c606b4b1e39222a0539a49b61e6e3a9e15) built on the Mac. That engine completed the video job in 642 ms using a different command wrapper. Windows desktop performance was outside the test.

[Inputs, output quality, timings and sort verification](processing.md) · [Peak memory, CPU and energy limits](load.md)

## Virtual Camera

| Sender setting | Confirmed frames per second | Encoded payload |
| --- | ---: | ---: |
| 1080p on a 20 Mbit/s link | **28.7** in both runs | 5.31–5.32 Mbit/s |
| 720p on a 20 Mbit/s link | 29.6 in both runs | 2.25–2.26 Mbit/s |
| Auto on a 2 Mbit/s link | 24.3–24.5 | 1.19 Mbit/s |

Mac WebKit encoded a generated 30 FPS source using the production H.264 sender. The connection and server responses were simulated. Each setting ran twice for ten seconds. These results cover sender throughput. A physical phone, Wi-Fi and OBS introduce other delays. [Resolution changes, timing and quality](camera.md)

## What improved in this port?

- **Responsive search.** The published SwiftUI revision spent 717 ms on layout and drawing across 22 edits. Build 12 spent 589 ms, **18% less**. The bitmap step alone was slightly slower. Four runs per revision used a hidden window.
- **Smoother delivery.** In an earlier test of the adaptive sender, the median longest pause fell from 926 to 317 ms (**66% shorter**) and payload fell from 4.02 to 2.76 Mbit/s (**31% lower**). The simulated link varied from 7.5 to 2 and back to 7.5 Mbit/s. Five runs per revision used each sender’s own resolution policy.
- **Long sessions.** Reusing input buffer space reduced the camera controller’s peak physical footprint from 249.7 to 88.1 MiB (**65% lower**) in an earlier two-hour test with generated video. The separate relay used 4.6 MiB more at peak. Each configuration ran once.

[Revisions, raw measurements and trade-offs](history.md) · [Tests and open questions](checks.md) · [Fixes](changes.md) · [How QUANT 1.25 was integrated](maintenance.md)
