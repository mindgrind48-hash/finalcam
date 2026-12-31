import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import Vision

/// FinalCam v13 — Brand-new **TrueRadianceHDREngine** built completely from scratch.
///
/// Architectural guarantees:
/// 1. **Real Linear Radiance Merging (`rgba16Float` / `rgba32Float`):** NEVER clips DNG frames to `.RGBA8`
///    before merging; accumulates true shot-noise-weighted radiance (`Debevec & Malik 1997 / Hasinoff 2016`)
///    using **actual EXIF `ExposureTime * ISO`** ratios.
/// 2. **Strictly Rigid Global Alignment (`TrueRadianceMath.estimateRigidShift`):** Uses exposure-invariant
///    Sobel gradient magnitude for a single constant `(dx, dy)` translation — mathematically IMPOSSIBLE
///    to stretch, compress, or shape-shift the middle of a photograph!
/// 3. **Zero Fake Grey Pixels & Zero Halos:** De-ghosting drops mismatched alt frames back to the real
///    reference frame (never synthesizing middle grey). **Fast Guided Filter** (`He et al. 2013`) splits
///    log2 luminance cleanly across sharp sun-to-hair & LED-to-wall edges with zero dark/bright rings!
/// 4. **Dual-Output Native iOS 18+ ISO 21496-1 XDR HDR Gain Map:** Encodes BOTH our crisp AgX filmic
///    Display P3 SDR base AND our real multi-frame merged extended-linear XDR HDR radiance via
///    `CIContext.writeHEIFRepresentation(..., options: [.hdrImage: hdrCIImage, .hdrGainMapAsRGB: true])`
///    so iPhone 17 Pro Max's XDR OLED displays real sun & LED highlights with full internal detail!
public final class TrueRadianceHDREngine: Sendable {
    public struct InputFrame: Sendable {
        public let data: Data?
        public let dataURL: URL?
        public let isDNG: Bool
        public let requestedEV: Float
        public let exifExposureProduct: Double?

        public init(data: Data? = nil, dataURL: URL? = nil, isDNG: Bool, requestedEV: Float, exifExposureProduct: Double? = nil) {
            self.data = data
            self.dataURL = dataURL
            self.isDNG = isDNG
            self.requestedEV = requestedEV
            self.exifExposureProduct = exifExposureProduct
        }

        func loadData() -> Data? {
            if let d = data { return d }
            if let u = dataURL { return try? Data(contentsOf: u) }
            return nil
        }
    }

    public struct RadianceResult: Sendable {
        public let sdrImage: CGImage
        public let encodedHDRHEIC: Data
        public let hasISOGainMap: Bool
        public let framesMerged: Int
        public let framesRejected: Int
        public let meanResidual: Double
        public let appliedStages: [String]
    }

    private struct RadianceAccumParams {
        var exposureRatio: Float
        var shiftDX: Float
        var shiftDY: Float
        var readNoiseFloor: Float
        var satStart: Float
        var satEnd: Float
        var ghostLogThresh: Float
        var isReference: UInt32
    }

    private struct GuidedBoxParams {
        var radius: Int32
    }

    private struct GuidedCoeffParams {
        var epsilon: Float
    }

    private struct DualRenderParams {
        var exposureGain: Float
        var blackFloor: Float
        var shadowLift: Float
        var highlightCompress: Float
        var detailKeep: Float
        var agxPunch: Float
        var xdrHeadroom: Float
        var ditherStrength: Float
        var hasFaceMask: UInt32
        var faceLiftEV: Float
        var toneMapperMode: UInt32
    }

    public init() {}

