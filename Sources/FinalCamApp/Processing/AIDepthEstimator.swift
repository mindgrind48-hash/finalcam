import CoreImage
import CoreML
import Foundation
import Vision

/// On-device neural monocular depth fallback using Apple's Core ML port of Depth Anything V2 Small
/// (`DepthAnythingV2SmallF16.mlpackage`, Apache-2.0) whenever Apple hardware depth (`AVDepthData`)
/// is absent (e.g., ProRAW, Bayer RAW, Zero, single rear physical lenses in HDR+/Night/Pro).
final class AIDepthEstimator: @unchecked Sendable {
    static let shared = AIDepthEstimator()
    typealias Depth = (values: [Float], width: Int, height: Int)
    private let lock = NSLock()
    private var cache: [String: Depth] = [:]
    private var model: VNCoreMLModel?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private func loadModel() -> VNCoreMLModel? {
        if let model { return model }
        let name = "DepthAnythingV2SmallF16"
        var url = Bundle.main.url(forResource: name, withExtension: "mlmodelc")
        if url == nil {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            let cachedCompiled = caches?.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
            if let cc = cachedCompiled, FileManager.default.fileExists(atPath: cc.path) {
                url = cc
            } else if let pkg = Bundle.main.url(forResource: name, withExtension: "mlpackage"),
                      let compiledTmp = try? MLModel.compileModel(at: pkg) {
                if let cc = cachedCompiled {
                    try? FileManager.default.removeItem(at: cc)
                    if (try? FileManager.default.copyItem(at: compiledTmp, to: cc)) != nil {
                        url = cc
                    } else {
                        url = compiledTmp
                    }
                } else {
                    url = compiledTmp
                }
            }
        }
        guard let url, let ml = try? MLModel(contentsOf: url) else { return nil }
        model = try? VNCoreMLModel(for: ml)
        return model
    }

    func depth(for image: CGImage, key: String) -> Depth? {
        lock.lock(); defer { lock.unlock() }
        // Key by asset path + rounded aspect ratio so preview/zoom/export reuse 1 Core ML run while crops invalidate cleanly (Build #31).
        let aspectBucket = Int((Double(image.width) / Double(max(1, image.height)) * 100.0).rounded())
        let cacheKey = "\(key)_\(aspectBucket)"
        if let hit = cache[cacheKey] { return hit }
        guard let model = loadModel() else { return nil }
        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil,
              let buffer = (request.results?.first as? VNPixelBufferObservation)?.pixelBuffer
        else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w * h >= 100 else { return nil }

        // Read CVPixelBuffer directly in top-down order (avoids CIContext bottom-up vertical flip!).
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        var raw = [Float](repeating: 0, count: w * h)
        if fmt == kCVPixelFormatType_OneComponent16Half {
            let halfStride = bytesPerRow / MemoryLayout<Float16>.stride
            let ptr = base.assumingMemoryBound(to: Float16.self)
            for y in 0..<h {
                let rowOff = y * halfStride
                let dstOff = y * w
                for x in 0..<w {
                    let v = Float(ptr[rowOff + x])
                    raw[dstOff + x] = v.isFinite ? v : 0
                }
            }
        } else if fmt == kCVPixelFormatType_OneComponent32Float {
            let floatStride = bytesPerRow / MemoryLayout<Float>.stride
            let ptr = base.assumingMemoryBound(to: Float.self)
            for y in 0..<h {
                let rowOff = y * floatStride
                let dstOff = y * w
                for x in 0..<w {
                    let v = ptr[rowOff + x]
                    raw[dstOff + x] = v.isFinite ? v : 0
                }
            }
        } else {
            // Rare fallback for non-standard pixel buffer formats (still flipped top-down via row copy).
            let ci = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
            var bottomUp = [Float](repeating: 0, count: w * h)
            bottomUp.withUnsafeMutableBytes { p in
                ciContext.render(ci, toBitmap: p.baseAddress!, rowBytes: w * 4,
                                 bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                 format: .Rf, colorSpace: nil)
            }
            for y in 0..<h {
                let srcRow = (h - 1 - y) * w
                let dstRow = y * w
                for x in 0..<w {
                    let v = bottomUp[srcRow + x]
                    raw[dstRow + x] = v.isFinite ? v : 0
                }
            }
        }
        let s = raw.sorted()
        let lo = s[s.count / 50], hi = s[s.count - 1 - s.count / 50]
        guard hi > lo else { return nil }
        // Model gives relative inverse depth (bigger = nearer). Map to calibrated pseudo-metres
        // (1.0 m near subject to 8.0 m far background) matching Apple stereo depth CoC strength (Build #31).
        let values = raw.map { v -> Float in
            let t = min(1, max(0, (v - lo) / (hi - lo)))
            return 1 / (0.125 + t * 0.875)
        }
        let result: Depth = (values, w, h)
        cache = [cacheKey: result]
        return result
    }
}
