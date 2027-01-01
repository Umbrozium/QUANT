# Which improvements held up?

[Build 12 measurements](benchmarks.md) · [Camera evidence](camera.md) · [Fixes](changes.md) · [Archived measurements](data/historical.json)

The first table is a new comparison of two SwiftUI revisions. Each subsequent experiment isolates one change made during development. Their baselines differ, so the savings do not add up to a single number for QUANT.

## Finding a tool

The same queries and 22 edits ran against the [previously published #71](https://github.com/PhilippMeletzky/QUANT/commit/2b991d2b84c5a230e996ebe8722d234c62bc4096) and Build 12 (`b4fe47c`). Both used the archived UI code and resources, an optimized Swift test entry point, Classic appearance and an 865 × 720 point view.

| Measured work | Prior #71 | Build 12 | Change |
| --- | ---: | ---: | ---: |
| 1,200 catalog queries without drawing | 318.51 ms | 133.15 ms | 58.2% less time |
| Layout after a typed edit, median | 20.24 ms | 10.50 ms | 48.1% less time |
| Layout after a typed edit, p95 | 24.30 ms | 18.02 ms | 25.9% less time |
| Drawing the bitmap, median | 15.53 ms | 15.90 ms | 2.4% more time |
| Drawing the bitmap, p95 | 16.74 ms | 17.22 ms | 2.9% more time |
| Layout and drawing summed over 22 edits | 717.27 ms | 588.73 ms | 17.9% less time |

Four alternating runs per revision followed one warm-up each. Each measured run executed seven search batches. The edits typed and cleared video, micro, pdf and image. Every batch returned 2,400 combined results. For typed edits, `vi` returned 44 then 45 matches and `im` returned 36 then 37. The other counts matched. The individual statistics pool 72 typed edits per revision. The totals include the four clear actions in each run. Layout includes changing the model and resolving the view. Bitmap capture followed a yield. Both exclude typing, deliberate waits and the compositor. These timings describe work in a hidden window. Key-to-screen latency remains unmeasured.

[Per-run summary](data/ui-trials-summary.json) · [Raw trials including warm-ups](data/ui-trials.jsonl)

## Earlier high-impact changes

| Task and revision pair | Before | After | What users gain and what it costs |
| --- | ---: | ---: | --- |
| 4K HDR still, FFmpeg peak physical footprint · `6df124f` → `b61389c` | 4,251.3 MiB | 307.7 MiB | 92.8% lower peak. The same PNG took 2.48 → 0.29 s. |
| Compress the same three-page PDF 32 times · `c9526ef` → `8a5d93d` | 150.2 MiB | 6.7 MiB | 95.5% lower **parent** peak. A new helper used up to 41.0 MiB RSS, with 53.1 ms more time per export. |
| Retained footprint after 30 voice previews · `8f84b4d` → `49d85ae` | 140.6 MiB | 23.8 MiB | 83.1% less memory held after one second idle. |
| Two-hour camera session, highest sampled controller footprint · buffer change `9d6901d` | 249.7 MiB | 88.1 MiB | 64.7% lower peak. Relay peak increased from 36.3 to 40.9 MiB. |

### How to read those numbers

- **4K still.** Replacing a 1,000 FPS resampling grid removed excessive intermediate work on a generated HDR clip. Each configuration ran once. With two filter threads the same change gave 4,255 → 311 MiB and 2.20 → 0.25 s. All four PNG hashes match. This specific FFmpeg workload is unusually costly. It cannot predict savings across all video jobs.
- **PDF.** Each version processed the same 1,803,200-byte image-heavy file. All 64 outputs reopened at 710,433 bytes. The two checked output renders and text matched each other. Compression itself is lossy. Moving the Quartz filter to a short-lived helper increased the median from 33.29 to 86.43 ms. Child RSS and parent physical footprint are different measures and cannot be summed as a simultaneous peak.
- **Voice.** Each revision processed thirty generated 20-second stereo samples through the offline preview controller. A substitute held the WAV without playing it. This measures retained memory and says nothing about microphone quality or real-time playback.
- **Camera.** The controller recycled consumed input buffer space. A local relay and MJPEG reader handled generated H.264 at 2 FPS with bursts to 30. The controller started and ended at 86.8 → 202.1 MiB before the change and 85.4 → 86.2 MiB after it. Controller CPU time rose from 163.5 to 166.3 s. The longest delivery gap was 551 then 559 ms. Each test ran once to its two-hour limit. [Long-run samples](data/camera-duration.json)

All memory units use 1 MiB = 1,048,576 bytes. The historical data retain the original experiment labels. For PDF, `baseline` and `v8` are the in-process and helper runs. For voice, `original` and `project` are the earlier and later preview controllers. Short revision IDs here identify the local history used for the tests.
