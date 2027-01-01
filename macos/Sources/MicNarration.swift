import AudioToolbox
import Darwin
import Foundation

/// A completed Record Voice take. AudioToolbox locates the PCM range so
/// the Rust engine need not parse arbitrary WAV headers or reopen a device.
struct MicNarration: Encodable {
    let source, destination: String
    let device: UInt32
    let inode: UInt64
    let offset, frames: Int64

    private init(input: URL, output: URL) throws {
        let invalid = QError("Choose a finished 48 kHz mono WAV from Record Voice.")
        var info = stat()
        var audio: AudioFileID?
        guard input.isFileURL, lstat(input.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              AudioFileOpenURL(input as CFURL, .readPermission, kAudioFileWAVEType, &audio) == noErr,
              let file = audio else { throw invalid }
        defer { AudioFileClose(file) }

        func read<T>(_ property: AudioFilePropertyID, into value: inout T) throws {
            try withUnsafeMutableBytes(of: &value) { storage in
                var size = UInt32(storage.count)
                guard let address = storage.baseAddress,
                      AudioFileGetProperty(file, property, &size, address) == noErr,
                      size == storage.count else { throw invalid }
            }
        }
        var format = AudioStreamBasicDescription()
        var start: Int64 = 0, bytes: UInt64 = 0
        try read(kAudioFilePropertyDataFormat, into: &format)
        try read(kAudioFilePropertyDataOffset, into: &start)
        try read(kAudioFilePropertyAudioDataByteCount, into: &bytes)
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsSignedInteger)
                == kAudioFormatFlagIsSignedInteger,
              format.mSampleRate == 48_000, format.mChannelsPerFrame == 1, format.mBitsPerChannel == 16,
              format.mBytesPerFrame == 2, start >= 44, start <= info.st_size,
              bytes > 0, bytes.isMultiple(of: 2), bytes <= UInt64(info.st_size - start) else { throw invalid }
        source = input.path
        destination = output.path
        device = UInt32(bitPattern: info.st_dev)
        inode = info.st_ino
        offset = start
        frames = Int64(bytes / 2)
        try MicWAV.checkLength(frames, channels: 1)
    }

    static func export(_ input: URL, in folder: URL) async throws -> URL {
        try Task.checkCancellation()
        let output = try Q.uniqueOutput("Narration-Clean", ext: "wav", in: folder)
        let stage = try QExportStage(in: folder, access: .ownerOnly)
        let file = stage.workspace.appendingPathComponent("speech.wav")
        let take = try MicNarration(input: input, output: file)
        do {
            _ = try await Q.run("quant-mac-engine", ["--clean-narration"], input: JSONEncoder().encode(take))
            try Task.checkCancellation()
            try MicWAV.verify(file, frames: take.frames, channels: 1)
        } catch {
            try Task.checkCancellation()
            throw QError("Couldn’t reduce background noise. Check the original recording and free disk space.")
        }
        return try stage.publish(file, to: output)
    }
}
