[简体中文](README.md) | [English](README.en.md)

# LiveWall — すっきりした macOS のライブ壁紙

ローカルの MP4 / MOV / 画像をそのまま macOS の壁紙に。ネイティブの Swift + AVKit。Electron ではなく、広告なし・アカウントなし・通信なし。

![LiveWall のインターフェース](assets/screenshot.png)

## 機能

- **ローカルの動画 / 画像壁紙** — MP4、MOV、PNG、JPG など、ループ再生
- **省電力再生** — バッテリー使用時は低解像度の同伴ファイルへ自動で切り替え、60 FPS を維持したままデコード電力を大幅削減。FPS 上限、低電力モード、画面スリープ時の一時停止にも対応
- **スマートな一時停止** — フルスクリーンアプリ、あるいは最前面の大きなウィンドウがデスクトップを覆ったときに自動停止し、デスクトップが見えた時点で自動再開
- **ライブラリ** — 複数フォルダの管理、検索と並び替え、ホバー時の動画プレビュー
- **プロパティ** — 音量、配置（Fit/Fill/Stretch）、位置 X/Y、再生速度
- **メニューバー常駐** — 一時停止/再生、ログイン時起動、Dock アイコン非表示トグル
- **ツール** — 動画トリミング、フォーマット変換、YouTube ダウンロード（H.264 優先。AV1 硬デコード非対応の M1 Mac 向け）

## ビルドとインストール

macOS 13+ と Swift ツールチェーン（Xcode Command Line Tools）が必要です。

```sh
swift build -c release
./build.sh          # build/LiveWall.app をパッケージ化（ad-hoc 署名）
open build/LiveWall.app
```

[Releases](https://github.com/philippe8910/LiveWall/releases) から `LiveWall.app` を直接落とすこともできます。

コマンドラインから壁紙を設定：

```sh
open build/LiveWall.app --args --set /path/to/video.mp4
```

## 補足

- 設定は `~/Library/Preferences/LiveWall.plist` に保存されます
- 省電力モードは `<name>.mp4` の隣にある `<name>_low.mp4` を低解像度の同伴ファイルとして使用します（任意）
- 遮蔽（オクルージョン）判定は `CGWindowListCopyWindowInfo` を使用し、画面収録などの追加許可は不要です