import Foundation

/// Wraps any adjustable setting so FinalCam distinguishes genuine Auto behavior
/// from a user-selected manual value (never treating Auto as a hardcoded midpoint).
public struct AutoOrManual<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var isAuto: Bool
    public var manualValue: Value

    public init(isAuto: Bool, manualValue: Value) {
        self.isAuto = isAuto
        self.manualValue = manualValue
    }

    public static func auto(fallback: Value) -> AutoOrManual<Value> {
        AutoOrManual(isAuto: true, manualValue: fallback)
    }

    public static func manual(_ value: Value) -> AutoOrManual<Value> {
        AutoOrManual(isAuto: false, manualValue: value)
    }

    public func resolved(using autoCompute: () -> Value) -> Value {
        isAuto ? autoCompute() : manualValue
    }
}

public enum ComputationalToggle: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case auto
    case on

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .off: return "Off"
        case .auto: return "Auto"
        case .on: return "On"
        }
    }
}

public enum FrameCountPreference: Int, Codable, CaseIterable, Identifiable, Sendable {
    case auto = 0
    case f2 = 2
    case f3 = 3
    case f4 = 4
    case f6 = 6
    case f8 = 8
    case f12 = 12

    public var id: Int { rawValue }

    public var displayLabel: String {
        rawValue == 0 ? "Auto" : "\(rawValue)f"
    }
}

public enum ExposureStrategyPreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case bracketEV
    case burstSameEV

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .auto: return "Auto"
        case .bracketEV: return "Bracket EV"
        case .burstSameEV: return "Fast Burst"
        }
    }
}

public enum PhotosExportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case styles3Native
    case styles3TextureOnly
    case mergedHDR
    case styles3ExperimentalMerged
    case heicAndRAW

    public var id: String { rawValue }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "styles3WithBlur", "styles3Native": self = .styles3Native
        case "styles3TextureOnly": self = .styles3TextureOnly
        case "standardHEIC", "mergedHDR": self = .mergedHDR
        case "styles3ExperimentalMerged": self = .styles3ExperimentalMerged
        case "heicAndRAW": self = .heicAndRAW
        default: self = .styles3Native
        }
    }

    public var displayLabel: String {
        switch self {
        case .styles3Native: return "Styles 3 + Blur"
        case .styles3TextureOnly: return "Texture Only"
        case .mergedHDR: return "Merged HDR+/Night"
        case .styles3ExperimentalMerged: return "Merged + Styles 3 (Exp)"
        case .heicAndRAW: return "HEIC + RAW DNG"
        }
    }

    public var subtitle: String {
        switch self {
        case .styles3Native: return "Untouched native HEIC patched via StylePortCore preserving both Portrait blur & iOS 27 Soft Skin/Glow/Grain (does not include multi-frame HDR merge)."
        case .styles3TextureOnly: return "Strips depth on the Apple Photos export copy only (vault untouched) so iOS 27 Texture/Soft Skin edits cleanly."
        case .mergedHDR: return "Exports FinalCam's multi-frame HDR+/Night Sight Display P3 HEIC directly (no Styles 3)."
        case .styles3ExperimentalMerged: return "Wraps FinalCam's merged HDR+/Night render as an SDR Styles 3 HEIC via StylePortCore (experimental)."
        case .heicAndRAW: return "Exports chosen HEIC paired with companion DNG when captured."
        }
    }
}

public enum NightCaptureBehavior: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case off
    case alwaysOn
    case handheldMaxSNR

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Motion Metered)"
        case .off: return "Off"
        case .alwaysOn: return "Always On"
        case .handheldMaxSNR: return "Max Noise Reduction"
        }
    }
}

public enum CompositionGridMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case ruleOfThirds
    case goldenRatio
    case square

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .off: return "Off"
        case .ruleOfThirds: return "3×3"
        case .goldenRatio: return "Phi"
        case .square: return "1:1"
        }
    }
}

public enum LongExposureMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case waterCrowdAvg
    case lightTrailsMax

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .off: return "Off"
        case .waterCrowdAvg: return "Smooth (15f)"
        case .lightTrailsMax: return "Trails (15f)"
        }
    }
}

public enum ExposurePriorityMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case shutterPriority
    case isoPriority
    case manual

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .auto: return "AUTO"
        case .shutterPriority: return "Tv"
        case .isoPriority: return "Sv"
        case .manual: return "MAN"
        }
    }
}

