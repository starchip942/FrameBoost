import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            PickedMovie(url: try copyToInbox(received.file))
        }
    }
}

struct PickedImage: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            PickedImage(url: try copyToInbox(received.file))
        }
    }
}

/// Copies a picked file into the app's temporary inbox under a unique name.
func copyToInbox(_ file: URL) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Inbox-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dest = dir.appendingPathComponent(file.lastPathComponent)
    try FileManager.default.copyItem(at: file, to: dest)
    return dest
}

/// Files from the Files app are kept where they are (read in place with a bookmark).
func sourcesFromFiles(_ urls: [URL]) -> [SourceFile] {
    urls.compactMap { url in
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        if let bookmark = try? url.bookmarkData() {
            return SourceFile(url: url, bookmark: bookmark, isTemporaryCopy: false)
        }
        if let copy = try? copyToInbox(url) { return SourceFile(url: copy, bookmark: nil, isTemporaryCopy: true) }
        return nil
    }
}

struct VideoView: View {
    @EnvironmentObject var queue: QueueModel
    @Binding var tab: Int
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showFiles = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Card {
                        VStack(alignment: .leading, spacing: 18) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Resolution").font(.headline)
                                Picker("Resolution", selection: $queue.videoResolution) {
                                    ForEach(ResolutionChoice.allCases) { Text($0.rawValue).tag($0) }
                                }
                                .pickerStyle(.segmented)
                                Text(resolutionHelp).font(.subheadline).foregroundStyle(.secondary)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Frame rate").font(.headline)
                                Picker("Frame rate", selection: $queue.videoFPS) {
                                    ForEach(FPSChoice.allCases) { Text($0.rawValue).tag($0) }
                                }
                                .pickerStyle(.segmented)
                                Text("New frames are made with RIFE 4.26 (fp16).").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Toggle("Use Apple super resolution", isOn: $queue.useApple)
                            Text("These settings apply to the videos you add next.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }

                    Card {
                        VStack(spacing: 14) {
                            Image(systemName: "film.stack").font(.system(size: 48)).foregroundStyle(.tint)
                            Text("Add videos to the queue").font(.title3.bold())
                            Text("Pick as many as you like. They're done one after another.")
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                            PhotosPicker(selection: $pickerItems, maxSelectionCount: nil, matching: .videos) {
                                Label("Choose from Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            Button { showFiles = true } label: {
                                Label("Choose from Files", systemImage: "folder").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered).controlSize(.large)
                            if let importing = queue.importing {
                                ProgressView(importing)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding()
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Video")
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            pickerItems = []
            Task {
                var sources: [SourceFile] = []
                for (n, item) in picked.enumerated() {
                    queue.importing = "Copying video \(n + 1) of \(picked.count) from Photos…"
                    if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                        sources.append(SourceFile(url: movie.url, bookmark: nil, isTemporaryCopy: true))
                    }
                }
                await queue.addVideos(sources)
                tab = 2
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            let sources = sourcesFromFiles(urls)
            Task {
                await queue.addVideos(sources)
                tab = 2
            }
        }
    }

    private var resolutionHelp: String {
        switch queue.videoResolution {
        case .original: return "Keeps each video's own size."
        case .p1080: return "1920×1080 for a landscape video. Videos already this big stay as they are."
        case .k2: return "2560×1440 for a landscape video. Videos already this big stay as they are."
        case .k4: return "3840×2160 for a landscape video. Videos already this big stay as they are."
        }
    }
}

struct ResultPlayer: View {
    let url: URL
    @State private var player: AVPlayer?
    var body: some View {
        VideoPlayer(player: player)
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .onAppear { if player == nil { player = AVPlayer(url: url) } }
            .onDisappear { player?.pause() }
    }
}
