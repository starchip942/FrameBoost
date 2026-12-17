import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import UIKit
import VideoToolbox

/// Upscales one photo with Apple's super resolution in its photo mode (iPadOS 26).
/// Big photos are done in overlapping tiles; only each tile's middle is kept, so there are no seams.
final class PhotoUpscaler {
    let scale: Int
    private let ci: CIContext

    init(scale: Int, ci: CIContext) {
        self.scale = scale
        self.ci = ci
    }

    static var isAvailable: Bool { VTSuperResolutionScalerConfiguration.isSupported }

    static var supportedScales: [Int] {
        guard isAvailable else { return [] }
        return VTSuperResolutionScalerConfiguration.supportedScaleFactors.filter { $0 == 2 || $0 == 4 }.sorted()
    }

    static func configuration(width: Int, height: Int, scale: Int) -> VTSuperResolutionScalerConfiguration? {
        VTSuperResolutionScalerConfiguration(
            frameWidth: width, frameHeight: height, scaleFactor: scale,
            inputType: .image, usePrecomputedFlow: false,
            qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision)
    }

    /// The whole photo if Apple's upscaler takes it in one go, otherwise the biggest square tile it takes.
    func plan(width: Int, height: Int) -> (config: VTSuperResolutionScalerConfiguration, tile: Int?)? {
        if let c = Self.configuration(width: width, height: height, scale: scale) { return (c, nil) }
        var sizes = [2048, 1536, 1024, 768, 512]
        if let maxDims = VTSuperResolutionScalerConfiguration.maximumDimensions {
            let m = Int(min(maxDims.width, maxDims.height))
            sizes = [m] + sizes.filter { $0 < m }
        }
        for t in sizes where t >= 256 {
            if let c = Self.configuration(width: t, height: t, scale: scale) { return (c, t) }
        }
        return nil
    }

    func upscale(_ input: CIImage, onProgress: @escaping (Double) -> Void) async throws -> CIImage {
        let w = Int(input.extent.width), h = Int(input.extent.height)
        guard let (config, tileSize) = plan(width: w, height: h) else {
            throw FrameBoostError.message("Apple's upscaler can't take a \(w)×\(h) photo at ×\(scale).")
        }
        guard config.configurationModelStatus == .ready else {
            throw FrameBoostError.message("Apple's upscaling model isn't downloaded yet.")
        }
        let processor = VTFrameProcessor()
        try processor.startSession(configuration: config)
        defer { processor.endSession() }

        let srcW = config.frameWidth, srcH = config.frameHeight
        let srcPool = try BufferPool(width: srcW, height: srcH, extra: config.sourcePixelBufferAttributes as [String: Any])
        let dstPool = try BufferPool(width: srcW * scale, height: srcH * scale,
                                     extra: config.destinationPixelBufferAttributes as [String: Any])
        let bgraPool = try BufferPool(width: srcW, height: srcH)
        var transfer: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
        guard let transfer else { throw FrameBoostError.message("Couldn't set up the photo converter.") }

        let source = input.transformed(by: CGAffineTransform(translationX: -input.extent.minX, y: -input.extent.minY))
        let outW = w * scale, outH = h * scale
        let result = try BufferPool(width: outW, height: outH).make()

        // Tiles (in the photo's own pixels). One tile covers everything when the photo fits.
        let margin = tileSize == nil ? 0 : 48
        let t = tileSize ?? max(w, h)
        let stride = max(64, t - 2 * margin)
        var rects: [CGRect] = []
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                rects.append(CGRect(x: x, y: y, width: min(stride, w - x), height: min(stride, h - y)))
                x += stride
            }
            y += stride
        }

        for (n, keep) in rects.enumerated() {
            try Task.checkCancellation()
            // The area actually fed in: the kept part plus a margin of real neighbours (edges repeated outside the photo).
            let ox = Int(keep.minX) - margin, oy = Int(keep.minY) - margin
            let tile = source.clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: CGFloat(-ox), y: CGFloat(-oy)))
                .cropped(to: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            let bgra = try bgraPool.make()
            ci.render(tile, to: bgra)
            let src = try srcPool.make()
            tagRec709(src)
            let status = VTPixelTransferSessionTransferImage(transfer, from: bgra, to: src)
            guard status == noErr else { throw FrameBoostError.message("Couldn't prepare the photo (\(status)).") }
            let dst = try dstPool.make()
            guard let sf = VTFrameProcessorFrame(buffer: src, presentationTimeStamp: .zero),
                  let df = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: .zero),
                  let params = VTSuperResolutionScalerParameters(
                    sourceFrame: sf, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil,
                    submissionMode: .random, destinationFrame: df)
            else { throw FrameBoostError.message("Couldn't set up the upscaler.") }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                processor.process(parameters: params) { _, error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
            let s = CGFloat(scale)
            let placed = CIImage(cvPixelBuffer: dst)
                .transformed(by: CGAffineTransform(translationX: CGFloat(ox) * s, y: CGFloat(oy) * s))
            let keepOut = CGRect(x: keep.minX * s, y: keep.minY * s, width: keep.width * s, height: keep.height * s)
            let destination = CIRenderDestination(pixelBuffer: result)
            destination.colorSpace = nil
            let task = try ci.startTask(toRender: placed, from: keepOut, to: destination, at: keepOut.origin)
            _ = try task.waitUntilCompleted()
            onProgress(Double(n + 1) / Double(rects.count))
        }
        return CIImage(cvPixelBuffer: result)
    }
}

