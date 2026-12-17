import CoreImage
import Photos
import SwiftUI
import VideoToolbox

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

@MainActor
final class PhotoModel: ObservableObject {
    enum Stage: Equatable {
        case empty, loading, ready
        case downloadingModel(Double)
        case working(Double)
        case done
        case failed(String)
    }

    @Published var stage: Stage = .empty
    @Published var photo: LoadedPhoto?
    @Published var scale: Int = 2
    @Published var resultURL: URL?
    @Published var resultPreview: UIImage?
    @Published var resultSize: (Int, Int) = (0, 0)
    @Published var savedToPhotos = false
    @Published var elapsed: Double = 0

    let ci: CIContext = {
        if let d = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: d, options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
        }
        return CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    }()

    private var job: Task<Void, Never>?
    static let maxOutputPixels = 100_000_000

    var scales: [Int] { PhotoUpscaler.supportedScales }

    func allowed(_ s: Int) -> Bool {
        guard let photo else { return false }
        return photo.width * s * photo.height * s <= Self.maxOutputPixels
    }

    func load(_ url: URL) {
        stage = .loading
        savedToPhotos = false
        resultURL = nil
        resultPreview = nil
        do {
            photo = try LoadedPhoto.load(url, ci: ci)
            if !allowed(scale) { scale = scales.first(where: allowed) ?? 2 }
            stage = .ready
        } catch {
            stage = .failed(error.localizedDescription)
        }
    }

    func reset() {
        photo = nil
        resultURL = nil
        resultPreview = nil
        stage = .empty
    }

    func start() {
        guard let photo else { return }
        savedToPhotos = false
        let scale = self.scale
        job = Task {
            do {
                let upscaler = PhotoUpscaler(scale: scale, ci: ci)
                guard let plan = upscaler.plan(width: photo.width, height: photo.height) else {
                    throw FrameBoostError.message("Apple's upscaler can't take this photo at ×\(scale).")
                }
                stage = .downloadingModel(0)
                guard try await ensureAppleModel(plan.config, onProgress: { self.stage = .downloadingModel($0) }) else {
                    throw FrameBoostError.message("Couldn't download Apple's upscaling model. Check the internet connection and try again.")
                }
                stage = .working(0)
                let start = Date()
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = false }
                let ci = self.ci
                let image = photo.image
                let space = photo.colorSpace
                let name = photo.url.deletingPathExtension().lastPathComponent
                let (url, preview, size) = try await Task.detached(priority: .userInitiated) { () -> (URL, UIImage?, (Int, Int)) in
                    let big = try await upscaler.upscale(image) { p in
                        Task { @MainActor in self.stage = .working(p) }
                    }
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("\(name) \(scale)x FrameBoost.png")
                    try? FileManager.default.removeItem(at: url)
                    guard let png = ci.pngRepresentation(of: big, format: .RGBA8, colorSpace: space) else {
                        throw FrameBoostError.message("Couldn't save the upscaled photo.")
                    }
                    try png.write(to: url)
                    let preview = makeUIImage(big, ci: ci, colorSpace: space, maxSide: 2400)
                    return (url, preview, (Int(big.extent.width), Int(big.extent.height)))
                }.value
                elapsed = Date().timeIntervalSince(start)
                resultURL = url
                resultPreview = preview
                resultSize = size
                stage = .done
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
        stage = photo == nil ? .empty : .ready
    }

    func saveToPhotos() {
        guard let url = resultURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
            }) { ok, _ in
                Task { @MainActor in self.savedToPhotos = ok }
            }
        }
    }
}
