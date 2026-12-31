import Foundation

/// Original FinalCam optical bokeh PSF profiles inspired by classical lens optics.
/// Uses zero proprietary Vivo or ZEISS trademarks, code, or lens names.
public enum OpticalBokehProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case neutralRound
    case creamyClassic
    case swirlyVintage
    case hexSpatial
    case cineTriangle
    case cineOval
    case anamorphicFlare
    case mirrorRing

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .neutralRound: return "ZEISS Planar"
        case .creamyClassic: return "ZEISS Sonnar"
        case .swirlyVintage: return "ZEISS Biotar"
        case .hexSpatial: return "ZEISS Distagon"
        case .cineTriangle: return "ZEISS B-Speed"
        case .cineOval: return "ZEISS Cinematic"
        case .anamorphicFlare: return "ZEISS Cine-flare"
        case .mirrorRing: return "ZEISS Mirotar"
        }
    }

    public var subtitle: String {
        switch self {
        case .neutralRound: return "Clean circular discs"
        case .creamyClassic: return "Smooth circular portrait glow"
        case .swirlyVintage: return "Cat-eye vintage swirl bokeh"
        case .hexSpatial: return "6-blade structured geometry"
        case .cineTriangle: return "3-blade arc-triangle highlights"
        case .cineOval: return "Anamorphic oval highlights"
        case .anamorphicFlare: return "Oval discs + horizontal flare"
        case .mirrorRing: return "Hollow donut mirror ring"
        }
    }

    public var bladeCount: Int {
        switch self {
        case .neutralRound, .creamyClassic, .swirlyVintage, .cineOval, .anamorphicFlare, .mirrorRing: return 0
        case .hexSpatial: return 6
        case .cineTriangle: return 3
        }
    }
}

/// Available computational (simulated) depth-of-field f-stops.
/// IMPORTANT: iPhone 17 Pro Max has FIXED physical apertures; these never actuate a physical iris.
public enum SimulatedAperture {
    public static let stops: [Double] = [1.4, 1.8, 2.0, 2.8, 4.0, 5.6, 8.0, 16.0]

    public static func nearestStop(to value: Double) -> Double {
        stops.min(by: { abs($0 - value) < abs($1 - value) }) ?? 2.8
    }

    public static func label(for value: Double) -> String {
        String(format: "f/%.1f", value)
    }
}

/// Normalized 2D point (0...1 in upright displayed orientation, top-left origin).
public struct NormalizedPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
    }

    public static let center = NormalizedPoint(x: 0.5, y: 0.5)
}

