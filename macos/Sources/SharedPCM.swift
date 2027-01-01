import AVFoundation
import os

/// Feed one PCM buffer per conversion. Signal a temporary gap on a second
/// request so the converter keeps its history for the next block.
enum QPCM {
    static func convert(_ input: AVAudioPCMBuffer, using converter: AVAudioConverter,
                        to output: AVAudioPCMBuffer, error: inout NSError?) -> AVAudioConverterOutputStatus {
        // The 26 SDK marks the callback Sendable, 27 marks it non-Sendable.
        // PCM storage can be borrowed from Core Media. Atomically claim it
        // once and keep this callback inside the synchronous conversion.
        let pending = OSAllocatedUnfairLock<AVAudioPCMBuffer?>(uncheckedState: input)
        return converter.convert(to: output, error: &error) { _, flag in
            let sample = pending.withLockUnchecked { pending in
                let sample = pending
                pending = nil
                return sample
            }
            flag.pointee = sample == nil ? .noDataNow : .haveData
            return sample
        }
    }
}
