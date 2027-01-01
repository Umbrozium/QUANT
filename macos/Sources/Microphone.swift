import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import Synchronization

struct MicTuning: Equatable, Sendable {
    var gain: Float = 0
    var lowCut = false
    var level = false
    var gate = false
    var pitch: Float = 0
    var brightness: Float = 0
    var echo: Float = 0
    var listen = false
    var volume: Float = 25
}

enum MicWAV {
    static func format(channels: AVAudioChannelCount) throws -> AVAudioFormat {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels)
        else { throw QError("Could not configure 48 kHz audio.") }
        return format
    }

    static func requireAvailable(_ url: URL) throws {
        var item = stat()
        guard lstat(url.path, &item) != 0 else {
            throw QError("The destination already exists. Choose another file name.")
        }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// The caller owns a private temporary directory. Never pass a user-entered path.
    static func create(at url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        return try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
    }

    static func verify(_ url: URL, frames: Int64, channels: AVAudioChannelCount) throws {
        let file = try AVAudioFile(forReading: url)
        defer { file.close() }
        guard frames > 0, file.length == frames, file.fileFormat.sampleRate == 48_000,
              file.fileFormat.channelCount == channels, file.fileFormat.commonFormat == .pcmFormatInt16 else {
            throw QError("The recorded WAV could not be verified.")
        }
    }

    static func checkLength(_ frames: Int64, channels: AVAudioChannelCount) throws {
        guard frames > 0 else { throw QError("No audio to save.") }
        guard frames < (Int64(UInt32.max) - 65_536) / (2 * Int64(channels)) else {
            throw QError("This recording reaches the 4 GB WAV limit. Use a shorter take.")
        }
    }
}

/// A bounded file preview stays in memory, including while it is being rendered.
/// The output is a standard little-endian 16-bit PCM WAV.
private struct MicPreviewWAV {
    private static let headerBytes = 44
    private static let maxPCM = 8 * 1_024 * 1_024
    private let channels: AVAudioChannelCount
    private var wav: Data

    init(channels: AVAudioChannelCount, expectedFrames: Int64) {
        self.channels = channels
        // Grow one buffer only when the model produces more than expected.
        // Reallocating long samples in small blocks retained pages across previews.
        let bytes = min(Self.maxPCM, Int(expectedFrames) * Int(channels) * 2)
        wav = Data(capacity: Self.headerBytes + bytes)
        wav.count = Self.headerBytes
    }

    mutating func append(_ buffer: AVAudioPCMBuffer) throws {
        guard buffer.format.sampleRate == 48_000, buffer.format.channelCount == channels,
              !buffer.format.isInterleaved, let planes = buffer.floatChannelData else {
            throw QError("Could not allocate an audio buffer.")
        }
        let frames = Int(buffer.frameLength)
        let count = frames * Int(channels) * 2
        // 20 seconds of stereo, plus echo or a longer model response.
        // Keep a hard cap even if the upstream preview limits change.
        guard count <= Self.headerBytes + Self.maxPCM - wav.count else {
            throw QError("The audio preview is too large. Try a shorter clip.")
        }
        var pcm = [Int16](repeating: 0, count: frames * Int(channels))
        for frame in 0..<frames {
            for channel in 0..<Int(channels) {
                let sample = planes[channel][frame]
                let value = sample.isFinite ? min(1, max(-1, sample)) : 0
                pcm[frame * Int(channels) + channel] = Int16(clamping: Int((value * 32768).rounded())).littleEndian
            }
        }
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }
    }

    mutating func finish() throws -> Data {
        let count = wav.count - Self.headerBytes
        guard count > 0 else { throw QError("No audio to save.") }
        var header = Data("RIFF".utf8)
        func add<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { header.append(contentsOf: $0) }
        }
        add(UInt32(36 + count))
        header.append(contentsOf: "WAVEfmt ".utf8)
        add(UInt32(16))
        add(UInt16(1))
        add(UInt16(channels))
        add(UInt32(48_000))
        add(UInt32(48_000 * channels * 2))
        add(UInt16(channels * 2))
        add(UInt16(16))
        header.append(contentsOf: "data".utf8)
        add(UInt32(count))
        wav.replaceSubrange(0..<Self.headerBytes, with: header)
        return wav
    }
}

