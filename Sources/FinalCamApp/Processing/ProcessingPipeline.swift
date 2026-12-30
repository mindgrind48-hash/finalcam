import CoreGraphics
import FinalCamCore
import Foundation
import ImageIO
import Metal

/// Unified non-destructive rendering pipeline executing:
/// Base Image (original or HDR+/Night merged base) -> Tone/HDR -> Skin/Texture/Grain -> Depth/Optical Bokeh.
public final class ProcessingPipeline: Sendable {
    public struct RenderResult: Sendable {
        public let image: CGImage
        public let usedEstimatedSegmentation: Bool
        public let depthSourceUsed: DepthSourceType
        public let effectiveFocusPoint: NormalizedPoint
        public let renderDurationMS: Double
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
        existingDepthSource: DepthSourceType
    ) -> RenderResult {
        let start = CFAbsoluteTimeGetCurrent()
        if !recipe.hasVisualEdits {
            return RenderResult(
                image: baseCGImage,
                usedEstimatedSegmentation: false,
                depthSourceUsed: existingDepthSource,
                effectiveFocusPoint: recipe.focusPoint,
                renderDurationMS: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            )
        }

        guard let metal = MetalContext.shared,
              var currentTex = metal.makeRGBAFloatTexture(from: baseCGImage) else {
            return RenderResult(
                image: baseCGImage,
                usedEstimatedSegmentation: false,
                depthSourceUsed: existingDepthSource,
                effectiveFocusPoint: recipe.focusPoint,
                renderDurationMS: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            )
        }

        // Stage 1: HDR & Tone Balance (explicitly gated by master `toneEnabled` toggle!)
        let needsTone = recipe.toneEnabled && (
            abs(recipe.exposureEV) > 0.001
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
               exposureEV: recipe.exposureEV,
               highlightRecovery: recipe.highlightRecovery,
               shadowLift: recipe.shadowLift,
               hdrBalance: recipe.hdrBalance,
               contrast: recipe.contrast,
               vibrance: recipe.vibrance
           ) {
            currentTex = toned
        }

        // Stage 2: Skin Smoothing, Texture, Detail Preservation & Film Grain (gated by `skinTextureEnabled`!)
        var usedEstimatedSeg = false
        let needsSkinOrTexture = recipe.skinTextureEnabled && (
            recipe.skinSmoothing > 0.001
                || abs(recipe.textureAdjust) > 0.001
                || recipe.filmGrainIntensity > 0.001
                || recipe.naturalSkinTone > 0.001
                || recipe.skinDetailRecovery > 0.001
        )

        var cachedSeg: SubjectSegmentationEngine.SegmentationResult?
        var cachedFaces: FaceDetectionEngine.FaceAnalysis?
        let maskW = min(512, max(64, baseCGImage.width / 3))
        let maskH = max(64, Int((Double(maskW) * Double(baseCGImage.height) / Double(max(1, baseCGImage.width))).rounded()))

        if needsSkinOrTexture || recipe.bokehEnabled {
            let faces = faceEngine.analyzeFacesWithExclusionMask(in: baseCGImage, maskWidth: maskW, maskHeight: maskH)
            cachedFaces = faces
            cachedSeg = segEngine.buildMasks(for: baseCGImage, assetLayout: assetLayout, faceAnalysis: faces, width: maskW, height: maskH)
            usedEstimatedSeg = cachedSeg?.isEstimated ?? false
        }

        if needsSkinOrTexture, let seg = cachedSeg,
           let skinned = skinEngine.apply(to: currentTex, skinMask: seg.skinMask, maskWidth: seg.width, maskHeight: seg.height, recipe: recipe) {
            currentTex = skinned
        }

        // Auto Face-Lock Focus: when bokeh is enabled without a manual tap, lock focus onto the largest detected face!
        var activeRecipe = recipe
        if recipe.bokehEnabled && !recipe.hasCustomFocusPoint,
           let primaryFace = cachedFaces?.faceBoxes.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
            activeRecipe.focusPoint = NormalizedPoint(
                x: primaryFace.x + primaryFace.width * 0.5,
                y: primaryFace.y + primaryFace.height * 0.5
            )
        }

        // Stage 3: Depth-Aware Optical Bokeh
        var depthUsed: DepthSourceType = .none
        if activeRecipe.bokehEnabled {
            let loadedDepth: (header: DepthSidecarHeader, values: [Float])? = assetLayout.flatMap {
                MetadataPreservationManager.loadDepthSidecar(dataURL: $0.depthMapURL, headerURL: $0.depthHeaderURL)
            }
            if let ld = loadedDepth {
                depthUsed = ld.header.source
                // Convert relative disparity (1/z) into metric-order depth; leave invalid/0.0 pixels as 0.0
                // so `PortraitBokehEngine.inpaintDepthHoles` fills dark-hair/glasses holes accurately!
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
                    recipe: activeRecipe
                ) {
                    currentTex = boked
                }
            } else if let layout = assetLayout,
                      let ai = AIDepthEstimator.shared.depth(for: baseCGImage, key: layout.rootDirectory.path) {
                depthUsed = .estimatedNeural
                usedEstimatedSeg = true
                if let boked = bokehEngine.apply(
                    to: currentTex, depthValues: ai.values, depthWidth: ai.width, depthHeight: ai.height,
                    subjectMatte: cachedSeg?.personMask ?? [], matteWidth: cachedSeg?.width ?? 0,
                    matteHeight: cachedSeg?.height ?? 0, focalLengthMM: focalLengthMM, recipe: activeRecipe) {
                    currentTex = boked
                }
            } else if let seg = cachedSeg, seg.personMask.contains(where: { $0 > 0.25 }) {
                // Honest fallback: invert Vision person/foreground silhouette into synthetic 2-plane depth.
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
                    recipe: activeRecipe
                ) {
                    currentTex = boked
                }
            }
        }

        let outputCG = metal.makeCGImage(from: currentTex) ?? baseCGImage
        return RenderResult(
            image: outputCG,
            usedEstimatedSegmentation: usedEstimatedSeg,
            depthSourceUsed: depthUsed,
            effectiveFocusPoint: activeRecipe.focusPoint,
            renderDurationMS: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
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
        // Always apply EXIF orientation so vertical portraits load upright for Vision and editing.
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax
        ] as CFDictionary)
    }
}
