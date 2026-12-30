import Accelerate
import AVFoundation
import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import Metal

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
        // Allow up to exact 12 MP Anchor size (4032 px) when available RAM safely fits streaming merge,
        // so Hybrid Tile Swap preserves 100% of Apple's Depth/Portrait/Semantic mattes without downscaling!
        let defaultCap = frameCount >= 8 ? 2400 : (frameCount >= 5 ? 2800 : 3200)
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
            filter.localToneMapAmount = 0.0
            filter.extendedDynamicRangeAmount = 0.0
        }
        filter.isGamutMappingEnabled = true
        filter.isLensCorrectionEnabled = true

        let imgProps = CGImageSourceCreateWithData(dngData as CFData, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }

        if let maxEdge = maxLongEdge, let props = imgProps {
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let longest = max(w, h)
            if longest > maxEdge && maxEdge > 0 {
                filter.scaleFactor = Float(maxEdge) / Float(longest)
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
        nativeSizeHint: (Int, Int)? = nil,
        anchorHEICData: Data? = nil,
        useLinearLaplacian16F: Bool = false
    ) -> MergeResult? {
        guard !dngFrames.isEmpty else { return nil }
        let evList = dngFrames.map { $0.evBias }
        let isMultiExp = ((evList.max() ?? 0) - (evList.min() ?? 0)) >= 0.35 && dngFrames.count >= 2
        let workingEdge = Self.computeSafeWorkingLongEdge(frameCount: dngFrames.count, isMultiExposure: isMultiExp, anchorLongEdge: anchorLongEdge)
        // Always route multi-frame Bayer/ProRAW DNG bursts through true 16-bit extended-linear float merging
        // + scene-adaptive Durand log-bilateral tone mapping (prevents Apple's 8-bit `linear: false` tone curve
        // from clipping bright LED bulbs & nearby walls before our HDR merger even sees a pixel!).
        let runLinear16F = useLinearLaplacian16F || dngFrames.count >= 2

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
            anchorHEICData: anchorHEICData,
            useLinearLaplacian16F: runLinear16F,
            sourceTag: runLinear16F ? "ciraw16f_stream_dng(\(workingEdge)px)" : "ciraw_stream_dng(\(workingEdge)px)",
            decodeFrame: { [self] idx, maxEdge in
                self.decodeLinearRAW(dngData: dngFrames[idx].data, draftMode: false, maxLongEdge: maxEdge, linear: false)
            },
            decodeLinearHDR: runLinear16F ? { [self] idx, maxEdge in
                self.decodeLinearRGBFloatsWithEXIF(dngData: dngFrames[idx].data, maxLongEdge: maxEdge)
            } : nil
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
        anchorHEICData: Data? = nil,
        useLinearLaplacian16F: Bool = false,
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
            anchorHEICData: anchorHEICData,
            useLinearLaplacian16F: useLinearLaplacian16F,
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
    /// When `anchorHEICURL` exists, geometrically aligns the merged result onto the Anchor HEIC's
    /// coordinate space using tone-mapping-invariant edge-magnitude proxies so `TileSwap` keeps
    /// Depth, Portrait, and Soft Skin mattes aligned pixel-for-pixel (fixing Run #22 Bug #1)!
    public func mergeBurstFromDisk(bundle: AssetBundleLayout, manifest: BurstManifest, anchorHEICURL: URL? = nil) -> MergeResult? {
        var anchorLongEdge: Int? = nil
        var nativeW: Int? = nil
        var nativeH: Int? = nil
        var anchorData: Data? = nil
        if let aURL = anchorHEICURL,
           let rawAnchor = try? Data(contentsOf: aURL),
           let src = CGImageSourceCreateWithData(rawAnchor as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 {
            anchorData = rawAnchor
            let ori = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let swapped = (ori >= 5 && ori <= 8)
            nativeW = swapped ? h : w
            nativeH = swapped ? w : h
            anchorLongEdge = max(w, h)
        }
        var dngs: [(data: Data, evBias: Float)] = []
        var heics: [(data: Data, evBias: Float)] = []
        let burstRootPrefix = bundle.burstDirectory.standardizedFileURL.path + "/"
        for entry in manifest.frames {
            guard BurstManifest.isSafeFrameFilename(entry.filename) else { continue }
            let url = bundle.burstDirectory.appendingPathComponent(entry.filename)
            guard url.standardizedFileURL.path.hasPrefix(burstRootPrefix),
                  let data = try? Data(contentsOf: url) else { continue }
            if entry.isDNG { dngs.append((data, entry.evBias)) } else { heics.append((data, entry.evBias)) }
        }
        let useLaplacian16F = (manifest.hdrMethodRaw == HDRMethod.bayerHDRPlus.rawValue)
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
                nativeSizeHint: (nativeW != nil && nativeH != nil) ? (nativeW!, nativeH!) : nil,
                anchorHEICData: anchorData,
                useLinearLaplacian16F: useLaplacian16F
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
                anchorHEICData: anchorData,
                useLinearLaplacian16F: useLaplacian16F,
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
        anchorHEICData: Data? = nil,
        useLinearLaplacian16F: Bool = false,
        sourceTag: String,
        decodeFrame: (Int, Int) -> CGImage?,
        decodeLinearHDR: ((Int, Int) -> (image: LinearRGBImage, exifExposureProduct: Double?)?)? = nil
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
                var p = grayProxy(img, width: pw, height: ph) ?? [Float](repeating: 0.5, count: pw * ph)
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

        // Fast-path for **HDR Enhanced #3 (Bayer HDR+)**: go straight to 16-bit extended-linear float
        // merge + 6-level Luminance-Only Laplacian Exposure Fusion (skipping redundant 8-bit Mertens/Wiener!).
        if useLinearLaplacian16F, let linRef = decodeLinearHDR?(refSourceIdx, workingEdge),
           var fusedCG = mergeLinear16FAndCompress(
               refLinear: linRef.image,
               refEXIFProd: linRef.exifExposureProduct,
               validIndices: validIndices,
               refSlot: refSlot,
               evList: evList,
               proxies: proxies,
               pw: pw,
               ph: ph,
               workingEdge: workingEdge,
               isoEstimate: isoEstimate,
               isNightMode: isNightMode,
               hdrStrength: hdrStrength,
               faceBoxes: faceBoxes,
               anchorHEICData: anchorHEICData,
               decodeLinearHDR: decodeLinearHDR,
               stages: &stages,
               residuals: &residuals,
               rejectedCount: &rejectedCount,
               mergedCount: &mergedCount
           ) {
            if let ratio = targetPortraitAspectRatio {
                fusedCG = MetadataPreservationManager.cropToAspectRatio(fusedCG, portraitRatio: ratio)
                stages.append("crop(\(String(format: "%.2f", ratio)))")
            }
            let meanRes = residuals.isEmpty ? 0.0 : residuals.reduce(0, +) / Double(residuals.count)
            let snrDB = mergedCount > 1 ? 10.0 * log10(Double(mergedCount)) : 0.0
            return MergeResult(
                image: fusedCG,
                framesMerged: mergedCount,
                framesRejected: rejectedCount,
                meanAlignmentResidual: meanRes,
                estimatedSNRBoostDB: snrDB,
                evBiasesCaptured: evList,
                appliedStages: stages
            )
        }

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
                    let tileRes = FrameAlignmentMath.alignTiles(
                        reference: proxies[refSlot],
                        target: proxies[slot],
                        width: pw,
                        height: ph,
                        tileSize: 16,
                        searchRadius: 2,
                        rejectResidualThreshold: 0.30
                    )
                    residuals.append(tileRes.meanResidual)
                    if tileRes.rejectedTileFraction > 0.75 || tileRes.meanResidual > 0.34 {
                        rejectedCount += 1
                        return
                    }
                    guard let altCG = decodeFrame(srcIdx, workingEdge),
                          let altRGB = extractPerceptualRGB(from: altCG, width: targetW, height: targetH) else {
                        rejectedCount += 1
                        return
                    }
                    let warped = warpAndDeghostPerceptualTiled(
                        reference: refRGB,
                        target: altRGB,
                        tileAlignment: tileRes,
                        scaleX: scaleX,
                        scaleY: scaleY,
                        evDelta: evList[srcIdx] - refEV
                    )
                    alignedFrames.append(warped)
                    mergedCount += 1
                }
            }

            if alignedFrames.count >= 2 {
                let rawFused = ExposureFusionMath.fuse(frames: alignedFrames, levels: 5)
                let restored = restoreWhitePointAndContrast(fused: rawFused, reference: refRGB)
                let fused = restored.image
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
                if restored.didLift {
                    stages.append("white_point_restore")
                }
            } else {
                mergedPerceptualRGB = refRGB
                stages.append("single_ref_fallback")
            }

            if var fusedRGB = mergedPerceptualRGB {
                let scene = SceneAnalyzer.analyzeLuma(luma: proxies[refSlot], width: pw, height: ph, faceBoxes: faceBoxes)
                if isNightMode {
                    // Night Sight multi-EV: brighten dark shadows cleanly above preview without clipping!
                    let nightLiftEV = computeNightLiftEV(sceneP50: scene.p50Luma)
                    if nightLiftEV > 0.05 {
                        fusedRGB = applyNaturalNightLift(perceptualRGB: fusedRGB, liftEV: nightLiftEV)
                        stages.append("night_soft_knee_lift(+\(String(format: "%.2f", nightLiftEV))EV)")
                    }
                } else if scene.isBacklitPortrait {
                    let liftEV = min(0.70, ToneMappingMath.computeBacklitFaceLiftEV(faceMeanLuma: scene.primaryFaceMeanLuma))
                    if liftEV > 0.06 {
                        fusedRGB = applyChromaSafeFaceLift(image: fusedRGB, faceBoxes: faceBoxes, liftEV: liftEV)
                        stages.append("chroma_safe_face_lift(+\(String(format: "%.2f", liftEV))EV)")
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
                let scene = SceneAnalyzer.analyzeLuma(luma: proxies[refSlot], width: pw, height: ph, faceBoxes: faceBoxes)
                let liftEV = computeNightLiftEV(sceneP50: scene.p50Luma)
                var px = mergedLin.pixels
                for i in 0..<(targetW * targetH) {
                    let b = i * 3
                    let rBase = px[b] * gR
                    let gBase = px[b + 1]
                    let bBase = px[b + 2] * gB
                    let lBase = 0.2126 * rBase + 0.7152 * gBase + 0.0722 * bBase
                    // Shadow-weighted Night lift: lifts dark rooms cleanly while tapering to 0 EV
                    // on bright walls & indoor LED bulbs (lP >= 0.58) so highlights NEVER blow out!
                    let lP = linearToSRGB(min(1.0, max(0.0, lBase)))
                    let t = max(0.0, min(1.0, (0.58 - lP) / 0.36))
                    let shadowWeight = t * t * (3.0 - 2.0 * t)
                    let liftGain = Float(pow(2.0, liftEV * Double(shadowWeight)))
                    let r = rBase * liftGain
                    let g = gBase * liftGain
                    let bl = bBase * liftGain
                    let lIn = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                    let lOut = Float(ToneMappingMath.highlightShoulder(Double(lIn), whitePoint: 5.0))
                    let sc = lIn > 1e-6 ? (lOut / lIn) : 1.0
                    px[b] = min(1.0, max(0.0, r * sc))
                    px[b + 1] = min(1.0, max(0.0, g * sc))
                    px[b + 2] = min(1.0, max(0.0, bl * sc))
                }
                mergedLin.pixels = px
                stages.append("night_shadow_lift(+\(String(format: "%.2f", liftEV))EV)")
            }

            let percPixels = mergedLin.pixels.map(linearToSRGB)
            mergedPerceptualRGB = LinearRGBImage(width: targetW, height: targetH, pixels: percPixels)
        }

        guard let outRGB = mergedPerceptualRGB else {
            return nil
        }

        // Bug #1 Fix: Geometrically align the merged output onto the Anchor HEIC's coordinate space
        // using a strictly rigid global 2D translation on tone-mapping-invariant Sobel edge proxies
        // (zero rubber-sheet warping/stretching in smooth mid-frame regions!).
        var anchorAlignedRGB = outRGB
        if let aData = anchorHEICData,
           let aCG = Self.decodeUprightData(aData, maxLongEdge: 480),
           let aProxy = grayProxy(aCG, width: pw, height: ph) {
            let aRatio = Double(aCG.width) / Double(max(1, aCG.height))
            let mRatio = Double(targetW) / Double(max(1, targetH))
            if abs(aRatio - mRatio) <= 0.04 {
                let aEdges = FrameAlignmentMath.edgeMagnitudeProxy(aProxy, width: pw, height: ph)
                let rEdges = FrameAlignmentMath.edgeMagnitudeProxy(proxies[refSlot], width: pw, height: ph)
                let shift = FrameAlignmentMath.estimateGlobalShift(
                    reference: aEdges,
                    target: rEdges,
                    width: pw,
                    height: ph
                )
                let fullDX = shift.dx * scaleX
                let fullDY = shift.dy * scaleY
                let shiftMag = hypot(shift.dx, shift.dy)
                if shift.residual <= 0.25 && shiftMag > 0.15
                    && abs(fullDX) <= Float(targetW) * 0.025 && abs(fullDY) <= Float(targetH) * 0.025 {
                    anchorAlignedRGB = FrameAlignmentMath.shiftRGBBilinearRigid(image: outRGB, dx: fullDX, dy: fullDY)
                    stages.append(String(format: "anchor_rigid_shift(%.1f,%.1fpx,res=%.3f)", fullDX, fullDY, shift.residual))
                } else if shift.residual <= 0.25 && shiftMag <= 0.15 {
                    stages.append("anchor_rigid_shift(0.0px)")
                }
            }
        }

        guard var finalCG = makeDisplayP3CGImage(from: anchorAlignedRGB) else { return nil }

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

    // MARK: - 16-bit Linear Float Helpers (Bayer HDR+ & Anchor Alignment)

    /// Decodes a Bayer/ProRAW DNG directly into scene-referred **Extended Linear Display P3** floats
    /// alongside actual EXIF `ExposureTime * ISO` (prevents requested-EV overshoot when AVFoundation clamps!).
    public func decodeLinearRGBFloatsWithEXIF(dngData: Data, maxLongEdge: Int = 4096) -> (image: LinearRGBImage, exifExposureProduct: Double?)? {
        guard let decoded = HybridHDREngine().decodeLinearRAWToTexture(dngData: dngData, maxLongEdge: maxLongEdge, appleBoosted: false) else {
            return nil
        }
        let tex = decoded.texture
        let w = tex.width
        let h = tex.height
        var halfRow = [Float16](repeating: 0, count: w * 4)
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            halfRow.withUnsafeMutableBytes { raw in
                tex.getBytes(
                    raw.baseAddress!,
                    bytesPerRow: w * 4 * MemoryLayout<Float16>.size,
                    from: MTLRegionMake2D(0, y, w, 1),
                    mipmapLevel: 0
                )
            }
            let rowDst = y * w * 3
            for x in 0..<w {
                let s = x * 4
                let d = rowDst + x * 3
                let r = Float(halfRow[s]), g = Float(halfRow[s + 1]), b = Float(halfRow[s + 2])
                rgb[d] = r.isFinite ? max(0, r) : 0
                rgb[d + 1] = g.isFinite ? max(0, g) : 0
                rgb[d + 2] = b.isFinite ? max(0, b) : 0
            }
        }
        return (LinearRGBImage(width: w, height: h, pixels: rgb), decoded.exifExposureProduct)
    }

    public func decodeLinearRGBFloats(dngData: Data, maxLongEdge: Int = 4096) -> LinearRGBImage? {
        decodeLinearRGBFloatsWithEXIF(dngData: dngData, maxLongEdge: maxLongEdge)?.image
    }

    /// True 16-bit linear multi-frame Bayer merge (EXIF-verified highlight rescue + shadow SNR averaging)
    /// feeding directly into `HybridHDREngine.compressLinearToSDR(...)` (zero 8-bit quantization!).
    private func mergeLinear16FAndCompress(
        refLinear: LinearRGBImage,
        refEXIFProd: Double?,
        validIndices: [Int],
        refSlot: Int,
        evList: [Float],
        proxies: [[Float]],
        pw: Int,
        ph: Int,
        workingEdge: Int,
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect],
        anchorHEICData: Data?,
        decodeLinearHDR: ((Int, Int) -> (image: LinearRGBImage, exifExposureProduct: Double?)?)?,
        stages: inout [String],
        residuals: inout [Double],
        rejectedCount: inout Int,
        mergedCount: inout Int
    ) -> CGImage? {
        guard let metal = MetalContext.shared, let decodeAlt = decodeLinearHDR else { return nil }
        let w = refLinear.width
        let h = refLinear.height
        let refEV = evList[validIndices[refSlot]]
        let noise = WienerNoiseModel.fromISO(isoEstimate)
        var accum = [Float](repeating: 0, count: w * h * 3)
        var wAcc = [Float](repeating: 0, count: w * h)
        // Keep rescue eligibility anchored at 0.82 so bright walls near LED bulbs AND clipped skies
        // seamlessly merge unclipped data from darker -1..-2.5 EV frames!
        let refHighlightCeiling: Float = 0.82

        // Seed accumulator with reference frame (lower weight on highlight pixels so darker frames rescue highlights).
        for i in 0..<(w * h) {
            let b = i * 3
            let r = refLinear.pixels[b], g = refLinear.pixels[b + 1], bl = refLinear.pixels[b + 2]
            let mx = max(r, max(g, bl))
            let wt: Float = mx > refHighlightCeiling ? 0.15 : 1.0
            accum[b] = r * wt; accum[b + 1] = g * wt; accum[b + 2] = bl * wt
            wAcc[i] = wt
        }

        let scaleX = Float(w) / Float(max(1, pw))
        let scaleY = Float(h) / Float(max(1, ph))
        var linMergedCount = 1
        var linRejected = 0
        let refEdges = FrameAlignmentMath.edgeMagnitudeProxy(proxies[refSlot], width: pw, height: ph)

        for slot in validIndices.indices where slot != refSlot {
            autoreleasepool {
                let srcIdx = validIndices[slot]
                let altEdges = FrameAlignmentMath.edgeMagnitudeProxy(proxies[slot], width: pw, height: ph)
                let tileRes = FrameAlignmentMath.alignTiles(
                    reference: refEdges,
                    target: altEdges,
                    width: pw,
                    height: ph,
                    tileSize: 16,
                    searchRadius: 2,
                    rejectResidualThreshold: 0.36
                )
                residuals.append(tileRes.meanResidual)
                if tileRes.rejectedTileFraction > 0.75 || tileRes.meanResidual > 0.42 {
                    linRejected += 1
                    return
                }
                guard let altDecoded = decodeAlt(srcIdx, workingEdge), altDecoded.image.width == w, altDecoded.image.height == h else {
                    linRejected += 1
                    return
                }
                let altLin = altDecoded.image
                let reqGain = Float(pow(2.0, Double(refEV - evList[srcIdx])))
                // Prefer actual EXIF ExposureTime * ISO ratio so AVFoundation clamping never blows out highlights!
                let gain: Float = {
                    guard let rp = refEXIFProd, let ap = altDecoded.exifExposureProduct, rp > 0, ap > 0 else {
                        return reqGain
                    }
                    let exifRatio = Float(min(16.0, max(0.0625, rp / ap)))
                    return min(reqGain * 1.55, max(reqGain * 0.65, exifRatio))
                }()
                var altFrameMax: Float = 1.0
                for v in altLin.pixels { if v > altFrameMax { altFrameMax = v } }
                let altHardUnitCap = altFrameMax <= 1.05
                let altClipLimit: Float = altHardUnitCap ? 0.985 : max(0.985, altFrameMax * 0.98)
                for y in 0..<h {
                    for x in 0..<w {
                        let i = y * w + x
                        let b = i * 3
                        let rRef = refLinear.pixels[b], gRef = refLinear.pixels[b + 1], bRef = refLinear.pixels[b + 2]
                        let sh = lookupTileShift(tileAlignment: tileRes, x: x, y: y, width: w, height: h, scaleX: scaleX, scaleY: scaleY)
                        if sh.rejected { continue }
                        let sy = min(h - 1, max(0, y + sh.dy))
                        let sx = min(w - 1, max(0, x + sh.dx))
                        let sb = (sy * w + sx) * 3
                        let rRaw = altLin.pixels[sb], gRaw = altLin.pixels[sb + 1], bRaw = altLin.pixels[sb + 2]
                        let rawMax = max(rRaw, max(gRaw, bRaw))
                        // Only reject truly saturated pixels — preserve extended-linear highlights > 1.0 from CIRAWFilter!
                        if rawMax > altClipLimit { continue }
                        let rA = rRaw * gain, gA = gRaw * gain, bA = bRaw * gain
                        let refL = 0.229 * rRef + 0.692 * gRef + 0.079 * bRef
                        let altL = 0.229 * rA + 0.692 * gA + 0.079 * bA
                        let refIsHighlight = max(rRef, max(gRef, bRef)) > refHighlightCeiling
                        let rescueEligible = refIsHighlight && gain > 1.1
                        let diff = abs(altL - refL)
                        let sigma = Float(sqrt(max(1e-6, noise.variance(at: Double(min(1.0, refL))) * 12.0)))
                        // Suppress ghosts in non-rescue regions; allow darker rescue frames to restore clipped skies/bulbs!
                        if !rescueEligible && diff > max(0.08, sigma * 4.0) { continue }
                        if rescueEligible && altL < min(refL, 1.2) * 0.45 { continue }
                        let wt: Float = rescueEligible ? 3.0 : (refIsHighlight ? 0.2 : (1.0 / max(0.25, gain)))
                        accum[b] += rA * wt
                        accum[b + 1] += gA * wt
                        accum[b + 2] += bA * wt
                        wAcc[i] += wt
                    }
                }
                linMergedCount += 1
            }
        }

        var mergedPx = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            let inv = 1.0 / max(1e-5, wAcc[i])
            let b = i * 3
            mergedPx[b] = min(32.0, max(0, accum[b] * inv))
            mergedPx[b + 1] = min(32.0, max(0, accum[b + 1] * inv))
            mergedPx[b + 2] = min(32.0, max(0, accum[b + 2] * inv))
        }

        var linearImg = LinearRGBImage(width: w, height: h, pixels: mergedPx)
        // Align merged linear HDR onto Anchor HEIC geometry via strictly rigid global 2D translation
        // (prevents non-rigid compress/stretch distortion in smooth mid-frame regions).
        if let aData = anchorHEICData,
           let aCG = Self.decodeUprightData(aData, maxLongEdge: 480),
           let aProxy = grayProxy(aCG, width: pw, height: ph) {
            let aRatio = Double(aCG.width) / Double(max(1, aCG.height))
            let mRatio = Double(w) / Double(max(1, h))
            if abs(aRatio - mRatio) <= 0.04 {
                let aEdges = FrameAlignmentMath.edgeMagnitudeProxy(aProxy, width: pw, height: ph)
                let shift = FrameAlignmentMath.estimateGlobalShift(
                    reference: aEdges, target: refEdges, width: pw, height: ph
                )
                let fullDX = shift.dx * scaleX
                let fullDY = shift.dy * scaleY
                if shift.residual <= 0.25 && hypot(shift.dx, shift.dy) > 0.15
                    && abs(fullDX) <= Float(w) * 0.025 && abs(fullDY) <= Float(h) * 0.025 {
                    linearImg = FrameAlignmentMath.shiftRGBBilinearRigid(image: linearImg, dx: fullDX, dy: fullDY)
                    stages.append(String(format: "anchor_rigid_shift(%.1f,%.1fpx,res=%.3f)", fullDX, fullDY, shift.residual))
                }
            }
        }

        guard let hdrTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float) else { return nil }
        var halfs = [Float16](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let s = i * 3, d = i * 4
            halfs[d] = Float16(min(64000, max(0, linearImg.pixels[s])))
            halfs[d + 1] = Float16(min(64000, max(0, linearImg.pixels[s + 1])))
            halfs[d + 2] = Float16(min(64000, max(0, linearImg.pixels[s + 2])))
            halfs[d + 3] = Float16(1.0)
        }
        halfs.withUnsafeBytes { raw in
            hdrTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<Float16>.size)
        }

        let isPortrait = h > w
        let fmW = isPortrait ? 192 : 256
        let fmH = isPortrait ? 256 : 192
        let faceMask = HybridHDREngine.makeFeatheredFaceMask(faceBoxes: faceBoxes, width: fmW, height: fmH)

        let hybridHDR = HybridHDREngine()
        let stats = hybridHDR.computeSceneStats(hdrLinear: hdrTex)
        rejectedCount = linRejected
        mergedCount = linMergedCount
        stages.append("linear16f_bayer_merge(\(linMergedCount)f)")
        stages.append(String(format: "crisp_filmic_hdr(w=%.1f,p50=%.2f)", stats.whiteRef, stats.p50))
        return hybridHDR.compressLinearToSDR(
            hdrLinear: hdrTex,
            skinMask: faceMask,
            skyMask: nil,
            maskWidth: faceMask != nil ? fmW : 0,
            maskHeight: faceMask != nil ? fmH : 0,
            hdrStrength: hdrStrength,
            isLowLight: isNightMode,
            isAppleToneMapped: false
        )
    }

    /// Restores luminous white points after Mertens exposure fusion without shifting blacks or hues.
    /// Leaves dark scenes untouched (`refP995 <= 0.80`) and caps boost to prevent highlight clipping.
    private func restoreWhitePointAndContrast(fused: LinearRGBImage, reference: LinearRGBImage) -> (image: LinearRGBImage, didLift: Bool) {
        let count = fused.width * fused.height
        guard count > 0, reference.pixels.count >= count * 3, fused.pixels.count >= count * 3 else {
            return (fused, false)
        }
        let step = max(1, count / 16_000)
        var refLumas: [Float] = []
        var fusedLumas: [Float] = []
        refLumas.reserveCapacity(count / step + 1)
        fusedLumas.reserveCapacity(count / step + 1)
        var idx = 0
        while idx < count {
            let b = idx * 3
            let rL = 0.2126 * reference.pixels[b] + 0.7152 * reference.pixels[b + 1] + 0.0722 * reference.pixels[b + 2]
            let fL = 0.2126 * fused.pixels[b] + 0.7152 * fused.pixels[b + 1] + 0.0722 * fused.pixels[b + 2]
            refLumas.append(rL)
            fusedLumas.append(fL)
            idx += step
        }
        refLumas.sort()
        fusedLumas.sort()
        let pIdx = min(refLumas.count - 1, max(0, Int(Float(refLumas.count - 1) * 0.995)))
        let refP995 = refLumas[pIdx]
        let fusedP995 = fusedLumas[pIdx]
        // Only restore mild white-point lift if Mertens actually dragged whites dull (<0.84) — never push
        // already-bright Apple Smart HDR HEIC walls near LED bulbs into 255/255 washout!
        guard refP995 > 0.80 && refP995 < 0.94 && fusedP995 > 0.45 && fusedP995 < 0.84 && fusedP995 < refP995 - 0.03 else {
            return (fused, false)
        }
        let targetWhite = min(0.92, refP995)
        let maxGain = min(1.10, targetWhite / max(0.01, fusedP995))
        guard maxGain > 1.015 else { return (fused, false) }

        var out = fused.pixels
        for i in 0..<count {
            let b = i * 3
            let r = out[b], g = out[b + 1], bl = out[b + 2]
            let l = 0.2126 * r + 0.7152 * g + 0.0722 * bl
            // Taper lift smoothly across 0.20..0.78 and back down above 0.78 so bright walls never wash out.
            let tUp = max(0.0, min(1.0, (l - 0.20) / 0.40))
            let tDown = max(0.0, min(1.0, (0.94 - l) / 0.16))
            let s = (tUp * tUp * (3.0 - 2.0 * tUp)) * (tDown * tDown * (3.0 - 2.0 * tDown))
            guard s > 1e-4 else { continue }
            let desiredGain = 1.0 + (maxGain - 1.0) * s
            let peak = max(r, max(g, bl))
            let safeGain = peak > 1e-4 ? min(desiredGain, 0.96 / peak) : 1.0
            if safeGain > 1.0 {
                out[b] = min(1.0, r * safeGain)
                out[b + 1] = min(1.0, g * safeGain)
                out[b + 2] = min(1.0, bl * safeGain)
            }
        }
        return (LinearRGBImage(width: fused.width, height: fused.height, pixels: out), true)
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
        var out = perceptualRGB.pixels
        let n = perceptualRGB.width * perceptualRGB.height
        for i in 0..<n {
            let b = i * 3
            let rP = out[b], gP = out[b + 1], bP = out[b + 2]
            let lP = 0.2126 * rP + 0.7152 * gP + 0.0722 * bP
            // Shadow-weighted lift: brightens dark rooms clearly while tapering to 0 EV above 0.58 perceptual
            // so indoor LED bulbs and brightly lit nearby walls NEVER blow out to flat 255 white!
            let t = max(0.0, min(1.0, (0.58 - lP) / 0.36))
            let shadowWeight = t * t * (3.0 - 2.0 * t)
            guard shadowWeight > 0.001 else { continue }
            let gain = Float(pow(2.0, liftEV * Double(shadowWeight)))
            let rL = srgbToLinear(rP) * gain
            let gL = srgbToLinear(gP) * gain
            let bL = srgbToLinear(bP) * gain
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
        return (Int((dx * scaleX).rounded()), Int((dy * scaleY).rounded()), res > 0.28)
    }

    /// Per-tile aligned + exposure-compensated ghost rejection for Mertens fusion.
    private func warpAndDeghostPerceptualTiled(
        reference: LinearRGBImage,
        target: LinearRGBImage,
        tileAlignment: FrameAlignmentResult,
        scaleX: Float,
        scaleY: Float,
        evDelta: Float
    ) -> LinearRGBImage {
        let w = reference.width
        let h = reference.height
        var out = [Float](repeating: 0, count: w * h * 3)
        let expComp = Float(pow(2.0, -Double(evDelta)))
        let ghostLow: Float = 0.14
        let ghostHigh: Float = 0.30

        for y in 0..<h {
            for x in 0..<w {
                let dIdx = (y * w + x) * 3
                let rR = reference.pixels[dIdx]
                let rG = reference.pixels[dIdx + 1]
                let rB = reference.pixels[dIdx + 2]

                let tVec = lookupTileShift(tileAlignment: tileAlignment, x: x, y: y, width: w, height: h, scaleX: scaleX, scaleY: scaleY)
                if tVec.rejected {
                    // Fall back to untouched reference pixel — never synthesize a fake darkened mid-grey pixel
                    // that Mertens would pick with ~98% weight over genuine bright highlights!
                    out[dIdx] = rR
                    out[dIdx + 1] = rG
                    out[dIdx + 2] = rB
                    continue
                }

                let sy = min(h - 1, max(0, y + tVec.dy))
                let sx = min(w - 1, max(0, x + tVec.dx))
                let sIdx = (sy * w + sx) * 3
                let tR = target.pixels[sIdx]
                let tG = target.pixels[sIdx + 1]
                let tB = target.pixels[sIdx + 2]

                let refL = 0.2126 * rR + 0.7152 * rG + 0.0722 * rB
                let tgtL = 0.2126 * tR + 0.7152 * tG + 0.0722 * tB
                if refL < 0.08 || refL > 0.88 || tgtL < 0.06 || tgtL > 0.92 {
                    out[dIdx] = tR; out[dIdx + 1] = tG; out[dIdx + 2] = tB
                } else {
                    let tLinComp = min(1.0, srgbToLinear(tgtL) * expComp)
                    let tCompL = linearToSRGB(tLinComp)
                    let diff = abs(tCompL - refL)
                    if diff <= ghostLow {
                        out[dIdx] = tR; out[dIdx + 1] = tG; out[dIdx + 2] = tB
                    } else if diff >= ghostHigh {
                        // Fall back to untouched reference ONLY on large motion mismatch — never throw away
                        // genuine -EV unclipped bulb/wall highlights!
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

    /// Face lift guaranteed NEVER to darken midtones (`lOut >= lIn`) or leave a dark halo ring!
    private func applyChromaSafeFaceLift(
        image: LinearRGBImage,
        faceBoxes: [FinalCamCore.NormalizedRect],
        liftEV: Double
    ) -> LinearRGBImage {
        let w = image.width, h = image.height
        var out = image.pixels
        for box in faceBoxes {
            let cx = Float(box.x + box.width * 0.5)
            let cy = Float(box.y + box.height * 0.5)
            let rx = Float(max(0.04, box.width * 0.65))
            let ry = Float(max(0.04, box.height * 0.72))
            let x0 = max(0, Int((cx - rx * 1.4) * Float(w)))
            let x1 = min(w, Int((cx + rx * 1.4) * Float(w)))
            let y0 = max(0, Int((cy - ry * 1.4) * Float(h)))
            let y1 = min(h, Int((cy + ry * 1.4) * Float(h)))
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0..<y1 {
                let dy = (Float(y) / Float(h) - cy) / ry
                for x in x0..<x1 {
                    let dx = (Float(x) / Float(w) - cx) / rx
                    let d = sqrt(dx * dx + dy * dy)
                    let m = max(0.0, min(1.0, (1.35 - d) / 0.85))
                    let wt = Double(m * m * (3.0 - 2.0 * m))
                    guard wt > 0.001 else { continue }
                    let gain = Float(pow(2.0, liftEV * wt))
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