/// The recording callback precedes the final mixer, so headphone level and mute
/// never affect the WAV. Live input requires a fixed-rate pitch effect.
final class MicChain {
    private let output = AVAudioMixerNode()
    private let input = AVAudioMixerNode()
    private let equalizer = AVAudioUnitEQ(numberOfBands: 2)
    private let dynamics = MicChain.unit(kAudioUnitSubType_DynamicsProcessor)
    private let limiter = MicChain.unit(kAudioUnitSubType_PeakLimiter)
    private let filePitch: AVAudioUnitTimePitch?
    private let livePitch: AVAudioUnitEffect?
    private let echo: AVAudioUnitDelay?
    private let interactive: Bool
    private var capture: MicCaptureBuffer?
    static let echoDuration: TimeInterval = 0.18
    // The delay's interpolation and low-pass filter continue a few frames beyond
    // the nominal echo time. Retain the last repeat even on an abrupt file ending.
    static let echoTailFrames: Int64 = Int64((echoDuration * 48_000).rounded()) + 16

    private static func unit(_ subtype: OSType) -> AVAudioUnitEffect {
        AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: subtype,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    }

    init(engine: AVAudioEngine, source: AVAudioNode, sourceFormat: AVAudioFormat,
         format: AVAudioFormat, voice: Bool, tuning: MicTuning, interactive: Bool = false) throws {
        self.interactive = interactive
        // AVAudioUnitTimePitch is a format converter. Connecting one anywhere
        // downstream of a microphone aborts AVAudioEngine.start, even in bypass.
        // AUPitch is a real-time effect with equal input and output frame counts.
        filePitch = voice && !interactive ? AVAudioUnitTimePitch() : nil
        livePitch = voice && interactive ? MicChain.unit(kAudioUnitSubType_Pitch) : nil
        echo = voice ? AVAudioUnitDelay() : nil
        var nodes: [AVAudioNode] = [input, equalizer, dynamics]
        if let livePitch { nodes.append(livePitch) }
        if let filePitch { nodes.append(filePitch) }
        if let echo { nodes.append(echo) }
        nodes += [limiter, output]
        for node in nodes { engine.attach(node) }
        engine.connect(source, to: input, format: sourceFormat)
        for (a, b) in zip(nodes, nodes.dropFirst() + [engine.mainMixerNode]) {
            engine.connect(a, to: b, format: format)
        }

        // Keep AUPitch active at zero semitones. Toggling bypass on a running
        // input switches delay lines and creates a click in the recorded WAV.
        livePitch?.bypass = false
        // AUPitch exposes Analysis Size through its parameter tree. Shorten the
        // default 60 ms window for monitoring, but keep the component default
        // if its parameter layout changes on another macOS release.
        if let analysis = livePitch?.auAudioUnit.parameterTree?.parameter(withAddress: 5),
           analysis.unit == .milliseconds, analysis.minValue == 20, analysis.maxValue == 120 {
            analysis.value = 30
        }

        equalizer.bands[0].filterType = .highPass
        equalizer.bands[0].frequency = 80
        equalizer.bands[1].filterType = .highShelf
        equalizer.bands[1].frequency = 2_500
        echo?.delayTime = Self.echoDuration
        echo?.feedback = 0
        try apply(tuning)
    }

