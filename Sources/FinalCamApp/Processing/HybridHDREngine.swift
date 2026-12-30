import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import Metal

/// **HDR Enhanced** 16-bit linear float (`rgba16Float`, Extended Linear Display P3) engine.
/// Unifies:
/// - **#1 Max HDR (Adaptive Hybrid)**
/// - **#2 Dual-ProRAW Rescue (`0 EV` + `-2.5 EV` Apple ProRAW highlight splice -> 6-level Luminance Laplacian)**
/// - **#3 Bayer HDR+ (16-bit linear multi-frame merge -> 6-level Luminance Laplacian)**
/// - **#4 ProRAW Fusion (single 12 MP linear Apple ProRAW -> 6-level Luminance Laplacian)**
///
/// NOTE: On iPhone AVFoundation, Apple ProRAW and Bayer RAW are mutually exclusive inside a single
/// `AVCapturePhotoOutput` state (`isAppleProRAWEnabled`). Dual-ProRAW Rescue uses two ProRAW shots
/// in one 12 MP session (zero reconfiguration lag) with EXIF + midtone-verified exposure scaling.
public final class HybridHDREngine: Sendable {
    public struct HybridResult: Sendable {
        public let image: CGImage
        public let appliedStages: [String]
        public let usedHighlightSplice: Bool
        public let meanAlignmentResidual: Double?
        public let estimatedSNRBoostDB: Double?
    }

    private struct SpliceParams {
        var rescueExposureScale: Float
        var clipLow: Float
        var clipHigh: Float
        var hasTileShifts: UInt32
        var tilesX: UInt32
        var tilesY: UInt32
        var scaleX: Float
        var scaleY: Float
    }

    private struct SyntheticExposureParams {
        var negEV: Float
        var midEV: Float
        var posEV: Float
        var exposednessSigma: Float
        var skinBiasStrength: Float
        var skyBiasStrength: Float
        var hasSkinMask: UInt32
        var hasSkyMask: UInt32
    }

    private struct FinalSDRParams {
        var blendWithOriginal: Float
        var blackAnchor: Float
        var highlightKnee: Float
        var ditherStrength: Float
        var saturationKeep: Float
    }

