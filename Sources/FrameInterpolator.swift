import CoreImage
import CoreML
import CoreVideo
import Foundation

enum FrameBoostError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

/// Makes IOSurface-backed BGRA pixel buffers of one size.
final class BufferPool {
    let width: Int
    let height: Int
    private let pool: CVPixelBufferPool

    init(width: Int, height: Int, format: OSType = kCVPixelFormatType_32BGRA, extra: [String: Any] = [:]) throws {
        self.width = width
        self.height = height
        var attrs: [String: Any] = extra
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = attrs[kCVPixelBufferPixelFormatTypeKey as String] ?? format
        attrs[kCVPixelBufferWidthKey as String] = width
        attrs[kCVPixelBufferHeightKey as String] = height
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = attrs[kCVPixelBufferIOSurfacePropertiesKey as String] ?? [String: Any]()
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        var p: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &p)
        guard status == kCVReturnSuccess, let p else {
            throw FrameBoostError.message("Couldn't make a \(width)×\(height) frame buffer (error \(status)).")
        }
        pool = p
    }

    /// Never keeps more than 8 buffers around, so memory can't keep growing.
    func make() throws -> CVPixelBuffer {
        var b: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: 8] as CFDictionary
        var status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &b)
        if status == kCVReturnWouldExceedAllocationThreshold {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
            status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &b)
        }
        guard status == kCVReturnSuccess, let b else {
            throw FrameBoostError.message("Ran out of frame buffers (error \(status)).")
        }
        return b
    }
}

/// RIFE 4.26 (half precision) running through Core ML.
final class FrameInterpolator {
    let width: Int
    let height: Int
    let paddedWidth: Int
    let paddedHeight: Int

    private let model: MLModel
    private let ci: CIContext
    private let padPool: BufferPool
    private let outPool: BufferPool
    private let timestep: MLMultiArray

    init(width: Int, height: Int, ci: CIContext) throws {
        self.width = width
        self.height = height
        paddedWidth = ((width + 63) / 64) * 64
        paddedHeight = ((height + 63) / 64) * 64
        self.ci = ci
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        model = try MLModel(contentsOf: try FrameInterpolator.modelURL(), configuration: config)
        padPool = try BufferPool(width: paddedWidth, height: paddedHeight)
        outPool = try BufferPool(width: width, height: height)
        timestep = try MLMultiArray(shape: [1], dataType: .float16)
    }

    static func modelURL() throws -> URL {
        if let compiled = Bundle.main.url(forResource: "RIFE", withExtension: "mlmodelc") {
            return compiled
        }
        guard let package = Bundle.main.url(forResource: "RIFE", withExtension: "mlpackage") else {
            throw FrameBoostError.message("The RIFE model is missing from the app.")
        }
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RIFE.mlmodelc")
        if FileManager.default.fileExists(atPath: cache.path) { return cache }
        let compiled = try MLModel.compileModel(at: package)
        try? FileManager.default.removeItem(at: cache)
        try FileManager.default.copyItem(at: compiled, to: cache)
        return cache
    }

    /// Pads a frame to a multiple of 64 (edge pixels repeated), as the model needs.
    func pad(_ frame: CVPixelBuffer) throws -> CVPixelBuffer {
        let image = CIImage(cvPixelBuffer: frame)
            .clampedToExtent()
            .cropped(to: CGRect(x: 0, y: 0, width: paddedWidth, height: paddedHeight))
        let out = try padPool.make()
        ci.render(image, to: out)
        return out
    }

    /// Makes the frame at time `t` (0…1) between two padded frames.
    func interpolate(_ a: CVPixelBuffer, _ b: CVPixelBuffer, t: Float) throws -> CVPixelBuffer {
        timestep[0] = NSNumber(value: t)
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "img0": MLFeatureValue(pixelBuffer: a),
            "img1": MLFeatureValue(pixelBuffer: b),
            "timestep": MLFeatureValue(multiArray: timestep),
        ])
        let result = try model.prediction(from: input)
        guard let output = result.featureValue(for: "output")?.imageBufferValue else {
            throw FrameBoostError.message("The RIFE model gave no picture.")
        }
        let image = CIImage(cvPixelBuffer: output)
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let out = try outPool.make()
        ci.render(image, to: out)
        return out
    }
}

/// Spots scene cuts, where blending two frames would make a ghosted mess.
final class SceneCutDetector {
    private let ci: CIContext
    private var pixel = [UInt8](repeating: 0, count: 4)

    init(ci: CIContext) { self.ci = ci }

    /// Average colour difference between two frames, 0…1.
    func difference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        let ia = CIImage(cvPixelBuffer: a)
        let ib = CIImage(cvPixelBuffer: b)
        let small = 64.0 / max(ia.extent.width, 1)
        let sa = ia.transformed(by: CGAffineTransform(scaleX: small, y: small))
        let sb = ib.transformed(by: CGAffineTransform(scaleX: small, y: small))
        guard let diff = CIFilter(name: "CIDifferenceBlendMode",
                                  parameters: [kCIInputImageKey: sa, kCIInputBackgroundImageKey: sb])?.outputImage,
              let avg = CIFilter(name: "CIAreaAverage",
                                 parameters: [kCIInputImageKey: diff,
                                              kCIInputExtentKey: CIVector(cgRect: sa.extent)])?.outputImage
        else { return 0 }
        ci.render(avg, toBitmap: &pixel, rowBytes: 4,
                  bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                  format: .RGBA8, colorSpace: nil)
        return (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / (3 * 255)
    }
}
