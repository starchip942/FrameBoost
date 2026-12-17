import AVFoundation
import Photos
import SwiftUI
import VideoToolbox

@MainActor
final class AppModel: ObservableObject {
    enum Stage: Equatable {
        case empty
        case loading
        case ready
        case downloadingUpscaler(Double)
        case working
        case done(URL)
        case failed(String)
    }

    @Published var stage: Stage = .empty
    @Published var info: VideoInfo?
    @Published var resolution: ResolutionChoice = .p1080
    @Published var fps: FPSChoice = .f60
    @Published var progress = JobProgress(done: 0, total: 1, elapsed: 0, preview: nil)
    @Published var thumbnail: UIImage?
    @Published var savedToPhotos = false
    @Published var useAppleUpscaler = true

    private var job: Task<Void, Never>?

    var settings: JobSettings { JobSettings(resolution: resolution, fps: fps) }

    func load(_ url: URL) {
        stage = .loading
        savedToPhotos = false
        Task {
            do {
                let info = try await VideoInfo.load(url)
                self.info = info
                self.thumbnail = await Self.thumbnail(url)
                stage = .ready
            } catch {
                stage = .failed(error.localizedDescription)
            }
        }
    }

    /// What will upscale this job, in plain words.
    var upscalerDescription: String {
        guard let info else { return "" }
        let (w, h) = settings.outputSize(for: info)
        if w == info.width && h == info.height { return "No upscaling needed" }
        if w < info.width { return "Downscale (high-quality resize)" }
        guard useAppleUpscaler else { return "High-quality resize (Lanczos)" }
        if let c = Upscaler.appleConfiguration(sourceWidth: info.width, sourceHeight: info.height, outputWidth: w, outputHeight: h) {
            let extra = c.configurationModelStatus == .ready ? "" : " (needs a one-time download)"
            return "Apple super resolution ×\(c.scaleFactor)\(extra)"
        }
        return "High-quality resize (Apple super resolution can't do this size)"
    }

    var frameDescription: String {
        guard let info else { return "" }
        let out = settings.outputFPS(for: info)
        if abs(out - info.fps) < 0.01 { return "Frame rate stays the same" }
        return "RIFE 4.26 (fp16): \(Self.fpsText(info.fps)) → \(Self.fpsText(out)) fps"
    }

    func start() {
        guard let info else { return }
        savedToPhotos = false
        job = Task {
            do {
                if useAppleUpscaler { try await prepareAppleUpscaler(info) }
                stage = .working
                progress = JobProgress(done: 0, total: 1, elapsed: 0, preview: nil)
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let pipeline = Pipeline(info: info, settings: settings)
                let apple = useAppleUpscaler
                let url = try await Task.detached(priority: .userInitiated) {
                    try await pipeline.run(useAppleUpscaler: apple) { p in
                        Task { @MainActor in self.progress = p }
                    }
                }.value
                stage = .done(url)
            } catch is CancellationError {
                stage = .ready
            } catch {
                stage = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        job?.cancel()
        job = nil
        stage = info == nil ? .empty : .ready
    }

    func reset() {
        info = nil
        thumbnail = nil
        stage = .empty
    }

    private func prepareAppleUpscaler(_ info: VideoInfo) async throws {
        let (w, h) = settings.outputSize(for: info)
        guard let config = Upscaler.appleConfiguration(sourceWidth: info.width, sourceHeight: info.height,
                                                       outputWidth: w, outputHeight: h),
              config.configurationModelStatus != .ready else { return }
        stage = .downloadingUpscaler(Double(config.configurationModelPercentageAvailable))
        if config.configurationModelStatus == .downloadRequired {
            config.downloadConfigurationModel { _ in }
        }
        while config.configurationModelStatus != .ready {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 300_000_000)
            stage = .downloadingUpscaler(Double(config.configurationModelPercentageAvailable))
            if config.configurationModelStatus == .downloadRequired {
                // download failed or was never started: try again once more, then give up on it
                config.downloadConfigurationModel { _ in }
                try await Task.sleep(nanoseconds: 2_000_000_000)
                if config.configurationModelStatus == .downloadRequired { return }
            }
        }
    }

    func saveToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, _ in
                Task { @MainActor in self.savedToPhotos = ok }
            }
        }
    }

    static func fpsText(_ f: Double) -> String {
        abs(f - f.rounded()) < 0.01 ? String(Int(f.rounded())) : String(format: "%.2f", f)
    }

    static func timeText(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "–" }
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
    }

    private static func thumbnail(_ url: URL) async -> UIImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 800, height: 800)
        guard let cg = try? await gen.image(at: .zero).image else { return nil }
        return UIImage(cgImage: cg)
    }
}
