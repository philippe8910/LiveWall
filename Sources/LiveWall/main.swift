import AppKit
import SwiftUI
import ServiceManagement
import ApplicationServices

// MARK: - Detects when the frontmost window is fullscreen

final class FullscreenPauseObserver {
    private var lastFullScreen = false
    var onChange: ((Bool) -> Void)?

    init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(evaluate),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(evaluate),
            name: NSWindow.didBecomeKeyNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(evaluate),
            name: NSApplication.didBecomeActiveNotification, object: nil
        )
    }

    @objc private func evaluate() {
        let isFullScreen = Self.frontWindowIsFullScreen()
        guard isFullScreen != lastFullScreen else { return }
        lastFullScreen = isFullScreen
        onChange?(isFullScreen)
    }

    static func frontWindowIsFullScreen() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return false }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused else { return false }
        let axWindow = focused as! AXUIElement

        var fsValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWindow, "AXFullScreen" as CFString, &fsValue) == .success,
           let fsValue, CFGetTypeID(fsValue) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((fsValue as! CFBoolean))
        }

        // Fallback: a window covering a whole screen counts as fullscreen.
        var frameValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWindow, "AXFrame" as CFString, &frameValue) == .success,
           let frameValue {
            var rect = CGRect.zero
            if AXValueGetValue(frameValue as! AXValue, .cgRect, &rect) {
                return NSScreen.screens.contains { rect.contains($0.frame) }
            }
        }
        return false
    }
}

// MARK: - Pauses the wallpaper when a near-fullscreen window hides the desktop

/// Uses the window-server list (no extra permissions) to detect when a window
/// covers at least 90% of the main screen's visible frame — a maximized window
/// or any full-screen app. Re-evaluates on window focus changes plus a poll
/// fallback for window moves/resizes/creations.
final class OcclusionMonitor {
    /// Coverage of the main screen considered "can't see the wallpaper".
    static let coverageThreshold: CGFloat = 0.9
    /// Poll fallback for missed window events.
    static let pollInterval: TimeInterval = 1.5

