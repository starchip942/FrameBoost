import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Upscales frames with Apple's machine-learning super resolution (iPadOS 26),
/// then resizes to the exact size with Lanczos. Falls back to Lanczos only.
final class Upscaler {
    enum Engine: Equatable {
        case none
        case apple(scale: Int)
        case resize
    }

    let sourceWidth: Int
    let sourceHeight: Int
    let outputWidth: Int
    let outputHeight: Int
    let engine: Engine

    private let ci: CIContext
    private let outPool: BufferPool
    private var processor: VTFrameProcessor?
    private var srcPool: BufferPool?
    private var dstPool: BufferPool?
    private var transfer: VTPixelTransferSession?
    private var previousSource: VTFrameProcessorFrame?
    private var previousOutput: VTFrameProcessorFrame?

    /// Picks Apple's super resolution setting for this job, if the iPad supports it.
    static func appleConfiguration(sourceWidth w: Int, sourceHeight h: Int,
                                   outputWidth ow: Int, outputHeight oh: Int) -> VTSuperResolutionScalerConfiguration? {
        guard VTSuperResolutionScalerConfiguration.isSupported else { return nil }
        let need = max(Double(ow) / Double(w), Double(oh) / Double(h))
        guard need > 1.05 else { return nil }
        let factors = VTSuperResolutionScalerConfiguration.supportedScaleFactors.sorted()
        let bigEnough = factors.filter { Double($0) >= need - 0.02 }
        let tooSmall = factors.filter { Double($0) < need - 0.02 }.reversed()
        for f in bigEnough + tooSmall {
            if let c = VTSuperResolutionScalerConfiguration(
                frameWidth: w, frameHeight: h, scaleFactor: f,
                inputType: .video, usePrecomputedFlow: false,
                qualityPrioritization: .normal,
                revision: VTSuperResolutionScalerConfiguration.defaultRevision) {
                return c
            }
        }
        return nil
    }

    init(sourceWidth: Int, sourceHeight: Int, outputWidth: Int, outputHeight: Int,
         ci: CIContext, useApple: Bool) throws {
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.ci = ci
        outPool = try BufferPool(width: outputWidth, height: outputHeight)

        if sourceWidth == outputWidth && sourceHeight == outputHeight {
            engine = .none
            return
        }
        if useApple,
           let config = Upscaler.appleConfiguration(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                                    outputWidth: outputWidth, outputHeight: outputHeight),
           config.configurationModelStatus == .ready {
            let p = VTFrameProcessor()
            do {
                try p.startSession(configuration: config)
                let s = config.scaleFactor
                srcPool = try BufferPool(width: sourceWidth, height: sourceHeight,
                                         extra: config.sourcePixelBufferAttributes as [String: Any])
                dstPool = try BufferPool(width: sourceWidth * s, height: sourceHeight * s,
                                         extra: config.destinationPixelBufferAttributes as [String: Any])
                var session: VTPixelTransferSession?
                VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
                transfer = session
                processor = p
                engine = .apple(scale: s)
                return
            } catch {
                p.endSession()
            }
        }
        engine = .resize
    }

    deinit { processor?.endSession() }

    func upscale(_ frame: CVPixelBuffer, time: CMTime) throws -> CVPixelBuffer {
        switch engine {
        case .none:
            return frame
        case .resize:
            return try resize(CIImage(cvPixelBuffer: frame))
        case .apple:
            guard let processor, let srcPool, let dstPool, let transfer else { return try resize(CIImage(cvPixelBuffer: frame)) }
            let src = try srcPool.make()
            tagRec709(src)
            let status = VTPixelTransferSessionTransferImage(transfer, from: frame, to: src)
            guard status == noErr else { throw FrameBoostError.message("Couldn't prepare a frame for upscaling (\(status)).") }
            let dst = try dstPool.make()
            guard let srcFrame = VTFrameProcessorFrame(buffer: src, presentationTimeStamp: time),
                  let dstFrame = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: time),
                  let params = VTSuperResolutionScalerParameters(
                    sourceFrame: srcFrame,
                    previousFrame: previousSource,
                    previousOutputFrame: previousOutput,
                    opticalFlow: nil,
                    submissionMode: previousSource == nil ? .random : .sequential,
                    destinationFrame: dstFrame)
            else { throw FrameBoostError.message("Couldn't set up the upscaler for this frame.") }

            try runProcessor(processor, params)
            previousSource = srcFrame
            previousOutput = dstFrame
            return try resize(CIImage(cvPixelBuffer: dst))
        }
    }

    /// High-quality resize (Lanczos) to the exact output size.
    private func resize(_ image: CIImage) throws -> CVPixelBuffer {
        let w = image.extent.width, h = image.extent.height
        var out = image
        if Int(w) != outputWidth || Int(h) != outputHeight {
            let scale = Double(outputHeight) / Double(h)
            let aspect = (Double(outputWidth) / Double(w)) / scale
            let filter = CIFilter(name: "CILanczosScaleTransform")!
            filter.setValue(image, forKey: kCIInputImageKey)
            filter.setValue(scale, forKey: kCIInputScaleKey)
            filter.setValue(aspect, forKey: kCIInputAspectRatioKey)
            out = (filter.outputImage ?? image)
                .clampedToExtent()
                .cropped(to: CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight))
        }
        let buffer = try outPool.make()
        ci.render(out, to: buffer)
        return buffer
    }
}

/// Runs one frame through Apple's processor and waits for it (used on the frame thread).
func runProcessor(_ processor: VTFrameProcessor, _ params: VTFrameProcessorParameters) throws {
    let done = DispatchSemaphore(value: 0)
    var failure: Error?
    processor.process(parameters: params) { _, error in
        failure = error
        done.signal()
    }
    done.wait()
    if let failure { throw failure }
}
