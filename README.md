[English](README.en.md) | [日本語](README.ja.md)

# LiveWall — 干净的 macOS 动态壁纸

把任意本地 MP4 / MOV / 图片变成 macOS 桌面壁纸。原生 Swift + AVKit，不是 Electron，没有广告、没有账户、不联网。

![LiveWall 介面](assets/screenshot.png)

## 功能

- **本地视频 / 图片壁纸** — MP4、MOV、PNG、JPG 等，循环播放
- **低耗电省电** — 使用电池时自动切换到低分辨率伴生文件，保持 60 FPS 的同时大幅降低解码功耗；支持 FPS 上限、低电量模式、屏幕睡眠时暂停
- **智能暂停** — 全屏应用时暂停；最上层的大窗口盖住桌面时也暂停，回到桌面自动恢复
- **壁纸库** — 多文件夹管理、搜索排序、悬停视频预览
- **属性调整** — 音量、对齐（Fit/Fill/Stretch）、位置 X/Y、播放速率
- **菜单栏常驻** — 暂停/播放、登录时启动、隐藏 Dock 图标开关
- **工具** — 视频修剪、格式转换、YouTube 下载（优先 H.264，避开 M1 无 AV1 硬件解码的问题）

## 构建与安装

需要 macOS 13+ 与 Swift 工具链（Xcode Command Line Tools）。

```sh
swift build -c release
./build.sh          # 打包为 build/LiveWall.app（ad-hoc 签名）
open build/LiveWall.app
```

也可以直接下载 [Releases](https://github.com/philippe8910/LiveWall/releases) 中的 `LiveWall.app`。

命令行设置壁纸：

```sh
open build/LiveWall.app --args --set /path/to/video.mp4
```

## 说明

- 设置保存在 `~/Library/Preferences/LiveWall.plist`
- 省电模式会把 `<name>.mp4` 旁边名为 `<name>_low.mp4` 的文件作为低分辨率伴生文件（可选）
- 遮挡检测使用 `CGWindowListCopyWindowInfo`，不需要屏幕录制等额外权限