import AVFoundation
import CoreImage
import Photos
import SwiftUI
import VideoToolbox

/// A file picked by the user. Files from the Files app are read where they are (no copy),
/// so even 30 GB recordings don't need double the space. Picks from Photos are copies.
struct SourceFile {
    let url: URL
    let bookmark: Data?
    let isTemporaryCopy: Bool

    /// Opens the file for reading; call the returned closure when done.
    func open() throws -> (URL, () -> Void) {
        guard let bookmark else { return (url, {}) }
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        let ok = resolved.startAccessingSecurityScopedResource()
        return (resolved, { if ok { resolved.stopAccessingSecurityScopedResource() } })
    }

    func cleanUp() {
        if isTemporaryCopy { try? FileManager.default.removeItem(at: url) }
    }
}

enum ItemStatus: Equatable {
    case waiting
    case preparing(String)
    case working(Double)
    case done
    case failed(String)
    case stopped
}

@MainActor
final class QueueItem: ObservableObject, Identifiable {
    enum Kind { case video, photo }

    let id = UUID()
    let kind: Kind
    let name: String
    let source: SourceFile
    let videoSettings: JobSettings?
    let photoResolution: PhotoResolution?
    let useApple: Bool

    @Published var status: ItemStatus = .waiting
    @Published var thumbnail: UIImage?
    @Published var detail = ""
    @Published var preview: UIImage?
    @Published var timeLeft: Double?
    @Published var elapsed: Double = 0
    @Published var outputURL: URL?
    @Published var after: UIImage?
    @Published var savedToPhotos = false

    init(kind: Kind, name: String, source: SourceFile, videoSettings: JobSettings? = nil,
         photoResolution: PhotoResolution? = nil, useApple: Bool) {
        self.kind = kind
        self.name = name
        self.source = source
        self.videoSettings = videoSettings
        self.photoResolution = photoResolution
        self.useApple = useApple
    }

    var target: String {
        switch kind {
        case .video:
            guard let s = videoSettings else { return "" }
            let res = s.resolution == .original ? "Original size" : s.resolution.rawValue
            let fps = s.fps.value.map { "\(Fmt.fps($0)) fps" } ?? "original fps"
            return "\(res) · \(fps)"
        case .photo:
            return photoResolution?.rawValue ?? ""
        }
    }

    var isFinished: Bool {
        switch status {
        case .done, .failed, .stopped: return true
        default: return false
        }
    }
}

@MainActor
final class QueueModel: ObservableObject {
    @Published var items: [QueueItem] = []
    @Published var running = false
    @Published var importing: String?

    // Settings for new items
    @Published var videoResolution: ResolutionChoice = .p1080
    @Published var videoFPS: FPSChoice = .f60
    @Published var useApple = true
    @Published var photoResolution: PhotoResolution = .k4

    // While working
    @Published var keepScreenOn = true { didSet { applyScreen() } }
    @Published var dimScreen = false { didSet { applyScreen() } }
    @Published var autoSaveToPhotos = true
    @Published var autoStart = true

