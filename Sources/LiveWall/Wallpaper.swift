import AppKit
import AVFoundation

// MARK: - Wallpaper source

enum WallpaperSource {
    case video(URL)
    case image(URL)

    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "bmp"]

    static func classify(_ url: URL) -> WallpaperSource? {
        switch url.pathExtension.lowercased() {
        case let ext where videoExtensions.contains(ext): return .video(url)
        case let ext where imageExtensions.contains(ext): return .image(url)
        default: return nil
        }
    }

    /// Picks a random supported media file inside a folder (top level only).
    static func randomIn(_ folder: URL) -> URL? {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey]
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return nil }
        let supported = items.filter { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true || values?.isHidden == true { return false }
            return classify(url) != nil
        }
        return supported.randomElement()
    }

    var url: URL {
        switch self {
        case .video(let url): return url
        case .image(let url): return url
        }
    }
}

// MARK: - Power settings

enum BatteryBehavior: String, CaseIterable {
    case pause
    case thirtyFPS
    case firstFrame
    case lowDecode

    var label: String {
        switch self {
        case .pause: return "Pause"
        case .thirtyFPS: return "30 fps"
        case .firstFrame: return "First frame"
        case .lowDecode: return "Low power"
        }
    }
}

struct AppSettings {
    var powerBehavior: BatteryBehavior = .pause
    var pauseOnDisplaySleep = true
    var libraryFolders: [String] = []
    /// Playback frame-rate cap (nil = source rate). Also applied while
    /// power-saving degrade mode is active.
    var fpsLimit: Double? = nil
    /// Wallpaper video volume, 0...1.
    var volume: Float = 1.0
    /// Video alignment mode on screen.
    var alignment: Int = 0
    /// Horizontal position offset percent, -100...100 (0 = centered).
    var positionX: Int = 0
    /// Vertical position offset percent, -100...100 (0 = centered).
    var positionY: Int = 0
    /// Playback rate multiplier, 0.25...2.
    var playbackRate: Double = 1.0
    /// Hide the app icon from the Dock (menu-bar only).
    var hideDockIcon = true
    /// Pause the wallpaper when a near-fullscreen window hides the desktop.
    var pauseWhenOccluded = true
}

enum WallpaperAlignment: Int, CaseIterable {
    case fit = 0
    case fill = 1
    case stretch = 2

    var label: String {
        switch self {
        case .fit: return "Fit"
        case .fill: return "Fill"
        case .stretch: return "Stretch"
        }
    }

    var gravity: AVLayerVideoGravity {
        switch self {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        case .stretch: return .resize
        }
    }

    var contentsGravity: CALayerContentsGravity {
        switch self {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        case .stretch: return .resize
        }
    }
}

// MARK: - Wallpaper window (never steals focus or clicks)

final class WallpaperWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Frame-decimated renderer

/// Copies frames from the player's video output at a capped rate and paints
/// them into a plain layer. Used both for the user-set frame-rate limit and
/// for degraded mode, so the player keeps decoding but the desktop redraws
/// less often (and AVPlayerLayer is hidden to avoid a double presentation).
final class DecimatedLayerView: NSView {
    private let contentLayer = CALayer()
    private let ciContext: CIContext
    private var timer: Timer?
    private weak var output: AVPlayerItemVideoOutput?
    private weak var player: AVPlayer?

    var fps: Double = 30
    var alignment: WallpaperAlignment = .fill {
        didSet { contentLayer.contentsGravity = alignment.contentsGravity }
    }
    /// Center offset in points, from the user's position sliders.
    var positionOffset: CGSize = .zero {
        didSet { applyPosition() }
    }

    private func applyPosition() {
        let frame = bounds
        contentLayer.bounds = frame
        contentLayer.position = CGPoint(x: frame.midX + positionOffset.width,
                                        y: frame.midY + positionOffset.height)
    }

    /// nil = no frame throttling. true = repaint at `fps`. false = stop.
    var running: Bool? = nil {
        didSet { applyRunning() }
    }

    private func applyRunning() {
        guard let running else {
            stop()
            return
        }
        running ? start() : stop()
    }

