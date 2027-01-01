import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit
import VideoToolbox

enum CaptureAudio: String, CaseIterable {
    case none = "None"
    case system = "System audio"
    case microphone = "Microphone"
    case both = "System + microphone"

    var usesSystem: Bool { self == .system || self == .both }
    var usesMicrophone: Bool { self == .microphone || self == .both }
}

// Physical key positions, shared by replay and recording. No registration when disabled.
enum CaptureSaveKey: String, CaseIterable {
    case s = "S", r = "R", c = "C", off

    var code: UInt32? {
        switch self {
        case .s: UInt32(kVK_ANSI_S)
        case .r: UInt32(kVK_ANSI_R)
        case .c: UInt32(kVK_ANSI_C)
        case .off: nil
        }
    }

    var chord: String? { code == nil ? nil : "⌃⌥⌘" + rawValue }
}

enum CapturePhase: String {
    case idle = "Ready"
    case picking = "Choose a source in macOS"
    case starting = "Starting capture…"
    case running = "Capturing"
    case stopping = "Finishing capture…"
}

// Background continuation belongs to the current replay session. A pending
// picker, a starting stream, and a recording never keep the app open.
struct CaptureContinuity {
    var replay = false
    var optedIn = false

    func keepsRunning(in phase: CapturePhase) -> Bool {
        replay && optedIn && phase == .running
    }

    func canStop(in phase: CapturePhase) -> Bool {
        phase != .idle && phase != .stopping
    }

    func stopsWhenLeaving(in phase: CapturePhase) -> Bool {
        canStop(in: phase) && !keepsRunning(in: phase)
    }

    func canSave(in phase: CapturePhase, buffered: Int, saving: Bool) -> Bool {
        replay && phase == .running && buffered > 0 && !saving
    }
}

struct CaptureSettings {
    static let longHistory = 120
    static let replayHistories = [5, 10, 15, 30, 45, 60, longHistory]
    var window = false
    var cursor = true
    var maxEdge = 1920
    var fps = 30
    // Screen-only capture should not include system audio without an explicit choice.
    var audio = CaptureAudio.none
    var history = 30
    var limitMinutes = 0
    var saveKey = CaptureSaveKey.s

    // Keep two minutes within the same media budget on typical sources.
    // The byte ceiling always wins, including for high-rate audio.
    static let longEdge = 1280
    static let longPixels = 1280 * 720
    var longReplay: Bool { history == Self.longHistory }
    var replayFrameRate: Int { longReplay ? min(fps, 30) : fps }

    @MainActor func authorizeAudio(requestMicrophone: @MainActor () async -> Bool) async throws {
        try Task.checkCancellation()
        guard audio.usesMicrophone else { return }
        let allowed = await requestMicrophone()
        try Task.checkCancellation()
        guard allowed else {
            throw QError("Allow microphone access in System Settings → Privacy & Security, or choose another audio source.")
        }
    }

    static func message(for error: Error) -> String {
        switch (error as? SCStreamError)?.code {
        case .userDeclined:
            return String(localized: "Screen sharing was denied. Select a source again or check screen recording access in System Settings → Privacy & Security.")
        case .failedToStartMicrophoneCapture:
            return String(localized: "The microphone is unavailable. Check the input device and microphone access, or choose another audio source.")
        case .failedToStartAudioCapture:
            return String(localized: "System audio is unavailable. Check recording access or choose another audio source.")
        default:
            return error.localizedDescription
        }
    }

    func configuration(for filter: SCContentFilter, replay: Bool) throws -> SCStreamConfiguration {
        try configuration(size: filter.contentRect.size, density: CGFloat(filter.pointPixelScale), replay: replay)
    }

    func configuration(size: CGSize, density: CGFloat, replay: Bool) throws -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let limited = replay && longReplay
        (config.width, config.height) = try QShareSource.dimensions(
            for: size, density: density, maxEdge: limited ? min(maxEdge, Self.longEdge) : maxEdge,
            maxPixels: limited ? Self.longPixels : nil)
        config.streamName = replay ? "QUANT Clipping" : "QUANT Recording"
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(replay ? replayFrameRate : fps))
        config.showsCursor = cursor
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.capturesAudio = audio.usesSystem
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = audio.usesMicrophone
        if replay {
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.queueDepth = 5
        }
        return config
    }
}

