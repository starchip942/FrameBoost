import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PickedImage: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PickedPhotos", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(received.file.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedImage(url: dest)
        }
    }
}

struct PhotoView: View {
    @StateObject private var model = PhotoModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFiles = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if !PhotoUpscaler.isAvailable {
                        Card {
                            Label("Apple's upscaler isn't available on this device. It needs iPadOS 26 on an M-chip iPad.",
                                  systemImage: "exclamationmark.triangle")
                        }
                    }
                    switch model.stage {
                    case .empty:
                        pickCard
                    case .loading:
                        ProgressView("Opening picture…").padding(40)
                    case .ready:
                        photoCard
                        optionsCard
                        Button { model.start() } label: {
                            Label("Upscale", systemImage: "sparkles").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(!PhotoUpscaler.isAvailable || !model.allowed(model.scale))
                    case .downloadingModel(let p):
                        Card {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Getting Apple's upscaling model").font(.headline)
                                Text("This only happens once.").foregroundStyle(.secondary)
                                ProgressView(value: p)
                                Button("Cancel", role: .cancel) { model.cancel() }
                            }
                        }
                    case .working(let p):
                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                if let preview = model.photo?.preview {
                                    Image(uiImage: preview).resizable().scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                Text("Upscaling ×\(model.scale)…").font(.headline)
                                ProgressView(value: p)
                                Button("Cancel", role: .destructive) { model.cancel() }
                            }
                        }
                    case .done:
                        doneCard
                    case .failed(let message):
                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                Label("Something went wrong", systemImage: "exclamationmark.triangle.fill")
                                    .font(.headline).foregroundStyle(.orange)
                                Text(message).textSelection(.enabled)
                                HStack {
                                    if model.photo != nil { Button("Back") { model.stage = .ready } }
                                    Button("Choose another picture") { model.reset() }
                                }
                            }
                        }
                    }
                }
                .padding()
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Photo upscale")
            .toolbar {
                if model.stage == .ready || model.stage == .done {
                    Button("New picture") { model.reset() }
                }
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            model.stage = .loading
            Task {
                if let picked = try? await item.loadTransferable(type: PickedImage.self) {
                    model.load(picked.url)
                } else {
                    model.stage = .failed("Couldn't open that picture.")
                }
                pickerItem = nil
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PickedPhotos", isDirectory: true)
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

    private var pickCard: some View {
        Card {
            VStack(spacing: 16) {
                Image(systemName: "photo.badge.plus").font(.system(size: 56)).foregroundStyle(.tint)
                Text("Make photos bigger and sharper").font(.title2.bold()).multilineTextAlignment(.center)
                Text("Uses Apple's own upscaler, built into iPadOS for M-chip iPads. It sharpens what's in the photo and doesn't invent new details.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label("Choose from Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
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

    private var photoCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                if let preview = model.photo?.preview {
                    Image(uiImage: preview).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .frame(maxWidth: .infinity)
                }
                if let p = model.photo {
                    Text("\(p.url.deletingPathExtension().lastPathComponent) · \(p.width)×\(p.height)")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var optionsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text("Size").font(.headline)
                Picker("Size", selection: $model.scale) {
                    ForEach(model.scales.isEmpty ? [2, 4] : model.scales, id: \.self) { s in
                        Text("\(s)×").tag(s)
                    }
                }
                .pickerStyle(.segmented)
                if let p = model.photo {
                    if model.allowed(model.scale) {
                        Text("Result: \(p.width * model.scale)×\(p.height * model.scale)")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("Too big at \(model.scale)× (over 100 megapixels). Pick a smaller size.")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                }
                Text("Saved as PNG, so no compression is added.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var doneCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                Label("Done", systemImage: "checkmark.circle.fill").font(.title2.bold()).foregroundStyle(.green)
                if let before = model.photo?.preview, let after = model.resultPreview {
                    CompareSlider(before: before, after: after)
                    Text("Drag the line to compare before and after.").font(.footnote).foregroundStyle(.secondary)
                }
                Text("\(model.resultSize.0)×\(model.resultSize.1) · took \(AppModel.timeText(model.elapsed))")
                    .foregroundStyle(.secondary)
                if let url = model.resultURL {
                    HStack {
                        Button { model.saveToPhotos() } label: {
                            Label(model.savedToPhotos ? "Saved" : "Save to Photos",
                                  systemImage: model.savedToPhotos ? "checkmark" : "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.savedToPhotos)
                        ShareLink(item: url) { Label("Share or save to Files", systemImage: "square.and.arrow.up") }
                            .buttonStyle(.bordered)
                    }
                }
                HStack {
                    Button("Try another size") { model.stage = .ready }
                    Spacer()
                    Button("New picture") { model.reset() }
                }
            }
        }
    }
}

/// Before/after view with a draggable divider. Both pictures are shown at the same size.
struct CompareSlider: View {
    let before: UIImage
    let after: UIImage
    @State private var split: CGFloat = 0.5

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Image(uiImage: after).resizable().scaledToFit()
                Image(uiImage: before).resizable().scaledToFit()
                    .mask(alignment: .leading) { Rectangle().frame(width: max(0, w * split)) }
                Rectangle().fill(.white).frame(width: 2).offset(x: w * split - 1)
                    .shadow(radius: 2)
                HStack {
                    Text("Before").font(.caption.bold()).padding(6).background(.black.opacity(0.5), in: Capsule())
                    Spacer()
                    Text("After").font(.caption.bold()).padding(6).background(.black.opacity(0.5), in: Capsule())
                }
                .foregroundStyle(.white).padding(8).frame(maxHeight: .infinity, alignment: .top)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                split = min(1, max(0, v.location.x / max(w, 1)))
            })
        }
        .aspectRatio(after.size.width / max(after.size.height, 1), contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}
