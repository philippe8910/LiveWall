import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers
import ServiceManagement

// MARK: - Library model

struct LibraryItem: Identifiable {
    let id: String
    let url: URL
    let isVideo: Bool
    var sizeBytes: Int64 = 0
    var modified: Date? = nil

    init(url: URL, isVideo: Bool) {
        id = url.path
        self.url = url
        self.isVideo = isVideo
    }

    var name: String { url.lastPathComponent }
    var displayName: String {
        (name as NSString).deletingPathExtension
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var typeLabel: String { isVideo ? "Video" : "Image" }
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var items: [LibraryItem] = []
    @Published var thumbnails: [String: NSImage] = [:]
    @Published var currentPath: String?

    var onApply: ((URL) -> Void)?
    private(set) var folders: [String] = []

    func setFolders(_ paths: [String]) {
        folders = paths
        refresh()
    }

    func addFolder(_ url: URL) {
        if !folders.contains(url.path) {
            folders.append(url.path)
        }
        refresh()
    }

    func setCurrent(_ url: URL?) {
        currentPath = url?.path
    }

    func refresh() {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey]
        var urls: [URL] = []
        let resourceKeys: [URLResourceKey] = keys + [.fileSizeKey, .contentModificationDateKey]
        for path in folders {
            let folderURL = URL(fileURLWithPath: path)
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: folderURL, includingPropertiesForKeys: resourceKeys) else { continue }
            urls.append(contentsOf: contents)
        }

        let found: [LibraryItem] = urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: Set(resourceKeys))
            if values?.isDirectory == true || values?.isHidden == true { return nil }
            guard let source = WallpaperSource.classify(url) else { return nil }
            var isVideo = false
            if case .video = source { isVideo = true }
            var item = LibraryItem(url: url, isVideo: isVideo)
            item.sizeBytes = Int64(values?.fileSize ?? 0)
            item.modified = values?.contentModificationDate
            return item
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        items = found
        for item in items where thumbnails[item.id] == nil {
            loadThumbnail(item)
        }
    }

    private func loadThumbnail(_ item: LibraryItem) {
        DispatchQueue.global(qos: .utility).async {
            let image: NSImage?
            if item.isVideo {
                let asset = AVURLAsset(url: item.url)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 320, height: 180)
                var cg: CGImage?
                if let frame = try? generator.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil) {
                    cg = frame
                } else if let frame = try? generator.copyCGImage(at: .zero, actualTime: nil) {
                    cg = frame
                }
                if let cg {
                    image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                } else {
                    image = nil
                }
            } else {
                image = NSImage(contentsOf: item.url)
            }
            DispatchQueue.main.async {
                if let image { self.thumbnails[item.id] = image }
            }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Add a folder of wallpapers to the library"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.addFolder(url)
        }
    }
}

