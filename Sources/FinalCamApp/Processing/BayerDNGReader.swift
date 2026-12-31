import AVFoundation
import CoreVideo
import FinalCamCore
import Foundation
import ImageIO

/// Reads true 14-bit / 16-bit **pre-demosaic Bayer CFA samples** directly from `AVCapturePhoto.pixelBuffer`
/// (with DNG TIFF fallback metadata extraction) so FinalCam's Google HDR+, Photon Quad ESD4D,
/// HDRMerge Poisson, and NTIRE Two-Stage Tier engines operate on genuine linear sensor data!
public enum BayerDNGReader {
    public struct RawBayerFrame: Sendable {
        public let width: Int
        public let height: Int
        public let pattern: BayerPattern
        public let blackLevel: Float
        public let blackLevel4: [Float] // (R, Gr, Gb, B) per-channel DNG BlackLevel
        public let whiteLevel: Float
        public let wbGainR: Float
        public let wbGainG: Float
        public let wbGainB: Float
        public let camToDisplayP3: [Float] // 9 elements row-major mapping WB camera RGB -> Linear Display P3!
        public let baselineExposureEV: Float
        public let capturedISO: Float?
        public let exposureProduct: Double?
        public let floatPixels: [Float] // Row-major normalized raw DN (before black-level subtraction!)
    }

    public struct SavedRawMeta: Codable, Sendable {
        public let width: Int
        public let height: Int
        public let patternRaw: String
        public let blackLevel: Float
        public let blackLevel4: [Float]?
        public let whiteLevel: Float
        public let wbGainR: Float
        public let wbGainG: Float
        public let wbGainB: Float
        public let camToDisplayP3: [Float]?
        public let baselineExposureEV: Float?
        public let capturedISO: Float?
        public let exposureProduct: Double?
    }

    /// Extracts raw 16-bit Bayer CFA samples from `AVCapturePhoto.pixelBuffer` + calibration tags from
    /// `photo.metadata` / DNG `CGImageSourceCopyPropertiesAtIndex`! Returns `nil` cleanly if not Bayer.
    public static func extractBayer(from photo: AVCapturePhoto, dngData: Data?) -> RawBayerFrame? {
        guard photo.isRawPhoto,
              let pb = photo.pixelBuffer else { return nil }
        let pf = CVPixelBufferGetPixelFormatType(pb)
        guard AVCapturePhotoOutput.isBayerRAWPixelFormat(pf) else { return nil }

        let pattern = patternFromPixelFormat(pf)
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w >= 4, h >= 4, bpr >= w * 2, let base = CVPixelBufferGetBaseAddress(pb) else { return nil }

        var samples = [Float](repeating: 0, count: w * h)
        let rawBytes = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            let rowPtr = rawBytes.advanced(by: y * bpr)
            rowPtr.withMemoryRebound(to: UInt16.self, capacity: w) { u16 in
                let dst = y * w
                for x in 0..<w {
                    samples[dst + x] = Float(u16[x])
                }
            }
        }

