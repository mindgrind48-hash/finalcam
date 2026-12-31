import Foundation

public struct NormalizedRect: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct SceneMetrics: Codable, Equatable, Sendable {
    public let meanLuma: Double
    public let p05Luma: Double
    public let p50Luma: Double
    public let p90Luma: Double
    public let p99Luma: Double
    public let clippedHighlightFraction: Double
    public let deepShadowFraction: Double
    public let dynamicRangeStops: Double
    public let faceCount: Int
    public let primaryFaceMeanLuma: Double?
    public let isBacklitPortrait: Bool
    public let isLowLight: Bool

    public init(
        meanLuma: Double,
        p05Luma: Double,
        p50Luma: Double,
        p90Luma: Double,
        p99Luma: Double,
        clippedHighlightFraction: Double,
        deepShadowFraction: Double,
        dynamicRangeStops: Double,
        faceCount: Int,
        primaryFaceMeanLuma: Double?,
        isBacklitPortrait: Bool,
        isLowLight: Bool
    ) {
        self.meanLuma = meanLuma
        self.p05Luma = p05Luma
        self.p50Luma = p50Luma
        self.p90Luma = p90Luma
        self.p99Luma = p99Luma
        self.clippedHighlightFraction = clippedHighlightFraction
        self.deepShadowFraction = deepShadowFraction
        self.dynamicRangeStops = dynamicRangeStops
        self.faceCount = faceCount
        self.primaryFaceMeanLuma = primaryFaceMeanLuma
        self.isBacklitPortrait = isBacklitPortrait
        self.isLowLight = isLowLight
    }
}

public enum HDRExposureStrategy: String, Codable, Equatable, Sendable {
    case constantUnderexposedBurst
    case hybridExposureBracket
    case processedExposureBracket
    case singleFrameFallback
}

public struct HDRCapturePlan: Codable, Equatable, Sendable {
    public let strategy: HDRExposureStrategy
    public let evBiases: [Float]
    public let frameCount: Int
    public let rationale: String

    public init(strategy: HDRExposureStrategy, evBiases: [Float], frameCount: Int, rationale: String) {
        self.strategy = strategy
        self.evBiases = evBiases
        self.frameCount = frameCount
        self.rationale = rationale
    }
}

public enum SubjectTargetKind: String, Codable, Equatable, Sendable {
    case face
    case foregroundObject
    case scene

    public var badgeLabel: String {
        switch self {
        case .face: return "FACE"
        case .foregroundObject: return "OBJ"
        case .scene: return "SCENE"
        }
    }
}

public struct AIHDRDecision: Codable, Equatable, Sendable {
    public let targetKind: SubjectTargetKind
    public let subjectMeanLuma: Double
    public let backgroundP50Luma: Double
    public let backgroundP95Luma: Double
    public let backgroundClippedFraction: Double
    public let anchorExposureBiasEV: Float
    public let evBiases: [Float]          // Already shifted around `anchorExposureBiasEV`!
    public let pinnedMainIndex: Int
    public let summaryTag: String

    public init(
        targetKind: SubjectTargetKind,
        subjectMeanLuma: Double,
        backgroundP50Luma: Double,
        backgroundP95Luma: Double,
        backgroundClippedFraction: Double,
        anchorExposureBiasEV: Float,
        evBiases: [Float],
        pinnedMainIndex: Int,
        summaryTag: String
    ) {
        self.targetKind = targetKind
        self.subjectMeanLuma = subjectMeanLuma
        self.backgroundP50Luma = backgroundP50Luma
        self.backgroundP95Luma = backgroundP95Luma
        self.backgroundClippedFraction = backgroundClippedFraction
        self.anchorExposureBiasEV = anchorExposureBiasEV
        self.evBiases = evBiases
        self.pinnedMainIndex = pinnedMainIndex
        self.summaryTag = summaryTag
    }
}

