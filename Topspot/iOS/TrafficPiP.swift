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
    private var connectionID: UUID?
    private var currentConnection: Bool {
        guard let connectionID, let gateway else { return false }
        return gateway.running && gateway.activeTransport != nil && gateway.liveConnectionID == connectionID
    }
    private var timer: Timer?
    private var possible: NSKeyValueObservation?
    private var timeout: Task<Void, Never>?
    private var ownsSession = false
    private var audioChange: (before: AudioConfiguration, applied: AudioConfiguration)?
    private var lifetime = TrafficPiPLifetime()
    private var observers: [NSObjectProtocol] = []
    private let audio = AVAudioSession.sharedInstance()
    private var pool: CVPixelBufferPool?
    private let width = 640, height = 288

    var showingVideo: Bool {
        guard let pip, currentConnection, !lifetime.stopping, movie.playing else { return false }
        return pip.isPictureInPictureActive && !pip.isPictureInPictureSuspended
    }
    func start(_ gateway: GatewayController) {
        guard !open, gateway.running, gateway.activeTransport != nil, let connectionID = gateway.liveConnectionID,
              UIApplication.shared.applicationState == .active else { return }
        message = nil
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            message = "Picture in Picture isn’t available on this iPhone."; return
        }
        do {
            try acquireAudio()
            guard movie.begin(serving: gateway.running && gateway.activeTransport != nil && gateway.liveConnectionID == connectionID,
                              foreground: UIApplication.shared.applicationState == .active,
                              mix: audio.categoryOptions.contains(.mixWithOthers)) else { throw MonitorError.mix }
        } catch {
            message = "Can’t mix with other audio. PiP stayed off."
            releaseAudio()
            return
        }
        self.gateway = gateway; self.connectionID = connectionID
        gateway.trafficMonitor = self
        restore = false; lifetime.open(); open = true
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
            self.stop()
        }
        observeAudio(for: player)
        let clock = Timer(timeInterval: 1, repeats: true) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, let player, self.pip === player else { return }
                self.tick()
            }
        }
        timer = clock; RunLoop.main.add(clock, forMode: .common)
        tick()
    }
    private func observeAudio(for player: AVPictureInPictureController) {
        // Block observers receive the actual notification (no Objective-C selector
        // arity). Each registration belongs to one player, including queued delivery.
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self, weak player] note in
                if note.name == AVAudioSession.interruptionNotification,
                   let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                   AVAudioSession.InterruptionType(rawValue: raw) == .ended { return }
                MainActor.assumeIsolated {
                    guard let self, let player, self.pip === player else { return }
                    self.stop()
                }
            })
        }
    }
    private enum MonitorError: Error { case mix }
    private func tryStart() {
        guard surface.window != nil, let pip, pip.isPictureInPicturePossible,
              currentConnection,
              UIApplication.shared.applicationState == .active, lifetime.requestStart() else { return }
        pip.startPictureInPicture()
    }
    func stop() {
        // A user close, interruption or gateway stop supersedes an unconsumed
        // expansion request, even if AVKit already sent didStop.
        movie.cancelPocket(); restore = false
        let action = lifetime.requestStop()
        guard action != .none else { return }
        timer?.invalidate(); timer = nil; possible = nil; timeout?.cancel()
        movie.end()
        surface.display.sampleBufferRenderer.flush(removingDisplayedImage: true)
        releaseAudio()
        guard action == .stopPlayer, let player = pip else { finish(); return }
        // Keep this player and delegate through its terminal callback. If its start
        // races this stop, didStart sends a second stop to exactly that player.
        timeout = Task { @MainActor [weak self, weak player] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self, let player, self.pip === player, self.lifetime.stopping else { return }
            player.stopPictureInPicture()
            guard self.pip === player else { return } // synchronous stop callback
            self.finish(terminal: false)
        }
        player.stopPictureInPicture()
    }

    private struct AudioConfiguration: Equatable {
        let category: AVAudioSession.Category, mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions, policy: AVAudioSession.RouteSharingPolicy

        init(_ audio: AVAudioSession) {
            category = audio.category; mode = audio.mode
            options = audio.categoryOptions; policy = audio.routeSharingPolicy
        }
        func restore(on audio: AVAudioSession) throws {
            try audio.setCategory(category, mode: mode, policy: policy, options: options)
        }
    }
    private func acquireAudio() throws {
        // A previous cleanup could have been denied. Don't replace its receipt
        // with the already-modified category on a subsequent start.
        if ownsSession || audioChange != nil {
            releaseAudio()
            guard !ownsSession, audioChange == nil else { throw MonitorError.mix }
        }
        let before = AudioConfiguration(audio)
        try audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        let applied = AudioConfiguration(audio)
        audioChange = (before, applied) // activation can still fail after this write
        guard audio.categoryOptions.contains(.mixWithOthers) else { throw MonitorError.mix }
        try audio.setActive(true); ownsSession = true
    }
    private func releaseAudio() {
        guard let change = audioChange else { return }
        // A later configuration belongs to another audio user; don't rewrite or
        // deactivate it. Topspot has no other audio owner in either profile.
        guard AudioConfiguration(audio) == change.applied else {
            audioChange = nil; ownsSession = false; return
        }
        if ownsSession {
            let deactivated: Void? = try? audio.setActive(false)
            guard deactivated != nil else {
                message = "PiP stopped, but iOS couldn’t release its audio session."; return
            }
            ownsSession = false
        }
        if change.before != change.applied {
            do { try change.before.restore(on: audio) }
            catch { message = "PiP stopped, but iOS couldn’t restore its audio settings."; return }
        }
        audioChange = nil
    }
    private func finish(terminal: Bool = true) {
        timeout?.cancel(); timeout = nil; possible = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        timer?.invalidate(); timer = nil
        let retiring = pip
        pip = nil
        // AVKit's delegate is weak. Following a forced detach leave it able to
        // reject a very late start, without retaining the controller or the UI.
        if terminal { retiring?.delegate = nil }
        retiring?.contentSource = nil
        surface.display.sampleBufferRenderer.flush(removingDisplayedImage: true); pool = nil
        if gateway?.trafficMonitor === self { gateway?.trafficMonitor = nil }
        releaseAudio(); movie.end(); lifetime.finish(); connectionID = nil; open = false; gateway = nil
    }
    func consumeRestore(active: Bool, running: Bool) -> Bool {
        let result = movie.consumePocket(active: active, running: running)
        if result || !running { restore = false }
        return result
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ player: AVPictureInPictureController) {
        guard pip === player, !lifetime.didStart() else { player.stopPictureInPicture(); return }
        guard currentConnection else { stop(); return }
        timeout?.cancel(); possible = nil
    }
    func pictureInPictureController(_ player: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard pip === player else { return }
        if !lifetime.stopping { message = "PiP isn’t available right now." }
        finish()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ player: AVPictureInPictureController) {
        if pip === player { finish() }
    }
    func pictureInPictureController(_ player: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping @Sendable (Bool) -> Void) {
        guard pip === player, !lifetime.stopping, movie.requestPocket(running: currentConnection) else { completion(false); return }
        restore = true; completion(true)
    }
    func pictureInPictureController(_ player: AVPictureInPictureController, setPlaying playing: Bool) {
        guard pip === player, !lifetime.stopping, playing != movie.playing else { return }
        movie.pause(!playing)
        if !playing { surface.display.sampleBufferRenderer.flush(removingDisplayedImage: true) }
        player.invalidatePlaybackState()
        if playing { tick() }
    }
    func pictureInPictureControllerIsPlaybackPaused(_ player: AVPictureInPictureController) -> Bool { pip !== player || !movie.playing }
    func pictureInPictureControllerTimeRangeForPlayback(_ player: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    func pictureInPictureController(_ player: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    func pictureInPictureController(_ player: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(_ player: AVPictureInPictureController) -> Bool { true }

    /// An actual relay/cellular boundary invalidates the last frame and its
    /// baseline, not the player's lifetime or the pending Pocket Mode request.
    func resetTrafficMeasurement() {
        movie.resetTimeline()
        surface.display.sampleBufferRenderer.flush(removingDisplayedImage: true)
    }

    private func tick() {
        guard !lifetime.stopping, let gateway, currentConnection,
              audio.category == .playback, audio.categoryOptions.contains(.mixWithOthers) else { stop(); return }
        guard movie.playing else { return }
        if pip?.isPictureInPictureSuspended == true { movie.resetTimeline(); return }
        let renderer = surface.display.sampleBufferRenderer
        if renderer.status == .failed { message = "Traffic video stopped."; stop(); return }
        guard renderer.isReadyForMoreMediaData else { return }
        let cellular = gateway.cellularAvailable
        if cellular {
            let totals = gateway.trafficMovieTotals()
            movie.observe(at: .now, down: totals.down, up: totals.up)
        }
        guard let frame = frame(cellular: cellular) else { message = "Can’t display traffic video."; stop(); return }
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
        label(cellular ? "TOPSPOT   /   Mbps" : "NO CELLULAR", 32, 17, 25, cellular ? .white : .systemOrange)
        guard cellular, let latest = movie.samples.last else {
            label(cellular ? "Measuring traffic…" : "No relay rates", 28, 85, 38, .white); return
        }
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