// Keep the interruption observers alive only for an explicitly started
// capture. A token also invalidates work suspended in a permission request or
// encoder setup before that work can start a stream.
@MainActor final class CaptureLifetime {
    private let notifications: NotificationCenter
    private var observers: QSession.Observers?
    private var current: UUID?

    init(notifications: NotificationCenter) {
        self.notifications = notifications
    }

    func begin(onInterrupt: @escaping @MainActor @Sendable () -> Void) -> UUID {
        end()
        let token = UUID()
        current = token
        observers = QSession.Observers(notifications) { [weak self] in
            guard let self, self.current == token else { return }
            self.end()
            onInterrupt()
        }
        return token
    }

    func check(_ token: UUID) throws {
        try Task.checkCancellation()
        guard current == token else { throw CancellationError() }
    }

    func end() {
        current = nil
        observers = nil
    }
}

// ScreenCaptureKit may announce stream stop before it closes the output. Keep
// the incomplete file out of the library, and publish only a finished movie.
@MainActor final class CaptureRecording {
    private enum Completion {
        case success, failed(Error), timeout
    }

    private let destination: URL
    private let stage: CaptureRecordingStage
    private var outcome: Completion?
    private var waiter: CheckedContinuation<Void, Never>?
    private var finalizing = false
    private(set) var warning: String?
    var finished: Bool { outcome != nil }
    private var startTime: CMTime?
    private var elapsed: CMTime?

    // A selected destination may be a slow or sleeping external disk.
    nonisolated static func prepare(in folder: URL) async throws -> CaptureRecording {
        try Task.checkCancellation()
        let url = try Q.uniqueOutput("Recording", ext: "mp4", in: folder)
        let recording = try CaptureRecording(destination: url)
        try Task.checkCancellation()
        return recording
    }

    nonisolated init(destination: URL) throws {
        self.destination = destination
        stage = try CaptureRecordingStage(output: destination.deletingLastPathComponent())
    }

    private(set) lazy var configuration: SCRecordingOutputConfiguration = {
        let configuration = SCRecordingOutputConfiguration()
        configuration.outputURL = stage.recording
        configuration.outputFileType = .mp4
        configuration.videoCodecType = .h264
        return configuration
    }()

    func markStarted(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        guard startTime == nil, time.isNumeric else { return }
        startTime = time
    }

    func markStopped(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        guard let startTime, elapsed == nil, time.isNumeric, time > startTime else { return }
        elapsed = CMTimeConvertScale(time - startTime, timescale: 600, method: .roundHalfAwayFromZero)
    }

    func complete(error: Error?) {
        resolve(error.map(Completion.failed) ?? .success)
    }

    private func resolve(_ result: Completion) {
        guard !finished else { return }
        outcome = result
        waiter?.resume()
        waiter = nil
    }

