import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Picked", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(received.file.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFiles = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    switch model.stage {
                    case .empty:
                        pickCard
                    case .loading:
                        ProgressView("Opening video…").padding(40)
                    case .ready:
                        videoCard
                        optionsCard
                        startButton
                    case .downloadingUpscaler(let p):
                        videoCard
                        card {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Getting Apple's upscaling model").font(.headline)
                                Text("This only happens once.").foregroundStyle(.secondary)
                                ProgressView(value: p)
                                Button("Cancel", role: .cancel) { model.cancel() }
                            }
                        }
                    case .working:
                        workingCard
                    case .done(let url):
                        doneCard(url)
                    case .failed(let message):
                        card {
                            VStack(alignment: .leading, spacing: 12) {
                                Label("Something went wrong", systemImage: "exclamationmark.triangle.fill")
                                    .font(.headline).foregroundStyle(.orange)
                                Text(message).textSelection(.enabled)
                                HStack {
                                    if model.info != nil { Button("Back") { model.stage = .ready } }
                                    Button("Choose another video") { model.reset() }
                                }
                            }
                        }
                    }
                }
                .padding()
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("FrameBoost")
            .toolbar {
                if case .ready = model.stage {
                    Button("New video") { model.reset() }
                }
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            model.stage = .loading
            Task {
                if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                    model.load(movie.url)
                } else {
                    model.stage = .failed("Couldn't open that video.")
                }
                pickerItem = nil
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie]) { result in
            guard case .success(let url) = result else { return }
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Picked", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                model.load(dest)
            } catch {
                model.stage = .failed("Couldn't copy that file: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Cards

    private var pickCard: some View {
        card {
            VStack(spacing: 16) {
                Image(systemName: "film.stack").font(.system(size: 56)).foregroundStyle(.tint)
                Text("Make videos smoother and sharper").font(.title2.bold()).multilineTextAlignment(.center)
                Text("Adds in-between frames (for example 24 → 60 fps) and upscales to 1080p, 2K or 4K.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                PhotosPicker(selection: $pickerItem, matching: .videos) {
                    Label("Choose from Photos", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                Button { showFiles = true } label: {
                    Label("Choose from Files", systemImage: "folder").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).controlSize(.large)
            }
            .padding(.vertical, 8)
        }
    }

    private var videoCard: some View {
        card {
            HStack(spacing: 16) {
                if let thumb = model.thumbnail {
                    Image(uiImage: thumb).resizable().scaledToFill()
                        .frame(width: 140, height: 90).clipShape(RoundedRectangle(cornerRadius: 10))
                }
                if let info = model.info {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(info.url.deletingPathExtension().lastPathComponent).font(.headline).lineLimit(2)
                        Text("\(info.width)×\(info.height) · \(AppModel.fpsText(info.fps)) fps · \(AppModel.timeText(info.duration))")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var optionsCard: some View {
        card {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Resolution").font(.headline)
                    Picker("Resolution", selection: $model.resolution) {
                        ForEach(ResolutionChoice.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if let info = model.info {
                        let (w, h) = model.settings.outputSize(for: info)
                        Text("\(w)×\(h) · \(model.upscalerDescription)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Frame rate").font(.headline)
                    Picker("Frame rate", selection: $model.fps) {
                        ForEach(FPSChoice.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(model.frameDescription).font(.subheadline).foregroundStyle(.secondary)
                }
                Toggle("Use Apple super resolution", isOn: $model.useAppleUpscaler)
                Text("FrameBoost makes the in-between frames first, at the original size, then upscales. That's faster and looks the same.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var startButton: some View {
        Button { model.start() } label: {
            Label("Start", systemImage: "sparkles").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
    }

    private var workingCard: some View {
        let p = model.progress
        let fraction = min(1, Double(p.done) / Double(max(p.total, 1)))
        let perFrame = p.done > 0 ? p.elapsed / Double(p.done) : 0
        let left = perFrame * Double(max(p.total - p.done, 0))
        return card {
            VStack(alignment: .leading, spacing: 14) {
                if let preview = p.preview {
                    Image(uiImage: preview).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .frame(maxWidth: .infinity)
                }
                ProgressView(value: fraction)
                HStack {
                    Text("\(Int(fraction * 100))%").font(.title3.bold().monospacedDigit())
                    Spacer()
                    Text("Frame \(p.done) of \(p.total)").monospacedDigit().foregroundStyle(.secondary)
                }
                HStack {
                    Text("Elapsed \(AppModel.timeText(p.elapsed))")
                    Spacer()
                    Text(p.done > 3 ? "About \(AppModel.timeText(left)) left" : "Working out time left…")
                }
                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                Text("Keep FrameBoost open until it's done. iPadOS pauses it in the background.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Cancel", role: .destructive) { model.cancel() }
            }
        }
    }

    private func doneCard(_ url: URL) -> some View {
        card {
            VStack(alignment: .leading, spacing: 14) {
                Label("Done", systemImage: "checkmark.circle.fill").font(.title2.bold()).foregroundStyle(.green)
                ResultPlayer(url: url)
                Text("Took \(AppModel.timeText(model.progress.elapsed)) for \(model.progress.done) frames.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button {
                        model.saveToPhotos(url)
                    } label: {
                        Label(model.savedToPhotos ? "Saved" : "Save to Photos",
                              systemImage: model.savedToPhotos ? "checkmark" : "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.savedToPhotos)
                    ShareLink(item: url) { Label("Share or save to Files", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered)
                }
                HStack {
                    Button("Try other settings") { model.stage = .ready }
                    Spacer()
                    Button("New video") { model.reset() }
                }
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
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
