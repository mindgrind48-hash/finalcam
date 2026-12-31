import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

/// Unified non-destructive rendering pipeline executing:
/// Base Image (HEIC / Merged HDR / optional DNG RAW via `CIRAWFilter`)
/// -> WB/Tint -> Tone/HDR -> Skin/Texture/Grain -> Film Look/3D LUT/Halation
/// -> Depth/Optical Bokeh -> Straighten/Auto-Perspective/Crop
/// -> Optional native iOS 18+ ISO 21496-1 HDR Gain Map export!
public final class ProcessingPipeline: Sendable {
    public struct RenderResult: Sendable {
        public let image: CGImage
        public let usedEstimatedSegmentation: Bool
        public let depthSourceUsed: DepthSourceType
        public let renderDurationMS: Double
        public let usedRAWSource: Bool
    }

    public struct ExportRenderResult: Sendable {
        public let sdrImage: CGImage
        public let encodedHEICData: Data?
        public let wroteISOGainMap: Bool
        public let depthSourceUsed: DepthSourceType
    }

    private let faceEngine = FaceDetectionEngine()
    private let segEngine = SubjectSegmentationEngine()
    private let toneEngine = ToneMappingEngine()
    private let skinEngine = SkinTextureEngine()
    private let bokehEngine = PortraitBokehEngine()

    public init() {}