    func apply(_ tuning: MicTuning) throws {
        equalizer.globalGain = tuning.gain
        equalizer.bands[0].bypass = !tuning.lowCut
        equalizer.bands[1].gain = tuning.brightness
        // Keep a unity shelf and the dynamics processor in the live signal path.
        // Bypassing them at 0 dB causes clicks and a 256-frame timing jump while
        // the gain slider crosses zero. Offline jobs never change gain mid-stream.
        equalizer.bands[1].bypass = !interactive && tuning.brightness == 0
        // A sustained overdriven signal can cause the peak limiter to suppress entire
        // passages. Keep the loudest boosted input just below full scale before limiting.
        let boost = tuning.gain > 0 || tuning.brightness > 0
        dynamics.bypass = !interactive && !tuning.level && !tuning.gate && !boost
        if !dynamics.bypass {
            func set(_ id: AudioUnitParameterID, _ value: Float) throws {
                guard AudioUnitSetParameter(dynamics.audioUnit, id, kAudioUnitScope_Global, 0, value, 0) == noErr
                else { throw QError("The audio processor could not apply the requested settings.") }
            }
            try set(kDynamicsProcessorParam_Threshold, tuning.level ? -16 : (boost ? -2 : 20))
            try set(kDynamicsProcessorParam_HeadRoom, tuning.level ? 8 : 1)
            try set(kDynamicsProcessorParam_ExpansionRatio, tuning.gate ? 3 : 1)
            try set(kDynamicsProcessorParam_ExpansionThreshold, -48)
            try set(kDynamicsProcessorParam_OverallGain, tuning.level ? 4 : 0)
        }
        if let livePitch {
            guard AudioUnitSetParameter(livePitch.audioUnit, kTimePitchParam_Pitch, kAudioUnitScope_Global,
                                        0, tuning.pitch * 100, 0) == noErr else {
                throw QError("Could not change the live voice pitch.")
            }
        }
        filePitch?.pitch = tuning.pitch * 100
        filePitch?.bypass = tuning.pitch == 0
        echo?.wetDryMix = tuning.echo
        echo?.bypass = tuning.echo == 0
    }

    var latency: TimeInterval {
        var time = limiter.latency
        if !dynamics.bypass { time += dynamics.latency }
        if let filePitch, !filePitch.bypass { time += filePitch.latency }
        if let livePitch { time += livePitch.latency }
        return time
    }

    func observe(_ take: MicTake, calibrate: Bool = false, virtual: MicVirtualBuffer? = nil) throws {
        guard capture == nil else { throw QError("The input is already being monitored.") }
        let buffer = try MicCaptureBuffer(take: take, calibrate: calibrate, virtual: virtual)
        if calibrate {
            // The input mixer precedes the EQ and limiter. Collect complete
            // pre-gain blocks using the same queue as the recording meter.
            input.installTap(onBus: 0, bufferSize: 4096, format: nil) { samples, _ in
                buffer.appendInput(samples)
            }
        } else {
            let context = Unmanaged.passUnretained(buffer).toOpaque()
            guard AudioUnitAddRenderNotify(limiter.audioUnit, micPostRender, context) == noErr else {
                throw QError("Could not start the audio meter.")
            }
        }
        capture = buffer
    }

    func drain() -> MicReading? { capture?.drain() }

    /// The caller stops the engine first. No render callback can then race the last write.
    @discardableResult func stopObserving() -> MicReading? {
        guard let buffer = capture else { return nil }
        if buffer.measuringInput {
            input.removeTap(onBus: 0)
        } else {
            AudioUnitRemoveRenderNotify(limiter.audioUnit, micPostRender, Unmanaged.passUnretained(buffer).toOpaque())
        }
        capture = nil
        return buffer.drain()
    }

    deinit { stopObserving() }
}

enum MicModelPreview: Int, CaseIterable, Sendable {
    case quick = 5, medium = 10, full = 20
}

