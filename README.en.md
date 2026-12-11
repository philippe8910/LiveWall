[简体中文](README.md) | [日本語](README.ja.md)

# LiveWall — Clean Live Wallpapers for macOS

Turn any local MP4 / MOV / image into a macOS desktop wallpaper. Native Swift + AVKit, not Electron, no ads, no accounts, no network calls.

![LiveWall interface](assets/screenshot.png)

## Features

- **Local video / image wallpapers** — MP4, MOV, PNG, JPG and more, looped playback
- **Power-friendly playback** — on battery it automatically swaps to a lower-resolution companion file while keeping 60 FPS, cutting decode power use; also supports an FPS cap, low-power mode, and pause while the display sleeps
- **Smart pause** — pauses for full-screen apps, and pauses when a large top-most window covers the desktop; resumes automatically when the desktop is visible again
- **Library** — multiple folders, search and sorting, hover video previews
- **Properties** — volume, alignment (Fit/Fill/Stretch), position X/Y, playback rate
- **Menu-bar app** — pause/resume, launch at login, hide-Dock-icon toggle
- **Tools** — video trim, format conversion, YouTube download (H.264 preferred, avoiding AV1 on M1 Macs without an AV1 hardware decoder)

## Build and Install

Requires macOS 13+ and the Swift toolchain (Xcode Command Line Tools).

```sh
swift build -c release
./build.sh          # packages build/LiveWall.app (ad-hoc signed)
open build/LiveWall.app
```

You can also grab `LiveWall.app` from [Releases](https://github.com/philippe8910/LiveWall/releases).

Set a wallpaper from the command line:

```sh
open build/LiveWall.app --args --set /path/to/video.mp4
```

## Notes

- Settings are stored in `~/Library/Preferences/LiveWall.plist`
- Power-saving mode uses an optional companion file named `<name>_low.mp4` next to `<name>.mp4` as the lower-resolution source
- Occlusion detection uses `CGWindowListCopyWindowInfo` and needs no extra permissions (no screen recording)