public enum RawCaptureFormatPreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case bayerDNG
    case appleProRAW

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "HEIF Only"
        case .bayerDNG: return "Bayer RAW (DNG)"
        case .appleProRAW: return "Apple ProRAW (DNG)"
        }
    }
}

/// Persisted global default settings (survives app restarts).
/// Distinct from temporary per-session overrides and per-photo edit recipes.
public struct CameraSettingsProfile: Codable, Equatable, Sendable {
    public static let schemaVersion = 3

    public var version: Int
    public var defaultMode: CaptureMode
    public var defaultLens: CameraLens
    public var resolution: ResolutionPreset
    public var rawFormat: RawCaptureFormatPreference
    public var flash: FlashPreference
    public var frontAspectRatio: FrontAspectRatioChoice

    // Independent computational toggles (usable in Photo, Portrait, RAW, ProRAW)
    public var hdrToggle: ComputationalToggle
    public var hdrEnhancedEnabled: Bool
    public var hdrEnhancedMethod: HDRMethod
    public var hdrLabEnabled: Bool
    public var hdrLabAIRouterEnabled: Bool
    public var hdrLabAIFinishingEnabled: Bool
    public var hdrLabOpticalDeconv: Bool
    public var hdrLabSupersample48To24: Bool
    public var rawZeroArtificialSharpening: Bool
    public var hdrLabEngine: HDREngineProfile
    public var hdrToneMapper: HDRToneMapperChoice
    public var proRAWLocalToneMap: Double
    public var enableNightInPortrait: Bool
    public var aiHDREnabled: Bool
    public var nightToggle: ComputationalToggle
    public var frameCountPreference: FrameCountPreference
    public var exposureStrategy: ExposureStrategyPreference
    public var autoMergeAfterCapture: Bool
    public var manualEVMode: Bool
    public var manualEVOffsets: [Float]
    public var pinnedReferenceFrameIndex: Int
    public var mirrorFrontCamera: Bool
    public var applyViewfinderPresetToGallery: Bool
    public var liveViewfinderFX: Bool
    public var photosExportMode: PhotosExportMode
    public var torchEnabled: Bool
    public var torchLevel: Float

    // Computational defaults (Auto = real scene-dependent computation)
    public var hdrStrength: AutoOrManual<Double>             // 0.0 ... 1.0
    public var nightBehavior: NightCaptureBehavior
    public var textureIntensity: AutoOrManual<Double>        // -1.0 ... +1.0
    public var skinSmoothingIntensity: AutoOrManual<Double>  // 0.0 ... 1.0
    public var grainIntensity: AutoOrManual<Double>          // 0.0 ... 1.0
    public var depthStrength: AutoOrManual<Double>           // 0.0 ... 2.0
    public var bokehIntensity: AutoOrManual<Double>          // 0.0 ... 1.0
    public var simulatedAperture: AutoOrManual<Double>       // 1.4 ... 16.0
    public var bokehProfile: OpticalBokehProfile
    public var rememberLastBokehSettings: Bool
    public var lastUsedBokehRecipe: EditRecipe?

    // Manual camera controls
    public var whiteBalanceKelvin: AutoOrManual<Double>      // 2500 ... 9000
    public var exposureCompensationEV: Double               // -3.0 ... +3.0

    // Workflow & Preservation preferences
    public var alwaysKeepOriginalCopy: Bool
    public var saveCopyToPhotosLibrary: Bool
    public var autoDeleteAfterExport: Bool
    public var preferThermalSafeBursts: Bool
    public var enableShalielieCompatibilityExport: Bool
    public var allowExperimentalEstimatedPeopleForShalielie: Bool
    public var exportEditedWithMetadata: Bool
    public var enableDiagnosticsLogging: Bool
    public var stripLocationFromDiagnosticReports: Bool

    // v16 Viewfinder Aids, Remote/Camera Control, Long Exposure & Opt-in GPS
    public var enableGPSTagging: Bool
    public var showHistogram: Bool
    public var showHighlightZebras: Bool
    public var showFocusPeaking: Bool
    public var compositionGrid: CompositionGridMode
    public var showHorizonLevel: Bool
    public var rotateIconsWithGravity: Bool
    public var selfTimerSeconds: Int
    public var longExposureMode: LongExposureMode
    public var exposurePriorityMode: ExposurePriorityMode