    func finalize(started: Bool, timeout: Duration = .seconds(10)) async throws -> URL? {
        guard !finalizing else { throw QError("This recording is already being finalized.") }
        finalizing = true
        if started && !finished {
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.resolve(.timeout)
            }
            await withCheckedContinuation { waiter = $0 }
            timer.cancel()
        }
        let result = try await publish(outcome: outcome, elapsed: elapsed)
        warning = result.warning
        return result.file
    }

    private nonisolated static func needsTail(_ track: AVAssetTrack, until end: CMTime) async throws -> Bool {
        guard let last = track.makeSampleCursorAtLastSampleInDecodeOrder(),
              let edit = try await track.load(.segments).last(where: { !$0.isEmpty })?.timeMapping,
              edit.source.duration == edit.target.duration else { throw QError("Could not verify the video timing.") }
        let offset = edit.source.start - edit.target.start
        // A cursor reports decode duration. On reordered VFR tracks that can
        // extend past the edit, which still caps the visible presentation.
        func endsEarly(_ sample: AVSampleCursor) -> Bool {
            let displayed = sample.presentationTimeStamp - offset + sample.currentSampleDuration
            return (end - min(displayed, edit.target.end)).seconds > 0.075
        }
        // Never delay an earlier B-picture over a later reference picture.
        // Such a track needs its original presentation order and edit list.
        if last.stepInPresentationOrder(byCount: 1) != 0 {
            let tail = track.makeSampleCursor(presentationTimeStamp: edit.source.end) ?? last
            if endsEarly(tail) { throw QError("The encoder reordered the final pictures.") }
            return false
        }
        return endsEarly(last)
    }

    private nonisolated func publish(outcome: Completion?, elapsed: CMTime?) async throws
        -> (file: URL?, warning: String?) {
        var warning: String?
        let original = try stage.recordingIdentity()
        guard let outcome else { return (nil, nil) }
        if case .failed(let error) = outcome { throw error }
        guard original != nil else { throw QError("The recorder did not create a movie.") }
        let staging = stage.recording
        let asset = AVURLAsset(url: staging)
        guard let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0,
              let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
            if case .timeout = outcome { throw QError("The recorder did not confirm a finished movie.") }
            throw QError("The recorder returned a file without a playable video track.")
        }
        // A still screen can leave the movie edit longer than the actual
        // samples. Check in movie time, including the decoder's initial offset.
        let target = max(duration, elapsed ?? .zero)
        let extended = stage.tail
        var source = staging
        // On timeout the writer may still be updating the original file.
        if case .success = outcome, let track = tracks.first {
            do {
                if try await Self.needsTail(track, until: target) {
                    try stage.checkTailAvailable()
                    let writer = try await CaptureMovieWriter(url: extended, recording: asset, end: target)
                    try await writer.finish(start: .zero, end: target)
                    source = extended
                }
            } catch {
                warning = String(localized: "The original recording was saved. Some players may shorten the last still frame. \(error.localizedDescription)")
            }
        }
        var file: URL
        if case .timeout = outcome {
            file = destination.deletingLastPathComponent().appendingPathComponent("Recovered recording-\(UUID().uuidString).mp4")
            warning = String(localized: "macOS did not confirm completion. Check the recovered recording for missing footage.")
        } else {
            file = destination
        }
        for _ in 0..<3 {
            if try stage.publish(source, to: file) {
                if source == extended { stage.removeOriginal(ifUnchanged: original) }
                return (file, warning)
            }
            file = destination.deletingLastPathComponent().appendingPathComponent("Recording-\(UUID().uuidString).mp4")
        }
        throw QError("The output name is already in use. Review the recording in the output folder.")
    }
}

