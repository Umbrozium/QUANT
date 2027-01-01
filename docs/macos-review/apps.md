# Launch, idle and installed size

[All benchmarks](benchmarks.md) · [Warm launches](data/windows-warm.json) · [First-use profiles](data/windows-fresh.json) · [File manifest](data/bundles.json)

I ran the **Build 12 release app** on one Apple M4 Pro, 12 CPU cores, 24 GiB RAM, macOS 27.3.1 (26C91), on AC power. The test target was Apple silicon. The system reported a nominal thermal state at both ends of all recorded runs. Normal desktop processes, including existing instances of QUANT, remained open. The test used new processes and private home folders. It did not control the entire machine.

QUANT 1.25.0, Alpha 3.4 Build 12, came from `b4fe47ce95c593990f445efd9f037edda6d59890`. The unchanged native release package targeted macOS 15.

## When a window appears

| Metric | Build 12 |
| --- | ---: |
| New profile, onboarding visible, four launches | 364 ms (359–382) |
| Configured launch, six launches | 319 ms (287–369) |
| Reboot-cold launch | Unmeasured |

Each sample launched a new main executable directly from its bundle. Wall time starts immediately before process creation and ends when the system's window list first shows an on-screen layer-zero window for that PID with positive alpha and bounds of at least 310 × 270 points. A roughly 3 ms wait separates polling calls. Including the window query, the last polling interval was 4.85–10.31 ms for configured launches. No desktop pixels were captured. Time to a usable first frame or a completed user command can be longer.

The configured series ran first, followed by new private profiles. The controller requested activation after detecting the first window. Configured launches used English Classic mode at normal size, with no active tools or phone sessions. Their windows settled at 865 × 720 points. All six configured launches exited normally. With the setup sheet open, each of the four disposable first-use processes needed the harness's termination fallback after a two-second wait. The harness recorded −15 after sending SIGTERM. This happened **after** the timed observation. Normal first-run dismissal warrants a separate check. This result is not evidence of a launch crash.

A new profile describes the first experience on a warm filesystem. It does not model a cold disk, first installation or Gatekeeper assessment.

## Leaving Tools open

| Main process | Build 12 |
| --- | ---: |
| Physical footprint, median | **41.9 MiB** (41.81–42.20) |
| Resident set size, median | 108.2 MiB |
| Median of lifetime peak footprints through idle | 42.2 MiB |
| Idle CPU, one core = 100% | **0.022%** (0.015–0.026%) |
| Interrupt wakeups in 15 seconds | 10.5 |
| Process energy counter change over 15 seconds | 0.69 mJ (0.37–0.85) |

The physical footprint and resident set size are distinct ways macOS accounts for memory. They should not be added together. The main process used little CPU during these samples. The short energy samples exclude the display, system services and other processes and cannot establish battery life.

The first four configured launches each settled for three seconds and then ran for 15 seconds. The collector sampled macOS `proc_pid_rusage` v6 about every 250 ms. Physical footprint and resident memory are medians within each run followed by a median across runs. CPU uses the change in user plus system time divided by measured wall time. Energy uses the change in `ri_energy_nj`. Wakeups use `ri_interrupt_wkups`. No other large, visible normal window was ahead of the sampled one at any idle rank check. The last two launches only measured startup. The lifetime peak includes startup and can be transient.

Raw counter arrays are ordered as CPU seconds, physical MiB, resident MiB, joules, interrupt wakeups, lifetime peak physical MiB, page-ins and instructions. Window arrays are width, height and count of qualifying windows in front.

## What occupies disk space

| Logical bytes expressed in MiB | Build 12 |
| --- | ---: |
| App, engine, resources, notices and signatures after exclusions | 11.22 |
| Helper files including FFmpeg libraries | 260.94 |
| Bundled audio separation models | 50.05 |
| **Complete measured bundle** | **322.21** |
| Without the separate model files, by subtraction | 272.16 |

The two model files account for 50.05 MiB of the measured bundle. The last row subtracts only their file sizes. These figures sum regular-file lengths and exclude symlinks. APFS allocation, ZIP compression, caches and optional external programs can change the space users see.