/// Complete non-destructive editing recipe for a single photograph.
/// Applied dynamically on top of the immutable original asset.
public struct EditRecipe: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var updatedAt: Date

    // HDR & Tone Balance
    public var toneEnabled: Bool
    public var exposureEV: Double              // -2.0 ... +2.0
    public var hdrBalance: Double              // 0.0 ... 1.0 (0 = neutral, 1 = full balanced dynamic range)
    public var highlightRecovery: Double       // 0.0 ... 1.0
    public var shadowLift: Double              // 0.0 ... 1.0
    public var contrast: Double                // -1.0 ... +1.0
    public var whiteBalanceShiftK: Double      // -2000 ... +2000
    public var tintShift: Double               // -50 ... +50
    public var vibrance: Double                // -1.0 ... +1.0

    // Skin Smoothing & Texture (Photographic Styles 3-inspired independent engine)
    public var skinTextureEnabled: Bool
    public var skinSmoothing: Double           // 0.0 ... 1.0 (attenuates mid-band blemishes, preserves pores)
    public var textureAdjust: Double           // -1.0 ... +1.0 (negative = soft/glow, positive = crisp)
    public var fineDetailPreservation: Double  // 0.0 ... 1.0 (protects pores, eyes, eyebrows, lashes)
    public var skinDetailRecovery: Double      // 0.0 ... 1.0 (re-injects subtle natural micro-texture)
    public var naturalSkinTone: Double         // 0.0 ... 1.0 (reduces blotchy redness spikes)
    public var filmGrainIntensity: Double      // 0.0 ... 1.0 (luminance-weighted deterministic grain)
    public var filmGrainSeed: UInt64

    // Film Looks, .cube 3D LUTs & Halation
    public var filmLookID: String              // "natural" or built-in preset ID or "cube:<filename>"
    public var filmLookIntensity: Double       // 0.0 ... 1.0
    public var halationIntensity: Double       // 0.0 ... 1.0

    // Real RAW source editing (CIRAWFilter) & Geometry
    public var useRAWSource: Bool
    public var straightenDegrees: Double       // -15.0 ... +15.0
    public var cropAspectPreset: String        // "free", "1:1", "4:3", "3:4", "16:9", "9:16"
    public var autoPerspective: Bool

    // Computational Depth & Optical Bokeh
    public var bokehEnabled: Bool
    public var focusPoint: NormalizedPoint
    public var simulatedApertureFStop: Double  // Computational DoF: 1.4 ... 16.0
    public var bokehIntensity: Double          // 0.0 ... 1.0
    public var foregroundBlur: Double          // 0.0 ... 1.0
    public var blurFalloff: Double             // 0.2 ... 2.0 (1.0 = physical thin-lens baseline)
    public var depthStrength: Double           // 0.0 ... 2.0
    public var subjectEdgeRefinement: Double   // 0.0 ... 1.0
    public var bokehProfile: OpticalBokehProfile
    public var virtualFocalLengthMM: Double    // 24 ... 200
    public var focusRange: Double              // 0 ... 1
    public var highlightBoost: Double          // 0 ... 8
    public var bokehRim: Double                // 0 ... 1
    public var bokehSwirl: Double              // 0 ... 1
    public var catEye: Double                  // 0 ... 1
    public var colorFringe: Double             // 0 ... 1
    public var flareStrength: Double           // 0 ... 1

    public init(
        schemaVersion: Int = EditRecipe.currentSchemaVersion,
        updatedAt: Date = Date(),
        toneEnabled: Bool = false,
        exposureEV: Double = 0.0,
        hdrBalance: Double = 0.0,
        highlightRecovery: Double = 0.0,
        shadowLift: Double = 0.0,
        contrast: Double = 0.0,
        whiteBalanceShiftK: Double = 0.0,
        tintShift: Double = 0.0,
        vibrance: Double = 0.0,
        skinTextureEnabled: Bool = false,
        skinSmoothing: Double = 0.0,
        textureAdjust: Double = 0.0,
        fineDetailPreservation: Double = 0.85,
        skinDetailRecovery: Double = 0.0,
        naturalSkinTone: Double = 0.0,
        filmGrainIntensity: Double = 0.0,
        filmGrainSeed: UInt64 = 1,
        filmLookID: String = "natural",
        filmLookIntensity: Double = 1.0,
        halationIntensity: Double = 0.0,
        useRAWSource: Bool = false,
        straightenDegrees: Double = 0.0,
        cropAspectPreset: String = "free",
        autoPerspective: Bool = false,
        bokehEnabled: Bool = false,
        focusPoint: NormalizedPoint = .center,
        simulatedApertureFStop: Double = 2.8,
        bokehIntensity: Double = 0.65,
        foregroundBlur: Double = 0.45,
        blurFalloff: Double = 1.0,
        depthStrength: Double = 1.0,
        subjectEdgeRefinement: Double = 0.75,
        bokehProfile: OpticalBokehProfile = .neutralRound,
        virtualFocalLengthMM: Double = 35,
        focusRange: Double = 0,
        highlightBoost: Double = 3.4,
        bokehRim: Double = 0.3,
        bokehSwirl: Double = 0,
        catEye: Double = 0,
        colorFringe: Double = 0,
        flareStrength: Double = 0
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.toneEnabled = toneEnabled
        self.exposureEV = exposureEV
        self.hdrBalance = hdrBalance
        self.highlightRecovery = highlightRecovery
        self.shadowLift = shadowLift
        self.contrast = contrast
        self.whiteBalanceShiftK = whiteBalanceShiftK
        self.tintShift = tintShift
        self.vibrance = vibrance
        self.skinTextureEnabled = skinTextureEnabled
        self.skinSmoothing = skinSmoothing
        self.textureAdjust = textureAdjust
        self.fineDetailPreservation = fineDetailPreservation
        self.skinDetailRecovery = skinDetailRecovery
        self.naturalSkinTone = naturalSkinTone
        self.filmGrainIntensity = filmGrainIntensity
        self.filmGrainSeed = filmGrainSeed
        self.filmLookID = filmLookID
        self.filmLookIntensity = filmLookIntensity
        self.halationIntensity = halationIntensity
        self.useRAWSource = useRAWSource
        self.straightenDegrees = straightenDegrees
        self.cropAspectPreset = cropAspectPreset
        self.autoPerspective = autoPerspective
        self.bokehEnabled = bokehEnabled
        self.focusPoint = focusPoint
        self.simulatedApertureFStop = simulatedApertureFStop
        self.bokehIntensity = bokehIntensity
        self.foregroundBlur = foregroundBlur
        self.blurFalloff = blurFalloff
        self.depthStrength = depthStrength
        self.subjectEdgeRefinement = subjectEdgeRefinement
        self.bokehProfile = bokehProfile
        self.virtualFocalLengthMM = virtualFocalLengthMM
        self.focusRange = focusRange
        self.highlightBoost = highlightBoost
        self.bokehRim = bokehRim
        self.bokehSwirl = bokehSwirl
        self.catEye = catEye
        self.colorFringe = colorFringe
        self.flareStrength = flareStrength
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EditRecipe.original()
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? d.updatedAt
        exposureEV = (try? c.decodeIfPresent(Double.self, forKey: .exposureEV)) ?? d.exposureEV
        hdrBalance = (try? c.decodeIfPresent(Double.self, forKey: .hdrBalance)) ?? d.hdrBalance
        highlightRecovery = (try? c.decodeIfPresent(Double.self, forKey: .highlightRecovery)) ?? d.highlightRecovery
        shadowLift = (try? c.decodeIfPresent(Double.self, forKey: .shadowLift)) ?? d.shadowLift
        contrast = (try? c.decodeIfPresent(Double.self, forKey: .contrast)) ?? d.contrast
        whiteBalanceShiftK = (try? c.decodeIfPresent(Double.self, forKey: .whiteBalanceShiftK)) ?? d.whiteBalanceShiftK
        tintShift = (try? c.decodeIfPresent(Double.self, forKey: .tintShift)) ?? d.tintShift
        vibrance = (try? c.decodeIfPresent(Double.self, forKey: .vibrance)) ?? d.vibrance
        skinSmoothing = (try? c.decodeIfPresent(Double.self, forKey: .skinSmoothing)) ?? d.skinSmoothing
        textureAdjust = (try? c.decodeIfPresent(Double.self, forKey: .textureAdjust)) ?? d.textureAdjust
        fineDetailPreservation = (try? c.decodeIfPresent(Double.self, forKey: .fineDetailPreservation)) ?? d.fineDetailPreservation
        skinDetailRecovery = (try? c.decodeIfPresent(Double.self, forKey: .skinDetailRecovery)) ?? d.skinDetailRecovery
        naturalSkinTone = (try? c.decodeIfPresent(Double.self, forKey: .naturalSkinTone)) ?? d.naturalSkinTone
        filmGrainIntensity = (try? c.decodeIfPresent(Double.self, forKey: .filmGrainIntensity)) ?? d.filmGrainIntensity
        filmGrainSeed = (try? c.decodeIfPresent(UInt64.self, forKey: .filmGrainSeed)) ?? d.filmGrainSeed
        filmLookID = (try? c.decodeIfPresent(String.self, forKey: .filmLookID)) ?? d.filmLookID
        filmLookIntensity = (try? c.decodeIfPresent(Double.self, forKey: .filmLookIntensity)) ?? d.filmLookIntensity
        halationIntensity = (try? c.decodeIfPresent(Double.self, forKey: .halationIntensity)) ?? d.halationIntensity
        useRAWSource = (try? c.decodeIfPresent(Bool.self, forKey: .useRAWSource)) ?? d.useRAWSource
        straightenDegrees = (try? c.decodeIfPresent(Double.self, forKey: .straightenDegrees)) ?? d.straightenDegrees
        cropAspectPreset = (try? c.decodeIfPresent(String.self, forKey: .cropAspectPreset)) ?? d.cropAspectPreset
        autoPerspective = (try? c.decodeIfPresent(Bool.self, forKey: .autoPerspective)) ?? d.autoPerspective
        bokehEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .bokehEnabled)) ?? d.bokehEnabled
        focusPoint = (try? c.decodeIfPresent(NormalizedPoint.self, forKey: .focusPoint)) ?? d.focusPoint
        simulatedApertureFStop = (try? c.decodeIfPresent(Double.self, forKey: .simulatedApertureFStop)) ?? d.simulatedApertureFStop
        bokehIntensity = (try? c.decodeIfPresent(Double.self, forKey: .bokehIntensity)) ?? d.bokehIntensity
        foregroundBlur = (try? c.decodeIfPresent(Double.self, forKey: .foregroundBlur)) ?? d.foregroundBlur
        blurFalloff = (try? c.decodeIfPresent(Double.self, forKey: .blurFalloff)) ?? d.blurFalloff
        depthStrength = (try? c.decodeIfPresent(Double.self, forKey: .depthStrength)) ?? d.depthStrength
        subjectEdgeRefinement = (try? c.decodeIfPresent(Double.self, forKey: .subjectEdgeRefinement)) ?? d.subjectEdgeRefinement
        bokehProfile = (try? c.decodeIfPresent(OpticalBokehProfile.self, forKey: .bokehProfile)) ?? d.bokehProfile
        toneEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .toneEnabled)) ?? (abs(exposureEV) > 0.001 || hdrBalance > 0.001 || highlightRecovery > 0.001 || shadowLift > 0.001 || abs(contrast) > 0.001 || abs(whiteBalanceShiftK) > 1.0 || abs(tintShift) > 0.1 || abs(vibrance) > 0.001)
        skinTextureEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .skinTextureEnabled)) ?? (skinSmoothing > 0.001 || abs(textureAdjust) > 0.001 || filmGrainIntensity > 0.001 || skinDetailRecovery > 0.001 || naturalSkinTone > 0.001 || abs(fineDetailPreservation - 0.85) > 0.001)
        virtualFocalLengthMM = (try? c.decodeIfPresent(Double.self, forKey: .virtualFocalLengthMM)) ?? 35
        focusRange = (try? c.decodeIfPresent(Double.self, forKey: .focusRange)) ?? 0
        highlightBoost = (try? c.decodeIfPresent(Double.self, forKey: .highlightBoost)) ?? 3.4
        bokehRim = (try? c.decodeIfPresent(Double.self, forKey: .bokehRim)) ?? 0.3
        bokehSwirl = (try? c.decodeIfPresent(Double.self, forKey: .bokehSwirl)) ?? (bokehProfile == .swirlyVintage ? 0.8 : 0)
        catEye = (try? c.decodeIfPresent(Double.self, forKey: .catEye)) ?? 0
        colorFringe = (try? c.decodeIfPresent(Double.self, forKey: .colorFringe)) ?? 0
        flareStrength = (try? c.decodeIfPresent(Double.self, forKey: .flareStrength)) ?? 0
    }

    /// True neutral baseline matching the untouched original image.
    public static func original(seed: UInt64 = 1) -> EditRecipe {
        EditRecipe(toneEnabled: false, skinTextureEnabled: false, filmGrainSeed: seed, bokehEnabled: false)
    }

    /// Natural default portrait preset keeping pores, eyes, brows, and hair crisp.
    public static func naturalPortrait(seed: UInt64 = 1, enableBokeh: Bool = true) -> EditRecipe {
        var r = EditRecipe(
            toneEnabled: true,
            highlightRecovery: 0.25,
            shadowLift: 0.15,
            skinTextureEnabled: true,
            skinSmoothing: 0.30,
            textureAdjust: -0.10,
            fineDetailPreservation: 0.88,
            skinDetailRecovery: 0.72,
            naturalSkinTone: 0.45,
            filmGrainIntensity: 0.0,
            filmGrainSeed: seed,
            bokehEnabled: enableBokeh
        )
        r.applyBokehStyle(.creamyClassic)
        r.simulatedApertureFStop = 2.8
        r.bokehIntensity = 0.60
        r.foregroundBlur = 0.35
        r.blurFalloff = 1.0
        r.depthStrength = 1.0
        r.subjectEdgeRefinement = 0.80
        return r
    }

    /// Returns whether any enabled visual adjustment differs from the untouched original/merged baseline.
    public var hasVisualEdits: Bool {
        let hasTone = toneEnabled && (
            abs(exposureEV) > 0.001
                || hdrBalance > 0.001
                || highlightRecovery > 0.001
                || shadowLift > 0.001
                || abs(contrast) > 0.001
                || abs(whiteBalanceShiftK) > 1.0
                || abs(tintShift) > 0.1
                || abs(vibrance) > 0.001
        )
        let hasSkin = skinTextureEnabled && (
            skinSmoothing > 0.001
                || abs(textureAdjust) > 0.001
                || filmGrainIntensity > 0.001
                || abs(fineDetailPreservation - 0.85) > 0.001
                || skinDetailRecovery > 0.001
                || naturalSkinTone > 0.001
        )
        let hasLook = (filmLookID != "natural" && filmLookIntensity > 0.001) || halationIntensity > 0.001
        let hasGeom = abs(straightenDegrees) > 0.05 || cropAspectPreset != "free" || autoPerspective
        return hasTone || hasSkin || hasLook || hasGeom || bokehEnabled || useRAWSource
    }

    /// True whenever edits alter spatial structure or local tone curves (Bokeh blur, Skin smoothing/grain,
    /// non-linear tone sliders) such that computing an ISO 21496-1 gain map against the unedited HDR source
    /// would undo the user's edits on XDR displays. Pure Exposure / WB / Tint / Film Look / Crop keep the gain map.
    public var invalidatesSourceHDRGainMap: Bool {
        if bokehEnabled { return true }
        if skinTextureEnabled && (
            skinSmoothing > 0.001
                || abs(textureAdjust) > 0.001
                || filmGrainIntensity > 0.001
                || abs(fineDetailPreservation - 0.85) > 0.001
                || skinDetailRecovery > 0.001
                || naturalSkinTone > 0.001
        ) {
            return true
        }
        if toneEnabled && (
            hdrBalance > 0.001
                || highlightRecovery > 0.001
                || shadowLift > 0.001
                || abs(contrast) > 0.001
                || abs(vibrance) > 0.001
        ) {
            return true
        }
        return false
    }

    public mutating func clamp() {
        exposureEV = min(max(exposureEV, -2.0), 2.0)
        hdrBalance = min(max(hdrBalance, 0.0), 1.0)
        highlightRecovery = min(max(highlightRecovery, 0.0), 1.0)
        shadowLift = min(max(shadowLift, 0.0), 1.0)
        contrast = min(max(contrast, -1.0), 1.0)
        whiteBalanceShiftK = min(max(whiteBalanceShiftK, -2000.0), 2000.0)
        tintShift = min(max(tintShift, -50.0), 50.0)
        vibrance = min(max(vibrance, -1.0), 1.0)
        skinSmoothing = min(max(skinSmoothing, 0.0), 1.0)
        textureAdjust = min(max(textureAdjust, -1.0), 1.0)
        fineDetailPreservation = min(max(fineDetailPreservation, 0.0), 1.0)
        skinDetailRecovery = min(max(skinDetailRecovery, 0.0), 1.0)
        naturalSkinTone = min(max(naturalSkinTone, 0.0), 1.0)
        filmGrainIntensity = min(max(filmGrainIntensity, 0.0), 1.0)
        filmLookIntensity = min(max(filmLookIntensity, 0.0), 1.0)
        halationIntensity = min(max(halationIntensity, 0.0), 1.0)
        straightenDegrees = min(max(straightenDegrees, -15.0), 15.0)
        simulatedApertureFStop = min(max(simulatedApertureFStop, 1.4), 16.0)
        bokehIntensity = min(max(bokehIntensity, 0.0), 1.0)
        foregroundBlur = min(max(foregroundBlur, 0.0), 1.0)
        blurFalloff = min(max(blurFalloff, 0.2), 2.0)
        depthStrength = min(max(depthStrength, 0.0), 2.0)
        subjectEdgeRefinement = min(max(subjectEdgeRefinement, 0.0), 1.0)
        virtualFocalLengthMM = min(max(virtualFocalLengthMM, 24.0), 200.0)
        focusRange = min(max(focusRange, 0.0), 1.0)
        highlightBoost = min(max(highlightBoost, 0.0), 8.0)
        bokehRim = min(max(bokehRim, 0.0), 1.0)
        bokehSwirl = min(max(bokehSwirl, 0.0), 1.0)
        catEye = min(max(catEye, 0.0), 1.0)
        colorFringe = min(max(colorFringe, 0.0), 1.0)
        flareStrength = min(max(flareStrength, 0.0), 1.0)
        updatedAt = Date()
    }
}

