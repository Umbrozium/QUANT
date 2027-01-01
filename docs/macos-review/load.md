# How much memory did the actual export use?

[Benchmark overview](benchmarks.md) · [File jobs and quality](processing.md) · [12 observations](data/sampled-results.json) · [Per-case summaries](data/sampled-summary.json)

A single-process measurement of the video job showed about 1–2 MiB for the command-line engine. Most work happened in FFmpeg. We ran a second pass that followed the engine and its child process together. **Build 12 and the original engine each reached about 373–374 MiB** in these cases, with little separation in observed energy.

| Median of three trials | Build 12 | Original 1.25 on macOS |
| --- | ---: | ---: |
| Photo → A4 PDF, peak combined physical footprint | 373.0 MiB | 373.0 MiB |
| Photo → A4 PDF, observed energy | 3.16 J | 3.17 J |
| 1080p video, peak combined physical footprint | 372.8 MiB | 373.6 MiB |
| 1080p video, observed energy | 14.43 J | 14.40 J |

The video energy ranges were 14.35–14.90 J for Build 12 and 14.32–14.41 J for the original. These observations do not establish an energy winner. The jobs performed identical work on the same host and all output hashes matched the first pass.

## Reading the counters

The second series reused the release engines, callers, helper files and generated inputs from the [timed series](processing.md). A separate collector enumerated the job process and its descendants and read macOS process resource counters with a five-millisecond sleep between scans. Queries add time. The [observed median interval](data/sampling-protocol.json) was 7.57 ms across 946 intervals. Median sample counts ranged from 67 to 95 per job type and engine. At each scan the collector added the current physical footprints and kept the highest sum. This avoids summing individual peaks observed at different times.

Both the engine and FFmpeg appeared together in all 12 jobs. One process query failed during the third original video sample. No scans were truncated. Brief peaks and very short-lived processes can be missed. Energy sums the last observed cumulative counter for each process identity. It is a lower bound for observed process work, excludes the rest of the system, and does not measure power at the wall. The GUI was outside these job tests. Its idle memory should not be added to construct a supposed simultaneous whole-app peak.

Sampling affects timing, so the two passes stay separate. The second PDF series took 506 ms for Build 12 and 486 ms for the original, compared with 652 ms and 638 ms in the first. Video timings were 707 ms and 645 ms in the second series.