        // Read BlackLevel, WhiteLevel, AsShotNeutral WB & EXIF ExposureTime*ISO from DNG metadata!
        let props: [CFString: Any]? = dngData.flatMap {
            CGImageSourceCreateWithData($0 as CFData, nil).flatMap {
                CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any]
            }
        }
        let dngDict = props?[kCGImagePropertyDNGDictionary] as? [CFString: Any]
        let exif = (props?[kCGImagePropertyExifDictionary] as? [CFString: Any]) ?? (photo.metadata["{Exif}"] as? [CFString: Any])

        var rawBL4: [Float] = {
            if let arr = dngDict?[kCGImagePropertyDNGBlackLevel] as? [NSNumber], arr.count >= 4 {
                // Reorder from raw 2x2 Bayer cell (p00, p10, p01, p11) into (R, Gr, Gb, B) matching packBayerToQuadRGBA16F!
                let p00 = arr[0].floatValue, p10 = arr[1].floatValue, p01 = arr[2].floatValue, p11 = arr[3].floatValue
                switch pattern {
                case .rggb: return [p00, p10, p01, p11]
                case .bggr: return [p11, p01, p10, p00]
                case .grbg: return [p10, p00, p11, p01]
                case .gbrg: return [p01, p11, p00, p10]
                }
            }
            if let arr = dngDict?[kCGImagePropertyDNGBlackLevel] as? [NSNumber], !arr.isEmpty {
                let m = arr.reduce(Float(0)) { $0 + $1.floatValue } / Float(arr.count)
                return [m, m, m, m]
            }
            if let n = dngDict?[kCGImagePropertyDNGBlackLevel] as? NSNumber {
                let v = n.floatValue
                return [v, v, v, v]
            }
            return [528.0, 528.0, 528.0, 528.0]
        }()
        var blackLevel: Float = rawBL4.reduce(0, +) / 4.0
        var rawMaxSample: Float = 0.0
        var rawMinSample: Float = .greatestFiniteMagnitude
        for v in samples {
            if v > rawMaxSample { rawMaxSample = v }
            if v < rawMinSample { rawMinSample = v }
        }
        if rawMinSample == .greatestFiniteMagnitude { rawMinSample = 0.0 }
        var whiteLevel: Float = {
            if let n = dngDict?[kCGImagePropertyDNGWhiteLevel] as? NSNumber { return n.floatValue }
            if let arr = dngDict?[kCGImagePropertyDNGWhiteLevel] as? [NSNumber], let mn = arr.map(\.floatValue).min() { return mn }
            return rawMaxSample > 16384 ? 65535.0 : (rawMaxSample > 4095 ? 16383.0 : 4095.0)
        }()
        // Safety guard: scale BlackLevel/WhiteLevel consistently across 12-bit <-> 14-bit <-> 16-bit containers.
        if whiteLevel <= 4200 && rawMaxSample > 4200 {
            let mult: Float = rawMaxSample > 16384 ? 16.0 : 4.0
            whiteLevel = max(rawMaxSample, whiteLevel * mult)
            if rawMinSample >= blackLevel * mult * 0.75 {
                blackLevel *= mult
                rawBL4 = rawBL4.map { $0 * mult }
            }
        } else if whiteLevel > 16384 && rawMaxSample <= 16383 && rawMaxSample > 0 && blackLevel > rawMaxSample {
            let div: Float = rawMaxSample <= 4095 ? 16.0 : 4.0
            whiteLevel = max(rawMaxSample, whiteLevel / div)
            blackLevel /= div
            rawBL4 = rawBL4.map { $0 / div }
        }
        var wbR: Float = 1.85, wbG: Float = 1.0, wbB: Float = 1.55
        var neutralArr: [Float]? = nil
        if let neutral = dngDict?[kCGImagePropertyDNGAsShotNeutral] as? [NSNumber], neutral.count >= 3 {
            let nr = max(1e-4, neutral[0].floatValue)
            let ng = max(1e-4, neutral[1].floatValue)
            let nb = max(1e-4, neutral[2].floatValue)
            neutralArr = [nr, ng, nb]
            wbR = min(4.0, max(0.5, ng / nr))
            wbG = 1.0
            wbB = min(4.0, max(0.5, ng / nb))
        }
        func matrix9(_ key: CFString) -> [Float]? {
            guard let arr = dngDict?[key] as? [NSNumber], arr.count == 9 else { return nil }
            return arr.map(\.floatValue)
        }
        let ill1 = (dngDict?[kCGImagePropertyDNGCalibrationIlluminant1] as? NSNumber)?.intValue
        let ill2 = (dngDict?[kCGImagePropertyDNGCalibrationIlluminant2] as? NSNumber)?.intValue
        let camToP3 = HDRLabMath.dngCamWBToDisplayP3(
            forwardMatrix1: matrix9(kCGImagePropertyDNGForwardMatrix1),
            forwardMatrix2: matrix9(kCGImagePropertyDNGForwardMatrix2),
            colorMatrix1: matrix9(kCGImagePropertyDNGColorMatrix1),
            colorMatrix2: matrix9(kCGImagePropertyDNGColorMatrix2),
            asShotNeutral: neutralArr,
            calibrationIlluminant1: ill1,
            calibrationIlluminant2: ill2
        )
        let baselineEV = (dngDict?[kCGImagePropertyDNGBaselineExposure] as? NSNumber)?.floatValue ?? 0.0
        let capturedISO: Float? = {
            if let a = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let f = a.first, f.floatValue > 0 { return f.floatValue }
            if let n = exif?[kCGImagePropertyExifISOSpeedRatings] as? NSNumber, n.floatValue > 0 { return n.floatValue }
            return nil
        }()
        let expProd: Double? = {
            guard let t = (exif?[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue, t > 0,
                  let iv = capturedISO.map(Double.init), iv > 0 else { return nil }
            return t * iv
        }()

        return RawBayerFrame(
            width: w,
            height: h,
            pattern: pattern,
            blackLevel: blackLevel,
            blackLevel4: rawBL4,
            whiteLevel: max(blackLevel + 100.0, whiteLevel),
            wbGainR: wbR,
            wbGainG: wbG,
            wbGainB: wbB,
            camToDisplayP3: camToP3,
            baselineExposureEV: baselineEV,
            capturedISO: capturedISO,
            exposureProduct: expProd,
            floatPixels: samples
        )
    }

    /// Saves raw 16-bit Bayer CFA planes to disk (`frame_XX.bayer16` + `.json`) alongside/instead of DNG.
    public static func saveBayerSidecar(_ frame: RawBayerFrame, baseURL: URL) throws {
        var u16 = [UInt16](repeating: 0, count: frame.floatPixels.count)
        for i in frame.floatPixels.indices {
            u16[i] = UInt16(min(65535, max(0, frame.floatPixels[i].rounded())))
        }
        let binURL = baseURL.appendingPathExtension("bayer16")
        let metaURL = baseURL.appendingPathExtension("bayer.json")
        try u16.withUnsafeBytes { Data($0) }.write(to: binURL, options: [.atomic])
        let meta = SavedRawMeta(
            width: frame.width, height: frame.height, patternRaw: frame.pattern.rawValue,
            blackLevel: frame.blackLevel, blackLevel4: frame.blackLevel4,
            whiteLevel: frame.whiteLevel,
            wbGainR: frame.wbGainR, wbGainG: frame.wbGainG, wbGainB: frame.wbGainB,
            camToDisplayP3: frame.camToDisplayP3,
            baselineExposureEV: frame.baselineExposureEV,
            capturedISO: frame.capturedISO,
            exposureProduct: frame.exposureProduct
        )
        try JSONEncoder().encode(meta).write(to: metaURL, options: [.atomic])
    }

    /// Loads a saved `.bayer16` + `.bayer.json` frame back into float DN array using alignment-safe `loadUnaligned`.
    public static func loadBayerSidecar(baseURL: URL) -> RawBayerFrame? {
        let binURL = baseURL.appendingPathExtension("bayer16")
        let metaURL = baseURL.appendingPathExtension("bayer.json")
        guard let mData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(SavedRawMeta.self, from: mData),
              let bData = try? Data(contentsOf: binURL),
              bData.count >= meta.width * meta.height * 2 else { return nil }
        let count = meta.width * meta.height
        var floats = [Float](repeating: 0, count: count)
        bData.withUnsafeBytes { raw in
            for i in 0..<count {
                floats[i] = Float(raw.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self))
            }
        }
        let pat = BayerPattern(rawValue: meta.patternRaw) ?? .rggb
        let cm = (meta.camToDisplayP3?.count == 9) ? meta.camToDisplayP3! : [1, 0, 0, 0, 1, 0, 0, 0, 1]
        let bl4 = (meta.blackLevel4?.count == 4) ? meta.blackLevel4! : [meta.blackLevel, meta.blackLevel, meta.blackLevel, meta.blackLevel]
        return RawBayerFrame(
            width: meta.width, height: meta.height, pattern: pat,
            blackLevel: meta.blackLevel, blackLevel4: bl4, whiteLevel: meta.whiteLevel,
            wbGainR: meta.wbGainR, wbGainG: meta.wbGainG, wbGainB: meta.wbGainB,
            camToDisplayP3: cm,
            baselineExposureEV: meta.baselineExposureEV ?? 0.0,
            capturedISO: meta.capturedISO,
            exposureProduct: meta.exposureProduct, floatPixels: floats
        )
    }

    private static func patternFromPixelFormat(_ pf: OSType) -> BayerPattern {
        switch pf {
        case kCVPixelFormatType_14Bayer_RGGB: return .rggb
        case kCVPixelFormatType_14Bayer_BGGR: return .bggr
        case kCVPixelFormatType_14Bayer_GRBG: return .grbg
        case kCVPixelFormatType_14Bayer_GBRG: return .gbrg
        default: return .rggb
        }
    }
}
