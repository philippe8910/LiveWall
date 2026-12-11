import SwiftUI
import AppKit
import AVFoundation
import AVKit
import UniformTypeIdentifiers

// AVKit's SwiftUI `VideoPlayer` crashes on macOS 15.7 (swift runtime cannot
// resolve its superclass metadata in _AVKit_SwiftUI). Wrap AppKit's
// AVPlayerView instead, which avoids the broken generic metadata path.
final class PlayerNSView: NSView {
    let playerView = AVPlayerView()

    init(player: AVPlayer) {
        super.init(frame: .zero)
        playerView.player = player
        playerView.controlsStyle = .inline
        addSubview(playerView)
    }

    required init?(coder: NSCoder) { fatalError() }

    // AVPlayerView sizes its render layer in layout(), not via Auto Layout,
    // so it must be resized here to stay visible inside SwiftUI frames.
    override func layout() {
        super.layout()
        playerView.frame = bounds
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerNSView {
        PlayerNSView(player: player)
    }

    func updateNSView(_ nsView: PlayerNSView, context: Context) {
        if nsView.playerView.player !== player {
            nsView.playerView.player = player
        }
    }
}

// MARK: - Tool kinds (sheet routing)

enum ToolKind: Identifiable {
    case convert
    case youtube
    case trim

    var id: String { String(describing: self) }
}

// MARK: - External tool discovery

enum ExternalTool {
    /// Locates an executable in the usual install spots plus PATH.
    static func path(_ name: String) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var candidates = [
            home.appendingPathComponent(".local/bin").appendingPathComponent(name),
            URL(fileURLWithPath: "/opt/homebrew/bin").appendingPathComponent(name),
            URL(fileURLWithPath: "/usr/local/bin").appendingPathComponent(name),
            URL(fileURLWithPath: "/usr/bin").appendingPathComponent(name),
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            candidates.append(contentsOf: pathEnv
                .split(separator: ":")
                .map { URL(fileURLWithPath: String($0)).appendingPathComponent(name) })
        }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }
}

// MARK: - Process runner with progress parsing