// ScreenCaptureKit delivers raw frames. Keep one surface for static scenes and
// hand every new image straight to VideoToolbox. Only compressed video and PCM
// audio enter the history. No replay data is written to disk before Save.
final class CaptureReplay: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "QUANT.replay.capture", qos: .userInitiated)
    private let history: CaptureHistory
    private let interval: CMTime
    private let historyDuration: Double
    private let audioMode: CaptureAudio
    private let failed: @Sendable (String) -> Void
    private var encoder: VTCompressionSession?
    private var timer: DispatchSourceTimer?
    private var accepting = true
    private var image: CVPixelBuffer?
    private var lastSource = CMTime.invalid
    private var lastHost = CMTime.invalid
    private var lastEncoded = CMTime.invalid
    private var lastKey = CMTime.invalid

    init(width: Int, height: Int, settings: CaptureSettings, automaticIdleFrames: Bool = true,
         progress: @escaping @Sendable (Int) -> Void, failed: @escaping @Sendable (String) -> Void) throws {
        self.failed = failed
        let fps = settings.replayFrameRate
        interval = CMTime(value: 1, timescale: CMTimeScale(fps))
        historyDuration = Double(settings.history)
        audioMode = settings.audio
        history = CaptureHistory(seconds: settings.history, interval: interval, progress: progress)
        super.init()
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { throw QError("Could not start the H.264 encoder (\(status)).") }
        let bitRate = min(14_000_000, max(2_000_000, width * height * fps / 8))
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 3 / 4,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 0.75
        ]
        guard VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            throw QError("This capture size or frame rate is unavailable. Try a smaller size or lower frame rate.")
        }
        encoder = session
        // A caller supplying a synthetic timeline drives advanceIdle itself.
        guard automaticIdleFrames else { return }
        let tick = DispatchSource.makeTimerSource(queue: queue)
        tick.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        tick.setEventHandler { [weak self] in self?.repeatStaticImage() }
        timer = tick
        tick.resume()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard accepting, encoder != nil, sample.isValid else { return }
        if type == .audio || type == .microphone {
            if image != nil { receiveAudio(sample, microphone: type == .microphone) }
            return
        }
        guard type == .screen,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let value = info.first?[.status] as? Int, let status = SCFrameStatus(rawValue: value) else { return }
        switch status {
        case .complete, .started:
            guard sample.dataReadiness == .ready, let image = sample.imageBuffer else { return }
            receive(image, at: sample.presentationTimeStamp)
        case .idle:
            break
        default:
            image = nil
            lastKey = .invalid
        }
    }

    func receive(_ buffer: CVPixelBuffer, at time: CMTime) {
        // A late frame must not replace the image used for subsequent idle frames.
        guard accepting, time.isNumeric, !lastSource.isNumeric || time > lastSource else { return }
        image = buffer
        lastSource = time
        lastHost = CMClockGetTime(CMClockGetHostTimeClock())
        encode(buffer, at: time)
    }

    func receiveAudio(_ sample: CMSampleBuffer, microphone: Bool = false) {
        guard accepting, microphone ? audioMode.usesMicrophone : audioMode.usesSystem,
              sample.isValid, sample.dataReadiness == .ready, sample.presentationTimeStamp.isNumeric else { return }
        history.appendAudio(sample, microphone: microphone)
    }

    private func repeatStaticImage() {
        guard accepting, lastHost.isNumeric else { return }
        let elapsed = CMClockGetTime(CMClockGetHostTimeClock()) - lastHost
        advanceIdle(to: lastSource + elapsed)
    }

    func advanceIdle(to time: CMTime) {
        guard accepting, lastSource.isNumeric, time.isNumeric else { return }
        guard let image else {
            if (time - lastSource).seconds >= historyDuration {
                lastHost = .invalid
                history.clear()
            }
            return
        }
        // A keyframe deadline alone does not mean the window has gone idle.
        // Let the next genuine frame carry that keyframe while motion continues.
        let gap = (time - lastEncoded).seconds
        guard gap >= 2 * interval.seconds else { return }
        if gap >= 0.24 || (time - lastKey).seconds >= 0.75 {
            encode(image, at: time)
        }
    }

    private func encode(_ buffer: CVPixelBuffer, at time: CMTime) {
        guard let encoder, !lastEncoded.isNumeric || time > lastEncoded else { return }
        lastEncoded = time
        let forceKey = !lastKey.isNumeric || (time - lastKey).seconds >= 0.75
        if forceKey { lastKey = time }
        let key = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: buffer, presentationTimeStamp: time,
                                                     duration: interval, frameProperties: forceKey ? key : nil,
                                                     infoFlagsOut: nil) { [weak self] result, _, sample in
            guard let self else { return }
            if result != noErr {
                self.queue.async { self.abort(result) }
            } else if let sample {
                self.history.appendVideo(sample)
            }
        }
        if status != noErr { abort(status) }
    }

    private func abort(_ status: OSStatus) {
        guard encoder != nil else { return }
        shutdown()
        failed(String(localized: "The replay encoder stopped (\(status)). Try a smaller size or lower frame rate."))
    }

    func snapshot() async throws -> CaptureClip {
        try await withCheckedThrowingContinuation { reply in
            queue.async {
                reply.resume(with: Result {
                    guard let encoder = self.encoder,
                          VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) == noErr,
                          let clip = try self.history.snapshot() else {
                        throw QError("No complete frames are available yet. Try again in a moment.")
                    }
                    return clip
                })
            }
        }
    }

    // Freeze first so an already requested save can finish from its snapshot.
    func freeze() { queue.async { self.stopInput() } }
    func close() async {
        await withCheckedContinuation { reply in
            queue.async {
                self.shutdown()
                reply.resume()
            }
        }
    }

    private func stopInput() {
        accepting = false
        timer?.cancel()
        timer = nil
        image = nil
    }

    private func shutdown() {
        stopInput()
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil
        history.clear()
    }
}