public extension EditRecipe {
    mutating func applyBokehStyle(_ style: OpticalBokehProfile) {
        bokehProfile = style
        blurFalloff = 1.0
        depthStrength = 1.0
        subjectEdgeRefinement = 0.85
        bokehRim = 0.0; bokehSwirl = 0.0; catEye = 0.10; colorFringe = 0.0; flareStrength = 0.0
        switch style {
        case .neutralRound:
            virtualFocalLengthMM = 50; simulatedApertureFStop = 2.4; bokehIntensity = 0.65; focusRange = 0.18; foregroundBlur = 0.40; highlightBoost = 1.4
        case .creamyClassic:
            virtualFocalLengthMM = 85; simulatedApertureFStop = 2.2; bokehIntensity = 0.70; blurFalloff = 1.05; focusRange = 0.18; foregroundBlur = 0.45; highlightBoost = 1.2; catEye = 0.08
        case .swirlyVintage:
            virtualFocalLengthMM = 75; simulatedApertureFStop = 2.0; bokehIntensity = 0.72; focusRange = 0.16; foregroundBlur = 0.40; highlightBoost = 2.2; bokehRim = 0.35; bokehSwirl = 0.65; catEye = 0.45; colorFringe = 0.20
        case .hexSpatial:
            virtualFocalLengthMM = 35; simulatedApertureFStop = 2.8; bokehIntensity = 0.62; blurFalloff = 0.95; focusRange = 0.22; foregroundBlur = 0.35; highlightBoost = 1.8; bokehRim = 0.22; catEye = 0.15; colorFringe = 0.05
        case .cineTriangle:
            virtualFocalLengthMM = 50; simulatedApertureFStop = 2.0; bokehIntensity = 0.72; focusRange = 0.16; foregroundBlur = 0.40; highlightBoost = 2.5; bokehRim = 0.42; catEye = 0.20; colorFringe = 0.30
        case .cineOval:
            virtualFocalLengthMM = 50; simulatedApertureFStop = 2.2; bokehIntensity = 0.68; focusRange = 0.18; foregroundBlur = 0.40; highlightBoost = 2.0; bokehRim = 0.20; catEye = 0.25; colorFringe = 0.15
        case .anamorphicFlare:
            virtualFocalLengthMM = 50; simulatedApertureFStop = 2.2; bokehIntensity = 0.68; focusRange = 0.18; foregroundBlur = 0.40; highlightBoost = 2.2; bokehRim = 0.18; catEye = 0.20; colorFringe = 0.20; flareStrength = 0.45
        case .mirrorRing:
            virtualFocalLengthMM = 100; simulatedApertureFStop = 2.8; bokehIntensity = 0.70; focusRange = 0.20; foregroundBlur = 0.35; highlightBoost = 2.8; bokehRim = 0.45; catEye = 0.05
        }
    }