/// Runs an external tool (ffmpeg / yt-dlp), parses progress from its output,
/// and reports completion. stderr is parsed for ffmpeg `time=` and yt-dlp
/// `[download] NN%` lines; stdout is kept separately so tools that print a
/// result path (yt-dlp --print) can be captured.
@MainActor
final class ToolRunner: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var progress: Double?
    @Published private(set) var statusText = ""
    @Published private(set) var errorMessage: String?
    /// Set when the child process prints an absolute path on stdout.
    private(set) var stdoutPath: String?

    private var process: Process?

    func start(_ executable: URL, arguments: [String], totalSeconds: Double? = nil,
               onDone: @escaping (Bool) -> Void) {
        isRunning = true
        progress = nil
        statusText = "Starting…"
        errorMessage = nil
        stdoutPath = nil

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        let errPipe = Pipe()
        let outPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = outPipe

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.absorb(chunk, totalSeconds: totalSeconds) }
        }
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("/") {
                DispatchQueue.main.async { self?.stdoutPath = line }
            }
        }

        process.terminationHandler = { [weak self] proc in
            errPipe.fileHandleForReading.readabilityHandler = nil
            outPipe.fileHandleForReading.readabilityHandler = nil
            let ok = proc.terminationStatus == 0
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRunning = false
                if !ok {
                    self.errorMessage = "Process exited with code \(proc.terminationStatus)"
                }
                onDone(ok)
            }
        }

        do {
            try process.run()
            self.process = process
        } catch {
            isRunning = false
            errorMessage = error.localizedDescription
            onDone(false)
        }
    }

    func cancel() {
        process?.terminate()
    }

    func clearError() {
        errorMessage = nil
    }

    private func absorb(_ chunk: String, totalSeconds: Double?) {
        // yt-dlp rewrites progress in place with \r; normalise before splitting.
        for line in chunk.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n") {
            let text = String(line)
            if text.contains("[download]"),
               let match = text.range(of: #"(\d+(?:\.\d+)?)%"#, options: .regularExpression),
               let value = Double(text[match].dropLast()) {
                progress = min(max(value / 100, 0), 1)
                statusText = ytDlpStatus(text, percent: value)
                continue
            }
            if let match = text.range(of: #"time=(\d+):(\d+):(\d+(?:\.\d+)?)"#,
                                      options: .regularExpression),
               let total = totalSeconds, total > 0 {
                let parts = text[match].replacingOccurrences(of: "time=", with: "")
                    .split(separator: ":").compactMap { Double($0) }
                guard parts.count == 3 else { continue }
                let seconds = parts[0] * 3600 + parts[1] * 60 + parts[2]
                progress = min(max(seconds / total, 0), 1)
                let pct = Int((progress ?? 0) * 100)
                statusText = "Working… \(pct)% — \(formatClock(max(total - seconds, 0))) left"
            }
        }
    }

    /// Builds "Downloading… 42% · 1.9 GiB left · ETA 07:12 · 1.1 MiB/s" from a
    /// yt-dlp progress line like "[download] 42.0% of 3.50GiB at 1.10MiB/s ETA 07:12".
    private func ytDlpStatus(_ text: String, percent: Double) -> String {
        var out = "Downloading… \(Int(percent))%"
        if let range = text.range(of: #"of ~?\d+(?:\.\d+)?\s*[KMGT]i?B"#, options: .regularExpression),
           let total = parseByteSize(String(text[range])), total > 0 {
            out += " · \(formatByteSize(total * (1 - percent / 100))) left"
        }
        if let range = text.range(of: #"ETA \d{1,2}:\d{2}(?::\d{2})?"#, options: .regularExpression) {
            out += " · ETA " + String(text[range].dropFirst(4))
        }
        if let range = text.range(of: #"at \d+(?:\.\d+)?\s*[KMGT]i?B/s"#, options: .regularExpression) {
            out += " · " + String(text[range].dropFirst(3))
        }
        return out
    }

    private func parseByteSize(_ text: String) -> Double? {
        guard let range = text.range(of: #"(\d+(?:\.\d+)?)([KMGT]i?B)"#, options: .regularExpression) else { return nil }
        let token = text[range]
        let digits = token.prefix(while: { $0.isNumber || $0 == "." })
        guard let value = Double(digits) else { return nil }
        switch String(token.dropFirst(digits.count)) {
        case "KiB": return value * 1_024
        case "MiB": return value * 1_048_576
        case "GiB": return value * 1_073_741_824
        case "TiB": return value * 1_099_511_627_776
        default: return value
        }
    }

    private func formatByteSize(_ bytes: Double) -> String {
        let b = max(bytes, 0)
        if b >= 1_099_511_627_776 { return String(format: "%.1f TiB", b / 1_099_511_627_776) }
        if b >= 1_073_741_824 { return String(format: "%.1f GiB", b / 1_073_741_824) }
        if b >= 1_048_576 { return String(format: "%.0f MiB", b / 1_048_576) }
        return String(format: "%.0f KiB", b / 1024)
    }
}

// MARK: - Shared sheet helpers

enum ToolPanels {
    static func pickVideo(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        let types = WallpaperSource.videoExtensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func pickFolder(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

func formatClock(_ seconds: Double) -> String {
    let clamped = max(0, seconds)
    let total = Int(clamped)
    let h = total / 3600, m = (total % 3600) / 60
    let s = clamped - Double(h * 3600 + m * 60)
    if h > 0 { return String(format: "%d:%02d:%05.2f", h, m, s) }
    return String(format: "%d:%05.2f", m, s)
}

/// Card container matching the settings sheet's visual language.
struct ToolCard<Content: View>: View {
    var title: String
    var icon: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            content()
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                )
        }
    }
}

/// Result footer shown after a successful export/download.
struct ToolResultFooter: View {
    let resultURL: URL
    var onApply: (URL) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Done")
                    .font(.subheadline.weight(.semibold))
                Text(resultURL.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([resultURL])
            }
            Button("Set as Wallpaper") {
                onApply(resultURL)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.green.opacity(0.08))
        )
    }
}