    private var lastOccluded = false
    private var timer: Timer?
    var onChange: ((Bool) -> Void)?
    private var pendingEvaluated = false

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(evaluate),
                       name: NSWindow.didBecomeMainNotification, object: nil)
        nc.addObserver(self, selector: #selector(evaluate),
                       name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(evaluate),
                       name: NSApplication.didBecomeActiveNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            self?.evaluate()
        }
        // Initial state is delivered after the owner has set onChange (the
        // first evaluate inside init() would be swallowed).
        pendingEvaluated = true
    }

    /// Called by the owner after wiring onChange to flush the initial state.
    func flushInitial() {
        guard pendingEvaluated else { return }
        pendingEvaluated = false
        evaluate()
    }

    @objc private func evaluate() {
        let occluded = Self.mainScreenCoveredByOtherWindow()
        guard occluded != lastOccluded else { return }
        lastOccluded = occluded
        onChange?(occluded)
    }

    /// True when the frontmost (top-most) app window hides the desktop: it is
    /// either a real full-screen window or covers >= threshold of the visible
    /// frame (a maximized window). Only the frontmost window counts, so a
    /// background maximized window the user isn't looking at doesn't pause.
    static func mainScreenCoveredByOtherWindow() -> Bool {
        guard let screen = NSScreen.main else { return false }
        let visible = screen.visibleFrame
        let area = visible.width * visible.height
        guard area > 0 else { return false }

        // The list is ordered front-to-back by window level: cursors, menu-bar
        // items, and floating widgets sit at high layers first, real application
        // windows (layer 0) come last. Judge the first (top-most) layer-0 window
        // large enough to hide the desktop; background windows don't count.
        let options = CGWindowListOption(arrayLiteral: .optionOnScreenOnly, .excludeDesktopElements)
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for window in list {
            let layer = window["kCGWindowLayer"] as? Int ?? -1
            if layer != 0 { continue } // menu bar, overlays, desktop widgets
            let owner = window["kCGWindowOwnerName"] as? String ?? ""
            if owner == "LiveWall" { continue }
            let boundsDict = window["kCGWindowBounds"] as? [String: Any]
            let x = boundsDict?["X"] as? Double ?? 0
            let y = boundsDict?["Y"] as? Double ?? 0
            let w = boundsDict?["Width"] as? Double ?? 0
            let h = boundsDict?["Height"] as? Double ?? 0
            let rect = CGRect(x: x, y: y, width: w, height: h)
            if rect.height <= 100 { continue } // menu bar items, small overlays

            let inter = rect.intersection(visible)
            let coverage = max(inter.width * inter.height, 0) / area
            return coverage >= Self.coverageThreshold
        }
        return false
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var titleItem: NSMenuItem!
    private var pauseItem: NSMenuItem!
    private var loginItem: NSMenuItem!

    private let manager = WallpaperManager()
    private let appModel = AppModel()
    private let libraryModel = LibraryModel()
    private var fullscreenObserver: FullscreenPauseObserver!
    private var occlusionMonitor: OcclusionMonitor!
    private var powerMonitor: PowerMonitor!
    private var mainWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupStatusItem()
        setupObservers()
        wireModels()

        // One load, one copy: AppModel.settings is the single source of truth
        // for the UI and every subsequent persist(), so manager must mirror it.
        let saved = SettingsStore.load()
        appModel.settings = saved.settings
        manager.settings = appModel.settings
        NSApp.setActivationPolicy(appModel.settings.hideDockIcon ? .accessory : .regular)

        // First run: seed the library with the folder of the saved wallpaper.
        if appModel.settings.libraryFolders.isEmpty, let path = saved.wallpaperPath {
            let folder = (path as NSString).deletingLastPathComponent
            if FileManager.default.fileExists(atPath: folder) {
                appModel.settings.libraryFolders = [folder]
            }
        }
        libraryModel.setFolders(appModel.settings.libraryFolders)

        // CLI: `LiveWall --set <path>` sets a wallpaper immediately (used for testing).
        // CLI: `LiveWall --open-tool <trim|convert|youtube>` opens a tool sheet on launch.
        let args = CommandLine.arguments
        var initialTool: ToolKind?
        if let index = args.firstIndex(of: "--open-tool"), index + 1 < args.count {
            switch args[index + 1] {
            case "convert": initialTool = .convert
            case "youtube": initialTool = .youtube
            case "trim": initialTool = .trim
            default: break
            }
        }
        if let index = args.firstIndex(of: "--set"), index + 1 < args.count {
            applyPath(URL(fileURLWithPath: args[index + 1]))
            if initialTool == nil {
                NSApp.terminate(nil)
                return
            }
        }

        if let path = saved.wallpaperPath, !path.isEmpty {
            NSLog("LiveWall: restore path=\(path)")
            applyPath(URL(fileURLWithPath: path))
        }

        showMainWindow(initialTool: initialTool)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    // MARK: Wiring

    private func wireModels() {
        manager.onSourceChange = { [weak self] source in
            self?.persist()
            self?.refreshMenu()
            self?.libraryModel.setCurrent(source?.url)
        }

        appModel.onSettingsChange = { [weak self] settings in
            self?.manager.updateSettings(settings)
            self?.persist()
            NSApp.setActivationPolicy(settings.hideDockIcon ? .accessory : .regular)
            if settings.libraryFolders != self?.libraryModel.folders {
                self?.libraryModel.setFolders(settings.libraryFolders)
            }
        }

        appModel.onPauseToggle = { [weak self] paused in
            self?.manager.setUserPaused(paused)
            self?.refreshMenu()
        }

        libraryModel.onApply = { [weak self] url in
            self?.applyPath(url)
        }
    }

    private func setupObservers() {
        fullscreenObserver = FullscreenPauseObserver()
        fullscreenObserver.onChange = { [weak self] active in
            self?.manager.setFullScreenPause(active)
        }

        occlusionMonitor = OcclusionMonitor()
        occlusionMonitor.onChange = { [weak self] occluded in
            self?.manager.setOccluded(occluded)
        }
        occlusionMonitor.flushInitial()

        powerMonitor = PowerMonitor()
        powerMonitor.onChange = { [weak self] onBattery, percent, displayAsleep, lowPowerMode in
            self?.manager.setPowerInputs(onBattery: onBattery, batteryPercent: percent,
                                         displayAsleep: displayAsleep, lowPowerMode: lowPowerMode)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func screensChanged() {
        manager.rebuild()
    }

    // MARK: Status item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "photo.stack", accessibilityDescription: "LiveWall")
        }

        let menu = NSMenu()
        titleItem = NSMenuItem(title: "No wallpaper", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(.separator())

        let open = NSMenuItem(title: "Open LiveWall", action: #selector(openMainWindow), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)

        loginItem = NSMenuItem(title: "Open at login", action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit LiveWall", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        statusItem.menu = menu
        refreshMenu()
    }

    @objc private func openMainWindow() {
        showMainWindow()
    }

    @objc private func togglePause() {
        appModel.togglePause()
    }

    @objc private func toggleLoginItem() {
        appModel.setOpenAtLogin(!appModel.openAtLogin)
        refreshMenu()
    }

    private func refreshMenu() {
        if let source = manager.currentSource {
            titleItem.title = source.url.lastPathComponent
        } else {
            titleItem.title = "No wallpaper"
        }
        pauseItem.state = appModel.userPaused ? .on : .off
        loginItem.state = appModel.openAtLogin ? .on : .off
    }

    // MARK: Window

    private func showMainWindow(initialTool: ToolKind? = nil) {
        if mainWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1040, height: 620),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "LiveWall"
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 900, height: 560)
            window.contentView = NSHostingView(rootView: MainView(library: libraryModel, app: appModel, initialTool: initialTool))
            window.center()
            mainWindow = window
        }
        let axCount = (NSApplication.shared.windows.count)
        NSLog("LiveWall: showMainWindow before orderFront axWindows=\(axCount) visible=\(mainWindow?.isVisible ?? false)")
        mainWindow?.makeKeyAndOrderFront(nil)
        mainWindow?.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NSLog("LiveWall: showMainWindow after onscreen=\(self.mainWindow?.isOnActiveSpace ?? false) visible=\(self.mainWindow?.isVisible ?? false)")
        }
    }

    // MARK: Wallpaper

    private func applyPath(_ url: URL) {
        NSLog("LiveWall: applyPath \(url.path)")
        guard let source = WallpaperSource.classify(url) else {
            presentError("Unsupported file. Use mp4, mov, m4v, png, jpg, jpeg, heic, tiff, or bmp.")
            return
        }
        manager.set(source)
        libraryModel.refresh()
    }

    private func persist() {
        SettingsStore.save(appModel.settings, wallpaperPath: manager.currentSource?.url.path)
    }

    private func presentError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - Entry point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}