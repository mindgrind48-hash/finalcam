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
    /// Converts row-by-row with a 256-entry `Float16` LUT to halve VRAM and avoid full-frame float copies.
    public func makeRGBAFloatTexture(from cgImage: CGImage) -> MTLTexture? {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0,
              let tex = makeTexture(width: w, height: h, pixelFormat: .rgba16Float),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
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

        let linLUT = Self.srgbToLinearHalfLUT
        let alphaLUT = Self.alphaHalfLUT
        var rowHalf = [Float16](repeating: 0, count: w * 4)
        let rowBytes = w * 4 * MemoryLayout<Float16>.size
        for y in 0..<h {
            let srcOff = y * w * 4
            for x in 0..<w {
                let s = srcOff + x * 4
                let d = x * 4
                rowHalf[d] = linLUT[Int(bytes[s])]
                rowHalf[d + 1] = linLUT[Int(bytes[s + 1])]
                rowHalf[d + 2] = linLUT[Int(bytes[s + 2])]
                rowHalf[d + 3] = alphaLUT[Int(bytes[s + 3])]
            }
            rowHalf.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    tex.replace(
                        region: MTLRegionMake2D(0, y, w, 1),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: rowBytes
                    )
                }
            }
        }
        return tex
    }

    /// Downloads an RGBA16Float or RGBA32Float linear texture back into a Display P3 CGImage row-by-row.
    public func makeCGImage(from texture: MTLTexture) -> CGImage? {
        let w = texture.width
        let h = texture.height
        guard w > 0, h > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)

        switch texture.pixelFormat {
        case .rgba16Float:
            var rowHalf = [Float16](repeating: 0, count: w * 4)
            let rowBytes = w * 4 * MemoryLayout<Float16>.size
            for y in 0..<h {
                rowHalf.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress {
                        texture.getBytes(base, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0)
                    }
                }
                let dstOff = y * w * 4
                for x in 0..<w {
                    let s = x * 4
                    let d = dstOff + x * 4
                    let r = Float(rowHalf[s])
                    let g = Float(rowHalf[s + 1])
                    let bl = Float(rowHalf[s + 2])
                    let a = Float(rowHalf[s + 3])
                    bytes[d] = UInt8(min(255, max(0, (linearToSRGB(r.isFinite ? r : 0) * 255.0).rounded())))
                    bytes[d + 1] = UInt8(min(255, max(0, (linearToSRGB(g.isFinite ? g : 0) * 255.0).rounded())))
                    bytes[d + 2] = UInt8(min(255, max(0, (linearToSRGB(bl.isFinite ? bl : 0) * 255.0).rounded())))
                    bytes[d + 3] = UInt8(min(255, max(0, ((a.isFinite ? a : 1) * 255.0).rounded())))
                }
            }
        case .rgba32Float:
            var rowFloat = [Float](repeating: 0, count: w * 4)
            let rowBytes = w * 4 * MemoryLayout<Float>.size
            for y in 0..<h {
                rowFloat.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress {
                        texture.getBytes(base, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0)
                    }
                }
                let dstOff = y * w * 4
                for x in 0..<w {
                    let s = x * 4
                    let d = dstOff + x * 4
                    let r = rowFloat[s]
                    let g = rowFloat[s + 1]
                    let bl = rowFloat[s + 2]
                    let a = rowFloat[s + 3]
                    bytes[d] = UInt8(min(255, max(0, (linearToSRGB(r.isFinite ? r : 0) * 255.0).rounded())))
                    bytes[d + 1] = UInt8(min(255, max(0, (linearToSRGB(g.isFinite ? g : 0) * 255.0).rounded())))
                    bytes[d + 2] = UInt8(min(255, max(0, (linearToSRGB(bl.isFinite ? bl : 0) * 255.0).rounded())))
                    bytes[d + 3] = UInt8(min(255, max(0, ((a.isFinite ? a : 1) * 255.0).rounded())))
                }
            }
        default:
            return nil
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
        guard width > 0, height > 0, !values.isEmpty, values.count >= width * height,
              let tex = makeTexture(width: width, height: height, pixelFormat: .r32Float) else {
            return nil
        }
        values.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: width * MemoryLayout<Float>.size
            )
        }
        return tex
    }

    public func makeConstantMaskTexture(value: Float, width: Int, height: Int) -> MTLTexture? {
        makeR32FloatTexture(values: [Float](repeating: value, count: width * height), width: width, height: height)
    }

    private static let srgbToLinearHalfLUT: [Float16] = (0..<256).map { i in
        let v = Float(i) / 255.0
        let lin = v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        return Float16(lin)
    }

    private static let alphaHalfLUT: [Float16] = (0..<256).map { Float16(Float($0) / 255.0) }

    private func linearToSRGB(_ x: Float) -> Float {
        let v = max(0, min(1, x))
        return v <= 0.0031308 ? (v * 12.92) : (1.055 * pow(v, 1.0 / 2.4) - 0.055)
    }
}
