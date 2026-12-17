import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhotoView: View {
    @EnvironmentObject var queue: QueueModel
    @Binding var tab: Int
    @State private var pickerItems: [PhotosPickerItem] = []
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
                    Card {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Resolution").font(.headline)
                            Picker("Resolution", selection: $queue.photoResolution) {
                                ForEach(PhotoResolution.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            Text(help).font(.subheadline).foregroundStyle(.secondary)
                            Text("Uses Apple's own upscaler built into iPadOS for M-chip iPads. It sharpens what's in the picture and doesn't invent new details. Saved as PNG, so no compression is added.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Card {
                        VStack(spacing: 14) {
                            Image(systemName: "photo.stack").font(.system(size: 48)).foregroundStyle(.tint)
                            Text("Add pictures to the queue").font(.title3.bold())
                            PhotosPicker(selection: $pickerItems, maxSelectionCount: nil, matching: .images) {
                                Label("Choose from Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            Button { showFiles = true } label: {
                                Label("Choose from Files", systemImage: "folder").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered).controlSize(.large)
                            if let importing = queue.importing { ProgressView(importing) }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding()
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Photo")
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            pickerItems = []
            Task {
                var sources: [SourceFile] = []
                for (n, item) in picked.enumerated() {
                    queue.importing = "Copying picture \(n + 1) of \(picked.count)…"
                    if let image = try? await item.loadTransferable(type: PickedImage.self) {
                        sources.append(SourceFile(url: image.url, bookmark: nil, isTemporaryCopy: true))
                    }
                }
                await queue.addPhotos(sources)
                tab = 2
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            let sources = sourcesFromFiles(urls)
            Task {
                await queue.addPhotos(sources)
                tab = 2
            }
        }
    }

    private var help: String {
        let size: String
        switch queue.photoResolution {
        case .p1080: size = "Short side 1080 pixels (1920×1080 for a landscape picture)."
        case .k2: size = "Short side 1440 pixels (2560×1440 for a landscape picture)."
        case .k4: size = "Short side 2160 pixels (3840×2160 for a landscape picture)."
        case .k8: size = "Short side 4320 pixels (7680×4320 for a landscape picture)."
        }
        return size + " Pictures already this big are kept as they are."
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
                Rectangle().fill(.white).frame(width: 2).offset(x: w * split - 1).shadow(radius: 2)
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