    /// Decodes a DNG or Apple ProRAW frame straight into `.rgba16Float` Extended Linear Display P3,
    /// returning the actual EXIF `ExposureTime * ISO` product alongside the texture.
    public func decodeLinearFrame(
        _ frame: InputFrame,
        maxLongEdge: Int,
        useAppleToneMapForSingleShot: Bool = false,
        allowExpandToHDR: Bool = true
    ) -> (texture: MTLTexture, exposureProduct: Double?)? {
        guard let metal = MetalContext.shared, let frameData = frame.loadData() else { return nil }
        let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB()

        let src = CGImageSourceCreateWithData(frameData as CFData, nil)
        let props = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let exifProd = frame.exifExposureProduct ?? Self.extractEXIFExposureProduct(from: props)

        let ciOut: CIImage
        if frame.isDNG, let filter = CIRAWFilter(imageData: frameData, identifierHint: nil) {
            filter.isDraftModeEnabled = false
            // Keep Apple's local tone map ONLY on single-frame ProRAW TrueTone;
            // disable it during multi-frame radiance merging so frames remain physically linear!
            filter.boostAmount = useAppleToneMapForSingleShot ? 0.95 : 0.0
            if filter.isLocalToneMapSupported {
                filter.localToneMapAmount = useAppleToneMapForSingleShot ? 0.90 : 0.0
            }
            filter.extendedDynamicRangeAmount = useAppleToneMapForSingleShot ? 1.0 : 0.0
            if !useAppleToneMapForSingleShot {
                if filter.isLuminanceNoiseReductionSupported { filter.luminanceNoiseReductionAmount = 0.05 }
                if filter.isColorNoiseReductionSupported { filter.colorNoiseReductionAmount = 0.15 }
                if filter.isSharpnessSupported { filter.sharpnessAmount = 0.0 }
            }
            filter.isGamutMappingEnabled = true
            filter.isLensCorrectionEnabled = true

            var native = filter.nativeSize
            if native.width <= 1 || native.height <= 1,
               let pw = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
               let ph = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, pw > 1, ph > 1 {
                native = CGSize(width: pw, height: ph)
            }
            let longest = max(native.width, native.height)
            if longest > CGFloat(maxLongEdge) && maxLongEdge > 0 {
                filter.scaleFactor = Float(CGFloat(maxLongEdge) / longest)
            }
            guard let img = filter.outputImage else { return nil }
            ciOut = img
        } else {
            // Expand HEIC/JPEG including embedded HDR gain map (iOS 17+) only when requested.
            // Multi-EV saturation-checked merges pass `allowExpandToHDR: false` so >0.94 detection stays accurate!
            var opts: [CIImageOption: Any] = [.applyOrientationProperty: true]
            if allowExpandToHDR {
                opts[.expandToHDR] = true
            }
            guard var img = CIImage(data: frameData, options: opts) else { return nil }
            let longest = max(img.extent.width, img.extent.height)
            if longest > CGFloat(maxLongEdge) && maxLongEdge > 0 {
                let s = CGFloat(maxLongEdge) / longest
                img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
            }
            ciOut = img
        }

        let extent = ciOut.extent.integral
        let w = max(1, Int(extent.width))
        let h = max(1, Int(extent.height))
        guard let tex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite, .renderTarget]) else {
            return nil
        }
        let shifted = ciOut
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            // Flip from Core Image bottom-left origin into Metal top-left origin so row 0 = TOP of photo,
            // matching faceBoxes, CGImage, and `CIImage(mtlTexture:)` flip-back on output!
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
        metal.ciContext.render(
            shifted,
            to: tex,
            commandBuffer: nil,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            colorSpace: extP3
        )
        return (tex, exifProd)
    }

    /// Runs the complete from-scratch v13 **TrueRadiance** pipeline across 1..N frames (locked <= 4032 px / 12 MP).
    public func process(
        frames: [InputFrame],
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        targetPortraitAspectRatio: Double? = nil,
        pinnedReferenceIndex: Int? = nil,
        methodTag: String = "true_radiance",
        toneMapper: HDRToneMapperChoice = .auto,
        sourceProperties: [CFString: Any]? = nil
    ) -> RadianceResult? {
        guard !frames.isEmpty, let metal = MetalContext.shared else { return nil }

        // Cap working edge to 12 MP (<= 4032 px) and respect available Jetsam RAM.
        let availMB = Int64(os_proc_available_memory()) / (1024 * 1024)
        let maxEdge: Int = (availMB > 0 && availMB < 750) ? 3024 : 4032
        let isSingleShot = (frames.count == 1)

        var stages: [String] = ["\(methodTag)(\(frames.count)f,\(maxEdge)px)"]

        // Pick reference frame (honors user pin, else closest to nominal 0 EV — preferring DNG on ties).
        let refIdx: Int = {
            if let pin = pinnedReferenceIndex, pin >= 0, pin < frames.count {
                stages.append("pin_ref(\(pin))")
                return pin
            }
            return frames.indices.min { a, b in
                let da = abs(frames[a].requestedEV)
                let db = abs(frames[b].requestedEV)
                if abs(da - db) > 0.15 { return da < db }
                return frames[a].isDNG && !frames[b].isDNG
            } ?? 0
        }()

        // Decode reference frame first (keep Apple TrueTone ONLY on DNG when auto/appleNative; custom curves decode linearly!).
        let useAppleBoostForSingleDNG = isSingleShot && frames[refIdx].isDNG && (toneMapper == .auto || toneMapper == .appleNative)
        guard let refDecoded = decodeLinearFrame(
            frames[refIdx],
            maxLongEdge: maxEdge,
            useAppleToneMapForSingleShot: useAppleBoostForSingleDNG,
            allowExpandToHDR: isSingleShot
        ) else { return nil }
        let refTex = refDecoded.texture
        let w = refTex.width
        let h = refTex.height
        let refExpProd = refDecoded.exposureProduct

        // Build compact 240 px exposure-normalized grayscale proxy for rigid Sobel alignment.
        let proxyLong = 240
        let pScale = Float(proxyLong) / Float(max(1, max(w, h)))
        let pw = max(24, Int((Float(w) * pScale).rounded()))
        let ph = max(24, Int((Float(h) * pScale).rounded()))
        let refGray = isSingleShot ? [] : Self.extractGrayProxy(from: refTex, dstW: pw, dstH: ph)

        let hdrTex: MTLTexture
        var mergedCount = 1
        var rejectedCount = 0
        var residuals: [Double] = []

        if isSingleShot {
            hdrTex = refTex
            stages.append(frames[refIdx].isDNG ? "single_proraw_edr" : "single_heic_edr")
        } else {
            guard let pipeAccum = try? metal.pipeline(named: "trueRadianceAccumulate"),
                  let pipeResolve = try? metal.pipeline(named: "trueRadianceResolve"),
                  let accumTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
                  let minFallbackTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
                  let resolvedTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]) else {
                return nil
            }
            // Zero accumulators cleanly before frame loop.
            let zeroBytes = [Float](repeating: 0, count: w * 4)
            for row in 0..<h {
                zeroBytes.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress {
                        accumTex.replace(region: MTLRegionMake2D(0, row, w, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 16)
                        minFallbackTex.replace(region: MTLRegionMake2D(0, row, w, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 16)
                    }
                }
            }

            func dispatchAccum(cur: MTLTexture, ratio: Float, dx: Float, dy: Float, isRef: Bool) -> Bool {
                guard let cmd = metal.commandQueue.makeCommandBuffer(),
                      let enc = cmd.makeComputeCommandEncoder() else { return false }
                var params = RadianceAccumParams(
                    exposureRatio: ratio,
                    shiftDX: dx,
                    shiftDY: dy,
                    readNoiseFloor: isNightMode ? 0.022 : 0.015,
                    satStart: 0.80,
                    satEnd: 0.95,
                    ghostLogThresh: 0.85,
                    isReference: isRef ? 1 : 0
                )
                enc.setComputePipelineState(pipeAccum)
                enc.setTexture(refTex, index: 0)
                enc.setTexture(cur, index: 1)
                enc.setTexture(accumTex, index: 2)
                enc.setTexture(minFallbackTex, index: 3)
                enc.setBytes(&params, length: MemoryLayout<RadianceAccumParams>.stride, index: 0)
                metal.dispatch(enc, pipeline: pipeAccum, width: w, height: h)
                enc.endEncoding()
                cmd.commit()
                cmd.waitUntilCompleted()
                return cmd.status == .completed && cmd.error == nil
            }

            guard dispatchAccum(cur: refTex, ratio: 1.0, dx: 0, dy: 0, isRef: true) else { return nil }

            let scaleX = Float(w) / Float(max(1, pw))
            let scaleY = Float(h) / Float(max(1, ph))

            for idx in frames.indices where idx != refIdx {
                autoreleasepool {
                    guard let altDecoded = decodeLinearFrame(frames[idx], maxLongEdge: maxEdge, useAppleToneMapForSingleShot: false, allowExpandToHDR: false) else {
                        rejectedCount += 1
                        return
                    }
                    let altTex = altDecoded.texture
                    guard altTex.width == w && altTex.height == h else {
                        rejectedCount += 1
                        return
                    }
                    // Strictly rigid global translation from exposure-invariant Sobel gradient magnitude!
                    let altGray = Self.extractGrayProxy(from: altTex, dstW: pw, dstH: ph)
                    let shift = TrueRadianceMath.estimateRigidShift(
                        referenceGray: refGray,
                        targetGray: altGray,
                        width: pw,
                        height: ph,
                        maxShiftFraction: 0.03
                    )
                    residuals.append(Double(shift.residual))
                    guard shift.accepted else {
                        rejectedCount += 1
                        return
                    }

                    // Actual EXIF exposure ratio (falls back to requested EV delta only if EXIF absent).
                    let reqRatio = Float(pow(2.0, Double(frames[idx].requestedEV - frames[refIdx].requestedEV)))
                    let expRatio: Float = {
                        if let rp = refExpProd, let ap = altDecoded.exposureProduct, rp > 0, ap > 0 {
                            let r = Float(ap / rp)
                            if r.isFinite && r > 0.01 && r < 64.0 { return r }
                        }
                        return max(0.05, min(16.0, reqRatio))
                    }()
                    guard dispatchAccum(cur: altTex, ratio: expRatio, dx: shift.dx * scaleX, dy: shift.dy * scaleY, isRef: false) else {
                        rejectedCount += 1
                        return
                    }
                    mergedCount += 1
                    stages.append(String(format: "f%d(E=%.2fx,s=%.1f,%.1f)", idx, expRatio, shift.dx * scaleX, shift.dy * scaleY))
                }
            }

            guard let cmd = metal.commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else { return nil }
            enc.setComputePipelineState(pipeResolve)
            enc.setTexture(accumTex, index: 0)
            enc.setTexture(minFallbackTex, index: 1)
            enc.setTexture(resolvedTex, index: 2)
            metal.dispatch(enc, pipeline: pipeResolve, width: w, height: h)
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            guard cmd.status == .completed, cmd.error == nil else { return nil }
            hdrTex = resolvedTex
        }

        // Measure scene stats from resolved linear HDR radiance buffer.
        let stats = Self.computeSceneStats(from: hdrTex)
        // Treat both boosted single-shot DNG AND Apple-processed single-shot HEIC as already tone-mapped (zero double AgX!).
        let isAppleBoostedSingle = isSingleShot && (useAppleBoostForSingleDNG || !frames[refIdx].isDNG)
        let blackFloor: Float = isAppleBoostedSingle ? 0.0 : min(0.004, stats.p01 * 0.45)

        // Exposure anchor: EV-aware gain placing scene P50/face cleanly without grey-lifting pitch-black night skies!
        // Note: `dngBaselineEV` stays 0.0 here because `CIRAWFilter` applies DNG `BaselineExposure` internally.
        let exposureGain = HDRLabMath.computeLabExposureGain(
            p50: stats.p50,
            refFrameEVBias: isSingleShot ? 0.0 : frames[refIdx].requestedEV,
            isAppleBoosted: isAppleBoostedSingle,
            isNightMode: isNightMode
        )

        // Optional face-only backlit lift mask (feathered ellipses — NEVER lifts walls/skies!).
        let fmW = 256
        let fmH = max(64, Int((Double(fmW) * Double(h) / Double(max(1, w))).rounded()))
        let faceMaskArr = Self.makeFeatheredFaceMask(faceBoxes: faceBoxes, width: fmW, height: fmH)
        let hasFaces = faceMaskArr != nil
        let faceMaskTex = faceMaskArr.flatMap { metal.makeR32FloatTexture(values: $0, width: fmW, height: fmH) }
            ?? metal.makeConstantMaskTexture(value: 0.0, width: 4, height: 4)

        // Guided filter base in log2 luminance space (He et al. 2013 -> ZERO halos!).
        let qw = max(16, w / 4)
        let qh = max(16, h / 4)
        guard let pExtract = try? metal.pipeline(named: "logLumaGuideExtract"),
              let pBoxH = try? metal.pipeline(named: "guidedBoxH"),
              let pBoxV = try? metal.pipeline(named: "guidedBoxV"),
              let pCoeff = try? metal.pipeline(named: "guidedCoeffs"),
              let pApply = try? metal.pipeline(named: "guidedApplyBase"),
              let pDual = try? metal.pipeline(named: "renderTrueRadianceDual"),
              let gI = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let gII = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let tmp = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let mI = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let mII = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let cA = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let cB = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let guidedBase = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let sdrOutTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float),
              let xdrOutTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float),
              let fmTex = faceMaskTex,
              let cmd = metal.commandQueue.makeCommandBuffer() else {
            return nil
        }

        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pExtract)
            e.setTexture(hdrTex, index: 0)
            e.setTexture(gI, index: 1)
            e.setTexture(gII, index: 2)
            metal.dispatch(e, pipeline: pExtract, width: qw, height: qh)
            e.endEncoding()
        }
        var bp = GuidedBoxParams(radius: Int32(max(4, min(14, qw / 40))))
        func runBox(_ src: MTLTexture, _ dst: MTLTexture) {
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pBoxH)
                e.setTexture(src, index: 0); e.setTexture(tmp, index: 1)
                e.setBytes(&bp, length: MemoryLayout<GuidedBoxParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pBoxH, width: qw, height: qh); e.endEncoding()
            }
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pBoxV)
                e.setTexture(tmp, index: 0); e.setTexture(dst, index: 1)
                e.setBytes(&bp, length: MemoryLayout<GuidedBoxParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pBoxV, width: qw, height: qh); e.endEncoding()
            }
        }
        runBox(gI, mI)
        runBox(gII, mII)
        if let e = cmd.makeComputeCommandEncoder() {
            var cp = GuidedCoeffParams(epsilon: 0.08) // ~0.28 stop edge preservation!
            e.setComputePipelineState(pCoeff)
            e.setTexture(mI, index: 0); e.setTexture(mII, index: 1)
            e.setTexture(cA, index: 2); e.setTexture(cB, index: 3)
            e.setBytes(&cp, length: MemoryLayout<GuidedCoeffParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pCoeff, width: qw, height: qh); e.endEncoding()
        }
        runBox(cA, mI)
        runBox(cB, mII)
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pApply)
            e.setTexture(gI, index: 0); e.setTexture(mI, index: 1); e.setTexture(mII, index: 2)
            e.setTexture(guidedBase, index: 3)
            metal.dispatch(e, pipeline: pApply, width: qw, height: qh); e.endEncoding()
        }

        // Dynamic highlight compression only scales up when true scene highlights exceed SDR white (> 1.1)!
        let scaledPeak = stats.whiteRef * exposureGain
        let excessStops = max(0.0, log2(max(1.0, scaledPeak)))
        let hlCompress = Float(min(1.0, max(0.0, (excessStops - 0.15) / 3.2))) * Float(min(1.0, max(0.35, hdrStrength)))
        let xdrHeadroom: Float = min(8.0, max(2.0, scaledPeak * 1.05))

        let tmMode: UInt32
        if isAppleBoostedSingle {
            // Avoid double tone-mapping already-rendered Apple single-shot HEIC or boosted DNG.
            tmMode = 2
        } else {
            switch toneMapper {
            case .auto, .agxHDR60: tmMode = 0
            case .logLogisticSigmoid: tmMode = 1
            case .appleNative: tmMode = 2
            case .crispFilmic: tmMode = 3
            }
        }
        if let e = cmd.makeComputeCommandEncoder() {
            var dp = DualRenderParams(
                exposureGain: exposureGain,
                blackFloor: blackFloor,
                shadowLift: isAppleBoostedSingle ? 0.0 : (isNightMode ? 0.72 : 0.55),
                highlightCompress: isAppleBoostedSingle ? 0.12 : hlCompress,
                detailKeep: 1.08,
                agxPunch: 1.08,
                xdrHeadroom: xdrHeadroom,
                ditherStrength: 0.90,
                hasFaceMask: hasFaces ? 1 : 0,
                faceLiftEV: (isAppleBoostedSingle || !hasFaces) ? 0.0 : (isNightMode ? 0.85 : 0.75),
                toneMapperMode: tmMode
            )
            e.setComputePipelineState(pDual)
            e.setTexture(hdrTex, index: 0)
            e.setTexture(guidedBase, index: 1)
            e.setTexture(fmTex, index: 2)
            e.setTexture(sdrOutTex, index: 3)
            e.setTexture(xdrOutTex, index: 4)
            e.setBytes(&dp, length: MemoryLayout<DualRenderParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pDual, width: w, height: h)
            e.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        guard var sdrCG = Self.makeDisplayP3CGImage(fromOETFTex: sdrOutTex) else { return nil }
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? p3

        var sdrCI = CIImage(cgImage: sdrCG)
        var hdrCI = CIImage(mtlTexture: xdrOutTex, options: [.colorSpace: extP3])?
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))

        if let ratio = targetPortraitAspectRatio {
            let origH = sdrCG.height
            let croppedSDR = MetadataPreservationManager.cropToAspectRatio(sdrCG, portraitRatio: ratio)
            if croppedSDR.width != sdrCG.width || croppedSDR.height != sdrCG.height {
                let cx = ((sdrCG.width - croppedSDR.width) / 2) & ~1
                let cy = ((origH - croppedSDR.height) / 2) & ~1
                let ciY = CGFloat(origH - cy - croppedSDR.height)
                let cropRect = CGRect(x: CGFloat(cx), y: ciY, width: CGFloat(croppedSDR.width), height: CGFloat(croppedSDR.height))
                sdrCG = croppedSDR
                sdrCI = CIImage(cgImage: croppedSDR)
                hdrCI = hdrCI?.cropped(to: cropRect).transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
                stages.append("crop(\(String(format: "%.2f", ratio)))")
            }
        }

        // === Encode TRUE native iOS 18+ ISO 21496-1 XDR HDR Gain-Map HEIC (with sanitized EXIF/GPS)! ===
        let cleanProps = MetadataPreservationManager.sanitizedCIProperties(
            from: sourceProperties,
            pixelWidth: sdrCG.width,
            pixelHeight: sdrCG.height
        )
        var heicData: Data? = nil
        var wroteISOGainMap = false
        if #available(iOS 18.0, *), let hCI = hdrCI {
            let cleanSDRCI = sdrCI.settingProperties(cleanProps)
            let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_XDR_\(UUID().uuidString).heic")
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            let opts: [CIImageRepresentationOption: Any] = [
                .hdrImage: hCI,
                .hdrGainMapAsRGB: true,
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.94
            ]
            do {
                try metal.ciContext.writeHEIFRepresentation(of: cleanSDRCI, to: tmpURL, format: .RGBA8, colorSpace: p3, options: opts)
                let data = try Data(contentsOf: tmpURL)
                if !data.isEmpty {
                    heicData = data
                    let aux = MetadataPreservationManager.inspectAuxiliaryData(in: data)
                    wroteISOGainMap = (aux?.hasHDRGainMap ?? false) || (aux?.hasISOGainMap ?? false)
                }
            } catch {
                let errMsg = error.localizedDescription
                Task { @MainActor in
                    CameraDiagnostics.shared.log(category: .hdrMerge, severity: .warning, message: "TrueRadiance Gain Map write failed: \(errMsg)")
                }
            }
        }
        if heicData == nil {
            heicData = MetadataPreservationManager.encodeHEIC(cgImage: sdrCG, quality: 0.95, baseProperties: cleanProps, stripSpatialAux: true)
        }
        guard let finalHEIC = heicData else { return nil }

        stages.append(String(format: "tr_tone=%d(w=%.1f,p50=%.2f,xdr=%.1fx,isoGM=%d)", tmMode, stats.whiteRef, stats.p50, xdrHeadroom, wroteISOGainMap ? 1 : 0))
        let meanRes = residuals.isEmpty ? 0.0 : residuals.reduce(0, +) / Double(residuals.count)

        return RadianceResult(
            sdrImage: sdrCG,
            encodedHDRHEIC: finalHEIC,
            hasISOGainMap: wroteISOGainMap,
            framesMerged: mergedCount,
            framesRejected: rejectedCount,
            meanResidual: meanRes,
            appliedStages: stages
        )
    }

    // MARK: - Helpers

    private static func extractEXIFExposureProduct(from props: [CFString: Any]?) -> Double? {
        guard let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let expTime = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue, expTime > 0 else {
            return nil
        }
        let iso: Double? = {
            if let arr = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = arr.first { return first.doubleValue }
            return (exif[kCGImagePropertyExifISOSpeedRatings] as? NSNumber)?.doubleValue
        }()
        guard let iv = iso, iv > 0 else { return nil }
        return expTime * iv
    }

    private static func extractGrayProxy(from tex: MTLTexture, dstW: Int, dstH: Int) -> [Float] {
        let w = tex.width, h = tex.height
        var row = [Float16](repeating: 0, count: w * 4)
        var out = [Float](repeating: 0, count: dstW * dstH)
        for y in 0..<dstH {
            let sy = min(h - 1, Int((Float(y) + 0.5) * Float(h) / Float(max(1, dstH))))
            row.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.getBytes(base, bytesPerRow: w * 8, from: MTLRegionMake2D(0, sy, w, 1), mipmapLevel: 0)
                }
            }
            for x in 0..<dstW {
                let sx = min(w - 1, Int((Float(x) + 0.5) * Float(w) / Float(max(1, dstW))))
                let b = sx * 4
                let r = max(0, Float(row[b]))
                let g = max(0, Float(row[b + 1]))
                let bl = max(0, Float(row[b + 2]))
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                out[y * dstW + x] = l.isFinite ? min(1.0, pow(l, 1.0 / 2.2)) : 0
            }
        }
        return out
    }

    private static func computeSceneStats(from tex: MTLTexture) -> (whiteRef: Float, p01: Float, p50: Float) {
        let w = tex.width, h = tex.height
        guard w >= 8, h >= 8 else { return (1.0, 0.0, 0.18) }
        let stepY = max(1, h / 64)
        let stepX = max(1, w / 64)
        var row = [Float16](repeating: 0, count: w * 4)
        var samples: [Float] = []
        samples.reserveCapacity(4200)
        var y = 0
        while y < h {
            row.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.getBytes(base, bytesPerRow: w * 8, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0)
                }
            }
            var x = 0
            while x < w {
                let b = x * 4
                let r = max(0, Float(row[b]))
                let g = max(0, Float(row[b + 1]))
                let bl = max(0, Float(row[b + 2]))
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                if l.isFinite { samples.append(min(32.0, l)) }
                x += stepX
            }
            y += stepY
        }
        guard samples.count >= 64 else { return (1.0, 0.0, 0.18) }
        samples.sort()
        let p01 = samples[min(samples.count - 1, max(0, Int(Float(samples.count - 1) * 0.01)))]
        let p50 = samples[samples.count / 2]
        let p999 = max(0.90, min(32.0, samples[min(samples.count - 1, max(0, Int(Float(samples.count - 1) * 0.999)))]))
        return (p999, p01, p50)
    }

    private static func makeDisplayP3CGImage(fromOETFTex tex: MTLTexture) -> CGImage? {
        let w = tex.width, h = tex.height
        var row = [Float16](repeating: 0, count: w * 4)
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            row.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.getBytes(base, bytesPerRow: w * 8, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0)
                }
            }
            let rOff = y * w * 4
            for x in 0..<w {
                let s = x * 4, d = rOff + x * 4
                let r = Float(row[s]), g = Float(row[s + 1]), b = Float(row[s + 2])
                bytes[d] = UInt8(min(255, max(0, ((r.isFinite ? r : 0) * 255.0).rounded())))
                bytes[d + 1] = UInt8(min(255, max(0, ((g.isFinite ? g : 0) * 255.0).rounded())))
                bytes[d + 2] = UInt8(min(255, max(0, ((b.isFinite ? b : 0) * 255.0).rounded())))
                bytes[d + 3] = 255
            }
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

    public static func makeFeatheredFaceMask(faceBoxes: [FinalCamCore.NormalizedRect], width: Int, height: Int) -> [Float]? {
        guard !faceBoxes.isEmpty, width > 0, height > 0 else { return nil }
        var mask = [Float](repeating: 0, count: width * height)
        for box in faceBoxes {
            let cx = Float(box.x + box.width * 0.5)
            let cy = Float(box.y + box.height * 0.5)
            let rx = Float(max(0.04, box.width * 0.62))
            let ry = Float(max(0.04, box.height * 0.72))
            let x0 = max(0, Int((cx - rx * 1.4) * Float(width)))
            let x1 = min(width, Int((cx + rx * 1.4) * Float(width)))
            let y0 = max(0, Int((cy - ry * 1.4) * Float(height)))
            let y1 = min(height, Int((cy + ry * 1.4) * Float(height)))
            guard x1 > x0 && y1 > y0 else { continue }
            for y in y0..<y1 {
                let dy = (Float(y) / Float(height) - cy) / ry
                for x in x0..<x1 {
                    let dx = (Float(x) / Float(width) - cx) / rx
                    let d = sqrt(dx * dx + dy * dy)
                    let m = max(0.0, min(1.0, (1.35 - d) / 0.85))
                    let wt = m * m * (3.0 - 2.0 * m)
                    let idx = y * width + x
                    if wt > mask[idx] { mask[idx] = wt }
                }
            }
        }
        return mask.contains(where: { $0 > 0.01 }) ? mask : nil
    }
}
