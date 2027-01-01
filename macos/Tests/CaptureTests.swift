// Run with python3 macos/test.py QUANT.app --only CaptureTests. Pass an existing scratch directory.
// These tests use synthetic pixels and PCM data, with no picker, screen or device.
import AppKit
import AVFoundation
import Darwin
import Foundation
import ScreenCaptureKit

@main enum QCaptureTests {
    static func image(_ level: UInt8) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel)
        guard status == kCVReturnSuccess, let pixel else { throw QError("Could not allocate a test image.") }
        CVPixelBufferLockBaseAddress(pixel, [])
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        for i in 0..<2 {
            let count = CVPixelBufferGetBytesPerRowOfPlane(pixel, i) * CVPixelBufferGetHeightOfPlane(pixel, i)
            memset(CVPixelBufferGetBaseAddressOfPlane(pixel, i)!, i == 0 ? Int32(level) : 128, count)
        }
        return pixel
    }

    static func brightness(_ image: CGImage) -> Int {
        var pixel = UInt8(0)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(pixel)
    }

    static func payload(_ sample: CMSampleBuffer) throws -> Data {
        guard let block = sample.dataBuffer, block.dataLength > 0 else { throw QError("Missing video packet.") }
        var result = Data(count: block.dataLength)
        let status = result.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        guard status == noErr else { throw QError("Could not read the encoded test frame.") }
        return result
    }

    // Read the stored MP4 sample count independently of playback edit lists.
    // AVAssetWriter reserves an extended length field for mdat, even on small files.
    static func storedVideoCount(_ data: Data) throws -> Int {
        func number(_ offset: Int) -> Int {
            data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        func boxes(_ name: String, _ range: Range<Int>) throws -> [Range<Int>] {
            var found = [Range<Int>]()
            var offset = range.lowerBound
            while offset + 8 <= range.upperBound {
                var length = number(offset)
                var header = 8
                if length == 1 {
                    guard offset + 16 <= range.upperBound, number(offset + 8) == 0 else {
                        throw QError("Invalid extended fixture box.")
                    }
                    header = 16
                    length = number(offset + 12)
                }
                guard length >= header, offset + length <= range.upperBound else { throw QError("Invalid fixture box.") }
                if data[(offset + 4)..<(offset + 8)] == Data(name.utf8) {
                    found.append((offset + header)..<(offset + length))
                }
                offset += length
            }
            return found
        }
        guard let movie = try boxes("moov", data.indices).first else { throw QError("Missing MP4 metadata.") }
        for track in try boxes("trak", movie) {
            guard let media = try boxes("mdia", track).first, let handler = try boxes("hdlr", media).first,
                  handler.count >= 12, data[handler].dropFirst(8).prefix(4) == Data("vide".utf8),
                  let info = try boxes("minf", media).first, let table = try boxes("stbl", info).first,
                  let sizes = try boxes("stsz", table).first, sizes.count >= 12 else { continue }
            return number(sizes.lowerBound + 8)
        }
        throw QError("Could not read the stored video sample count.")
    }

    static func audio(at time: CMTime, rate: Int, channels: Int, value: Float,
                      splitAt: Int? = nil, then: Float = 0) throws -> CMSampleBuffer {
        let count = rate / 30
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: UInt32(channels))!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count))!
        pcm.frameLength = UInt32(count)
        for channel in 0..<channels {
            pcm.floatChannelData![channel].initialize(repeating: value, count: count)
            if let splitAt {
                for i in splitAt..<count { pcm.floatChannelData![channel][i] = then }
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                          makeDataReadyCallback: nil, refcon: nil,
                                          formatDescription: format.formatDescription, sampleCount: count,
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        guard status == noErr, let sample,
              CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
                                                              blockBufferMemoryAllocator: nil, flags: 0,
                                                              bufferList: pcm.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sample) == noErr else { throw QError("Could not make test audio.") }
        return sample
    }

    static func replayPressure(_ format: CMFormatDescription) throws {
        // Only packet sizes, timestamps and sync flags matter. No decoding.
        let step = CMTime(value: 1, timescale: 30)
        func key(_ time: CMTime, _ size: Int) throws -> CMSampleBuffer {
            let timing = CMSampleTimingInfo(duration: step, presentationTimeStamp: time, decodeTimeStamp: .invalid)
            return try CMSampleBuffer(dataBuffer: CMBlockBuffer(length: size), formatDescription: format,
                                      numSamples: 1, sampleTimings: [timing], sampleSizes: [size])
        }
        let history = CaptureHistory(seconds: 5, interval: step, byteLimit: 256) { _ in }
        for (i, size) in [10, 100, 170, 257, 256].enumerated() {
            let time = CMTime(value: Int64(i), timescale: 30)
            history.appendVideo(try key(time, size))
            let clip = try history.snapshot()
            if i < 2 { precondition(clip?.video.count == i + 1) }
            if i == 2 || i == 4 { precondition(clip?.video.count == 1 && clip?.start == time) }
            if i == 3 { precondition(clip == nil) }
        }

        // Audio can precede the encoder's first keyframe. Its expired samples
        // must not crowd either live track out of a buffer that fits both exactly.
        let early = try audio(at: .zero, rate: 48000, channels: 1, value: 0.1)
        let live = try audio(at: step, rate: 48000, channels: 1, value: 0.2)
        let limit = 16 + 2 * (live.dataBuffer?.dataLength ?? live.totalSampleSize)
        let startup = CaptureHistory(seconds: 5, interval: step, byteLimit: limit) { _ in }
        for mic in [false, true] { startup.appendAudio(early, microphone: mic) }
        startup.appendVideo(try key(step, 16))
        for mic in [false, true] { startup.appendAudio(live, microphone: mic) }
        let clip = try startup.snapshot()
        precondition(clip?.start == step && clip?.audio.count == 1 && clip?.microphone.count == 1)
    }

    static func privacy(_ scratch: URL) async throws {
        let file = scratch.appendingPathComponent("Replay \(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }

        let settings = CaptureSettings(audio: .both, history: 5)
        let capture = try CaptureReplay(width: 320, height: 180, settings: settings, automaticIdleFrames: false,
                                        progress: { _ in }, failed: { fatalError($0) })
        let empty = try? await capture.snapshot()
        precondition(empty == nil)
        let start = CMTime(value: 2_500_000, timescale: 1)
        let samples = try (0..<10).map { try image(UInt8(20 + $0 * 20)) }
        let privateFrame = try image(232)
        var previousKey: Data?
        // 233 total frames less 150 requested frames places the cut at frame 83.
        let cutoff = start + CMTime(value: 83, timescale: 30)
        for i in 0..<233 {
            let time = start + CMTime(value: Int64(i), timescale: 30)
            let pcm = try audio(at: time, rate: 48_000, channels: 2, value: i < 83 ? -0.5 : 0.1)
            let mic = try audio(at: time, rate: 44_100, channels: 1, value: i < 83 ? -0.5 : 0.3)
            capture.queue.sync { capture.receive(i < 83 ? privateFrame : samples[i / 30], at: time) }
            if i == 0 { _ = try await capture.snapshot() }
            if i == 82 {
                let prior = try await capture.snapshot()
                let key = prior.video.last { $0.sampleAttachments.first?[.notSync] as? Bool != true }!
                previousKey = try payload(key)
            }
            capture.queue.sync {
                capture.receiveAudio(pcm)
                capture.receiveAudio(mic, microphone: true)
            }
        }
        capture.freeze()
        let late = start + CMTime(value: 10, timescale: 1)
        let lateAudio = try audio(at: late, rate: 48_000, channels: 2, value: -0.5)
        capture.queue.sync {
            capture.receive(privateFrame, at: late)
            capture.receiveAudio(lateAudio)
        }
        let clip = try await capture.snapshot()
        precondition(clip.end == start + CMTime(value: 233, timescale: 30))
        await capture.close()
        let afterStop = try? await capture.snapshot()
        precondition(afterStop == nil)
        let expected = (clip.end - clip.start).seconds
        precondition((4...5).contains(expected))
        precondition(clip.start >= cutoff && clip.start == clip.video[0].presentationTimeStamp)
        precondition((clip.video + clip.audio + clip.microphone).allSatisfy { $0.presentationTimeStamp >= clip.start })
        precondition(!clip.audio.isEmpty && !clip.microphone.isEmpty)
        let mix = try clip.soundtrack()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let test = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32)!
        test.frameLength = 32
        try mix[0].copyPCMData(fromRange: 48500..<48532, into: test.mutableAudioBufferList)
        for ch in 0..<2 { precondition(abs(test.floatChannelData![ch][10] - 0.2) < 0.01) }
        precondition((120...150).contains(clip.video.count))
        precondition(clip.video[0].sampleAttachments.first?[.notSync] as? Bool != true)
        try await clip.write(to: file)
        try replayPressure(clip.video[0].formatDescription!)
        let raw = try Data(contentsOf: file)
        let firstPacket = try payload(clip.video[0])
        let stored = try storedVideoCount(raw)
        precondition(stored == clip.video.count)
        precondition(raw.range(of: firstPacket) != nil && raw.range(of: previousKey!) == nil)
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        precondition(video.count == 1 && audio.count == 1)
        precondition(abs(duration.seconds - expected) < 0.05)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let first = try await generator.image(at: .zero)
        let last = try await generator.image(at: duration - CMTime(value: 1, timescale: 10))
        precondition(first.image.width == 320 && last.image.height == 180)
        precondition(brightness(first.image) > 20 && brightness(last.image) > brightness(first.image) + 60)
        let duplicate: Void? = try? await clip.write(to: file)
        let preserved = try Data(contentsOf: file)
        precondition(duplicate == nil && preserved == raw)
        let invalid = CaptureClip(video: clip.video, audio: clip.audio, microphone: clip.microphone,
                                  start: clip.start + CMTime(value: 1, timescale: 30), end: clip.end)
        let invalidURL = scratch.appendingPathComponent("Invalid.mp4")
        let invalidResult: Void? = try? await invalid.write(to: invalidURL)
        precondition(invalidResult == nil && !FileManager.default.fileExists(atPath: invalidURL.path))
        print("Replay passed. \(stored) stored H.264 samples, \(duration.seconds) s, mixed audio, no earlier keyframe.")
    }
}