/// Manual rendering is configured before the engine's I/O nodes are accessed.
/// A file preview never opens an input device or requests recording permission.
actor MicRenderer {
    func export(input: URL, folder: URL, tuning: MicTuning, model: MicAI?,
                progress: @Sendable (Double) -> Void) throws -> URL {
        try Task.checkCancellation()
        let suffix = model == nil ? "-voice" : "-w-okada"
        let output = try Q.uniqueOutput(input.deletingPathExtension().lastPathComponent + suffix,
                                        ext: "wav", in: folder)
        try render(input: input, output: output, tuning: tuning, preview: false, model: model, progress: progress)
        return output
    }

    func render(input: URL, output: URL, tuning: MicTuning, preview: Bool, model: MicAI? = nil,
                modelPreview: MicModelPreview = .quick,
                progress: @Sendable (Double) -> Void = { _ in }) throws {
        _ = try process(input: input, output: output, tuning: tuning, preview: preview, model: model,
                        modelPreview: modelPreview, progress: progress)
    }

    func preview(input: URL, tuning: MicTuning, model: MicAI? = nil,
                 modelPreview: MicModelPreview = .quick,
                 progress: @Sendable (Double) -> Void = { _ in }) throws -> Data {
        guard let data = try process(input: input, output: nil, tuning: tuning, preview: true, model: model,
                                     modelPreview: modelPreview, progress: progress) else {
            throw QError("No audio to save.")
        }
        return data
    }

    private func process(input: URL, output: URL?, tuning: MicTuning, preview: Bool, model: MicAI?,
                         modelPreview: MicModelPreview,
                         progress: @Sendable (Double) -> Void) throws -> Data? {
        try Task.checkCancellation()
        if let output { try MicWAV.requireAvailable(output) }
        let file = try AVAudioFile(forReading: input)
        let source = file.processingFormat
        guard file.length > 0, (1...2).contains(source.channelCount),
              (8_000...192_000).contains(source.sampleRate) else {
            throw QError("Choose a non-empty mono or stereo file between 8 and 192 kHz.")
        }
        let format = try MicWAV.format(channels: source.channelCount)
        let outputFormat = try MicWAV.format(channels: model == nil ? source.channelCount : 1)
        let duration = Double(file.length) / source.sampleRate
        let tail = model == nil && tuning.echo > 0 ? MicChain.echoTailFrames : 0
        let previewLimit = model == nil ? 20 : Double(modelPreview.rawValue)
        let seconds = preview ? min(previewLimit, duration) : duration
        guard seconds * format.sampleRate <= Double(UInt32.max) else {
            throw QError("This file exceeds the 4 GB WAV limit. Use a shorter file.")
        }
        let length = Int64((seconds * format.sampleRate).rounded()) + tail
        try MicWAV.checkLength(length, channels: outputFormat.channelCount)
        let engine = AVAudioEngine()
        let block: AVAudioFrameCount = model == nil ? 4096 : MicAI.frames
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: block)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let chain: MicChain?
        var converted: AVAudioPCMBuffer?
        if model != nil {
            // The model receives just the resampled input, independently of the DSP settings.
            chain = nil
            engine.connect(player, to: engine.mainMixerNode, format: source)
            converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: MicAI.frames * 2)
            guard converted != nil else { throw QError("Could not allocate a model output buffer.") }
        } else {
            chain = try MicChain(engine: engine, source: player, sourceFormat: source,
                                 format: format, voice: true, tuning: tuning)
        }
        if preview && duration > previewLimit {
            player.scheduleSegment(file, startingFrame: 0, frameCount: AVAudioFrameCount(previewLimit * source.sampleRate), at: nil)
        } else {
            player.scheduleFile(file, at: nil)
        }
        try engine.start()
        player.play()
        defer { player.stop(); engine.stop() }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block) else {
            throw QError("Could not allocate an audio buffer.")
        }
        let stage = try output.map { try QExportStage(in: $0.deletingLastPathComponent(), access: .ownerOnly) }
        let wav = stage?.workspace.appendingPathComponent("audio.wav")
        let destination = try wav.map { try MicWAV.create(at: $0, format: outputFormat) }
        var memory = output == nil ? MicPreviewWAV(channels: outputFormat.channelCount, expectedFrames: length) : nil
        var closed = false
        defer { if !closed { destination?.close() } }

        func write(_ buffer: AVAudioPCMBuffer) throws {
            if let destination { try destination.write(from: buffer) }
            else { try memory?.append(buffer) }
        }

        // Flush the processors' startup delay before writing, preserving the end of the take.
        var warmup = Int64(((chain?.latency ?? 0) * format.sampleRate).rounded())
        var written: Int64 = 0
        var modelFrames: Int64 = 0
        var sequence: UInt64 = 0
        var retries = 0
        var lastPercent = -1
        while written < length {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(Int64(block), warmup > 0 ? warmup : length - written))
            let status = try engine.renderOffline(count, to: buffer)
            if status == .cannotDoInCurrentContext && retries < 8 {
                retries += 1
                continue
            }
            guard status == .success, buffer.frameLength > 0 else {
                throw QError("Could not render the audio. Try a WAV, AIFF or M4A file.")
            }
            retries = 0
            if warmup > 0 {
                warmup -= Int64(buffer.frameLength)
                continue
            }
            if let model, let converted {
                sequence += 1
                try model.process(buffer, into: converted, sequence: sequence)
                modelFrames += Int64(converted.frameLength)
                try MicWAV.checkLength(modelFrames, channels: 1)
                try write(converted)
            } else {
                try write(buffer)
            }
            written += Int64(buffer.frameLength)
            let percent = Int(100 * written / length)
            if percent != lastPercent {
                lastPercent = percent
                progress(Double(written) / Double(length))
            }
        }
        try Task.checkCancellation()
        if let destination, let wav, let stage, let output {
            destination.close()
            closed = true
            try MicWAV.verify(wav, frames: model == nil ? written : modelFrames, channels: outputFormat.channelCount)
            _ = try stage.publish(wav, to: output)
            return nil
        }
        return try memory?.finish()
    }
}