    public init(
        version: Int = CameraSettingsProfile.schemaVersion,
        defaultMode: CaptureMode = .photo,
        defaultLens: CameraLens = .main,
        resolution: ResolutionPreset = .mp24,
        rawFormat: RawCaptureFormatPreference = .off,
        flash: FlashPreference = .off,
        frontAspectRatio: FrontAspectRatioChoice = .auto,
        hdrToggle: ComputationalToggle = .off,
        hdrEnhancedEnabled: Bool = false,
        hdrEnhancedMethod: HDRMethod = .adaptiveTrueHDR,
        hdrLabEnabled: Bool = false,
        hdrLabAIRouterEnabled: Bool = false,
        hdrLabAIFinishingEnabled: Bool = true,
        hdrLabOpticalDeconv: Bool = false,
        hdrLabSupersample48To24: Bool = true,
        rawZeroArtificialSharpening: Bool = true,
        hdrLabEngine: HDREngineProfile = .googleHDRPlus,
        hdrToneMapper: HDRToneMapperChoice = .auto,
        proRAWLocalToneMap: Double = 0.55,
        enableNightInPortrait: Bool = false,
        aiHDREnabled: Bool = true,
        nightToggle: ComputationalToggle = .off,
        frameCountPreference: FrameCountPreference = .auto,
        exposureStrategy: ExposureStrategyPreference = .auto,
        autoMergeAfterCapture: Bool = true,
        manualEVMode: Bool = false,
        manualEVOffsets: [Float] = [-2.0, -0.7, 0.0, 0.7],
        pinnedReferenceFrameIndex: Int = -1,
        mirrorFrontCamera: Bool = true,
        applyViewfinderPresetToGallery: Bool = false,
        liveViewfinderFX: Bool = false,
        photosExportMode: PhotosExportMode = .styles3Native,
        torchEnabled: Bool = false,
        torchLevel: Float = 0.5,
        hdrStrength: AutoOrManual<Double> = .auto(fallback: 0.72),
        nightBehavior: NightCaptureBehavior = .auto,
        textureIntensity: AutoOrManual<Double> = .auto(fallback: 0.0),
        skinSmoothingIntensity: AutoOrManual<Double> = .auto(fallback: 0.25),
        grainIntensity: AutoOrManual<Double> = .auto(fallback: 0.0),
        depthStrength: AutoOrManual<Double> = .auto(fallback: 1.0),
        bokehIntensity: AutoOrManual<Double> = .auto(fallback: 0.45),
        simulatedAperture: AutoOrManual<Double> = .auto(fallback: 2.8),
        bokehProfile: OpticalBokehProfile = .creamyClassic,
        rememberLastBokehSettings: Bool = true,
        lastUsedBokehRecipe: EditRecipe? = nil,
        whiteBalanceKelvin: AutoOrManual<Double> = .auto(fallback: 5500.0),
        exposureCompensationEV: Double = 0.0,
        alwaysKeepOriginalCopy: Bool = true,
        saveCopyToPhotosLibrary: Bool = false,
        autoDeleteAfterExport: Bool = false,
        preferThermalSafeBursts: Bool = true,
        enableShalielieCompatibilityExport: Bool = true,
        allowExperimentalEstimatedPeopleForShalielie: Bool = true,
        exportEditedWithMetadata: Bool = true,
        enableDiagnosticsLogging: Bool = true,
        stripLocationFromDiagnosticReports: Bool = true,
        enableGPSTagging: Bool = false,
        showHistogram: Bool = false,
        showHighlightZebras: Bool = false,
        showFocusPeaking: Bool = true,
        compositionGrid: CompositionGridMode = .off,
        showHorizonLevel: Bool = false,
        rotateIconsWithGravity: Bool = true,
        selfTimerSeconds: Int = 0,
        longExposureMode: LongExposureMode = .off,
        exposurePriorityMode: ExposurePriorityMode = .auto
    ) {
        self.version = version
        self.defaultMode = defaultMode
        self.defaultLens = defaultLens
        self.resolution = resolution
        self.rawFormat = rawFormat
        self.flash = flash
        self.frontAspectRatio = frontAspectRatio
        self.hdrToggle = hdrToggle
        self.hdrEnhancedEnabled = hdrEnhancedEnabled
        self.hdrEnhancedMethod = hdrEnhancedMethod
        self.hdrLabEnabled = hdrLabEnabled
        self.hdrLabAIRouterEnabled = hdrLabAIRouterEnabled
        self.hdrLabAIFinishingEnabled = hdrLabAIFinishingEnabled
        self.hdrLabOpticalDeconv = hdrLabOpticalDeconv
        self.hdrLabSupersample48To24 = hdrLabSupersample48To24
        self.rawZeroArtificialSharpening = rawZeroArtificialSharpening
        self.hdrLabEngine = hdrLabEngine
        self.hdrToneMapper = hdrToneMapper
        self.proRAWLocalToneMap = proRAWLocalToneMap
        self.enableNightInPortrait = enableNightInPortrait
        self.aiHDREnabled = aiHDREnabled
        self.nightToggle = nightToggle
        self.frameCountPreference = frameCountPreference
        self.exposureStrategy = exposureStrategy
        self.autoMergeAfterCapture = autoMergeAfterCapture
        self.manualEVMode = manualEVMode
        self.manualEVOffsets = manualEVOffsets
        self.pinnedReferenceFrameIndex = pinnedReferenceFrameIndex
        self.mirrorFrontCamera = mirrorFrontCamera
        self.applyViewfinderPresetToGallery = applyViewfinderPresetToGallery
        self.liveViewfinderFX = liveViewfinderFX
        self.photosExportMode = photosExportMode
        self.torchEnabled = torchEnabled
        self.torchLevel = torchLevel
        self.hdrStrength = hdrStrength
        self.nightBehavior = nightBehavior
        self.textureIntensity = textureIntensity
        self.skinSmoothingIntensity = skinSmoothingIntensity
        self.grainIntensity = grainIntensity
        self.depthStrength = depthStrength
        self.bokehIntensity = bokehIntensity
        self.simulatedAperture = simulatedAperture
        self.bokehProfile = bokehProfile
        self.rememberLastBokehSettings = rememberLastBokehSettings
        self.lastUsedBokehRecipe = lastUsedBokehRecipe
        self.whiteBalanceKelvin = whiteBalanceKelvin
        self.exposureCompensationEV = exposureCompensationEV
        self.alwaysKeepOriginalCopy = alwaysKeepOriginalCopy
        self.saveCopyToPhotosLibrary = saveCopyToPhotosLibrary
        self.autoDeleteAfterExport = autoDeleteAfterExport
        self.preferThermalSafeBursts = preferThermalSafeBursts
        self.enableShalielieCompatibilityExport = enableShalielieCompatibilityExport
        self.allowExperimentalEstimatedPeopleForShalielie = allowExperimentalEstimatedPeopleForShalielie
        self.exportEditedWithMetadata = exportEditedWithMetadata
        self.enableDiagnosticsLogging = enableDiagnosticsLogging
        self.stripLocationFromDiagnosticReports = stripLocationFromDiagnosticReports
        self.enableGPSTagging = enableGPSTagging
        self.showHistogram = showHistogram
        self.showHighlightZebras = showHighlightZebras
        self.showFocusPeaking = showFocusPeaking
        self.compositionGrid = compositionGrid
        self.showHorizonLevel = showHorizonLevel
        self.rotateIconsWithGravity = rotateIconsWithGravity
        self.selfTimerSeconds = selfTimerSeconds
        self.longExposureMode = longExposureMode
        self.exposurePriorityMode = exposurePriorityMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CameraSettingsProfile.factoryDefault
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? d.version
        defaultMode = (try? c.decodeIfPresent(CaptureMode.self, forKey: .defaultMode)) ?? d.defaultMode
        defaultLens = (try? c.decodeIfPresent(CameraLens.self, forKey: .defaultLens)) ?? d.defaultLens
        resolution = (try? c.decodeIfPresent(ResolutionPreset.self, forKey: .resolution)) ?? d.resolution
        rawFormat = (try? c.decodeIfPresent(RawCaptureFormatPreference.self, forKey: .rawFormat)) ?? d.rawFormat
        flash = (try? c.decodeIfPresent(FlashPreference.self, forKey: .flash)) ?? d.flash
        frontAspectRatio = (try? c.decodeIfPresent(FrontAspectRatioChoice.self, forKey: .frontAspectRatio)) ?? d.frontAspectRatio
        hdrToggle = (try? c.decodeIfPresent(ComputationalToggle.self, forKey: .hdrToggle)) ?? d.hdrToggle
        hdrEnhancedEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .hdrEnhancedEnabled)) ?? d.hdrEnhancedEnabled
        hdrEnhancedMethod = (try? c.decodeIfPresent(HDRMethod.self, forKey: .hdrEnhancedMethod)) ?? d.hdrEnhancedMethod
        hdrLabEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .hdrLabEnabled)) ?? d.hdrLabEnabled
        hdrLabAIRouterEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .hdrLabAIRouterEnabled)) ?? d.hdrLabAIRouterEnabled
        hdrLabAIFinishingEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .hdrLabAIFinishingEnabled)) ?? d.hdrLabAIFinishingEnabled
        hdrLabOpticalDeconv = (try? c.decodeIfPresent(Bool.self, forKey: .hdrLabOpticalDeconv)) ?? d.hdrLabOpticalDeconv
        hdrLabSupersample48To24 = (try? c.decodeIfPresent(Bool.self, forKey: .hdrLabSupersample48To24)) ?? d.hdrLabSupersample48To24
        rawZeroArtificialSharpening = (try? c.decodeIfPresent(Bool.self, forKey: .rawZeroArtificialSharpening)) ?? d.rawZeroArtificialSharpening
        hdrLabEngine = (try? c.decodeIfPresent(HDREngineProfile.self, forKey: .hdrLabEngine)) ?? d.hdrLabEngine
        hdrToneMapper = (try? c.decodeIfPresent(HDRToneMapperChoice.self, forKey: .hdrToneMapper)) ?? d.hdrToneMapper
        proRAWLocalToneMap = (try? c.decodeIfPresent(Double.self, forKey: .proRAWLocalToneMap)) ?? d.proRAWLocalToneMap
        enableNightInPortrait = (try? c.decodeIfPresent(Bool.self, forKey: .enableNightInPortrait)) ?? d.enableNightInPortrait
        aiHDREnabled = (try? c.decodeIfPresent(Bool.self, forKey: .aiHDREnabled)) ?? d.aiHDREnabled
        nightToggle = (try? c.decodeIfPresent(ComputationalToggle.self, forKey: .nightToggle)) ?? d.nightToggle
        frameCountPreference = (try? c.decodeIfPresent(FrameCountPreference.self, forKey: .frameCountPreference)) ?? d.frameCountPreference
        exposureStrategy = (try? c.decodeIfPresent(ExposureStrategyPreference.self, forKey: .exposureStrategy)) ?? d.exposureStrategy
        autoMergeAfterCapture = (try? c.decodeIfPresent(Bool.self, forKey: .autoMergeAfterCapture)) ?? d.autoMergeAfterCapture
        manualEVMode = (try? c.decodeIfPresent(Bool.self, forKey: .manualEVMode)) ?? d.manualEVMode
        manualEVOffsets = (try? c.decodeIfPresent([Float].self, forKey: .manualEVOffsets)) ?? d.manualEVOffsets
        pinnedReferenceFrameIndex = (try? c.decodeIfPresent(Int.self, forKey: .pinnedReferenceFrameIndex)) ?? d.pinnedReferenceFrameIndex
        mirrorFrontCamera = (try? c.decodeIfPresent(Bool.self, forKey: .mirrorFrontCamera)) ?? d.mirrorFrontCamera
        applyViewfinderPresetToGallery = (try? c.decodeIfPresent(Bool.self, forKey: .applyViewfinderPresetToGallery)) ?? d.applyViewfinderPresetToGallery
        liveViewfinderFX = (try? c.decodeIfPresent(Bool.self, forKey: .liveViewfinderFX)) ?? d.liveViewfinderFX
        photosExportMode = (try? c.decodeIfPresent(PhotosExportMode.self, forKey: .photosExportMode)) ?? d.photosExportMode
        torchEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .torchEnabled)) ?? d.torchEnabled
        torchLevel = (try? c.decodeIfPresent(Float.self, forKey: .torchLevel)) ?? d.torchLevel
        hdrStrength = (try? c.decodeIfPresent(AutoOrManual<Double>.self, forKey: .hdrStrength)) ?? d.hdrStrength
        nightBehavior = (try? c.decodeIfPresent(NightCaptureBehavior.self, forKey: .nightBehavior)) ?? d.nightBehavior
        textureIntensity = (try? c.decodeIfPresent(AutoOrManual<Double>.self, forKey: .textureIntensity)) ?? d.textureIntensity
        skinSmoothingIntensity = (try? c.decodeIfPresent(AutoOrManual<Double>.self, forKey: .skinSmoothingIntensity)) ?? d.skinSmoothingIntensity
        grainIntensity = (try? c.decodeIfPresent(AutoOrManual<Double>.self, forKey: .grainIntensity)) ?? d.grainIntensity
        depthStrength = (try? c.decodeIfPresent(AutoOrManual<Double>.self, forKey: .depthStrength)) ?? d.depthStrength
        bokehIntensity = (try? c.decodeIfPresent(AutoOrManual<Double>.self, forKey: .bokehIntensity)) ?? d.bokehIntensity
        simulatedAperture = (try? c.decodeIfPresent(AutoOrManual<Double>.self, forKey: .simulatedAperture)) ?? d.simulatedAperture
        bokehProfile = (try? c.decodeIfPresent(OpticalBokehProfile.self, forKey: .bokehProfile)) ?? d.bokehProfile
        rememberLastBokehSettings = (try? c.decodeIfPresent(Bool.self, forKey: .rememberLastBokehSettings)) ?? d.rememberLastBokehSettings
        lastUsedBokehRecipe = try? c.decodeIfPresent(EditRecipe.self, forKey: .lastUsedBokehRecipe)
        whiteBalanceKelvin = (try? c.decodeIfPresent(AutoOrManual<Double>.self, forKey: .whiteBalanceKelvin)) ?? d.whiteBalanceKelvin
        exposureCompensationEV = (try? c.decodeIfPresent(Double.self, forKey: .exposureCompensationEV)) ?? d.exposureCompensationEV
        alwaysKeepOriginalCopy = (try? c.decodeIfPresent(Bool.self, forKey: .alwaysKeepOriginalCopy)) ?? d.alwaysKeepOriginalCopy
        saveCopyToPhotosLibrary = (try? c.decodeIfPresent(Bool.self, forKey: .saveCopyToPhotosLibrary)) ?? d.saveCopyToPhotosLibrary
        autoDeleteAfterExport = (try? c.decodeIfPresent(Bool.self, forKey: .autoDeleteAfterExport)) ?? d.autoDeleteAfterExport
        preferThermalSafeBursts = (try? c.decodeIfPresent(Bool.self, forKey: .preferThermalSafeBursts)) ?? d.preferThermalSafeBursts
        enableShalielieCompatibilityExport = (try? c.decodeIfPresent(Bool.self, forKey: .enableShalielieCompatibilityExport)) ?? d.enableShalielieCompatibilityExport
        allowExperimentalEstimatedPeopleForShalielie = (try? c.decodeIfPresent(Bool.self, forKey: .allowExperimentalEstimatedPeopleForShalielie)) ?? d.allowExperimentalEstimatedPeopleForShalielie
        exportEditedWithMetadata = (try? c.decodeIfPresent(Bool.self, forKey: .exportEditedWithMetadata)) ?? d.exportEditedWithMetadata
        enableDiagnosticsLogging = (try? c.decodeIfPresent(Bool.self, forKey: .enableDiagnosticsLogging)) ?? d.enableDiagnosticsLogging
        stripLocationFromDiagnosticReports = (try? c.decodeIfPresent(Bool.self, forKey: .stripLocationFromDiagnosticReports)) ?? d.stripLocationFromDiagnosticReports
        enableGPSTagging = (try? c.decodeIfPresent(Bool.self, forKey: .enableGPSTagging)) ?? d.enableGPSTagging
        showHistogram = (try? c.decodeIfPresent(Bool.self, forKey: .showHistogram)) ?? d.showHistogram
        showHighlightZebras = (try? c.decodeIfPresent(Bool.self, forKey: .showHighlightZebras)) ?? d.showHighlightZebras
        showFocusPeaking = (try? c.decodeIfPresent(Bool.self, forKey: .showFocusPeaking)) ?? d.showFocusPeaking
        compositionGrid = (try? c.decodeIfPresent(CompositionGridMode.self, forKey: .compositionGrid)) ?? d.compositionGrid
        showHorizonLevel = (try? c.decodeIfPresent(Bool.self, forKey: .showHorizonLevel)) ?? d.showHorizonLevel
        rotateIconsWithGravity = (try? c.decodeIfPresent(Bool.self, forKey: .rotateIconsWithGravity)) ?? d.rotateIconsWithGravity
        selfTimerSeconds = (try? c.decodeIfPresent(Int.self, forKey: .selfTimerSeconds)) ?? d.selfTimerSeconds
        longExposureMode = (try? c.decodeIfPresent(LongExposureMode.self, forKey: .longExposureMode)) ?? d.longExposureMode
        exposurePriorityMode = (try? c.decodeIfPresent(ExposurePriorityMode.self, forKey: .exposurePriorityMode)) ?? d.exposurePriorityMode
    }

    public static let factoryDefault = CameraSettingsProfile()
}
