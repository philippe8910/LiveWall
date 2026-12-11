import AppKit
import IOKit.ps

/// Reports power state changes: whether the Mac runs on battery (plus its
/// charge level) and whether the displays are asleep.
final class PowerMonitor {
    /// (onBattery, batteryPercent, displayAsleep, lowPowerMode)
    var onChange: ((Bool, Int?, Bool, Bool) -> Void)?

    private var timer: Timer?
    private var lastOnBattery = false
    private var lastPercent: Int?
    private var displayAsleep = false
    private var lowPowerMode = false

    // Kept alive across refreshes: descriptions are borrowed from the snapshot
    // blob, so the snapshot and its list must outlive every refresh() call.
    private var powerSnapshot: CFTypeRef?
    private var powerList: CFArray?

    init() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(screensDidSleep),
                                    name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(screensDidWake),
                                    name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(powerStateChanged),
                                               name: Notification.Name("NSProcessInfoPowerStateDidChangeNotification"),
                                               object: nil)
        refresh()

        let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func screensDidSleep() {
        displayAsleep = true
        emit()
    }

    @objc private func screensDidWake() {
        displayAsleep = false
        refresh()
    }

    @objc private func powerStateChanged() {
        refresh()
    }

    private func refresh() {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            powerSnapshot = nil
            powerList = nil
            return
        }
        powerSnapshot = snapshot
        let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFString]
        powerList = list as CFArray?

        // No readable battery sources: keep the previous state instead of
        // reporting a false "plugged in" transition.
        guard let list else { emit(); return }
        var onBattery = false
        var percent: Int?
        for source in list {
            // Descriptions are borrowed from the snapshot blob, so they must
            // not be released here; the snapshot outlives them via the ivars.
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue()
                    as? [String: Any] else { continue }
            guard (description[kIOPSTypeKey as String] as? String) == "InternalBattery" else { continue }
            onBattery = (description[kIOPSPowerSourceStateKey as String] as? String) != "AC Power"
            if let current = description[kIOPSCurrentCapacityKey as String] as? Int,
               let max = description[kIOPSMaxCapacityKey as String] as? Int, max > 0 {
                percent = Int(Double(current) / Double(max) * 100)
            }
        }

        lastOnBattery = onBattery
        lastPercent = percent
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        emit()
    }

    private func emit() {
        onChange?(lastOnBattery, lastPercent, displayAsleep, lowPowerMode)
    }
}