struct MicReading: Sendable {
    var peakDB: Double = -80
    var seconds: Double = 0
    var error: String?
    var calibration: MicGainSample? = nil
    var virtualSignal = false
}

/// The live engine drains audio to disk on its own actor, away from the render thread.
final class MicTake: @unchecked Sendable {
    private let lock = NSLock()
    private let write: (AVAudioFile, AVAudioPCMBuffer) throws -> Void
    private var file: AVAudioFile?
    private var stage: CaptureRecordingStage?
    private var identity: stat?
    private var destination: URL?
    private var frames: Int64 = 0
    private var paused = false
    private var failure: String?
    private var writeFailed = false

    init(write: @escaping (AVAudioFile, AVAudioPCMBuffer) throws -> Void = { try $0.write(from: $1) }) {
        self.write = write
    }

    private static func recoveryError(_ detail: String) -> QError {
        QError("The recording could not be saved. Check for interrupted recordings. \(detail)")
    }

    func begin(at url: URL) throws {
        try lock.withLock {
            guard file == nil else { throw QError("A recording is already in progress.") }
            try MicWAV.requireAvailable(url)
            let stage = try CaptureRecordingStage(output: url.deletingLastPathComponent(), kind: .microphone)
            let identity = try stage.reserveRecording()
            do {
                let writer = try MicWAV.create(at: stage.recording, format: MicWAV.format(channels: 1))
                do {
                    guard try stage.recordingIdentity(matching: identity) != nil else {
                        throw QError("The private recording file changed before recording started.")
                    }
                } catch {
                    writer.close()
                    throw error
                }
                file = writer
                self.stage = stage
                self.identity = identity
                destination = url
            } catch {
                stage.removeOriginal(ifUnchanged: identity)
                throw error
            }
            frames = 0
            paused = false
            failure = nil
            writeFailed = false
        }
    }

    func setPaused(_ value: Bool) { lock.withLock { paused = value } }

    func consume(_ buffer: AVAudioPCMBuffer) -> MicReading {
        var peak: Float = 0
        if let samples = buffer.floatChannelData {
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[0][i])) }
        }
        return lock.withLock {
            if let file, !paused, failure == nil, buffer.frameLength > 0 {
                do {
                    guard buffer.format.sampleRate == file.processingFormat.sampleRate,
                          buffer.format.channelCount == file.processingFormat.channelCount,
                          buffer.format.commonFormat == file.processingFormat.commonFormat,
                          buffer.format.isInterleaved == file.processingFormat.isInterleaved else {
                        throw QError("The audio format changed. Check the input and restart the recording.")
                    }
                    let end = frames + Int64(buffer.frameLength)
                    try MicWAV.checkLength(end, channels: 1)
                    do { try write(file, buffer) }
                    catch {
                        // A failed write can still have written part of its buffer.
                        writeFailed = true
                        throw error
                    }
                    frames = end
                } catch {
                    failure = error.localizedDescription
                }
            }
            return MicReading(peakDB: 20 * log10(max(0.0001, Double(peak))),
                              seconds: Double(frames) / 48_000, error: failure)
        }
    }

    func finish() throws -> (url: URL?, error: String?) {
        try lock.withLock {
            guard let file, let stage, let identity, let destination else { return (nil, nil) }
            file.close()
            self.file = nil
            self.stage = nil
            self.identity = nil
            self.destination = nil
            guard frames > 0 else {
                if writeFailed { throw Self.recoveryError(failure ?? "") }
                // Closing an empty WAV still writes a header. Compare against
                // the closed file and only discard a take with no audio.
                if let closed = try? stage.recordingIdentity(matching: identity),
                   let wav = try? AVAudioFile(forReading: stage.recording) {
                    let empty = wav.length == 0
                    wav.close()
                    if empty { stage.removeOriginal(ifUnchanged: closed) }
                }
                if let failure { throw QError(verbatim: failure) }
                throw QError("No samples were recorded. Check the input and try a longer take.")
            }
            do {
                guard try stage.recordingIdentity(matching: identity) != nil else {
                    throw QError("The private recording file changed before it could be saved.")
                }
                try MicWAV.verify(stage.recording, frames: frames, channels: 1)
                if try stage.publish(stage.recording, to: destination, ifUnchanged: identity) {
                    return (destination, failure)
                }
                // A file appeared at the requested destination during the take.
                // Publish under a fresh name without replacing it.
                for _ in 0..<3 {
                    let alternative = destination.deletingLastPathComponent().appendingPathComponent(
                        destination.deletingPathExtension().lastPathComponent + "-" + UUID().uuidString + ".wav")
                    if try stage.publish(stage.recording, to: alternative, ifUnchanged: identity) {
                        return (alternative, failure)
                    }
                }
                throw QError("The destination already exists. Choose another file name.")
            } catch {
                // Keep the staged file private for manual recovery, including
                // recordings whose WAV header could not be finalized.
                throw Self.recoveryError(error.localizedDescription)
            }
        }
    }
}