    override init(frame frameRect: NSRect) {
        // Render into sRGB so the layer's image commit can skip a full-frame
        // color conversion each tick.
        if let cs = NSColorSpace.sRGB.cgColorSpace {
            ciContext = CIContext(options: [.workingColorSpace: cs])
        } else {
            ciContext = CIContext()
        }
        super.init(frame: frameRect)
        wantsLayer = true
        contentLayer.bounds = bounds
        contentLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        contentLayer.contentsGravity = .resizeAspectFill
        contentLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(contentLayer)
    }

    override func layout() {
        super.layout()
        contentLayer.bounds = bounds
        contentLayer.position = CGPoint(x: bounds.midX + positionOffset.width,
                                        y: bounds.midY + positionOffset.height)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func attach(player: AVPlayer?, output: AVPlayerItemVideoOutput?) {
        self.player = player
        self.output = output
    }

    private func start() {
        guard timer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 1.0 / fps, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Renders the video frame at point size (1×) with a centered aspect-fill
    /// crop. The layer's resizeAspectFill upscales to the display, which is
    /// acceptable for a wallpaper and cuts CI pixel work by ~4× vs Retina 2×.
    private func frame(for buffer: CVPixelBuffer) -> CGImage? {
        let extent = contentLayer.bounds
        guard extent.width > 0, extent.height > 0 else { return nil }
        let renderW = extent.width
        let renderH = extent.height
        let image = CIImage(cvImageBuffer: buffer)
        let imageW = image.extent.width
        let imageH = image.extent.height
        let scaled: CIImage
        switch alignment {
        case .fill:
            let scale = max(renderW / imageW, renderH / imageH)
            scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let originX = (renderW - imageW * scale) / 2
            let originY = (renderH - imageH * scale) / 2
            // The crop rect must be passed to createCGImage itself; cropping first
            // and rendering from a zero-origin rect misaligned the output and left
            // an unpainted strip along one edge.
            return ciContext.createCGImage(scaled, from: CGRect(x: -originX, y: -originY,
                                                                 width: renderW, height: renderH))
        case .fit:
            let scale = min(renderW / imageW, renderH / imageH)
            scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        case .stretch:
            let scaleX = renderW / imageW
            let scaleY = renderH / imageH
            scaled = image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        }
        // The transform places the frame relative to the CI origin; map it into
        // the render rect so createCGImage picks the right region.
        let frameOrigin = scaled.extent.origin
        return ciContext.createCGImage(scaled, from: CGRect(x: frameOrigin.x, y: frameOrigin.y,
                                                             width: renderW, height: renderH))
    }

    /// Renders the latest available frame without advancing time. Used by the
    /// freeze-on-first-frame power mode so the compositor keeps the frozen
    /// desktop alive at near-zero cost.
    func paintLatest() {
        guard let output else { return }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: itemTime),
              let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil),
              let image = frame(for: buffer) else { return }
        contentLayer.contents = image
    }

    private var missCount = 0
    private var okCount = 0

    private func tick() {
        guard let output else {
            if missCount < 5 { missCount += 1; NSLog("LiveWall: tick no-output") }
            return
        }
        // The video output must be queried with an item time derived from host
        // time; player.currentTime() returns a media time that does not map to
        // a decodable frame here, so hasNewPixelBuffer never fires and the
        // desktop stays black while playing.
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: itemTime),
              let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
            if missCount < 5 {
                missCount += 1
                NSLog("LiveWall: tick miss itemTime=\(itemTime.seconds) playerTime=\(player?.currentTime().seconds ?? -1)")
            }
            return
        }
        okCount += 1
        if okCount <= 3 || okCount % 150 == 0 {
            NSLog("LiveWall: tick ok count=\(okCount)")
        }
        if let image = frame(for: buffer) {
            contentLayer.contents = image
        }
    }
}

// MARK: - Per-screen window plus its render layers

final class ScreenLayers {
    let window: WallpaperWindow
    let view: NSView
    var playerLayer: AVPlayerLayer?
    var imageLayer: CALayer?
    let timerView: DecimatedLayerView

    init(screen: NSScreen) {
        window = WallpaperWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 2)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isOpaque = true
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false

        view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        window.contentView = view

        timerView = DecimatedLayerView(frame: view.bounds)
        timerView.autoresizingMask = [.width, .height]
        timerView.isHidden = true
        view.addSubview(timerView)
    }
}

// MARK: - Manages one wallpaper window per screen

