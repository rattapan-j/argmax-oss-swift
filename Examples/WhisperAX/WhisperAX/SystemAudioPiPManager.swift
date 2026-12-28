import Foundation
import AVFoundation
import AVKit
import UIKit
import Darwin
import WhisperKit

private final class PiPHostView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}

@MainActor
final class SystemAudioPiPManager: NSObject, ObservableObject {
    static let shared = SystemAudioPiPManager()

    @Published var liveSubtitle: String = "พร้อมรับเสียงซับไทย..."
    @Published var isRunning: Bool = false

    private let udpPort: UInt16 = 49215
    private var udpSocket: Int32 = -1
    private var udpReadSource: DispatchSourceRead?
    private let udpQueue = DispatchQueue(label: "com.argmaxinc.WhisperAX.udpAudio", qos: .userInteractive)

    private let audioLock = NSLock()
    private var incomingSamples: [Float] = []

    private var pollTimer: Timer?
    private var heartbeatTimer: Timer?
    private var whisperKit: WhisperKit?
    private var rollingSamples: [Float] = []
    private var isTranscribing = false

    private var silentEngine: AVAudioEngine?
    private var silentPlayer: AVAudioPlayerNode?

    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private weak var pipHostView: PiPHostView?
    private weak var floatingButton: UIButton?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.installFloatingButton()
            }
        }
    }

    func installFloatingButton() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else { return }

        if let existing = floatingButton {
            window.bringSubviewToFront(existing)
            return
        }

        let hostView = PiPHostView(frame: CGRect(x: window.bounds.width - 142, y: 92, width: 126, height: 34))
        hostView.autoresizingMask = [.flexibleLeftMargin, .flexibleBottomMargin]
        hostView.backgroundColor = .clear
        hostView.alpha = 0.05
        hostView.isUserInteractionEnabled = false
        window.addSubview(hostView)
        self.pipHostView = hostView

        let btn = UIButton(type: .system)
        btn.setTitle("Live Sub (PiP)", for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 13, weight: .bold)
        btn.setTitleColor(.white, for: .normal)
        btn.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.92)
        btn.layer.cornerRadius = 16
        btn.frame = CGRect(x: window.bounds.width - 142, y: 54, width: 126, height: 32)
        btn.autoresizingMask = [.flexibleLeftMargin, .flexibleBottomMargin]
        btn.addTarget(self, action: #selector(togglePiPMode), for: .touchUpInside)
        window.addSubview(btn)
        self.floatingButton = btn

        setupPiP()
        enqueueTextFrame("พร้อมรับเสียงซับไทย...")
    }

    @objc private func togglePiPMode() {
        if isRunning {
            stop()
        } else {
            Task { await start() }
        }
    }

    func start() async {
        installFloatingButton()
        floatingButton?.setTitle("กำลังโหลด...", for: .normal)

        if whisperKit == nil {
            guard let modelFolder = findDownloadedModelFolder() else {
                floatingButton?.setTitle("โหลดโมเดลก่อน!", for: .normal)
                return
            }
            let config = WhisperKitConfig(
                modelFolder: modelFolder,
                prewarm: true,
                load: true,
                download: false
            )
            guard let kit = try? await WhisperKit(config) else {
                floatingButton?.setTitle("โหลดไม่สำเร็จ", for: .normal)
                return
            }
            self.whisperKit = kit
        }

        isRunning = true
        liveSubtitle = "พร้อมรับเสียงซับไทย..."
        floatingButton?.setTitle("หยุดซับลอย", for: .normal)
        floatingButton?.backgroundColor = UIColor.systemRed.withAlphaComponent(0.9)

        setupAudioSessionAndKeepAlive()
        startUDPReceiver()
        setupPiP()
        enqueueTextFrame(liveSubtitle)

        if let pip = pipController {
            if pip.isPictureInPicturePossible {
                pip.startPictureInPicture()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.pipController?.startPictureInPicture()
                }
            }
        }

        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollNewAudio() }
        }

        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.enqueueTextFrame(self.liveSubtitle)
            }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        stopUDPReceiver()
        stopAudioKeepAlive()

        audioLock.lock()
        incomingSamples.removeAll()
        audioLock.unlock()
        rollingSamples.removeAll()

        isRunning = false
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        floatingButton?.setTitle("Live Sub (PiP)", for: .normal)
        floatingButton?.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.92)
    }

    private func startUDPReceiver() {
        stopUDPReceiver()

        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return }

        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = udpPort.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        guard bindResult == 0 else {
            close(sock)
            return
        }

        self.udpSocket = sock

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: udpQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var buffer = [UInt8](repeating: 0, count: 16384)
            while true {
                let bytesRead = recv(sock, &buffer, buffer.count, 0)
                if bytesRead <= 0 { break }
                let floatCount = bytesRead / MemoryLayout<Float>.size
                if floatCount > 0 {
                    let receivedFloats = buffer.withUnsafeBytes { rawPtr -> [Float] in
                        let typed = rawPtr.bindMemory(to: Float.self)
                        return Array(typed.prefix(floatCount))
                    }
                    self.audioLock.lock()
                    self.incomingSamples.append(contentsOf: receivedFloats)
                    if self.incomingSamples.count > 160000 {
                        self.incomingSamples.removeFirst(self.incomingSamples.count - 160000)
                    }
                    self.audioLock.unlock()
                }
            }
        }
        source.setCancelHandler {
            close(sock)
        }
        source.resume()
        self.udpReadSource = source
    }

    private func stopUDPReceiver() {
        if let source = udpReadSource {
            udpReadSource = nil
            udpSocket = -1
            source.cancel()
        } else if udpSocket >= 0 {
            close(udpSocket)
            udpSocket = -1
        }
    }

    private func findDownloadedModelFolder() -> String? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let enumerator = FileManager.default.enumerator(at: docs, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return nil
        }
        for case let url as URL in enumerator {
            let encoderPath = url.appendingPathComponent("AudioEncoder.mlmodelc").path
            if FileManager.default.fileExists(atPath: encoderPath) {
                return url.path
            }
        }
        return nil
    }

    private func setupAudioSessionAndKeepAlive() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)

        if silentEngine == nil {
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)

            if let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
               let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600) {
                buffer.frameLength = 1600
                engine.connect(player, to: engine.mainMixerNode, format: format)
                engine.mainMixerNode.outputVolume = 0.0
                try? engine.start()
                player.scheduleBuffer(buffer, at: nil, options: .loops)
                player.play()
                self.silentEngine = engine
                self.silentPlayer = player
            }
        } else if silentEngine?.isRunning == false {
            try? silentEngine?.start()
            silentPlayer?.play()
        }
    }

    private func stopAudioKeepAlive() {
        silentPlayer?.stop()
        silentEngine?.stop()
        silentPlayer = nil
        silentEngine = nil
    }

    private func setupPiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let hostView = pipHostView else { return }

        if pipController == nil {
            let contentSource = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: hostView.displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: contentSource)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true

            pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] pip, change in
                Task { @MainActor in
                    guard let self, self.isRunning, change.newValue == true, !pip.isPictureInPictureActive else { return }
                    pip.startPictureInPicture()
                }
            }
            self.pipController = controller
        }
    }

    private func pollNewAudio() {
        audioLock.lock()
        let newFloats = incomingSamples
        incomingSamples.removeAll(keepingCapacity: true)
        audioLock.unlock()

        guard !newFloats.isEmpty else { return }

        rollingSamples.append(contentsOf: newFloats)
        if rollingSamples.count > 96000 {
            rollingSamples.removeFirst(rollingSamples.count - 96000)
        }

        runTranscription()
    }

    private func runTranscription() {
        guard !isTranscribing, let kit = whisperKit, rollingSamples.count >= 24000 else { return }

        let recentSlice = rollingSamples.suffix(24000)
        let sumSquares = recentSlice.reduce(Float(0)) { $0 + ($1 * $1) }
        let rms = sqrt(sumSquares / Float(recentSlice.count))
        guard rms > 0.002 else { return }

        isTranscribing = true
        let samplesSnapshot = rollingSamples

        Task {
            defer { isTranscribing = false }
            var options = DecodingOptions()
            options.language = "th"
            options.task = .transcribe
            options.withoutTimestamps = true
            options.suppressBlank = true
            if let results = try? await kit.transcribe(audioArray: samplesSnapshot, decodeOptions: options),
               let text = results.first?.text.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                self.liveSubtitle = text
                self.enqueueTextFrame(text)
            }
        }
    }

    private func enqueueTextFrame(_ text: String) {
        guard let displayLayer = pipHostView?.displayLayer else { return }

        let width = 480
        let height = 130
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var pixelBufferOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBufferOut
        )
        guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            if let ctx = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) {
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1.0, y: -1.0)

                UIGraphicsPushContext(ctx)
                UIColor(white: 0.08, alpha: 0.95).setFill()
                UIBezierPath(rect: CGRect(x: 0, y: 0, width: width, height: height)).fill()

                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineBreakMode = .byWordWrapping

                let textAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 22, weight: .semibold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph
                ]
                let textRect = CGRect(x: 18, y: 16, width: width - 36, height: height - 32)
                (text as NSString).draw(in: textRect, withAttributes: textAttrs)
                UIGraphicsPopContext()
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var formatDesc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard let videoFormat = formatDesc else { return }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: videoFormat,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )

        if let sb = sampleBuffer {
            if displayLayer.status == .failed {
                displayLayer.flush()
            }
            displayLayer.enqueue(sb)
        }
    }
}

extension SystemAudioPiPManager: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            if self.isRunning {
                self.stop()
            }
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            self.floatingButton?.setTitle("PiP Error", for: .normal)
        }
    }
}

extension SystemAudioPiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(seconds: 3600, preferredTimescale: 1))
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) { completionHandler() }
}