// MARK: - App-level model (settings + pause state)

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings
    @Published var userPaused = false
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled

    var onSettingsChange: ((AppSettings) -> Void)?
    var onPauseToggle: ((Bool) -> Void)?

    init() {
        settings = SettingsStore.load().settings
    }

    func setSettings(_ transform: (inout AppSettings) -> Void) {
        transform(&settings)
        onSettingsChange?(settings)
    }

    func togglePause() {
        userPaused.toggle()
        onPauseToggle?(userPaused)
    }

    func setOpenAtLogin(_ value: Bool) {
        do {
            if value {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Leave the toggle reflecting reality when registration fails.
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }
}

// MARK: - Main window

enum SortMode: String, CaseIterable {
    case name
    case added
    case size

    var label: String {
        switch self {
        case .name: return "Name"
        case .added: return "Date added"
        case .size: return "Size"
        }
    }
}

struct MainView: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var app: AppModel
    var initialTool: ToolKind? = nil
    @State private var showSettings = false
    @State private var activeTool: ToolKind?
    @State private var searchText = ""
    @State private var selection: LibraryItem?
    @State private var sortMode: SortMode = .name

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                topBar
                Divider()
                libraryPane
            }
            Divider()
            detailPanel
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 900, minHeight: 560)
        .task {
            if let initialTool { activeTool = initialTool }
        }
        .onChange(of: library.currentPath) { path in
            if let path, let match = library.items.first(where: { $0.url.path == path }) {
                selection = match
            }
        }
        .onChange(of: app.settings.volume) { _ in
            if app.settings.volume == 0 { TilePreview.shared.url = nil }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(app: app) { showSettings = false }
        }
        .sheet(item: $activeTool) { kind in
            toolSheet(for: kind)
        }
    }

    @ViewBuilder
    private func toolSheet(for kind: ToolKind) -> some View {
        let close: () -> Void = { activeTool = nil }
        let apply: (URL) -> Void = { url in
            library.onApply?(url)
            activeTool = nil
        }
        switch kind {
        case .convert:
            ConvertSheet(library: library, app: app, onApply: apply, onClose: close)
        case .youtube:
            YouTubeSheet(library: library, app: app, onApply: apply, onClose: close)
        case .trim:
            TrimSheet(library: library, app: app, onApply: apply, onClose: close)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.accentColor.gradient)
                        .frame(width: 28, height: 28)
                    Image(systemName: "photo.stack")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Text("LiveWall")
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Label("Library", systemImage: "photo.stack")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 8)

            Spacer()

            Button {
                library.chooseFolder()
            } label: {
                Label("Add Folder…", systemImage: "folder.badge.plus")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            Menu {
                Button {
                    activeTool = .convert
                } label: {
                    Label("Video Converter…", systemImage: "arrow.turn.down.right")
                }
                Button {
                    activeTool = .youtube
                } label: {
                    Label("Download from YouTube…", systemImage: "arrow.down.circle")
                }
                Button {
                    activeTool = .trim
                } label: {
                    Label("Trim Video…", systemImage: "scissors")
                }
            } label: {
                Label("Tools", systemImage: "wand.and.stars")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Button {
                showSettings = true
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .frame(width: 170)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                TextField("Search", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            .frame(width: 200)

            Menu {
                ForEach(SortMode.allCases, id: \.self) { mode in
                    Button {
                        sortMode = mode
                    } label: {
                        Label(sortMode == mode ? "✓ \(mode.label)" : mode.label,
                              systemImage: sortMode == mode ? "checkmark" : "")
                    }
                }
            } label: {
                Label("Sort: \(sortMode.label)", systemImage: "arrow.up.arrow.down")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Spacer()

            HStack(spacing: 4) {
                Button {
                    app.setSettings { $0.volume = $0.volume > 0 ? 0 : 1 }
                } label: {
                    Image(systemName: app.settings.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(app.settings.volume == 0 ? "Unmute" : "Mute")
                Slider(value: Binding(
                    get: { Double(app.settings.volume) },
                    set: { value in app.setSettings { $0.volume = Float(value) } }
                ), in: 0...1)
                    .labelsHidden()
                    .frame(width: 70)
                    .help("Wallpaper volume")
            }

            Button {
                app.togglePause()
            } label: {
                Image(systemName: app.userPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 12))
            }
            .help(app.userPaused ? "Resume wallpaper" : "Pause wallpaper")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
    }

    // MARK: Library

    private var filteredItems: [LibraryItem] {
        let base: [LibraryItem]
        if searchText.isEmpty {
            base = library.items
        } else {
            base = library.items.filter {
                $0.displayName.localizedCaseInsensitiveContains(searchText)
            }
        }
        switch sortMode {
        case .name:
            return base.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .added:
            return base.sorted {
                ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast)
            }
        case .size:
            return base.sorted { $0.sizeBytes > $1.sizeBytes }
        }
    }

    private var libraryPane: some View {
        ScrollView {
            if library.items.isEmpty {
                emptyState
            } else if filteredItems.isEmpty {
                noResults
            } else {
                LazyVGrid(columns: [
                    GridItem(.adaptive(minimum: 210, maximum: 240), spacing: 18)
                ], spacing: 18) {
                    ForEach(filteredItems) { item in
                        tile(for: item)
                    }
                }
                .padding(20)
            }
        }
    }

    private var noResults: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text("No wallpapers match “\(searchText)”")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 88, height: 88)
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 36))
                    .foregroundStyle(Color.accentColor)
            }
            Text("Your library is empty")
                .font(.headline)
            Text("Add a folder containing videos or images to fill it.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button {
                library.chooseFolder()
            } label: {
                Label("Add Folder…", systemImage: "folder.badge.plus")
            }
            .controlSize(.large)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private func tile(for item: LibraryItem) -> some View {
        WallpaperTile(
            item: item,
            thumbnail: library.thumbnails[item.id],
            selected: library.currentPath == item.url.path,
            isSelected: selection?.id == item.id,
            onSelect: { selection = item },
            apply: {
                selection = item
                library.onApply?(item.url)
            }
        )
    }

    // MARK: Detail panel (Wallpaper Engine style)

    private var detailPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let item = selection {
                    detailPreview(item)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.displayName)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(2)
                        Text(item.url.deletingLastPathComponent().path)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .help(item.url.path)
                    }

                    HStack(spacing: 10) {
                        Button {
                            library.onApply?(item.url)
                        } label: {
                            Label("Set Wallpaper", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.accentColor, in: Capsule())

                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([item.url])
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Reveal in Finder")
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        detailRow("Type", item.typeLabel)
                        detailRow("Size", item.sizeText)
                        if let resolution = resolutionText(for: item) {
                            detailRow("Resolution", resolution)
                        }
                        if let duration = durationText(for: item) {
                            detailRow("Duration", duration)
                        }
                        if let modified = item.modified {
                            detailRow("Modified",
                                      modified.formatted(.relative(presentation: .named)))
                        }
                    }

                    Divider()

                    Text("Properties")
                        .font(.system(size: 12, weight: .semibold))
                    propertySlider(icon: "speaker.wave.2.fill", label: "Volume",
                                   value: Binding(
                                       get: { Double(app.settings.volume) },
                                       set: { value in app.setSettings { $0.volume = Float(value) } }),
                                   range: 0...1,
                                   scale: 100,
                                   format: { "\(Int($0))" })
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.centered.in.dashed")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text("Alignment")
                                .font(.system(size: 12))
                            Spacer()
                        }
                        Picker("", selection: Binding(
                            get: { app.settings.alignment },
                            set: { value in app.setSettings { $0.alignment = value } }
                        )) {
                            ForEach(WallpaperAlignment.allCases, id: \.self) { mode in
                                Text(mode.label).tag(mode.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .font(.system(size: 11))
                    }
                    propertySlider(icon: "arrow.up.left.and.arrow.down.right", label: "Position X",
                                   value: Binding(
                                       get: { Double(app.settings.positionX) },
                                       set: { value in app.setSettings { $0.positionX = Int(value) } }),
                                   range: -100...100,
                                   scale: 1,
                                   format: { "\(Int($0))" })
                    propertySlider(icon: "arrow.up.and.down", label: "Position Y",
                                   value: Binding(
                                       get: { Double(app.settings.positionY) },
                                       set: { value in app.setSettings { $0.positionY = Int(value) } }),
                                   range: -100...100,
                                   scale: 1,
                                   format: { "\(Int($0))" })
                    propertySlider(icon: "play.fill", label: "Playback rate",
                                   value: Binding(
                                       get: { app.settings.playbackRate },
                                       set: { value in app.setSettings { $0.playbackRate = value } }),
                                   range: 0.25...2,
                                   scale: 100,
                                   format: { "\(Int($0))" })

                    Divider()

                    Button {
                        openFromFile()
                    } label: {
                        Label("Open from File…", systemImage: "doc.badge.plus")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 2)

                    OpenFromURLField(open: { url in
                        if let source = WallpaperSource.classify(url) {
                            library.onApply?(source.url)
                        }
                    })
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.title)
                            .foregroundStyle(.tertiary)
                        Text("Select a wallpaper to see its details and properties.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 120)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .frame(width: 300)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder
    private func detailPreview(_ item: LibraryItem) -> some View {
        ZStack {
            if let thumbnail = library.thumbnails[item.id] {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.primary.opacity(0.06))
                Image(systemName: item.isVideo ? "film" : "photo")
                    .font(.title)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(height: 140)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .leading)
            Text(value)
                .font(.system(size: 11))
                .lineLimit(1)
                .help(value)
        }
    }

    private func propertySlider(icon: String, label: String, value: Binding<Double>,
                                range: ClosedRange<Double>, scale: Double,
                                format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(label)
                    .font(.system(size: 12))
                Spacer()
                EditableNumberField(value: value, range: range, scale: scale,
                                    format: format)
            }
            Slider(value: value, in: range) { editing in
                if !editing { TilePreview.shared.url = nil }
            }
            .labelsHidden()
        }
    }

    private func resolutionText(for item: LibraryItem) -> String? {
        if let image = NSImage(contentsOf: item.url) {
            let size = image.size
            if size.width > 0, size.height > 0 {
                return "\(Int(size.width)) × \(Int(size.height))"
            }
        }
        let asset = AVURLAsset(url: item.url)
        let tracks = asset.tracks(withMediaType: .video)
        guard let track = tracks.first else { return nil }
        let size = track.naturalSize.applying(track.preferredTransform)
        let width = Int(abs(size.width))
        let height = Int(abs(size.height))
        if width > 0, height > 0 { return "\(width) × \(height)" }
        return nil
    }

    private func durationText(for item: LibraryItem) -> String? {
        let seconds = CMTimeGetSeconds(AVURLAsset(url: item.url).duration)
        guard seconds.isFinite, seconds > 0 else { return nil }
        return String(format: "%.1f s", seconds)
    }

    private func openFromFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .image]
        panel.message = "Open a wallpaper file"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            library.onApply?(url)
        }
    }
}