    private static let linearMaskCIContext = CIContext(options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull(),
        .useSoftwareRenderer: false
    ])

    public init() {}

    /// Decodes a DNG / Apple ProRAW file directly into **Extended Linear Display P3 (`rgba16Float`)**,
    /// retaining linear highlight headroom `> 1.0` without early 8-bit clipping.
    public func decodeLinearRAWToTexture(
        dngData: Data,
        maxLongEdge: Int = 4096
    ) -> (texture: MTLTexture, exifExposureProduct: Double?)? {
        guard let metal = MetalContext.shared,
              let filter = CIRAWFilter(imageData: dngData, identifierHint: nil) else {
            return nil
        }
        filter.isDraftModeEnabled = false
        filter.boostAmount = 0.0
        if filter.isLocalToneMapSupported {
            filter.localToneMapAmount = 0.0
        }
        filter.extendedDynamicRangeAmount = 0.0
        filter.isGamutMappingEnabled = true
        filter.isLensCorrectionEnabled = true

        var exifProduct: Double? = nil
        if let src = CGImageSourceCreateWithData(dngData as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let longest = max(w, h)
            if maxLongEdge > 0 && longest > maxLongEdge {
                filter.scaleFactor = Float(maxLongEdge) / Float(longest)
            }
            if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                let expTime = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue
                let isoVal: Double? = {
                    if let arr = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = arr.first {
                        return first.doubleValue
                    }
                    return (exif[kCGImagePropertyExifISOSpeedRatings] as? NSNumber)?.doubleValue
                }()
                if let e = expTime, let iso = isoVal, e > 0, iso > 0 {
                    exifProduct = e * iso
                }
            }
        }

        guard let output = filter.outputImage else { return nil }
        let outW = max(2, Int(output.extent.width.rounded()))
        let outH = max(2, Int(output.extent.height.rounded()))
        let scale = maxLongEdge > 0 && max(outW, outH) > maxLongEdge ? Double(maxLongEdge) / Double(max(outW, outH)) : 1.0
        let finalW = max(2, Int((Double(outW) * scale).rounded()))
        let finalH = max(2, Int((Double(outH) * scale).rounded()))

        guard let tex = metal.makeLinearRGBA16FTexture(from: output, width: finalW, height: finalH) else {
            return nil
        }
        return (tex, exifProduct)
    }

    /// Computes a Jetsam-safe working long edge for 7-pyramid `rgba16Float`/`r16Float` fusion.
    public static func safeWorkingLongEdge(requestedMax: Int = 4096) -> Int {
        let availBytes = Int64(os_proc_available_memory())
        let availMB = availBytes > 0 ? (availBytes / (1024 * 1024)) : 1200
        let usableMB = max(180, availMB - 300)
        // ~34 bytes/px peak across rgba16Float (8) + 7 r16Float base+coarse (~16) + rgba8Unorm (4) + scratch.
        let maxPixels = (Double(usableMB) * 1024.0 * 1024.0) / 34.0
        let rawLongEdge = Int(sqrt(max(1.0, maxPixels) * (4.0 / 3.0)))
        return max(1280, min(requestedMax, rawLongEdge))
    }

    /// Generates a smooth feathered face mask from top-left normalized `faceBoxes` (works for pure DNG captures!).
    public static func makeFeatheredFaceMask(faceBoxes: [FinalCamCore.NormalizedRect], width: Int, height: Int) -> [Float]? {
        guard !faceBoxes.isEmpty, width > 0, height > 0 else { return nil }
        var mask = [Float](repeating: 0, count: width * height)
        for box in faceBoxes {
            let cx = Float(box.x + box.width * 0.5)
            let cy = Float(box.y + box.height * 0.5)
            let rx = Float(max(0.04, box.width * 0.65))
            let ry = Float(max(0.04, box.height * 0.72))
            let x0 = max(0, Int((cx - rx * 1.35) * Float(width)))
            let x1 = min(width, Int((cx + rx * 1.35) * Float(width)))
            let y0 = max(0, Int((cy - ry * 1.35) * Float(height)))
            let y1 = min(height, Int((cy + ry * 1.35) * Float(height)))
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0..<y1 {
                let dy = (Float(y) + 0.5) / Float(height) - cy
                for x in x0..<x1 {
                    let dx = (Float(x) + 0.5) / Float(width) - cx
                    let d = hypot(dx / rx, dy / ry)
                    let t = max(0.0, min(1.0, (1.35 - d) / 0.85))
                    let w = t * t * (3.0 - 2.0 * t)
                    let idx = y * width + x
                    if w > mask[idx] { mask[idx] = w }
                }
            }
        }
        return mask.contains(where: { $0 > 0.01 }) ? mask : nil
    }

    /// Runs **Method #4 (ProRAW Fusion)** or **HEIC Linear Fusion** on a single image buffer.
    public func fuseSingle(
        dngData: Data?,
        heicData: Data?,
        hdrStrength: Double,
        isLowLight: Bool,
        targetPortraitAspectRatio: Double?,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        maxLongEdge: Int = 4096,
        tagPrefix: String
    ) -> HybridResult? {
        let safeEdge = Self.safeWorkingLongEdge(requestedMax: maxLongEdge)
        var stages: [String] = []
        let primaryTex: MTLTexture
        if let dng = dngData, let decoded = decodeLinearRAWToTexture(dngData: dng, maxLongEdge: safeEdge) {
            primaryTex = decoded.texture
            stages.append("\(tagPrefix)_linear16f(\(primaryTex.width)x\(primaryTex.height))")
        } else if let heic = heicData,
                  let cg = HDRMergeEngine.decodeUprightData(heic, maxLongEdge: safeEdge),
                  let metal = MetalContext.shared,
                  let tex = metal.makeLinearRGBA16FTexture(from: cg, maxLongEdge: safeEdge) {
            primaryTex = tex
            stages.append("\(tagPrefix)_heic16f(\(tex.width)x\(tex.height))")
        } else {
            return nil
        }

        let masks = extractSemanticMasks(from: heicData, targetWidth: primaryTex.width, targetHeight: primaryTex.height, faceBoxes: faceBoxes)
        guard var outCG = compressLinearToSDR(
            hdrLinear: primaryTex,
            skinMask: masks.skin,
            skyMask: masks.sky,
            maskWidth: masks.width,
            maskHeight: masks.height,
            hdrStrength: hdrStrength,
            isLowLight: isLowLight
        ) else {
            return nil
        }
        stages.append("laplacian6_luma_sdr")

        if let ratio = targetPortraitAspectRatio {
            outCG = MetadataPreservationManager.cropToAspectRatio(outCG, portraitRatio: ratio)
            stages.append("crop(\(String(format: "%.2f", ratio)))")
        }

        return HybridResult(
            image: outCG,
            appliedStages: stages,
            usedHighlightSplice: false,
            meanAlignmentResidual: nil,
            estimatedSNRBoostDB: nil
        )
    }

    /// Runs **Method #2 (Dual-ProRAW Rescue)** or **HEIC `[-2.0, 0.0]` Rescue**:
    /// splices unclipped highlights from the aligned underexposed `rescue` frame into the `0 EV` `primary`,
    /// then compresses via 6-level Luminance-Only Laplacian Exposure Fusion.
    public func fuseDualRescue(
        primaryDNG: Data?,
        rescueDNG: Data?,
        primaryHEIC: Data?,
        rescueHEIC: Data?,
        primaryEVProd: Double?,
        rescueEVProd: Double?,
        hdrStrength: Double,
        isLowLight: Bool,
        targetPortraitAspectRatio: Double?,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        maxLongEdge: Int = 4096,
        tagPrefix: String
    ) -> HybridResult? {
        guard let metal = MetalContext.shared else { return nil }
        let safeEdge = Self.safeWorkingLongEdge(requestedMax: maxLongEdge)
        var stages: [String] = []
        let primaryTex: MTLTexture
        let rescueTex: MTLTexture
        var pProd = primaryEVProd
        var rProd = rescueEVProd

        if let pDNG = primaryDNG, let rDNG = rescueDNG,
           let pDec = decodeLinearRAWToTexture(dngData: pDNG, maxLongEdge: safeEdge),
           let rDec = decodeLinearRAWToTexture(dngData: rDNG, maxLongEdge: safeEdge) {
            primaryTex = pDec.texture
            rescueTex = rDec.texture
            if pProd == nil { pProd = pDec.exifExposureProduct }
            if rProd == nil { rProd = rDec.exifExposureProduct }
            stages.append("\(tagPrefix)_dual_proraw16f(\(primaryTex.width)x\(primaryTex.height))")
        } else if let pH = primaryHEIC, let rH = rescueHEIC,
                  let pCG = HDRMergeEngine.decodeUprightData(pH, maxLongEdge: safeEdge),
                  let rCG = HDRMergeEngine.decodeUprightData(rH, maxLongEdge: safeEdge),
                  let pT = metal.makeLinearRGBA16FTexture(from: pCG, maxLongEdge: safeEdge),
                  let rT = metal.makeLinearRGBA16FTexture(from: rCG, maxLongEdge: safeEdge) {
            primaryTex = pT
            rescueTex = rT
            stages.append("\(tagPrefix)_dual_heic16f(\(pT.width)x\(pT.height))")
        } else {
            return fuseSingle(
                dngData: primaryDNG,
                heicData: primaryHEIC,
                hdrStrength: hdrStrength,
                isLowLight: isLowLight,
                targetPortraitAspectRatio: targetPortraitAspectRatio,
                faceBoxes: faceBoxes,
                maxLongEdge: safeEdge,
                tagPrefix: "\(tagPrefix)_fallback"
            )
        }

        let expScale = computeRescueExposureScale(
            primary: primaryTex,
            rescue: rescueTex,
            exifPrimaryProd: pProd,
            exifRescueProd: rProd
        )

        // Build compact 240px edge-magnitude proxies for tone-mapping-invariant alignment.
        let proxyLong = 240
        let pScale = Double(proxyLong) / Double(max(1, max(primaryTex.width, primaryTex.height)))
        let pw = max(32, Int((Double(primaryTex.width) * pScale).rounded()))
        let ph = max(32, Int((Double(primaryTex.height) * pScale).rounded()))
        let pProxy = extractNormalizedLumaProxy(from: primaryTex, outW: pw, outH: ph, gain: 1.0)
        let rProxy = extractNormalizedLumaProxy(from: rescueTex, outW: pw, outH: ph, gain: expScale)
        let pEdges = FrameAlignmentMath.edgeMagnitudeProxy(pProxy, width: pw, height: ph)
        let rEdges = FrameAlignmentMath.edgeMagnitudeProxy(rProxy, width: pw, height: ph)
        let tileAlign = FrameAlignmentMath.alignTiles(
            reference: pEdges,
            target: rEdges,
            width: pw,
            height: ph,
            tileSize: 16,
            searchRadius: 2,
            rejectResidualThreshold: 0.35
        )
        let usePerTile = tileAlign.rejectedTileFraction <= 0.35 && tileAlign.meanResidual <= 0.35
        let rigidShift = usePerTile ? nil : FrameAlignmentMath.estimateGlobalShift(reference: pEdges, target: rEdges, width: pw, height: ph)
        let useShiftTex = usePerTile || (rigidShift != nil && rigidShift!.residual <= 0.35)
        let shiftTex: MTLTexture?
        let shiftTilesX: Int
        let shiftTilesY: Int
        if usePerTile {
            var pairs: [Float] = []
            pairs.reserveCapacity(tileAlign.shifts.count * 2)
            for s in tileAlign.shifts {
                pairs.append(s.dx)
                pairs.append(s.dy)
            }
            shiftTilesX = tileAlign.tilesX
            shiftTilesY = tileAlign.tilesY
            shiftTex = metal.makeRG32FloatTexture(xyPairs: pairs, width: shiftTilesX, height: shiftTilesY)
        } else if let rs = rigidShift, rs.residual <= 0.35 {
            shiftTilesX = 1
            shiftTilesY = 1
            shiftTex = metal.makeRG32FloatTexture(xyPairs: [rs.dx, rs.dy], width: 1, height: 1)
        } else {
            shiftTilesX = 1
            shiftTilesY = 1
            shiftTex = metal.makeRG32FloatTexture(xyPairs: [0, 0], width: 1, height: 1)
        }

        let hdrToFuse: MTLTexture
        var didSplice = false
        if let splicePipe = try? metal.pipeline(named: "spliceLinearHighlights"),
           let outSplice = metal.makeTexture(width: primaryTex.width, height: primaryTex.height, pixelFormat: .rgba16Float),
           let sTex = shiftTex,
           let cmd = metal.commandQueue.makeCommandBuffer(),
           let enc = cmd.makeComputeCommandEncoder() {
            var sp = SpliceParams(
                rescueExposureScale: expScale,
                clipLow: 0.88,
                clipHigh: 0.99,
                hasTileShifts: useShiftTex ? 1 : 0,
                tilesX: UInt32(shiftTilesX),
                tilesY: UInt32(shiftTilesY),
                scaleX: Float(primaryTex.width) / Float(max(1, pw)),
                scaleY: Float(primaryTex.height) / Float(max(1, ph))
            )
            enc.setComputePipelineState(splicePipe)
            enc.setTexture(primaryTex, index: 0)
            enc.setTexture(rescueTex, index: 1)
            enc.setTexture(sTex, index: 2)
            enc.setTexture(outSplice, index: 3)
            enc.setBytes(&sp, length: MemoryLayout<SpliceParams>.stride, index: 0)
            metal.dispatch(enc, pipeline: splicePipe, width: primaryTex.width, height: primaryTex.height)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            if cmd.status == .completed && cmd.error == nil {
                hdrToFuse = outSplice
                didSplice = true
                stages.append(String(format: "highlight_splice(scale=%.2f,res=%.3f)", expScale, tileAlign.meanResidual))
            } else {
                hdrToFuse = primaryTex
            }
        } else {
            hdrToFuse = primaryTex
        }

        let masks = extractSemanticMasks(from: primaryHEIC, targetWidth: hdrToFuse.width, targetHeight: hdrToFuse.height, faceBoxes: faceBoxes)
        guard var outCG = compressLinearToSDR(
            hdrLinear: hdrToFuse,
            skinMask: masks.skin,
            skyMask: masks.sky,
            maskWidth: masks.width,
            maskHeight: masks.height,
            hdrStrength: hdrStrength,
            isLowLight: isLowLight
        ) else {
            return nil
        }
        stages.append("laplacian6_luma_sdr")

        if let ratio = targetPortraitAspectRatio {
            outCG = MetadataPreservationManager.cropToAspectRatio(outCG, portraitRatio: ratio)
            stages.append("crop(\(String(format: "%.2f", ratio)))")
        }

        return HybridResult(
            image: outCG,
            appliedStages: stages,
            usedHighlightSplice: didSplice,
            meanAlignmentResidual: tileAlign.meanResidual,
            estimatedSNRBoostDB: didSplice ? 1.8 : 0.0
        )
    }

    /// Runs the shared **6-level Luminance-Only Laplacian Exposure Fusion** kernel graph
    /// directly in `.rgba16Float` / `.r16Float` and outputs a GPU-dithered Display P3 `CGImage`.
    public func compressLinearToSDR(
        hdrLinear: MTLTexture,
        skinMask: [Float]?,
        skyMask: [Float]?,
        maskWidth: Int,
        maskHeight: Int,
        hdrStrength: Double,
        isLowLight: Bool
    ) -> CGImage? {
        let w = hdrLinear.width
        let h = hdrLinear.height
        let levels = max(2, min(6, Int(floor(log2(Double(max(4, min(w, h)))))) - 1))

        guard let metal = MetalContext.shared,
              let pipeSynth = try? metal.pipeline(named: "buildSyntheticExposuresAndWeights"),
              let pipeDown = try? metal.pipeline(named: "downsampleGaussianR16F"),
              let pipeFusedLap = try? metal.pipeline(named: "blendLaplacianLevelR16F"),
              let pipeBlend = try? metal.pipeline(named: "blendPyramidLevelR16F"),
              let pipeRecon = try? metal.pipeline(named: "reconstructPyramidLevelR16F"),
              let pipeFinal = try? metal.pipeline(named: "applyFusedLuminanceToSDR"),
              let outSDR = metal.makeTexture(width: w, height: h, pixelFormat: .rgba8Unorm),
              let cmd = metal.commandQueue.makeCommandBuffer() else {
            return nil
        }

        let safeMW = max(1, maskWidth)
        let safeMH = max(1, maskHeight)
        let hasSkin = (skinMask != nil && skinMask!.count >= safeMW * safeMH)
        let hasSky = (skyMask != nil && skyMask!.count >= safeMW * safeMH)
        let skinTex = metal.makeR16FloatTexture(values: hasSkin ? skinMask! : [0], width: hasSkin ? safeMW : 1, height: hasSkin ? safeMH : 1)
        let skyTex = metal.makeR16FloatTexture(values: hasSky ? skyMask! : [0], width: hasSky ? safeMW : 1, height: hasSky ? safeMH : 1)
        guard let skT = skinTex, let syT = skyTex else { return nil }

        // Fused 7-pyramid layout (eliminates 3 separate Laplacian pyramids -> ~40% less GPU VRAM!).
        var dims: [(Int, Int)] = [(w, h)]
        for _ in 1..<levels {
            let prev = dims.last!
            dims.append((max(2, prev.0 / 2), max(2, prev.1 / 2)))
        }

        func allocPyr() -> [MTLTexture]? {
            var arr: [MTLTexture] = []
            arr.reserveCapacity(levels)
            for (lw, lh) in dims {
                guard let t = metal.makeTexture(width: lw, height: lh, pixelFormat: .r16Float) else { return nil }
                arr.append(t)
            }
            return arr
        }

        guard let lNegG = allocPyr(), let lMidG = allocPyr(), let lPosG = allocPyr(),
              let wNegG = allocPyr(), let wMidG = allocPyr(), let wPosG = allocPyr(),
              let fusedLap = allocPyr() else {
            return nil
        }

        // Pass 1: Gentler natural synthetic exposures (-0.80 EV, 0.0 EV, +1.35 EV) & crisp white-anchored weights.
        if let enc = cmd.makeComputeCommandEncoder() {
            var sp = SyntheticExposureParams(
                negEV: isLowLight ? -0.60 : -0.80,
                midEV: 0.0,
                posEV: isLowLight ? 1.60 : 1.35,
                exposednessSigma: 0.30,
                skinBiasStrength: hasSkin ? 0.55 : 0.0,
                skyBiasStrength: 0.45,
                hasSkinMask: hasSkin ? 1 : 0,
                hasSkyMask: hasSky ? 1 : 0
            )
            enc.setComputePipelineState(pipeSynth)
            enc.setTexture(hdrLinear, index: 0)
            enc.setTexture(skT, index: 1)
            enc.setTexture(syT, index: 2)
            enc.setTexture(lNegG[0], index: 3)
            enc.setTexture(lMidG[0], index: 4)
            enc.setTexture(lPosG[0], index: 5)
            enc.setTexture(wNegG[0], index: 6)
            enc.setTexture(wMidG[0], index: 7)
            enc.setTexture(wPosG[0], index: 8)
            enc.setBytes(&sp, length: MemoryLayout<SyntheticExposureParams>.stride, index: 0)
            metal.dispatch(enc, pipeline: pipeSynth, width: w, height: h)
            enc.endEncoding()
        }

        // Pass 2: Build Gaussian pyramids.
        func encodeDown(_ src: MTLTexture, _ dst: MTLTexture) {
            if let enc = cmd.makeComputeCommandEncoder() {
                enc.setComputePipelineState(pipeDown)
                enc.setTexture(src, index: 0)
                enc.setTexture(dst, index: 1)
                metal.dispatch(enc, pipeline: pipeDown, width: dst.width, height: dst.height)
                enc.endEncoding()
            }
        }
        for lvl in 1..<levels {
            encodeDown(lNegG[lvl - 1], lNegG[lvl])
            encodeDown(lMidG[lvl - 1], lMidG[lvl])
            encodeDown(lPosG[lvl - 1], lPosG[lvl])
            encodeDown(wNegG[lvl - 1], wNegG[lvl])
            encodeDown(wMidG[lvl - 1], wMidG[lvl])
            encodeDown(wPosG[lvl - 1], wPosG[lvl])
        }

        // Pass 3: Fused Laplacian band + normalized weighted blend directly into `fusedLap`.
        for lvl in 0..<(levels - 1) {
            if let enc = cmd.makeComputeCommandEncoder() {
                enc.setComputePipelineState(pipeFusedLap)
                enc.setTexture(lNegG[lvl], index: 0)
                enc.setTexture(lNegG[lvl + 1], index: 1)
                enc.setTexture(lMidG[lvl], index: 2)
                enc.setTexture(lMidG[lvl + 1], index: 3)
                enc.setTexture(lPosG[lvl], index: 4)
                enc.setTexture(lPosG[lvl + 1], index: 5)
                enc.setTexture(wNegG[lvl], index: 6)
                enc.setTexture(wMidG[lvl], index: 7)
                enc.setTexture(wPosG[lvl], index: 8)
                enc.setTexture(fusedLap[lvl], index: 9)
                metal.dispatch(enc, pipeline: pipeFusedLap, width: dims[lvl].0, height: dims[lvl].1)
                enc.endEncoding()
            }
        }
        let top = levels - 1
        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setComputePipelineState(pipeBlend)
            enc.setTexture(lNegG[top], index: 0)
            enc.setTexture(lMidG[top], index: 1)
            enc.setTexture(lPosG[top], index: 2)
            enc.setTexture(wNegG[top], index: 3)
            enc.setTexture(wMidG[top], index: 4)
            enc.setTexture(wPosG[top], index: 5)
            enc.setTexture(fusedLap[top], index: 6)
            metal.dispatch(enc, pipeline: pipeBlend, width: dims[top].0, height: dims[top].1)
            enc.endEncoding()
        }

        // Pass 4: Reconstruct from coarsest level back to full resolution (reuses lNegG as destination to save an 8th pyramid!).
        var coarseTex = fusedLap[top]
        for lvl in stride(from: levels - 2, through: 0, by: -1) {
            if let enc = cmd.makeComputeCommandEncoder() {
                enc.setComputePipelineState(pipeRecon)
                enc.setTexture(fusedLap[lvl], index: 0)
                enc.setTexture(coarseTex, index: 1)
                enc.setTexture(lNegG[lvl], index: 2)
                metal.dispatch(enc, pipeline: pipeRecon, width: dims[lvl].0, height: dims[lvl].1)
                enc.endEncoding()
            }
            coarseTex = lNegG[lvl]
        }

        // Pass 5: Hue-preserving luminance ratio transfer -> Display P3 OETF -> 1-LSB IGN dither.
        if let enc = cmd.makeComputeCommandEncoder() {
            var fp = FinalSDRParams(
                blendWithOriginal: Float(min(1.0, max(0.35, hdrStrength))),
                blackAnchor: isLowLight ? 0.025 : 0.030,
                highlightKnee: 0.90,
                ditherStrength: 0.90,
                saturationKeep: 0.98
            )
            enc.setComputePipelineState(pipeFinal)
            enc.setTexture(hdrLinear, index: 0)
            enc.setTexture(coarseTex, index: 1)
            enc.setTexture(outSDR, index: 2)
            enc.setBytes(&fp, length: MemoryLayout<FinalSDRParams>.stride, index: 0)
            metal.dispatch(enc, pipeline: pipeFinal, width: w, height: h)
            enc.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        return metal.makeCGImageFromRGBA8SRGB(texture: outSDR)
    }

    // MARK: - Helpers

    /// Computes exact exposure scale mapping `rescue` linear values into `primary` linear space,
    /// combining EXIF `ExposureTime * ISO` ratio with robust midtone median matching (handles Apple ProRAW `BaselineExposure` drift!).
    private func computeRescueExposureScale(
        primary: MTLTexture,
        rescue: MTLTexture,
        exifPrimaryProd: Double?,
        exifRescueProd: Double?
    ) -> Float {
        let expected: Float? = {
            guard let p = exifPrimaryProd, let r = exifRescueProd, p > 0, r > 0 else { return nil }
            let ratio = p / r
            return Float(min(16.0, max(0.5, ratio)))
        }()

        let w = min(primary.width, rescue.width)
        let h = min(primary.height, rescue.height)
        guard w >= 16, h >= 16 else { return expected ?? 5.656 } // 2^2.5 default

        var pRow = [Float16](repeating: 0, count: w * 4)
        var rRow = [Float16](repeating: 0, count: w * 4)
        let stepY = max(1, h / 48)
        let stepX = max(1, w / 64)
        var ratios: [Float] = []
        ratios.reserveCapacity(512)

        for y in stride(from: 0, to: h, by: stepY) {
            pRow.withUnsafeMutableBytes { raw in
                primary.getBytes(raw.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<Float16>.size, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0)
            }
            rRow.withUnsafeMutableBytes { raw in
                rescue.getBytes(raw.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<Float16>.size, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0)
            }
            for x in stride(from: 0, to: w, by: stepX) {
                let b = x * 4
                let pL = 0.229 * Float(pRow[b]) + 0.692 * Float(pRow[b + 1]) + 0.079 * Float(pRow[b + 2])
                let rL = 0.229 * Float(rRow[b]) + 0.692 * Float(rRow[b + 1]) + 0.079 * Float(rRow[b + 2])
                if pL.isFinite && rL.isFinite && pL > 0.06 && pL < 0.68 && rL > 0.01 && rL < 0.85 {
                    ratios.append(pL / rL)
                }
            }
        }
        guard ratios.count >= 24 else { return expected ?? 5.656 }
        ratios.sort()
        let emp = ratios[ratios.count / 2]
        if let exp = expected {
            return min(exp * 1.55, max(exp * 0.65, emp))
        }
        return min(16.0, max(0.5, emp))
    }

    private func extractNormalizedLumaProxy(from tex: MTLTexture, outW: Int, outH: Int, gain: Float) -> [Float] {
        let w = tex.width
        let h = tex.height
        var row = [Float16](repeating: 0, count: w * 4)
        var out = [Float](repeating: 0, count: outW * outH)
        for dy in 0..<outH {
            let sy = min(h - 1, (dy * h) / max(1, outH))
            row.withUnsafeMutableBytes { raw in
                tex.getBytes(raw.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<Float16>.size, from: MTLRegionMake2D(0, sy, w, 1), mipmapLevel: 0)
            }
            for dx in 0..<outW {
                let sx = min(w - 1, (dx * w) / max(1, outW))
                let b = sx * 4
                let l = max(0, (0.229 * Float(row[b]) + 0.692 * Float(row[b + 1]) + 0.079 * Float(row[b + 2])) * gain)
                out[dy * outW + dx] = min(1.0, pow(min(1.0, l), 1.0 / 2.2))
            }
        }
        return out
    }

    private func extractSemanticMasks(
        from heicData: Data?,
        targetWidth: Int,
        targetHeight: Int,
        faceBoxes: [FinalCamCore.NormalizedRect]
    ) -> (skin: [Float]?, sky: [Float]?, width: Int, height: Int) {
        // Match mask aspect ratio to upright `hdrLinear` (portrait 192×256 vs landscape 256×192).
        let isPortrait = targetHeight > targetWidth
        let mwOut = isPortrait ? 192 : 256
        let mhOut = isPortrait ? 256 : 192
        let graySpace = CGColorSpaceCreateDeviceGray()

        var skin: [Float]? = nil
        var sky: [Float]? = nil
        if let data = heicData, let src = CGImageSourceCreateWithData(data as CFData, nil) {
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let ori = (props?[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
            func loadOrientedMatte(_ auxType: CFString) -> [Float]? {
                guard let dict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, auxType) as? [CFString: Any],
                      let dataRef = dict[kCGImageAuxiliaryDataInfoData] as? Data,
                      let desc = dict[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any],
                      let mw = (desc[kCGImagePropertyWidth] as? NSNumber)?.intValue,
                      let mh = (desc[kCGImagePropertyHeight] as? NSNumber)?.intValue,
                      let bpr = (desc[kCGImagePropertyBytesPerRow] as? NSNumber)?.intValue,
                      mw > 0, mh > 0, bpr >= mw else {
                    return nil
                }
                let (expectedBytes, ov) = mh.multipliedReportingOverflow(by: bpr)
                guard !ov, dataRef.count >= expectedBytes,
                      let provider = CGDataProvider(data: dataRef as CFData),
                      let rawCG = CGImage(
                        width: mw,
                        height: mh,
                        bitsPerComponent: 8,
                        bitsPerPixel: 8,
                        bytesPerRow: bpr,
                        space: graySpace,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                        provider: provider,
                        decode: nil,
                        shouldInterpolate: true,
                        intent: .defaultIntent
                      ) else {
                    return nil
                }
                // `CIImage(cgImage:)` handles top-left -> bottom-left automatically so EXIF orientation
                // never mirrors portrait (`ori == 6`) or flips landscape (`ori == 1`) masks!
                let orientedCI = CIImage(cgImage: rawCG).oriented(forExifOrientation: ori)
                let ex = orientedCI.extent
                guard ex.width > 0, ex.height > 0 else { return nil }
                let scaled = orientedCI
                    .transformed(by: CGAffineTransform(translationX: -ex.origin.x, y: -ex.origin.y))
                    .transformed(by: CGAffineTransform(scaleX: CGFloat(mwOut) / ex.width, y: CGFloat(mhOut) / ex.height))
                guard let orientedCG = Self.linearMaskCIContext.createCGImage(
                    scaled,
                    from: CGRect(x: 0, y: 0, width: mwOut, height: mhOut),
                    format: .L8,
                    colorSpace: graySpace
                ) else {
                    return nil
                }
                var bytes = [UInt8](repeating: 0, count: mwOut * mhOut)
                let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
                    guard let ctx = CGContext(
                        data: raw.baseAddress,
                        width: mwOut,
                        height: mhOut,
                        bitsPerComponent: 8,
                        bytesPerRow: mwOut,
                        space: graySpace,
                        bitmapInfo: CGImageAlphaInfo.none.rawValue
                    ) else { return false }
                    ctx.interpolationQuality = .medium
                    ctx.draw(orientedCG, in: CGRect(x: 0, y: 0, width: mwOut, height: mhOut))
                    return true
                }
                guard drawn else { return nil }
                return bytes.map { Float($0) / 255.0 }
            }
            skin = loadOrientedMatte(kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte)
            sky = loadOrientedMatte(kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte)
        }
        // Fallback feathered face mask for pure DNG ProRAW Fusion / Dual-ProRAW where HEIC mattes are absent.
        if skin == nil {
            skin = Self.makeFeatheredFaceMask(faceBoxes: faceBoxes, width: mwOut, height: mhOut)
        }
        return (skin, sky, mwOut, mhOut)
    }
}