final class WallpaperManager {
    static var fpsPresets: [(fps: Double, label: String)] = [
        (15, "15"), (24, "24"), (30, "30"), (60, "60")
    ]

    /// Frame-throttling target for the current playback mode; nil means run
    /// at the player's own rate (zero throttling overhead).
    private var targetFPS: Double? {
        if degraded { return 30 }
        return settings.fpsLimit
    }

    /// Low-resolution copy of the current video, swapped in on battery so the
    /// hardware decoder processes fewer pixels. nil when none exists.
    private var lowResURL: URL?

    /// Height (pixels) of the low-res copy's first video track; nil until known.
    private var lowResHeight: CGFloat?

    /// Height (pixels) of the currently playing video track; nil until known.
    private var currentHeight: CGFloat?

    /// Finds the low-resolution companion file for the current video: same
    /// folder, `<base>_low.mp4`. Loads its track height asynchronously so the
    /// swap decision knows how cheap it is.
    private func refreshLowResURL() {
        lowResURL = nil
        lowResHeight = nil
        guard case .video(let url) = currentSource else { return }
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let candidates = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)
        guard let lower = candidates?.first(where: {
            $0.pathExtension.lowercased() == "mp4"
                && $0.lastPathComponent.hasPrefix("\(base)_low")
        }) else {
            NSLog("LiveWall: refreshLowResURL no companion for \(base); folder=\(folder.path)")
            return
        }
        NSLog("LiveWall: refreshLowResURL found \(lower.lastPathComponent)")
        lowResURL = lower
        let item = AVPlayerItem(url: lower)
        Task { [weak self] in
            guard let self else { return }
            do {
                let tracks = try await item.asset.loadTracks(withMediaType: .video)
                if let track = tracks.first {
                    let size = try await track.load(.naturalSize)
                    self.lowResHeight = CGFloat(min(size.width, size.height))
                    NSLog("LiveWall: low-res height loaded \(String(Int(self.lowResHeight ?? -1)))")
                    self.applyPower()
                }
            } catch {
                NSLog("LiveWall: refreshLowResURL load failed: \(error)")
            }
        }
    }

    /// Whether the low-res companion file is currently playing.
    private var playingLowRes = false

    /// Swaps the queue player to the low-res companion file. No-op when there
    /// is none, when the current source is already at/below the copy, or when
    /// the copy is already playing.
    private func swapToLowerResolution() {
        guard let queuePlayer, let loopItem,
              let lowerUrl = lowResURL,
              case .video(let url) = currentSource,
              !playingLowRes,
              let current = currentHeight, let low = lowResHeight,
              current > low + 0.5 else { return }
        NSLog("LiveWall: battery low-power swap -> \(lowerUrl.lastPathComponent)")
        swapItem(to: lowerUrl, replacing: loopItem)
        playingLowRes = true
    }

    /// Swaps back to the original file when leaving battery power saving.
    private func swapToOriginalResolution() {
        guard let queuePlayer, let loopItem,
              case .video(let url) = currentSource,
              playingLowRes,
              let low = lowResHeight,
              let current = currentHeight,
              current > low + 0.5 else { return }
        swapItem(to: url, replacing: loopItem)
        playingLowRes = false
    }

    /// Replaces the playing item with a new player item for `url`, keeping the
    /// video output attached and the loop observer in sync.
    private func swapItem(to url: URL, replacing item: AVPlayerItem) {
        let newItem = AVPlayerItem(url: url)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        newItem.add(output)
        videoOutput = output
        queuePlayer?.replaceCurrentItem(with: newItem)
        queuePlayer?.volume = settings.volume
        NotificationCenter.default.removeObserver(
            self, name: .AVPlayerItemDidPlayToEndTime, object: item)
        loopItem = newItem
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(videoDidReachEnd(_:)),
            name: .AVPlayerItemDidPlayToEndTime,
            object: newItem
        )
        sourceFPS = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let tracks = try await newItem.asset.loadTracks(withMediaType: .video)
                if let track = tracks.first {
                    let fps = try await track.load(.nominalFrameRate)
                    let size = try await track.load(.naturalSize)
                    self.currentHeight = CGFloat(min(size.width, size.height))
                    if fps > 0 {
                        self.sourceFPS = Double(fps)
                        self.applyPower()
                    }
                }
            } catch {
                // Leave sourceFPS nil; capNeeded defaults to true (conservative).
            }
        }
    }

    private var queuePlayer: AVPlayer?
    private var loopItem: AVPlayerItem?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var screens: [ScreenLayers] = []
    /// Source video frame rate, nil when unknown or for images.
    private var sourceFPS: Double?

    private(set) var currentSource: WallpaperSource?
    private var userPaused = false
    private var fullScreenActive = false
    private var occludedActive = false
    private var onBattery = false
    private var batteryPercent: Int?
    private var powerDisplayAsleep = false
    private var lowPowerMode = false
    private var paused = false
    private var degraded = false
    private var frozeFirstFrame = false
    private var freezeTimer: Timer?

    var settings = AppSettings()

    var onSourceChange: ((WallpaperSource?) -> Void)?

    func set(_ source: WallpaperSource) {
        currentSource = source
        rebuild()
        onSourceChange?(source)
    }

    func setUserPaused(_ value: Bool) {
        userPaused = value
        applyPower()
    }

    func setFullScreenPause(_ active: Bool) {
        fullScreenActive = active
        applyPower()
    }

    /// True when a near-fullscreen window (or fullscreen app) hides the
    /// desktop, so keeping the wallpaper playing is wasted work.
    func setOccluded(_ active: Bool) {
        let next = active && settings.pauseWhenOccluded
        guard next != occludedActive else { return }
        occludedActive = next
        applyPower()
    }

    func setPowerInputs(onBattery: Bool, batteryPercent: Int?, displayAsleep: Bool, lowPowerMode: Bool) {
        self.onBattery = onBattery
        self.batteryPercent = batteryPercent
        self.powerDisplayAsleep = displayAsleep
        self.lowPowerMode = lowPowerMode
        applyPower()
    }

    func updateSettings(_ newSettings: AppSettings) {
        settings = newSettings
        queuePlayer?.volume = settings.volume
        occludedActive = false
        applyAppearance()
        applyPower()
    }

    /// Re-applies alignment/position to every render layer without rebuilding
    /// the playback pipeline.
    private func applyAppearance() {
        let alignment = WallpaperAlignment(rawValue: settings.alignment) ?? .fill
        for screen in screens {
            let frame = screen.view.bounds
            screen.playerLayer?.videoGravity = alignment.gravity
            screen.playerLayer?.bounds = frame
            screen.playerLayer?.position = positionPoint(in: frame)
            if let imageLayer = screen.imageLayer {
                imageLayer.contentsGravity = alignment.contentsGravity
                imageLayer.frame = frame
                imageLayer.position = positionPoint(in: frame)
            }
            screen.timerView.alignment = alignment
            screen.timerView.positionOffset = offsetIn(frame)
        }
    }

    /// Center position shifted by the user's horizontal/vertical offset,
    /// expressed in points of the screen frame.
    private func positionPoint(in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.midX + CGFloat(settings.positionX) / 100 * frame.width / 2,
                y: frame.midY + CGFloat(settings.positionY) / 100 * frame.height / 2)
    }

    private func offsetIn(_ frame: CGRect) -> CGSize {
        CGSize(width: CGFloat(settings.positionX) / 100 * frame.width / 2,
               height: CGFloat(settings.positionY) / 100 * frame.height / 2)
    }

    /// Loops a single-item player by rewinding when playback reaches the end.
    @objc private func videoDidReachEnd(_ note: Notification) {
        queuePlayer?.seek(to: .zero) { [weak self] _ in
            guard let self else { return }
            if !self.paused {
                self.queuePlayer?.play()
            }
        }
    }

    /// Rebuilds windows from scratch for the current source and screen setup.
    func rebuild() {
        for screen in screens {
            screen.window.orderOut(nil)
            screen.window.close()
        }
        screens.removeAll()
        queuePlayer?.pause()
        if let item = loopItem {
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: item)
        }
        loopItem = nil
        queuePlayer = nil
        videoOutput = nil
        sourceFPS = nil
        lowResURL = nil
        lowResHeight = nil
        currentHeight = nil
        playingLowRes = false

        // Clear transient playback state so the player starts fresh.
        paused = false
        degraded = false
        frozeFirstFrame = false
        stopFreezeTimer()

        guard let source = currentSource else { return }

        if case .video(let url) = source, FileManager.default.isReadableFile(atPath: url.path) {
            let item = AVPlayerItem(url: url)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ])
            // The output must be attached to the item that actually plays, so
            // a single-item AVPlayer is used instead of AVPlayerLooper (whose
            // cloned items leave the output starved of pixel buffers).
            item.add(output)
            videoOutput = output
            // The sync tracks() API returns plain AVAssetTrack (not AVMovieTrack),
            // so nominalFrameRate must be loaded asynchronously. applyPower() is
            // re-run once the value is known so the throttling decision is correct.
            Task { [weak self] in
                guard let self else { return }
                do {
                    let tracks = try await item.asset.loadTracks(withMediaType: .video)
                    if let track = tracks.first {
                        let fps = try await track.load(.nominalFrameRate)
                        let size = try await track.load(.naturalSize)
                        self.currentHeight = CGFloat(min(size.width, size.height))
                        if fps > 0 {
                            self.sourceFPS = Double(fps)
                            self.applyPower()
                        }
                    }
                } catch {
                    // Leave sourceFPS nil; capNeeded defaults to true (conservative).
                }
            }
            let player = AVPlayer(playerItem: item)
            player.volume = settings.volume
            queuePlayer = player
            loopItem = item
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(videoDidReachEnd(_:)),
                name: .AVPlayerItemDidPlayToEndTime,
                object: item
            )
        }

        let alignment = WallpaperAlignment(rawValue: settings.alignment) ?? .fill
        for screen in NSScreen.screens {
            let layers = ScreenLayers(screen: screen)
            if let queuePlayer {
                let layer = AVPlayerLayer(player: queuePlayer)
                layer.videoGravity = alignment.gravity
                layer.frame = layers.view.bounds
                layers.view.layer?.addSublayer(layer)
                layers.playerLayer = layer
            } else if case .image(let url) = source {
                // Load synchronously so the desktop is never left black while
                // the file decodes off-main after a wallpaper switch.
                if let data = try? Data(contentsOf: url),
                   let image = NSImage(data: data),
                   let cg = image.cgImage(forProposedRect: nil, context: nil,
                                          hints: nil) {
                    let layer = CALayer()
                    layer.contents = cg
                    layer.contentsGravity = alignment.contentsGravity
                    layer.frame = layers.view.bounds
                    layers.view.layer?.addSublayer(layer)
                    layers.imageLayer = layer
                }
            }
            layers.timerView.alignment = alignment
            layers.timerView.positionOffset = offsetIn(layers.view.bounds)
            layers.timerView.attach(player: queuePlayer, output: videoOutput)
            layers.window.orderFront(nil)
            screens.append(layers)
        }

        applyAppearance()
        applyPower()
    }

    /// Combines user, fullscreen, display-sleep and power-saving inputs into
    /// one playback decision. On battery the wallpaper runs at full frame rate
    /// unless power saving is active (Low Power Mode or at most 20% charge),
    /// in which case the configured degradation mode applies.
    private func applyPower() {
        guard !screens.isEmpty else { return }
        let lowBattery = onBattery && (batteryPercent.map { $0 <= 20 } ?? false)
        let savingActive = lowPowerMode || lowBattery
        let displaySleepPause = settings.pauseOnDisplaySleep && powerDisplayAsleep

        let savingPause = savingActive && settings.powerBehavior == .pause
        let savingFreeze = savingActive && settings.powerBehavior == .firstFrame
        let savingDegrade = savingActive && settings.powerBehavior == .thirtyFPS
        // Low-decode is not a degradation (playback stays at full rate), so it
        // also triggers on plain battery power, not only at <=20% / Low Power.
        let savingSwap = (onBattery || lowPowerMode) && settings.powerBehavior == .lowDecode

        let hardPause = userPaused || fullScreenActive || occludedActive || displaySleepPause || savingPause
        let userOrScreenPause = userPaused || fullScreenActive || occludedActive || displaySleepPause
        let freezeFrame = savingFreeze && !userOrScreenPause
        let wantDegrade = savingDegrade && !userOrScreenPause

        // Battery power saving with the low-decode behavior keeps full playback
        // (60fps on a 60fps source) but decodes a lower-resolution companion
        // file, so the hardware decoder processes far fewer pixels. Swapping
        // the player item is the only change; the layer upscales to fill.
        if savingSwap && !userOrScreenPause, case .video = currentSource {
            if lowResURL == nil { refreshLowResURL() }
            swapToLowerResolution()
        } else {
            swapToOriginalResolution()
        }

        paused = hardPause || freezeFrame
        degraded = wantDegrade

        if let queuePlayer {
            if hardPause {
                queuePlayer.pause()
                frozeFirstFrame = false
            } else if freezeFrame {
                if !frozeFirstFrame {
                    frozeFirstFrame = true
                    queuePlayer.seek(to: CMTime.zero) { [weak self, weak queuePlayer] _ in
                        queuePlayer?.pause()
                        self?.startFreezeTimer()
                    }
                }
            } else {
                if frozeFirstFrame {
                    stopFreezeTimer()
                    frozeFirstFrame = false
                }
                // Ensure playback whenever the desired state is playing: a
                // freshly rebuilt player starts paused, and resuming from a
                // pause/freeze must restart it.
                if queuePlayer.rate == 0 {
                    queuePlayer.play()
                }
            }
        }

        // A frame-rate cap below the source rate is applied by slowing the
        // player (rate = cap/source) so AVPlayerLayer composites on the GPU
        // at the effective cap rate. This avoids the expensive CI frame-copy
        // path entirely. When no cap is set, or the cap matches or exceeds the
        // source rate, the player runs at full rate with AVPlayerLayer.
        let throttleFPS = degraded ? 30 : settings.fpsLimit
        // While the source frame rate is still unknown, let AVPlayerLayer
        // composite at full rate instead of switching to the CI frame-copy
        // path — that path needs the video output to deliver pixel buffers,
        // which it only does once the player is actually playing. Flipping to
        // CI mid-playback starved it and left the desktop black until the
        // async frame-rate load finished. sourceFPS arrival re-runs
        // applyPower(), which tightens the cap once the rate is known.
        let capNeeded = throttleFPS.map { cap in
            guard let src = sourceFPS else { return false }
            return cap < src - 0.5
        } ?? false

        if let queuePlayer, !hardPause, !freezeFrame {
            if capNeeded, let src = sourceFPS, let cap = throttleFPS {
                // Slow playback to match the cap: rate = cap / source.
                queuePlayer.rate = Float(cap / src)
            } else {
                queuePlayer.rate = Float(settings.playbackRate)
            }
            // A freshly rebuilt player starts paused; make sure the desired
            // playing state is actually applied once the cap path is settled.
            if queuePlayer.rate == 0 {
                queuePlayer.play()
            }
        }

        let useCIPath = queuePlayer != nil && !hardPause && !freezeFrame && capNeeded && sourceFPS == nil
        NSLog("LiveWall: applyPower useCIPath=\(useCIPath) srcFPS=\(String(sourceFPS ?? -1)) hardPause=\(hardPause) freeze=\(freezeFrame) fpsLimit=\(String(settings.fpsLimit ?? -1)) playerRate=\(queuePlayer?.rate ?? -1) onBat=\(onBattery) batP=\(String(batteryPercent.map { String(Int($0)) } ?? "-1")) swap=\(savingSwap) lowRes=\(playingLowRes) curH=\(String(currentHeight.map { String(Int($0)) } ?? "-1")) lowH=\(String(lowResHeight.map { String(Int($0)) } ?? "-1"))")
        for screen in screens {
            screen.playerLayer?.isHidden = useCIPath
            screen.timerView.isHidden = !useCIPath
            screen.timerView.running = useCIPath ? true : nil
            if let fps = throttleFPS, useCIPath {
                screen.timerView.fps = fps
            }
        }
    }

    /// Keeps the desktop alive at near-zero cost while frozen: repaints at
    /// 1 fps so the compositor never times the layer out.
    private func startFreezeTimer() {
        stopFreezeTimer()
        freezeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, !self.frozeFirstFrame else { return }
            for screen in self.screens {
                screen.timerView.paintLatest()
            }
        }
        RunLoop.main.add(freezeTimer!, forMode: .common)
    }

    private func stopFreezeTimer() {
        freezeTimer?.invalidate()
        freezeTimer = nil
    }
}