extension QCaptureTests {
    @MainActor static func backgroundContinuity() async throws {
        let phases: [CapturePhase] = [.idle, .picking, .starting, .running, .stopping]
        for replay in [false, true] {
            for optedIn in [false, true] {
                let policy = CaptureContinuity(replay: replay, optedIn: optedIn)
                for phase in phases {
                    let continues = replay && optedIn && phase == .running
                    let canStop = phase != .idle && phase != .stopping
                    guard policy.keepsRunning(in: phase) == continues,
                          policy.canStop(in: phase) == canStop,
                          policy.stopsWhenLeaving(in: phase) == (canStop && !continues) else {
                        throw QError(verbatim: "Unexpected continuity for replay=\(replay), opt-in=\(optedIn), phase=\(phase)")
                    }
                    for buffered in [0, 1, 120] {
                        for saving in [false, true] {
                            guard policy.canSave(in: phase, buffered: buffered, saving: saving)
                                    == (replay && phase == .running && buffered > 0 && !saving) else {
                                throw QError("The replay menu allowed an unavailable save.")
                            }
                        }
                    }
                }
            }
        }

        // A synthetic stream continues through two leave events only with the
        // current session's opt-in. An interruption freezes it in either case.
        let center = NotificationCenter()
        let lifetime = CaptureLifetime(notifications: center)
        let dark = try image(30), bright = try image(190)
        for optedIn in [false, true] {
            let policy = CaptureContinuity(replay: true, optedIn: optedIn)
            let stream = try CaptureReplay(width: 320, height: 180, settings: CaptureSettings(history: 5),
                                           automaticIdleFrames: false, progress: { _ in }, failed: { fatalError($0) })
            var interrupted = false
            let token = lifetime.begin {
                interrupted = true
                stream.freeze()
            }
            stream.queue.sync { stream.receive(dark, at: .zero) }
            _ = try await stream.snapshot()
            for tick in 1...2 {
                if policy.keepsRunning(in: .running) {
                    stream.queue.sync { stream.receive(bright, at: CMTime(value: Int64(tick), timescale: 1)) }
                } else {
                    stream.freeze()
                }
            }
            let clip = try await stream.snapshot()
            let expected = optedIn ? CMTime(value: 2, timescale: 1) : .zero
            guard clip.video.last?.presentationTimeStamp == expected else {
                let times = clip.video.map { $0.presentationTimeStamp.seconds }
                throw QError(verbatim: "Background replay (opt-in=\(optedIn)) expected last frame at \(expected.seconds)s, got \(times)")
            }
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            guard interrupted else { throw QError(verbatim: "Sleep did not interrupt background replay.") }
            do {
                try lifetime.check(token)
                throw QError("An interrupted background replay remained valid.")
            } catch is CancellationError {}
            stream.queue.sync { stream.receive(dark, at: CMTime(value: 3, timescale: 1)) }
            let frozen = try await stream.snapshot()
            guard frozen.end == clip.end else {
                throw QError(verbatim: "Replay advanced after sleep from \(clip.end.seconds)s to \(frozen.end.seconds)s.")
            }
            await stream.close()
            let afterStop = try? await stream.snapshot()
            guard afterStop == nil else { throw QError(verbatim: "Replay still available after close.") }
        }
        print("Background replay passed. Opt-in is limited to running replay; interruptions freeze and invalidate it.")
    }

