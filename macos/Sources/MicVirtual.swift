import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Only offer a duplex virtual cable. A device name alone is never evidence
/// that the output is a loopback, and a numeric ID may be reused on reconnect.
struct MicVirtualDevice: Identifiable, Equatable, Sendable {
    static let quantUID = "org.quant-community.mac.virtual-mic"
    let id: AudioDeviceID
    let uid: String
    let name: String

    init?(id: AudioDeviceID, uid: String, name: String, transport: UInt32,
          alive: Bool, rate: Double, inputs: UInt32, outputs: UInt32) {
        guard id != kAudioObjectUnknown, !uid.isEmpty, !name.isEmpty, alive,
              transport == kAudioDeviceTransportTypeVirtual, rate == 48_000,
              inputs > 0, outputs >= 2 else { return nil }
        self.id = id
        self.uid = uid
        self.name = name
    }

    init?(_ device: AudioHardwareDevice) {
        guard let transport = try? device.transportType, transport == kAudioDeviceTransportTypeVirtual,
              let name = try? device.name, let uid = try? device.uid, let alive = try? device.isAlive,
              let rate = try? device.nominalSampleRate, let streams = try? device.streams,
              let input = streams.first(where: { (try? $0.direction) == .input }),
              let output = streams.first(where: { (try? $0.direction) == .output }),
              let source = try? input.virtualFormat, let sink = try? output.virtualFormat,
              source.mSampleRate == rate, sink.mSampleRate == rate else { return nil }
        self.init(id: device.id, uid: uid, name: name, transport: transport, alive: alive, rate: rate,
                  inputs: source.mChannelsPerFrame, outputs: sink.mChannelsPerFrame)
    }

    func validate(current: Self?, input: AudioDeviceID, output: AudioDeviceID) throws {
        guard self == current else { throw Self.unavailable }
        guard input != id, input != kAudioObjectUnknown, output != id else {
            throw QError("Choose a different microphone and Mac sound output to avoid a feedback loop.")
        }
    }

    static var unavailable: QError {
        QError("The virtual microphone is unavailable. Check the device, set it to 48 kHz and refresh the list.")
    }

    static func checkMonitor() throws {
        guard let output = try? AudioHardwareSystem.shared.defaultOutputDevice,
              let transport = try? output.transportType,
              ![kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
                kAudioDeviceTransportTypeAutoAggregate].contains(transport) else {
            throw QError("Choose headphones as your Mac sound output before monitoring.")
        }
    }
}

/// One producer (post-limiter) and one consumer (AUHAL), both real-time.
/// Separate clocks can drift. Prime with a short lead, re-prime on underrun
/// and discard stale audio on the reader side instead of accumulating delay.
final class MicVirtualBuffer: @unchecked Sendable {
    private static let capacity = 32_768
    private let samples = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let producer = Atomic<Int>(0)
    private let reader = Atomic<Int>(0)
    private let failed = Atomic<Bool>(false)
    private let signal = Atomic<Bool>(false)
    private var primed = false // AUHAL callback only
    private var lastRead = 0 // MicLiveEngine only
    private var lastProgress = ContinuousClock.now

    deinit { samples.deallocate() }

    // Configuration notifications can arrive on another queue. Cut audio
    // before waiting for the actor to tear down both audio endpoints.
    func invalidate() { failed.store(true, ordering: .releasing) }

    func append(_ source: UnsafePointer<Float>?, frames: Int) {
        let start = producer.load(ordering: .relaxed)
        guard frames > 0, frames <= Self.capacity - (start - reader.load(ordering: .acquiring)) else {
            failed.store(true, ordering: .releasing)
            return
        }
        let offset = start % Self.capacity
        let first = min(frames, Self.capacity - offset)
        if let source {
            samples.advanced(by: offset).update(from: source, count: first)
            if first < frames { samples.update(from: source.advanced(by: first), count: frames - first) }
        } else {
            samples.advanced(by: offset).update(repeating: 0, count: first)
            if first < frames { samples.update(repeating: 0, count: frames - first) }
        }
        producer.store(start + frames, ordering: .releasing)
    }