// An AVAudioEngine tap delivers complete buffers of at least 100 ms and loses the
// last partial buffer on stop. Take every post-render block instead. Only the audio
// thread advances the producer position. Only MicLiveEngine advances the reader.
private let micPostRender: AURenderCallback = { context, flags, _, _, frames, list in
    if flags.pointee.contains(.unitRenderAction_PostRender) {
        let buffer = Unmanaged<MicCaptureBuffer>.fromOpaque(context).takeUnretainedValue()
        buffer.append(list, frames: Int(frames), silent: flags.pointee.contains(.unitRenderAction_OutputIsSilence))
    }
    return noErr
}

private final class MicCaptureBuffer {
    private static let capacity = 131_072
    private let samples: UnsafeMutablePointer<Float>
    private let producer = Atomic<Int>(0)
    private let reader = Atomic<Int>(0)
    private let failed = Atomic<Bool>(false)
    private let block: AVAudioPCMBuffer
    private let take: MicTake
    private let virtual: MicVirtualBuffer?
    let measuringInput: Bool
    // Only the reader touches the accumulator. The tap only copies samples.
    private var measurement: MicGainBlocks?

    init(take: MicTake, calibrate: Bool, virtual: MicVirtualBuffer?) throws {
        self.virtual = virtual
        measuringInput = calibrate
        if calibrate { measurement = MicGainBlocks() }
        let format = try MicWAV.format(channels: 1)
        guard let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw QError("Could not allocate a recording buffer.")
        }
        self.block = block
        self.take = take
        samples = .allocate(capacity: Self.capacity)
        samples.initialize(repeating: 0, count: Self.capacity)
    }

    deinit { samples.deallocate() }

    func appendInput(_ block: AVAudioPCMBuffer) {
        guard block.format.sampleRate == 48_000, block.format.commonFormat == .pcmFormatFloat32,
              block.format.channelCount == 1 else {
            failed.store(true, ordering: .releasing)
            return
        }
        append(block.mutableAudioBufferList, frames: Int(block.frameLength), silent: false)
    }

    // Real-time path. No file I/O, allocation, locks, UI calls or task scheduling.
    func append(_ list: UnsafeMutablePointer<AudioBufferList>?, frames: Int, silent: Bool) {
        guard frames > 0, !failed.load(ordering: .relaxed) else { return }
        let start = producer.load(ordering: .relaxed)
        let available = Self.capacity - (start - reader.load(ordering: .acquiring))
        guard frames <= available else { failed.store(true, ordering: .releasing); return }
        let offset = start % Self.capacity
        let first = min(frames, Self.capacity - offset)
        if silent {
            virtual?.append(nil, frames: frames)
            samples.advanced(by: offset).update(repeating: 0, count: first)
            if first < frames { samples.update(repeating: 0, count: frames - first) }
        } else {
            guard let list, list.pointee.mNumberBuffers == 1, list.pointee.mBuffers.mNumberChannels == 1,
                  Int(list.pointee.mBuffers.mDataByteSize) >= frames * MemoryLayout<Float>.size,
                  let source = list.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                failed.store(true, ordering: .releasing)
                return
            }
            virtual?.append(source, frames: frames)
            samples.advanced(by: offset).update(from: source, count: first)
            if first < frames { samples.update(from: source.advanced(by: first), count: frames - first) }
        }
        producer.store(start + frames, ordering: .releasing)
    }

    func drain() -> MicReading? {
        let end = producer.load(ordering: .acquiring)
        var index = reader.load(ordering: .relaxed)
        var reading: MicReading?
        while index < end {
            let offset = index % Self.capacity
            let count = min(Int(block.frameCapacity), Self.capacity - offset, end - index)
            block.frameLength = AVAudioFrameCount(count)
            block.floatChannelData![0].update(from: samples.advanced(by: offset), count: count)
            index += count
            reader.store(index, ordering: .releasing)
            measurement?.append(UnsafeBufferPointer(start: block.floatChannelData![0], count: count))
            var next = take.consume(block)
            next.peakDB = max(reading?.peakDB ?? -80, next.peakDB)
            reading = next
        }
        if failed.load(ordering: .acquiring) {
            return MicReading(error: String(localized: "The input format changed or the recording buffer filled. Check the device and available disk space."))
        }
        if let m = measurement, reading != nil {
            if m.invalid {
                return MicReading(error: String(localized: "The input format changed during gain measurement. Try again."))
            }
            reading?.seconds = Double(m.filled) / 100
            if m.filled == MicGainBlocks.count {
                reading?.calibration = MicGainSample(blocks: m.blocks, peak: m.peak)
                measurement = nil
            }
        }
        return reading
    }
}