/// Marks a buffer as standard HD colour, so colour conversions are done the same way everywhere.
func tagRec709(_ buffer: CVPixelBuffer) {
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
}

struct LoadedPhoto {
    let url: URL
    let image: CIImage       // already turned the right way up
    let colorSpace: CGColorSpace
    let preview: UIImage?

    var width: Int { Int(image.extent.width) }
    var height: Int { Int(image.extent.height) }

    static func load(_ url: URL, ci: CIContext) throws -> LoadedPhoto {
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw FrameBoostError.message("Couldn't open that picture.")
        }
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let flat = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        return LoadedPhoto(url: url, image: flat, colorSpace: space,
                           preview: makeUIImage(flat, ci: ci, colorSpace: space, maxSide: 1600))
    }
}

/// Turns a CIImage into a UIImage, optionally shrunk so its longest side is at most `maxSide`.
func makeUIImage(_ image: CIImage, ci: CIContext, colorSpace: CGColorSpace, maxSide: CGFloat? = nil) -> UIImage? {
    var img = image
    if let maxSide {
        let s = min(1, maxSide / max(image.extent.width, image.extent.height))
        if s < 1 {
            img = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1])
        }
    }
    let rect = img.extent.integral
    guard let cg = ci.createCGImage(img, from: rect, format: .RGBA8, colorSpace: colorSpace) else { return nil }
    return UIImage(cgImage: cg)
}

enum PhotoResolution: String, CaseIterable, Identifiable {
    case p1080 = "1080p", k2 = "2K", k4 = "4K", k8 = "8K"
    var id: String { rawValue }
    var shortSide: Int {
        switch self {
        case .p1080: return 1080
        case .k2: return 1440
        case .k4: return 2160
        case .k8: return 4320
        }
    }
}

enum PhotoJob {
    /// Size of the finished photo. Never smaller than the original.
    static func targetSize(width w: Int, height h: Int, resolution: PhotoResolution) -> (Int, Int) {
        let ratio = Double(resolution.shortSide) / Double(min(w, h))
        if ratio <= 1 { return (w, h) }
        return (Int((Double(w) * ratio).rounded()), Int((Double(h) * ratio).rounded()))
    }

    /// Apple's ×2 or ×4 step for this photo (nil when no upscaling is needed).
    static func appleScale(width w: Int, height h: Int, target: (Int, Int)) -> Int? {
        let ratio = Double(target.1) / Double(h)
        guard ratio > 1.001 else { return nil }
        let scales = PhotoUpscaler.supportedScales
        let fits = scales.filter { w * h * $0 * $0 <= 160_000_000 }
        return fits.first(where: { Double($0) >= ratio - 0.001 }) ?? fits.last
    }

    /// Upscales a photo file and saves the result as PNG in the output folder.
    static func run(url: URL, name: String, resolution: PhotoResolution, ci: CIContext,
                    onProgress: @escaping (Double) -> Void) async throws -> (URL, (Int, Int), UIImage?) {
        let photo = try LoadedPhoto.load(url, ci: ci)
        let target = targetSize(width: photo.width, height: photo.height, resolution: resolution)
        var image = photo.image
        if let s = appleScale(width: photo.width, height: photo.height, target: target) {
            image = try await PhotoUpscaler(scale: s, ci: ci).upscale(photo.image, onProgress: onProgress)
        }
        let (tw, th) = target
        if Int(image.extent.width) != tw || Int(image.extent.height) != th {
            let scale = Double(th) / image.extent.height
            let aspect = (Double(tw) / image.extent.width) / scale
            image = image.applyingFilter("CILanczosScaleTransform",
                                         parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: aspect])
                .clampedToExtent()
                .cropped(to: CGRect(x: 0, y: 0, width: tw, height: th))
        }
        let out = OutputFolder.newURL(base: "\(name) \(resolution.rawValue)", ext: "png")
        guard let png = ci.pngRepresentation(of: image, format: .RGBA8, colorSpace: photo.colorSpace) else {
            throw FrameBoostError.message("Couldn't save the upscaled photo.")
        }
        try png.write(to: out)
        onProgress(1)
        return (out, target, makeUIImage(image, ci: ci, colorSpace: photo.colorSpace, maxSide: 2000))
    }
}
