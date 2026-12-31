import Foundation

public enum MotionClass: String, Codable, Equatable, Sendable {
    case staticTripod
    case handheldSteady
    case movingSubject
    case fastAction
}

public struct MotionEstimate: Codable, Equatable, Sendable {
    public let globalHandshakePX: Double
    public let localSubjectMotionPX: Double
    public let classification: MotionClass

    public init(globalHandshakePX: Double, localSubjectMotionPX: Double, classification: MotionClass) {
        self.globalHandshakePX = globalHandshakePX
        self.localSubjectMotionPX = localSubjectMotionPX
        self.classification = classification
    }

    public static let steady = MotionEstimate(
        globalHandshakePX: 0.4,
        localSubjectMotionPX: 0.5,
        classification: .handheldSteady
    )
}

public enum ThermalLevel: String, Codable, Sendable {
    case nominal
    case fair
    case serious
    case critical
}

public struct NightBurstPlan: Codable, Equatable, Sendable {
    public let frameCount: Int
    public let exposureDurationSeconds: Double
    public let targetISO: Float
    public let chunkSizes: [Int]
    public let evOffsets: [Float]
    public let preserveDarkSky: Bool
    public let rationale: String

    public init(
        frameCount: Int,
        exposureDurationSeconds: Double,
        targetISO: Float,
        chunkSizes: [Int],
        evOffsets: [Float] = [],
        preserveDarkSky: Bool,
        rationale: String
    ) {
        self.frameCount = frameCount
        self.exposureDurationSeconds = exposureDurationSeconds
        self.targetISO = targetISO
        self.chunkSizes = chunkSizes
        self.evOffsets = evOffsets
        self.preserveDarkSky = preserveDarkSky
        self.rationale = rationale
    }
}

/// Pure-Swift motion metering math (block-matching translational flow) &
/// Night Sight-inspired adaptive burst planner (Liba et al., 2019).
public enum MotionMeterMath {
    /// Damped closed-loop exposure controller for Shutter-Priority (`Tv`) and ISO-Priority (`Sv`)
    /// driven by `AVCaptureDevice.exposureTargetOffset` (EV: positive = overexposed, negative = underexposed),
    /// which continues updating live even while `exposureMode == .custom`.
    public static func stepPriorityExposure(
        priority: ExposurePriorityMode,
        exposureTargetOffsetEV: Float,
        currentDurationSeconds: Double,
        currentISO: Float,
        minDurationSeconds: Double,
        maxDurationSeconds: Double,
        minISO: Float,
        maxISO: Float,
        damping: Double = 0.65
    ) -> (durationSeconds: Double, iso: Float)? {
        guard exposureTargetOffsetEV.isFinite, abs(exposureTargetOffsetEV) >= 0.15 else { return nil }
        let safeDamp = min(1.0, max(0.15, damping))
        let evCorrection = -Double(exposureTargetOffsetEV) * safeDamp
        let mult = pow(2.0, min(2.5, max(-2.5, evCorrection)))
        switch priority {
        case .shutterPriority:
            let nextISO = Float(min(Double(maxISO), max(Double(minISO), Double(currentISO) * mult)))
            guard abs(nextISO - currentISO) / max(1.0, currentISO) > 0.03 else { return nil }
            return (currentDurationSeconds, nextISO)
        case .isoPriority:
            let nextDur = min(maxDurationSeconds, max(minDurationSeconds, currentDurationSeconds * mult))
            guard abs(nextDur - currentDurationSeconds) / max(1e-6, currentDurationSeconds) > 0.03 else { return nil }
            return (nextDur, currentISO)
        case .auto, .manual:
            return nil
        }
    }

