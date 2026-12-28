import ReplayKit
import AVFoundation
import Darwin

class SampleHandler: RPBroadcastSampleHandler {
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    private var udpSocket: Int32 = -1
    private var destAddr = sockaddr_in()
    private let udpPort: UInt16 = 49215

    override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        setupUDPSocket()
    }

    override func broadcastFinished() {
        closeUDPSocket()
    }

    private func setupUDPSocket() {
        closeUDPSocket()
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return }

        var nosigpipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = udpPort.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        self.udpSocket = sock
        self.destAddr = addr
    }

    private func closeUDPSocket() {
        if udpSocket >= 0 {
            close(udpSocket)
            udpSocket = -1
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp else { return }
        if udpSocket < 0 {
            setupUDPSocket()
        }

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

        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: inputBuffer.mutableAudioBufferList
        )
        guard copyStatus == noErr else { return }

        let ratio = targetFormat.sampleRate / inFmt.sampleRate
        let outCapacity = AVAudioFrameCount(Double(frameCount) * ratio) + 32
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

        var error: NSError?
        var consumed = false
        let status = conv.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, error == nil, outputBuffer.frameLength > 0,
              let floatData = outputBuffer.floatChannelData?[0] else { return }

        let byteCount = Int(outputBuffer.frameLength) * MemoryLayout<Float>.size
        let data = Data(bytes: floatData, count: byteCount)
        sendOverUDP(data)
    }

    private func sendOverUDP(_ data: Data) {
        guard udpSocket >= 0, !data.isEmpty else { return }
        let maxChunkSize = 4096
        var offset = 0

        while offset < data.count {
            let chunkLength = min(maxChunkSize, data.count - offset)
            let chunk = data.subdata(in: offset..<(offset + chunkLength))
            chunk.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var addrCopy = destAddr
                withUnsafePointer(to: &addrCopy) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        _ = sendto(udpSocket, baseAddress, chunkLength, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            offset += chunkLength
        }
    }
}
