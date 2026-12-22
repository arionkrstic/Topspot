#if TOPSPOT_TRAFFIC_PIP
import AVKit
import AVFoundation
import CoreMedia
import CoreVideo
import SwiftUI
import UIKit

// No audio track, Now Playing registration, remote commands or automatic start.
// The inline view is the source of a live video of actual aggregate transfer rates.
final class TrafficSurface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}
struct TrafficPreview: UIViewRepresentable {
    let player: TrafficPiP
    func makeUIView(context: Context) -> TrafficSurface { player.surface }
    func updateUIView(_ view: TrafficSurface, context: Context) {}
}

@MainActor
final class TrafficPiP: NSObject, ObservableObject, AVPictureInPictureControllerDelegate,
                        AVPictureInPictureSampleBufferPlaybackDelegate {
    let surface = TrafficSurface()
    @Published private(set) var open = false
    @Published private(set) var message: String?
    @Published private(set) var restore = false
    private var movie = TrafficMovie()
    private var pip: AVPictureInPictureController?
    private weak var gateway: GatewayController?
    private var timer: Timer?
    private var possible: NSKeyValueObservation?
    private var timeout: Task<Void, Never>?
    private var ownsSession = false
    private var starting = false
    private var stopping = false
    private let audio = AVAudioSession.sharedInstance()
    private var pool: CVPixelBufferPool?
    private let width = 640, height = 288

    var showingVideo: Bool {
        guard let pip, !stopping, movie.playing else { return false }
        return pip.isPictureInPictureActive && !pip.isPictureInPictureSuspended
    }
    func start(_ gateway: GatewayController) {
        guard !open, gateway.running, gateway.activeTransport != nil,
              UIApplication.shared.applicationState == .active else { return }
        message = nil
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            message = "Picture in Picture isn’t available on this iPhone."; return
        }
        do {
            try audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            guard audio.categoryOptions.contains(.mixWithOthers) else { throw MonitorError.mix }
            try audio.setActive(true); ownsSession = true
            guard movie.begin(serving: gateway.running && gateway.activeTransport != nil,
                              foreground: UIApplication.shared.applicationState == .active,
                              mix: audio.categoryOptions.contains(.mixWithOthers)) else { throw MonitorError.mix }
        } catch {
            releaseAudio(); message = "Can’t mix with other audio. PiP stayed off."; return
        }
        self.gateway = gateway
        gateway.trafficMonitor = self
        restore = false; stopping = false; starting = false; open = true
        let layer = surface.display
        layer.videoGravity = .resizeAspect
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let player = AVPictureInPictureController(contentSource: source)
        player.delegate = self; player.requiresLinearPlayback = true
        player.canStartPictureInPictureAutomaticallyFromInline = false
        pip = player
        possible = player.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.pip === player else { return }
                self.tryStart()
            }
        }
        timeout = Task { @MainActor [weak self, weak player] in
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            guard !Task.isCancelled, let self, let player, self.pip === player, !player.isPictureInPictureActive else { return }
            self.message = "PiP couldn’t start. Check Settings › General › Picture in Picture."
            self.finish()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted), name: AVAudioSession.interruptionNotification, object: audio)
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        let clock = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = clock; RunLoop.main.add(clock, forMode: .common)
        tick()
    }
    private enum MonitorError: Error { case mix }
    @objc private func interrupted() { Task { @MainActor in self.stop() } }
    private func tryStart() {
        guard !starting, !stopping, surface.window != nil, let pip, pip.isPictureInPicturePossible,
              gateway?.running == true, gateway?.activeTransport != nil,
              UIApplication.shared.applicationState == .active else { return }
        starting = true; pip.startPictureInPicture()
    }
    func stop() {
        guard open, !stopping else { return }
        stopping = true
        timer?.invalidate(); timer = nil; possible = nil; timeout?.cancel()
        releaseAudio()
        guard let player = pip, player.isPictureInPictureActive else { finish(); return }
        timeout = Task { @MainActor [weak self, weak player] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self, let player, self.pip === player, self.stopping else { return }
            self.finish()
        }
        player.stopPictureInPicture()
    }
    private func releaseAudio() {
        if ownsSession { try? audio.setActive(false); ownsSession = false }
    }
    private func finish() {
        timeout?.cancel(); timeout = nil; possible = nil
        NotificationCenter.default.removeObserver(self)
        timer?.invalidate(); timer = nil
        pip?.delegate = nil; pip?.contentSource = nil; pip = nil
        surface.display.sampleBufferRenderer.flush(removingDisplayedImage: true); pool = nil
        if gateway?.trafficMonitor === self { gateway?.trafficMonitor = nil }
        releaseAudio(); movie.end(); open = false; gateway = nil
    }
    func consumeRestore(active: Bool, running: Bool) -> Bool {
        let result = movie.consumePocket(active: active, running: running)
        if result || !running { restore = false }
        return result
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ player: AVPictureInPictureController) {
        guard pip === player, !stopping else { return }; timeout?.cancel(); possible = nil
    }
    func pictureInPictureController(_ player: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard pip === player else { return }; message = "PiP isn’t available right now."; finish()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ player: AVPictureInPictureController) {
        if pip === player { finish() }
    }
    func pictureInPictureController(_ player: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping @Sendable (Bool) -> Void) {
        guard pip === player, !stopping, gateway?.activeTransport != nil, movie.requestPocket(running: gateway?.running == true) else { completion(false); return }
        restore = true; completion(true)
    }
    func pictureInPictureController(_ player: AVPictureInPictureController, setPlaying playing: Bool) {
        guard pip === player, !stopping else { return }; movie.pause(!playing); player.invalidatePlaybackState()
        if playing { tick() }
    }
    func pictureInPictureControllerIsPlaybackPaused(_ player: AVPictureInPictureController) -> Bool { !movie.playing }
    func pictureInPictureControllerTimeRangeForPlayback(_ player: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    func pictureInPictureController(_ player: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    func pictureInPictureController(_ player: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(_ player: AVPictureInPictureController) -> Bool { true }

    private func tick() {
        guard !stopping, let gateway, gateway.running, gateway.activeTransport != nil,
              audio.category == .playback, audio.categoryOptions.contains(.mixWithOthers) else { stop(); return }
        guard movie.playing, pip?.isPictureInPictureSuspended != true else { return }
        let renderer = surface.display.sampleBufferRenderer
        if renderer.status == .failed { message = "Traffic video stopped."; stop(); return }
        guard renderer.isReadyForMoreMediaData else { return }
        let sample = gateway.traffic.value
        movie.append(down: sample.downloadRate, up: sample.uploadRate)
        guard let frame = frame(cellular: gateway.cellularAvailable) else { message = "Can’t display traffic video."; stop(); return }
        renderer.enqueue(frame); tryStart()
    }
    private func frame(cellular: Bool) -> CMSampleBuffer? {
        if pool == nil {
            let options: [String: Any] = [kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String:Any]]
            CVPixelBufferPoolCreate(nil, nil, options as CFDictionary, &pool)
        }
        var pixel: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == 0, let pixel,
              CVPixelBufferLockBaseAddress(pixel, []) == 0 else { return nil }
        let canvas = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        if let canvas { draw(canvas, cellular: cellular) }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        guard canvas != nil else { return nil }
        var format: CMVideoFormatDescription?, buffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixel, formatDescriptionOut: &format) == 0,
              let format, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixel,
                formatDescription: format, sampleTiming: &timing, sampleBufferOut: &buffer) == 0, let buffer else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return buffer
    }
    private func draw(_ c: CGContext, cellular: Bool) {
        c.translateBy(x: 0, y: CGFloat(height)); c.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(c); defer { UIGraphicsPopContext() }
        UIColor(red: 0.025, green: 0.05, blue: 0.11, alpha: 1).setFill()
        c.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let mint = UIColor(red: 0.31, green: 1, blue: 0.79, alpha: 1)
        let sky = UIColor(red: 0.34, green: 0.75, blue: 1, alpha: 1)
        func label(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: UIColor) {
            (s as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold), .foregroundColor: color])
        }
        guard let latest = movie.samples.last else { return }
        label(cellular ? "TOPSPOT   /   Mbps" : "NO CELLULAR", 32, 17, 25, cellular ? .white : .systemOrange)
        for up in [false,true] {
            let color = up ? sky : mint
            let values = movie.samples.map { up ? $0.up : $0.down }
            let peak = max(values.max() ?? 0, 125_000)
            let rate = (up ? latest.up : latest.down) / 125_000
            label((up ? "↑ " : "↓ ") + String(format: rate < 10 ? "%.2f" : "%.1f", rate), up ? 338 : 28, 59, 60, color)
            c.saveGState(); c.setLineCap(.round); c.setStrokeColor(color.cgColor); c.setLineWidth(9)
            c.setShadow(offset: .zero, blur: 15, color: color.cgColor)
            for (index, value) in values.reversed().enumerated() {
                let x = 601 - CGFloat(index) * 16
                c.move(to: CGPoint(x: x, y: 200)); c.addLine(to: CGPoint(x: x, y: 200 + (up ? 1 : -1) * (2 + 62 * CGFloat(value / peak))))
            }
            c.strokePath(); c.restoreGState()
        }
    }
}
#endif