    /// Rotates a normalized top-left-origin rect between two `videoRotationAngle` values
    /// (e.g., from `videoDataOutput` preview angle into `photoOutput` capture angle),
    /// accounting for optional horizontal mirroring on front-camera buffers.
    public static func rotateNormalizedRect(
        _ r: NormalizedRect,
        fromAngleDegrees fromAngle: Double,
        toAngleDegrees toAngle: Double,
        mirrored: Bool = false
    ) -> NormalizedRect {
        let base = mirrored ? NormalizedRect(x: 1.0 - (r.x + r.width), y: r.y, width: r.width, height: r.height) : r
        let rawDelta = (toAngle - fromAngle).truncatingRemainder(dividingBy: 360.0)
        let normDelta = rawDelta < 0 ? (rawDelta + 360.0) : rawDelta
        let snapped = (Int((normDelta / 90.0).rounded()) % 4 + 4) % 4
        let rotated: NormalizedRect
        switch snapped {
        case 1: // +90° clockwise
            rotated = NormalizedRect(x: 1.0 - (base.y + base.height), y: base.x, width: base.height, height: base.width)
        case 2: // 180°
            rotated = NormalizedRect(x: 1.0 - (base.x + base.width), y: 1.0 - (base.y + base.height), width: base.width, height: base.height)
        case 3: // 270° clockwise (90° CCW)
            rotated = NormalizedRect(x: base.y, y: 1.0 - (base.x + base.width), width: base.height, height: base.width)
        default:
            rotated = base
        }
        return mirrored
            ? NormalizedRect(x: 1.0 - (rotated.x + rotated.width), y: rotated.y, width: rotated.width, height: rotated.height)
            : rotated
    }

    /// Estimates global camera handshake and residual local subject motion between two grayscale frames.
    public static func estimateMotion(
        previous: [Float],
        current: [Float],
        width: Int,
        height: Int,
        blockSize: Int = 8,
        searchRadius: Int = 4
    ) -> MotionEstimate {
        guard previous.count >= width * height,
              current.count >= width * height,
              width > blockSize + 2 * searchRadius,
              height > blockSize + 2 * searchRadius else {
            return .steady
        }

        var dxs: [Double] = []
        var dys: [Double] = []
        let step = max(blockSize, 8)
        let margin = searchRadius + 1

        var by = margin
        while by + blockSize + margin <= height {
            var bx = margin
            while bx + blockSize + margin <= width {
                var bestSAD = Double.greatestFiniteMagnitude
                var bestDX = 0
                var bestDY = 0

                // Compute quick block variance to ignore flat dark/sky blocks.
                var bMean = 0.0
                for y in 0..<blockSize {
                    let row = (by + y) * width + bx
                    for x in 0..<blockSize {
                        bMean += Double(previous[row + x])
                    }
                }
                bMean /= Double(blockSize * blockSize)
                var bVar = 0.0
                for y in 0..<blockSize {
                    let row = (by + y) * width + bx
                    for x in 0..<blockSize {
                        let d = Double(previous[row + x]) - bMean
                        bVar += d * d
                    }
                }
                if bVar / Double(blockSize * blockSize) < 0.0002 {
                    bx += step
                    continue
                }

                for dy in -searchRadius...searchRadius {
                    for dx in -searchRadius...searchRadius {
                        var sad = 0.0
                        for y in 0..<blockSize {
                            let pRow = (by + y) * width + bx
                            let cRow = (by + y + dy) * width + (bx + dx)
                            for x in 0..<blockSize {
                                sad += abs(Double(previous[pRow + x] - current[cRow + x]))
                            }
                        }
                        if sad < bestSAD {
                            bestSAD = sad
                            bestDX = dx
                            bestDY = dy
                        }
                    }
                }
                dxs.append(Double(bestDX))
                dys.append(Double(bestDY))
                bx += step
            }
            by += step
        }

        guard !dxs.isEmpty else { return .steady }
        let sortedX = dxs.sorted()
        let sortedY = dys.sorted()
        let medX = sortedX[sortedX.count / 2]
        let medY = sortedY[sortedY.count / 2]
        let globalMag = hypot(medX, medY)

        var residuals = zip(dxs, dys).map { hypot($0.0 - medX, $0.1 - medY) }
        residuals.sort()
        let p95Index = min(residuals.count - 1, Int(Double(residuals.count) * 0.95))
        let localMag = residuals[p95Index]

        let classification: MotionClass
        if globalMag < 0.35 && localMag < 0.6 {
            classification = .staticTripod
        } else if globalMag <= 1.6 && localMag <= 1.6 {
            classification = .handheldSteady
        } else if localMag > 3.2 || globalMag > 3.2 {
            classification = .fastAction
        } else {
            classification = .movingSubject
        }

        return MotionEstimate(
            globalHandshakePX: globalMag,
            localSubjectMotionPX: localMag,
            classification: classification
        )
    }

