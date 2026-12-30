import CoreGraphics
import CoreImage
import Foundation

/// Built-in original film color looks + standard `.cube` 3D LUT importer + highlight halation.
public final class FilmLookEngine: Sendable {
    public struct FilmLookPreset: Identifiable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let subtitle: String
        public let isUserCube: Bool

        public init(id: String, name: String, subtitle: String, isUserCube: Bool = false) {
            self.id = id
            self.name = name
            self.subtitle = subtitle
            self.isUserCube = isUserCube
        }
    }

    public static let builtInPresets: [FilmLookPreset] = [
        FilmLookPreset(id: "natural", name: "Natural", subtitle: "Untouched color"),
        FilmLookPreset(id: "warmPortrait", name: "Gold 200", subtitle: "Warm portrait glow"),
        FilmLookPreset(id: "kodakPortra", name: "Portrait Soft", subtitle: "Creamy golden skin"),
        FilmLookPreset(id: "fujiJade", name: "Jade 400", subtitle: "Cool greens & crisp sky"),
        FilmLookPreset(id: "cineTealAmber", name: "Cine Amber", subtitle: "Teal shadows, warm skin"),
        FilmLookPreset(id: "bleachBypass", name: "Silver Bleach", subtitle: "Muted high-contrast film"),
        FilmLookPreset(id: "monoClassic", name: "Mono Classic", subtitle: "Balanced B&W film"),
        FilmLookPreset(id: "monoRed", name: "Mono Red", subtitle: "Dark skies, bright skin"),
        FilmLookPreset(id: "monoOrange", name: "Mono Orange", subtitle: "Portrait B&W contrast")
    ]

    public static var userLUTDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("FinalCam/LUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func listAllPresets() -> [FilmLookPreset] {
        var list = builtInPresets
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: userLUTDirectory, includingPropertiesForKeys: nil) {
            let cubes = files.filter { $0.pathExtension.lowercased() == "cube" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for url in cubes {
                let stem = url.deletingPathExtension().lastPathComponent
                list.append(FilmLookPreset(id: "cube:\(url.lastPathComponent)", name: stem, subtitle: "Imported .cube LUT", isUserCube: true))
            }
        }
        return list
    }

    @discardableResult
    public static func importCubeFile(from sourceURL: URL) throws -> FilmLookPreset {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: sourceURL)
        guard parseCubeLUT(data: data) != nil else {
            throw NSError(domain: "FinalCam.FilmLook", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unsupported or invalid .cube 3D LUT file."])
        }
        let safeName = sourceURL.lastPathComponent.replacingOccurrences(of: " ", with: "_")
        let dst = userLUTDirectory.appendingPathComponent(safeName)
        try data.write(to: dst, options: [.atomic])
        let stem = dst.deletingPathExtension().lastPathComponent
        return FilmLookPreset(id: "cube:\(safeName)", name: stem, subtitle: "Imported .cube LUT", isUserCube: true)
    }

    public static func deleteUserLUT(id: String) {
        guard id.hasPrefix("cube:") else { return }
        let file = String(id.dropFirst(5))
        try? FileManager.default.removeItem(at: userLUTDirectory.appendingPathComponent(file))
    }

    /// Parses standard Adobe/Resolve 3D `.cube` LUT files into RGBA float cube data
    /// ordered for `CIColorCubeWithColorSpace` (R varies fastest, then G, then B).
    public static func parseCubeLUT(data: Data) -> (dimension: Int, cubeData: Data)? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
            return nil
        }
        var dim = 0
        var dMin: (Float, Float, Float) = (0, 0, 0)
        var dMax: (Float, Float, Float) = (1, 1, 1)
        var entries: [Float] = []
        entries.reserveCapacity(33 * 33 * 33 * 4)

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("TITLE") || line.hasPrefix("LUT_1D_SIZE") {
                if line.hasPrefix("LUT_1D_SIZE") { return nil }
                continue
            }
            if line.hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let n = Int(parts[1]), n >= 2, n <= 65 {
                    dim = n
                } else {
                    return nil
                }
                continue
            }
            if line.hasPrefix("DOMAIN_MIN") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4, let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    dMin = (x, y, z)
                }
                continue
            }
            if line.hasPrefix("DOMAIN_MAX") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4, let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    dMax = (x, y, z)
                }
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3,
                  let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else {
                continue
            }
            let sx = max(1e-5, dMax.0 - dMin.0)
            let sy = max(1e-5, dMax.1 - dMin.1)
            let sz = max(1e-5, dMax.2 - dMin.2)
            entries.append(min(1, max(0, (r - dMin.0) / sx)))
            entries.append(min(1, max(0, (g - dMin.1) / sy)))
            entries.append(min(1, max(0, (b - dMin.2) / sz)))
            entries.append(1.0)
        }

        let expected = dim * dim * dim * 4
        guard dim >= 2, entries.count == expected else { return nil }
        let out = entries.withUnsafeBytes { Data($0) }
        return (dim, out)
    }

    /// Generates compact 33³ analytic 3D LUTs for built-in original film looks (zero copyrighted LUT data).
    public static func makeBuiltInCube(id: String) -> (dimension: Int, cubeData: Data)? {
        guard id != "natural" else { return nil }
        let dim = 25
        var vals = [Float](repeating: 0, count: dim * dim * dim * 4)
        let inv = 1.0 / Float(dim - 1)
        var idx = 0
        for bi in 0..<dim {
            let b0 = Float(bi) * inv
            for gi in 0..<dim {
                let g0 = Float(gi) * inv
                for ri in 0..<dim {
                    let r0 = Float(ri) * inv
                    var r = r0, g = g0, b = b0
                    func sCurve(_ x: Float, _ amt: Float) -> Float {
                        let y = x - amt * sin(2.0 * Float.pi * x)
                        return min(1, max(0, y))
                    }
                    switch id {
                    case "warmPortrait":
                        r = min(1, pow(r0, 0.96) * 1.04 + 0.01)
                        g = min(1, pow(g0, 0.98) * 1.01)
                        b = min(1, pow(b0, 1.04) * 0.94 + 0.005)
                        r = sCurve(r, 0.035); g = sCurve(g, 0.035); b = sCurve(b, 0.03)
                    case "kodakPortra":
                        let lift: Float = 0.025
                        r = lift + sCurve(r0, 0.025) * 0.955 + 0.015 * (1 - b0)
                        g = lift * 0.9 + sCurve(g0, 0.02) * 0.955
                        b = lift * 0.8 + sCurve(b0, 0.015) * 0.91
                        let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                        r = l + (r - l) * 0.94; g = l + (g - l) * 0.94; b = l + (b - l) * 0.92
                    case "fujiJade":
                        let sh = 1.0 - min(1, max(0, (r0 + g0 + b0) / 1.5))
                        r = sCurve(r0, 0.04) * (1.0 - 0.04 * sh)
                        g = min(1, sCurve(g0, 0.04) + 0.022 * sh + 0.015 * g0)
                        b = min(1, sCurve(b0, 0.035) + 0.032 * sh)
                    case "cineTealAmber":
                        let lum = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
                        let hi = min(1, max(0, (lum - 0.35) / 0.65))
                        let lo = 1.0 - hi
                        r = sCurve(min(1, r0 + 0.045 * hi - 0.028 * lo), 0.05)
                        g = sCurve(min(1, g0 + 0.012 * hi + 0.008 * lo), 0.045)
                        b = sCurve(min(1, b0 - 0.040 * hi + 0.052 * lo), 0.045)
                    case "bleachBypass":
                        let l = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
                        r = sCurve(l + (r0 - l) * 0.42, 0.075)
                        g = sCurve(l + (g0 - l) * 0.42, 0.075)
                        b = sCurve(l + (b0 - l) * 0.42, 0.075)
                    case "monoClassic":
                        let y = sCurve(0.299 * r0 + 0.587 * g0 + 0.114 * b0, 0.055)
                        r = y; g = y; b = y
                    case "monoRed":
                        let y = sCurve(0.60 * r0 + 0.32 * g0 + 0.08 * b0, 0.075)
                        r = y; g = y; b = y
                    case "monoOrange":
                        let y = sCurve(0.46 * r0 + 0.44 * g0 + 0.10 * b0, 0.06)
                        r = y; g = y; b = y
                    default:
                        break
                    }
                    vals[idx] = min(1, max(0, r))
                    vals[idx + 1] = min(1, max(0, g))
                    vals[idx + 2] = min(1, max(0, b))
                    vals[idx + 3] = 1.0
                    idx += 4
                }
            }
        }
        return (dim, vals.withUnsafeBytes { Data($0) })
    }

    /// Applies selected film look / `.cube` 3D LUT AND subtle highlight halation bloom in Display P3!
    public static func apply(
        to input: CIImage,
        lookID: String,
        intensity: Double,
        halation: Double
    ) -> CIImage {
        var ci = input
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let amt = min(1.0, max(0.0, intensity))

        if lookID != "natural" && amt > 0.001 {
            let cube: (dimension: Int, cubeData: Data)?
            if lookID.hasPrefix("cube:") {
                let file = String(lookID.dropFirst(5))
                let url = userLUTDirectory.appendingPathComponent(file)
                cube = (try? Data(contentsOf: url)).flatMap { parseCubeLUT(data: $0) }
            } else {
                cube = makeBuiltInCube(id: lookID)
            }
            if let lut = cube,
               let filter = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
                kCIInputImageKey: ci,
                "inputCubeDimension": lut.dimension,
                "inputCubeData": lut.cubeData,
                "inputColorSpace": p3
            ]),
               let looked = filter.outputImage {
                if amt >= 0.995 {
                    ci = looked
                } else {
                    // Use CIDissolveTransition (premultiplied-alpha safe across Display P3 — zero blowout!).
                    if let mix = CIFilter(name: "CIDissolveTransition", parameters: [
                        kCIInputImageKey: ci,
                        kCIInputTargetImageKey: looked,
                        kCIInputTimeKey: amt
                    ])?.outputImage {
                        ci = mix
                    } else {
                        ci = looked
                    }
                }
            }
        }

        let hal = min(1.0, max(0.0, halation))
        if hal > 0.001 {
            let extent = ci.extent
            let radius = max(4.0, min(42.0, Double(max(extent.width, extent.height)) * 0.016))
            // Extract bright specular highlights (> ~0.82), tint warm red-orange film halation, blur, and screen blend!
            let highs = ci.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 2.8, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1.0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.35, w: 0),
                "inputBiasVector": CIVector(x: -2.25, y: -0.82, z: -0.28, w: 0)
            ])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: hal * 0.72, y: hal * 0.28, z: hal * 0.12, w: 1)
            ])
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: extent)
            ci = highs.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: ci])
        }

        return ci
    }
}
