import CoreGraphics
import FinalCamCore
import Foundation
import Vision

/// Detects faces and fine facial landmarks (eyes, pupils, eyebrows, lips) using Apple Vision,
/// producing exclusion masks so skin smoothing NEVER blurs eyes, brows, lashes, or lips.
public final class FaceDetectionEngine: Sendable {
    public struct FaceAnalysis: Sendable {
        public let faceBoxes: [FinalCamCore.NormalizedRect] // Top-left normalized coordinates
        public let landmarkExclusionMask: [Float]?
        public let maskWidth: Int
        public let maskHeight: Int
    }

    public init() {}

    public func detectFaces(in cgImage: CGImage) -> [FinalCamCore.NormalizedRect] {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil else { return [] }
        return (request.results ?? []).map { obs in
            let bb = obs.boundingBox
            return FinalCamCore.NormalizedRect(x: bb.origin.x, y: 1.0 - bb.origin.y - bb.height, width: bb.width, height: bb.height)
        }
    }

    /// Generates both face bounding boxes and a feathered exclusion mask (`1.0` = protect sharp feature!).
    public func analyzeFacesWithExclusionMask(in cgImage: CGImage, maskWidth: Int, maskHeight: Int) -> FaceAnalysis {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observations = request.results, !observations.isEmpty else {
            return FaceAnalysis(faceBoxes: [], landmarkExclusionMask: nil, maskWidth: maskWidth, maskHeight: maskHeight)
        }

        let boxes: [FinalCamCore.NormalizedRect] = observations.map { obs in
            let bb = obs.boundingBox
            return FinalCamCore.NormalizedRect(x: bb.origin.x, y: 1.0 - bb.origin.y - bb.height, width: bb.width, height: bb.height)
        }

        var bytes = [UInt8](repeating: 0, count: maskWidth * maskHeight)
        let rendered = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: maskWidth,
                height: maskHeight,
                bitsPerComponent: 8,
                bytesPerRow: maskWidth,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }

            ctx.setFillColor(gray: 0.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: maskWidth, height: maskHeight))
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
            ctx.setLineWidth(max(2.0, CGFloat(maskWidth) * 0.008))

            for obs in observations {
                guard let lm = obs.landmarks else { continue }
                let bb = obs.boundingBox
                func convert(_ pt: CGPoint) -> CGPoint {
                    let nx = bb.origin.x + pt.x * bb.width
                    let ny = bb.origin.y + pt.y * bb.height
                    // CGContext origin is bottom-left matching Vision!
                    return CGPoint(x: nx * CGFloat(maskWidth), y: ny * CGFloat(maskHeight))
                }
                func fillRegion(_ region: VNFaceLandmarkRegion2D?, expand: CGFloat) {
                    guard let region, region.pointCount >= 3 else { return }
                    let pts = region.normalizedPoints.map(convert)
                    var cx: CGFloat = 0, cy: CGFloat = 0
                    var minX = CGFloat.greatestFiniteMagnitude, maxX = -CGFloat.greatestFiniteMagnitude
                    var minY = CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
                    for p in pts {
                        cx += p.x; cy += p.y
                        minX = min(minX, p.x); maxX = max(maxX, p.x)
                        minY = min(minY, p.y); maxY = max(maxY, p.y)
                    }
                    cx /= CGFloat(pts.count)
                    cy /= CGFloat(pts.count)
                    // Closed anatomical polygon expanded radially around its centroid (no cheek/chin bleed!).
                    let expanded = pts.map { p in
                        CGPoint(x: cx + (p.x - cx) * (1.0 + expand), y: cy + (p.y - cy) * (1.0 + expand))
                    }
                    let strokePad = max(1.5, min(maxX - minX, maxY - minY) * max(0.08, expand * 0.35))
                    ctx.setLineWidth(strokePad)
                    ctx.setLineJoin(.round)
                    ctx.beginPath()
                    ctx.addLines(between: expanded)
                    ctx.closePath()
                    ctx.drawPath(using: .fillStroke)
                }

                // Expand eyes and eyebrows generously to keep eyelashes & brow hairs razor-sharp.
                fillRegion(lm.leftEye, expand: 0.45)
                fillRegion(lm.rightEye, expand: 0.45)
                fillRegion(lm.leftEyebrow, expand: 0.35)
                fillRegion(lm.rightEyebrow, expand: 0.35)
                fillRegion(lm.outerLips, expand: 0.20)
                fillRegion(lm.innerLips, expand: 0.20)
            }
            return true
        }

        guard rendered else {
            return FaceAnalysis(faceBoxes: boxes, landmarkExclusionMask: nil, maskWidth: maskWidth, maskHeight: maskHeight)
        }

        // Note: In a CGBitmapContext, drawing origin is bottom-left (matching Vision normalizedPoints),
        // while backing memory row 0 IS the visual top row (matching Metal/CoreGraphics raw rows).
        // Do NOT flip vertically or eye/brow/lip exclusions would invert onto the chin.
        let rawFloats = bytes.map { Float($0) / 255.0 }
        let floats = SkinTextureMath.boxFilter(rawFloats, width: maskWidth, height: maskHeight, radius: max(1, maskWidth / 180))
        return FaceAnalysis(faceBoxes: boxes, landmarkExclusionMask: floats, maskWidth: maskWidth, maskHeight: maskHeight)
    }
}
