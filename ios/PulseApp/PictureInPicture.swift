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
    // The two layouts of the PC version: 0 a strip, 1 six cores. 2 shows both, since iOS allows one PiP window. Drawn at 1.5 times size, about the sharpness a PiP window can show.
    @Published var layout = UserDefaults.standard.object(forKey: "hudLayout") as? Int
        ?? (UserDefaults.standard.bool(forKey: "hudCores") ? 1 : 0) { didSet { layoutChanged("hudLayout", layout) } }
    @Published var details = UserDefaults.standard.bool(forKey: "hudDetails") { didSet { layoutChanged("hudDetails", details) } }
    private let width = 1080
    private var coresHeight: Int { details ? 459 : 351 }
    private var height: Int { layout == 0 ? 270 : layout == 1 ? coresHeight : 270 + coresHeight }
    var aspect: CGFloat { CGFloat(width) / CGFloat(height) }
    private var last: (PulseSnapshot, Double?)?
    private var shown = ""
    private let color = CGColorSpaceCreateDeviceRGB()
    private var activeAudio = false
    private var attempt = 0
    var onStop: (() -> Void)?
    @Published private(set) var presenting = false
    @Published private(set) var issue = ""
    var active: Bool { controller?.isPictureInPictureActive == true }
    var supported: Bool { controller != nil }

    override init() {
        super.init()
        view.backgroundColor = .black
        view.display.videoGravity = .resizeAspect
        makePool()
        guard pool != nil else { return }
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

    private func layoutChanged(_ key: String, _ value: Any) {
        UserDefaults.standard.set(value, forKey: key)
        makePool()
        if let last { render(last.0, recording: last.1) }
    }

    private func makePool() {
        pool = nil
        format = nil
        shown = ""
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
        shown = ""
    }

    private func finish() {
        paused = false
        presenting = false
        if activeAudio {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            activeAudio = false
        }
    }

    func render(_ sample: PulseSnapshot, recording: Double?) {
        last = (sample, recording)
        guard !paused, let pool else { return }
        // Everything except FPS changes once a second at most. Do not draw the same picture twice.
        let key = "\(Int(Date().timeIntervalSince1970)) \(sample.source) \(recording != nil) "
            + (layout == 1 ? "" : sample.fps.reading())
        guard key != shown else { return }
        let renderer = view.display.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        var buffer: CVPixelBuffer?
        let cap = [kCVPixelBufferPoolAllocationThresholdKey as String: 5] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, cap, &buffer) == kCVReturnSuccess,
              let buffer, draw(buffer, sample, recording) else { return }
        if format == nil {
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                imageBuffer: buffer, formatDescriptionOut: &format) == noErr else { return }
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 1),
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
        shown = key
    }

    private static let time: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "HH:mm:ss"
        return format
    }()

    private static func tone(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    /// Text centred on y. anchor 0 starts at x, 0.5 centres on it and 1 ends there.
    private func write(_ text: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: Int,
                       _ weight: UIFont.Weight = .bold, anchor: CGFloat = 0.5, room: CGFloat = 138) {
        func attributes(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            [.font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: Self.tone(color)]
        }
        let string = text as NSString
        let width = string.size(withAttributes: attributes(size)).width
        let look = attributes(width > room ? size * room / width : size)
        let box = string.size(withAttributes: look)
        string.draw(at: CGPoint(x: x - box.width * anchor, y: y - box.height / 2), withAttributes: look)
    }

    private func draw(_ buffer: CVPixelBuffer, _ s: PulseSnapshot, _ recording: Double?) -> Bool {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: color, bitmapInfo: flags) else { return false }
        // Work in the PC version's units, 720 wide with y pointing down.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.5, y: -1.5)
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        func fill(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Int) {
            ctx.setFillColor(Self.tone(color).cgColor)
            ctx.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        fill(0, 0, 720, CGFloat(height) / 1.5, 0x0D0F14)
        if layout != 1 { drawStrip(ctx, s, recording, fill) }
        if layout == 2 {
            fill(16, 179, 688, 2, 0x262C3A)
            ctx.translateBy(x: 0, y: 180)
        }
        if layout != 0 { drawCores(ctx, s, recording != nil && layout == 1, fill) }
        return true
    }

    private typealias Fill = (CGFloat, CGFloat, CGFloat, CGFloat, Int) -> Void

    private func dot(_ ctx: CGContext, _ x: CGFloat, _ y: CGFloat, _ color: Int) {
        ctx.setFillColor(Self.tone(color).cgColor)
        ctx.fillEllipse(in: CGRect(x: x - 7, y: y - 7, width: 14, height: 14))
    }

    private func drawStrip(_ ctx: CGContext, _ s: PulseSnapshot, _ recording: Double?, _ fill: Fill) {
        let charge = s.charging
        let watts = s.live_w.isFinite ? s.live_w : s.system_w.isFinite ? s.system_w : s.watts
        let game = s.app_cpu.isFinite
        let cells: [(String, String, Int)] = [
            ("FPS", s.fps.reading(), 0x77DFAC),
            charge.map { ($0.whole ? "ŞARJ W" : "PİLE W", $0.watts.reading(1), 0x9BE86B) }
                ?? (s.live_w.isFinite ? "≈WATT" : "WATT", s.power == 3 ? "Şarj" : watts.reading(2), 0xF6BB68),
            ("PİL °C", s.battery_c.reading(1), 0xFF8982),
            (game ? "OYUN CPU %" : "CPU %", (game ? s.app_cpu : s.cpu).reading(), 0x80B6FF),
            ("GPU %", s.gpu.reading(), 0xBC9BFF)
        ]
        for (index, cell) in cells.enumerated() {
            let x = 72 + 144 * CGFloat(index)
            if index > 0 { fill(144 * CGFloat(index), 18, 2, 98, 0x262C3A) }
            write(cell.0, x, 32, 25, 0xD8DFEB, .semibold, room: 130)
            write(cell.1, x, 86, cell.1.count >= 5 ? 44 : 54, cell.2, .heavy, room: 130)
        }
        fill(16, 129, 688, 2, 0x262C3A)
        dot(ctx, 25, 155, recording != nil && s.source != 4 ? 0xFF635F : s.source == 3 ? 0xF6BB68 : s.source == 4 ? 0x5FB4FF : 0x81E6BB)
        write(recording.map(clock) ?? (s.source == 3 ? "MOCK" : s.source == 4 ? "OYUN" : "CANLI"), 42, 155, 23, 0xEDF2FA, anchor: 0, room: 130)
        if details && s.cpu_c.isFinite && s.gpu_c.isFinite {
            write("CPU ≈" + s.cpu_c.reading() + "°C", 274, 155, 24, 0xA7CCFF, room: 177)
            write("GPU ≈" + s.gpu_c.reading() + "°C", 461, 155, 24, 0xCDAFFF, room: 177)
        } else {
            write(details ? "Isı tahmini bekleniyor" : "PULSE", 360, 155, 23, 0xA1AABC, .semibold, room: 340)
        }
        write(Self.time.string(from: Date()), 698, 155, 23, 0xC3CAD9, .semibold, anchor: 1, room: 130)
    }

    private func drawCores(_ ctx: CGContext, _ s: PulseSnapshot, _ recording: Bool, _ fill: Fill) {
        let loads = s.coreLoads
        for index in 0..<6 {
            let load = index < loads.count ? loads[index] : .nan
            let fast = index >= 4
            let color = fast ? 0xC6A1FF : 0x81C4FF
            let x = 120 + CGFloat(index % 3) * 240
            let y = CGFloat(index / 3) * CGFloat(coresHeight) / 3
            write(coreName(index, of: 6), x - 62, y + 44, 34, color, room: 60)
            write(load.isFinite ? load.reading() + "%" : "—", x + 38, y + 44, 40, 0xF4F7FC, room: 120)
            fill(x - 98, y + 79, 196, 11, 0x2A3242)
            fill(x - 98, y + 79, 196 * CGFloat(load.isFinite ? min(100, max(0, load)) : 0) / 100, 11, color)
            guard details else { continue }
            let mhz = fast ? s.p_mhz : s.e_mhz, watts = s.coreWatts(index)
            var parts = [String]()
            if mhz.isFinite { parts.append("≈" + (mhz / 1000).reading(2) + " GHz") }
            if watts.isFinite { parts.append("≈" + watts.reading(2) + " W") }
            write(parts.isEmpty ? "—" : parts.joined(separator: "  "), x, y + 118, 22, 0xD2DAEB, .semibold, room: 222)
        }
        if recording { dot(ctx, 13, 13, 0xFF635F) }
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
