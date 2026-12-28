import ReplayKit
import AVFoundation

class SampleHandler: RPBroadcastSampleHandler {
    private let appGroupID = "group.com.argmaxinc.WhisperAX"
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var fileHandle: FileHandle?
    private var audioFileURL: URL?
    private let maxFileSize: UInt64 = 8_000_000

    override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let fileURL = containerURL.appendingPathComponent("system_audio.pcm")
        self.audioFileURL = fileURL

        FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
        self.fileHandle = try? FileHandle(forWritingTo: fileURL)
    }

    override func broadcastFinished() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp else { return }
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee else { return }

        if inputFormat == nil || inputFormat?.sampleRate != asbd.mSampleRate || inputFormat?.channelCount != asbd.mChannelsPerFrame {
            var mutableASBD = asbd
            if let newFormat = AVAudioFormat(streamDescription: &mutableASBD) {
                inputFormat = newFormat
                converter = AVAudioConverter(from: newFormat, to: targetFormat)
            }
        }

        guard let inFmt = inputFormat, let conv = converter else { return }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0, let inputBuffer = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: frameCount) else { return }
        inputBuffer.frameLength = frameCount

        CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: inputBuffer.mutableAudioBufferList
        )

        let ratio = targetFormat.sampleRate / inFmt.sampleRate
        let outCapacity = AVAudioFrameCount(Double(frameCount) * ratio) + 16
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

        var error: NSError?
        var consumed = false
        conv.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard error == nil, outputBuffer.frameLength > 0, let floatData = outputBuffer.floatChannelData?[0] else { return }
        let byteCount = Int(outputBuffer.frameLength) * MemoryLayout<Float>.size
        let data = Data(bytes: floatData, count: byteCount)

        writeToSharedBuffer(data)
    }

    private func writeToSharedBuffer(_ data: Data) {
        guard let fileURL = audioFileURL else { return }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? UInt64, size > maxFileSize {
            try? fileHandle?.truncateFile(atOffset: 0)
        }
        _ = try? fileHandle?.seekToEnd()
        try? fileHandle?.write(contentsOf: data)
    }
}