/// Banner for a missing external dependency.
struct MissingToolBanner: View {
    let name: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("\(name) was not found. Install it (e.g. `brew install \(name)`) to use this tool.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.orange.opacity(0.1))
        )
    }
}

// MARK: - Video converter

struct ConvertSheet: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var app: AppModel
    var onApply: (URL) -> Void
    var onClose: () -> Void

    enum Resolution: String, CaseIterable, Identifiable {
        case source, uhd4k, fhd1080, hd720, sd480
        var id: String { rawValue }
        var label: String {
            switch self {
            case .source: return "Source"
            case .uhd4k: return "4K"
            case .fhd1080: return "1080p"
            case .hd720: return "720p"
            case .sd480: return "480p"
            }
        }
        var scaleFilter: String? {
            switch self {
            case .source: return nil
            case .uhd4k: return "scale=-2:2160"
            case .fhd1080: return "scale=-2:1080"
            case .hd720: return "scale=-2:720"
            case .sd480: return "scale=-2:480"
            }
        }
    }

    enum Codec: String, CaseIterable, Identifiable {
        case h264, hevc
        var id: String { rawValue }
        var label: String {
            switch self {
            case .h264: return "H.264"
            case .hevc: return "HEVC"
            }
        }
    }

    @State private var inputURL: URL?
    @State private var destination: URL?
    @State private var resolution: Resolution = .source
    @State private var codec: Codec = .h264
    @State private var duration: Double?
    @StateObject private var runner = ToolRunner()
    @State private var resultURL: URL?

    private var ffmpegURL: URL? { ExternalTool.path("ffmpeg") }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader(title: "Video Converter", icon: "arrow.turn.down.right", onClose: onClose)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let ffmpegURL {
                        inputCard
                        outputCard
                        if let resultURL {
                            ToolResultFooter(resultURL: resultURL, onApply: onApply)
                        }
                    } else {
                        MissingToolBanner(name: "ffmpeg")
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 560, height: 520)
    }

    private var inputCard: some View {
        ToolCard(title: "Input", icon: "film") {
            VStack(alignment: .leading, spacing: 10) {
                if let inputURL {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(inputURL.lastPathComponent)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            if let duration {
                                Text("Duration \(formatClock(duration))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Change…") { pickInput() }
                            .disabled(runner.isRunning)
                    }
                } else {
                    Button {
                        pickInput()
                    } label: {
                        Label("Choose a video…", systemImage: "plus")
                    }
                }
            }
        }
    }

    private var outputCard: some View {
        ToolCard(title: "Output", icon: "slider.horizontal.3") {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Resolution", selection: $resolution) {
                    ForEach(Resolution.allCases) { res in
                        Text(res.label).tag(res)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(runner.isRunning)

                Picker("Codec", selection: $codec) {
                    ForEach(Codec.allCases) { c in
                        Text(c.label).tag(c)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(runner.isRunning)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Destination")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(destination?.path ?? "Same folder as input")
                            .font(.callout)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("Choose…") {
                        destination = ToolPanels.pickFolder(message: "Choose the output folder")
                    }
                    .disabled(runner.isRunning)
                }

                if runner.isRunning || runner.progress != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: runner.progress)
                        Text(runner.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let error = runner.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                }

                HStack {
                    if runner.isRunning {
                        Button("Cancel") { runner.cancel() }
                    }
                    Spacer()
                    Button {
                        convert()
                    } label: {
                        Label(runner.isRunning ? "Converting…" : "Convert",
                              systemImage: "arrow.turn.down.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(inputURL == nil || runner.isRunning || ffmpegURL == nil)
                }
            }
        }
    }

    private func pickInput() {
        guard let url = ToolPanels.pickVideo(message: "Choose the video to convert") else { return }
        inputURL = url
        resultURL = nil
        runner.clearError()
        let seconds = CMTimeGetSeconds(AVURLAsset(url: url).duration)
        duration = seconds.isFinite && seconds > 0 ? seconds : nil
        destination = url.deletingLastPathComponent()
    }

    private func convert() {
        guard let inputURL, let ffmpegURL else { return }
        let dest = destination ?? inputURL.deletingLastPathComponent()
        let stem = (inputURL.lastPathComponent as NSString).deletingPathExtension
        let outURL = dest.appendingPathComponent("\(stem)_\(resolution.label)_\(codec.label).mp4")

        var arguments = ["-y", "-i", inputURL.path]
        if let filter = resolution.scaleFilter {
            arguments += ["-vf", filter]
        }
        if codec == .hevc {
            arguments += ["-c:v", "libx265", "-crf", "24", "-preset", "medium",
                          "-pix_fmt", "yuv420p", "-tag:v", "hvc1"]
        } else {
            arguments += ["-c:v", "libx264", "-crf", "20", "-preset", "medium",
                          "-pix_fmt", "yuv420p"]
        }
        arguments += ["-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", outURL.path]

        runner.start(ffmpegURL, arguments: arguments, totalSeconds: duration) { ok in
            if ok {
                resultURL = outURL
                ensureFolderRegistered(dest)
                library.refresh()
            }
        }
    }

    /// Registers the output folder in the library so the result is visible.
    private func ensureFolderRegistered(_ folder: URL) {
        if !app.settings.libraryFolders.contains(folder.path) {
            app.setSettings { $0.libraryFolders.append(folder.path) }
        }
    }
}

// MARK: - YouTube downloader

struct YouTubeSheet: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var app: AppModel
    var onApply: (URL) -> Void
    var onClose: () -> Void

    enum Quality: String, CaseIterable, Identifiable {
        case best, q1080, q720, q480
        var id: String { rawValue }
        var label: String {
            switch self {
            case .best: return "Best"
            case .q1080: return "1080p"
            case .q720: return "720p"
            case .q480: return "480p"
            }
        }
        var format: String {
            switch self {
            case .best: return "bv*+ba/b"
            case .q1080: return "bv*[height<=1080]+ba/b[height<=1080]/b"
            case .q720: return "bv*[height<=720]+ba/b[height<=720]/b"
            case .q480: return "bv*[height<=480]+ba/b[height<=480]/b"
            }
        }
    }

    @State private var urlString = ""
    @State private var quality: Quality = .best
    @State private var destination: URL?
    @StateObject private var runner = ToolRunner()
    @State private var resultURL: URL?

    private var ytDlpURL: URL? { ExternalTool.path("yt-dlp") }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader(title: "Download from YouTube", icon: "arrow.down.circle", onClose: onClose)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let ytDlpURL {
                        sourceCard
                        outputCard
                        if let resultURL {
                            ToolResultFooter(resultURL: resultURL, onApply: onApply)
                        }
                    } else {
                        MissingToolBanner(name: "yt-dlp")
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 560, height: 480)
    }

    private var sourceCard: some View {
        ToolCard(title: "Video URL", icon: "link") {
            VStack(alignment: .leading, spacing: 12) {
                TextField("https://www.youtube.com/watch?v=…", text: $urlString)
                    .textFieldStyle(.roundedBorder)
                    .disabled(runner.isRunning)
                    .onSubmit { download() }

                Picker("Quality", selection: $quality) {
                    ForEach(Quality.allCases) { q in
                        Text(q.label).tag(q)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(runner.isRunning)
            }
        }
    }

    private var outputCard: some View {
        ToolCard(title: "Destination", icon: "folder") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Save to")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(destination?.path ?? defaultDestinationHint)
                            .font(.callout)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("Choose…") {
                        destination = ToolPanels.pickFolder(message: "Choose the download folder")
                    }
                    .disabled(runner.isRunning)
                }

                if runner.isRunning || runner.progress != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: runner.progress)
                        Text(runner.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let error = runner.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                }

                HStack {
                    if runner.isRunning {
                        Button("Cancel") { runner.cancel() }
                    }
                    Spacer()
                    Button {
                        download()
                    } label: {
                        Label(runner.isRunning ? "Downloading…" : "Download",
                              systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(urlString.trimmingCharacters(in: .whitespaces).isEmpty
                                || runner.isRunning || ytDlpURL == nil)
                }
            }
        }
    }

    /// yt-dlp needs a JS runtime (deno or node) for current YouTube extraction;
    /// without one it falls back to a slow, incomplete path.
    private func nodeRuntimePath() -> URL? {
        if let node = ExternalTool.path("node") { return node }
        let homebrew = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".local/node/bin/node")
        return FileManager.default.isExecutableFile(atPath: homebrew.path) ? homebrew : nil
    }

    private var defaultDestinationHint: String {
        if let folder = app.settings.libraryFolders.first { return folder }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
            ?? "~/Downloads"
    }

    private func download() {
        guard let ytDlpURL else { return }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let dest = destination
            ?? URL(fileURLWithPath: app.settings.libraryFolders.first ?? "")
        let destPath = FileManager.default.fileExists(atPath: dest.path)
            ? dest.path
            : FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
            ?? NSHomeDirectory()

        var arguments = [
            trimmed,
            "--no-playlist",
            "-f", quality.format,
            "--merge-output-format", "mp4",
            "-P", destPath,
            "-o", "%(title)s.%(ext)s",
            "--print", "after_move:filepath",
            // Prefer H.264/VP9 over AV1: Apple Silicon M1 has no AV1 hardware
            // decoder, so AV1 wallpapers decode slowly and render black.
            "-S", "vcodec:h264",
        ]
        if let node = nodeRuntimePath() {
            arguments += ["--js-runtimes", "node:\(node.path)"]
        }

        runner.start(ytDlpURL, arguments: arguments) { ok in
            if ok {
                if let printed = runner.stdoutPath {
                    resultURL = URL(fileURLWithPath: printed)
                } else {
                    resultURL = newestFile(in: URL(fileURLWithPath: destPath))
                }
                if let resultURL {
                    ensureFolderRegistered(resultURL.deletingLastPathComponent())
                    library.refresh()
                }
            }
        }
    }

    private func newestFile(in folder: URL) -> URL? {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys) else { return nil }
        return urls
            .filter { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return values?.isDirectory != true
            }
            .max {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return a < b
            }
    }

    private func ensureFolderRegistered(_ folder: URL) {
        if !app.settings.libraryFolders.contains(folder.path) {
            app.setSettings { $0.libraryFolders.append(folder.path) }
        }
    }
}