    @MainActor static func lifecycle() async throws {
        let center = NotificationCenter()
        let lifetime = CaptureLifetime(notifications: center)
        var interrupts = 0
        let events = [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                      NSWorkspace.sessionDidResignActiveNotification]
        let resumes = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                       NSWorkspace.sessionDidBecomeActiveNotification]
        for event in events {
            let token = lifetime.begin { interrupts += 1 }
            try lifetime.check(token)
            center.post(name: event, object: nil)
            center.post(name: event, object: nil)
            // Waking or becoming active never creates a new capture session.
            for resume in resumes { center.post(name: resume, object: nil) }
            do {
                try lifetime.check(token)
                throw QError("An interrupted capture token remained valid after wake.")
            } catch is CancellationError {}
        }
        precondition(interrupts == events.count)

        let old = lifetime.begin { interrupts += 1 }
        let current = lifetime.begin { interrupts += 1 }
        do {
            try lifetime.check(old)
            throw QError("A replaced capture token remained valid.")
        } catch is CancellationError {}
        try lifetime.check(current)

        // Model a permission or encoder operation that resumes after sleep.
        // The real start path checks the token again before starting a stream.
        let (ready, readySignal) = AsyncStream<Void>.makeStream()
        let (resume, resumeSignal) = AsyncStream<Void>.makeStream()
        var starts = 0
        let delayed = Task { @MainActor in
            try lifetime.check(current)
            readySignal.yield(())
            for await _ in resume { break }
            try lifetime.check(current)
            starts += 1
        }
        for await _ in ready { break }
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        resumeSignal.yield(())
        do {
            try await delayed.value
            throw QError("A delayed capture resumed after sleep.")
        } catch is CancellationError {}
        readySignal.finish()
        resumeSignal.finish()
        precondition(starts == 0 && interrupts == events.count + 1)

