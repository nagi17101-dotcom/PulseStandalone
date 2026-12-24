import AVKit
import AVFoundation
import SwiftUI

final class VideoSurface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

struct Preview: UIViewRepresentable {
    let hud: PictureInPicture
    func makeUIView(context: Context) -> VideoSurface { hud.view }
    func updateUIView(_ view: VideoSurface, context: Context) {}
}

@MainActor
final class PictureInPicture: NSObject, ObservableObject,
    AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    let view = VideoSurface()
    private var controller: AVPictureInPictureController?
    private var pool: CVPixelBufferPool?
    private var format: CMVideoFormatDescription?
    private var paused = false
    private let width = 640
    private let height = 320
    private let color = CGColorSpaceCreateDeviceRGB()
    private var activeAudio = false
    private var attempt = 0
    var onStop: (() -> Void)?
    @Published private(set) var presenting = false
    @Published private(set) var issue = ""
    var supported: Bool { controller != nil }

    override init() {
        super.init()
        view.backgroundColor = .black
        view.display.videoGravity = .resizeAspect
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess
        else { issue = "Video tamponu oluşturulamadı."; return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            issue = "Bu cihaz PiP desteklemiyor."
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: view.display, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.requiresLinearPlayback = true
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        controller = pip
    }

    func toggle() {
        if presenting { stop(); return }
        guard let controller else { return }
        issue = ""
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try audio.setActive(true)
            activeAudio = true
            presenting = true
            paused = false
            controller.invalidatePlaybackState()
            attempt += 1
            startWhenReady(attempt, remaining: 20)
        } catch { issue = error.localizedDescription }
    }

    private func startWhenReady(_ id: Int, remaining: Int) {
        guard presenting, id == attempt, let controller else { return }
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
        } else if remaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.startWhenReady(id, remaining: remaining - 1)
            }
        } else {
            issue = "PiP hazır değil. Önizlemeyi görünür tutup tekrar deneyin."
            finish()
        }
    }

    func stop() {
        attempt += 1
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        finish()
        view.display.sampleBufferRenderer.flush()
    }

    private func finish() {
        paused = false
        presenting = false
        if activeAudio {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            activeAudio = false
        }
    }

    func render(_ sample: PulseSnapshot, thermal: String, app: String) {
        guard !paused, let pool else { return }
        let renderer = view.display.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        var buffer: CVPixelBuffer?
        let cap = [kCVPixelBufferPoolAllocationThresholdKey as String: 5] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, cap, &buffer) == kCVReturnSuccess,
              let buffer, draw(buffer, sample, thermal, app) else { return }
        if format == nil {
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                imageBuffer: buffer, formatDescriptionOut: &format) == noErr else { return }
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 3),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var frame: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &frame) == noErr,
            let frame else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: true),
              CFArrayGetCount(attachments) == 1 else { return }
        let entry = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(entry, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        renderer.enqueue(frame)
    }

    private func draw(_ buffer: CVPixelBuffer, _ s: PulseSnapshot, _ thermal: String, _ app: String) -> Bool {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: color, bitmapInfo: flags) else { return false }
        ctx.setFillColor(UIColor(red: 0.035, green: 0.055, blue: 0.08, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        let accent: UIColor = s.source == 3 ? .systemOrange : .systemMint
        func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: UIColor) {
            (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: .bold),
                .foregroundColor: color
            ])
        }
        label(s.source == 3 ? "MOCK  /  FPS" : s.source == 2 ? "ORT. FPS" : "FPS", 36, 23, 28, accent)
        label(s.fps.reading(), 30, 55, 112, accent)
        label("%1 LOW", 340, 29, 28, .lightGray)
        label(s.low1.reading(), 340, 63, 80, .white)
        func gauge(_ name: String, _ value: String, _ x: CGFloat, _ tint: UIColor = .white) {
            label(name, x, 184, 22, .lightGray)
            label(value, x, 208, 42, tint)
        }
        gauge("GÜÇ", s.powerText, 36, accent)
        gauge("CPU", s.cpu.isFinite ? "%" + s.cpu.reading() : "—", 232)
        gauge("GPU", s.gpu.isFinite ? "%" + s.gpu.reading() : "—", 366)
        gauge("PİL", s.battery_c.isFinite ? s.battery_c.reading(1) + "°" : "—", 500)
        let memory = s.app_ram.isFinite ? "  ·  " + s.app_ram.reading() + " MB" : ""
        let name = app.count > 18 ? String(app.prefix(17)) + "…" : app
        label(thermal + (name.isEmpty ? "" : "  ·  " + name) + memory, 36, 272, 24, .lightGray)
        return true
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        finish()
        onStop?()
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        issue = error.localizedDescription
        finish()
        onStop?()
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        paused = !playing
        controller.invalidatePlaybackState()
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { paused }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) { completionHandler() }
}