// VideoToolbox can return frames from a different thread than the audio queue.
// A snapshot retains its own immutable references while encoding continues.
final class CaptureHistory {
    private let lock = NSLock()
    private let seconds: Int
    private let interval: CMTime
    private let progress: @Sendable (Int) -> Void
    private let byteLimit: Int
    private var video = [CMSampleBuffer]()
    private var audio = [[CMSampleBuffer](), [CMSampleBuffer]()]
    private var bytes = 0
    private var reported = 0

    init(seconds: Int, interval: CMTime, byteLimit: Int = 160 * 1024 * 1024, progress: @escaping @Sendable (Int) -> Void) {
        self.byteLimit = byteLimit
        self.seconds = seconds
        self.interval = interval
        self.progress = progress
    }

    private func size(_ sample: CMSampleBuffer) -> Int {
        sample.dataBuffer?.dataLength ?? sample.totalSampleSize
    }

    private func isKey(_ sample: CMSampleBuffer) -> Bool {
        (sample.sampleAttachments.first?[.notSync] as? Bool) != true
    }

    func appendVideo(_ sample: CMSampleBuffer) {
        lock.withLock {
            let time = sample.presentationTimeStamp
            guard time.isNumeric else { return }
            if let last = video.last, time <= last.presentationTimeStamp { return }
            let key = isKey(sample)
            guard !video.isEmpty || key else { return }
            if video.isEmpty { discardAudio(endingBy: time) }
            video.append(sample)
            bytes += size(sample)
            if key || bytes > byteLimit { prune(at: time) }
            guard let first = video.first else { return }
            let span = time - first.presentationTimeStamp + interval
            let count = min(seconds, max(0, Int(span.seconds)))
            if count != reported {
                reported = count
                progress(count)
            }
        }
    }

    func appendAudio(_ sample: CMSampleBuffer, microphone: Bool) {
        lock.withLock {
            let track = microphone ? 1 : 0
            // Audio can arrive while VideoToolbox is still encoding the first frame.
            if let first = video.first, sample.presentationTimeStamp + sample.duration <= first.presentationTimeStamp {
                return
            }
            if let last = audio[track].last, sample.presentationTimeStamp <= last.presentationTimeStamp { return }
            audio[track].append(sample)
            bytes += size(sample)
            if bytes > byteLimit { prune(at: sample.presentationTimeStamp) }
        }
    }

    // Keep a straddling packet. CapturePCM trims that packet at save time.
    private func discardAudio(endingBy start: CMTime) {
        for track in audio.indices {
            let expired = audio[track].prefix { $0.presentationTimeStamp + $0.duration <= start }
            for sample in expired { bytes -= size(sample) }
            audio[track].removeFirst(expired.count)
        }
    }

    // Drop whole groups from RAM as the window advances. The exact privacy
    // boundary is applied separately when a snapshot is taken.
    private func prune(at time: CMTime) {
        let cutoff = time - CMTime(value: Int64(seconds), timescale: 1)
        var remove = 0
        for i in video.indices.dropFirst() {
            if video[i].presentationTimeStamp > cutoff && bytes <= byteLimit { break }
            guard isKey(video[i]) else { continue }
            // A single incoming frame can exceed an entire quiet group.
            // Account for each group before deciding whether to discard another.
            for sample in video[remove..<i] { bytes -= size(sample) }
            remove = i
            discardAudio(endingBy: video[i].presentationTimeStamp)
        }
        if remove > 0 { video.removeFirst(remove) }
        if bytes > byteLimit {
            // Pathological frame sizes or missing keyframes must not cause unbounded growth.
            reset()
            progress(0)
        }
    }