    public func render(
        baseCGImage: CGImage,
        assetLayout: AssetBundleLayout?,
        recipe: EditRecipe,
        focalLengthMM: Double,
        existingDepthSource: DepthSourceType,
        rawURL: URL? = nil,
        maxDimension: Int? = nil
    ) -> RenderResult {
        let start = CFAbsoluteTimeGetCurrent()
        var workingBase = baseCGImage
        var didUseRAW = false
        if recipe.useRAWSource, let rURL = rawURL,
           let rawCG = Self.loadRAWCGImage(from: rURL, recipe: recipe, maxDimension: maxDimension) {
            workingBase = rawCG
            didUseRAW = true
        }

        if !recipe.hasVisualEdits && !didUseRAW {
            return RenderResult(
                image: workingBase,
                usedEstimatedSegmentation: false,
                depthSourceUsed: existingDepthSource,
                renderDurationMS: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                usedRAWSource: false
            )
        }

        guard let metal = MetalContext.shared,
              var currentTex = metal.makeRGBAFloatTexture(from: workingBase) else {
            let ciFallback = Self.applyCoreImageStages(to: workingBase, recipe: recipe, skipExposure: didUseRAW, skipWB: didUseRAW)
            return RenderResult(
                image: ciFallback,
                usedEstimatedSegmentation: false,
                depthSourceUsed: existingDepthSource,
                renderDurationMS: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                usedRAWSource: didUseRAW
            )
        }

        // Stage 1: HDR & Tone Balance (if RAW already applied exposure, avoid double-applying exposureEV).
        let effExposureEV = didUseRAW ? 0.0 : recipe.exposureEV
        let needsTone = recipe.toneEnabled && (
            abs(effExposureEV) > 0.001
                || recipe.hdrBalance > 0.001
                || recipe.highlightRecovery > 0.001
                || recipe.shadowLift > 0.001
                || abs(recipe.contrast) > 0.001
                || abs(recipe.vibrance) > 0.001
        )

        if needsTone,
           let toned = toneEngine.applyToneMap(
               input: currentTex,
               faceMask: nil,
               exposureEV: effExposureEV,
               highlightRecovery: recipe.highlightRecovery,
               shadowLift: recipe.shadowLift,
               hdrBalance: recipe.hdrBalance,
               contrast: recipe.contrast,
               vibrance: recipe.vibrance
           ) {
            currentTex = toned
        }

        // Stage 2: Skin Smoothing, Texture, Detail Preservation & Film Grain (gated by `skinTextureEnabled`).
        var usedEstimatedSeg = false
        let needsSkinOrTexture = recipe.skinTextureEnabled && (
            recipe.skinSmoothing > 0.001
                || abs(recipe.textureAdjust) > 0.001
                || recipe.filmGrainIntensity > 0.001
                || abs(recipe.fineDetailPreservation - 0.85) > 0.001
                || recipe.skinDetailRecovery > 0.001
                || recipe.naturalSkinTone > 0.001
        )

        var cachedSeg: SubjectSegmentationEngine.SegmentationResult?
        let maskW = min(512, max(64, workingBase.width / 3))
        let maskH = max(64, Int((Double(maskW) * Double(workingBase.height) / Double(max(1, workingBase.width))).rounded()))

        func aspectMatches(_ w1: Int, _ h1: Int, _ w2: Int, _ h2: Int) -> Bool {
            guard w1 > 0, h1 > 0, w2 > 0, h2 > 0 else { return false }
            let a1 = Double(w1) / Double(h1)
            let a2 = Double(w2) / Double(h2)
            return abs(a1 - a2) <= 0.04
        }

        let loadedDepthForAspect: (header: DepthSidecarHeader, values: [Float])? = recipe.bokehEnabled ? assetLayout.flatMap {
            MetadataPreservationManager.loadDepthSidecar(dataURL: $0.depthMapURL, headerURL: $0.depthHeaderURL)
        } : nil
        // Stage 2 & 3 run BEFORE Stage 4 geometry, so retain native mattes when source isn't re-decoded from RAW!
        let segLayout = didUseRAW ? nil : assetLayout
        let unmappedRecipe: EditRecipe = {
            var r = recipe
            r.focusPoint = Self.inverseMapFocusPoint(recipe.focusPoint, imageSize: CGSize(width: workingBase.width, height: workingBase.height), recipe: recipe)
            return r
        }()

        if needsSkinOrTexture || recipe.bokehEnabled {
            let faces = faceEngine.analyzeFacesWithExclusionMask(in: workingBase, maskWidth: maskW, maskHeight: maskH)
            cachedSeg = segEngine.buildMasks(for: workingBase, assetLayout: segLayout, faceAnalysis: faces, width: maskW, height: maskH)
            usedEstimatedSeg = cachedSeg?.isEstimated ?? false
        }

        if needsSkinOrTexture, let seg = cachedSeg,
           let skinned = skinEngine.apply(to: currentTex, skinMask: seg.skinMask, maskWidth: seg.width, maskHeight: seg.height, recipe: recipe) {
            currentTex = skinned
        }

        // Stage 3: Depth-Aware Optical Bokeh (hardware depth first when aspect matches, then AI Depth, then Vision fallback).
        var depthUsed: DepthSourceType = .none
        if recipe.bokehEnabled {
            let loadedDepth: (header: DepthSidecarHeader, values: [Float])? = {
                guard let ld = loadedDepthForAspect else { return nil }
                return aspectMatches(ld.header.width, ld.header.height, workingBase.width, workingBase.height) ? ld : nil
            }()
            if let ld = loadedDepth {
                depthUsed = ld.header.source
                let metricDepth: [Float] = ld.header.isDisparity
                    ? ld.values.map { ($0.isFinite && $0 > 0.01) ? min(20.0, 1.0 / $0) : 0.0 }
                    : ld.values.map { ($0.isFinite && $0 > 0.05) ? $0 : 0.0 }
                let matte = cachedSeg?.personMask ?? []
                if let boked = bokehEngine.apply(
                    to: currentTex,
                    depthValues: metricDepth,
                    depthWidth: ld.header.width,
                    depthHeight: ld.header.height,
                    subjectMatte: matte,
                    matteWidth: cachedSeg?.width ?? 0,
                    matteHeight: cachedSeg?.height ?? 0,
                    focalLengthMM: focalLengthMM,
                    recipe: unmappedRecipe
                ) {
                    currentTex = boked
                }
            } else if let layout = assetLayout,
                      let ai = AIDepthEstimator.shared.depth(for: workingBase, key: "\(layout.rootDirectory.path)_\(didUseRAW ? "raw" : "base")") {
                depthUsed = .estimatedNeural
                usedEstimatedSeg = true
                if let boked = bokehEngine.apply(
                    to: currentTex, depthValues: ai.values, depthWidth: ai.width, depthHeight: ai.height,
                    subjectMatte: cachedSeg?.personMask ?? [], matteWidth: cachedSeg?.width ?? 0,
                    matteHeight: cachedSeg?.height ?? 0, focalLengthMM: focalLengthMM, recipe: unmappedRecipe) {
                    currentTex = boked
                }
            } else if let seg = cachedSeg, seg.personMask.contains(where: { $0 > 0.25 }) {
                let pseudoDepth = seg.personMask.map { Float(1.5 + (1.0 - $0) * 3.5) }
                depthUsed = .estimatedVision
                usedEstimatedSeg = true
                if let boked = bokehEngine.apply(
                    to: currentTex,
                    depthValues: pseudoDepth,
                    depthWidth: seg.width,
                    depthHeight: seg.height,
                    subjectMatte: seg.personMask,
                    matteWidth: seg.width,
                    matteHeight: seg.height,
                    focalLengthMM: focalLengthMM,
                    recipe: unmappedRecipe
                ) {
                    currentTex = boked
                }
            }
        }

        let metalCG = metal.makeCGImage(from: currentTex) ?? workingBase
        // Stage 4: Core Image finishing (Temperature/Tint, Film Looks / .cube 3D LUT, Halation, Straighten, Crop, Auto-Perspective).
        let finalCG = Self.applyCoreImageStages(to: metalCG, recipe: recipe, skipExposure: true, skipWB: didUseRAW)

        return RenderResult(
            image: finalCG,
            usedEstimatedSegmentation: usedEstimatedSeg,
            depthSourceUsed: depthUsed,
            renderDurationMS: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
            usedRAWSource: didUseRAW
        )
    }