// MARK: - Trim editor

/// Holds the trim range and preview player so the time observer always reads
/// current values (a plain @State capture would go stale).
@MainActor
final class TrimModel: ObservableObject {
    @Published var inputURL: URL?
    @Published var duration: Double = 0
    @Published var start: Double = 0
    @Published var end: Double = 0
    @Published var player: AVPlayer?

    private var observerToken: Any?
    private weak var observedPlayer: AVPlayer?

    func load(_ url: URL) {
        inputURL = url
        let seconds = CMTimeGetSeconds(AVURLAsset(url: url).duration)
        duration = seconds.isFinite && seconds > 0 ? seconds : 0
        start = 0
        end = duration
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        if let old = observedPlayer, let token = observerToken {
            old.removeTimeObserver(token)
        }
        observerToken = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 4),
            queue: .main
        ) { [weak self] time in
            guard let self, let player = self.player else { return }
            // Loop the preview inside the selected range while playing.
            if player.rate > 0, CMTimeGetSeconds(time) >= self.end - 0.05 {
                player.seek(to: CMTime(seconds: self.start, preferredTimescale: 600))
            }
        }
        observedPlayer = player
        self.player = player
    }

    func clampRange(changingStart newValue: Double) {
        start = min(max(newValue, 0), max(end - 0.1, 0))
    }

    func clampRange(changingEnd newValue: Double) {
        end = max(min(newValue, duration), start + 0.1)
    }
}