    func snapshot() throws -> CaptureClip? {
        try lock.withLock {
            guard let last = video.last else { return nil }
            let end = last.presentationTimeStamp + interval
            let cutoff = end - CMTime(value: Int64(seconds), timescale: 1)
            // An MP4 edit list hides earlier samples during playback but leaves
            // their bytes in the file. Only pass in-range, decodable samples to the writer.
            guard let index = video.firstIndex(where: { $0.presentationTimeStamp >= cutoff && isKey($0) }) else {
                return nil
            }
            let start = video[index].presentationTimeStamp
            let sound = try audio.map { track in
                try track.compactMap { try CapturePCM.samples($0, from: start, until: end) }
            }
            return CaptureClip(video: Array(video[index...]), audio: sound[0], microphone: sound[1], start: start, end: end)
        }
    }

    private func reset() {
        video.removeAll()
        for i in audio.indices { audio[i].removeAll() }
        bytes = 0
        reported = 0
    }

    func clear() {
        lock.withLock {
            reset()
            progress(0)
        }
    }
}

// Audio blocks need not align with video frames. Copy just the PCM frames inside
// the clip at both boundaries, including for non-interleaved microphone data.
private enum CapturePCM {
    static func samples(_ sample: CMSampleBuffer, from start: CMTime, until end: CMTime) throws -> CMSampleBuffer? {
        let time = sample.presentationTimeStamp
        guard time < end, sample.numSamples > 0 else { return nil }
        if sample.duration.isNumeric {
            if time + sample.duration <= start { return nil }
            if time >= start && time + sample.duration <= end { return sample }
        }
        guard let description = sample.formatDescription,
              let rate = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee.mSampleRate,
              rate.isFinite, rate >= 1, rate <= Double(Int32.max) else {
            throw QError("The clip has an invalid audio sample rate.")
        }
        let scale = CMTimeScale(rate.rounded())
        let lower = max(0, Int(CMTimeConvertScale(start - time, timescale: scale, method: .roundTowardPositiveInfinity).value))
        let upper = min(sample.numSamples, Int(CMTimeConvertScale(end - time, timescale: scale, method: .roundTowardNegativeInfinity).value))
        guard lower < upper else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard upper - lower <= UInt32.max,
              let slice = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(upper - lower)) else {
            throw QError("Could not allocate the trimmed audio.")
        }
        slice.frameLength = slice.frameCapacity
        try sample.copyPCMData(fromRange: lower..<upper, into: slice.mutableAudioBufferList)
        return try buffer(slice, at: time + CMTime(value: Int64(lower), timescale: scale))
    }

    static func buffer(_ pcm: AVAudioPCMBuffer, at time: CMTime) throws -> CMSampleBuffer {
        let scale = CMTimeScale(pcm.format.sampleRate.rounded())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: scale),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                          makeDataReadyCallback: nil, refcon: nil,
                                          formatDescription: pcm.format.formatDescription, sampleCount: Int(pcm.frameLength),
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result)
        guard status == noErr, let result else { throw QError("Could not create the audio track.") }
        try result.setDataBuffer(fromAudioBufferList: pcm.audioBufferList)
        guard CMSampleBufferSetDataReady(result) == noErr else { throw QError("Could not finalize the audio track.") }
        return result
    }
}

struct CaptureClip {
    let video: [CMSampleBuffer]
    let audio: [CMSampleBuffer]
    let microphone: [CMSampleBuffer]
    let start: CMTime
    let end: CMTime

