import AVFoundation
import CoreImage
import Foundation
import UIKit

struct VideoInfo {
    let url: URL
    let width: Int
    let height: Int
    let fps: Double
    let duration: Double
    let hasAudio: Bool

    static func load(_ url: URL) async throws -> VideoInfo {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw FrameBoostError.message("This file has no video in it.")
        }
        let (size, nominal, minDuration) = try await track.load(.naturalSize, .nominalFrameRate, .minFrameDuration)
        let duration = try await asset.load(.duration).seconds
        var fps = Double(nominal)
        if fps <= 0, minDuration.seconds > 0 { fps = 1 / minDuration.seconds }
        if fps <= 0 { fps = 30 }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        return VideoInfo(url: url, width: Int(size.width.rounded()), height: Int(size.height.rounded()),
                         fps: fps, duration: duration.isFinite ? duration : 0, hasAudio: !audio.isEmpty)
    }
}

enum ResolutionChoice: String, CaseIterable, Identifiable {
    case original = "Original", p1080 = "1080p", k2 = "2K", k4 = "4K"
    var id: String { rawValue }
    var shortSide: Int? {
        switch self {
        case .original: return nil
        case .p1080: return 1080
        case .k2: return 1440
        case .k4: return 2160
        }
    }
}

enum FPSChoice: String, CaseIterable, Identifiable {
    case original = "Original", f30 = "30", f60 = "60", f120 = "120"
    var id: String { rawValue }
    var value: Double? {
        switch self {
        case .original: return nil
        case .f30: return 30
        case .f60: return 60
        case .f120: return 120
        }
    }
}

struct JobSettings {
    var resolution: ResolutionChoice
    var fps: FPSChoice

    func outputSize(for info: VideoInfo) -> (Int, Int) {
        guard let target = resolution.shortSide else { return (info.width, info.height) }
        let short = Double(min(info.width, info.height))
        let ratio = Double(target) / short
        if ratio <= 1 { return (info.width, info.height) }   // never shrinks: already this big
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        return (even(Double(info.width) * ratio), even(Double(info.height) * ratio))
    }

    func outputFPS(for info: VideoInfo) -> Double { fps.value ?? info.fps }
}

struct JobProgress {
    var done: Int
    var total: Int
    var elapsed: Double
    var preview: UIImage?
}

/// Reads the video, makes in-between frames with RIFE at the original size (cheapest and
/// just as good), then upscales every frame and writes an HEVC file with the original audio.
final class Pipeline {
    let info: VideoInfo
    let settings: JobSettings
    let output: URL
    private let ci: CIContext

