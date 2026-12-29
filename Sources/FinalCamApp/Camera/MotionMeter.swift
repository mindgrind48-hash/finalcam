import AVFoundation
import CoreVideo
import FinalCamCore
import Foundation
import Vision

/// Consumes live viewfinder video buffers at a throttled cadence to measure:
/// - Handshake & subject motion (`MotionMeterMath`)
/// - Scene histogram, clipping risk & backlit portrait detection (`SceneAnalyzer`)
/// Runs completely off the main thread without slowing the preview UI.
public final class MotionMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var previousLuma: [Float]?
    private var lastAnalyzeTime: CFTimeInterval = 0
    private var lastMotion: MotionEstimate = .steady
    private var lastScene: SceneMetrics = SceneAnalyzer.analyzeLuma(luma: [], width: 0, height: 0)
    private var lastFaceBoxes: [NormalizedRect] = []
    private var frameCounter: Int = 0

    private let targetW = 128
    private let targetH = 96

    public init() {}

    public var currentSnapshot: (motion: MotionEstimate, scene: SceneMetrics, faces: [NormalizedRect]) {
        lock.lock()
        defer { lock.unlock() }
        return (lastMotion, lastScene, lastFaceBoxes)
    }

    public func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastAnalyzeTime >= 0.12 else { return } // ~8 Hz lightweight analysis
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAnalyzeTime = now
        frameCounter += 1

        guard let luma = extractDownsampledLuma(from: pb, outW: targetW, outH: targetH) else { return }

        var faceBoxes = lastFaceBoxes
        // Detect face boxes every 3rd analysis tick to minimize ANE/CPU overhead.
        if frameCounter % 3 == 0 {
            let req = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .right, options: [:])
            if (try? handler.perform([req])) != nil {
                faceBoxes = (req.results ?? []).map { obs in
                    let bb = obs.boundingBox
                    return NormalizedRect(x: bb.origin.x, y: 1.0 - bb.origin.y - bb.height, width: bb.width, height: bb.height)
                }
            }
        }

        let scene = SceneAnalyzer.analyzeLuma(luma: luma, width: targetW, height: targetH, faceBoxes: faceBoxes)
        var motion = MotionEstimate.steady
        if let prev = previousLuma {
            motion = MotionMeterMath.estimateMotion(previous: prev, current: luma, width: targetW, height: targetH)
        }

        lock.lock()
        previousLuma = luma
        lastMotion = motion
        lastScene = scene
        lastFaceBoxes = faceBoxes
        lock.unlock()
    }

    private func extractDownsampledLuma(from pb: CVPixelBuffer, outW: Int, outH: Int) -> [Float]? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let format = CVPixelBufferGetPixelFormatType(pb)
        let isBiPlanar = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

        if isBiPlanar, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let srcW = CVPixelBufferGetWidthOfPlane(pb, 0)
            let srcH = CVPixelBufferGetHeightOfPlane(pb, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var out = [Float](repeating: 0, count: outW * outH)
            for y in 0..<outH {
                let sy = (y * srcH) / outH
                let row = sy * stride
                for x in 0..<outW {
                    let sx = (x * srcW) / outW
                    out[y * outW + x] = Float(ptr[row + sx]) / 255.0
                }
            }
            return out
        }
        return nil
    }
}