/// Editable numeric value beside a property slider. Typing a number and
/// pressing return (or tabbing out) clamps it to the slider's range and
/// applies it; dragging the slider keeps the field in sync.
private struct EditableNumberField: View {
    let value: Binding<Double>
    let range: ClosedRange<Double>
    let scale: Double
    let format: (Double) -> String
    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing)
            .frame(width: 42)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
            .focused($editing)
            .onSubmit(commit)
            .onChange(of: editing) { _ in if !editing { commit() } }
            .onChange(of: value.wrappedValue) { _ in
                if !editing { text = format(value.wrappedValue * scale) }
            }
            .onAppear { text = format(value.wrappedValue * scale) }
    }

    private func commit() {
        let parsed = Double(text.replacingOccurrences(of: ",", with: "."))
        if let parsed {
            value.wrappedValue = min(max(parsed / scale, range.lowerBound), range.upperBound)
        }
        text = format(value.wrappedValue * scale)
    }
}

private struct OpenFromURLField: View {
    let open: (URL) -> Void
    @State private var text = ""

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "link")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            TextField("Open from URL…", text: $text, onCommit: submit)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
    }

    private func submit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let url = URL(string: trimmed), url.scheme != nil {
            open(url)
            text = ""
        }
    }
}

// MARK: - Wallpaper tile (hover preview, Wallpaper Engine style)

