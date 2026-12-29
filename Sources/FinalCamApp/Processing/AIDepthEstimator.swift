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
        if let hit = cache[key] { return hit }
        guard let model = loadModel() else { return nil }
        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil,
              let buffer = (request.results?.first as? VNPixelBufferObservation)?.pixelBuffer
        else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w * h >= 100 else { return nil }
        var raw = [Float](repeating: 0, count: w * h)
        let ci = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        raw.withUnsafeMutableBytes { p in
            ciContext.render(ci, toBitmap: p.baseAddress!, rowBytes: w * 4,
                             bounds: CGRect(x: 0, y: 0, width: w, height: h),
                             format: .Rf, colorSpace: nil)
        }
        let s = raw.sorted()
        let lo = s[s.count / 50], hi = s[s.count - 1 - s.count / 50]
        guard hi > lo else { return nil }
        // Model gives relative inverse depth (bigger = nearer). Map to pseudo-metres.
        let values = raw.map { v -> Float in
            let t = min(1, max(0, (v - lo) / (hi - lo)))
            return 1 / (0.15 + t * 1.35)
        }
        let result: Depth = (values, w, h)
        cache = [key: result]
        return result
    }
}