/// Evaluates scene brightness, clipping risk, dynamic range, and backlit portraits
/// to make intelligent, scene-dependent HDR+ capture decisions.
public enum SceneAnalyzer {
    /// **AI HDR Dual-Zone Subject-Priority Metering**:
    /// Anchors the main frame's exposure directly on the detected face or salient foreground object
    /// so the subject is clearly exposed, then chooses asymmetric EV frames based on the background:
    /// - Bright / sun / window background -> strong negative EVs (up to -3.5 EV) so highlights never clip!
    /// - Dark / black background -> strong positive EVs (up to +2.5 EV) so dark background emerges clearly!
    /// - Mixed high-DR -> wide symmetric bracket around the subject anchor.
    public static func planAIHDR(
        luma: [Float],
        width: Int,
        height: Int,
        faceBoxes: [NormalizedRect] = [],
        foregroundMask: [Float]? = nil,
        maxFrames: Int = 4
    ) -> AIHDRDecision {
        let count = width * height
        guard count > 0, luma.count >= count else {
            return AIHDRDecision(
                targetKind: .scene, subjectMeanLuma: 0.42, backgroundP50Luma: 0.42,
                backgroundP95Luma: 0.72, backgroundClippedFraction: 0.0,
                anchorExposureBiasEV: 0.0, evBiases: [-1.0, 0.0, 0.7], pinnedMainIndex: 1,
                summaryTag: "SCENE BAL"
            )
        }

        // Priority: 1) primary face box, 2) Vision salient foreground object mask, 3) center-weighted scene.
        var isSubject = [Bool](repeating: false, count: count)
        var targetKind: SubjectTargetKind = .scene
        var subjCount = 0

        if let face = faceBoxes.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
            let x0 = max(0, Int(face.x * Double(width)))
            let y0 = max(0, Int(face.y * Double(height)))
            let x1 = min(width, Int((face.x + face.width) * Double(width)))
            let y1 = min(height, Int((face.y + face.height) * Double(height)))
            if x1 > x0 && y1 > y0 {
                for y in y0..<y1 {
                    let row = y * width
                    for x in x0..<x1 { isSubject[row + x] = true; subjCount += 1 }
                }
            }
            if subjCount > 0 { targetKind = .face }
        }
        if subjCount == 0, let fg = foregroundMask, fg.count >= count {
            for i in 0..<count where fg[i] > 0.45 {
                isSubject[i] = true
                subjCount += 1
            }
            if subjCount >= max(8, count / 100) && subjCount <= (count * 88) / 100 {
                targetKind = .foregroundObject
            } else {
                isSubject = [Bool](repeating: false, count: count)
                subjCount = 0
            }
        }
        if subjCount == 0 {
            let x0 = width / 4, x1 = (width * 3) / 4
            let y0 = height / 4, y1 = (height * 3) / 4
            for y in y0..<y1 {
                let row = y * width
                for x in x0..<x1 { isSubject[row + x] = true; subjCount += 1 }
            }
        }

        var subjSum = 0.0
        var bgLumas: [Double] = []
        bgLumas.reserveCapacity(max(1, count - subjCount))
        var bgClipped = 0
        for i in 0..<count {
            let v = min(max(Double(luma[i]), 0.0), 1.0)
            if isSubject[i] {
                subjSum += v
            } else {
                bgLumas.append(v)
                if v >= 0.94 { bgClipped += 1 }
            }
        }
        let subjMean = subjSum / Double(max(1, subjCount))
        if bgLumas.isEmpty { bgLumas = [subjMean] }
        bgLumas.sort()
        let bgP50 = bgLumas[bgLumas.count / 2]
        let bgP95 = bgLumas[min(bgLumas.count - 1, Int(Double(bgLumas.count - 1) * 0.95))]
        let bgClipFrac = Double(bgClipped) / Double(bgLumas.count)

        // Anchor EV keeps main subject / face at ideal mid-tone (0.42–0.46 perceptual luma).
        let targetSubj: Double = (targetKind == .face) ? 0.46 : 0.42
        let rawAnchorEV = log2(targetSubj / max(0.05, subjMean)) * 0.72
        let anchorEV = Float(min(1.5, max(-1.5, (rawAnchorEV * 10.0).rounded() / 10.0)))

        let brightBG = bgP95 >= 0.78 || bgClipFrac >= 0.06
        let darkBG = bgP50 <= 0.18

        let rawOffsets: [Float]
        let tagKind: String
        let mainSlot: Int
        if brightBG && darkBG {
            rawOffsets = [-2.2, -0.7, 0.0, 1.5]
            tagKind = "HDR"
            mainSlot = 2
        } else if brightBG {
            let deepDrop: Float = bgClipFrac >= 0.14 || bgP95 >= 0.96 ? -3.2 : -2.4
            rawOffsets = [deepDrop, deepDrop * 0.5, 0.0]
            tagKind = String(format: "SUN %.1f", deepDrop)
            mainSlot = 2
        } else if darkBG {
            let bgLift: Float = bgP50 <= 0.07 ? 2.4 : 1.7
            rawOffsets = [0.0, bgLift * 0.55, bgLift]
            tagKind = String(format: "DARK +%.1f", bgLift)
            mainSlot = 0
        } else {
            rawOffsets = [-1.0, 0.0, 0.7]
            tagKind = "BAL"
            mainSlot = 1
        }