    func render(_ list: UnsafeMutablePointer<AudioBufferList>?, frames: Int) -> OSStatus {
        guard let list, list.pointee.mNumberBuffers == 1, list.pointee.mBuffers.mNumberChannels == 2,
              Int(list.pointee.mBuffers.mDataByteSize) >= frames * 2 * MemoryLayout<Float>.size,
              let out = list.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
            failed.store(true, ordering: .releasing)
            return kAudio_ParamError
        }
        guard !failed.load(ordering: .acquiring) else {
            out.update(repeating: 0, count: frames * 2)
            return noErr
        }
        let end = producer.load(ordering: .acquiring)
        var start = reader.load(ordering: .relaxed)
        let lead = max(512, frames)
        if end - start > max(6144, lead * 3) { start = end - 2 * lead }
        if !primed && end - start < frames + lead {
            out.update(repeating: 0, count: frames * 2)
            return noErr
        }
        let count = min(frames, end - start)
        var audible = false
        for i in 0..<count {
            let raw = samples[(start + i) % Self.capacity]
            let value = raw.isFinite ? min(1, max(-1, raw)) : 0
            out[2 * i] = value
            out[2 * i + 1] = value
            if abs(value) > 0.0001 { audible = true }
        }
        primed = count == frames
        if !primed { out.advanced(by: count * 2).update(repeating: 0, count: (frames - count) * 2) }
        if audible { signal.store(true, ordering: .releasing) }
        reader.store(start + count, ordering: .releasing)
        return noErr
    }

    // Only actual reads of processed samples count. An idle callback writing
    // zeros is neither proof of signal nor a sign of a healthy input graph.
    func check(now: ContinuousClock.Instant = .now) throws -> Bool {
        let position = reader.load(ordering: .acquiring)
        if position != lastRead {
            lastRead = position
            lastProgress = now
        }
        guard !failed.load(ordering: .acquiring), now - lastProgress < .seconds(2) else {
            throw MicVirtualDevice.unavailable
        }
        return signal.exchange(false, ordering: .acquiringAndReleasing)
    }
}

private let micVirtualRender: AURenderCallback = { context, _, _, _, frames, list in
    Unmanaged<MicVirtualBuffer>.fromOpaque(context).takeUnretainedValue().render(list, frames: Int(frames))
}

/// Dedicated output-only AUHAL. Never writes a system property, changes a
/// hardware rate, or falls back to the default device on failure.
final class MicVirtualOutput {
    let buffer = MicVirtualBuffer()
    private let target: MicVirtualDevice
    private let input: AudioDeviceID
    private var unit: AudioUnit?
    private var nextCheck = ContinuousClock.now
    private var signalUntil = ContinuousClock.now

    init(target: MicVirtualDevice, input: AudioDeviceID) {
        self.target = target
        self.input = input
    }

    private func validate() throws {
        guard let output = try? AudioHardwareSystem.shared.defaultOutputDevice else {
            throw MicVirtualDevice.unavailable
        }
        try target.validate(current: MicVirtualDevice(AudioHardwareDevice(id: target.id)),
                            input: input, output: output.id)
        if let unit {
            var id: AudioDeviceID = 0
            var size = UInt32(MemoryLayout.size(ofValue: id))
            guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                       0, &id, &size) == noErr, id == target.id else {
                throw MicVirtualDevice.unavailable
            }
        }
    }

    func start() throws {
        try validate()
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let instance else {
            throw MicVirtualDevice.unavailable
        }
        unit = instance
        func set<T>(_ key: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: UInt32, _ value: T) throws {
            let status = withUnsafeBytes(of: value) {
                AudioUnitSetProperty(instance, key, scope, bus, $0.baseAddress, UInt32($0.count))
            }
            guard status == noErr else { throw MicVirtualDevice.unavailable }
        }
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(0))
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(1))
        try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, target.id)
        let format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, format)
        try set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                AURenderCallbackStruct(inputProc: micVirtualRender, inputProcRefCon: Unmanaged.passUnretained(buffer).toOpaque()))
        guard AudioUnitInitialize(instance) == noErr else { throw MicVirtualDevice.unavailable }
        try validate()
        try Task.checkCancellation()
        guard AudioOutputUnitStart(instance) == noErr else { throw MicVirtualDevice.unavailable }
    }

    func check() throws -> Bool {
        if ContinuousClock.now >= nextCheck {
            try validate()
            nextCheck = .now + .milliseconds(500)
        }
        let now = ContinuousClock.now
        if try buffer.check(now: now) { signalUntil = now + .milliseconds(750) }
        return now < signalUntil
    }

    func stop() {
        guard let unit else { return }
        buffer.invalidate()
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    deinit { stop() }
}
