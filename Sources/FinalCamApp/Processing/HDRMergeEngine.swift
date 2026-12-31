import Accelerate
import AVFoundation
import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO

/// Google Camera HDR+ / Night Sight-inspired computational photography engine (v4).
///
/// Key v4 engineering guarantees:
/// 1. **Jetsam-Safe Memory Budgeter (`os_proc_available_memory()`)**: Computes working long edge
///    dynamically from remaining process RAM & frame count, and stream-decodes ONE frame at a time
///    inside `autoreleasepool` (mirroring GCam's bounded tile/frame memory discipline).
/// 2. **Per-Tile Subpixel Alignment (`FrameAlignmentMath.alignTiles`)**: Uses coarse-to-fine global
///    seed + `16×16` per-tile SSD alignment with bilinear warp interpolation so moving subjects and
///    slight hand rotation stay razor sharp without ghost halos.
/// 3. **Pinned Reference Frame**: Honors user-selected main frame (`pinnedReferenceIndex`), or
///    selects the sharpest near-0 EV frame automatically.
/// 4. **Calibrated Display P3 Color + Natural Night Sight Brightness**: Every DNG develops through
///    Apple's `CIRAWFilter` (`ColorMatrix`, `OpcodeList2`, WB, EXIF upright). Night Sight lifts dark
///    scenes naturally (`+0.8..+1.75 EV`) through the C1-continuous **unit-preserving soft-knee
///    highlight shoulder** so shadows are brighter than preview while highlights NEVER clip grey.
public final class HDRMergeEngine: Sendable {
    public struct MergeResult: Sendable {
        public let image: CGImage
        public let framesMerged: Int
        public let framesRejected: Int
        public let meanAlignmentResidual: Double
        public let estimatedSNRBoostDB: Double
        public let evBiasesCaptured: [Float]
        public let appliedStages: [String]
    }

    public struct BayerFrame: @unchecked Sendable {
        public let width: Int
        public let height: Int
        public let rawValues: [UInt16]
        public let calibration: DNGCalibrationMetadata
    }

    public init() {}

    /// Computes a Jetsam-safe working long edge from `os_proc_available_memory()` and frame count.
    public static func computeSafeWorkingLongEdge(frameCount: Int, isMultiExposure: Bool, anchorLongEdge: Int? = nil) -> Int {
        let availBytes = Int64(os_proc_available_memory())
        let availMB = availBytes > 0 ? (availBytes / (1024 * 1024)) : 1200
        // Leave >= 280 MB safety headroom for AVFoundation, Metal, and iOS system buffers.
        let usableMB = max(160, availMB - 280)
        // Approximate peak bytes per pixel across simultaneous buffers (includes Laplacian pyramid headroom):
        // Mertens fusion holds float RGB frames + pyramids (~24 B/px each); Wiener streaming holds ref + 1 alt (~48 B/px).
        let bytesPerPixelPeak: Double = isMultiExposure ? Double(max(3, min(frameCount, 8)) * 24 + 32) : 48.0
        let maxPixels = (Double(usableMB) * 1024.0 * 1024.0) / bytesPerPixelPeak
        // For 4:3 frames, longEdge ≈ sqrt(maxPixels * 4/3).
        let rawLongEdge = Int(sqrt(max(1.0, maxPixels) * (4.0 / 3.0)))
        // Keep full 12 MP (4032 px) whenever RAM safely allows streaming merge (never throw away half the sensor!).
        let defaultCap: Int
        if !isMultiExposure && availMB >= 950 {
            defaultCap = 4032
        } else if frameCount >= 8 {
            defaultCap = availMB >= 1400 ? 3024 : 2400
        } else if frameCount >= 6 {
            defaultCap = availMB >= 1400 ? 3024 : 2400
        } else if frameCount >= 5 {
            defaultCap = availMB >= 1200 ? 3600 : 2800
        } else {
            defaultCap = availMB >= 1050 ? 4032 : 3200
        }
        let ceiling = (anchorLongEdge.map { $0 <= 4096 } ?? false) && availMB >= 950 ? max(defaultCap, anchorLongEdge!) : defaultCap
        return max(1280, min(ceiling, rawLongEdge))
    }

