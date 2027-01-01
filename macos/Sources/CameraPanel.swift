import AppKit
import Combine
import QuartzCore
import SwiftUI

private struct BridgeCameraSurface: NSViewRepresentable {
    let feed: BridgeCameraFeed

    func makeNSView(context: Context) -> BridgePreviewView {
        let view = BridgePreviewView(frame: .zero)
        view.bind(feed)
        return view
    }

    func updateNSView(_ view: BridgePreviewView, context: Context) { view.bind(feed) }
}

struct BridgeCameraPanel: View {
    let feed: BridgeCameraFeed
    @ObservedObject private var motion: BridgeMotionCheck
    @State private var activity = 0
    @State private var now = CACurrentMediaTime()

    init(feed: BridgeCameraFeed) {
        self.feed = feed
        motion = feed.motion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                preview
                if let start = motion.started {
                    BridgeMotionTarget(start: start).frame(maxWidth: 250).frame(height: 255)
                }
            }
            Group {
                if let stream = feed.stream, !feed.stalled(at: now) {
                    HStack(spacing: 10) {
                        Text(stream.codec.rawValue).fontWeight(.semibold)
                        Text(stream.dimensions)
                        if let rate = stream.megabits {
                            Text(rate.formatted(.number.precision(.fractionLength(2))) + " Mbit/s")
                        }
                        Spacer(minLength: 0)
                        if let rate = feed.displayed.value(at: now) {
                            Text("Preview \(rate) fps")
                        } else {
                            Text("Measuring preview…")
                        }
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(MacInk.hint)
                    .help("Video received from the phone and frames displayed on this Mac.")
                }
                HStack(spacing: 12) {
                    if motion.started != nil {
                        Button("Cancel test") { motion.cancel() }
                    } else {
                        Button("10s motion test", systemImage: "scope") { motion.begin() }
                            .disabled(feed.preview == nil || feed.stalled(at: CACurrentMediaTime()))
                    }
                    Text("Measures this preview. No video is saved.").foregroundStyle(MacInk.hint)
                    Spacer(minLength: 0)
                }
                .font(.callout)
                if let result = motion.result { BridgeMotionResult(sample: result) }
                if feed.codec == "JPEG", let reason = feed.jpegReason {
                    Label(String(localized: "Using JPEG. \(reason.message)"), systemImage: "info.circle")
                        .foregroundStyle(MacInk.hint).font(.caption).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .onReceive(feed.activityChanged) { activity &+= 1 }
        .task(id: activity) {
            now = CACurrentMediaTime()
            while let delay = feed.nextRefresh(at: now) {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                now = CACurrentMediaTime()
            }
        }
        .onDisappear { motion.cancel() }
    }

    private var preview: some View {
        BridgeCameraSurface(feed: feed)
            .frame(maxWidth: .infinity).frame(height: 255)
            .overlay {
                Group {
                    if feed.preview == nil || feed.stalled(at: now) {
                        Text(feed.preview == nil
                             ? String(localized: "Tap Start on your phone to use the camera.")
                             : String(localized: "Waiting for video. Keep the phone page open."))
                            .multilineTextAlignment(.center).padding()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.black, in: RoundedRectangle(cornerRadius: 8))
                    } else if let stream = feed.stream {
                        HStack(spacing: 8) {
                            Text(stream.resolution).fontWeight(.semibold)
                            if feed.incoming > 0 {
                                Divider().frame(height: 12)
                                Text("Received \(feed.incoming) fps")
                            }
                        }
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .font(.caption.monospacedDigit()).padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                }
                .foregroundStyle(.white).allowsHitTesting(false)
            }
    }
}

struct BridgeMotionResult: View {
    let sample: BridgeMotionSample

    var body: some View {
        HStack(spacing: 14) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(sample.seconds.indices, id: \.self) { i in
                    let count = sample.seconds[i]
                    Capsule().fill(.tint.opacity(count == 0 ? 0.3 : 0.9))
                        .frame(width: 5, height: max(2, 34 * min(1, CGFloat(count) / 30)))
                        .help("Second \(i + 1) · \(count) frames")
                }
            }
            .frame(height: 34, alignment: .bottom)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Frames in each second")
            .accessibilityValue(sample.seconds.map(String.init).joined(separator: ", "))
            VStack(alignment: .leading, spacing: 3) {
                Text(sample.timing).fontWeight(.medium)
                Text(sample.format).font(.caption).foregroundStyle(MacInk.hint)
            }.monospacedDigit().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            QCopyButton(text: sample.summary, title: String(localized: "Copy result"))
                .labelStyle(.iconOnly).help("Copy the measurements without any images or network addresses")
        }
        .padding(12)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A moving target beside the preview makes stutter visible without pointing
/// a camera at a person. Animation exists only during a user-started check.
struct BridgeMotionTarget: View {
    let start: CFTimeInterval

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            let elapsed = max(0, CACurrentMediaTime() - start)
            let seconds = max(0, Int(ceil(BridgeMotionSample.duration - elapsed)))
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Motion test", systemImage: "scope").fontWeight(.semibold)
                    Spacer()
                    Text("\(seconds) s").monospacedDigit()
                }
                Canvas { context, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let radius = min(size.width, size.height) / 2 - 11
                    for i in 0..<24 {
                        let angle = Double(i) * .pi / 12
                        let x = center.x + cos(angle) * radius
                        let y = center.y + sin(angle) * radius
                        let mark: CGFloat = i.isMultiple(of: 6) ? 5 : 2
                        context.fill(Path(ellipseIn: CGRect(x: x - mark, y: y - mark, width: 2 * mark, height: 2 * mark)),
                                     with: .color(.white.opacity(0.65)))
                    }
                    let phase = elapsed * .pi
                    let x = center.x + cos(phase) * radius
                    let y = center.y + sin(phase) * radius
                    context.fill(Path(ellipseIn: CGRect(x: x - 11, y: y - 11, width: 22, height: 22)),
                                 with: .color(.mint))
                    context.draw(Text(String(format: "%04.1f", elapsed)).font(.title2.monospacedDigit().bold()).foregroundColor(.white), at: center)
                }
                Text("Aim the phone at this dot.").font(.callout)
            }
            .foregroundStyle(.white).padding(14)
            .background(Color(red: 0.035, green: 0.115, blue: 0.145), in: RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel("Moving target for the ten-second camera check")
    }
}
