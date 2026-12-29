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
    public static let schemaVersion = 1

    public var version: Int
    public var defaultMode: CaptureMode
    public var defaultLens: CameraLens
    public var resolution: ResolutionPreset
    public var rawFormat: RawCaptureFormatPreference
    public var flash: FlashPreference
    public var frontAspectRatio: FrontAspectRatioChoice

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

    // Manual camera controls
    public var whiteBalanceKelvin: AutoOrManual<Double>      // 2500 ... 9000
    public var exposureCompensationEV: Double               // -3.0 ... +3.0

    // Workflow & Preservation preferences
    public var alwaysKeepOriginalCopy: Bool
    public var saveCopyToPhotosLibrary: Bool
    public var preferThermalSafeBursts: Bool
    public var enableShalielieCompatibilityExport: Bool
    public var allowExperimentalEstimatedPeopleForShalielie: Bool
    public var enableDiagnosticsLogging: Bool
    public var stripLocationFromDiagnosticReports: Bool

    public init(
        version: Int = CameraSettingsProfile.schemaVersion,
        defaultMode: CaptureMode = .hdrPlus,
        defaultLens: CameraLens = .main,
        resolution: ResolutionPreset = .auto,
        rawFormat: RawCaptureFormatPreference = .off,
        flash: FlashPreference = .off,
        frontAspectRatio: FrontAspectRatioChoice = .auto,
        hdrStrength: AutoOrManual<Double> = .auto(fallback: 0.72),
        nightBehavior: NightCaptureBehavior = .auto,
        textureIntensity: AutoOrManual<Double> = .auto(fallback: 0.0),
        skinSmoothingIntensity: AutoOrManual<Double> = .auto(fallback: 0.25),
        grainIntensity: AutoOrManual<Double> = .manual(0.0),
        depthStrength: AutoOrManual<Double> = .auto(fallback: 1.0),
        bokehIntensity: AutoOrManual<Double> = .auto(fallback: 0.60),
        simulatedAperture: AutoOrManual<Double> = .auto(fallback: 2.8),
        bokehProfile: OpticalBokehProfile = .creamyClassic,
        whiteBalanceKelvin: AutoOrManual<Double> = .auto(fallback: 5500.0),
        exposureCompensationEV: Double = 0.0,
        alwaysKeepOriginalCopy: Bool = true,
        saveCopyToPhotosLibrary: Bool = false,
        preferThermalSafeBursts: Bool = true,
        enableShalielieCompatibilityExport: Bool = false,
        allowExperimentalEstimatedPeopleForShalielie: Bool = false,
        enableDiagnosticsLogging: Bool = true,
        stripLocationFromDiagnosticReports: Bool = true
    ) {
        self.version = version
        self.defaultMode = defaultMode
        self.defaultLens = defaultLens
        self.resolution = resolution
        self.rawFormat = rawFormat
        self.flash = flash
        self.frontAspectRatio = frontAspectRatio
        self.hdrStrength = hdrStrength
        self.nightBehavior = nightBehavior
        self.textureIntensity = textureIntensity
        self.skinSmoothingIntensity = skinSmoothingIntensity
        self.grainIntensity = grainIntensity
        self.depthStrength = depthStrength
        self.bokehIntensity = bokehIntensity
        self.simulatedAperture = simulatedAperture
        self.bokehProfile = bokehProfile
        self.whiteBalanceKelvin = whiteBalanceKelvin
        self.exposureCompensationEV = exposureCompensationEV
        self.alwaysKeepOriginalCopy = alwaysKeepOriginalCopy
        self.saveCopyToPhotosLibrary = saveCopyToPhotosLibrary
        self.preferThermalSafeBursts = preferThermalSafeBursts
        self.enableShalielieCompatibilityExport = enableShalielieCompatibilityExport
        self.allowExperimentalEstimatedPeopleForShalielie = allowExperimentalEstimatedPeopleForShalielie
        self.enableDiagnosticsLogging = enableDiagnosticsLogging
        self.stripLocationFromDiagnosticReports = stripLocationFromDiagnosticReports
    }

    public static let factoryDefault = CameraSettingsProfile()
}
