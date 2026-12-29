import FinalCamCore
import Foundation
import Metal

/// GPU depth-aware optical bokeh renderer implementing joint-bilateral depth refinement,
/// thin-lens Circle-of-Confusion falloff, foreground/background separation, and 5 original PSF profiles.
public final class PortraitBokehEngine: Sendable {
    private struct RefineParams {
        var radius: Int32
        var rangeSigma: Float
    }

    private struct BokehParams {
        var focusDepth: Float
        var focalLengthMM: Float
        var simulatedApertureFStop: Float
        var bokehIntensity: Float
        var foregroundBlur: Float
        var blurFalloff: Float
        var depthStrength: Float
        var subjectEdgeRefinement: Float
        var profile: UInt32
        var maxRadiusPX: Float
        var scaleFactor: Float
        var focusRange: Float
        var highlightBoost: Float
        var rim: Float
        var swirl: Float
        var catEye: Float
        var fringe: Float
        var flare: Float
    }

    public init() {}

    public func apply(
        to input: MTLTexture,
        depthValues: [Float],
        depthWidth: Int,
        depthHeight: Int,
        subjectMatte: [Float],
        matteWidth: Int,
        matteHeight: Int,
        focalLengthMM: Double,
        recipe: EditRecipe
    ) -> MTLTexture? {
        guard recipe.bokehEnabled,
              let metal = MetalContext.shared,
              let refinePipe = try? metal.pipeline(named: "jointBilateralDepthRefine"),
              let bokehPipe = try? metal.pipeline(named: "applyOpticalBokeh"),
              let refinedDepthTex = metal.makeTexture(width: input.width, height: input.height, pixelFormat: .r32Float),
              let outTex = metal.makeTexture(width: input.width, height: input.height, pixelFormat: .rgba32Float) else {
            return nil
        }

        let cleanedDepth = inpaintDepthHoles(depthValues, width: depthWidth, height: depthHeight)
        let upsampledDepth = resample(cleanedDepth, srcW: depthWidth, srcH: depthHeight, dstW: input.width, dstH: input.height, fallback: 2.0)
        let upsampledMatte = resample(subjectMatte, srcW: matteWidth, srcH: matteHeight, dstW: input.width, dstH: input.height, fallback: 0.0)

        guard let rawDepthTex = metal.makeR32FloatTexture(values: upsampledDepth, width: input.width, height: input.height),
              let matteTex = metal.makeR32FloatTexture(values: upsampledMatte, width: input.width, height: input.height) else {
            return nil
        }

        // Sample depth at user's tapped focus point (smoothed 3x3 neighborhood).
        let fx = max(0, min(input.width - 1, Int((recipe.focusPoint.x * Double(input.width)).rounded())))
        let fy = max(0, min(input.height - 1, Int((recipe.focusPoint.y * Double(input.height)).rounded())))
        var fSamples: [Float] = []
        for dy in -1...1 {
            for dx in -1...1 {
                let x = max(0, min(input.width - 1, fx + dx))
                let y = max(0, min(input.height - 1, fy + dy))
                let d = upsampledDepth[y * input.width + x]
                if d > 0.1 { fSamples.append(d) }
            }
        }
        fSamples.sort()
        let focusDepth = fSamples.isEmpty ? 1.5 : fSamples[fSamples.count / 2]

        guard let cmd = metal.commandQueue.makeCommandBuffer() else { return nil }

        // Pass 1: Joint-bilateral depth edge refinement guided by RGB image.
        if let rEnc = cmd.makeComputeCommandEncoder() {
            var rParams = RefineParams(radius: 2, rangeSigma: 0.08)
            rEnc.setComputePipelineState(refinePipe)
            rEnc.setTexture(rawDepthTex, index: 0)
            rEnc.setTexture(input, index: 1)
            rEnc.setTexture(refinedDepthTex, index: 2)
            rEnc.setBytes(&rParams, length: MemoryLayout<RefineParams>.stride, index: 0)
            metal.dispatch(rEnc, pipeline: refinePipe, width: input.width, height: input.height)
            rEnc.endEncoding()
        }

        // Pass 2: Optical bokeh rendering using selected original PSF profile.
        if let bEnc = cmd.makeComputeCommandEncoder() {
            let profileIdx: UInt32
            switch recipe.bokehProfile {
            case .neutralRound: profileIdx = 0
            case .creamyClassic: profileIdx = 1
            case .swirlyVintage: profileIdx = 2
            case .hexSpatial: profileIdx = 3
            case .cineTriangle: profileIdx = 4
            case .cineOval: profileIdx = 5
            case .anamorphicFlare: profileIdx = 6
            case .mirrorRing: profileIdx = 7
            }
            // Scale both `maxRadiusPX` and optical CoC factor proportionally to image width
            // (normalized against 1200 px preview) so high-res exports match preview blur identically!
            let resScale = max(0.35, Float(input.width) / 1200.0)
            var bParams = BokehParams(
                focusDepth: focusDepth,
                focalLengthMM: Float(recipe.virtualFocalLengthMM),
                simulatedApertureFStop: Float(recipe.simulatedApertureFStop),
                bokehIntensity: Float(recipe.bokehIntensity),
                foregroundBlur: Float(recipe.foregroundBlur),
                blurFalloff: Float(recipe.blurFalloff),
                depthStrength: Float(recipe.depthStrength),
                subjectEdgeRefinement: Float(recipe.subjectEdgeRefinement),
                profile: profileIdx,
                maxRadiusPX: min(140.0, 36.0 * resScale),
                scaleFactor: resScale,
                focusRange: Float(recipe.focusRange),
                highlightBoost: Float(recipe.highlightBoost),
                rim: Float(recipe.bokehRim),
                swirl: Float(recipe.bokehSwirl),
                catEye: Float(recipe.catEye),
                fringe: Float(recipe.colorFringe),
                flare: Float(recipe.flareStrength)
            )
            bEnc.setComputePipelineState(bokehPipe)
            bEnc.setTexture(input, index: 0)
            bEnc.setTexture(refinedDepthTex, index: 1)
            bEnc.setTexture(matteTex, index: 2)
            bEnc.setTexture(outTex, index: 3)
            bEnc.setBytes(&bParams, length: MemoryLayout<BokehParams>.stride, index: 0)
            metal.dispatch(bEnc, pipeline: bokehPipe, width: input.width, height: input.height)
            bEnc.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        return outTex
    }

    /// Dilates valid neighbor depths into `<= 0` missing/NaN holes (dark hair, glasses, reflections)
    /// so `OpticalBokeh.metal` never turns holes into fake 0.15 m foreground blur or 20 m halos!
    private func inpaintDepthHoles(_ src: [Float], width: Int, height: Int) -> [Float] {
        guard width > 0, height > 0, src.count >= width * height else { return src }
        var cur = src
        var next = src
        let maxPasses = 4
        for _ in 0..<maxPasses {
            var holesLeft = 0
            for y in 0..<height {
                for x in 0..<width {
                    let idx = y * width + x
                    if cur[idx] > 0.05 && cur[idx].isFinite {
                        next[idx] = cur[idx]
                        continue
                    }
                    var sum: Float = 0
                    var cnt: Float = 0
                    for dy in -1...1 {
                        let ny = y + dy
                        guard ny >= 0 && ny < height else { continue }
                        for dx in -1...1 {
                            let nx = x + dx
                            guard nx >= 0 && nx < width else { continue }
                            let v = cur[ny * width + nx]
                            if v > 0.05 && v.isFinite {
                                sum += v
                                cnt += 1
                            }
                        }
                    }
                    if cnt > 0 {
                        next[idx] = sum / cnt
                    } else {
                        next[idx] = 0
                        holesLeft += 1
                    }
                }
            }
            cur = next
            if holesLeft == 0 { break }
        }
        return cur
    }

    private func resample(_ src: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int, fallback: Float) -> [Float] {
        guard srcW > 0, srcH > 0, src.count >= srcW * srcH else {
            return [Float](repeating: fallback, count: dstW * dstH)
        }
        var out = [Float](repeating: fallback, count: dstW * dstH)
        for y in 0..<dstH {
            let fy = (Float(y) + 0.5) * Float(srcH) / Float(max(1, dstH)) - 0.5
            let y0 = max(0, min(srcH - 1, Int(floor(fy))))
            let y1 = max(0, min(srcH - 1, y0 + 1))
            let wy = max(0, min(1, fy - Float(y0)))
            for x in 0..<dstW {
                let fx = (Float(x) + 0.5) * Float(srcW) / Float(max(1, dstW)) - 0.5
                let x0 = max(0, min(srcW - 1, Int(floor(fx))))
                let x1 = max(0, min(srcW - 1, x0 + 1))
                let wx = max(0, min(1, fx - Float(x0)))
                let top = src[y0 * srcW + x0] * (1 - wx) + src[y0 * srcW + x1] * wx
                let bot = src[y1 * srcW + x0] * (1 - wx) + src[y1 * srcW + x1] * wx
                out[y * dstW + x] = top * (1 - wy) + bot * wy
            }
        }
        return out
    }
}