    /// Computes Night Sight burst count, per-frame exposure cap, ISO target, and bracket chunking
    /// respecting device exposure bounds, `maxBracketedCapturePhotoCount`, and thermal state.
    public static func planNightBurst(
        scene: SceneMetrics,
        motion: MotionEstimate,
        behavior: NightCaptureBehavior,
        minExposureSeconds: Double,
        maxExposureSeconds: Double,
        minISO: Float,
        maxISO: Float,
        maxSingleBracketCount: Int,
        thermal: ThermalLevel,
        desiredFrameCount: Int = 0,
        strategyPref: ExposureStrategyPreference = .auto,
        measuredExposureSeconds: Double? = nil,
        measuredISO: Float? = nil,
        manualEVOffsets: [Float]? = nil
    ) -> NightBurstPlan {
        let clampedBracket = max(1, maxSingleBracketCount)
        let hasFace = scene.faceCount > 0

        var desiredFrames: Int
        var maxShutter: Double
        var targetISO: Float
        var rationale: String

        switch (motion.classification, hasFace) {
        case (.staticTripod, false):
            desiredFrames = 12
            maxShutter = 0.5
            targetISO = min(maxISO, max(minISO, 1600))
            rationale = "Static scene without people: long exposures and 12-frame merge maximize SNR."
        case (.staticTripod, true):
            desiredFrames = 10
            maxShutter = 1.0 / 15.0
            targetISO = min(maxISO, max(minISO, 2000))
            rationale = "Static scene with person: caps shutter at 1/15s to prevent subtle micro-motion blur."
        case (.handheldSteady, false):
            desiredFrames = 9
            maxShutter = 1.0 / 10.0
            targetISO = min(maxISO, max(minISO, 3200))
            rationale = "Handheld steady night scene: 9-frame stack balances sharpness and noise reduction."
        case (.handheldSteady, true):
            desiredFrames = 8
            maxShutter = 1.0 / 15.0
            targetISO = min(maxISO, max(minISO, 3200))
            rationale = "Handheld night portrait: caps shutter at 1/15s to match native camera low-light range."
        case (.movingSubject, _):
            desiredFrames = 6
            maxShutter = 1.0 / 30.0
            targetISO = min(maxISO, max(minISO, 4800))
            rationale = "Moving subject detected: fast shutter + 6-frame ghost-rejected merge."
        case (.fastAction, _):
            desiredFrames = 4
            maxShutter = 1.0 / 60.0
            targetISO = min(maxISO, max(minISO, 6400))
            rationale = "Fast motion detected: prioritizes freeze-action sharpness over long integration."
        }

        if behavior == .handheldMaxSNR && thermal == .nominal {
            desiredFrames = min(12, desiredFrames + 2)
            rationale += " (Max NR enabled)"
        } else if behavior == .off {
            desiredFrames = 1
            maxShutter = 1.0 / 30.0
            rationale = "Night processing turned off by user."
        }

        if behavior != .off && desiredFrameCount >= 2 {
            desiredFrames = min(12, desiredFrameCount)
            rationale += " (User \(desiredFrames)f)"
        }

        // Adapt to thermal throttling.
        switch thermal {
        case .nominal, .fair:
            break
        case .serious:
            desiredFrames = min(desiredFrames, 4)
            rationale += " [Capped to 4 frames due to elevated thermals]"
        case .critical:
            desiredFrames = min(desiredFrames, 2)
            maxShutter = min(maxShutter, 1.0 / 30.0)
            rationale += " [Thermal critical: minimal burst]"
        }

        // Anchor Night Sight exposure directly to measured AE so bright scenes NEVER blow out,
        // while allowing static/handheld dark scenes to drop ISO down toward `targetISO` (longer clean shutter).
        let shutter: Double
        if let mDur = measuredExposureSeconds, let mISO = measuredISO, mDur > 0, mISO > 0 {
            let safeTargetISO = min(maxISO, max(minISO, min(mISO, targetISO)))
            // Keep total exposure energy (shutter * ISO) matched to AE in bright light,
            // allowing gentle extra photon integration only when truly dark.
            let brightnessBoostEV: Double = scene.p50Luma < 0.08 ? 0.65 : (scene.p50Luma < 0.18 ? 0.35 : 0.0)
            let targetProduct = mDur * Double(mISO) * pow(2.0, brightnessBoostEV)
            let aeAnchored = targetProduct / Double(max(1.0, safeTargetISO))
            let motionCap = min(aeAnchored, maxShutter)
            shutter = min(max(motionCap, minExposureSeconds), maxExposureSeconds)
            targetISO = min(maxISO, max(minISO, Float(targetProduct / max(minExposureSeconds, shutter))))
        } else {
            let darknessScale = scene.p50Luma < 0.05 ? 1.0 : (scene.p50Luma < 0.12 ? 0.65 : 0.35)
            shutter = min(max(maxShutter * darknessScale, minExposureSeconds), maxExposureSeconds)
        }

        // Chunk total frame count evenly into hardware-legal `AVCapturePhotoBracketSettings` batches
        // (avoids orphan 1-frame trailing chunks like [4,1] or [4,4,1] -> [3,2], [3,3,3]).
        func balancedChunks(total: Int, maxChunk: Int) -> [Int] {
            guard total > 0 else { return [] }
            let cap = max(1, maxChunk)
            if total <= cap { return [total] }
            let numChunks = Int(ceil(Double(total) / Double(cap)))
            let base = total / numChunks
            let rem = total % numChunks
            return (0..<numChunks).map { base + ($0 < rem ? 1 : 0) }
        }

        var chunks = balancedChunks(total: desiredFrames, maxChunk: clampedBracket)

        // Build per-frame EV offsets so bright streetlights/neon don't clip while dark shadows gather photons.
        var evs: [Float] = []
        if behavior != .off, let manual = manualEVOffsets, manual.count >= 2 {
            let thermalCap: Int = {
                switch thermal {
                case .serious: return 4
                case .critical: return 2
                case .nominal, .fair: return 12
                }
            }()
            let clamped = Array(manual.prefix(thermalCap)).map { max(-3.0, min(3.0, $0)) }
            evs = clamped
            desiredFrames = clamped.count
            chunks = balancedChunks(total: desiredFrames, maxChunk: clampedBracket)
        } else if strategyPref == .burstSameEV || desiredFrames <= 1 {
            evs = Array(repeating: 0.0, count: desiredFrames)
        } else {
            // Mix nominal + highlight-protecting (-1.5 EV) + gentle shadow (+0.7 EV) frames!
            for idx in 0..<desiredFrames {
                if idx == 1 && desiredFrames >= 2 {
                    evs.append(-1.5)
                } else if idx == 2 && desiredFrames >= 3 {
                    evs.append(0.7)
                } else if idx % 3 == 1 && desiredFrames >= 6 {
                    evs.append(-1.0)
                } else {
                    evs.append(0.0)
                }
            }
        }

        return NightBurstPlan(
            frameCount: desiredFrames,
            exposureDurationSeconds: shutter,
            targetISO: targetISO,
            chunkSizes: chunks,
            evOffsets: evs,
            preserveDarkSky: true,
            rationale: rationale
        )
    }
}
