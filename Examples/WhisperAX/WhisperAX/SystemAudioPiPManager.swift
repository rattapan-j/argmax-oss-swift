import Foundation
import AVFoundation
import AVKit
import UIKit
import WhisperKit

@MainActor
final class SystemAudioPiPManager: NSObject, ObservableObject {
    static let shared = SystemAudioPiPManager()

    @Published var liveSubtitle: String = "พร้อมรับเสียงซับไทย..."
    @Published var isRunning: Bool = false

    private let appGroupID = "group.com.argmaxinc.WhisperAX"
    private var readOffset: UInt64 = 0
    private var pollTimer: Timer?
    private var heartbeatTimer: Timer?
    private var whisperKit: WhisperKit?
    private var rollingSamples: [Float] = []
    private var isTranscribing = false

    private var pipController: AVPictureInPictureController?
    private let sampleBufferLayer = AVSampleBufferDisplayLayer()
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

        let btn = UIButton(type: .system)
        btn.setTitle("Live Sub (PiP)", for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 13, weight: .bold)
        btn.setTitleColor(.white, for: .normal)
        btn.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.92)
        btn.layer.cornerRadius = 16
        btn.frame = CGRect(x: window.bounds.width - 142, y: 54, width: 126, height: 32)
        btn.autoresizingMask = [.flexibleLeftMargin, .flexibleBottomMargin]
        btn.addTarget(self, action: #selector(togglePiPMode), for: .touchUpInside)

        sampleBufferLayer.frame = CGRect(x: window.bounds.width - 142, y: 90, width: 126, height: 34)
        sampleBufferLayer.opacity = 0.01
        window.layer.addSublayer(sampleBufferLayer)
        window.addSubview(btn)
        self.floatingButton = btn
    }

    @objc private func togglePiPMode() {
        if isRunning {
            stop()
        } else {
            Task { await start() }
        }
    }

    func start() async {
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
        floatingButton?.setTitle("หยุดซับลอย", for: .normal)
        floatingButton?.backgroundColor = UIColor.systemRed.withAlphaComponent(0.9)

        setupAudioSession()
        setupPiP()
        enqueueTextFrame("พร้อมรับเสียงซับไทย...")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.pipController?.startPictureInPicture()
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
        isRunning = false
        pipController?.stopPictureInPicture()
        floatingButton?.setTitle("Live Sub (PiP)", for: .normal)
        floatingButton?.backgroundColor = UIColor.systemIndigo.withAlphaComponent(0.92)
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

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func setupPiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController == nil {
            let contentSource = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: sampleBufferLayer,
                playbackDelegate: self
            )
            pipController = AVPictureInPictureController(contentSource: contentSource)
            pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        }
    }

    private func pollNewAudio() {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let fileURL = containerURL.appendingPathComponent("system_audio.pcm")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let fileSize = attrs[.size] as? UInt64 else { return }

        if fileSize < readOffset {
            readOffset = 0
        }
        let bytesAvailable = fileSize - readOffset
        guard bytesAvailable >= 16000 * 4 else { return }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return }
        try? handle.seek(toOffset: readOffset)
        let data = handle.readData(ofLength: Int(bytesAvailable))
        try? handle.close()
        readOffset += UInt64(data.count)

        let newFloats = data.withUnsafeBytes { rawBuffer -> [Float] in
            Array(rawBuffer.bindMemory(to: Float.self))
        }

        rollingSamples.append(contentsOf: newFloats)
        if rollingSamples.count > 96000 {
            rollingSamples.removeFirst(rollingSamples.count - 96000)
        }

        runTranscription()
    }

    private func runTranscription() {
        guard !isTranscribing, let kit = whisperKit, rollingSamples.count >= 24000 else { return }
        isTranscribing = true
        let samplesSnapshot = rollingSamples

        Task {
            defer { isTranscribing = false }
            var options = DecodingOptions()
            options.language = "th"
            options.task = .transcribe
            if let results = try? await kit.transcribe(audioArray: samplesSnapshot, decodeOptions: options),
               let text = results.first?.text.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                self.liveSubtitle = text
                self.enqueueTextFrame(text)
            }
        }
    }

    private func enqueueTextFrame(_ text: String) {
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
            if sampleBufferLayer.status == .failed {
                sampleBufferLayer.flush()
            }
            sampleBufferLayer.enqueue(sb)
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
