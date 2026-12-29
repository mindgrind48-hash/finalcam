import AVFoundation
import FinalCamCore
import Foundation

/// Persists captured depth maps (`AVDepthData`), `AVPortraitEffectsMatte`, and
/// `AVSemanticSegmentationMatte` buffers as lossless sidecars with explicit provenance tags.
public enum DepthCaptureEngine {
    public struct SavedAuxSummary: Sendable {
        public let depthSource: DepthSourceType
        public let hasPortraitEffectsMatte: Bool
        public let savedSemanticMattes: [String]
    }

    public static func saveCapturedDepthAndMattes(
        photo: AVCapturePhoto,
        lens: CameraLens,
        bundle: AssetBundleLayout
    ) -> SavedAuxSummary {
        var depthSource: DepthSourceType = .none
        var hasPortraitMatte = false
        var savedMattes: [String] = []

        try? FileManager.default.createDirectory(at: bundle.auxDirectory, withIntermediateDirectories: true)

        let exifOri: CGImagePropertyOrientation = {
            if let num = photo.metadata[String(kCGImagePropertyOrientation)] as? UInt32,
               let ori = CGImagePropertyOrientation(rawValue: num) {
                return ori
            }
            if let num = photo.metadata[String(kCGImagePropertyOrientation)] as? Int,
               let ori = CGImagePropertyOrientation(rawValue: UInt32(num)) {
                return ori
            }
            return .up
        }()

        if let rawDepth = photo.depthData {
            // Apply photo's EXIF orientation so depth aligns pixel-for-pixel with upright saved images!
            let depth = exifOri == .up ? rawDepth : rawDepth.applyingExifOrientation(exifOri)
            let src: DepthSourceType = lens.isFront ? .capturedTrueDepth : .capturedStereoDisparity
            do {
                try MetadataPreservationManager.saveDepthSidecar(
                    depthData: depth,
                    sourceType: src,
                    dataURL: bundle.depthMapURL,
                    headerURL: bundle.depthHeaderURL
                )
                depthSource = src
            } catch {
                // Leave as .none if persistence fails so metadata never lies.
            }
        }

        if let rawPMatte = photo.portraitEffectsMatte {
            let pMatte = exifOri == .up ? rawPMatte : rawPMatte.applyingExifOrientation(exifOri)
            do {
                try MetadataPreservationManager.saveMattePNG(pixelBuffer: pMatte.mattingImage, to: bundle.portraitMatteURL)
                hasPortraitMatte = true
                if depthSource == .none {
                    depthSource = .capturedPortraitMatte
                }
            } catch {}
        }

        let mattePairs: [(AVSemanticSegmentationMatte.MatteType, String, URL)] = [
            (.skin, "skin", bundle.skinMatteURL),
            (.hair, "hair", bundle.hairMatteURL),
            (.teeth, "teeth", bundle.teethMatteURL),
            (.glasses, "glasses", bundle.glassesMatteURL)
        ]

        for (matteType, name, url) in mattePairs {
            if let rawMatte = photo.semanticSegmentationMatte(for: matteType) {
                let matte = exifOri == .up ? rawMatte : rawMatte.applyingExifOrientation(exifOri)
                if (try? MetadataPreservationManager.saveMattePNG(pixelBuffer: matte.mattingImage, to: url)) != nil {
                    savedMattes.append(name)
                }
            }
        }

        return SavedAuxSummary(
            depthSource: depthSource,
            hasPortraitEffectsMatte: hasPortraitMatte,
            savedSemanticMattes: savedMattes
        )
    }
}
