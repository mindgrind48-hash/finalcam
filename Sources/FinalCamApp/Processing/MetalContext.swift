import CoreGraphics
import CoreImage
import Foundation
import Metal

/// Shared Metal compute runtime managing pipelines, threadgroup dispatch, and CGImage/MTLTexture IO.
public final class MetalContext: @unchecked Sendable {
    public static let shared: MetalContext? = MetalContext()

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let library: MTLLibrary
    public let ciContext: CIContext

    private var pipelineCache: [String: MTLComputePipelineState] = [:]
    private let cacheLock = NSLock()

    public init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let lib = dev.makeDefaultLibrary() else {
            return nil
        }
        self.device = dev
        self.commandQueue = queue
        self.library = lib
        self.ciContext = CIContext(mtlDevice: dev, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) as Any,
            .outputColorSpace: CGColorSpace(name: CGColorSpace.displayP3) as Any,
            .useSoftwareRenderer: false
        ])
    }

    public func pipeline(named functionName: String) throws -> MTLComputePipelineState {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = pipelineCache[functionName] { return cached }
        guard let fn = library.makeFunction(name: functionName) else {
            throw NSError(domain: "FinalCam.Metal", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing Metal kernel: \(functionName)"])
        }
        let state = try device.makeComputePipelineState(function: fn)
        pipelineCache[functionName] = state
        return state
    }

    public func dispatch(_ encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = max(1, min(16, pipeline.threadExecutionWidth))
        let h = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / w))
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let grid = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: threadsPerGroup)
    }

    public func makeTexture(width: Int, height: Int, pixelFormat: MTLPixelFormat, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)
    }

    /// Uploads a CGImage into a Display P3 linear RGBA16Float texture (normalizing sRGB/P3 gamma).
    public func makeRGBAFloatTexture(from cgImage: CGImage) -> MTLTexture? {
        let w = cgImage.width
        let h = cgImage.height
        guard let tex = makeTexture(width: w, height: h, pixelFormat: .rgba32Float) else { return nil }
        guard let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        var floats = [Float](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let b = i * 4
            floats[b] = srgbToLinear(Float(bytes[b]) / 255.0)
            floats[b + 1] = srgbToLinear(Float(bytes[b + 1]) / 255.0)
            floats[b + 2] = srgbToLinear(Float(bytes[b + 2]) / 255.0)
            floats[b + 3] = Float(bytes[b + 3]) / 255.0
        }
        floats.withUnsafeBytes { raw in
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: w * 4 * MemoryLayout<Float>.size
            )
        }
        return tex
    }

    /// Downloads an RGBA32Float linear texture back into a Display P3 CGImage.
    public func makeCGImage(from texture: MTLTexture) -> CGImage? {
        let w = texture.width
        let h = texture.height
        var floats = [Float](repeating: 0, count: w * h * 4)
        floats.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: w * 4 * MemoryLayout<Float>.size,
                from: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0
            )
        }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let b = i * 4
            bytes[b] = UInt8(min(255, max(0, (linearToSRGB(floats[b]) * 255.0).rounded())))
            bytes[b + 1] = UInt8(min(255, max(0, (linearToSRGB(floats[b + 1]) * 255.0).rounded())))
            bytes[b + 2] = UInt8(min(255, max(0, (linearToSRGB(floats[b + 2]) * 255.0).rounded())))
            bytes[b + 3] = UInt8(min(255, max(0, (floats[b + 3] * 255.0).rounded())))
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else {
            return nil
        }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    public func makeR32FloatTexture(values: [Float], width: Int, height: Int) -> MTLTexture? {
        guard values.count >= width * height,
              let tex = makeTexture(width: width, height: height, pixelFormat: .r32Float) else {
            return nil
        }
        values.withUnsafeBytes { raw in
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: width * MemoryLayout<Float>.size
            )
        }
        return tex
    }

    public func makeRG32FloatTexture(xyPairs: [Float], width: Int, height: Int) -> MTLTexture? {
        guard xyPairs.count >= width * height * 2,
              let tex = makeTexture(width: width, height: height, pixelFormat: .rg32Float) else {
            return nil
        }
        xyPairs.withUnsafeBytes { raw in
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: width * 2 * MemoryLayout<Float>.size
            )
        }
        return tex
    }

    public func makeR16FloatTexture(values: [Float], width: Int, height: Int) -> MTLTexture? {
        let count = width * height
        guard count > 0, values.count >= count,
              let tex = makeTexture(width: width, height: height, pixelFormat: .r16Float) else {
            return nil
        }
        var halfs = [Float16](repeating: 0, count: count)
        for i in 0..<count {
            let v = values[i]
            halfs[i] = Float16(v.isFinite ? max(-65000, min(65000, v)) : 0)
        }
        halfs.withUnsafeBytes { raw in
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: width * MemoryLayout<Float16>.size
            )
        }
        return tex
    }

    /// Renders a `CIImage` in **Extended Linear Display P3** (preserving values `> 1.0`!) into an
    /// `.rgba16Float` `MTLTexture` with an explicit vertical flip so Metal row `0` matches top-left upright pixels.
    public func makeLinearRGBA16FTexture(from ciImage: CIImage, width: Int, height: Int) -> MTLTexture? {
        let safeW = max(2, width)
        let safeH = max(2, height)
        guard let tex = makeTexture(width: safeW, height: safeH, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite, .renderTarget]),
              let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
              let cmd = commandQueue.makeCommandBuffer() else {
            return nil
        }
        let ex = ciImage.extent
        guard ex.width > 0, ex.height > 0 else { return nil }
        let sx = CGFloat(safeW) / ex.width
        let sy = CGFloat(safeH) / ex.height
        let normalized = ciImage
            .transformed(by: CGAffineTransform(translationX: -ex.origin.x, y: -ex.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        // Flip Y so Core Image's bottom-left origin lands upright at Metal's top-left row 0.
        let flipped = normalized
            .transformed(by: CGAffineTransform(scaleX: 1.0, y: -1.0))
            .transformed(by: CGAffineTransform(translationX: 0.0, y: CGFloat(safeH)))
        let bounds = CGRect(x: 0, y: 0, width: safeW, height: safeH)
        ciContext.render(flipped, to: tex, commandBuffer: cmd, bounds: bounds, colorSpace: extP3)
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        return tex
    }

    /// Uploads a `CGImage` (already in perceptual Display P3/sRGB) into a linear `.rgba16Float` texture.
    public func makeLinearRGBA16FTexture(from cgImage: CGImage, maxLongEdge: Int? = nil) -> MTLTexture? {
        var ci = CIImage(cgImage: cgImage)
        var w = cgImage.width
        var h = cgImage.height
        if let maxE = maxLongEdge, max(w, h) > maxE, maxE > 0 {
            let s = CGFloat(maxE) / CGFloat(max(w, h))
            w = max(2, Int((CGFloat(w) * s).rounded()))
            h = max(2, Int((CGFloat(h) * s).rounded()))
            ci = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        return makeLinearRGBA16FTexture(from: ci, width: w, height: h)
    }

    /// Reads an already-OETF-encoded `.rgba8Unorm` Display P3 texture straight into a `CGImage` (zero CPU pow loop!).
    public func makeCGImageFromRGBA8SRGB(texture: MTLTexture) -> CGImage? {
        let w = texture.width
        let h = texture.height
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: w * 4,
                from: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0
            )
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else {
            return nil
        }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    public func makeConstantMaskTexture(value: Float, width: Int, height: Int) -> MTLTexture? {
        makeR32FloatTexture(values: [Float](repeating: value, count: width * height), width: width, height: height)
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