    init(info: VideoInfo, settings: JobSettings, name: String) {
        self.info = info
        self.settings = settings
        let (_, h) = settings.outputSize(for: info)
        let fps = Int(settings.outputFPS(for: info).rounded())
        output = OutputFolder.newURL(base: "\(name) \(h)p\(fps)", ext: "mov")
        if let device = MTLCreateSystemDefaultDevice() {
            ci = CIContext(mtlDevice: device, options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
        } else {
            ci = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        }
    }

    func run(useAppleUpscaler: Bool, onProgress: @escaping (JobProgress) -> Void) async throws -> URL {
        let start = Date()
        let asset = AVURLAsset(url: info.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw FrameBoostError.message("This file has no video in it.")
        }
        let transform = try await track.load(.preferredTransform)
        let srcW = info.width, srcH = info.height
        let (outW, outH) = settings.outputSize(for: info)
        let outFPS = settings.outputFPS(for: info)
        let step = info.fps / outFPS
        let interpolating = abs(step - 1) > 0.001

        // Reader
        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        // Writer
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let bitrate = min(150_000_000, max(4_000_000, Int(Double(outW * outH) * outFPS * 0.1)))
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: Int(outFPS.rounded()),
            ],
        ])
        videoIn.expectsMediaDataInRealTime = false
        videoIn.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH,
        ])
        writer.add(videoIn)

        // Audio is copied over untouched
        var audioPump: AudioPump?
        if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            let formats = try await audioTrack.load(.formatDescriptions)
            let audioReader = try AVAssetReader(asset: asset)
            let audioOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            audioOut.alwaysCopiesSampleData = false
            audioReader.add(audioOut)
            let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: formats.first)
            audioIn.expectsMediaDataInRealTime = false
            if writer.canAdd(audioIn) {
                writer.add(audioIn)
                audioPump = AudioPump(reader: audioReader, output: audioOut, input: audioIn)
            }
        }

        let interpolator = interpolating ? try FrameInterpolator(width: srcW, height: srcH, ci: ci) : nil
        let cuts = SceneCutDetector(ci: ci)
        let upscaler = try Upscaler(sourceWidth: srcW, sourceHeight: srcH, outputWidth: outW, outputHeight: outH,
                                    ci: ci, useApple: useAppleUpscaler)

        guard reader.startReading() else {
            throw FrameBoostError.message(reader.error?.localizedDescription ?? "Couldn't read the video.")
        }
        guard writer.startWriting() else {
            throw FrameBoostError.message(writer.error?.localizedDescription ?? "Couldn't start the new video.")
        }
        writer.startSession(atSourceTime: .zero)
        audioPump?.start()

        // A small window of decoded frames
        var frames: [Int: CVPixelBuffer] = [:]
        var padded: [Int: CVPixelBuffer] = [:]
        var cutAfter: [Int: Bool] = [:]
        var nextToRead = 0
        func frame(_ i: Int) -> CVPixelBuffer? {
            while nextToRead <= i {
                guard let sample = videoOut.copyNextSampleBuffer() else { return nil }
                guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
                frames[nextToRead] = pb
                nextToRead += 1
            }
            return frames[i]
        }

        let total = max(1, Int((info.duration * outFPS).rounded()))
        var k = 0
        do {
            while true {
                try Task.checkCancellation()
                let pos = Double(k) * step
                var i = Int((pos + 1e-6).rounded(.down))
                var t = pos - Double(i)
                if t > 0.995 { i += 1; t = 0 }
                guard let a = frame(i) else { break }
                for old in frames.keys where old < i { frames[old] = nil; padded[old] = nil; cutAfter[old] = nil }

                var picture: CVPixelBuffer = a
                if t >= 0.005, let interpolator {
                    guard let b = frame(i + 1) else { break }
                    let isCut: Bool
                    if let known = cutAfter[i] { isCut = known } else {
                        isCut = cuts.difference(a, b) > 0.14
                        cutAfter[i] = isCut
                    }
                    if isCut {
                        picture = t < 0.5 ? a : b
                    } else {
                        try autoreleasepool {
                            if padded[i] == nil { padded[i] = try interpolator.pad(a) }
                            if padded[i + 1] == nil { padded[i + 1] = try interpolator.pad(b) }
                            picture = try interpolator.interpolate(padded[i]!, padded[i + 1]!, t: Float(t))
                        }
                    }
                }

                let time = CMTime(value: CMTimeValue(k) * 1000, timescale: CMTimeScale((outFPS * 1000).rounded()))
                let big = try await upscaler.upscale(picture, time: time)
                while !videoIn.isReadyForMoreMediaData {
                    if writer.status == .failed { throw writer.error ?? FrameBoostError.message("Writing failed.") }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                guard adaptor.append(big, withPresentationTime: time) else {
                    throw writer.error ?? FrameBoostError.message("Couldn't write frame \(k).")
                }
                k += 1

                if k % 12 == 1 || k == total {
                    let preview = makePreview(big)
                    onProgress(JobProgress(done: k, total: max(total, k), elapsed: Date().timeIntervalSince(start), preview: preview))
                }
            }
        } catch {
            reader.cancelReading()
            audioPump?.cancel()
            writer.cancelWriting()
            throw error
        }

        videoIn.markAsFinished()
        await audioPump?.waitUntilDone()
        await writer.finishWriting()
        reader.cancelReading()
        if writer.status != .completed {
            throw writer.error ?? FrameBoostError.message("Couldn't finish the video.")
        }
        onProgress(JobProgress(done: k, total: k, elapsed: Date().timeIntervalSince(start), preview: nil))
        return output
    }

    private func makePreview(_ buffer: CVPixelBuffer) -> UIImage? {
        let image = CIImage(cvPixelBuffer: buffer)
        let s = 480 / max(image.extent.width, 1)
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = ci.createCGImage(small, from: small.extent, format: .RGBA8,
                                        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Copies the audio track into the new file while the video is being made.
final class AudioPump {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let input: AVAssetWriterInput
    private let queue = DispatchQueue(label: "frameboost.audio")
    private var finished = false
    private let lock = NSLock()

    init(reader: AVAssetReader, output: AVAssetReaderTrackOutput, input: AVAssetWriterInput) {
        self.reader = reader
        self.output = output
        self.input = input
    }

    func start() {
        guard reader.startReading() else { input.markAsFinished(); setFinished(); return }
        input.requestMediaDataWhenReady(on: queue) { [self] in
            while input.isReadyForMoreMediaData {
                if let sample = output.copyNextSampleBuffer() {
                    if !input.append(sample) { finish(); return }
                } else {
                    finish(); return
                }
            }
        }
    }

    private func finish() {
        lock.lock(); let already = finished; lock.unlock()
        if already { return }
        input.markAsFinished()
        setFinished()
    }

    private func setFinished() { lock.lock(); finished = true; lock.unlock() }
    private var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }

    func cancel() { reader.cancelReading() }

    func waitUntilDone() async {
        while !isFinished { try? await Task.sleep(nanoseconds: 10_000_000) }
    }
}

/// Finished files go to On My iPad › FrameBoost in the Files app.
enum OutputFolder {
    static var url: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("FrameBoost", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func newURL(base: String, ext: String) -> URL {
        var url = url.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = self.url.appendingPathComponent("\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }
}

enum Fmt {
    static func fps(_ f: Double) -> String {
        abs(f - f.rounded()) < 0.01 ? String(Int(f.rounded())) : String(format: "%.2f", f)
    }

    static func time(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "–" }
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
    }
}