private struct WallpaperTile: View {
    let item: LibraryItem
    let thumbnail: NSImage?
    let selected: Bool
    let isSelected: Bool
    let onSelect: () -> Void
    let apply: () -> Void
    @State private var hovered = false
    @State private var task: Task<Void, Never>?
    @ObservedObject private var preview = TilePreview.shared

    var body: some View {
        Button(action: apply) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        if preview.url == item.url {
                            VideoPreview(url: item.url)
                        } else if let thumbnail {
                            Image(nsImage: thumbnail)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.primary.opacity(0.06))
                            Image(systemName: item.isVideo ? "film" : "photo")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(height: 132)
                    .frame(maxWidth: .infinity)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(selected ? Color.accentColor : Color.clear,
                                   lineWidth: 2)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.primary.opacity(isSelected && !selected ? 0.5 : 0),
                                   lineWidth: 1.5)
                    )
                    .overlay(alignment: .bottom) {
                        if hovered {
                            Text("Set Wallpaper")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.6), in: Capsule())
                                .padding(.bottom, 8)
                        }
                    }

                    if item.isVideo {
                        Label("LIVE", systemImage: "film.fill")
                            .labelStyle(.titleAndIcon)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(8)
                    }

                    // Title + size overlay at the bottom, Wallpaper Engine style.
                    HStack(alignment: .bottom, spacing: 4) {
                        Text(item.displayName)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
                        Spacer(minLength: 0)
                        Text(item.sizeText)
                            .font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .padding(8)

                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.white, Color.accentColor)
                            .background(Circle().fill(.white).padding(1.5))
                            .padding(8)
                    }
                }
                .scaleEffect(hovered ? 1.02 : 1)
                .shadow(color: .black.opacity(hovered ? 0.25 : 0), radius: 12, y: 4)

            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onTapGesture { onSelect() }
        .onHover { inside in
            hovered = inside
            if inside {
                task?.cancel()
                task = Task {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                    TilePreview.shared.url = item.url
                }
            } else {
                task?.cancel()
            }
        }
        .animation(.easeOut(duration: 0.15), value: hovered)
        .help(item.url.path)
    }
}

// One shared muted preview player for the whole library, so swiping the
// pointer across many tiles never stacks multiple AVPlayer decoders —
// that memory/CPU load froze the UI on the 8 GB M1.
@MainActor
final class TilePreview: ObservableObject {
    static let shared = TilePreview()
    @Published var url: URL?
}

