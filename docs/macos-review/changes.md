# Changes in the current macOS proposal

[Benchmarks](benchmarks.md) · [Integration notes](maintenance.md) · [Technical checks](checks.md)

## QUANT 1.25

- Organize starred tools into named Favorites folders. Removing a folder keeps its tools starred.
- Cover fixed areas of a video from Video frame and save a separate copy. The areas stay in place throughout the clip. Use opaque cover for sensitive content and inspect the whole result. [See a sample before and after export](maintenance.md#one-change-from-screen-to-file).
- Combine images into one PDF, choose the sheet size and orientation, and adjust compression DPI.
- Show allocated size in Disk Map when requested. Shared storage can be counted more than once.
- Offer 144p, 240p, 480p and 1440p YouTube limits alongside the existing choices. The source determines which resolution is available.
- Adjust the glass tint and keep the selected appearance visible in navigation.

## macOS improvements

- Start with a guide that explains permissions individually and checks again after returning from Settings. Opening a tool or granting access does not approve a phone session.
- Preserve Display P3 colors through image effects and retain straight color values in compatible lossless PNG and WebP conversions. WebP still converts wide colors to sRGB.
- Keep video and audio aligned when changing speed or repeating clips. Select the frame held at the requested time and preserve compatible HEVC video when removing audio.
- Export the first compatible text subtitle when a graphic subtitle comes first. Warn about metadata and track limits before making a fast Library cut.
- Preserve local links and bookmarks when merging PDFs where possible. Reject incomplete downloads before opening them in the PDF reader.
- Keep QR and shared clipboard edits byte accurate, including visually equivalent Unicode spellings. Large text previews and edits use bounded pages.
- Stage exports privately and protect existing files. Report completed files if a batch stops. Recovery and restore check for changed destinations before publishing.
- Reduce memory retained by repeated voice previews and PDF compression. Short media jobs report completion sooner. The PDF helper adds some time to each compression.
- Use the shared catalog and engine for options, formats, link handling and media work. Keep the available speed choices aligned with the catalog.

## Credits and first launch

Thank you, @pytrck. Trying the interactive onboarding in [#72](https://github.com/noqter/QUANT/pull/72) gave me the idea for the native guide in this PR. It centers on the access needed by each feature. Request one permission at a time, return from System Settings to check it, or defer the entire setup. When several app copies exist, Show in Finder identifies the running copy.

![Native access setup with simulated pending permissions](images/permissions.png)

The three rows are screen and system audio, pointer control and microphone. Other requests appear when the relevant feature needs them. Access checks are separate from phone approval and from actually starting capture. [Step-by-step setup](../macos.md#first-launch)

## Camera and long sessions

- Let the phone adjust quality and resolution as the connection changes, with H.264 up to 1080p and a JPEG fallback. Display the incoming dimensions and payload rate alongside the preview.
- Bound retained input buffers during prolonged sessions. Retry transient drawing failures and preserve a rotated image when the sender is busy.
- [Camera evidence](camera.md) covers generated video, simulated connections and local relay checks.

## Example of a native tool

![QUANT Color contrast with the built-in sample text and the calculated WCAG checks](images/contrast.png)

The catalog and Color contrast images show the Build 12 SwiftUI content at 1050 × 760 points, rendered offscreen in English using the standard sample colors. The first-launch illustration uses the same native guide with simulated pending states. No desktop contents or real permission grants appear in these images.

## Scope of the earlier checks

The [historical comparisons](history.md) used several earlier revisions and synthetic inputs. The release report identifies which tests ran again on the current candidate. Physical devices, live providers and older macOS releases still need their own checks.