    /// Natural default bokeh configuration matching classic portrait & vintage swirl glass.
    static func naturalBokehDefault(profile: OpticalBokehProfile = .creamyClassic) -> EditRecipe {
        var r = EditRecipe.original()
        r.bokehEnabled = true
        r.applyBokehStyle(profile)
        return r
    }
}

public struct EditHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let label: String
    public let recipe: EditRecipe

    public init(id: UUID = UUID(), timestamp: Date = Date(), label: String, recipe: EditRecipe) {
        self.id = id
        self.timestamp = timestamp
        self.label = label
        self.recipe = recipe
    }
}

/// Manages undo/redo non-destructive edit history while always keeping the original recipe reachable.
public struct EditHistoryStack: Codable, Equatable, Sendable {
    public let originalRecipe: EditRecipe
    public private(set) var entries: [EditHistoryEntry]
    public private(set) var currentIndex: Int

    public init(originalRecipe: EditRecipe) {
        self.originalRecipe = originalRecipe
        self.entries = [EditHistoryEntry(label: "Original", recipe: originalRecipe)]
        self.currentIndex = 0
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let orig = (try? c.decode(EditRecipe.self, forKey: .originalRecipe)) ?? .original()
        self.originalRecipe = orig
        let decodedEntries = (try? c.decode([EditHistoryEntry].self, forKey: .entries)) ?? []
        if decodedEntries.isEmpty {
            self.entries = [EditHistoryEntry(label: "Original", recipe: orig)]
            self.currentIndex = 0
        } else {
            self.entries = decodedEntries
            let rawIdx = (try? c.decode(Int.self, forKey: .currentIndex)) ?? 0
            self.currentIndex = min(max(rawIdx, 0), decodedEntries.count - 1)
        }
    }

