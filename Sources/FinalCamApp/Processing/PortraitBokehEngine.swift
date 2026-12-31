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
              let outTex = metal.makeTexture(width: input.width, height: input.height, pixelFormat: .rgba16Float) else {
            return nil
        }

        let cleanedDepth = inpaintDepthHoles(depthValues, width: depthWidth, height: depthHeight)
        let dW = max(1, depthWidth), dH = max(1, depthHeight)
        let mW = max(1, matteWidth), mH = max(1, matteHeight)
        let validMatte = (matteWidth > 0 && matteHeight > 0 && subjectMatte.count >= matteWidth * matteHeight)
            ? subjectMatte : [Float](repeating: 0, count: 1)
        // Only resample small/preview depth & matte when <= 1600 px; at 48 MP upload native-size buffers to cut RAM ~90%!
        let useNativeUpload = (input.width > 1600 || input.height > 1600)
        let depthTexW = useNativeUpload ? dW : input.width
        let depthTexH = useNativeUpload ? dH : input.height
        let matteTexW = useNativeUpload ? (validMatte.count > 1 ? mW : 1) : input.width
        let matteTexH = useNativeUpload ? (validMatte.count > 1 ? mH : 1) : input.height
        let uploadDepth = useNativeUpload
            ? cleanedDepth
            : resample(cleanedDepth, srcW: depthWidth, srcH: depthHeight, dstW: input.width, dstH: input.height, fallback: 2.0)
        let uploadMatte = useNativeUpload
            ? validMatte
            : resample(subjectMatte, srcW: matteWidth, srcH: matteHeight, dstW: input.width, dstH: input.height, fallback: 0.0)

        guard let rawDepthSrc = metal.makeR32FloatTexture(values: uploadDepth, width: depthTexW, height: depthTexH),
              let matteSrc = metal.makeR32FloatTexture(values: uploadMatte, width: matteTexW, height: matteTexH) else {
            return nil
        }

        // Sample depth at user's tapped focus point directly from native cleaned depth (3x3 median, zero 48 MP array!).
        let fx = max(0, min(dW - 1, Int((recipe.focusPoint.x * Double(dW)).rounded())))
        let fy = max(0, min(dH - 1, Int((recipe.focusPoint.y * Double(dH)).rounded())))
        var fSamples: [Float] = []
        for dy in -1...1 {
            for dx in -1...1 {
                let x = max(0, min(dW - 1, fx + dx))
                let y = max(0, min(dH - 1, fy + dy))
                let d = cleanedDepth[y * dW + x]
                if d > 0.1 && d.isFinite { fSamples.append(d) }
            }
        }
        fSamples.sort()
        let focusDepth = fSamples.isEmpty ? 1.5 : fSamples[fSamples.count / 2]

        // Upsample native depth/matte to GPU working textures when exporting >1600 px (zero 48 MP CPU arrays!).
        let rawDepthTex: MTLTexture
        let matteTex: MTLTexture
        if useNativeUpload {
            guard let fullD = metal.makeTexture(width: input.width, height: input.height, pixelFormat: .r32Float),
                  let fullM = metal.makeTexture(width: input.width, height: input.height, pixelFormat: .r32Float),
                  let upPipe = try? metal.pipeline(named: "upsampleR32Bilinear"),
                  let upCmd = metal.commandQueue.makeCommandBuffer() else {
                return nil
            }
            if let dEnc = upCmd.makeComputeCommandEncoder() {
                dEnc.setComputePipelineState(upPipe)
                dEnc.setTexture(rawDepthSrc, index: 0)
                dEnc.setTexture(fullD, index: 1)
                metal.dispatch(dEnc, pipeline: upPipe, width: input.width, height: input.height)
                dEnc.endEncoding()
            }
            if let mEnc = upCmd.makeComputeCommandEncoder() {
                mEnc.setComputePipelineState(upPipe)
                mEnc.setTexture(matteSrc, index: 0)
                mEnc.setTexture(fullM, index: 1)
                metal.dispatch(mEnc, pipeline: upPipe, width: input.width, height: input.height)
                mEnc.endEncoding()
            }
            upCmd.commit()
            upCmd.waitUntilCompleted()
            guard upCmd.status == .completed, upCmd.error == nil else { return nil }
            rawDepthTex = fullD
            matteTex = fullM
        } else {
            rawDepthTex = rawDepthSrc
            matteTex = matteSrc
        }

        // Pass 1 & 2: Full-res for <= 1600 px previews; 2-pass half-res + full-res composite for > 1600 px
        // exports so 48 MP photos avoid GPU watchdog timeouts & stippling while keeping hair/eyes razor sharp!
        let useHalfRes = (input.width > 1600 || input.height > 1600)
        let bw = useHalfRes ? max(2, input.width / 2) : input.width
        let bh = useHalfRes ? max(2, input.height / 2) : input.height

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

        let resScaleFull = max(0.35, Float(max(input.width, input.height)) / 1200.0)
        let resScaleBokeh = max(0.35, Float(max(bw, bh)) / 1200.0)

        guard let cmd = metal.commandQueue.makeCommandBuffer() else { return nil }

        // Pass 1: Joint-bilateral depth edge refinement guided by full-res RGB image (resolution-scaled radius!).
        if let rEnc = cmd.makeComputeCommandEncoder() {
            let scaledRadius = Int32(max(2, min(8, Int((2.0 * resScaleFull).rounded()))))
            var rParams = RefineParams(radius: scaledRadius, rangeSigma: 0.08)
            rEnc.setComputePipelineState(refinePipe)
            rEnc.setTexture(rawDepthTex, index: 0)
            rEnc.setTexture(input, index: 1)
            rEnc.setTexture(refinedDepthTex, index: 2)
            rEnc.setBytes(&rParams, length: MemoryLayout<RefineParams>.stride, index: 0)
            metal.dispatch(rEnc, pipeline: refinePipe, width: input.width, height: input.height)
            rEnc.endEncoding()
        }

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
            maxRadiusPX: useHalfRes ? min(72.0, 36.0 * resScaleBokeh) : min(140.0, 36.0 * resScaleFull),
            scaleFactor: useHalfRes ? resScaleBokeh : resScaleFull,
            focusRange: Float(recipe.focusRange),
            highlightBoost: Float(recipe.highlightBoost),
            rim: Float(recipe.bokehRim),
            swirl: Float(recipe.bokehSwirl),
            catEye: Float(recipe.catEye),
            fringe: Float(recipe.colorFringe),
            flare: Float(recipe.flareStrength)
        )

        if useHalfRes,
           let downPipe = try? metal.pipeline(named: "downsampleHalfLinear"),
           let compPipe = try? metal.pipeline(named: "compositeBokehFullRes"),
           let halfRGB = metal.makeTexture(width: bw, height: bh, pixelFormat: .rgba16Float),
           let halfDepth = metal.makeTexture(width: bw, height: bh, pixelFormat: .r32Float),
           let halfMatte = metal.makeTexture(width: bw, height: bh, pixelFormat: .r32Float),
           let halfOut = metal.makeTexture(width: bw, height: bh, pixelFormat: .rgba16Float) {
            func down(_ src: MTLTexture, _ dst: MTLTexture) {
                if let e = cmd.makeComputeCommandEncoder() {
                    e.setComputePipelineState(downPipe)
                    e.setTexture(src, index: 0)
                    e.setTexture(dst, index: 1)
                    metal.dispatch(e, pipeline: downPipe, width: bw, height: bh)
                    e.endEncoding()
                }
            }
            down(input, halfRGB)
            down(refinedDepthTex, halfDepth)
            down(matteTex, halfMatte)
            if let bEnc = cmd.makeComputeCommandEncoder() {
                bEnc.setComputePipelineState(bokehPipe)
                bEnc.setTexture(halfRGB, index: 0)
                bEnc.setTexture(halfDepth, index: 1)
                bEnc.setTexture(halfMatte, index: 2)
                bEnc.setTexture(halfOut, index: 3)
                bEnc.setBytes(&bParams, length: MemoryLayout<BokehParams>.stride, index: 0)
                metal.dispatch(bEnc, pipeline: bokehPipe, width: bw, height: bh)
                bEnc.endEncoding()
            }
            var fullParams = bParams
            fullParams.scaleFactor = resScaleFull
            fullParams.maxRadiusPX = min(140.0, 36.0 * resScaleFull)
            if let cEnc = cmd.makeComputeCommandEncoder() {
                cEnc.setComputePipelineState(compPipe)
                cEnc.setTexture(input, index: 0)
                cEnc.setTexture(halfOut, index: 1)
                cEnc.setTexture(refinedDepthTex, index: 2)
                cEnc.setTexture(matteTex, index: 3)
                cEnc.setTexture(outTex, index: 4)
                cEnc.setBytes(&fullParams, length: MemoryLayout<BokehParams>.stride, index: 0)
                metal.dispatch(cEnc, pipeline: compPipe, width: input.width, height: input.height)
                cEnc.endEncoding()
            }
        } else if let bEnc = cmd.makeComputeCommandEncoder() {
            var fbParams = bParams
            fbParams.scaleFactor = resScaleFull
            fbParams.maxRadiusPX = min(140.0, 36.0 * resScaleFull)
            bEnc.setComputePipelineState(bokehPipe)
            bEnc.setTexture(input, index: 0)
            bEnc.setTexture(refinedDepthTex, index: 1)
            bEnc.setTexture(matteTex, index: 2)
            bEnc.setTexture(outTex, index: 3)
            bEnc.setBytes(&fbParams, length: MemoryLayout<BokehParams>.stride, index: 0)
            metal.dispatch(bEnc, pipeline: bokehPipe, width: input.width, height: input.height)
            bEnc.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        return outTex
    }

    /// Dilates valid neighbor depths into `<= 0` missing/NaN holes (dark hair, glasses, reflections)
    /// across up to 8 passes, then fills any isolated hole with the valid median depth!
    private func inpaintDepthHoles(_ src: [Float], width: Int, height: Int) -> [Float] {
        guard width > 0, height > 0, src.count >= width * height else { return src }
        let hasHole = src.contains { !($0 > 0.05 && $0.isFinite) }
        if !hasHole { return src }
        var cur = src
        var next = src
        let maxPasses = 8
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
            swap(&cur, &next)
            if holesLeft == 0 { break }
        }
        let valid = cur.filter { $0 > 0.05 && $0.isFinite }.sorted()
        let fallback = valid.isEmpty ? Float(2.0) : valid[valid.count / 2]
        for i in cur.indices where !(cur[i] > 0.05 && cur[i].isFinite) {
            cur[i] = fallback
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