struct VideoPreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PreviewNSView { PreviewNSView() }

    func updateNSView(_ nsView: PreviewNSView, context: Context) {
        nsView.configure(url: url)
    }
}

final class PreviewNSView: NSView {
    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var loadedURL: URL?
    private var observerToken: NSObjectProtocol?

    override func layout() {
        super.layout()
        playerLayer?.frame = bounds
    }

    deinit {
        if let token = observerToken {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func configure(url: URL) {
        guard loadedURL != url else { return }
        observerToken = nil
        player?.pause()
        playerLayer?.removeFromSuperlayer()
        let player = AVPlayer(playerItem: AVPlayerItem(url: url))
        player.volume = 0
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        layer.frame = bounds
        wantsLayer = true
        self.layer?.addSublayer(layer)
        playerLayer = layer
        self.player = player
        loadedURL = url
        observerToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem, queue: .main
        ) { [weak self] _ in
            self?.player?.seek(to: .zero)
            self?.player?.play()
        }
        player.play()
    }
}

// MARK: - Settings sheet

struct SettingsSheet: View {
    @ObservedObject var app: AppModel
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings").font(.headline)
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    settingsSection(title: "Performance", icon: "gauge.with.dots.needle.67percent") {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Frame rate limit")
                                .font(.subheadline.weight(.medium))
                            Text("Capping the frame rate saves power and heat while keeping the wallpaper alive. The video keeps looping either way.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("", selection: Binding(
                                get: { app.settings.fpsLimit },
                                set: { value in app.setSettings { $0.fpsLimit = value } }
                            )) {
                                ForEach(WallpaperManager.fpsPresets, id: \.fps) { preset in
                                    Text(preset.label).tag(preset.fps)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }
                        .padding(16)
                    }

                    settingsSection(title: "Power saving", icon: "battery.25") {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("When power saving is active")
                                .font(.subheadline.weight(.medium))
                            Picker("", selection: Binding(
                                get: { app.settings.powerBehavior },
                                set: { value in app.setSettings { $0.powerBehavior = value } }
                            )) {
                                ForEach(BatteryBehavior.allCases, id: \.self) { behavior in
                                    Text(behavior.label).tag(behavior)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()

                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "info.circle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 2)
                                Text(behaviorExplanation)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Divider()

                            Toggle("Pause when the display sleeps", isOn: Binding(
                                get: { app.settings.pauseOnDisplaySleep },
                                set: { value in app.setSettings { $0.pauseOnDisplaySleep = value } }
                            ))

                            Text("Power saving activates when Low Power Mode is on or the battery drops to 20% or less. On battery otherwise, the wallpaper plays at full frame rate.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(16)
                    }

                    settingsSection(title: "General", icon: "gearshape") {
                        VStack(alignment: .leading, spacing: 14) {
                            Toggle("Open at login", isOn: Binding(
                                get: { app.openAtLogin },
                                set: { app.setOpenAtLogin($0) }
                            ))
                            Text("Launch LiveWall automatically when you sign in.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)

                            Toggle("Hide Dock icon", isOn: Binding(
                                get: { app.settings.hideDockIcon },
                                set: { value in app.setSettings { $0.hideDockIcon = value } }
                            ))
                            Text("Keep LiveWall in the menu bar only; no icon in the Dock. Open the window from the menu-bar icon.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)

                            Toggle("Pause when the desktop is hidden", isOn: Binding(
                                get: { app.settings.pauseWhenOccluded },
                                set: { value in app.setSettings { $0.pauseWhenOccluded = value } }
                            ))
                            Text("Pauses the wallpaper when a full-screen or near-fullscreen window covers the whole screen, and resumes when it's gone.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(16)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 460, height: 520)
    }

    private func settingsSection<Content: View>(
        title: String, icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 4)

            content()
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                )
        }
    }

    private var behaviorExplanation: String {
        switch app.settings.powerBehavior {
        case .pause:
            return "While power saving is active, playback stops completely and resumes when it ends."
        case .thirtyFPS:
            return "While power saving is active, playback continues at 30 fps, cutting decoding work roughly in half."
        case .firstFrame:
            return "While power saving is active, freezes on the first frame so the desktop stays alive without decoding video."
        case .lowDecode:
            return "While power saving is active, plays at full speed from a lower-resolution copy of the same video, cutting the decode cost. Create the copy by adding a file named <name>_low.mp4 next to the wallpaper."
        }
    }
}