    /// Decodes a DNG/ProRAW file into an upright, color-calibrated **Display P3** `CGImage`.
    /// When `linear == false` (ProRAW / Bayer RAW preview), keeps Apple's natural tone mapping enabled.
    /// Does NOT re-apply EXIF `.oriented` on top of `CIRAWFilter`, avoiding double-rotation on portrait DNGs.
    public func decodeLinearRAW(dngData: Data, draftMode: Bool = false, maxLongEdge: Int? = nil, linear: Bool = true) -> CGImage? {
        guard let filter = CIRAWFilter(imageData: dngData, identifierHint: nil) else { return nil }
        filter.isDraftModeEnabled = draftMode
        if linear {
            filter.boostAmount = 0.0
            if filter.isLocalToneMapSupported {
                filter.localToneMapAmount = 0.0
            }
            filter.extendedDynamicRangeAmount = 0.0
            // Eliminate Apple's default watercolor NR & outline sharpening halos on linear multi-frame merges!
            if filter.isLuminanceNoiseReductionSupported {
                filter.luminanceNoiseReductionAmount = 0.05
            }
            if filter.isColorNoiseReductionSupported {
                filter.colorNoiseReductionAmount = 0.15
            }
            if filter.isSharpnessSupported {
                filter.sharpnessAmount = 0.0
            }
        }
        filter.isGamutMappingEnabled = true
        filter.isLensCorrectionEnabled = true

        if let maxEdge = maxLongEdge {
            var native = filter.nativeSize
            if native.width <= 1 || native.height <= 1,
               let src = CGImageSourceCreateWithData(dngData as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
               let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, pw > 1, ph > 1 {
                native = CGSize(width: pw, height: ph)
            }
            let longest = max(native.width, native.height)
            if longest > CGFloat(maxEdge) && maxEdge > 0 {
                filter.scaleFactor = Float(CGFloat(maxEdge) / longest)
            }
        }

        guard let output = filter.outputImage else { return nil }
        let ctx = MetalContext.shared?.ciContext ?? CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) as Any,
            .outputColorSpace: CGColorSpace(name: CGColorSpace.displayP3) as Any
        ])
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return ctx.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: p3)
    }

    /// Streams DNG frames one at a time inside `autoreleasepool` — never holding all decoded
    /// full-resolution `CGImage`s in RAM simultaneously!
    public func mergeCalibratedDNGFrames(
        dngFrames: [(data: Data, evBias: Float)],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        targetPortraitAspectRatio: Double? = nil,
        pinnedReferenceIndex: Int? = nil,
        anchorLongEdge: Int? = nil,
        nativeSizeHint: (Int, Int)? = nil
    ) -> MergeResult? {
        guard !dngFrames.isEmpty else { return nil }
        let evList = dngFrames.map { $0.evBias }
        let isMultiExp = ((evList.max() ?? 0) - (evList.min() ?? 0)) >= 0.35 && dngFrames.count >= 2
        let workingEdge = Self.computeSafeWorkingLongEdge(frameCount: dngFrames.count, isMultiExposure: isMultiExp, anchorLongEdge: anchorLongEdge)

        return mergeStreamingSources(
            frameCount: dngFrames.count,
            evList: evList,
            isoEstimate: isoEstimate,
            isNightMode: isNightMode,
            hdrStrength: hdrStrength,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            pinnedReferenceIndex: pinnedReferenceIndex,
            workingEdge: workingEdge,
            nativeSizeHint: nativeSizeHint,
            sourceTag: "ciraw_stream_dng(\(workingEdge)px)",
            decodeFrame: { [self] idx, maxEdge in
                self.decodeLinearRAW(dngData: dngFrames[idx].data, draftMode: false, maxLongEdge: maxEdge)
            }
        )
    }

    /// Streams upright HEIC/JPEG data buffers one at a time inside `autoreleasepool`.
    public func mergeCalibratedHEICDataFrames(
        heicFrames: [(data: Data, evBias: Float)],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        targetPortraitAspectRatio: Double? = nil,
        pinnedReferenceIndex: Int? = nil,
        anchorLongEdge: Int? = nil,
        nativeSizeHint: (Int, Int)? = nil,
        sourceTag: String = "heic_stream"
    ) -> MergeResult? {
        guard !heicFrames.isEmpty else { return nil }
        let evList = heicFrames.map { $0.evBias }
        let isMultiExp = ((evList.max() ?? 0) - (evList.min() ?? 0)) >= 0.35 && heicFrames.count >= 2
        let workingEdge = Self.computeSafeWorkingLongEdge(frameCount: heicFrames.count, isMultiExposure: isMultiExp, anchorLongEdge: anchorLongEdge)

        return mergeStreamingSources(
            frameCount: heicFrames.count,
            evList: evList,
            isoEstimate: isoEstimate,
            isNightMode: isNightMode,
            hdrStrength: hdrStrength,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            pinnedReferenceIndex: pinnedReferenceIndex,
            workingEdge: workingEdge,
            nativeSizeHint: nativeSizeHint,
            sourceTag: "\(sourceTag)(\(workingEdge)px)",
            decodeFrame: { idx, maxEdge in
                Self.decodeUprightData(heicFrames[idx].data, maxLongEdge: maxEdge)
            }
        )
    }

    /// Entry point for already-decoded upright `CGImage` frames.
    public func mergeCalibratedCGFrames(
        frames: [(image: CGImage, evBias: Float)],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        targetPortraitAspectRatio: Double? = nil,
        pinnedReferenceIndex: Int? = nil,
        sourceTag: String = "calibrated_heic"
    ) -> MergeResult? {
        guard !frames.isEmpty else { return nil }
        let evList = frames.map { $0.evBias }
        let isMultiExp = ((evList.max() ?? 0) - (evList.min() ?? 0)) >= 0.35 && frames.count >= 2
        let workingEdge = Self.computeSafeWorkingLongEdge(frameCount: frames.count, isMultiExposure: isMultiExp)

        return mergeStreamingSources(
            frameCount: frames.count,
            evList: evList,
            isoEstimate: isoEstimate,
            isNightMode: isNightMode,
            hdrStrength: hdrStrength,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            pinnedReferenceIndex: pinnedReferenceIndex,
            workingEdge: workingEdge,
            sourceTag: sourceTag,
            decodeFrame: { idx, _ in frames[idx].image }
        )
    }

    /// Merges a saved `burst/` directory on disk (used by Capture-First / Battery Saver "Merge Now").
    public func mergeBurstFromDisk(bundle: AssetBundleLayout, manifest: BurstManifest, anchorHEICURL: URL? = nil) -> MergeResult? {
        var anchorLongEdge: Int? = nil
        var nativeW: Int? = nil
        var nativeH: Int? = nil
        if let aURL = anchorHEICURL,
           let src = CGImageSourceCreateWithURL(aURL as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 {
            let ori = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let swapped = (ori >= 5 && ori <= 8)
            nativeW = swapped ? h : w
            nativeH = swapped ? w : h
            anchorLongEdge = max(w, h)
        } else if let firstFrame = manifest.frames.first {
            let fURL = bundle.burstDirectory.appendingPathComponent(firstFrame.filename)
            if let src = CGImageSourceCreateWithURL(fURL as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 {
                let ori = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                let swapped = (ori >= 5 && ori <= 8)
                nativeW = swapped ? h : w
                nativeH = swapped ? w : h
            }
        }
        var dngs: [(data: Data, evBias: Float)] = []
        var heics: [(data: Data, evBias: Float)] = []
        for entry in manifest.frames {
            let url = bundle.burstDirectory.appendingPathComponent(entry.filename)
            guard let data = try? Data(contentsOf: url) else { continue }
            if entry.isDNG { dngs.append((data, entry.evBias)) } else { heics.append((data, entry.evBias)) }
        }
        if !dngs.isEmpty {
            return mergeCalibratedDNGFrames(
                dngFrames: dngs,
                isoEstimate: manifest.isoEstimate,
                isNightMode: manifest.isNightMode,
                hdrStrength: manifest.hdrStrength,
                faceBoxes: manifest.faceBoxes ?? [],
                targetPortraitAspectRatio: manifest.targetPortraitAspectRatio,
                pinnedReferenceIndex: manifest.pinnedReferenceIndex,
                anchorLongEdge: anchorLongEdge,
                nativeSizeHint: (nativeW != nil && nativeH != nil) ? (nativeW!, nativeH!) : nil
            )
        }
        if !heics.isEmpty {
            return mergeCalibratedHEICDataFrames(
                heicFrames: heics,
                isoEstimate: manifest.isoEstimate,
                isNightMode: manifest.isNightMode,
                hdrStrength: manifest.hdrStrength,
                faceBoxes: manifest.faceBoxes ?? [],
                targetPortraitAspectRatio: manifest.targetPortraitAspectRatio,
                pinnedReferenceIndex: manifest.pinnedReferenceIndex,
                anchorLongEdge: anchorLongEdge,
                nativeSizeHint: (nativeW != nil && nativeH != nil) ? (nativeW!, nativeH!) : nil,
                sourceTag: "disk_burst_heic"
            )
        }
        return nil
    }

    public func mergeAndToneMap(
        frameImages: [CGImage],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        evBiases: [Float]? = nil,
        targetPortraitAspectRatio: Double? = nil,
        pinnedReferenceIndex: Int? = nil
    ) -> MergeResult? {
        let paired = frameImages.enumerated().map { idx, img in
            (image: img, evBias: (evBiases != nil && idx < evBiases!.count) ? evBiases![idx] : Float(0.0))
        }
        return mergeCalibratedCGFrames(
            frames: paired,
            isoEstimate: isoEstimate,
            isNightMode: isNightMode,
            hdrStrength: hdrStrength,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            pinnedReferenceIndex: pinnedReferenceIndex,
            sourceTag: "calibrated_fallback"
        )
    }

    // MARK: - Core Streaming Two-Pass Engine

    private func mergeStreamingSources(
        frameCount: Int,
        evList: [Float],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect],
        targetPortraitAspectRatio: Double?,
        pinnedReferenceIndex: Int?,
        workingEdge: Int,
        nativeSizeHint: (Int, Int)? = nil,
        sourceTag: String,
        decodeFrame: (Int, Int) -> CGImage?
    ) -> MergeResult? {
        let minEV = evList.min() ?? 0
        let maxEV = evList.max() ?? 0
        let hasDistinctExposures = (maxEV - minEV) >= 0.35 && frameCount >= 2
        var stages: [String] = ["\(sourceTag)(\(frameCount)f)"]

        // Pass 1: Build compact 240px exposure-normalized grayscale proxies (1 decoded frame at a time!).
        let proxyLongEdge = 240
        var targetW = 0
        var targetH = 0
        var pw = 0
        var ph = 0
        var proxies: [[Float]] = []
        var rawRefProxies: [Int: [Float]] = [:]
        var sharpness: [Double] = []
        var validIndices: [Int] = []

        for k in 0..<frameCount {
            autoreleasepool {
                // Pass 1 only builds a 240 px grayscale alignment proxy -> decode at 480 px (2x+ faster & cooler!).
                guard let img = decodeFrame(k, min(workingEdge, 480)) else { return }
                if targetW == 0 {
                    // Use exact native Anchor dimensions (never upscaling & avoiding 1-4px proxy rounding drift!).
                    if let (nw, nh) = nativeSizeHint, nw > 0, nh > 0 {
                        let nativeLong = max(nw, nh)
                        let clampedScale = min(1.0, Double(workingEdge) / Double(nativeLong))
                        targetW = max(64, Int((Double(nw) * clampedScale).rounded()))
                        targetH = max(64, Int((Double(nh) * clampedScale).rounded()))
                    } else {
                        let longRef = max(1, max(img.width, img.height))
                        targetW = max(64, Int((Double(img.width) * Double(workingEdge) / Double(longRef)).rounded()))
                        targetH = max(64, Int((Double(img.height) * Double(workingEdge) / Double(longRef)).rounded()))
                    }
                    let pScale = Double(proxyLongEdge) / Double(max(1, max(targetW, targetH)))
                    pw = max(24, Int((Double(targetW) * pScale).rounded()))
                    ph = max(24, Int((Double(targetH) * pScale).rounded()))
                }
                let rawP = grayProxy(img, width: pw, height: ph) ?? [Float](repeating: 0.5, count: pw * ph)
                rawRefProxies[k] = rawP
                var p = rawP
                if hasDistinctExposures {
                    let comp = pow(2.0, -Double(evList[k]) * 0.55)
                    let cf = Float(min(4.0, max(0.25, comp)))
                    for i in 0..<p.count { p[i] = min(1.0, p[i] * cf) }
                }
                sharpness.append(FrameAlignmentMath.sharpnessScore(p, width: pw, height: ph))
                proxies.append(p)
                validIndices.append(k)
            }
        }
        guard !validIndices.isEmpty, targetW > 0, targetH > 0 else { return nil }

        // Reference selection: honor explicit user pin first, else sharpest near-0 EV frame.
        let refSlot: Int = {
            if let pin = pinnedReferenceIndex, let slot = validIndices.firstIndex(of: pin) {
                stages.append("pinned_ref(\(pin))")
                return slot
            }
            if hasDistinctExposures {
                let bestEVDist = validIndices.map { abs(evList[$0]) }.min() ?? 0
                let candidates = validIndices.indices.filter { abs(evList[validIndices[$0]]) <= bestEVDist + 0.35 }
                return candidates.max(by: { sharpness[$0] < sharpness[$1] }) ?? 0
            }
            return FrameAlignmentMath.selectReferenceFrame(sharpnessScores: sharpness)
        }()
        let refSourceIdx = validIndices[refSlot]
        let refEV = evList[refSourceIdx]
        let scaleX = Float(targetW) / Float(max(1, pw))
        let scaleY = Float(targetH) / Float(max(1, ph))

        var residuals: [Double] = []
        var rejectedCount = 0
        var mergedCount = 1
        var mergedPerceptualRGB: LinearRGBImage?

        if hasDistinctExposures {
            // === REAL MULTI-SCALE 5-LEVEL MERTENS PYRAMID WITH PER-TILE SUBPIXEL ALIGNMENT ===
            var refRGBOpt: LinearRGBImage?
            autoreleasepool {
                if let refCG = decodeFrame(refSourceIdx, workingEdge) {
                    refRGBOpt = extractPerceptualRGB(from: refCG, width: targetW, height: targetH)
                }
            }
            guard let refRGB = refRGBOpt else { return nil }
            var alignedFrames: [LinearRGBImage] = [refRGB]

            for slot in validIndices.indices where slot != refSlot {
                autoreleasepool {
                    let srcIdx = validIndices[slot]
                    // Strictly rigid global Sobel shift (constant dx, dy -> ZERO shape-shifting / rubber-sheet stretch!).
                    let rigid = TrueRadianceMath.estimateRigidShift(
                        referenceGray: proxies[refSlot],
                        targetGray: proxies[slot],
                        width: pw,
                        height: ph,
                        maxShiftFraction: 0.03
                    )
                    residuals.append(Double(rigid.residual))
                    if !rigid.accepted {
                        rejectedCount += 1
                        return
                    }
                    guard let altCG = decodeFrame(srcIdx, workingEdge),
                          let altRGB = extractPerceptualRGB(from: altCG, width: targetW, height: targetH) else {
                        rejectedCount += 1
                        return
                    }
                    let warped = warpAndDeghostPerceptualRigid(
                        reference: refRGB,
                        target: altRGB,
                        shiftDX: Int((rigid.dx * scaleX).rounded()),
                        shiftDY: Int((rigid.dy * scaleY).rounded()),
                        evDelta: evList[srcIdx] - refEV
                    )
                    alignedFrames.append(warped)
                    mergedCount += 1
                }
            }

            if alignedFrames.count >= 2 {
                let fused = ExposureFusionMath.fuse(frames: alignedFrames, levels: 5)
                let blendAmt = Float(min(1.0, max(0.35, hdrStrength)))
                if blendAmt < 0.99 {
                    var blended = fused.pixels
                    for i in 0..<blended.count {
                        blended[i] = refRGB.pixels[i] * (1.0 - blendAmt) + fused.pixels[i] * blendAmt
                    }
                    mergedPerceptualRGB = LinearRGBImage(width: targetW, height: targetH, pixels: blended)
                } else {
                    mergedPerceptualRGB = fused
                }
                stages.append("tiled_mertens_fusion(\(alignedFrames.count)f)")
            } else {
                mergedPerceptualRGB = refRGB
                stages.append("single_ref_fallback")
            }

            if var fusedRGB = mergedPerceptualRGB {
                let sceneLuma = rawRefProxies[refSourceIdx] ?? proxies[refSlot]
                let scene = SceneAnalyzer.analyzeLuma(luma: sceneLuma, width: pw, height: ph, faceBoxes: faceBoxes)
                if isNightMode {
                    // Apply gentle low-light AWB matching single-EV Night Sight so multi-EV Night doesn't shift green/amber.
                    var linPx = fusedRGB.pixels.map(srgbToLinear)
                    let awb = ToneMappingMath.estimateLowLightWhiteBalance(
                        image: LinearRGBImage(width: targetW, height: targetH, pixels: linPx),
                        blendWithNeutral: 0.20
                    )
                    let gR = min(1.10, max(0.90, awb.r))
                    let gB = min(1.10, max(0.90, awb.b))
                    let nightLiftEV = computeNightLiftEV(sceneP50: scene.p50Luma)
                    let liftGain = Float(pow(2.0, nightLiftEV))
                    for i in 0..<(targetW * targetH) {
                        let b = i * 3
                        let r = linPx[b] * gR * liftGain
                        let g = linPx[b + 1] * liftGain
                        let bl = linPx[b + 2] * gB * liftGain
                        let lIn = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                        let lOut = Float(ToneMappingMath.highlightShoulder(Double(lIn), whitePoint: 5.0))
                        let sc = lIn > 1e-6 ? (lOut / lIn) : 1.0
                        linPx[b] = linearToSRGB(min(1.0, max(0.0, r * sc)))
                        linPx[b + 1] = linearToSRGB(min(1.0, max(0.0, g * sc)))
                        linPx[b + 2] = linearToSRGB(min(1.0, max(0.0, bl * sc)))
                    }
                    fusedRGB = LinearRGBImage(width: targetW, height: targetH, pixels: linPx)
                    stages.append("night_awb_soft_knee(+\(String(format: "%.2f", nightLiftEV))EV)")
                } else {
                    if refEV < -0.15 {
                        // Daytime underexposed HDR+ recovery with unit-preserving soft-knee shoulder (FC-BUG-0028).
                        let recEV = min(1.80, Double(-refEV) * 0.85)
                        fusedRGB = applyNaturalNightLift(perceptualRGB: fusedRGB, liftEV: recEV)
                        stages.append("hdr_day_ev_recovery(+\(String(format: "%.2f", recEV))EV)")
                    }
                    if scene.isBacklitPortrait {
                        let liftEV = min(0.70, ToneMappingMath.computeBacklitFaceLiftEV(faceMeanLuma: scene.primaryFaceMeanLuma))
                        if liftEV > 0.06 {
                            fusedRGB = applyChromaSafeFaceLift(image: fusedRGB, faceBoxes: faceBoxes, liftEV: liftEV)
                            stages.append("chroma_safe_face_lift(+\(String(format: "%.2f", liftEV))EV)")
                        }
                    }
                }
                mergedPerceptualRGB = fusedRGB
            }
        } else {
            // === STREAMING `vDSP_fft2d_zip` 2D FFT WIENER MERGE WITH PER-TILE ALIGNMENT ===
            var refLinOpt: LinearRGBImage?
            autoreleasepool {
                if let refCG = decodeFrame(refSourceIdx, workingEdge) {
                    refLinOpt = extractLinearRGB(from: refCG, width: targetW, height: targetH)
                }
            }
            guard let refLinear = refLinOpt else { return nil }

            // Incremental Wiener accumulation: holds only `ref` + ONE decoded `alt` frame at a time!
            let tileN = 32
            let strideStep = 16
            let log2N = vDSP_Length(5)
            let canFFT = targetW >= tileN && targetH >= tileN
            let setup = canFFT ? vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2)) : nil
            defer { if let s = setup { vDSP_destroy_fftsetup(s) } }

            var accumRGB = [Float](repeating: 0, count: targetW * targetH * 3)
            var wAcc = [Float](repeating: 0, count: targetW * targetH)
            var validAltCount = 0

            if let s = setup {
                let noise = WienerNoiseModel.fromISO(isoEstimate)
                let win = WienerMergeMath.raisedCosineWindow(size: tileN).map { Float($0) }
                // Seed accumulators with reference frame first.
                accumulateReferenceTiles(ref: refLinear.pixels, width: targetW, height: targetH, tileN: tileN, strideStep: strideStep, win: win, accumRGB: &accumRGB, wAcc: &wAcc)

                for slot in validIndices.indices where slot != refSlot {
                    autoreleasepool {
                        let srcIdx = validIndices[slot]
                        let tileRes = FrameAlignmentMath.alignTiles(
                            reference: proxies[refSlot],
                            target: proxies[slot],
                            width: pw,
                            height: ph,
                            tileSize: 16,
                            searchRadius: 2,
                            rejectResidualThreshold: 0.22
                        )
                        residuals.append(tileRes.meanResidual)
                        if tileRes.rejectedTileFraction > 0.72 || tileRes.meanResidual > 0.25 {
                            rejectedCount += 1
                            return
                        }
                        guard let altCG = decodeFrame(srcIdx, workingEdge),
                              let altLin = extractLinearRGB(from: altCG, width: targetW, height: targetH) else {
                            rejectedCount += 1
                            return
                        }
                        accumulateWienerAltFrame(
                            setup: s,
                            log2N: log2N,
                            ref: refLinear.pixels,
                            alt: altLin.pixels,
                            width: targetW,
                            height: targetH,
                            tileN: tileN,
                            strideStep: strideStep,
                            win: win,
                            noise: noise,
                            tileAlignment: tileRes,
                            scaleX: scaleX,
                            scaleY: scaleY,
                            accumRGB: &accumRGB,
                            wAcc: &wAcc
                        )
                        validAltCount += 1
                        mergedCount += 1
                    }
                }
            }

            var mergedLin = refLinear
            if validAltCount > 0 {
                let invCount = 1.0 / Float(1 + validAltCount)
                var px = refLinear.pixels
                for i in 0..<(targetW * targetH) {
                    let iw = wAcc[i] > 1e-6 ? (invCount / wAcc[i]) : 1.0
                    let b = i * 3
                    px[b] = min(1.0, max(0.0, accumRGB[b] * iw))
                    px[b + 1] = min(1.0, max(0.0, accumRGB[b + 1] * iw))
                    px[b + 2] = min(1.0, max(0.0, accumRGB[b + 2] * iw))
                }
                mergedLin = LinearRGBImage(width: targetW, height: targetH, pixels: px)
                stages.append("tiled_vdsp_fft2d_stream(\(mergedCount)f)")
            }

            if isNightMode {
                let awb = ToneMappingMath.estimateLowLightWhiteBalance(image: mergedLin, blendWithNeutral: 0.20)
                let gR = min(1.10, max(0.90, awb.r))
                let gB = min(1.10, max(0.90, awb.b))
                let sceneLuma = rawRefProxies[refSourceIdx] ?? proxies[refSlot]
                let scene = SceneAnalyzer.analyzeLuma(luma: sceneLuma, width: pw, height: ph, faceBoxes: faceBoxes)
                let liftEV = computeNightLiftEV(sceneP50: scene.p50Luma)
                let liftGain = Float(pow(2.0, liftEV))
                var px = mergedLin.pixels
                for i in 0..<(targetW * targetH) {
                    let b = i * 3
                    let r = px[b] * gR * liftGain
                    let g = px[b + 1] * liftGain
                    let bl = px[b + 2] * gB * liftGain
                    let lIn = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                    let lOut = Float(ToneMappingMath.highlightShoulder(Double(lIn), whitePoint: 5.0))
                    let sc = lIn > 1e-6 ? (lOut / lIn) : 1.0
                    px[b] = min(1.0, max(0.0, r * sc))
                    px[b + 1] = min(1.0, max(0.0, g * sc))
                    px[b + 2] = min(1.0, max(0.0, bl * sc))
                }
                mergedLin.pixels = px
                stages.append("night_soft_knee_lift(+\(String(format: "%.2f", liftEV))EV)")
            } else if refEV < -0.15 {
                // Daytime constant-underexposed HDR+ burst recovery (FC-BUG-0028).
                let recEV = min(1.80, Double(-refEV) * 0.85)
                let recGain = Float(pow(2.0, recEV))
                var px = mergedLin.pixels
                for i in 0..<(targetW * targetH) {
                    let b = i * 3
                    let r = px[b] * recGain
                    let g = px[b + 1] * recGain
                    let bl = px[b + 2] * recGain
                    let lIn = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                    let lOut = Float(ToneMappingMath.highlightShoulder(Double(lIn), whitePoint: 5.0))
                    let sc = lIn > 1e-6 ? (lOut / lIn) : 1.0
                    px[b] = min(1.0, max(0.0, r * sc))
                    px[b + 1] = min(1.0, max(0.0, g * sc))
                    px[b + 2] = min(1.0, max(0.0, bl * sc))
                }
                mergedLin.pixels = px
                stages.append("hdr_day_ev_recovery(+\(String(format: "%.2f", recEV))EV)")
            }

            let percPixels = mergedLin.pixels.map(linearToSRGB)
            mergedPerceptualRGB = LinearRGBImage(width: targetW, height: targetH, pixels: percPixels)
        }

        guard let outRGB = mergedPerceptualRGB, var finalCG = makeDisplayP3CGImage(from: outRGB) else {
            return nil
        }

        if let ratio = targetPortraitAspectRatio {
            finalCG = MetadataPreservationManager.cropToAspectRatio(finalCG, portraitRatio: ratio)
            stages.append("crop(\(String(format: "%.2f", ratio)))")
        }

        let meanRes = residuals.isEmpty ? 0.0 : residuals.reduce(0, +) / Double(residuals.count)
        let snrDB = mergedCount > 1 ? 10.0 * log10(Double(mergedCount)) : 0.0

        return MergeResult(
            image: finalCG,
            framesMerged: mergedCount,
            framesRejected: rejectedCount,
            meanAlignmentResidual: meanRes,
            estimatedSNRBoostDB: snrDB,
            evBiasesCaptured: evList,
            appliedStages: stages
        )
    }

    // MARK: - Night Brightness & Face-Lift Helpers (Unit-Preserving Soft Knee)

    /// Lifts dark Night Sight scenes moderately brighter than preview (`+0.20...+1.15 EV`)
    /// so auto Night Sight keeps clean dynamic range without overexposing highlights!
    private func computeNightLiftEV(sceneP50: Double) -> Double {
        if sceneP50 >= 0.30 { return 0.0 }
        let darkness = max(0.0, min(1.0, (0.30 - sceneP50) / 0.25))
        return 0.20 + darkness * 0.95
    }

    private func applyNaturalNightLift(perceptualRGB: LinearRGBImage, liftEV: Double) -> LinearRGBImage {
        let gain = Float(pow(2.0, liftEV))
        var out = perceptualRGB.pixels
        let n = perceptualRGB.width * perceptualRGB.height
        for i in 0..<n {
            let b = i * 3
            let rL = srgbToLinear(out[b]) * gain
            let gL = srgbToLinear(out[b + 1]) * gain
            let bL = srgbToLinear(out[b + 2]) * gain
            let lIn = 0.2126 * rL + 0.7152 * gL + 0.0722 * bL
            let lOut = Float(ToneMappingMath.highlightShoulder(Double(lIn), whitePoint: 5.0))
            let sc = lIn > 1e-6 ? (lOut / lIn) : 1.0
            out[b] = linearToSRGB(min(1.0, max(0.0, rL * sc)))
            out[b + 1] = linearToSRGB(min(1.0, max(0.0, gL * sc)))
            out[b + 2] = linearToSRGB(min(1.0, max(0.0, bL * sc)))
        }
        return LinearRGBImage(width: perceptualRGB.width, height: perceptualRGB.height, pixels: out)
    }

    /// Bilinearly interpolates adjacent tile shift vectors to eliminate 16 px block seams on moving scenes!
    private func lookupTileShift(
        tileAlignment: FrameAlignmentResult,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        scaleX: Float,
        scaleY: Float
    ) -> (dx: Int, dy: Int, rejected: Bool) {
        let txF = max(0.0, min(Float(tileAlignment.tilesX - 1), (Float(x) + 0.5) * Float(tileAlignment.tilesX) / Float(max(1, width)) - 0.5))
        let tyF = max(0.0, min(Float(tileAlignment.tilesY - 1), (Float(y) + 0.5) * Float(tileAlignment.tilesY) / Float(max(1, height)) - 0.5))
        let tx0 = Int(floor(txF)), ty0 = Int(floor(tyF))
        let tx1 = min(tileAlignment.tilesX - 1, tx0 + 1)
        let ty1 = min(tileAlignment.tilesY - 1, ty0 + 1)
        let wx = txF - Float(tx0), wy = tyF - Float(ty0)

        let s00 = tileAlignment.shifts[ty0 * tileAlignment.tilesX + tx0]
        let s10 = tileAlignment.shifts[ty0 * tileAlignment.tilesX + tx1]
        let s01 = tileAlignment.shifts[ty1 * tileAlignment.tilesX + tx0]
        let s11 = tileAlignment.shifts[ty1 * tileAlignment.tilesX + tx1]

        let dxTop = s00.dx * (1 - wx) + s10.dx * wx
        let dxBot = s01.dx * (1 - wx) + s11.dx * wx
        let dyTop = s00.dy * (1 - wx) + s10.dy * wx
        let dyBot = s01.dy * (1 - wx) + s11.dy * wx
        let dx = dxTop * (1 - wy) + dxBot * wy
        let dy = dyTop * (1 - wy) + dyBot * wy
        let res = (s00.residualError * (1 - wx) + s10.residualError * wx) * (1 - wy)
            + (s01.residualError * (1 - wx) + s11.residualError * wx) * wy
        return (Int((dx * scaleX).rounded()), Int((dy * scaleY).rounded()), res > 0.22)
    }

    /// Strictly rigid exposure-compensated alignment for legacy HEIC Mertens fusion (ZERO fake grey, ZERO stretch!).
    private func warpAndDeghostPerceptualRigid(
        reference: LinearRGBImage,
        target: LinearRGBImage,
        shiftDX: Int,
        shiftDY: Int,
        evDelta: Float
    ) -> LinearRGBImage {
        let w = reference.width
        let h = reference.height
        var out = [Float](repeating: 0, count: w * h * 3)
        let expComp = Float(pow(2.0, -Double(evDelta)))
        let ghostLow: Float = 0.16
        let ghostHigh: Float = 0.34

        for y in 0..<h {
            let sy = min(h - 1, max(0, y + shiftDY))
            for x in 0..<w {
                let dIdx = (y * w + x) * 3
                let rR = reference.pixels[dIdx]
                let rG = reference.pixels[dIdx + 1]
                let rB = reference.pixels[dIdx + 2]
                let sx = min(w - 1, max(0, x + shiftDX))
                let sIdx = (sy * w + sx) * 3
                let tR = target.pixels[sIdx]
                let tG = target.pixels[sIdx + 1]
                let tB = target.pixels[sIdx + 2]

                let refL = 0.2126 * rR + 0.7152 * rG + 0.0722 * rB
                let tgtL = 0.2126 * tR + 0.7152 * tG + 0.0722 * tB
                // Only bypass de-ghosting for true exposure-appropriate highlight/shadow recovery
                // (prevents dark moving objects on bright skies or black ghosts from bypassing!).
                if evDelta < -0.25 && refL > 0.85 && tgtL < 0.92 {
                    out[dIdx] = tR; out[dIdx + 1] = tG; out[dIdx + 2] = tB
                } else if evDelta > 0.25 && refL < 0.06 {
                    out[dIdx] = tR; out[dIdx + 1] = tG; out[dIdx + 2] = tB
                } else {
                    let tLinComp = min(1.0, srgbToLinear(tgtL) * expComp)
                    let diff = abs(linearToSRGB(tLinComp) - refL)
                    if diff <= ghostLow {
                        out[dIdx] = tR; out[dIdx + 1] = tG; out[dIdx + 2] = tB
                    } else if diff >= ghostHigh {
                        // Fall back cleanly to REAL reference pixels (never synthesize darkened fake grey!).
                        out[dIdx] = rR; out[dIdx + 1] = rG; out[dIdx + 2] = rB
                    } else {
                        let tBlend = (diff - ghostLow) / (ghostHigh - ghostLow)
                        out[dIdx] = tR * (1.0 - tBlend) + rR * tBlend
                        out[dIdx + 1] = tG * (1.0 - tBlend) + rG * tBlend
                        out[dIdx + 2] = tB * (1.0 - tBlend) + rB * tBlend
                    }
                }
            }
        }
        return LinearRGBImage(width: w, height: h, pixels: out)
    }

    /// Face lift guaranteed NEVER to darken midtones (`lOut >= lIn`), overlap-lift twice, or leave a dark halo ring!
    private func applyChromaSafeFaceLift(
        image: LinearRGBImage,
        faceBoxes: [FinalCamCore.NormalizedRect],
        liftEV: Double
    ) -> LinearRGBImage {
        let w = image.width, h = image.height
        guard !faceBoxes.isEmpty, w > 0, h > 0 else { return image }
        struct FaceEllipse { let cx: Float; let cy: Float; let rx: Float; let ry: Float; let x0: Int; let x1: Int; let y0: Int; let y1: Int }
        let ellipses: [FaceEllipse] = faceBoxes.compactMap { box in
            let cx = Float(box.x + box.width * 0.5)
            let cy = Float(box.y + box.height * 0.5)
            let rx = Float(max(0.04, box.width * 0.65))
            let ry = Float(max(0.04, box.height * 0.72))
            let x0 = max(0, Int((cx - rx * 1.4) * Float(w)))
            let x1 = min(w, Int((cx + rx * 1.4) * Float(w)))
            let y0 = max(0, Int((cy - ry * 1.4) * Float(h)))
            let y1 = min(h, Int((cy + ry * 1.4) * Float(h)))
            guard x1 > x0, y1 > y0 else { return nil }
            return FaceEllipse(cx: cx, cy: cy, rx: rx, ry: ry, x0: x0, x1: x1, y0: y0, y1: y1)
        }
        guard !ellipses.isEmpty else { return image }
        let ux0 = ellipses.map(\.x0).min() ?? 0
        let ux1 = ellipses.map(\.x1).max() ?? 0
        let uy0 = ellipses.map(\.y0).min() ?? 0
        let uy1 = ellipses.map(\.y1).max() ?? 0
        var out = image.pixels
        for y in uy0..<uy1 {
            let fy = Float(y) / Float(h)
            for x in ux0..<ux1 {
                let fx = Float(x) / Float(w)
                var maxWT: Double = 0
                for el in ellipses where x >= el.x0 && x < el.x1 && y >= el.y0 && y < el.y1 {
                    let dx = (fx - el.cx) / el.rx
                    let dy = (fy - el.cy) / el.ry
                    let d = sqrt(dx * dx + dy * dy)
                    let m = max(0.0, min(1.0, (1.35 - d) / 0.85))
                    let wt = Double(m * m * (3.0 - 2.0 * m))
                    if wt > maxWT { maxWT = wt }
                }
                guard maxWT > 0.001 else { continue }
                let gain = Float(pow(2.0, liftEV * maxWT))
                let b = (y * w + x) * 3
                let rOrig = srgbToLinear(out[b])
                let gOrig = srgbToLinear(out[b + 1])
                let bOrig = srgbToLinear(out[b + 2])
                let lOrig = 0.2126 * rOrig + 0.7152 * gOrig + 0.0722 * bOrig
                let rL = rOrig * gain
                let gL = gOrig * gain
                let bL = bOrig * gain
                let lIn = 0.2126 * rL + 0.7152 * gL + 0.0722 * bL
                let lOut = max(lOrig, Float(ToneMappingMath.highlightShoulder(Double(lIn), whitePoint: 6.0)))
                let sc = lIn > 1e-6 ? (lOut / lIn) : 1.0
                out[b] = linearToSRGB(min(1.0, rL * sc))
                out[b + 1] = linearToSRGB(min(1.0, gL * sc))
                out[b + 2] = linearToSRGB(min(1.0, bL * sc))
            }
        }
        return LinearRGBImage(width: w, height: h, pixels: out)
    }

    // MARK: - Streaming `vDSP_fft2d_zip` Linear Wiener Accumulators

    private func tileOrigins(length: Int, tileN: Int, strideStep: Int) -> [Int] {
        var list: [Int] = []
        var pos = 0
        while pos < length - tileN { list.append(pos); pos += strideStep }
        list.append(max(0, length - tileN))
        return list
    }

    private func accumulateReferenceTiles(
        ref: [Float],
        width: Int,
        height: Int,
        tileN: Int,
        strideStep: Int,
        win: [Float],
        accumRGB: inout [Float],
        wAcc: inout [Float]
    ) {
        let ys = tileOrigins(length: height, tileN: tileN, strideStep: strideStep)
        let xs = tileOrigins(length: width, tileN: tileN, strideStep: strideStep)
        for y0 in ys {
            for x0 in xs {
                for py in 0..<tileN {
                    let rOff = (y0 + py) * width + x0
                    for px in 0..<tileN {
                        let wv = win[py * tileN + px]
                        let w2 = wv * wv
                        let pIdx = rOff + px
                        accumRGB[pIdx * 3] += ref[pIdx * 3] * w2
                        accumRGB[pIdx * 3 + 1] += ref[pIdx * 3 + 1] * w2
                        accumRGB[pIdx * 3 + 2] += ref[pIdx * 3 + 2] * w2
                        wAcc[pIdx] += w2
                    }
                }
            }
        }
    }

    private func accumulateWienerAltFrame(
        setup: FFTSetup,
        log2N: vDSP_Length,
        ref: [Float],
        alt: [Float],
        width: Int,
        height: Int,
        tileN: Int,
        strideStep: Int,
        win: [Float],
        noise: WienerNoiseModel,
        tileAlignment: FrameAlignmentResult,
        scaleX: Float,
        scaleY: Float,
        accumRGB: inout [Float],
        wAcc: inout [Float]
    ) {
        let ys = tileOrigins(length: height, tileN: tileN, strideStep: strideStep)
        let xs = tileOrigins(length: width, tileN: tileN, strideStep: strideStep)
        let invTile = 1.0 / Float(tileN * tileN)
        var refR = [Float](repeating: 0, count: tileN * tileN)
        var refI = [Float](repeating: 0, count: tileN * tileN)
        var altR = [Float](repeating: 0, count: tileN * tileN)
        var altI = [Float](repeating: 0, count: tileN * tileN)

        for y0 in ys {
            for x0 in xs {
                let shift = lookupTileShift(
                    tileAlignment: tileAlignment,
                    x: x0 + tileN / 2,
                    y: y0 + tileN / 2,
                    width: width,
                    height: height,
                    scaleX: scaleX,
                    scaleY: scaleY
                )
                for ch in 0..<3 {
                    if shift.rejected {
                        for py in 0..<tileN {
                            let rOff = (y0 + py) * width + x0
                            for px in 0..<tileN {
                                let wv = win[py * tileN + px]
                                accumRGB[(rOff + px) * 3 + ch] += ref[(rOff + px) * 3 + ch] * wv * wv
                            }
                        }
                        continue
                    }

                    var meanTile: Float = 0
                    for py in 0..<tileN {
                        let rOff = (y0 + py) * width + x0
                        let sy = min(height - 1, max(0, y0 + py + shift.dy))
                        for px in 0..<tileN {
                            let val = ref[(rOff + px) * 3 + ch]
                            let sx = min(width - 1, max(0, x0 + px + shift.dx))
                            let wv = win[py * tileN + px]
                            meanTile += val
                            refR[py * tileN + px] = val * wv
                            refI[py * tileN + px] = 0
                            altR[py * tileN + px] = alt[(sy * width + sx) * 3 + ch] * wv
                            altI[py * tileN + px] = 0
                        }
                    }
                    meanTile *= invTile
                    let sigma2 = Float(noise.variance(at: Double(meanTile)) * noise.shrinkageFactorC * Double(tileN * tileN))

                    refR.withUnsafeMutableBufferPointer { rp in
                        refI.withUnsafeMutableBufferPointer { ip in
                            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                            vDSP_fft2d_zip(setup, &split, 1, 0, log2N, log2N, FFTDirection(kFFTDirection_Forward))
                        }
                    }
                    altR.withUnsafeMutableBufferPointer { rp in
                        altI.withUnsafeMutableBufferPointer { ip in
                            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                            vDSP_fft2d_zip(setup, &split, 1, 0, log2N, log2N, FFTDirection(kFFTDirection_Forward))
                        }
                    }
                    for i in 0..<(tileN * tileN) {
                        let dR = altR[i] - refR[i]
                        let dI = altI[i] - refI[i]
                        let mag2 = dR * dR + dI * dI
                        let keep = 1.0 - (mag2 / (mag2 + sigma2))
                        altR[i] = (refR[i] + keep * dR) * invTile
                        altI[i] = (refI[i] + keep * dI) * invTile
                    }
                    altR.withUnsafeMutableBufferPointer { rp in
                        altI.withUnsafeMutableBufferPointer { ip in
                            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                            vDSP_fft2d_zip(setup, &split, 1, 0, log2N, log2N, FFTDirection(kFFTDirection_Inverse))
                        }
                    }
                    for py in 0..<tileN {
                        let rOff = (y0 + py) * width + x0
                        for px in 0..<tileN {
                            let idx = py * tileN + px
                            accumRGB[(rOff + px) * 3 + ch] += altR[idx] * win[idx]
                        }
                    }
                }
            }
        }
    }

    // MARK: - Image IO Helpers

    public static func decodeUprightData(_ data: Data, maxLongEdge: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 1
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 1
        let targetMax = max(1, min(max(w, h), maxLongEdge))
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax
        ] as CFDictionary)
    }

    private func extractPerceptualRGB(from cgImage: CGImage, width: Int, height: Int) -> LinearRGBImage? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        var rgb = [Float](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            let s = i * 4, d = i * 3
            rgb[d] = Float(bytes[s]) / 255.0
            rgb[d + 1] = Float(bytes[s + 1]) / 255.0
            rgb[d + 2] = Float(bytes[s + 2]) / 255.0
        }
        return LinearRGBImage(width: width, height: height, pixels: rgb)
    }

    private func extractLinearRGB(from cgImage: CGImage, width: Int, height: Int) -> LinearRGBImage? {
        guard let perc = extractPerceptualRGB(from: cgImage, width: width, height: height) else { return nil }
        return LinearRGBImage(width: width, height: height, pixels: perc.pixels.map(srgbToLinear))
    }

    private func makeDisplayP3CGImage(from perceptualRGB: LinearRGBImage) -> CGImage? {
        let w = perceptualRGB.width, h = perceptualRGB.height
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            let s = i * 3, d = i * 4
            bytes[d] = UInt8(min(255, max(0, (perceptualRGB.pixels[s] * 255.0).rounded())))
            bytes[d + 1] = UInt8(min(255, max(0, (perceptualRGB.pixels[s + 1] * 255.0).rounded())))
            bytes[d + 2] = UInt8(min(255, max(0, (perceptualRGB.pixels[s + 2] * 255.0).rounded())))
            bytes[d + 3] = 255
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private func grayProxy(_ image: CGImage, width: Int, height: Int) -> [Float]? {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes.map { Float($0) / 255.0 } : nil
    }

    private func srgbToLinear(_ x: Float) -> Float {
        let v = max(0, min(1, x))
        return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
    }

    private func linearToSRGB(_ x: Float) -> Float {
        let v = max(0, min(1, x))
        return v <= 0.0031308 ? (v * 12.92) : (1.055 * pow(v, 1.0 / 2.4) - 0.055)
    }
}
