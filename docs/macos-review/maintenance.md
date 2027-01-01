# Maintaining QUANT for Mac

[Release checks](checks.md) · [Screenshots and fixes](changes.md) · [Measurements](benchmarks.md) · [Developer guide](../macos-development.md)

**Start with the change you want to make.** A new download choice belongs in the shared catalog. A change to how a video is covered belongs in the shared engine. When macOS changes its permission screens, the Mac guide can be updated independently.

## Review without a Mac

You can review the design and a real export in a browser. The last step for device-specific behavior still needs someone with the hardware.

| Question | What to open | What to look for |
| --- | --- | --- |
| Did the Mac pick up the new quality options? | [The four settings](../../ui/en.json) and [the Mac menu](../../macos/Sources/OnlinePanel.swift) | Search for `ytvideo` in the catalog. The menu reads the available choices. It switches to a dropdown when there are more than five. |
| Does the export look right? | [Original frame](images/cover-before.png) and [saved frame](images/cover-after.png) | The address is hidden in the copy. The delivery time and progress remain visible. |
| Are the tools reachable? | [English tool list](data/catalog-en.tsv) and [recorded tests](checks.md) | The third column shows which panel opens. The packaged app listed 103 active tools. Opening a tool cannot prove every operation works. |
| Can a change be checked remotely? | [Native macOS](../../.github/workflows/macos.yml), [Windows](../../.github/workflows/check.yml) and [Linux](../../.github/workflows/linux.yml) | Look for results for this exact revision in the PR’s **Checks** tab. A workflow file describes the checks. Only a completed run can show that they passed. |

The proposed Mac workflow asks GitHub to supply both types of Mac. It builds the app, checks the package and runs automated tests. The standard jobs omit optional codecs and models. A separate manual option adds FFmpeg tests on Apple silicon. The Windows job also checks shared rules for links, text, file sorting, conversion and phone pairing.

**When to ask for a Mac test.** A new permission prompt needs a real allow, deny and revoke cycle. Camera and audio changes need a real phone and a listening or viewing check. Ask for the macOS version, app revision and a short recording or sample output. These local results cover Apple silicon. Hosted checks on this revision and hands-on Intel testing are unconfirmed.

## What one update actually took

