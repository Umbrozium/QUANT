# Exporting files and organizing a large folder

[Overview](benchmarks.md) · [Input and engine hashes](data/media-protocol.json) · [36 outputs and timings](data/media-results.json) · [Timing summary](data/media-summary.json) · [Source checks](data/media-source-check.json)

## Build 12 and the original engine, six jobs

Every job produced a file in its own output folder. **For each task, the six outputs from Build 12 and the original engine matched byte for byte.** This makes the output quality comparable for these inputs. It does not imply identical results on arbitrary files.

| Job | Build 12 | Original 1.25 on macOS |
| --- | ---: | ---: |
| Resize a 15.4 MP PNG to 1,600 px | 257 ms | 260 ms |
| PNG → JPEG using Convert | 6.934 s | 7.176 s |
| JPEG → PNG | 140 ms | 133 ms |
| PNG → JPEG using Mega Converter, normal | 514 ms | 484 ms |
| Photo → single-page A4 PDF | 652 ms | 638 ms |
| Compress 8 s of 1080p video | 713 ms | 642 ms |

Medians are from three runs per cell. The 3 ms resize difference is too small to treat as a dependable advantage. Build 12 took about 71 ms longer on the video job in this series. PDF times ranged from 498–668 ms for Build 12 and 633–642 ms for the original. The two JPEG commands produce different files. Compare across a row only.

### What ran

One Apple M4 Pro Mac ran arm64 release engines targeting macOS 15 on macOS 27.3.1. The Build 12 column uses the exact Rust helper from the package (`b4fe47c`). [Original QUANT 1.25.0](https://github.com/noqter/QUANT/commit/a02497c606b4b1e39222a0539a49b61e6e3a9e15) uses a small command-line caller for the existing Rust job function. The caller and helper add different startup and result-handling costs. The original column represents shared code compiled on macOS, with no Windows desktop performance claim. The PDF task measures Mega Converter’s image-to-PDF job. The separate native Documents & PDF workflow is covered by the [integration tests](checks.md).

The inputs were a generated detailed 4,800 × 3,200 PNG, its JPEG version and an eight-second 1,920 × 1,080 H.264 motion clip at 24 FPS with AAC. Both engines read the same files, used the same staged FFmpeg and ffprobe binaries where applicable, and wrote to fresh directories on the same drive. Runs were interleaved. The timer covered process creation, engine work and return. Validation ran separately. Input digests were checked after the runs.

| Output | Dimensions or content checked | File bytes |
| --- | --- | ---: |
| Resized PNG | 1,600 × 1,067 | 2,647,721 |
| Converted JPEG | 4,800 × 3,200 | 5,786,415 |
| Converted PNG | 4,800 × 3,200 | 25,216,884 |
| Mega Converter JPEG | 4,800 × 3,200 | 2,042,536 |
| PDF | One landscape A4 page, 4,800 × 3,200 embedded image, rendered page checked | 2,043,252 |
| Video | H.264, 192 frames, 24 FPS, 8 s, AAC present, video SSIM 0.982506 against input | 2,483,888 |

Images were decoded and sampled. Video was probed and decoded for structural similarity. File hashes cover audio bytes but do not evaluate listening quality. Quality metrics for duplicate output hashes were reused. The [machine-readable results](data/media-results.json) identify each run, revision, return code, output hash and validation.

### CPU and memory

| Job | Build 12 CPU | Original CPU |
| --- | ---: | ---: |
| Resize | 253 ms | 256 ms |
| Convert to JPEG | 6,908 ms | 7,125 ms |
| Convert to PNG | 137 ms | 129 ms |
| Mega Converter JPEG | 508 ms | 505 ms |
| Photo to PDF | 526 ms | 528 ms |
| Video | 2,628 ms | 2,601 ms |

CPU time is the change in cumulative child user and system time around a single serial command, including the timing wrapper. It can exceed elapsed time when several cores work together. The resizing job's median peak physical footprint was 132.6 MiB for Build 12 and 133.3 MiB for the original. For jobs launching FFmpeg, the engine-only peak reported by the timer omits substantial child memory. The [process measurements](load.md) handle this separately.

## Sorting 20,000 files, then undoing the batch

| Stage | Build 12 wall time | Build 12 CPU |
| --- | ---: | ---: |
| Preview | 0.353 s | 0.350 s |
| Move 17,144 selected files | 1.933 s | 1.804 s |
| Undo | 1.635 s | 1.528 s |
| Full sequence | 3.903 s | 3.682 s |
| Process peak RSS | 96.6 MiB | — |

The full-sequence wall times ranged from 3.878–3.966 s. Whole-sequence medians use the sum in each trial, so adding individual medians may give a different result.

An optimized native test program executed the production Swift sorter, file checks, move and undo routines against one local APFS tree. The workload used small, nonempty files with photo, movie, music, document, design, archive, unmatched and temporary extensions, seven existing destinations, a nested sentinel, a hidden file and a symlink. Three trials ran. Setup, validation, process launch, UI and progress painting were outside the stage timers.

Each run selected 17,144 files. The selected classifications, restored paths, content hashes and empty undo journals were checked after each run. These figures apply to local moves with mixed filesystem caches. Copying large files across volumes is a different task. The original has no equivalent native Mac sorter. [Three raw observations](data/sorting.jsonl)