        let ended = lifetime.begin { interrupts += 1 }
        lifetime.end()
        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        do {
            try lifetime.check(ended)
            throw QError("An ended capture token remained valid.")
        } catch is CancellationError {}
        precondition(interrupts == events.count + 1)
        print("Capture lifetime passed. Sleep, display sleep and inactive sessions invalidate delayed work without restarting.")
    }

    @MainActor static func settingsAndPermissions() async throws {
        let window = QShareSource.window, display = QShareSource.display
        precondition(window.style == .window && window.configuration.allowedPickerModes == [.singleWindow])
        precondition(display.style == .display && display.configuration.allowedPickerModes == [.singleDisplay])
        precondition(!window.configuration.allowsChangingSelectedContent && !display.configuration.allowsChangingSelectedContent)
        let defaults = CaptureSettings()
        precondition(defaults.audio == .none)
        precondition(defaults.saveKey == .s && defaults.saveKey.chord == "⌃⌥⌘S")
        precondition(CaptureSaveKey.off.code == nil && CaptureSaveKey.off.chord == nil)
        let shortcuts = CaptureSaveKey.allCases
        precondition(Set(shortcuts.compactMap(\.code)).count == 3)
        precondition(shortcuts.compactMap(\.chord) == ["⌃⌥⌘S", "⌃⌥⌘R", "⌃⌥⌘C"])
        precondition(shortcuts.allSatisfy { CaptureSaveKey(rawValue: $0.rawValue) == $0 })
        precondition(CaptureSettings.replayHistories == [5, 10, 15, 30, 45, 60, 120])
        for fps in [24, 30, 60] {
            for edge in [1280, 1920, 2560] {
                for audio in CaptureAudio.allCases {
                    for history in [5, 10, 15, 30, 45, 60, 120] {
                        let settings = CaptureSettings(maxEdge: edge, fps: fps, audio: audio, history: history)
                        let setup = try settings.configuration(size: CGSize(width: 1600, height: 1600), density: 2, replay: true)
                        precondition(setup.minimumFrameInterval == CMTime(value: 1, timescale: CMTimeScale(history == 120 ? min(fps, 30) : fps)))
                        if history == 120 {
                            precondition(setup.width * setup.height <= 1280 * 720 && max(setup.width, setup.height) <= 1280)
                        } else {
                            precondition(setup.width == edge && setup.height == edge)
                        }
                        let recording = try settings.configuration(size: CGSize(width: 1600, height: 1600), density: 2, replay: false)
                        precondition(recording.width == edge && recording.height == edge)
                        precondition(recording.minimumFrameInterval == CMTime(value: 1, timescale: CMTimeScale(fps)))
                    }
                }
            }
        }
        let long = CaptureSettings(maxEdge: 2560, fps: 60, history: 120)
        for (size, width, height) in [(CGSize(width: 1920, height: 1080), 1280, 720),
                                     (CGSize(width: 1080, height: 1920), 720, 1280),
                                     (CGSize(width: 1600, height: 1600), 960, 960),
                                     (CGSize(width: 249, height: 150), 498, 300)] {
            let setup = try long.configuration(size: size, density: 2, replay: true)
            precondition(setup.width == width && setup.height == height)
        }
        for replay in [false, true] {
            let setup = try defaults.configuration(size: CGSize(width: 1280, height: 720), density: 1, replay: replay)
            precondition(!setup.capturesAudio && !setup.captureMicrophone)
        }
        for audio in CaptureAudio.allCases {
            let options = CaptureSettings(cursor: false, fps: 60, audio: audio)
            var requests = 0
            let granted: Void? = try? await options.authorizeAudio {
                requests += 1
                return false
            }
            precondition(requests == (audio.usesMicrophone ? 1 : 0))
            precondition((granted == nil) == audio.usesMicrophone)
            try await options.authorizeAudio { true }
            for replay in [false, true] {
                let setup = try options.configuration(size: CGSize(width: 1728, height: 1117), density: 2, replay: replay)
                precondition(setup.width == 1920 && setup.height == 1240)
                precondition(!setup.showsCursor && setup.preservesAspectRatio)
                precondition(setup.minimumFrameInterval == CMTime(value: 1, timescale: 60))
                precondition(setup.capturesAudio == audio.usesSystem && setup.captureMicrophone == audio.usesMicrophone)
                precondition(setup.excludesCurrentProcessAudio)
                if replay { precondition(setup.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) }
            }
        }
        let options = CaptureSettings(audio: .both)
        let small = try options.configuration(size: CGSize(width: 301, height: 159), density: 1, replay: false)
        precondition(small.width == 300 && small.height == 158)
        let empty = try? options.configuration(size: .zero, density: 1, replay: false)
        let tiny = try? options.configuration(size: CGSize(width: 1, height: 99), density: 1, replay: true)
        precondition(empty == nil && tiny == nil)
        let canceled = Task {
            try await options.authorizeAudio {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        do {
            try await canceled.value
            throw QError("Cancellation while waiting for permission did not prevent capture.")
        } catch is CancellationError {}
        for (code, expected) in [(SCStreamError.Code.userDeclined, "Screen sharing was denied"),
                                 (.failedToStartMicrophoneCapture, "microphone"), (.failedToStartAudioCapture, "System audio")] {
            let error = NSError(domain: SCStreamErrorDomain, code: code.rawValue)
            precondition(CaptureSettings.message(for: error).contains(expected))
        }
        print("Recording settings passed. Four audio modes, even dimensions, source size limits, simulated denial and cancellation.")
    }

    static func edgeTiming(_ scratch: URL) async throws {
        let start = CMTime(value: 85_617, timescale: 1)
        let old = try image(30), latest = try image(190)
        let capture = try CaptureReplay(width: 320, height: 180, settings: CaptureSettings(audio: .system, history: 5),
                                        progress: { _ in }, failed: { fatalError($0) })
        let first = try audio(at: start - CMTime(value: 1, timescale: 100), rate: 48_000, channels: 2,
                              value: -0.5, splitAt: 480, then: 0.25)
        let tail = try audio(at: start + CMTime(value: 98, timescale: 100), rate: 48_000, channels: 2,
                             value: 0.3, splitAt: 960, then: -0.5)
        capture.queue.sync {
            capture.receive(old, at: start)
            capture.receiveAudio(first)
            capture.receive(latest, at: start + CMTime(value: 29, timescale: 30))
            capture.receive(old, at: start + CMTime(value: 28, timescale: 30))
            capture.receiveAudio(tail)
            capture.receiveAudio(first)
        }
        let clip = try await capture.snapshot()
        precondition(clip.audio.count == 2 && clip.audio[0].numSamples == 1120 && clip.audio[1].numSamples == 960)
        precondition(clip.audio[0].presentationTimeStamp == clip.start)
        precondition(clip.audio[1].presentationTimeStamp + clip.audio[1].duration == clip.end)
        let pcm = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!,
                                   frameCapacity: 1)!
        pcm.frameLength = 1
        for (index, frame, expected) in [(0, 0, Float(0.25)), (1, 959, Float(0.3))] {
            try clip.audio[index].copyPCMData(fromRange: frame..<(frame + 1), into: pcm.mutableAudioBufferList)
            for channel in 0..<2 { precondition(abs(pcm.floatChannelData![channel][0] - expected) < 0.001) }
        }
        // Exercise the real idle-frame timer. A late old packet must not replace the new picture.
        try await Task.sleep(for: .milliseconds(850))
        let idle = try await capture.snapshot()
        await capture.close()
        precondition((idle.end - clip.end).seconds > 0.2)
        let file = scratch.appendingPathComponent("Static.mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await idle.write(to: file)
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let last = try await generator.image(at: duration - CMTime(value: 1, timescale: 50))
        let level = brightness(last.image)
        precondition(level >= 160)
        print("Replay edges passed. First and last audio blocks trimmed to 1120/960 frames. Idle brightness \(level).")
    }

    static func keyframeDuringMotion() async throws {
        let a = try image(30), b = try image(100), c = try image(190)
        for fps in [30, 60] {
            let capture = try CaptureReplay(width: 320, height: 180, settings: CaptureSettings(fps: fps, audio: .none),
                                            automaticIdleFrames: false, progress: { _ in }, failed: { fatalError($0) })
            let before = CMTime(value: 745, timescale: 1000)
            let next = before + CMTime(value: 1, timescale: CMTimeScale(fps))
            capture.queue.sync {
                capture.receive(a, at: .zero)
                capture.receive(b, at: before)
                // This timer tick falls just past the 750 ms keyframe deadline
                // but only ten milliseconds after the current real frame.
                capture.advanceIdle(to: CMTime(value: 755, timescale: 1000))
                capture.receive(c, at: next)
                capture.freeze()
            }
            let clip = try await capture.snapshot()
            await capture.close()
            precondition(clip.video.map(\.presentationTimeStamp) == [.zero, before, next])
            precondition(clip.video.last?.sampleAttachments.first?[.notSync] as? Bool != true)
        }
        print("Motion passed at 30 and 60 fps. A keyframe deadline no longer injects an extra idle picture.")
    }

    // Decode the stored AAC and find the transitions independently of the input PCM.
    static func checkSignals(_ url: URL, length: Double, secondPulse: Bool, holdBright: Bool = false) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        precondition(abs(duration.seconds - length) < 0.04)
        let video = try await asset.loadTracks(withMediaType: .video)
        let sound = try await asset.loadTracks(withMediaType: .audio)
        precondition(video.count == 1 && sound.count == 1)
        let videoTime = try await video[0].load(.timeRange)
        let audioTime = try await sound[0].load(.timeRange)
        precondition(abs(videoTime.start.seconds) < 0.04 && abs(audioTime.start.seconds) < 0.05)
        precondition(abs(videoTime.end.seconds - audioTime.end.seconds) < 0.05)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let dark = try await generator.image(at: CMTime(value: 4, timescale: 10))
        let bright = try await generator.image(at: CMTime(value: 8, timescale: 10))
        let darkAgain = try await generator.image(at: CMTime(value: 13, timescale: 10))
        precondition(brightness(dark.image) < 60 && brightness(bright.image) > 160)
        precondition(holdBright ? brightness(darkAgain.image) > 160 : brightness(darkAgain.image) < 60)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: sound[0], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? QError("Could not decode audio.") }
        var high = [Double](), low = [Double]()
        while let sample = output.copyNextSampleBuffer() {
            guard let description = sample.formatDescription else { throw QError("Missing decoded audio description.") }
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(sample.numSamples))!
            pcm.frameLength = pcm.frameCapacity
            try sample.copyPCMData(fromRange: 0..<sample.numSamples, into: pcm.mutableAudioBufferList)
            for index in stride(from: 0, to: sample.numSamples, by: 24) {
                let value = pcm.floatChannelData![0][index]
                let time = sample.presentationTimeStamp.seconds + Double(index) / format.sampleRate
                if value > 0.12 { high.append(time) }
                if value < -0.12 { low.append(time) }
            }
        }
        precondition(reader.status == .completed)
        guard let begin = high.first, let end = high.last else { throw QError("Missing first audio signal.") }
        precondition(abs(begin - 0.6) < 0.04 && abs(end - 1.2) < 0.04)
        if secondPulse {
            guard let start = low.first, let stop = low.last else { throw QError("Missing second audio signal.") }
            precondition(abs(start - 1.8) < 0.04 && abs(stop - 2.4) < 0.04)
            print(String(format: "Decoded AAC markers %.3f…%.3f and %.3f…%.3f s.", begin, end, start, stop))
        } else {
            precondition(low.isEmpty)
        }
    }
}