When [QUANT 1.25](https://github.com/noqter/QUANT/pull/80) added **144p, 240p, 480p and 1440p** to YouTube downloads, the Mac already read the [shared list](../../ui/en.json) through its [catalog reader](../../macos/Sources/Online.swift). There is no second list of YouTube resolutions in Swift.

The targeted Mac follow-up touched **two files, with 11 added lines and 3 removed**. The first changed [how long lists fit](../../macos/Sources/OnlinePanel.swift). The second [updated a test](../../tests/mac_engine.rs) that still expected 480p to fail. It now checks the actual 480p limit and rejects an invalid choice. This count covers that adjustment alone, recorded as `8304ca7` in the local development history. The complete update included a merge, new features and more tests, detailed below.

## One change from screen to file

| Original at 1 second | Export at 1 second |
| --- | --- |
| ![Sample delivery showing an invented address](images/cover-before.png) | ![Export with the address covered and the arrival time visible](images/cover-after.png) |

1. The [Mac video editor](../../macos/Sources/VideoCover.swift) turns a dragged rectangle into four coordinates relative to the image. The [media service](../../macos/Sources/Media.swift) submits them to QUANT.
2. The [shared Rust engine](../../src/engine.rs) validates the rectangle and creates the video filter. The `cover_filter` function matches [upstream 1.25](https://github.com/noqter/QUANT/blob/a02497c606b4b1e39222a0539a49b61e6e3a9e15/src/engine.rs#L720) byte for byte. A future change to that filter has one implementation to review. Mac preview geometry and the rest of the export path still need tests.
3. I sent a synthetic two-second clip with a moving progress indicator through the packaged Build 12 helper. The address was covered in all 24 decoded frames. Three reference regions remained visible. The original file kept its checksum. [Frame checks and file hashes](data/cover-check.json)

This example exercised the packaged exporter directly. It did not simulate a person dragging the rectangle. Separate [Mac editor tests](../../macos/Tests/VideoCoverTests.swift) check dragging in either direction, rotation, blur, multiple areas and saving a new copy. Covers stay fixed in the picture. Someone hiding moving information must check the entire result.

## Where to start in the code

The proposal is large. The source change from `a02497c` to `b4fe47c` spans **211 paths**, before the review documents. Of those, **183 are new and 28 modify existing files**. The new `macos/` directory holds 163 paths, including 37 under `macos/Tests/`. A small count of modified files does not establish a small impact.

| Review first | Why it matters |
| --- | --- |
| [Engine](../../src/engine.rs), [download planner](../../src/engine/download.rs), [build settings](../../Cargo.toml) and [generated tables](../../build.rs) | Changes here can affect existing platforms. Start with common behavior and the Windows and Linux test results. |
| [Phone page](../../ui/mobile.html) and [bridge](../../ui/bridge.cjs) | The phone client is shared. Check a normal phone session alongside Mac mode. |
| [Mac entry point](../../src/mac_main.rs), [Swift caller](../../macos/Sources/SharedEngine.swift) and [job tests](../../tests/mac_engine.rs) | These files show what the Mac sends to Rust and what the app accepts in return. |
| [Mac screen selection](../../macos/Sources/Router.swift) and [permission guide](../../macos/Sources/QuickGuide.swift) | Changes to navigation or permission wording can stay within the Mac interface. |

**One panel can serve many tools.** The [catalog export](data/catalog-en.tsv) groups 24 media tools, 16 downloads and 13 image tools into three panels. The other 50 tools use 16 more. A common control can be fixed in its panel once. Individual tools can still need distinct behavior. When a tool is added, the [catalog test](../../macos/Tests/CatalogTests.swift) checks for a missing panel or icon. [Catalog input tests](../../macos/Tests/CatalogContractTests.swift) also exercise duplicate IDs, invalid options and incorrect defaults.

## Three ways to build a Mac app

| Proposal | Starting point | What carries over | Work to maintain |
| --- | --- | --- | --- |
| [#70](https://github.com/noqter/QUANT/pull/70) · `43da8ad` | The Linux egui front end, with Mac services | Linux UI changes and common Rust logic | Mac services and changes to the shared Linux interface |
| [#71](https://github.com/noqter/QUANT/pull/71) · this revision | SwiftUI and AppKit on the Mac | QUANT's catalog, icons, format options, portable engine and phone infrastructure | Mac controls, language strings, native services, and the contract with Rust |
| [#72](https://github.com/noqter/QUANT/pull/72) · `87c743d` | The original desktop UI compiled for macOS | Existing desktop controls and Rust behavior | Replacing Windows-specific services, platform integration and state compatibility |

Sharing the desktop UI is attractive when screens change often. A separate Mac UI makes sense when native keyboard handling, system sheets, assistive controls and access management justify maintaining a second set of views. These are engineering choices. The table summarizes the designs described in the three proposals.

## What stays shared

~~~mermaid
flowchart LR
  Catalog["QUANT catalog, icons and format choices"] --> Routes["103 Mac tool routes"]
  Routes --> Panels["19 SwiftUI panel families"]
  Panels --> Service["Mac services and permission checks"]
  Panels --> Job["Structured job request"]
  Job --> Engine["Bundled Rust helper"]
  Engine --> Shared["QUANT media and download logic"]
  Shared --> Output["Files and job results"]
  Service --> Output
~~~

Each tool has a stable ID. A panel family groups related interactions. For example, Recording and Clipping share a recording panel, while Record Voice and Voice Changer share an audio panel. A family can contain multiple controllers and specialized views. Screen counts alone cannot predict maintenance hours. Compare the [English](data/catalog-en.tsv) and [German](data/catalog-de.tsv) exports from the packaged app.

For a new conversion option, start with the shared catalog and engine. Check that the existing Swift panel can display it and that the job sent to the engine represents it correctly. For a new tool, map its ID to a family, supply Mac behavior and translations where needed, then test routing, cancellation and output. See [adding a tool](../macos-development.md#add-a-tool-or-change-an-existing-one).

## What happened when 1.25 landed

The short revision IDs below describe local development before packaging. The two-file example above is part of this wider change. The compact review history groups the tested files into a single source snapshot after the integration commit. Its Git tree before adding this review directory is `de2304e2bc5b62ed5b59b81c1b8808205ed35313`. The source archive and build remain unchanged.

[Upstream #80](https://github.com/noqter/QUANT/pull/80) at `a02497c` changed 23 files (+678 / −138). The integration and subsequent feature work had different scopes.

1. **Integration.** Combining the public #71 head `2b991d2` with 1.25 conflicted in one file, `src/engine.rs`. The integration resolved the interaction between video covers and the existing export path. The merge on the later native branch was `de60b84`. Its remerge diff touches that single file (+34 / −38, including conflict markers removed). This does not measure person-hours.
2. **Feature work.** From the previous native build `3fc89b5` to `b4fe47c` there were 13 first-parent commits including the merge. The `macos/` diff is 28 files (+1,600 / −371). Within that, `macos/Sources/` is 17 files (+1,066 / −313). This wider range includes the permission guide, translations, tests and documentation. The merge alone made no change below `macos/`.

| Example | What carried over | Additional work in the native port |
| --- | --- | --- |
| Four extra video download limits | Catalog entries and selection rules | A test rejected 480p. The expanded list needed a menu. |
| Video covers | Rust applies the masks and exports the clip | Map draggable rectangles to video coordinates, handle rotation and test the saved frame. |
| Favorite folders | The upstream behavior provided a specification | Keep existing favorites during migration, store the folders and build Mac controls. |
| Image collections to PDF | Common feature and expected order | Update native PDF writing, page size, orientation and compression controls. |
| Closing the last window | The Windows preference serves a different lifecycle | This alpha still quits and ends active sharing. |

There is no reliable time sheet for the port. The most useful future checks are a catalog diff, the shared engine tests, a native routing run and one actual export for each changed job type. The [build and test guide](../macos-development.md#verification) lists the commands.