    // A microphone may be mono at another sample rate. Convert both sources
    // only during a mixed export and place them at their original timestamps.
    func soundtrack() throws -> [CMSampleBuffer] {
        guard !audio.isEmpty, !microphone.isEmpty else { return audio.isEmpty ? microphone : audio }
        let frames = Int(((end - start).seconds * 48_000).rounded())
        guard frames > 0, let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
              let mixed = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let output = mixed.floatChannelData else { throw QError("Could not allocate the clip audio mix.") }
        mixed.frameLength = mixed.frameCapacity
        for ch in 0..<2 { output[ch].initialize(repeating: 0, count: frames) }
        for track in [audio, microphone] {
            var converter: AVAudioConverter?
            for sample in track {
                try autoreleasepool {
                    guard let description = sample.formatDescription, sample.numSamples > 0 else { return }
                    let source = AVAudioFormat(cmAudioFormatDescription: description)
                    guard source.sampleRate.isFinite, source.sampleRate > 0, source.channelCount > 0 else {
                        throw QError("The clip includes an invalid audio format.")
                    }
                    if converter?.inputFormat != source {
                        converter = AVAudioConverter(from: source, to: format)
                        converter?.primeMethod = .none
                        if source.channelCount == 1 { converter?.channelMap = [0, 0] }
                    }
                    let capacity = ceil(Double(sample.numSamples) * format.sampleRate / source.sampleRate) + 32
                    guard capacity < Double(UInt32.max), sample.numSamples <= UInt32.max, let converter,
                          let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(sample.numSamples)),
                          let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)) else {
                        throw QError("The selected microphone format cannot be mixed with system audio.")
                    }
                    input.frameLength = input.frameCapacity
                    try sample.copyPCMData(fromRange: 0..<sample.numSamples, into: input.mutableAudioBufferList)
                    var error: NSError?
                    let status = QPCM.convert(input, using: converter, to: converted, error: &error)
                    guard status != .error, let data = converted.floatChannelData else {
                        throw error ?? QError("Could not convert microphone or system audio.")
                    }
                    let offset = Int(((sample.presentationTimeStamp - start).seconds * format.sampleRate).rounded())
                    guard offset >= 0, offset < frames else { return }
                    let count = min(frames - offset, Int(converted.frameLength))
                    for ch in 0..<2 {
                        for i in 0..<count { output[ch][offset + i] += data[ch][i] * 0.5 }
                    }
                }
            }
        }
        return [try CapturePCM.buffer(mixed, at: start)]
    }

    func save(in folder: URL) async throws -> URL {
        let url = try Q.uniqueOutput("Clip", ext: "mp4", in: folder)
        try await write(to: url)
        return url
    }

    func write(to url: URL) async throws {
        guard let first = video.first, first.presentationTimeStamp == start,
              first.sampleAttachments.first?[.notSync] as? Bool != true,
              [video, audio, microphone].allSatisfy({ track in
                  track.allSatisfy { $0.presentationTimeStamp >= start && $0.presentationTimeStamp < end }
              }) else { throw QError("Clip timing is invalid. No file was written.") }
        let stage = try QExportStage(in: url.deletingLastPathComponent(), access: .ownerOnly)
        let scratch = stage.workspace.appendingPathComponent("clip.mp4")
        let export = try CaptureMovieWriter(url: scratch, clip: self)
        try await export.finish(start: start, end: end)
        _ = try stage.publish(scratch, to: url)
    }
}

// Independently feed each track at the rate AVAssetWriter accepts. This keeps
// slow audio conversion or storage from blocking capture or the main actor.
private final class CaptureMovieWriter: @unchecked Sendable {
    private final class Track {
        let input: AVAssetWriterInput
        let next: () throws -> CMSampleBuffer?
        var finished = false

        init(_ input: AVAssetWriterInput, _ samples: [CMSampleBuffer]) {
            self.input = input
            var iterator = samples.makeIterator()
            next = { iterator.next() }
        }

        init(_ input: AVAssetWriterInput, output: AVAssetReaderTrackOutput, end: CMTime) {
            self.input = input
            // ScreenCaptureKit includes zero-sample timing markers in its files.
            // A one-packet lookahead keeps long recordings out of memory.
            func packet() -> CMSampleBuffer? {
                while let sample = output.copyNextSampleBuffer() {
                    if sample.numSamples > 0 && sample.presentationTimeStamp.isNumeric { return sample }
                }
                return nil
            }
            var pending: CMSampleBuffer?
            next = {
                guard let sample = pending ?? packet() else { return nil }
                pending = packet()
                guard pending == nil, input.mediaType == .video, sample.numSamples == 1,
                      sample.outputPresentationTimeStamp + sample.outputDuration < end else { return sample }
                // Copying with new timing drops the reader's presentation edit.
                // Keep both timestamps on its output timeline to preserve sync.
                var timing = try sample.sampleTimingInfo(at: 0)
                timing.presentationTimeStamp = sample.outputPresentationTimeStamp
                timing.decodeTimeStamp = sample.outputDecodeTimeStamp
                timing.duration = end - timing.presentationTimeStamp
                return try CMSampleBuffer(copying: sample, withNewTiming: [timing])
            }
        }
    }