    private var worker: Task<Void, Never>?
    private var currentJob: Task<Void, Error>?
    private var stopRequested = false
    private var savedBrightness: CGFloat?
    let ci: CIContext = {
        if let d = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: d, options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
        }
        return CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    }()

    var waitingCount: Int { items.filter { $0.status == .waiting }.count }

    init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: .main) { _ in
            DiagnosticsLog.shared.write("Memory warning from iPadOS: \(DiagnosticsLog.memoryText())")
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                               object: nil, queue: .main) { _ in
            DiagnosticsLog.shared.write("Heat level changed: \(ProcessInfo.processInfo.thermalState.rawValue) (0 cool … 3 very hot)")
        }
    }

    // MARK: Adding

    func addVideos(_ sources: [SourceFile]) async {
        let settings = JobSettings(resolution: videoResolution, fps: videoFPS)
        for (n, src) in sources.enumerated() {
            importing = "Adding video \(n + 1) of \(sources.count)…"
            let name = src.url.deletingPathExtension().lastPathComponent
            let item = QueueItem(kind: .video, name: name, source: src, videoSettings: settings, useApple: useApple)
            items.append(item)
            if let opened = try? src.open() {
                let (url, close) = opened
                defer { close() }
                if let info = try? await VideoInfo.load(url) {
                    let (w, h) = settings.outputSize(for: info)
                    let fps = settings.outputFPS(for: info)
                    item.detail = "\(info.width)×\(info.height) · \(Fmt.fps(info.fps)) fps → \(w)×\(h) · \(Fmt.fps(fps)) fps · \(Fmt.time(info.duration))"
                } else {
                    item.detail = "Couldn't read this video"
                }
                item.thumbnail = await Self.videoThumbnail(url)
            }
        }
        importing = nil
        if autoStart { start() }
    }

    func addPhotos(_ sources: [SourceFile]) async {
        let res = photoResolution
        for (n, src) in sources.enumerated() {
            importing = "Adding picture \(n + 1) of \(sources.count)…"
            let name = src.url.deletingPathExtension().lastPathComponent
            let item = QueueItem(kind: .photo, name: name, source: src, photoResolution: res, useApple: true)
            items.append(item)
            if let opened = try? src.open() {
                let (url, close) = opened
                defer { close() }
                if let photo = try? LoadedPhoto.load(url, ci: ci) {
                    let (w, h) = PhotoJob.targetSize(width: photo.width, height: photo.height, resolution: res)
                    item.detail = w == photo.width
                        ? "\(photo.width)×\(photo.height) · already \(res.rawValue) or bigger, kept as is"
                        : "\(photo.width)×\(photo.height) → \(w)×\(h)"
                    item.thumbnail = photo.preview
                } else {
                    item.detail = "Couldn't read this picture"
                }
            }
        }
        importing = nil
        if autoStart { start() }
    }

    // MARK: Running

    func start() {
        guard !running, waitingCount > 0 else { return }
        running = true
        stopRequested = false
        applyScreen()
        if autoSaveToPhotos { PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in } }
        worker = Task {
            while !stopRequested, let item = items.first(where: { $0.status == .waiting }) {
                await process(item)
            }
            running = false
            applyScreen()
        }
    }

    /// Stops the current item and leaves the rest waiting.
    func stop() {
        stopRequested = true
        currentJob?.cancel()
    }

    func remove(_ item: QueueItem) {
        guard !(running && !item.isFinished && item.status != .waiting) else { return }
        items.removeAll { $0.id == item.id }
        if item.status == .waiting { item.source.cleanUp() }
    }

    func clearFinished() {
        items.removeAll { $0.isFinished }
    }

    func retry(_ item: QueueItem) {
        item.status = .waiting
        item.preview = nil
        if autoStart { start() }
    }

    private func process(_ item: QueueItem) async {
        item.status = .preparing("Starting…")
        let start = Date()
        do {
            let (url, close) = try item.source.open()
            defer { close() }
            switch item.kind {
            case .video:
                try await runVideo(item, url: url, start: start)
            case .photo:
                try await runPhoto(item, url: url, start: start)
            }
            item.elapsed = Date().timeIntervalSince(start)
            item.timeLeft = nil
            item.status = .done
            DiagnosticsLog.shared.write("Done: \(item.name) in \(Fmt.time(item.elapsed)) \(DiagnosticsLog.memoryText())")
            item.source.cleanUp()
            if autoSaveToPhotos, let out = item.outputURL { save(item, out) }
        } catch is CancellationError {
            item.status = .stopped
        } catch {
            if Task.isCancelled || stopRequested { item.status = .stopped }
            else {
                item.status = .failed(error.localizedDescription)
                DiagnosticsLog.shared.write("Failed: \(item.name): \(error.localizedDescription)")
            }
        }
        currentJob = nil
    }

    private func runVideo(_ item: QueueItem, url: URL, start: Date) async throws {
        guard let settings = item.videoSettings else { return }
        let info = try await VideoInfo.load(url)
        if item.useApple {
            let (w, h) = settings.outputSize(for: info)
            if let config = Upscaler.appleConfiguration(sourceWidth: info.width, sourceHeight: info.height,
                                                        outputWidth: w, outputHeight: h) {
                _ = try await ensureAppleModel(config) { p in
                    item.status = .preparing("Getting Apple's upscaling model (one time) \(Int(p * 100))%")
                }
            }
        }
        item.status = .working(0)
        let pipeline = Pipeline(info: info, settings: settings, name: item.name)
        let useApple = item.useApple
        let job = Task.detached(priority: .userInitiated) {
            let out = try await pipeline.run(useAppleUpscaler: useApple) { p in
                Task { @MainActor in
                    item.status = .working(min(1, Double(p.done) / Double(max(p.total, 1))))
                    if let img = p.preview { item.preview = img }
                    item.elapsed = p.elapsed
                    if p.done > 3 {
                        item.timeLeft = p.elapsed / Double(p.done) * Double(max(p.total - p.done, 0))
                    }
                }
            }
            await MainActor.run { item.outputURL = out }
        }
        currentJob = job
        try await job.value
    }

    private func runPhoto(_ item: QueueItem, url: URL, start: Date) async throws {
        guard let res = item.photoResolution else { return }
        let ci = self.ci
        // Make sure Apple's model is there (photo mode)
        if let photo = try? LoadedPhoto.load(url, ci: ci) {
            let target = PhotoJob.targetSize(width: photo.width, height: photo.height, resolution: res)
            if let s = PhotoJob.appleScale(width: photo.width, height: photo.height, target: target),
               let plan = PhotoUpscaler(scale: s, ci: ci).plan(width: photo.width, height: photo.height) {
                let ok = try await ensureAppleModel(plan.config) { p in
                    item.status = .preparing("Getting Apple's upscaling model (one time) \(Int(p * 100))%")
                }
                if !ok { throw FrameBoostError.message("Couldn't download Apple's upscaling model. Check the internet connection.") }
            }
        }
        item.status = .working(0)
        let name = item.name
        let job = Task.detached(priority: .userInitiated) {
            let (out, _, after) = try await PhotoJob.run(url: url, name: name, resolution: res, ci: ci) { p in
                Task { @MainActor in
                    item.status = .working(p)
                    let el = Date().timeIntervalSince(start)
                    item.elapsed = el
                    if p > 0.05 { item.timeLeft = el / p * (1 - p) }
                }
            }
            await MainActor.run { item.outputURL = out; item.after = after }
        }
        currentJob = job
        try await job.value
    }

    func save(_ item: QueueItem, _ url: URL) {
        let isVideo = item.kind == .video
        PHPhotoLibrary.shared().performChanges({
            if isVideo {
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } else {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
            }
        }) { ok, _ in
            Task { @MainActor in item.savedToPhotos = ok }
        }
    }

    // MARK: Screen

    private var screen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen
    }

    /// Keeps the iPad awake (and optionally dimmed, so it runs cooler) while the queue runs.
    func applyScreen() {
        UIApplication.shared.isIdleTimerDisabled = running && keepScreenOn
        guard let screen else { return }
        if running && dimScreen {
            if savedBrightness == nil { savedBrightness = screen.brightness }
            screen.brightness = 0.05
        } else if let b = savedBrightness {
            screen.brightness = b
            savedBrightness = nil
        }
    }

    /// Tap while dimmed: brighten for now, dim again on the next item or toggle.
    func brightenForNow() {
        if let b = savedBrightness, let screen { screen.brightness = b }
    }

    private static func videoThumbnail(_ url: URL) async -> UIImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 400, height: 400)
        guard let cg = try? await gen.image(at: .zero).image else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Waits for Apple's upscaling model to be on the iPad, starting the download if needed.
/// Returns false if it can't be downloaded.
@MainActor
func ensureAppleModel(_ config: VTSuperResolutionScalerConfiguration,
                      onProgress: (Double) -> Void) async throws -> Bool {
    if config.configurationModelStatus == .ready { return true }
    if config.configurationModelStatus == .downloadRequired {
        config.downloadConfigurationModel { _ in }
    }
    var retried = false
    while config.configurationModelStatus != .ready {
        try Task.checkCancellation()
        onProgress(Double(config.configurationModelPercentageAvailable))
        try await Task.sleep(nanoseconds: 300_000_000)
        if config.configurationModelStatus == .downloadRequired {
            if retried { return false }
            retried = true
            config.downloadConfigurationModel { _ in }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
    return true
}