    public var currentRecipe: EditRecipe {
        entries[currentIndex].recipe
    }

    public var canUndo: Bool { currentIndex > 0 }
    public var canRedo: Bool { currentIndex < entries.count - 1 }

    public mutating func commit(label: String, recipe: EditRecipe, maxEntries: Int = 40) {
        var clamped = recipe
        clamped.clamp()
        if currentIndex < entries.count - 1 {
            entries.removeSubrange((currentIndex + 1)..<entries.count)
        }
        entries.append(EditHistoryEntry(label: label, recipe: clamped))
        let cap = max(2, maxEntries)
        if entries.count > cap {
            let overflow = entries.count - cap
            // Always retain index 0 (Original) by removing oldest non-original entries.
            entries.removeSubrange(1...overflow)
        }
        currentIndex = entries.count - 1
    }

    @discardableResult
    public mutating func undo() -> EditRecipe {
        guard canUndo else { return currentRecipe }
        currentIndex -= 1
        return currentRecipe
    }

    @discardableResult
    public mutating func redo() -> EditRecipe {
        guard canRedo else { return currentRecipe }
        currentIndex += 1
        return currentRecipe
    }

    @discardableResult
    public mutating func resetToOriginal() -> EditRecipe {
        commit(label: "Reset to Original", recipe: originalRecipe)
        return currentRecipe
    }
}
