import SwiftUI

/// Examples complement the inline controls. Keep the tool's requirements and
/// option validation in its own panel, so these notes never decide what runs.
extension MacTool {
    var example: LocalizedStringKey? {
        switch id {
        case "mega":
            "To make MP4 copies, add two videos and choose MP4. A batch offers only formats shared by all inputs. If a subtitle file narrows the list, convert it separately."
        case "frame":
            "To extract a picture just before a cut at 12 seconds, try 11.99. Move back one step if the scene has already changed. The end of the picture track can come before the end of the sound."
        case "gif":
            "Try three seconds for a short loop. To start later in the video, trim a copy in Library first. Check the join between the last and first pictures and the file size before sharing."
        case "fit":
            "To meet an attachment limit, choose a video and set a target slightly below the limit. Check the exported size in Library before sharing it."
        case "silence":
            "Start with Low on a short interview. Listen for quiet word endings and pauses between speakers. If too much room noise remains between sentences, try Medium."
        case "normalize":
            "For two spoken clips at different levels, try the same target on both. Compare them at one playback volume. Very short clips and steady noise may be too difficult to measure."
        case "voicesplit":
            "For an interview, try Stereo dialogue if the voice is equally loud on both sides. Other centered sounds may come through. For a voice on one side, try Spleeter with Voice and background. It needs local models. Listen to both tracks."
        case "reframe":
            "Choose Follow motion on a short landscape video and check the vertical crop at each cut. Background movement can affect the crop. Try Center if the subject is missed."
        case "paper":
            "Add a cover and an appendix. Choose Merge into one PDF and use the arrows to put the cover first. When merging multiple forms, choose Make PDF forms read-only. Check the fields in the saved copy."
        case "capture":
            "For a short demo, choose a window and turn the pointer on. Make a few seconds of test video, stop and check the sound before recording a longer take."
        case "clipping":
            "Start buffering before the event. To keep the last few seconds available while using other tools, turn on background clipping before you start. Use Clips in the menu bar to save or stop."
        case "screenshot":
            "For one window, turn off Save PNG and Copy to clipboard, then choose Select area or window. Check the preview for private details before saving or copying it."
        case "ocr":
            "Try a screenshot with large, sharp text. Open the image and compare the result with the original before copying names or numbers."
        case "translate":
            "Choose a source and target language, then select a short line on screen. macOS may ask to download a language. Use a still area to avoid repeated changes."
        case "wificam":
            "Choose OBS for a Browser source or LemurCam for calls. Add QUANT to LemurCam once, then select LemurCam in your video app. Pair your phone and tap Start."
        case "touchpad":
            "Keep typing off while you test the pointer. Pair the phone, check that the codes match, then allow control. If movement is blocked, check the permissions for this copy of QUANT."
        case "speaker":
            "Play something on the Mac. Pair your phone and tap Play in its browser. If you hear nothing, check screen and system audio access on the Mac and the phone’s volume."
        case "wifimic":
            "Pair your phone and allow its microphone. For a call, route the Mac output to an installed loopback device and select it as the microphone in the calling app. Use headphones to prevent feedback."
        case "second":
            "To show one app, choose Window and check the pairing code. Keep the phone page visible. Switching away pauses encoding after a few seconds. Choose Stop on the Mac to end sharing immediately."
        case "phone":
            "Test with a small, non-sensitive item. Local HTTP links are unencrypted. Use a trusted network, share the link only with the intended device and stop when finished."
        case "filelink":
            "Share one file with a trusted device on a private network. The HTTP link is unencrypted. The first download uses up the link even if interrupted. Create a new link to retry."
        case "clipboard":
            "Choose Receive on Mac and start receiving. Compare the code on both devices, then choose Allow once on the Mac. Review the message before copying it. Use a trusted network. HTTP is unencrypted."
        case "mixer":
            "Start audio in one app and find it here. Mix that app at a lower volume first. Stop mixing to return it to its original output."
        case "voice":
            "For live effects, select a microphone, choose a virtual cable and click Start sending. Select the same cable as input in the other app. For a file, preview the effect before exporting. AI processing uses your local server."
        case "narration":
            "Choose Measure gain and speak at your usual distance for five seconds. Include a short pause. Review the suggestion, then choose Apply gain and make a short test recording."
        case "microphone":
            "Select a microphone and speak at your normal distance. Watch the peak meter and lower the gain if it clips. Use headphones for monitoring."
        case "display":
            "Choose a familiar photo and compare the two rows. Try a temporary preview, then decide whether to apply it to the display. A preset stores slider values."
        case "sorter":
            "Try sample copies in a new profile. Send pdf files to Work/Invoices and group them by month. Put a rule to skip drafts first. Review each destination before moving files. Keep the history to undo a move."
        case "disk":
            "Scan a single folder first. Open a large block to see which files use space. Reveal the item in Finder to inspect it before deciding what to keep."
        case "duplicate":
            "Start with exact copies. If you also look for similar photos or videos, compare them in Finder. Two similar images can be different edits worth keeping."
        case "restore":
            "Open the Trash in Finder and use File → Put Back. To restore a backup instead, choose the source items and a destination, then copy. Check the copies before changing the originals."
        case "uninstall":
            "Inspect an app and reveal related files in Finder first. Other apps may still need them. Moving the app to the Trash is a separate step."
        case "clicker":
            "Try Keyboard in a blank document. Choose E, set one press per second and Stop after to 3. Press Start and click in the document during the countdown. Hold Control to stop early."
        case "antiscreenshare":
            "Try the cover before your meeting and verify the result from a second device. A separately shared window can still be visible."
        case "netcheck":
            "Pause large downloads, then run one test near the router and another at your desk. This measures the Mac’s internet connection. A phone streaming locally to QUANT uses a different path."
        case "limiter":
            #if QUANT_EXPERIMENTAL_LIMITER
            "One file needs no approval. For one app or this Mac, choose Allow for this session to start more limits without another prompt. Leaving the tool stops the limit. End approval closes the helper."
            #else
            "For a single file, paste a direct HTTPS link. With the optional network filter, choose an app or this Mac, start the limit and begin a new transfer."
            #endif
        case "jpeg":
            "On a large picture, use Compare detail on small colored text before saving. For a screenshot with sharp edges, choose PNG in Convert image. JPEG can soften colored edges even at a high quality setting."
        case "cutout":
            "Try a photo with one clear subject. Switch the preview between white and black to check hair and fine edges. These backgrounds stay out of the exported image."
        case "qr":
            "Try a short link, then scan the preview on another device. Check the destination before printing the saved PNG. Anyone who can see the code can read its contents."
        case "contrast":
            "Check the text and background colors together. For normal text, aim for a ratio of at least 4.5 to 1. Change one color until the AA row passes."
        case "json":
            "Paste a compact JSON object and choose Pretty print to inspect its nesting. Choose Minify to remove optional spacing. The input stays on this Mac."
        case "epoch":
            "Choose seconds for 1700000000 or milliseconds for 1700000000000. Both values refer to the same instant."
        default:
            if panel == .online {
                "Paste a public link to media you have permission to save. Choose a quality when available. Sites can change their formats or require sign-in."
            } else {
                nil
            }
        }
    }
}

struct ToolHelpButton: View {
    let example: LocalizedStringKey
    @State private var visible = false
    @State private var hovered = false

    var body: some View {
        Button { visible.toggle() } label: {
            Image(systemName: "questionmark.circle").font(.system(size: 16))
                .frame(width: 34, height: 34).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.primary.opacity(hovered ? 0.075 : 0), in: Circle())
        .onHover { hovered = $0 }
        .keyboardShortcut("/")
        .accessibilityLabel("How to use this tool")
        .help("How to use this tool (⌘/)")
        .popover(isPresented: $visible, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Try this", systemImage: "lightbulb").font(.headline)
                Text(example).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            .padding(18).frame(width: 326, alignment: .leading)
        }
    }
}
