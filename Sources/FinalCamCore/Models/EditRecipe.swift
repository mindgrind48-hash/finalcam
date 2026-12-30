import Foundation

/// Optical bokeh PSF profiles modeled after classic ZEISS optical styles.
/// Note: ZEISS is a registered trademark; these display names are requested for personal sideloaded builds.
/// Internal enum cases and `rawValue`s stay unchanged for full Vault recipe compatibility.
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
        case .neutralRound: return "Clean symmetrical circular discs"
        case .creamyClassic: return "Creamy, buttery-soft portrait glow"
        case .swirlyVintage: return "Swirly cat-eye vintage bokeh"
        case .hexSpatial: return "6-blade hexagonal wide geometry"
        case .cineTriangle: return "3-blade arc-triangle cine highlights"
        case .cineOval: return "Anamorphic oval cine highlights"
        case .anamorphicFlare: return "Oval discs + blue anamorphic flare"
        case .mirrorRing: return "Hollow donut mirror-lens ring"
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

/// Calibrated optical bokeh defaults inspired by classic multifocal portrait optics
/// (trademark-free names; never extreme f/0.95–f/1.4 defaults).
public struct OpticalBokehPreset: Equatable, Sendable {
    public let virtualFocalLengthMM: Double
    public let simulatedApertureFStop: Double
    public let bokehIntensity: Double
    public let depthStrength: Double
    public let blurFalloff: Double
    public let focusRange: Double
    public let foregroundBlur: Double
    public let subjectEdgeRefinement: Double
    public let highlightBoost: Double
    public let bokehRim: Double
    public let bokehSwirl: Double
    public let catEye: Double
    public let colorFringe: Double
    public let flareStrength: Double

    public init(
        virtualFocalLengthMM: Double,
        simulatedApertureFStop: Double,
        bokehIntensity: Double,
        depthStrength: Double,
        blurFalloff: Double,
        focusRange: Double,
        foregroundBlur: Double,
        subjectEdgeRefinement: Double,
        highlightBoost: Double,
        bokehRim: Double,
        bokehSwirl: Double,
        catEye: Double,
        colorFringe: Double,
        flareStrength: Double
    ) {
        self.virtualFocalLengthMM = virtualFocalLengthMM
        self.simulatedApertureFStop = simulatedApertureFStop
        self.bokehIntensity = bokehIntensity
        self.depthStrength = depthStrength
        self.blurFalloff = blurFalloff
        self.focusRange = focusRange
        self.foregroundBlur = foregroundBlur
        self.subjectEdgeRefinement = subjectEdgeRefinement
        self.highlightBoost = highlightBoost
        self.bokehRim = bokehRim
        self.bokehSwirl = bokehSwirl
        self.catEye = catEye
        self.colorFringe = colorFringe
        self.flareStrength = flareStrength
    }
}