enum MicInputRequest: Equatable, Sendable {
    case meter, measureGain, record(String), send(MicVirtualDevice)

    var virtualDevice: MicVirtualDevice? {
        if case .send(let device) = self { return device }
        return nil
    }

    var recordingStem: String? {
        if case .record(let stem) = self { return stem }
        return nil
    }
}

struct MicInput: Identifiable, Sendable {
    let id: AudioDeviceID
    let name: String
}

actor MicLiveEngine {
    private var engine: AVAudioEngine?
    private var chain: MicChain?
    private var observer: NSObjectProtocol?
    private var take: MicTake?
    private var polling: Task<Void, Never>?
    private var virtual: MicVirtualOutput?
    private var voiceInput = false

    func virtualDevices() -> [MicVirtualDevice] {
        let devices = (try? AudioHardwareSystem.shared.devices) ?? []
        return devices.compactMap(MicVirtualDevice.init).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func devices() -> [MicInput] {
        let devices = (try? AudioHardwareSystem.shared.devices) ?? []
        return devices.compactMap { device in
            guard let name = try? device.name,
                  (try? device.streams.contains(where: { try $0.direction == .input })) == true
            else { return nil }
            return MicInput(id: device.id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func start(device: AudioDeviceID, voice: Bool, tuning: MicTuning, request: MicInputRequest,
               update: @escaping @Sendable (MicReading) -> Void) throws {
        try Task.checkCancellation()
        guard engine == nil else { throw QError("The microphone is already active.") }
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        if voice && tuning.listen { try MicVirtualDevice.checkMonitor() }
        var inputID = device
        if request.virtualDevice != nil {
            guard voice else { throw MicVirtualDevice.unavailable }
            if inputID == 0 { inputID = try AudioHardwareSystem.shared.defaultInputDevice?.id ?? 0 }
            guard inputID != 0, inputID != request.virtualDevice?.id else {
                throw QError("Choose a different microphone and Mac sound output to avoid a feedback loop.")
            }
        }
        if inputID != 0 { try input.auAudioUnit.setDeviceID(inputID) }
        let route = request.virtualDevice.map { MicVirtualOutput(target: $0, input: inputID) }
        let hardware = input.inputFormat(forBus: 0)
        let source = input.outputFormat(forBus: 0)
        let output = newEngine.outputNode.outputFormat(forBus: 0)
        guard hardware.channelCount > 0, hardware.sampleRate > 0,
              source.channelCount > 0, source.sampleRate > 0,
              output.channelCount > 0, output.sampleRate > 0 else {
            throw QError("Choose a working input and output in System Settings → Sound.")
        }
        let destination = try request.recordingStem.map { try Q.uniqueOutput($0, ext: "wav") }
        try start(engine: newEngine, source: input, format: source, voice: voice, tuning: tuning,
                  destination: destination, calibrate: request == .measureGain, route: route, update: update)
        voiceInput = voice
    }

    // Keep hardware discovery separate from the audio graph and recording lifecycle.
    // Tests feed a player node on an offline engine without constructing an input node.
    func start(engine newEngine: AVAudioEngine, source: AVAudioNode, format sourceFormat: AVAudioFormat,
               voice: Bool, tuning: MicTuning, destination: URL?, calibrate: Bool = false,
               route: MicVirtualOutput? = nil,
               update: @escaping @Sendable (MicReading) -> Void) throws {
        try Task.checkCancellation()
        guard engine == nil else { throw QError("The microphone is already active.") }
        let format = try MicWAV.format(channels: 1)
        let newChain = try MicChain(engine: newEngine, source: source, sourceFormat: sourceFormat,
                                    format: format, voice: voice, tuning: tuning, interactive: true)
        newEngine.mainMixerNode.outputVolume = tuning.listen ? tuning.volume / 100 : 0
        let freshTake = MicTake()
        if let destination { try freshTake.begin(at: destination) }
        do {
            try newChain.observe(freshTake, calibrate: calibrate, virtual: route?.buffer)
            try Task.checkCancellation()
            // AVFAudio may raise an Objective-C exception instead of returning
            // an NSError while validating a hardware input graph.
            try MicEngineGuard.start(newEngine)
            try route?.start()
        } catch {
            route?.stop()
            newEngine.stop()
            newChain.stopObserving()
            _ = try? freshTake.finish()
            throw error
        }
        virtual = route
        take = freshTake
        engine = newEngine
        chain = newChain
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self else { return }
                if let reading = await self.poll() { update(reading) }
            }
        }
        let outputBuffer = route?.buffer
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                           object: newEngine, queue: nil) { _ in
            outputBuffer?.invalidate()
            update(MicReading(error: String(localized: "The audio device changed. Check your headphones and restart the input.")))
        }
    }

    private func poll() -> MicReading? {
        guard !Task.isCancelled else { return nil }
        var reading = chain?.drain()
        if let virtual {
            do {
                let signal = try virtual.check()
                if reading == nil { reading = MicReading() }
                reading?.virtualSignal = signal
            } catch {
                virtual.stop()
                return MicReading(error: error.localizedDescription)
            }
        }
        return reading
    }

    func apply(_ tuning: MicTuning) throws {
        if voiceInput && tuning.listen { try MicVirtualDevice.checkMonitor() }
        engine?.mainMixerNode.outputVolume = tuning.listen ? tuning.volume / 100 : 0
        try chain?.apply(tuning)
    }

    func beginTake(stem: String) throws {
        try beginTake(at: Q.uniqueOutput(stem, ext: "wav"))
    }

    func beginTake(at url: URL) throws {
        try Task.checkCancellation()
        guard let take, engine?.isRunning == true else {
            throw QError("The input stopped. Restart it before recording.")
        }
        // Discard the metering-only audio that predates the Record action.
        if let issue = chain?.drain()?.error { throw QError(verbatim: issue) }
        try take.begin(at: url)
    }

    @discardableResult func pause(_ value: Bool) -> String? {
        // Flush the old state before changing it, including samples captured while paused.
        let error = chain?.drain()?.error
        take?.setPaused(value)
        return error
    }

    func stop() throws -> (url: URL?, error: String?) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        polling?.cancel()
        polling = nil
        virtual?.stop()
        virtual = nil
        voiceInput = false
        engine?.stop()
        let last = chain?.stopObserving()
        engine = nil
        chain = nil
        defer { take = nil }
        let saved = try take?.finish()
        return (saved?.url, saved?.error ?? last?.error)
    }
}