struct TrimSheet: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var app: AppModel
    var onApply: (URL) -> Void
    var onClose: () -> Void

    @StateObject private var model = TrimModel()
    @State private var destination: URL?
    @StateObject private var runner = ToolRunner()
    @State private var resultURL: URL?

    private var ffmpegURL: URL? { ExternalTool.path("ffmpeg") }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader(title: "Trim Video", icon: "scissors", onClose: onClose)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let ffmpegURL {
                        inputCard
                        previewCard
                        if let resultURL {
                            ToolResultFooter(resultURL: resultURL, onApply: onApply)
                        }
                    } else {
                        MissingToolBanner(name: "ffmpeg")
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 620, height: 560)
    }

    private var inputCard: some View {
        ToolCard(title: "Source", icon: "film") {
            HStack {
                if let inputURL = model.inputURL {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(inputURL.lastPathComponent)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text("Duration \(formatClock(model.duration))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Change…") { pickInput() }
                        .disabled(runner.isRunning)
                } else {
                    Button {
                        pickInput()
                    } label: {
                        Label("Choose a video…", systemImage: "plus")
                    }
                }
            }
        }
    }

    private var previewCard: some View {
        ToolCard(title: "Preview & Range", icon: "timeline.selection") {
            VStack(alignment: .leading, spacing: 12) {
                if let player = model.player {
                    PlayerView(player: player)
                        .frame(height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Start \(formatClock(model.start))")
                            Spacer()
                            Text("End \(formatClock(model.end))")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                        Slider(value: Binding(
                            get: { model.start },
                            set: { model.clampRange(changingStart: $0) }
                        ), in: 0...max(model.duration, 0.1))
                        Slider(value: Binding(
                            get: { model.end },
                            set: { model.clampRange(changingEnd: $0) }
                        ), in: 0...max(model.duration, 0.1))
                    }

                    HStack {
                        Text("Selection \(formatClock(model.end - model.start))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Destination")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(destination?.path ?? "Same folder as input")
                                    .font(.callout)
                                    .lineLimit(1)
                            }
                            Button("Choose…") {
                                destination = ToolPanels.pickFolder(message: "Choose the output folder")
                            }
                            .disabled(runner.isRunning)
                        }
                    }

                    if runner.isRunning || runner.progress != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: runner.progress)
                            Text(runner.statusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let error = runner.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(3)
                    }

                    HStack {
                        if runner.isRunning {
                            Button("Cancel") { runner.cancel() }
                        }
                        Spacer()
                        Button {
                            export()
                        } label: {
                            Label(runner.isRunning ? "Exporting…" : "Export Trimmed Clip",
                                  systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.inputURL == nil || runner.isRunning || ffmpegURL == nil)
                    }
                } else {
                    Text("Choose a video to preview and trim it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func pickInput() {
        guard let url = ToolPanels.pickVideo(message: "Choose the video to trim") else { return }
        model.load(url)
        resultURL = nil
        runner.clearError()
        destination = url.deletingLastPathComponent()
    }

    private func export() {
        guard let inputURL = model.inputURL, let ffmpegURL else { return }
        let dest = destination ?? inputURL.deletingLastPathComponent()
        let stem = (inputURL.lastPathComponent as NSString).deletingPathExtension
        let outURL = dest.appendingPathComponent("\(stem)_trimmed.mp4")
        let clipDuration = max(model.end - model.start, 0.1)

        let arguments = [
            "-y",
            "-ss", String(format: "%.3f", model.start),
            "-i", inputURL.path,
            "-t", String(format: "%.3f", clipDuration),
            "-c:v", "libx264", "-crf", "18", "-preset", "medium", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "192k",
            "-movflags", "+faststart",
            outURL.path,
        ]

        runner.start(ffmpegURL, arguments: arguments, totalSeconds: clipDuration) { ok in
            if ok {
                resultURL = outURL
                ensureFolderRegistered(dest)
                library.refresh()
            }
        }
    }

    private func ensureFolderRegistered(_ folder: URL) {
        if !app.settings.libraryFolders.contains(folder.path) {
            app.setSettings { $0.libraryFolders.append(folder.path) }
        }
    }
}

// MARK: - Shared sheet chrome

func sheetHeader(title: String, icon: String, onClose: @escaping () -> Void) -> some View {
    HStack(spacing: 10) {
        Image(systemName: icon)
            .foregroundStyle(Color.accentColor)
        Text(title).font(.headline)
        Spacer()
        Button(action: onClose) {
            Image(systemName: "xmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
    .background(.bar)
}