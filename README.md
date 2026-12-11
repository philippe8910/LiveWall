[English](README.en.md) | [日本語](README.ja.md)

# LiveWall — 干净的 macOS 动态壁纸

把任意本地 **MP4 / MOV / 图片**变成 macOS 桌面动态壁纸。原生 Swift + AVKit，不是 Electron——没有广告、没有账户、没有联网请求、没有遥测。菜单栏常驻，省电策略完整，支持多显示器。

![LiveWall 介面](assets/screenshot.png)

## 为什么是 LiveWall

| | LiveWall | Electron 类壁纸应用 |
|---|---|---|
| 技术栈 | 原生 Swift + AVKit / Core Animation | Chromium + Node |
| 内存占用 | 几十 MB | 数百 MB 起 |
| 解码 | 系统硬件解码（VideoToolbox） | 各自实现 |
| 联网 | 零 | 更新、遥测、账号 |

## 功能

### 壁纸

- **视频壁纸**：MP4、MOV、M4V，无缝循环播放
- **图片壁纸**：PNG、JPG、JPEG、HEIC、TIFF、BMP
- **多显示器**：每个屏幕独立铺满壁纸
- **壁纸库**：添加任意多个文件夹，网格浏览、按名称/添加日期/大小排序、即时搜索
- **悬停预览**：鼠标悬停在视频缩略图上即静音循环播放（共享单一预览播放器，不堆解码器）
- **一键设置**：选中后按「Set Wallpaper」，或在 Finder 双击、右键「设为桌面」

### 显示属性（对当前壁纸即时生效）

- **音量**：0–100%，主界面音量滑块与一键静音
- **对齐方式**：Fit（完整显示）/ Fill（填满裁切）/ Stretch（拉伸）
- **位置 X / Y**：-100% 到 100% 偏移，可微调构图
- **播放速率**：0.25× 到 2×

### 省电（重点）

电池续航是壁纸应用的生死线，LiveWall 提供四层策略：

1. **帧率上限**：把壁纸锁到 30 fps 等上限，视频继续循环，功耗显著下降
2. **省电模式行为**（低电量模式开启或电量 ≤20% 时触发）：
   - **暂停**：完全停下
   - **30 fps**：降帧播放
   - **首帧定格**：只留静态画面，零解码
   - **低功耗（推荐）**：自动切换到 `<名称>_low.mp4` 低分辨率伴生文件，**保持 60 FPS 全速**，解码像素大幅下降——远看效果几乎不变
3. **显示器睡眠时暂停**：合盖或息屏即停（预设开）
4. **遮挡自动暂停**：当最上层的大窗口（全屏幕应用、最大化窗口）盖住整个桌面时自动暂停，桌面重新可见时自动恢复。使用 `CGWindowListCopyWindowInfo` 判断，**不需要屏幕录制权限**；忽略菜单栏、Dock、桌面小部件，不误判

### 系统与界面

- **菜单栏常驻**：从菜单快速暂停/播放、打开主窗口、退出
- **登录时启动**：一键开关
- **隐藏 Dock 图标**：只留菜单栏图标（预设开）
- **属性面板**：类型、大小、分辨率、时长、修改日期一目了然

### 内置工具

- **修剪**：截取视频片段（导出 MP4）
- **转换**：换封装/编码
- **YouTube 下载**：优先 H.264（M1 Mac 无 AV1 硬件解码，AV1 会黑屏——工具自动避开）

## 构建与安装

要求：macOS 13+，Xcode Command Line Tools（含 Swift 工具链）。

```sh
git clone https://github.com/philippe8910/LiveWall.git
cd LiveWall
swift build -c release
./build.sh                      # 打包 build/LiveWall.app（ad-hoc 签名）
open build/LiveWall.app
```

首次打开如被 Gatekeeper 拦截：右键「打开」，或 `xattr -dr com.apple.quarantine build/LiveWall.app`。

### 命令行

```sh
# 直接设置壁纸并退出
open build/LiveWall.app --args --set /path/to/video.mp4

# 启动并打开某个工具面板
open build/LiveWall.app --args --open-tool trim      # 或 convert / youtube
```

## 设置与数据

- 所有设置保存在 `~/Library/Preferences/LiveWall.plist`，卸载即清
- 无数据库、无缓存目录、无日志文件
- 省电「低功耗」模式需要伴生文件：在壁纸旁放 `<名称>_low.mp4`（例如 `kei-4k_low.mp4`），可用内置转换工具或 ffmpeg 生成低分辨率版本；没有伴生文件时该模式自动退回全速播放

## 权限说明

| 权限 | 用途 | 必须？ |
|---|---|---|
| 屏幕录制 | — | 否（遮挡检测走窗口列表，不需要） |
| 辅助功能 | 全屏应用检测（AX 读取） | 建议授予，未授予时退化为窗口覆盖判断 |
| 登录项 | 「登录时启动」开关 | 可选 |

## 常见问题

**Q：4K 视频卡顿？**
A：M1 解码 4K H.264 无压力；AV1 编码的 4K 在 M1 上没有硬件解码器会黑屏——用内置转换工具转成 H.264 即可。

**Q：怎么让壁纸更省电？**
A：Settings → Power saving 选「低功耗」，并为常用壁纸准备 `_low` 伴生文件；或直接把帧率上限设为 30 fps。

**Q：多显示器支持吗？**
A：支持，每块屏幕独立显示。

**Q：会自己联网吗？**
A：不会。没有任何网络请求，只有内置 YouTube 工具使用网络。

## 技术细节

- Swift Package Manager 可执行目标，SwiftUI 主界面 + AppKit 窗口管理
- 视频：`AVPlayer` + `AVPlayerItemVideoOutput`（手动 rewind 循环，避免 AVPlayerLooper 的 clone-item 断流问题）+ `CVDisplayLink` 风格的帧率控制
- 壁纸窗口位于桌面层级（`desktopWindow` level），不接收鼠标事件、不抢焦点
- 遮挡检测：`CGWindowListCopyWindowInfo(.optionOnScreenOnly, .excludeDesktopElements)`，只看最上层 layer 0 应用窗口的覆盖率
- 图标渲染、构建脚本见 `Icon/`、`build.sh`

## 许可

个人项目，欢迎 fork 与 PR。