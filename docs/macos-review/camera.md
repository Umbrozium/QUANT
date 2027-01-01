# Virtual Camera · What arrived, at what cost?

[All benchmarks](benchmarks.md) · [Sender sources](data/sender-sources.json) · [Current test records](data/sender-runs.json) · [Earlier native trials](data/camera-series.csv)

**Build 12 sent 1920 × 1080 H.264 at 28.7 acknowledged FPS in both controlled runs.** The phone software ran in Mac WebKit with generated frames. This test does not predict sustained iPhone or OBS frame rates on a particular Wi-Fi network.

## Current native sender

The updated candidate is `b4fe47c`. The pre-update #71 head `2b991d2` appears in the historical native comparison below.

| Setting | Encoded size | Acknowledged FPS | Payload, Mbit/s | Encode p50 / p95 | Request p50 / p95 |
| --- | --- | ---: | ---: | ---: | ---: |
| 1080p · 20 Mbit/s | 1920 × 1080 | 28.7 / 28.7 | 5.31–5.32 | 9 / 10 ms | 29 / 36–37 ms |
| 720p · 20 Mbit/s | 1280 × 720 | 29.6 / 29.6 | 2.25–2.26 | 5 / 6 ms | 25 / 30 ms |
| Auto · 2 Mbit/s | 404p–720p | 24.3 / 24.5 | 1.19 | 4 / 5.8–6 ms | 37 / 199–209 ms |

FPS entries are the two runs. For latency, p50 is the median and p95 is the time by which 95% of the measured operations completed. A range gives the two runs' spread. Request time starts at the intercepted upload and ends at the simulated response. It includes a modeled 20 ms delay and queueing. Encode time ends at the WebCodecs callback. **Neither measures the time from the phone's lens to the Mac display.**

On the constrained link, Auto varied the frame size. Across both runs, 243 of 493 encoded frames were 720p, 72 were 540p and 178 were 404p. The larger frame size alone does not guarantee a sharper image.

### How did the picture score?

| Separate quality pass | PSNR | SSIM | Samples |
| --- | ---: | ---: | ---: |
| 1080p | 28.655 dB | 0.850 | 12 |
| 720p | 23.719 dB | 0.492 | 12 |
| Auto | 23.309 dB | 0.415 | 8 |

The separate six-second quality pass decoded sampled H.264 frames and compared luminance with the corresponding generated source at 640 × 360. PSNR describes signal error and SSIM measures structural similarity in 8 × 8 windows. The scores include scaling loss. Auto used different resolutions. The small samples describe one detailed moving texture. Real scenes can look different.

### Method

- The production sender and phone page ran at `b4fe47c`. The app code was unchanged.
- A nonpersistent Mac WKWebView used real WebCodecs with a deterministic 1920 × 1080 canvas at 30 Hz. A test harness supplied video dimensions, playback state, frame callbacks, drawing input and a simulated 60 Hz display clock. Hardware encoding was requested where supported but not independently confirmed.
- An in-memory queue serialized application payloads at the specified capacity. It included framing and excluded HTTP and TLS overhead. Aborted uploads can occupy reserved time. Each throughput setting ran twice for ten seconds. Startup counted. The two 1080p runs used the same method in a later session. No JPEG fallback occurred.
- Acknowledged FPS counts frames in completed responses within the window, including batched frames. It is not a request count. No real network, camera, receiver, display or OBS process was in this path. Quality runs were separate to avoid distorting throughput.

## What improved in the native sender before Build 12?

Earlier [#71](https://github.com/noqter/QUANT/pull/71) `2b991d2` already supported H.264. The comparison with **native Build 10** `c9526ef` tested adaptive bitrate and frame sizes, queue limits and recovery. The source honored each version's request, from 960 × 540 in the earlier code to a maximum of 1920 × 1080 later. That compares the default experience, including changed resolution. It does not hold image quality fixed.

| Simulated link | Decoded, confirmed FPS | Longest pause | Payload Mbit/s | Most frequent short edge |
| --- | ---: | ---: | ---: | ---: |
| 7.5 → 2 → 7.5 Mbit/s with pauses | 21.24 → 24.88 | 926 → 317 ms | 4.02 → 2.76 | 540 → 720 |
| 2 Mbit/s with pauses | 8.4 → 24.6 | 1,334 → 386 ms | 1.71 → 0.95 | 540 → 270 |
| 4 Mbit/s steady | 28.7 → 27.6 | 156 → 146 ms | 2.37 → 3.41 | 540 → 720 |
| 7.5 Mbit/s with pauses | 28.1 → 26.8 | 370 → 384 ms | 2.34 → 4.22 | 540 → 1080 |
| 15 Mbit/s steady | 28.6 → 28.6 | 77 → 136 ms | 2.39 → 4.50 | 540 → 1080 |
| 7.5 Mbit/s, HTTP 504 | 19.0 → 24.17 | 445 → 387 ms | 4.76 → 3.86 | 270 → 720 |

**On the varying link, the longest pause fell 65.8%, delivered FPS rose 17.1% and payload fell 31.3%.** On the weakest link the higher rate cost resolution. On a steady 15 Mbit/s link the most common short edge doubled, but payload rose 88% and the longest gap grew.

This earlier WebKit study used a 30 Hz generated source, simulated uploads with 15 ms added delay and ffprobe decoding. Each of six profiles ran five times per version for 6–17 seconds. Each value is the median of the five runs except resolution, which pools encoded sizes across each set of five. The gap is between confirmed batches, excluding startup. Multiple frames may share one timestamp. [60 raw runs](data/camera-series.csv) · [Profiles, timings and size distributions](data/camera-series.json)

## Archived native motion check

On a simulated 4 Mbit/s link, native Build 10 delivered 28.35 distinct confirmed and decoded FPS at 3.345 Mbit/s. The p95 source-to-confirmation age was 119.25 ms. Four runs contributed to the archived motion result. In a separate recovery test, the first response arrived 251 ms after a 1.4 s outage. The harness released queued bandwidth immediately on cancellation.

[Archived medians](data/camera-archive-results.csv) · [Recovery series](data/camera-archive-recovery.csv)

## Receiver latency and duration

An earlier native receiver test fed 90 generated frames at 30 Hz at each of 540p, 720p and 1080p. At 1080p the p95 ages were 6.8 ms at preview, 20.7 ms at the offscreen layer and 12.5 ms at a local MJPEG reader. Those are parallel measurement points inside a local fixture. Do not sum them or combine them with the current sender delays. [Local relay log](data/local-relay.json) · [Two-hour controller memory measurements](history.md)
