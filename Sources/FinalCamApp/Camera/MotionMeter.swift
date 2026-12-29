import AVFoundation
import CoreMotion
import CoreVideo
import FinalCamCore
import Foundation
import Vision

/// Consumes live viewfinder video buffers AND `CMMotionManager` gyroscope angular velocity
/// at a throttled cadence to accurately separate handheld camera shake from moving subjects.
public final class MotionMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let motionManager = CMMotionManager()
    private var previousLuma: [Float]?
    private var lastAnalyzeTime: CFTimeInterval = 0
    private var lastMotion: MotionEstimate = .steady
    private var lastScene: SceneMetrics = SceneAnalyzer.analyzeLuma(luma: [], width: 0, height: 0)
    private var lastFaceBoxes: [FinalCamCore.NormalizedRect] = []
    private var frameCounter: Int = 0
    private var gyroSamples: [Double] = []
    private let maxGyroSamples = 8

    private let targetW = 128
    private let targetH = 96

    public init() {}

    public func startGyro() {
        guard motionManager.isGyroAvailable, !motionManager.isGyroActive else { return }
        motionManager.gyroUpdateInterval = 1.0 / 30.0
        motionManager.startGyroUpdates(to: OperationQueue()) { [weak self] data, _ in
            guard let self, let r = data?.rotationRate else { return }
            let mag = sqrt(r.x * r.x + r.y * r.y + r.z * r.z)
            self.lock.lock()
            self.gyroSamples.append(mag)
            if self.gyroSamples.count > self.maxGyroSamples {
                self.gyroSamples.removeFirst(self.gyroSamples.count - self.maxGyroSamples)
            }
            self.lock.unlock()
        }
    }

    public func stopGyro() {
        if motionManager.isGyroActive {
            motionManager.stopGyroUpdates()
        }
    }

    public var currentSnapshot: (motion: MotionEstimate, scene: SceneMetrics, faces: [FinalCamCore.NormalizedRect]) {
        lock.lock()
        defer { lock.unlock() }
        return (lastMotion, lastScene, lastFaceBoxes)
    }

    public func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = CFAbsoluteTimeGetCurrent()
        let dt = now - lastAnalyzeTime
        guard dt >= 0.12 else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAnalyzeTime = now
        frameCounter += 1

        guard let luma = extractDownsampledLuma(from: pb, outW: targetW, outH: targetH) else { return }

        var faceBoxes = lastFaceBoxes
        if frameCounter % 3 == 0 {
            let req = VNDetectFaceRectanglesRequest()
            // videoDataOutput connection now applies videoRotationAngle, so buffers arrive upright (.up).
            let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
            if (try? handler.perform([req])) != nil {
                faceBoxes = (req.results ?? []).map { obs in
                    let bb = obs.boundingBox
                    return FinalCamCore.NormalizedRect(x: bb.origin.x, y: 1.0 - bb.origin.y - bb.height, width: bb.width, height: bb.height)
                }
            }
        }

        let scene = SceneAnalyzer.analyzeLuma(luma: luma, width: targetW, height: targetH, faceBoxes: faceBoxes)
        var motion = MotionEstimate.steady
        if let prev = previousLuma {
            let optical = MotionMeterMath.estimateMotion(previous: prev, current: luma, width: targetW, height: targetH)
            // Fuse rolling 8-sample RMS gyroscope angular velocity (rad/s) with optical flow
            // so normal handheld breathing/wobble (~0.02–0.06 rad/s) is NEVER misclassified as TRIPOD!
            lock.lock()
            let samples = gyroSamples
            lock.unlock()
            let rmsGyro: Double = samples.isEmpty
                ? 0.03
                : sqrt(samples.reduce(0.0) { $0 + $1 * $1 } / Double(samples.count))
            let gyroShiftPX = rmsGyro * min(0.18, max(0.03, dt)) * 122.0
            let fusedGlobal = max(optical.globalHandshakePX, gyroShiftPX)
            let cls: MotionClass
            if rmsGyro < 0.008 && optical.globalHandshakePX < 0.20 && optical.localSubjectMotionPX < 0.50 {
                cls = .staticTripod
            } else if rmsGyro < 0.08 && optical.globalHandshakePX <= 1.6 && optical.localSubjectMotionPX <= 1.6 {
                cls = .handheldSteady
            } else if rmsGyro > 0.35 || optical.localSubjectMotionPX > 3.2 || optical.globalHandshakePX > 3.2 {
                cls = .fastAction
            } else {
                cls = .movingSubject
            }
            motion = MotionEstimate(
                globalHandshakePX: fusedGlobal,
                localSubjectMotionPX: optical.localSubjectMotionPX,
                classification: cls
            )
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
