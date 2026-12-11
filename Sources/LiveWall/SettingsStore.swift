import Foundation

/// Persists app settings to ~/Library/Preferences/LiveWall.plist alongside
/// the saved wallpaper path.
enum SettingsStore {
    static let prefsURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Preferences/LiveWall.plist")

    static func load() -> (settings: AppSettings, wallpaperPath: String?) {
        let dict = NSDictionary(contentsOf: prefsURL) as? [String: Any] ?? [:]

        var settings = AppSettings()
        if let raw = dict["powerBehavior"] as? String,
           let behavior = BatteryBehavior(rawValue: raw) {
            settings.powerBehavior = behavior
        }
        if let sleepPause = dict["pauseOnDisplaySleep"] as? Bool {
            settings.pauseOnDisplaySleep = sleepPause
        }
        if let folders = dict["libraryFolders"] as? [String] {
            settings.libraryFolders = folders
        }
        if let fps = dict["fpsLimit"] as? Double {
            settings.fpsLimit = fps
        }
        if let volume = dict["volume"] as? Double {
            settings.volume = Float(min(max(volume, 0), 1))
        }
        if let alignment = dict["alignment"] as? Int {
            settings.alignment = min(max(alignment, 0), 2)
        }
        if let posX = dict["positionX"] as? Int {
            settings.positionX = min(max(posX, -100), 100)
        }
        if let posY = dict["positionY"] as? Int {
            settings.positionY = min(max(posY, -100), 100)
        }
        if let rate = dict["playbackRate"] as? Double {
            settings.playbackRate = min(max(rate, 0.25), 2)
        }
        if let hideDock = dict["hideDockIcon"] as? Bool {
            settings.hideDockIcon = hideDock
        }
        if let pauseOcc = dict["pauseWhenOccluded"] as? Bool {
            settings.pauseWhenOccluded = pauseOcc
        }

        return (settings, dict["wallpaperPath"] as? String)
    }

    static func save(_ settings: AppSettings, wallpaperPath: String?) {
        var dict = NSDictionary(contentsOf: prefsURL) as? [String: Any] ?? [:]
        dict["powerBehavior"] = settings.powerBehavior.rawValue
        dict["pauseOnDisplaySleep"] = settings.pauseOnDisplaySleep
        dict["libraryFolders"] = settings.libraryFolders
        dict["fpsLimit"] = settings.fpsLimit as Any
        dict["volume"] = Double(settings.volume)
        dict["alignment"] = settings.alignment
        dict["positionX"] = settings.positionX
        dict["positionY"] = settings.positionY
        dict["playbackRate"] = settings.playbackRate
        dict["hideDockIcon"] = settings.hideDockIcon
        dict["pauseWhenOccluded"] = settings.pauseWhenOccluded
        if let wallpaperPath {
            dict["wallpaperPath"] = wallpaperPath
        }
        (dict as NSDictionary).write(to: prefsURL, atomically: true)
    }
}