        let safeMax = max(2, min(4, maxFrames))
        var offsets: [Float]
        if safeMax < rawOffsets.count && rawOffsets.count >= 3 && rawOffsets.contains(0.0) {
            // Preserve extreme highlight-rescue / shadow-lift offset(s) plus 0.0 EV anchor without duplicating 0.0!
            let minOff = rawOffsets.min() ?? 0.0
            let maxOff = rawOffsets.max() ?? 0.0
            if safeMax == 2 {
                if minOff < -0.05 {
                    offsets = [minOff, 0.0]
                } else {
                    offsets = [0.0, maxOff]
                }
            } else {
                offsets = [minOff, 0.0, maxOff]
            }
        } else {
            offsets = Array(rawOffsets.prefix(safeMax))
            if !offsets.contains(0.0) { offsets[min(mainSlot, offsets.count - 1)] = 0.0 }
        }
        let shifted = offsets.map { Float(min(3.0, max(-3.5, Double($0 + anchorEV)))) }
        let pin = offsets.firstIndex(of: 0.0) ?? 0

        return AIHDRDecision(
            targetKind: targetKind,
            subjectMeanLuma: subjMean,
            backgroundP50Luma: bgP50,
            backgroundP95Luma: bgP95,
            backgroundClippedFraction: bgClipFrac,
            anchorExposureBiasEV: anchorEV,
            evBiases: shifted,
            pinnedMainIndex: pin,
            summaryTag: "\(targetKind.badgeLabel) \(tagKind)"
        )
    }

    public static func analyzeLuma(
        luma: [Float],
        width: Int,
        height: Int,
        faceBoxes: [NormalizedRect] = []
    ) -> SceneMetrics {
        guard !luma.isEmpty, width > 0, height > 0, luma.count >= width * height else {
            return SceneMetrics(
                meanLuma: 0.5, p05Luma: 0.1, p50Luma: 0.5, p90Luma: 0.8, p99Luma: 0.9,
                clippedHighlightFraction: 0, deepShadowFraction: 0, dynamicRangeStops: 3.0,
                faceCount: 0, primaryFaceMeanLuma: nil, isBacklitPortrait: false, isLowLight: false
            )
        }

        let count = width * height
        let bins = 256
        var histogram = [Int](repeating: 0, count: bins)
        var sum = 0.0
        var clipped = 0
        var shadows = 0

        for i in 0..<count {
            let v = min(max(Double(luma[i]), 0.0), 1.0)
            sum += v
            if v >= 0.98 { clipped += 1 }
            if v <= 0.08 { shadows += 1 }
            let bin = min(bins - 1, max(0, Int(v * Double(bins - 1))))
            histogram[bin] += 1
        }

        func percentile(_ p: Double) -> Double {
            let target = Int((p * Double(count)).rounded())
            var acc = 0
            for b in 0..<bins {
                acc += histogram[b]
                if acc >= target {
                    return Double(b) / Double(bins - 1)
                }
            }
            return 1.0
        }

        let p05 = percentile(0.05)
        let p50 = percentile(0.50)
        let p90 = percentile(0.90)
        let p99 = percentile(0.99)
        let mean = sum / Double(count)
        let clipFrac = Double(clipped) / Double(count)
        let shadowFrac = Double(shadows) / Double(count)
        func srgbToLinear(_ v: Double) -> Double {
            v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        let linP05 = max(srgbToLinear(p05), 0.001)
        let linP99 = max(srgbToLinear(p99), 0.001)
        let drStops = max(0.0, log2(linP99 / linP05))

        var faceLuma: Double?
        if let primary = faceBoxes.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
            let x0 = max(0, Int(primary.x * Double(width)))
            let y0 = max(0, Int(primary.y * Double(height)))
            let x1 = min(width, Int((primary.x + primary.width) * Double(width)))
            let y1 = min(height, Int((primary.y + primary.height) * Double(height)))
            var fSum = 0.0
            var fCount = 0
            if x1 > x0 && y1 > y0 {
                for y in y0..<y1 {
                    let row = y * width
                    for x in x0..<x1 {
                        fSum += min(max(Double(luma[row + x]), 0.0), 1.0)
                        fCount += 1
                    }
                }
            }
            if fCount > 0 { faceLuma = fSum / Double(fCount) }
        }

        let backlit: Bool
        if let fl = faceLuma {
            backlit = (clipFrac > 0.025 || p90 > 0.85) && (p90 - fl) > 0.28 && fl < 0.42
        } else {
            backlit = false
        }
        let lowLight = p50 < 0.25 || mean < 0.28

        return SceneMetrics(
            meanLuma: mean,
            p05Luma: p05,
            p50Luma: p50,
            p90Luma: p90,
            p99Luma: p99,
            clippedHighlightFraction: clipFrac,
            deepShadowFraction: shadowFrac,
            dynamicRangeStops: drStops,
            faceCount: faceBoxes.count,
            primaryFaceMeanLuma: faceLuma,
            isBacklitPortrait: backlit,
            isLowLight: lowLight
        )
    }

    /// Selects real multi-exposure EV bracketing by default (`[-2.0, -0.7, 0.0, +0.7]` etc.)
    /// so bright skies/suns AND dark backlit faces capture genuine sensor dynamic range.
    /// Falls back to constant underexposed burst only for fast action or explicit `.burstSameEV`.
    public static func planHDRCapture(
        scene: SceneMetrics,
        motionMagnitudePX: Double,
        supportsBayerRAW: Bool,
        maxBracketCount: Int,
        thermalConstrained: Bool,
        desiredFrameCount: Int = 0,
        strategyPref: ExposureStrategyPreference = .auto,
        manualEVOffsets: [Float]? = nil
    ) -> HDRCapturePlan {
        let clampedMax = max(0, maxBracketCount)
        if clampedMax < 2 {
            return HDRCapturePlan(
                strategy: .singleFrameFallback,
                evBiases: [0.0],
                frameCount: 1,
                rationale: "Hardware reported maxBracketedCapturePhotoCount < 2; using single-frame balanced HDR."
            )
        }

        // Honor explicit user-configured per-frame EV offsets (still bounded under thermal throttling)!
        if let manual = manualEVOffsets, manual.count >= 2 {
            let limit = thermalConstrained ? min(3, max(2, clampedMax)) : 12
            let src = Array(manual.prefix(limit))
            let clamped = src.map { max(-3.0, min(3.0, $0)) }
            let span = (clamped.max() ?? 0) - (clamped.min() ?? 0)
            return HDRCapturePlan(
                strategy: span >= 0.35 ? .hybridExposureBracket : .constantUnderexposedBurst,
                evBiases: clamped,
                frameCount: clamped.count,
                rationale: "Manual EV offsets \(clamped)."
            )
        }

        // Thresholds calibrated for linearized dynamicRangeStops (normal indoor room ~5-6.5 stops, high DR >= 7.2).
        let defaultCount = scene.isBacklitPortrait || scene.dynamicRangeStops >= 7.2 ? 4 : 3
        let requested = desiredFrameCount >= 2 ? desiredFrameCount : defaultCount
        let targetCap = thermalConstrained ? min(requested, min(clampedMax, 3)) : min(requested, max(clampedMax, min(requested, 12)))

        // Honor explicit `.burstSameEV` for BOTH RAW and non-RAW frames!
        if strategyPref == .burstSameEV || (strategyPref == .auto && motionMagnitudePX > 3.5) {
            let underBias: Float
            if scene.clippedHighlightFraction > 0.08 {
                underBias = -1.75
            } else if scene.clippedHighlightFraction > 0.025 || scene.dynamicRangeStops >= 8.8 {
                underBias = -1.0
            } else if scene.isLowLight {
                underBias = 0.0
            } else {
                underBias = -0.5
            }
            let count = min(targetCap, max(2, min(requested, 12)))
            return HDRCapturePlan(
                strategy: .constantUnderexposedBurst,
                evBiases: Array(repeating: underBias, count: count),
                frameCount: count,
                rationale: "Same-EV burst (\(count)f @ \(underBias) EV) minimizes motion ghosting."
            )
        }

        let biases = buildBracketBiases(count: targetCap, backlit: scene.isBacklitPortrait || scene.dynamicRangeStops >= 6.8)
        if !supportsBayerRAW {
            return HDRCapturePlan(
                strategy: .processedExposureBracket,
                evBiases: biases,
                frameCount: biases.count,
                rationale: "Calibrated multi-EV bracket \(biases)."
            )
        }
        return HDRCapturePlan(
            strategy: .hybridExposureBracket,
            evBiases: biases,
            frameCount: biases.count,
            rationale: "True multi-exposure EV bracket \(biases) protects highlights and lifts shadow SNR naturally."
        )
    }

    public static func buildBracketBiases(count: Int, backlit: Bool) -> [Float] {
        switch count {
        case ...1: return [0.0]
        case 2: return backlit ? [-1.6, 0.2] : [-1.2, 0.0]
        case 3: return backlit ? [-2.0, -0.5, 0.3] : [-1.6, -0.2, 0.3]
        case 4: return backlit ? [-2.0, -0.8, -0.2, 0.4] : [-1.8, -0.6, 0.0, 0.4]
        case 5, 6: return [-2.2, -1.2, -0.6, -0.1, 0.3, 0.6].prefix(count).map { $0 }
        case 7, 8: return [-2.5, -1.8, -1.1, -0.5, -0.1, 0.2, 0.5, 0.8].prefix(count).map { $0 }
        default:
            var list: [Float] = [-2.5, -1.8, -1.2, -0.6, -0.1, 0.0, 0.3, 0.6]
            while list.count < count { list.append(list.count % 2 == 0 ? -0.7 : 0.0) }
            return Array(list.prefix(count))
        }
    }
}