public extension OpticalBokehProfile {
    var defaultOpticalPreset: OpticalBokehPreset {
        switch self {
        case .neutralRound:
            return OpticalBokehPreset(virtualFocalLengthMM: 50, simulatedApertureFStop: 2.4, bokehIntensity: 0.65, depthStrength: 1.0, blurFalloff: 1.0, focusRange: 0.18, foregroundBlur: 0.40, subjectEdgeRefinement: 0.85, highlightBoost: 1.4, bokehRim: 0.0, bokehSwirl: 0.0, catEye: 0.10, colorFringe: 0.0, flareStrength: 0.0)
        case .creamyClassic:
            return OpticalBokehPreset(virtualFocalLengthMM: 85, simulatedApertureFStop: 2.2, bokehIntensity: 0.70, depthStrength: 1.0, blurFalloff: 1.05, focusRange: 0.18, foregroundBlur: 0.45, subjectEdgeRefinement: 0.85, highlightBoost: 1.2, bokehRim: 0.0, bokehSwirl: 0.0, catEye: 0.08, colorFringe: 0.0, flareStrength: 0.0)
        case .swirlyVintage:
            return OpticalBokehPreset(virtualFocalLengthMM: 75, simulatedApertureFStop: 2.0, bokehIntensity: 0.72, depthStrength: 1.0, blurFalloff: 1.0, focusRange: 0.16, foregroundBlur: 0.40, subjectEdgeRefinement: 0.85, highlightBoost: 2.2, bokehRim: 0.35, bokehSwirl: 0.65, catEye: 0.45, colorFringe: 0.20, flareStrength: 0.0)
        case .hexSpatial:
            return OpticalBokehPreset(virtualFocalLengthMM: 35, simulatedApertureFStop: 2.8, bokehIntensity: 0.62, depthStrength: 1.0, blurFalloff: 0.95, focusRange: 0.22, foregroundBlur: 0.35, subjectEdgeRefinement: 0.85, highlightBoost: 1.8, bokehRim: 0.22, bokehSwirl: 0.0, catEye: 0.15, colorFringe: 0.05, flareStrength: 0.0)
        case .cineTriangle:
            return OpticalBokehPreset(virtualFocalLengthMM: 50, simulatedApertureFStop: 2.0, bokehIntensity: 0.72, depthStrength: 1.0, blurFalloff: 1.0, focusRange: 0.16, foregroundBlur: 0.40, subjectEdgeRefinement: 0.85, highlightBoost: 2.5, bokehRim: 0.42, bokehSwirl: 0.0, catEye: 0.20, colorFringe: 0.30, flareStrength: 0.0)
        case .cineOval:
            return OpticalBokehPreset(virtualFocalLengthMM: 50, simulatedApertureFStop: 2.2, bokehIntensity: 0.68, depthStrength: 1.0, blurFalloff: 1.0, focusRange: 0.18, foregroundBlur: 0.40, subjectEdgeRefinement: 0.85, highlightBoost: 2.0, bokehRim: 0.20, bokehSwirl: 0.0, catEye: 0.25, colorFringe: 0.15, flareStrength: 0.0)
        case .anamorphicFlare:
            return OpticalBokehPreset(virtualFocalLengthMM: 50, simulatedApertureFStop: 2.2, bokehIntensity: 0.68, depthStrength: 1.0, blurFalloff: 1.0, focusRange: 0.18, foregroundBlur: 0.40, subjectEdgeRefinement: 0.85, highlightBoost: 2.2, bokehRim: 0.18, bokehSwirl: 0.0, catEye: 0.20, colorFringe: 0.20, flareStrength: 0.45)
        case .mirrorRing:
            return OpticalBokehPreset(virtualFocalLengthMM: 100, simulatedApertureFStop: 2.8, bokehIntensity: 0.70, depthStrength: 1.0, blurFalloff: 1.0, focusRange: 0.20, foregroundBlur: 0.35, subjectEdgeRefinement: 0.85, highlightBoost: 2.8, bokehRim: 0.45, bokehSwirl: 0.0, catEye: 0.05, colorFringe: 0.0, flareStrength: 0.0)
        }
    }