    /// Exports an edited photograph **retaining true ISO 21496-1 XDR HDR Gain Map** on iOS 18+
    /// whenever the source asset carried an HDR/ISO gain map or originated from a linear DNG RAW.
    public func renderForExport(
        baseURL: URL,
        assetLayout: AssetBundleLayout?,
        recipe: EditRecipe,
        focalLengthMM: Double,
        existingDepthSource: DepthSourceType,
        rawURL: URL? = nil,
        maxDimension: Int = 3072
    ) -> ExportRenderResult? {
        guard let baseCG = Self.loadDisplayCGImage(from: baseURL, maxDimension: maxDimension) else {
            return nil
        }
        let baseData = try? Data(contentsOf: baseURL)
        let baseAux = baseData.flatMap { MetadataPreservationManager.inspectAuxiliaryData(in: $0) }
        let res = render(
            baseCGImage: baseCG,
            assetLayout: assetLayout,
            recipe: recipe,
            focalLengthMM: focalLengthMM,
            existingDepthSource: existingDepthSource,
            rawURL: rawURL,
            maxDimension: maxDimension
        )

        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? p3
        let hadGainMap = (baseAux?.hasHDRGainMap ?? false) || (baseAux?.hasISOGainMap ?? false) || res.usedRAWSource
        let canPreserveSourceGainMap = hadGainMap && !recipe.invalidatesSourceHDRGainMap
        var wroteGM = false
        var outHEIC: Data? = nil

        if #available(iOS 18.0, *), canPreserveSourceGainMap, let metal = MetalContext.shared {
            var hdrCI: CIImage? = nil
            if res.usedRAWSource, let rURL = rawURL,
               let f = Self.makeConfiguredRAWFilter(url: rURL, recipe: recipe, maxDimension: maxDimension, forExportHDR: true) {
                hdrCI = f.outputImage
            } else if let data = baseData {
                hdrCI = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true])
            }
            if var hCI = hdrCI {
                // Match exposure, WB/tint, look, and geometry on the HDR image so the gain map never cancels edits.
                hCI = Self.matchGeometryAndColor(
                    hCI,
                    targetSize: CGSize(width: res.image.width, height: res.image.height),
                    recipe: recipe,
                    skipExposure: res.usedRAWSource,
                    skipWB: res.usedRAWSource
                )
                let cleanProps = MetadataPreservationManager.sanitizedCIProperties(
                    from: baseAux?.properties,
                    pixelWidth: res.image.width,
                    pixelHeight: res.image.height
                )
                let sdrCI = CIImage(cgImage: res.image).settingProperties(cleanProps)
                let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_EditXDR_\(UUID().uuidString).heic")
                defer { try? FileManager.default.removeItem(at: tmpURL) }
                let opts: [CIImageRepresentationOption: Any] = [
                    .hdrImage: hCI.settingAlphaOne(in: hCI.extent),
                    .hdrGainMapAsRGB: true,
                    CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95
                ]
                do {
                    try metal.ciContext.writeHEIFRepresentation(of: sdrCI, to: tmpURL, format: .RGBA8, colorSpace: p3, options: opts)
                    let data = try Data(contentsOf: tmpURL)
                    if !data.isEmpty {
                        outHEIC = data
                        let outAux = MetadataPreservationManager.inspectAuxiliaryData(in: data)
                        wroteGM = (outAux?.hasHDRGainMap ?? false) || (outAux?.hasISOGainMap ?? false)
                    }
                } catch {
                    let msg = error.localizedDescription
                    Task { @MainActor in
                        CameraDiagnostics.shared.log(category: .imageSave, severity: .warning, message: "Edited XDR Gain Map write failed: \(msg)")
                    }
                }
            }
            _ = extP3
        }

        if outHEIC == nil {
            let cleanFallbackProps = MetadataPreservationManager.sanitizedCIProperties(
                from: baseAux?.properties,
                pixelWidth: res.image.width,
                pixelHeight: res.image.height
            )
            outHEIC = MetadataPreservationManager.encodeHEIC(
                cgImage: res.image,
                quality: 0.95,
                baseProperties: cleanFallbackProps,
                auxiliaryItems: MetadataPreservationManager.removingGainMaps(baseAux?.auxiliaryItems ?? []),
                stripSpatialAux: true
            )
        }
        return ExportRenderResult(sdrImage: res.image, encodedHEICData: outHEIC, wroteISOGainMap: wroteGM, depthSourceUsed: res.depthSourceUsed)
    }

    /// Shared configured `CIRAWFilter` builder ensuring SDR preview and HDR export use identical RAW settings.
    public static func makeConfiguredRAWFilter(
        url: URL,
        recipe: EditRecipe,
        maxDimension: Int?,
        forExportHDR: Bool = false
    ) -> CIRAWFilter? {
        guard let rawData = try? Data(contentsOf: url),
              let filter = CIRAWFilter(imageData: rawData, identifierHint: nil) else {
            return nil
        }
        filter.isDraftModeEnabled = false
        filter.boostAmount = 0.85
        if filter.isLocalToneMapSupported {
            filter.localToneMapAmount = 0.65
        }
        filter.extendedDynamicRangeAmount = forExportHDR ? 1.6 : 0.0
        filter.isGamutMappingEnabled = true
        filter.isLensCorrectionEnabled = true
        if recipe.toneEnabled {
            filter.exposure = Float(recipe.exposureEV)
            if abs(recipe.whiteBalanceShiftK) > 1.0 {
                filter.neutralTemperature = max(2000, min(12000, filter.neutralTemperature + Float(recipe.whiteBalanceShiftK)))
            }
            if abs(recipe.tintShift) > 0.1 {
                filter.neutralTint = max(-150, min(150, filter.neutralTint + Float(recipe.tintShift) * 2.0))
            }
        }
        if let maxD = maxDimension {
            let longest = max(filter.nativeSize.width, filter.nativeSize.height)
            if longest > CGFloat(maxD) && longest > 1 {
                filter.scaleFactor = Float(CGFloat(maxD) / longest)
            }
        }
        return filter
    }

    /// True linear DNG / Apple ProRAW loader via `CIRAWFilter` exposing raw exposure & WB/Tint recovery.
    public static func loadRAWCGImage(from url: URL, recipe: EditRecipe, maxDimension: Int? = nil) -> CGImage? {
        guard let filter = makeConfiguredRAWFilter(url: url, recipe: recipe, maxDimension: maxDimension, forExportHDR: false),
              let out = filter.outputImage else {
            return nil
        }
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return MetalContext.shared?.ciContext.createCGImage(out, from: out.extent, format: .RGBA8, colorSpace: p3)
            ?? CIContext(options: [.useSoftwareRenderer: false]).createCGImage(out, from: out.extent, format: .RGBA8, colorSpace: p3)
    }

    private static func applyCoreImageStages(
        to image: CGImage,
        recipe: EditRecipe,
        skipExposure: Bool = false,
        skipWB: Bool = false
    ) -> CGImage {
        let needsWB = !skipWB && recipe.toneEnabled && (abs(recipe.whiteBalanceShiftK) > 1.0 || abs(recipe.tintShift) > 0.1)
        let needsLook = (recipe.filmLookID != "natural" && recipe.filmLookIntensity > 0.001) || recipe.halationIntensity > 0.001
        let needsGeom = abs(recipe.straightenDegrees) > 0.05 || recipe.cropAspectPreset != "free" || recipe.autoPerspective
        let needsExp = !skipExposure && recipe.toneEnabled && abs(recipe.exposureEV) > 0.001
        guard needsWB || needsLook || needsGeom || needsExp else { return image }

        var ci = CIImage(cgImage: image)
        if needsExp {
            ci = ci.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: recipe.exposureEV])
        }
        if needsWB {
            // CITemperatureAndTint: raising inputNeutral relative to targetNeutral warms (+K -> warmer), matching CIRAWFilter.
            ci = ci.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: max(2000, min(12000, 6500 + recipe.whiteBalanceShiftK)), y: recipe.tintShift * 2.0),
                "inputTargetNeutral": CIVector(x: 6500, y: 0)
            ])
        }
        if needsLook {
            ci = FilmLookEngine.apply(to: ci, lookID: recipe.filmLookID, intensity: recipe.filmLookIntensity, halation: recipe.halationIntensity)
        }
        if needsGeom {
            ci = applyGeometry(to: ci, recipe: recipe)
        }
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return MetalContext.shared?.ciContext.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: p3)
            ?? CIContext(options: [.useSoftwareRenderer: false]).createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: p3)
            ?? image
    }

    private static func matchGeometryAndColor(
        _ input: CIImage,
        targetSize: CGSize,
        recipe: EditRecipe,
        skipExposure: Bool,
        skipWB: Bool
    ) -> CIImage {
        var ci = input
        if !skipExposure && recipe.toneEnabled && abs(recipe.exposureEV) > 0.001 {
            ci = ci.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: recipe.exposureEV])
        }
        if !skipWB && recipe.toneEnabled && (abs(recipe.whiteBalanceShiftK) > 1.0 || abs(recipe.tintShift) > 0.1) {
            ci = ci.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: max(2000, min(12000, 6500 + recipe.whiteBalanceShiftK)), y: recipe.tintShift * 2.0),
                "inputTargetNeutral": CIVector(x: 6500, y: 0)
            ])
        }
        if (recipe.filmLookID != "natural" && recipe.filmLookIntensity > 0.001) || recipe.halationIntensity > 0.001 {
            ci = FilmLookEngine.apply(to: ci, lookID: recipe.filmLookID, intensity: recipe.filmLookIntensity, halation: recipe.halationIntensity, preserveHDRHeadroom: true)
        }
        if abs(recipe.straightenDegrees) > 0.05 || recipe.cropAspectPreset != "free" || recipe.autoPerspective {
            ci = applyGeometry(to: ci, recipe: recipe)
        }
        let ext = ci.extent
        if ext.width > 1, ext.height > 1 {
            ci = ci.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
            if abs(ext.width - targetSize.width) > 1 || abs(ext.height - targetSize.height) > 1 {
                ci = ci.transformed(by: CGAffineTransform(scaleX: targetSize.width / ext.width, y: targetSize.height / ext.height))
            }
            ci = ci.cropped(to: CGRect(origin: .zero, size: targetSize))
        }
        return ci
    }

    /// Maps a user-tapped focus point on the post-geometry image back onto pre-geometry source coordinates.
    private static func inverseMapFocusPoint(_ pt: NormalizedPoint, imageSize: CGSize, recipe: EditRecipe) -> NormalizedPoint {
        var x = pt.x, y = pt.y
        let targetRatio: Double? = {
            switch recipe.cropAspectPreset {
            case "1:1": return 1.0; case "4:3": return 4.0 / 3.0; case "3:4": return 3.0 / 4.0
            case "16:9": return 16.0 / 9.0; case "9:16": return 9.0 / 16.0; default: return nil
            }
        }()
        if let ratio = targetRatio, imageSize.width > 1, imageSize.height > 1 {
            let cur = Double(imageSize.width / imageSize.height)
            if abs(cur - ratio) > 0.015 {
                if cur > ratio {
                    let frac = ratio / cur
                    x = 0.5 + (x - 0.5) * frac
                } else {
                    let frac = cur / ratio
                    y = 0.5 + (y - 0.5) * frac
                }
            }
        }
        if abs(recipe.straightenDegrees) > 0.05 {
            let rad = recipe.straightenDegrees * .pi / 180.0
            let c = abs(cos(rad)), s = abs(sin(rad))
            let w = max(1.0, Double(imageSize.width)), h = max(1.0, Double(imageSize.height))
            let scale = max((w * c + h * s) / w, (w * s + h * c) / h)
            let dx = (x - 0.5) / scale
            let dy = (y - 0.5) / scale
            x = 0.5 + dx * cos(-rad) - dy * sin(-rad)
            y = 0.5 + dx * sin(-rad) + dy * cos(-rad)
        }
        return NormalizedPoint(x: x, y: y)
    }

    private static func applyGeometry(to input: CIImage, recipe: EditRecipe) -> CIImage {
        var ci = input
        if recipe.autoPerspective {
            let ext = ci.extent
            let inset = ext.width * 0.035
            if let persp = CIFilter(name: "CIPerspectiveCorrection", parameters: [
                kCIInputImageKey: ci,
                "inputTopLeft": CIVector(x: ext.minX + inset, y: ext.maxY),
                "inputTopRight": CIVector(x: ext.maxX - inset, y: ext.maxY),
                "inputBottomLeft": CIVector(x: ext.minX, y: ext.minY),
                "inputBottomRight": CIVector(x: ext.maxX, y: ext.minY)
            ])?.outputImage {
                ci = persp.transformed(by: CGAffineTransform(translationX: -persp.extent.minX, y: -persp.extent.minY))
            }
        }

        if abs(recipe.straightenDegrees) > 0.05 {
            // Core Image uses Y-up space: negate clockwise UI angle so tilt direction matches visual preview.
            let rad = -recipe.straightenDegrees * .pi / 180.0
            let ext = ci.extent
            let w = ext.width, h = ext.height
            let c = abs(cos(rad)), s = abs(sin(rad))
            let scale = max((w * c + h * s) / max(1, w), (w * s + h * c) / max(1, h))
            let cx = ext.midX, cy = ext.midY
            let t = CGAffineTransform(translationX: cx, y: cy)
                .rotated(by: rad)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -cx, y: -cy)
            ci = ci.clampedToExtent().transformed(by: t).cropped(to: ext).transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        }

        let targetRatio: Double? = {
            switch recipe.cropAspectPreset {
            case "1:1": return 1.0
            case "4:3": return 4.0 / 3.0
            case "3:4": return 3.0 / 4.0
            case "16:9": return 16.0 / 9.0
            case "9:16": return 9.0 / 16.0
            default: return nil
            }
        }()
        if let ratio = targetRatio {
            let ext = ci.extent
            let cur = Double(ext.width / max(1, ext.height))
            if abs(cur - ratio) > 0.015 {
                let rect: CGRect
                if cur > ratio {
                    let nw = (Double(ext.height) * ratio).rounded()
                    let ox = ((ext.width - CGFloat(nw)) * 0.5).rounded()
                    rect = CGRect(x: ext.minX + ox, y: ext.minY, width: CGFloat(nw), height: ext.height)
                } else {
                    let nh = (Double(ext.width) / ratio).rounded()
                    let oy = ((ext.height - CGFloat(nh)) * 0.5).rounded()
                    rect = CGRect(x: ext.minX, y: ext.minY + oy, width: ext.width, height: CGFloat(nh))
                }
                ci = ci.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            }
        }
        return ci
    }

    public static func loadDisplayCGImage(from url: URL, maxDimension: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let targetMax: Int
        if let maxDim = maxDimension {
            targetMax = max(1, maxDim)
        } else if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let w = props[kCGImagePropertyPixelWidth] as? Int ?? 1
            let h = props[kCGImagePropertyPixelHeight] as? Int ?? 1
            targetMax = max(w, h, 1)
        } else {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax
        ] as CFDictionary)
    }
}
