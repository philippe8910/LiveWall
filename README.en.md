[简体中文](README.md) | [日本語](README.ja.md)

# LiveWall — Clean Live Wallpapers for macOS

Turn any local **MP4 / MOV / image** into a live macOS desktop wallpaper. Native Swift + AVKit, not Electron — no ads, no accounts, no network calls, no telemetry. Lives in the menu bar, has a full set of power-saving strategies, and supports multiple displays.

![LiveWall interface](assets/screenshot.png)

## Why LiveWall

| | LiveWall | Electron wallpaper apps |
|---|---|---|
| Stack | Native Swift + AVKit / Core Animation | Chromium + Node |
| Memory | Tens of MB | Hundreds of MB+ |
| Decoding | System hardware decode (VideoToolbox) | Per-app implementations |
| Network | Zero | Updates, telemetry, accounts |

## Features

### Wallpapers

- **Video wallpapers**: MP4, MOV, M4V with seamless looping
- **Image wallpapers**: PNG, JPG, JPEG, HEIC, TIFF, BMP
- **Multi-display**: each screen gets its own full-bleed wallpaper
- **Library**: add any number of folders, grid browsing, sort by name/date added/size, instant search
- **Hover previews**: hovering a video thumbnail plays it muted and looping (one shared preview player — decoders don't stack up)
- **One-click apply**: select a tile and hit "Set Wallpaper", or double-click in Finder

### Display properties (live updates on the current wallpaper)

- **Volume**: 0–100%, with a slider and one-click mute in the main UI
- **Alignment**: Fit (letterbox) / Fill (crop to fill) / Stretch
- **Position X / Y**: -100% to 100% offset for fine composition control
- **Playback rate**: 0.25× to 2×

### Power saving (the core feature)

Battery life is what makes or breaks a wallpaper app, so LiveWall offers four layers:

1. **Frame-rate cap**: lock the wallpaper to 30 fps etc. while the video keeps looping — big power savings
2. **Power-saving behaviors** (triggered by Low Power Mode or battery ≤ 20%):
   - **Pause**: stop completely
   - **30 fps**: play at reduced frame rate
   - **First frame**: freeze on a static image, zero decoding
   - **Low power (recommended)**: automatically swap to a lower-resolution companion file `<name>_low.mp4`, keeping **full 60 FPS** while decoding far fewer pixels — looks nearly identical at a distance
3. **Pause when the display sleeps**: stops on lid close or screen off (on by default)
4. **Occlusion auto-pause**: pauses automatically when a large top-most window (a full-screen app, a maximized window) covers the whole desktop, and resumes when the desktop is visible again. Detection uses `CGWindowListCopyWindowInfo` and needs **no screen-recording permission**; menu bar, Dock, and desktop widgets are ignored so there are no false positives

### System and UI

- **Menu-bar resident**: quick pause/resume, open the main window, quit
- **Open at login**: one-click toggle
- **Hide Dock icon**: keep only the menu-bar icon (on by default)
- **Details panel**: type, size, resolution, duration, and modified date at a glance

### Built-in tools

- **Trim**: cut a video segment (exports MP4)
- **Convert**: change container/codec
- **YouTube download**: prefers H.264 (M1 Macs have no AV1 hardware decoder — AV1 plays black; the tool avoids it automatically)

## Build and Install

Requirements: macOS 13+, Xcode Command Line Tools (Swift toolchain).

```sh
git clone https://github.com/philippe8910/LiveWall.git
cd LiveWall
swift build -c release
./build.sh                      # packages build/LiveWall.app (ad-hoc signed)
open build/LiveWall.app
```

If Gatekeeper blocks the first launch: right-click → Open, or `xattr -dr com.apple.quarantine build/LiveWall.app`.

### Command line

```sh
# Set a wallpaper directly and exit
open build/LiveWall.app --args --set /path/to/video.mp4

# Launch and open a tool sheet
open build/LiveWall.app --args --open-tool trim      # or convert / youtube
```

## Settings and Data

- All settings live in `~/Library/Preferences/LiveWall.plist`; delete the plist to reset
- No database, no cache directory, no log files
- The "Low power" behavior needs a companion file: place `<name>_low.mp4` next to the wallpaper (e.g. `kei-4k_low.mp4`), generated with the built-in convert tool or ffmpeg. Without a companion file the mode falls back to full-speed playback

## Permissions

| Permission | Purpose | Required? |
|---|---|---|
| Screen recording | — | No (occlusion detection uses the window list) |
| Accessibility | Full-screen app detection (AX reads) | Recommended; without it, falls back to window-coverage detection |
| Login items | "Open at login" toggle | Optional |

## FAQ

**Q: 4K video stutters?**
A: M1 decodes 4K H.264 easily. 4K AV1 has no hardware decoder on M1 and plays black — convert to H.264 with the built-in tool.

**Q: How do I save more power?**
A: Settings → Power saving → "Low power", and prepare `_low` companion files for frequent wallpapers; or simply set the frame-rate cap to 30 fps.

**Q: Multi-monitor support?**
A: Yes, each display gets its own wallpaper.

**Q: Does it phone home?**
A: No network requests at all, except the built-in YouTube tool.

## Technical Notes

- Swift Package Manager executable target; SwiftUI main UI + AppKit window management
- Video: `AVPlayer` + `AVPlayerItemVideoOutput` with a manual rewind loop (avoids the AVPlayerLooper clone-item stall issue) + frame-rate control
- Wallpaper windows sit at the desktop layer (`desktopWindow` level), ignore mouse events, never take focus
- Occlusion detection: `CGWindowListCopyWindowInfo(.optionOnScreenOnly, .excludeDesktopElements)`, judging only the coverage of the top-most layer-0 application window
- Icon rendering and build scripts live in `Icon/` and `build.sh`

## License

Personal project — forks and PRs welcome.