    var plainEnglishHelp: (title: String, body: String, tip: String) {
        switch self {
        case .neutralRound:
            return ("ZEISS Planar", "Clean, neutral circular background blur with balanced subject separation and zero weird distortion.", "Best default for everyday portraits, indoor shots, and natural-looking backgrounds.")
        case .creamyClassic:
            return ("ZEISS Sonnar", "Ultra-soft feathered circles that melt busy trees, crowds, and walls smoothly away.", "Best for close-up headshots and flattering skin separation at 85 mm.")
        case .swirlyVintage:
            return ("ZEISS Biotar", "Gently stretches outer background highlights around the center for a dreamy retro-lens look.", "Best with leafy trees, fairy lights, or sunlit foliage behind your subject.")
        case .hexSpatial:
            return ("ZEISS Distagon", "Crisp 6-sided geometric out-of-focus highlights modeled after classic wide-angle lenses.", "Best for 35 mm environmental portraits, streets, and architecture.")
        case .cineTriangle:
            return ("ZEISS B-Speed", "Subtle rounded 3-blade cinema triangle highlights with a hint of optical color fringe.", "Best for creative night portraits with city lamps or neon dots.")
        case .cineOval:
            return ("ZEISS Cinematic", "Tall anamorphic-style oval blur discs without horizontal flare streaks.", "Best for moody film-like portraits and golden-hour backlighting.")
        case .anamorphicFlare:
            return ("ZEISS Cine-flare", "Anamorphic oval discs plus a soft horizontal blue streak radiating from bright lights.", "Best for night streetlights, headlights, and dramatic backlit scenes.")
        case .mirrorRing:
            return ("ZEISS Mirotar", "Hollow donut-shaped highlight rings modeled after compact telephoto mirror lenses.", "Best for distant sparkling backgrounds, water reflections, and 100 mm+ portraits.")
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

    // Computational Depth & Optical Bokeh
    public var bokehEnabled: Bool
    public var focusPoint: NormalizedPoint
    public var hasCustomFocusPoint: Bool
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
        bokehEnabled: Bool = false,
        focusPoint: NormalizedPoint = .center,
        hasCustomFocusPoint: Bool = false,
        simulatedApertureFStop: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.simulatedApertureFStop,
        bokehIntensity: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.bokehIntensity,
        foregroundBlur: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.foregroundBlur,
        blurFalloff: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.blurFalloff,
        depthStrength: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.depthStrength,
        subjectEdgeRefinement: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.subjectEdgeRefinement,
        bokehProfile: OpticalBokehProfile = .neutralRound,
        virtualFocalLengthMM: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.virtualFocalLengthMM,
        focusRange: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.focusRange,
        highlightBoost: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.highlightBoost,
        bokehRim: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.bokehRim,
        bokehSwirl: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.bokehSwirl,
        catEye: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.catEye,
        colorFringe: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.colorFringe,
        flareStrength: Double = OpticalBokehProfile.neutralRound.defaultOpticalPreset.flareStrength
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
        self.bokehEnabled = bokehEnabled
        self.focusPoint = focusPoint
        self.hasCustomFocusPoint = hasCustomFocusPoint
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
        bokehEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .bokehEnabled)) ?? d.bokehEnabled
        focusPoint = (try? c.decodeIfPresent(NormalizedPoint.self, forKey: .focusPoint)) ?? d.focusPoint
        hasCustomFocusPoint = (try? c.decodeIfPresent(Bool.self, forKey: .hasCustomFocusPoint)) ?? false
        simulatedApertureFStop = (try? c.decodeIfPresent(Double.self, forKey: .simulatedApertureFStop)) ?? d.simulatedApertureFStop
        bokehIntensity = (try? c.decodeIfPresent(Double.self, forKey: .bokehIntensity)) ?? d.bokehIntensity
        foregroundBlur = (try? c.decodeIfPresent(Double.self, forKey: .foregroundBlur)) ?? d.foregroundBlur
        blurFalloff = (try? c.decodeIfPresent(Double.self, forKey: .blurFalloff)) ?? d.blurFalloff
        depthStrength = (try? c.decodeIfPresent(Double.self, forKey: .depthStrength)) ?? d.depthStrength
        subjectEdgeRefinement = (try? c.decodeIfPresent(Double.self, forKey: .subjectEdgeRefinement)) ?? d.subjectEdgeRefinement
        bokehProfile = (try? c.decodeIfPresent(OpticalBokehProfile.self, forKey: .bokehProfile)) ?? d.bokehProfile
        toneEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .toneEnabled)) ?? (abs(exposureEV) > 0.001 || hdrBalance > 0.001 || highlightRecovery > 0.001 || shadowLift > 0.001 || abs(contrast) > 0.001 || abs(vibrance) > 0.001)
        skinTextureEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .skinTextureEnabled)) ?? (skinSmoothing > 0.001 || abs(textureAdjust) > 0.001 || filmGrainIntensity > 0.001)
        let dp = bokehProfile.defaultOpticalPreset
        virtualFocalLengthMM = (try? c.decodeIfPresent(Double.self, forKey: .virtualFocalLengthMM)) ?? dp.virtualFocalLengthMM
        focusRange = (try? c.decodeIfPresent(Double.self, forKey: .focusRange)) ?? dp.focusRange
        highlightBoost = (try? c.decodeIfPresent(Double.self, forKey: .highlightBoost)) ?? dp.highlightBoost
        bokehRim = (try? c.decodeIfPresent(Double.self, forKey: .bokehRim)) ?? dp.bokehRim
        bokehSwirl = (try? c.decodeIfPresent(Double.self, forKey: .bokehSwirl)) ?? (bokehProfile == .swirlyVintage ? 0.65 : dp.bokehSwirl)
        catEye = (try? c.decodeIfPresent(Double.self, forKey: .catEye)) ?? dp.catEye
        colorFringe = (try? c.decodeIfPresent(Double.self, forKey: .colorFringe)) ?? dp.colorFringe
        flareStrength = (try? c.decodeIfPresent(Double.self, forKey: .flareStrength)) ?? dp.flareStrength
    }

    /// True neutral baseline matching the untouched original image.
    public static func original(seed: UInt64 = 1) -> EditRecipe {
        EditRecipe(toneEnabled: false, skinTextureEnabled: false, filmGrainSeed: seed, bokehEnabled: false)
    }

    /// Natural default portrait preset keeping pores, eyes, brows, and hair crisp.
    public static func naturalPortrait(seed: UInt64 = 1, enableBokeh: Bool = true) -> EditRecipe {
        EditRecipe(
            toneEnabled: true,
            highlightRecovery: 0.25,
            shadowLift: 0.15,
            skinTextureEnabled: true,
            skinSmoothing: 0.30,
            textureAdjust: -0.10,
            fineDetailPreservation: 0.88,
            skinDetailRecovery: 0.55,
            naturalSkinTone: 0.45,
            filmGrainIntensity: 0.0,
            filmGrainSeed: seed,
            bokehEnabled: enableBokeh,
            simulatedApertureFStop: 2.8,
            bokehIntensity: 0.60,
            foregroundBlur: 0.35,
            blurFalloff: 1.0,
            depthStrength: 1.0,
            subjectEdgeRefinement: 0.80,
            bokehProfile: .creamyClassic
        )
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
                || naturalSkinTone > 0.001
                || skinDetailRecovery > 0.001
        )
        return hasTone || hasSkin || bokehEnabled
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
    mutating func applyBokehStylePreset(_ style: OpticalBokehProfile) {
        let p = style.defaultOpticalPreset
        bokehProfile = style
        virtualFocalLengthMM = p.virtualFocalLengthMM
        simulatedApertureFStop = p.simulatedApertureFStop
        bokehIntensity = p.bokehIntensity
        depthStrength = p.depthStrength
        blurFalloff = p.blurFalloff
        focusRange = p.focusRange
        foregroundBlur = p.foregroundBlur
        subjectEdgeRefinement = p.subjectEdgeRefinement
        highlightBoost = p.highlightBoost
        bokehRim = p.bokehRim
        bokehSwirl = p.bokehSwirl
        catEye = p.catEye
        colorFringe = p.colorFringe
        flareStrength = p.flareStrength
    }

    mutating func applyBokehStyle(_ style: OpticalBokehProfile) {
        applyBokehStylePreset(style)
    }

    /// Natural default bokeh configuration grounded in `OpticalBokehProfile.defaultOpticalPreset`.
    static func naturalBokehDefault(profile: OpticalBokehProfile = .neutralRound) -> EditRecipe {
        var r = EditRecipe.original()
        r.bokehEnabled = true
        r.applyBokehStylePreset(profile)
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
        if entries.count > maxEntries {
            let overflow = entries.count - maxEntries
            // Always retain index 0 (Original) by removing oldest non-original entries.
            entries.removeSubrange(1...(overflow))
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
