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
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        q.name = "com.mindgrind.freshcam.motion"
        return q
    }()
    private var previousLuma: [Float]?
    private var lastAnalyzeTime: CFTimeInterval = 0
    private var lastMotion: MotionEstimate = .steady
    private var lastScene: SceneMetrics = SceneAnalyzer.analyzeLuma(luma: [], width: 0, height: 0)
    private var lastFaceBoxes: [FinalCamCore.NormalizedRect] = []
    private var lastSubjectMask: [Float]? = nil
    private var lastAIHDR: AIHDRDecision = SceneAnalyzer.planAIHDR(luma: [], width: 0, height: 0)
    private var lastHistogram: [Float] = [Float](repeating: 0, count: 64)
    private var lastZebraImage: CGImage? = nil
    private var lastPeakingImage: CGImage? = nil
    private var wantZebras: Bool = false
    private var wantFocusPeaking: Bool = false
    private var lastRollDegrees: Double = 0.0
    private var lastIconRotationDegrees: Double = 0.0
    private var frameCounter: Int = 0
    private var gyroSamples: [Double] = []
    private let maxGyroSamples = 8

    private var lastFrameW: Int = 128
    private var lastFrameH: Int = 96
    private let baseLongSide = 128

    public init() {}

    public func startGyro() {
        guard motionManager.isGyroAvailable, !motionManager.isGyroActive else { return }
        motionManager.gyroUpdateInterval = 1.0 / 30.0
        motionManager.startGyroUpdates(to: motionQueue) { [weak self] data, _ in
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
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
    }

    public func startLevelUpdates() {
        guard motionManager.isDeviceMotionAvailable, !motionManager.isDeviceMotionActive else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 20.0
        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] dm, _ in
            guard let self, let g = dm?.gravity else { return }
            // Roll relative to portrait upright (`g.y = -1`, `g.x = 0`).
            let rawAngle = atan2(g.x, -g.y) * 180.0 / .pi
            // Map to nearest cardinal icon rotation for landscape shooting while UI stays portrait.
            let iconDeg: Double
            if abs(g.x) > 0.72 && abs(g.y) < 0.55 {
                iconDeg = g.x > 0 ? -90.0 : 90.0
            } else if g.y > 0.75 {
                iconDeg = 180.0
            } else {
                iconDeg = 0.0
            }
            // Horizon roll deviation relative to nearest 90° axis.
            let modAngle = (rawAngle + 45.0).truncatingRemainder(dividingBy: 90.0)
            let centered = modAngle < 0 ? (modAngle + 90.0 - 45.0) : (modAngle - 45.0)
            self.lock.lock()
            self.lastRollDegrees = centered
            self.lastIconRotationDegrees = iconDeg
            self.lock.unlock()
        }
    }

    public func setViewfinderOverlayFlags(zebras: Bool, focusPeaking: Bool) {
        lock.lock()
        wantZebras = zebras
        wantFocusPeaking = focusPeaking
        if !zebras { lastZebraImage = nil }
        if !focusPeaking { lastPeakingImage = nil }
        lock.unlock()
    }

    public var aidSnapshot: (histogram: [Float], zebraImage: CGImage?, peakingImage: CGImage?, rollDegrees: Double, iconRotationDegrees: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (lastHistogram, lastZebraImage, lastPeakingImage, lastRollDegrees, lastIconRotationDegrees)
    }

    public var currentSnapshot: (motion: MotionEstimate, scene: SceneMetrics, faces: [FinalCamCore.NormalizedRect], aiHDR: AIHDRDecision) {
        lock.lock()
        defer { lock.unlock() }
        return (lastMotion, lastScene, lastFaceBoxes, lastAIHDR)
    }

    /// Clears temporal motion/face state after lens or camera switches (FC-BUG-0072).
    public func reset() {
        lock.lock()
        previousLuma = nil
        lastFaceBoxes = []
        lastSubjectMask = nil
        lastMotion = .steady
        lock.unlock()
    }

    public func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = CFAbsoluteTimeGetCurrent()
        let dt = now - lastAnalyzeTime
        guard dt >= 0.12 else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAnalyzeTime = now
        frameCounter += 1

        let srcW = CVPixelBufferGetWidth(pb)
        let srcH = CVPixelBufferGetHeight(pb)
        let outW = srcH > srcW ? 96 : baseLongSide
        let outH = srcH > srcW ? baseLongSide : 96
        guard let luma = extractDownsampledLuma(from: pb, outW: outW, outH: outH) else { return }

        // Compute compact 64-bin live histogram & optional zebra / focus peaking masks cleanly from `luma`.
        var hist = [Float](repeating: 0, count: 64)
        for v in luma {
            let b = min(63, max(0, Int((v * 63.0).rounded())))
            hist[b] += 1.0
        }
        lock.lock()
        let buildZ = wantZebras
        let buildP = wantFocusPeaking
        var faceBoxes = lastFaceBoxes
        var fgMask = lastSubjectMask
        lock.unlock()
        let zebraCG: CGImage? = buildZ ? Self.makeZebraMask(luma: luma, width: outW, height: outH, threshold: 0.965) : nil
        let peakCG: CGImage? = buildP ? Self.makeFocusPeakingMask(luma: luma, width: outW, height: outH) : nil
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
            if faceBoxes.isEmpty && frameCounter % 6 == 0 {
                let fgReq = VNGenerateForegroundInstanceMaskRequest()
                if (try? handler.perform([fgReq])) != nil,
                   let obs = fgReq.results?.first,
                   !obs.allInstances.isEmpty,
                   let scaled = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) {
                    fgMask = extractFloatMask(from: scaled, outW: outW, outH: outH)
                } else {
                    fgMask = nil
                }
            }
        }

        let scene = SceneAnalyzer.analyzeLuma(luma: luma, width: outW, height: outH, faceBoxes: faceBoxes)
        let aiHDR = SceneAnalyzer.planAIHDR(luma: luma, width: outW, height: outH, faceBoxes: faceBoxes, foregroundMask: fgMask)
        var motion = MotionEstimate.steady
        if let prev = previousLuma, lastFrameW == outW, lastFrameH == outH {
            let optical = MotionMeterMath.estimateMotion(previous: prev, current: luma, width: outW, height: outH)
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
        lastFrameW = outW
        lastFrameH = outH
        lastMotion = motion
        lastScene = scene
        lastFaceBoxes = faceBoxes
        lastSubjectMask = fgMask
        lastAIHDR = aiHDR
        lastHistogram = hist
        if buildZ { lastZebraImage = zebraCG }
        if buildP { lastPeakingImage = peakCG }
        lock.unlock()
    }

    private static func makeZebraMask(luma: [Float], width: Int, height: Int, threshold: Float) -> CGImage? {
        guard width > 0, height > 0, luma.count >= width * height else { return nil }
        var px = [UInt8](repeating: 0, count: width * height * 4)
        var any = false
        let pxW = width, pxH = height
        for y in 0..<pxH {
            for x in 0..<pxW {
                if luma[y * pxW + x] >= threshold && ((x + y) % 4 < 2) {
                    let d = (y * pxW + x) * 4
                    // Premultiplied sRGB (alpha 175/255 ≈ 0.686) avoids per-frame CPU premultiply (FC-BUG-0102).
                    px[d] = 175; px[d + 1] = 33; px[d + 2] = 33; px[d + 3] = 175
                    any = true
                }
            }
        }
        guard any, let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private static func makeFocusPeakingMask(luma: [Float], width: Int, height: Int) -> CGImage? {
        guard width >= 3, height >= 3, luma.count >= width * height else { return nil }
        var px = [UInt8](repeating: 0, count: width * height * 4)
        var any = false
        for y in 1..<(height - 1) {
            let ym = (y - 1) * width, y0 = y * width, yp = (y + 1) * width
            for x in 1..<(width - 1) {
                let gx = -luma[ym + x - 1] + luma[ym + x + 1] - 2 * luma[y0 + x - 1] + 2 * luma[y0 + x + 1] - luma[yp + x - 1] + luma[yp + x + 1]
                let gy = -luma[ym + x - 1] - 2 * luma[ym + x] - luma[ym + x + 1] + luma[yp + x - 1] + 2 * luma[yp + x] + luma[yp + x + 1]
                let mag = sqrt(gx * gx + gy * gy)
                if mag > 0.55 {
                    let d = (y0 + x) * 4
                    let alpha = min(230, max(110, Int((mag * 190.0).rounded())))
                    px[d] = UInt8((52 * alpha) / 255)
                    px[d + 1] = UInt8(alpha)
                    px[d + 2] = UInt8((96 * alpha) / 255)
                    px[d + 3] = UInt8(alpha)
                    any = true
                }
            }
        }
        guard any, let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private func extractFloatMask(from pb: CVPixelBuffer, outW: Int, outH: Int) -> [Float]? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let srcW = CVPixelBufferGetWidth(pb)
        let srcH = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        var out = [Float](repeating: 0, count: outW * outH)
        if fmt == kCVPixelFormatType_OneComponent32Float {
            let ptr = base.assumingMemoryBound(to: Float.self)
            let fStride = stride / MemoryLayout<Float>.stride
            for y in 0..<outH {
                let sy = (y * srcH) / outH
                for x in 0..<outW {
                    let sx = (x * srcW) / outW
                    out[y * outW + x] = ptr[sy * fStride + sx]
                }
            }
            return out
        } else if fmt == kCVPixelFormatType_OneComponent8 {
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<outH {
                let sy = (y * srcH) / outH
                for x in 0..<outW {
                    let sx = (x * srcW) / outW
                    out[y * outW + x] = Float(ptr[sy * stride + sx]) / 255.0
                }
            }
            return out
        }
        return nil
    }

    private func extractDownsampledLuma(from pb: CVPixelBuffer, outW: Int, outH: Int) -> [Float]? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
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