    private let queue = DispatchQueue(label: "QUANT.replay.export", qos: .userInitiated)
    private let writer: AVAssetWriter
    private var reader: AVAssetReader?
    private var tracks = [Track]()
    private var pending: CheckedContinuation<Void, Error>?
    private var progress = ContinuousClock.now

    init(url: URL, recording: AVAsset, end: CMTime) async throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let source = try AVAssetReader(asset: recording)
        reader = source
        for track in try await recording.load(.tracks) where track.mediaType == .video || track.mediaType == .audio {
            guard let format = try await track.load(.formatDescriptions).first else {
                throw QError("Missing recording format.")
            }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: format)
            if track.mediaType == .video { input.transform = try await track.load(.preferredTransform) }
            guard source.canAdd(output), writer.canAdd(input) else { throw QError("Unsupported recording format.") }
            source.add(output)
            writer.add(input)
            tracks.append(Track(input, output: output, end: end))
        }
    }

    init(url: URL, clip: CaptureClip) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        guard let format = clip.video.first?.formatDescription else { throw QError("Missing video format.") }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        tracks.append(Track(video, clip.video))
        let sound = try clip.soundtrack()
        if let source = sound.first?.formatDescription,
           let description = CMAudioFormatDescriptionGetStreamBasicDescription(source) {
            let channels = min(2, max(1, Int(description.pointee.mChannelsPerFrame)))
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: channels * 96_000
            ]
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: source)
            tracks.append(Track(audio, sound))
        }
        for track in tracks {
            guard writer.canAdd(track.input) else { throw QError("The clip format is unsupported.") }
            writer.add(track.input)
        }
    }

    func finish(start: CMTime, end: CMTime) async throws {
        if let reader, !reader.startReading() { throw reader.error ?? QError("Could not read the recording.") }
        guard writer.startWriting() else { throw writer.error ?? QError("Could not start the MP4 export.") }
        // Both callers use a private folder and validate the file before publication.
        writer.startSession(atSourceTime: start)
        try await withCheckedThrowingContinuation { reply in
            pending = reply
            for index in tracks.indices {
                tracks[index].input.requestMediaDataWhenReady(on: queue) { [weak self] in
                    guard let self else { return }
                    self.feed(self.tracks[index])
                }
            }
            watchProgress()
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? QError("Could not finish the MP4 file.") }
    }

    private func watchProgress() {
        queue.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, self.pending != nil else { return }
            if self.progress.duration(to: .now) >= .seconds(60) {
                self.fail(QError("MP4 export timed out. Check free space and the output folder."))
            } else {
                self.watchProgress()
            }
        }
    }

    private func feed(_ track: Track) {
        guard pending != nil, !track.finished else { return }
        do {
            while track.input.isReadyForMoreMediaData {
                guard let sample = try track.next() else {
                    track.finished = true
                    track.input.markAsFinished()
                    break
                }
                guard track.input.append(sample) else {
                    throw writer.error ?? QError("Could not write a media sample.")
                }
                progress = .now
            }
            if let error = reader?.error { throw error }
            guard writer.status == .writing else {
                throw writer.error ?? QError("MP4 export stopped. Check the output folder.")
            }
            if tracks.allSatisfy(\.finished) {
                let reply = pending
                pending = nil
                reply?.resume()
            }
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        guard let reply = pending else { return }
        pending = nil
        reader?.cancelReading()
        writer.cancelWriting()
        reply.resume(throwing: error)
    }
}