extension QCaptureTests {
    @MainActor static func stagingSafety(_ scratch: URL) async throws {
        let folder = scratch.appendingPathComponent("New recording folder")
        do {
            let prepared = try await CaptureRecording.prepare(in: folder)
            let staging = prepared.configuration.outputURL
            precondition(staging.path.hasPrefix(folder.path + "/.quant-recordings/"))
        }
        let folders = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(".quant-recordings").path)
        precondition(folders == [".quant-owner-v1"], "An empty recording session survived cancellation")
        try FileManager.default.removeItem(at: folder)
        let old = scratch.appendingPathComponent("cancelled output")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CaptureRecording.prepare(in: old)
        }
        do {
            _ = try await cancelled.value
            preconditionFailure("Prepared an output after Stop")
        } catch is CancellationError {}
        precondition(!FileManager.default.fileExists(atPath: old.path))
        let fm = FileManager.default
        let output = scratch.appendingPathComponent("Staging tests", isDirectory: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: output) }
        let destination = output.appendingPathComponent("Movie.mp4")

        // QUANT-owned exports remain owner-only after publication, even
        // with a permissive writer. Do not chmod a pre-existing hard link.
        do {
            let input = output.appendingPathComponent("existing")
            try Data([42]).write(to: input)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: input.path)
            let stage = try QExportStage(in: output, access: .ownerOnly)
            let link = stage.workspace.appendingPathComponent("link")
            try fm.linkItem(at: input, to: link)
            precondition((try? stage.publish(link, to: destination)) == nil)
            let inputMode = try fm.attributesOfItem(atPath: input.path)[.posixPermissions] as? NSNumber
            precondition(inputMode?.intValue == 0o644)
            let data = try stage.writer()
            try data.write(contentsOf: Data([1, 2, 3]))
            try data.close()
            let file = stage.workspace.appendingPathComponent("data")
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            try ACLFixture.allow(file)
            _ = try stage.publish(file, to: destination)
            let mode = try fm.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber
            let hasACL = try ACLFixture.present(destination)
            precondition(mode?.intValue == 0o600 && !hasACL)
            try fm.removeItem(at: destination)
        }

        // A second writer may update the same inode while the tail is
        // being extended. Keep those bytes for recovery after a successful copy.
        do {
            let stage = try CaptureRecordingStage(output: output)
            try Data([1]).write(to: stage.recording)
            let identity = try stage.recordingIdentity()
            let writer = try FileHandle(forWritingTo: stage.recording)
            try writer.write(contentsOf: Data([2, 3]))
            try writer.close()
            stage.removeOriginal(ifUnchanged: identity)
            let edited = try Data(contentsOf: stage.recording)
            precondition(edited == Data([2, 3]))
            stage.removeOriginal(ifUnchanged: try stage.recordingIdentity())
            precondition(!fm.fileExists(atPath: stage.recording.path))
        }

        var active: CaptureRecording? = try CaptureRecording(destination: destination)
        let staged: URL = active!.configuration.outputURL
        let root = staged.deletingLastPathComponent().deletingLastPathComponent()
        try Data("Synthetic interrupted recording".utf8).write(to: staged)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: staged.path)
        for folder in [root, staged.deletingLastPathComponent()] {
            let mode = try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
            precondition(mode?.intValue == 0o700)
        }
        precondition((try? CaptureRecordingStage.interrupted(in: output))?.isEmpty == true)
        active = nil
        let found = try CaptureRecordingStage.interrupted(in: output)
        precondition(found.count == 1 && found[0].path == staged.deletingLastPathComponent().path)
        let preserved = try Data(contentsOf: staged)
        precondition(preserved == Data("Synthetic interrupted recording".utf8))

        let fake = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: fake, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let foreign = fake.appendingPathComponent("recording.mp4")
        try Data("Unrelated fixture".utf8).write(to: foreign)
        try fm.removeItem(at: staged)
        precondition((try? CaptureRecordingStage.interrupted(in: output))?.isEmpty == true)
        let foreignData = try Data(contentsOf: foreign)
        precondition(foreignData == Data("Unrelated fixture".utf8))

        let target = output.appendingPathComponent("Unrelated.mp4")
        try Data("Unrelated target".utf8).write(to: target)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        do {
            let stage = try CaptureRecordingStage(output: output)
            try stage.checkTailAvailable()
            try fm.createSymbolicLink(at: stage.tail, withDestinationURL: target)
            do {
                try stage.checkTailAvailable()
                preconditionFailure("An existing tail must not be overwritten.")
            } catch {}
            try fm.removeItem(at: stage.tail)
        }
        for symbolic in [true, false] {
            let recording = try CaptureRecording(destination: destination)
            let link: URL = recording.configuration.outputURL
            if symbolic {
                try fm.createSymbolicLink(at: link, withDestinationURL: target)
            } else {
                try fm.linkItem(at: target, to: link)
            }
            recording.complete(error: nil)
            do {
                _ = try await recording.finalize(started: true)
                preconditionFailure("An unverified link must not be published.")
            } catch {}
            let data = try Data(contentsOf: target)
            let mode = try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber
            precondition(data == Data("Unrelated target".utf8) && mode?.intValue == 0o644)
            precondition(!fm.fileExists(atPath: destination.path))
            try fm.removeItem(at: link)
        }

        for symbolic in [true, false] {
            let other = output.appendingPathComponent(symbolic ? "Linked" : "Unowned", isDirectory: true)
            try fm.createDirectory(at: other, withIntermediateDirectories: false)
            let reserved = other.appendingPathComponent(".quant-recordings", isDirectory: true)
            if symbolic {
                try fm.createSymbolicLink(at: reserved, withDestinationURL: fake)
            } else {
                try fm.createDirectory(at: reserved, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let stage = try? CaptureRecordingStage(output: other)
            precondition(stage == nil && (try? CaptureRecordingStage.interrupted(in: other)) == nil)
        }

        let aclOutput = output.appendingPathComponent("ACL", isDirectory: true)
        try fm.createDirectory(at: aclOutput, withIntermediateDirectories: false)
        try ACLFixture.allow(aclOutput, inheritable: true)
        let inherited = aclOutput.appendingPathComponent("Inherited", isDirectory: true)
        try fm.createDirectory(at: inherited, withIntermediateDirectories: false)
        let inheritedACL = try ACLFixture.present(inherited)
        precondition(inheritedACL)
        var aclRoot: URL?
        do {
            let stage = try CaptureRecordingStage(output: aclOutput)
            aclRoot = stage.folder.deletingLastPathComponent()
            let sessionACL = try ACLFixture.present(stage.folder)
            let rootACL = try ACLFixture.present(aclRoot!)
            precondition(!sessionACL && !rootACL)
        }
        try ACLFixture.allow(aclRoot!)
        let rejected = try? CaptureRecordingStage(output: aclOutput)
        let preservedACL = try ACLFixture.present(aclRoot!)
        precondition(rejected == nil && preservedACL)
        print("Staging passed. Live sessions skipped, interrupted fixtures found, foreign files and links preserved.")
    }

    // A VFR container can give its final displayed picture a much longer
    // decode duration than the remaining edit. Only the timestamps matter here.
    @MainActor static func reorderedEnd(_ original: CaptureClip, scratch: URL) async throws {
        let display = [0, 4, 2, 1, 3, 8, 6, 5, 7, 22, 10, 9, 11, 24, 23]
        let decode = Array(-2...11) + [22, 23]
        func time(_ tick: Int) -> CMTime { CMTime(value: Int64(tick), timescale: 30) }
        let frames = try display.indices.map { i in
            let timing = CMSampleTimingInfo(duration: time(decode[i + 1] - decode[i]),
                                            presentationTimeStamp: time(display[i]), decodeTimeStamp: time(decode[i]))
            return try CMSampleBuffer(copying: original.video[i], withNewTiming: [timing])
        }
        let clip = CaptureClip(video: frames, audio: [], microphone: [], start: .zero, end: time(25))
        let destination = scratch.appendingPathComponent("Reordered.mp4")
        let recording = try CaptureRecording(destination: destination)
        let input = recording.configuration.outputURL
        try await clip.write(to: input)
        let bytes = try Data(contentsOf: input)
        let duration = try await AVURLAsset(url: input).load(.duration)
        recording.markStarted(at: .zero)
        recording.markStopped(at: duration + CMTime(value: 150, timescale: 1000))
        recording.complete(error: nil)
        let file = try await recording.finalize(started: true)
        let output = try Data(contentsOf: destination)
        precondition(file == destination && bytes == output && recording.warning != nil,
                     "Reordered pictures require the original file and a timing warning.")
        try FileManager.default.removeItem(at: destination)
    }

    @MainActor static func staticEnd(_ original: CaptureClip, scratch: URL) async throws {
        let destination = scratch.appendingPathComponent("Still.mp4")
        for (audio, delay) in [(false, 0), (true, 0), (false, 3_260), (true, 1_080)] {
            let count = audio ? 24 : 2
            let requested = CMTime(value: audio ? 1500 : 2200, timescale: 1000)
            // Compression can place the video track several seconds ahead of
            // movie time when the early pictures change only occasionally.
            let videoPackets = try original.video.prefix(count).map { sample in
                guard delay != 0 else { return sample }
                var timing = try sample.sampleTimingInfo(at: 0)
                timing.decodeTimeStamp = timing.presentationTimeStamp - CMTime(value: Int64(delay), timescale: 1000)
                return try CMSampleBuffer(copying: sample, withNewTiming: [timing])
            }
            let truncated = CaptureClip(video: videoPackets,
                                        audio: audio ? original.audio : [], microphone: audio ? original.microphone : [],
                                        start: original.start, end: audio ? original.end : original.start + CMTime(value: 2, timescale: 30))
            let recording = try CaptureRecording(destination: destination)
            recording.markStarted(at: original.start)
            try await truncated.write(to: recording.configuration.outputURL)
            let media = try await AVURLAsset(url: recording.configuration.outputURL).loadTracks(withMediaType: .video)[0]
            let edits = try await media.load(.segments)
            precondition(abs((edits.first?.timeMapping.source.start.seconds ?? -1) - Double(delay) / 1000) < 0.02)
            recording.markStopped(at: original.start + requested)
            recording.complete(error: nil)
            guard let file = try await recording.finalize(started: true) else { throw QError("Static recording failed.") }
            precondition(recording.warning == nil)
            let asset = AVURLAsset(url: file)
            let duration = try await asset.load(.duration)
            let video = try await asset.loadTracks(withMediaType: .video)
            guard let track = video.first, let cursor = track.makeSampleCursorAtLastSampleInDecodeOrder(),
                  let segment = try await track.load(.segments).first(where: { !$0.isEmpty }) else {
                throw QError("Missing video sample.")
            }
            // A container duration or time range alone can mask a truncated sample table.
            let packetEnd = cursor.presentationTimeStamp + cursor.currentSampleDuration
                - segment.timeMapping.source.start + segment.timeMapping.target.start
            precondition(abs(duration.seconds - requested.seconds) < 0.02)
            guard abs(packetEnd.seconds - requested.seconds) < 0.02 else {
                throw QError("Unexpected last frame end at \(packetEnd.seconds) with delay \(delay) ms.")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let raw = try Data(contentsOf: file)
            let packets = try storedVideoCount(raw)
            let last = try payload(truncated.video.last!)
            precondition(packets == count && raw.range(of: last) != nil)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let final = try await generator.image(at: requested - CMTime(value: 1, timescale: 20))
            precondition(audio ? brightness(final.image) > 160 : brightness(final.image) < 60)
            if audio { try await checkSignals(file, length: 1.5, secondPulse: false, holdBright: true) }
            try FileManager.default.removeItem(at: file)
            print("Static recording passed. \(packets) original H.264 frames reach \(packetEnd.seconds) s. Audio \(audio).")
        }
    }

    @MainActor static func recordingLifecycle(_ clips: [CaptureClip], scratch: URL) async throws {
        let fm = FileManager.default
        let destination = scratch.appendingPathComponent("Recording.mp4")
        var protectedData: Data?
        for (index, clip) in clips.enumerated() {
            let recording = try CaptureRecording(destination: destination)
            let config = recording.configuration
            precondition(config.outputFileType == .mp4 && config.videoCodecType == .h264)
            precondition(config.outputURL != destination && config.outputURL.lastPathComponent == "recording.mp4")
            // Feed a real H.264/AAC MP4 to the same staging URL used by the OS recorder.
            // Substitute only the OS delegate event ordering and the screen input.
            try await clip.write(to: config.outputURL)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.outputURL.path)
            if index == 0 { try ACLFixture.allow(config.outputURL) }
            precondition(fm.fileExists(atPath: config.outputURL.path))
            if index == 0 {
                precondition(!fm.fileExists(atPath: destination.path))
                recording.complete(error: nil)
                recording.complete(error: QError("Late callback"))
            } else {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(20))
                    recording.complete(error: nil)
                }
            }
            guard let file = try await recording.finalize(started: true, timeout: .seconds(2)) else {
                throw QError("Expected a finished recording.")
            }
            precondition(!fm.fileExists(atPath: config.outputURL.path))
            precondition(recording.finished && fm.fileExists(atPath: file.path))
            let mode = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            precondition(mode?.intValue == 0o600)
            let publishedACL = try ACLFixture.present(file)
            precondition(!publishedACL)
            try await checkSignals(file, length: index == 0 ? 1.5 : 3, secondPulse: index > 0)
            if let protectedData {
                let preserved = try Data(contentsOf: destination)
                precondition(file != destination && preserved == protectedData)
                try fm.removeItem(at: file)
            } else {
                precondition(file == destination)
                protectedData = try Data(contentsOf: destination)
            }
        }
        try fm.removeItem(at: destination)
        let interrupted = try CaptureRecording(destination: destination)
        try await clips[0].write(to: interrupted.configuration.outputURL)
        guard let recovered = try await interrupted.finalize(started: true, timeout: .milliseconds(30)) else {
            throw QError("A valid movie with a missing callback was lost.")
        }
        precondition(interrupted.warning != nil && recovered != destination)
        try await checkSignals(recovered, length: 1.5, secondPulse: false)
        try fm.removeItem(at: recovered)
        for scenario in ["cancelled", "denied", "damaged", "timeout"] {
            let file = try CaptureRecording(destination: destination)
            try Data("unfinished".utf8).write(to: file.configuration.outputURL)
            switch scenario {
            case "denied":
                file.complete(error: NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue))
            case "damaged":
                file.complete(error: nil)
            default: break
            }
            do {
                let published = try await file.finalize(started: scenario != "cancelled", timeout: .milliseconds(30))
                precondition(scenario == "cancelled" && published == nil)
            } catch {
                precondition(scenario != "cancelled")
                if scenario == "denied" { precondition(CaptureSettings.message(for: error).contains("denied")) }
                if scenario == "timeout" { precondition(error.localizedDescription.contains("confirm")) }
            }
            precondition(!fm.fileExists(atPath: destination.path) && fm.fileExists(atPath: file.configuration.outputURL.path))
            let preserved = try Data(contentsOf: file.configuration.outputURL)
            precondition(preserved == Data("unfinished".utf8))
            try fm.removeItem(at: file.configuration.outputURL)
        }
        print("Recording passed. Private MP4 commits, early and delayed completion, collision protection, valid timeout recovery and preservation of unfinished files.")
    }

    static func repeatedSaves(_ scratch: URL) async throws {
        let fm = FileManager.default
        let dark = try image(30), bright = try image(190)
        let base = CMTime(value: 392_501, timescale: 1)
        let first = scratch.appendingPathComponent("Replay A.mp4")
        let second = scratch.appendingPathComponent("Replay B.mp4")
        let settings = CaptureSettings(audio: .both, history: 5)
        let capture = try CaptureReplay(width: 320, height: 180, settings: settings, automaticIdleFrames: false,
                                        progress: { _ in }, failed: { fatalError($0) })
        func feed(_ source: CaptureReplay, frames: Range<Int>, mono: Bool = false) throws {
            for i in frames {
                let time = base + CMTime(value: Int64(i), timescale: 30)
                let high = (18..<36).contains(i)
                let low = (54..<72).contains(i)
                let system = try audio(at: time, rate: 48_000, channels: 2, value: high ? 0.5 : 0)
                let mic = try audio(at: time, rate: 44_100, channels: 1, value: mono ? (high ? 0.5 : 0) : (low ? -0.5 : 0))
                source.queue.sync {
                    source.receive(high ? bright : dark, at: time)
                    source.receiveAudio(system)
                    source.receiveAudio(mic, microphone: true)
                }
            }
        }
        try feed(capture, frames: 0..<45)
        let short = try await capture.snapshot()
        async let outputA: Void = short.write(to: first)
        try feed(capture, frames: 45..<90)
        let long = try await capture.snapshot()
        capture.freeze()
        await capture.close()
        async let outputB: Void = long.write(to: second)
        _ = try await (outputA, outputB)
        let bytes = try Data(contentsOf: first)
        do {
            try await long.write(to: first)
            fatalError("A clip overwrote an existing recording.")
        } catch let error as CocoaError where error.code == .fileWriteFileExists {}
        let preserved = try Data(contentsOf: first)
        let permissions = try fm.attributesOfItem(atPath: first.path)[.posixPermissions] as? NSNumber
        let acl = try ACLFixture.present(first)
        let names = try fm.contentsOfDirectory(atPath: scratch.path)
        precondition(bytes == preserved && permissions?.intValue == 0o600 && !acl)
        precondition(!names.contains { $0.hasPrefix(".clip-") })
        try await checkSignals(first, length: 1.5, secondPulse: false)
        try await checkSignals(second, length: 3, secondPulse: true)
        try fm.removeItem(at: first)
        try fm.removeItem(at: second)
        try await staticEnd(short, scratch: scratch)
        try await reorderedEnd(short, scratch: scratch)
        try await recordingLifecycle([short, long], scratch: scratch)
        let root = scratch.appendingPathComponent(".quant-recordings", isDirectory: true)
        let entries = try fm.contentsOfDirectory(atPath: root.path)
        precondition(entries == [".quant-owner-v1"], "Unexpected recording sessions remain: \(entries)")
        try fm.removeItem(at: root)

        // Recreate the encoder after a stop and deliberately send unwanted sources.
        for mode in [CaptureAudio.none, .microphone] {
            let next = try CaptureReplay(width: 320, height: 180, settings: CaptureSettings(audio: mode, history: 5),
                                         automaticIdleFrames: false, progress: { _ in }, failed: { fatalError($0) })
            let blank = try? await next.snapshot()
            precondition(blank == nil)
            try feed(next, frames: 0..<45, mono: true)
            let clip = try await next.snapshot()
            await next.close()
            precondition(clip.audio.isEmpty && (clip.microphone.isEmpty == (mode == .none)))
            let saved = try await clip.save(in: scratch)
            precondition(saved.lastPathComponent.hasPrefix("Clip-") && saved.pathExtension == "mp4")
            if mode == .none {
                let tracks = try await AVURLAsset(url: saved).loadTracks(withMediaType: .audio)
                precondition(tracks.isEmpty)
            } else {
                try await checkSignals(saved, length: 1.5, secondPulse: false)
            }
            try fm.removeItem(at: saved)
        }
        print("Repeated replay passed. Overlapping 1.5 s and 3 s exports, fresh silent and mono sessions, unsolicited audio excluded.")
    }

    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw QError("Pass a scratch directory.") }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let scratch = root.appendingPathComponent("Capture-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        // Optimized precondition failures can exit without any error text on CI.
        func stage(_ name: String) {
            print("CaptureTests: \(name)")
            fflush(nil)
        }
        stage("background continuity")
        try await backgroundContinuity()
        stage("lifecycle")
        try await lifecycle()
        stage("settings and permissions")
        try await settingsAndPermissions()
        stage("staging")
        try await stagingSafety(scratch)
        stage("repeated saves")
        try await repeatedSaves(scratch)
        stage("keyframes during motion")
        try await keyframeDuringMotion()
        stage("audio boundaries and live idle timer")
        try await edgeTiming(scratch)
        stage("privacy")
        try await privacy(scratch)
        let leftovers = try fm.contentsOfDirectory(atPath: scratch.path)
        precondition(leftovers.isEmpty, "Unfinished files left in capture directory: \(leftovers)")
    }
}
