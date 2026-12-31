import Foundation

/// High-level capture modes offered by FinalCam.
/// Availability is always determined dynamically by `CameraCapabilityDetector` on device.
public enum CaptureMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case photo
    case pro
    case hdrPlus
    case nightSight
    case portrait
    case proRAW
    case bayerRAW
    case processZero

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .photo: return "Photo"
        case .pro: return "Pro"
        case .hdrPlus: return "HDR+"
        case .nightSight: return "Night"
        case .portrait: return "Portrait"
        case .proRAW: return "ProRAW"
        case .bayerRAW: return "RAW"
        case .processZero: return "Zero"
        }
    }

    public var shortDescription: String {
        switch self {
        case .photo: return "Balanced native HEIF capture preserving HDR gain map and Exif."
        case .pro: return "Native Auto AE or full manual Shutter Speed, ISO, Focus & White Balance within hardware limits."
        case .hdrPlus: return "Multi-frame RAW alignment & Wiener merge with balanced backlit tone mapping."
        case .nightSight: return "Motion-metered adaptive low-light burst with noise-aware merging & natural night tone."
        case .portrait: return "Depth-aware capture with Portrait matte, semantic mattes, and post-capture optical bokeh."
        case .proRAW: return "Single-frame Apple ProRAW DNG retaining Apple's computational linear raw data."
        case .bayerRAW: return "Single-frame sensor Bayer RAW DNG without multi-frame merging."
        case .processZero: return "True minimal-processing original capture (single Bayer RAW DNG where supported)."
        }
    }

    public var requiresPhysicalDeviceTopology: Bool {
        switch self {
        case .pro, .hdrPlus, .nightSight, .bayerRAW, .processZero:
            return true
        case .photo, .proRAW, .portrait:
            return false
        }
    }

    public var prefersVirtualDepthTopology: Bool {
        self == .portrait || self == .photo
    }
}

/// Physical or logical camera lens selection tailored for iPhone 17 Pro Max,
/// dynamically verified against discovered hardware.
public enum CameraLens: String, Codable, CaseIterable, Identifiable, Sendable {
    case ultraWide
    case main
    case telephoto
    case front

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .ultraWide: return "0.5×"
        case .main: return "1×"
        case .telephoto: return "4×"
        case .front: return "Front"
        }
    }

    public var nominalFocalLengthMM: Double {
        switch self {
        case .ultraWide: return 13.0
        case .main: return 24.0
        case .telephoto: return 100.0
        case .front: return 23.0
        }
    }

    /// Fixed physical lens aperture on iPhone 17 Pro Max (verified spec; never variable).
    public var nominalPhysicalAperture: Double {
        switch self {
        case .ultraWide: return 2.2
        case .main: return 1.78
        case .telephoto: return 2.8
        case .front: return 1.9
        }
    }

    public var isFront: Bool { self == .front }
}

/// Supported resolution tiers. Actual pixel dimensions come from `activeFormat.supportedMaxPhotoDimensions`.
public enum ResolutionPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case mp12
    case mp18
    case mp24
    case mp48

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .auto: return "Auto"
        case .mp12: return "12 MP"
        case .mp18: return "18 MP"
        case .mp24: return "24 MP"
        case .mp48: return "48 MP"
        }
    }

    public var targetPixelCount: Int {
        switch self {
        case .auto: return 12_200_000
        case .mp12: return 12_200_000
        case .mp18: return 18_400_000
        case .mp24: return 24_500_000
        case .mp48: return 48_800_000
        }
    }
}

public typealias AspectRatioChoice = FrontAspectRatioChoice

public enum FrontAspectRatioChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case ratio1x1
    case ratio3x4
    case ratio4x3
    case ratio9x16
    case ratio16x9

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .auto: return "Auto"
        case .ratio1x1: return "1:1"
        case .ratio3x4: return "3:4"
        case .ratio4x3: return "4:3"
        case .ratio9x16: return "9:16"
        case .ratio16x9: return "16:9"
        }
    }

    /// Width / Height ratio in portrait display orientation (nil = full sensor uncropped).
    public var portraitWidthOverHeight: Double? {
        switch self {
        case .auto: return nil
        case .ratio1x1: return 1.0
        case .ratio3x4: return 3.0 / 4.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio9x16: return 9.0 / 16.0
        case .ratio16x9: return 16.0 / 9.0
        }
    }
}

public enum FlashPreference: String, Codable, CaseIterable, Identifiable, Sendable {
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

/// Explicit provenance tag so FinalCam never confuses captured depth with estimated masks.
public enum DepthSourceType: String, Codable, Sendable {
    case capturedStereoDisparity = "CAPTURED_STEREO"
    case capturedTrueDepth = "CAPTURED_TRUEDEPTH"
    case capturedLiDAR = "CAPTURED_LIDAR"
    case capturedPortraitMatte = "CAPTURED_MATTE"
    case estimatedNeural = "ESTIMATED_NEURAL"
    case estimatedVision = "ESTIMATED_VISION"
    case none = "NONE"

    public var isPhysicallyCaptured: Bool {
        switch self {
        case .capturedStereoDisparity, .capturedTrueDepth, .capturedLiDAR, .capturedPortraitMatte:
            return true
        case .estimatedNeural, .estimatedVision, .none:
            return false
        }
    }

    public var displayLabel: String {
        switch self {
        case .capturedStereoDisparity: return "Captured Stereo Depth"
        case .capturedTrueDepth: return "Captured TrueDepth"
        case .capturedLiDAR: return "Captured LiDAR"
        case .capturedPortraitMatte: return "Captured Portrait Matte"
        case .estimatedNeural: return "Estimated (Depth Anything V2)"
        case .estimatedVision: return "Estimated (Vision)"
        case .none: return "No Depth"
        }
    }
}

public enum RawKind: String, Codable, Sendable {
    case none
    case bayer
    case appleProRAW
}

/// Sensor calibration values extracted directly from DNG metadata (`kCGImagePropertyDNGDictionary`)
/// for exact linear normalization, RCD demosaicing, white balance, and Wiener noise variance modeling.
public struct DNGCalibrationMetadata: Codable, Equatable, Sendable {
    public let blackLevel: Float
    public let whiteLevel: Float
    public let cfaPattern: BayerPattern
    public let wbGainR: Float
    public let wbGainG: Float
    public let wbGainB: Float
    public let noiseShotAlpha: Double
    public let noiseReadBeta: Double

    public init(
        blackLevel: Float = 528.0,
        whiteLevel: Float = 4095.0,
        cfaPattern: BayerPattern = .rggb,
        wbGainR: Float = 1.0,
        wbGainG: Float = 1.0,
        wbGainB: Float = 1.0,
        noiseShotAlpha: Double = 0.0006,
        noiseReadBeta: Double = 0.00008
    ) {
        self.blackLevel = blackLevel
        self.whiteLevel = max(blackLevel + 1.0, whiteLevel)
        self.cfaPattern = cfaPattern
        self.wbGainR = wbGainR
        self.wbGainG = wbGainG
        self.wbGainB = wbGainB
        self.noiseShotAlpha = max(1e-7, noiseShotAlpha)
        self.noiseReadBeta = max(1e-8, noiseReadBeta)
    }

    public static func fromISO(_ iso: Double, cfa: BayerPattern = .rggb) -> DNGCalibrationMetadata {
        let model = WienerNoiseModel.fromISO(iso)
        return DNGCalibrationMetadata(
            blackLevel: 0.0,
            whiteLevel: 16383.0,
            cfaPattern: cfa,
            noiseShotAlpha: model.shotNoiseAlpha,
            noiseReadBeta: model.readNoiseBeta
        )
    }
}

public struct PhotoDimension: Codable, Equatable, Hashable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var megapixels: Double {
        Double(width * height) / 1_000_000.0
    }

    public var formatted: String {
        "\(width)×\(height)"
    }
}

/// Runtime-discovered capability record for a single lens/topology.
public struct LensCapability: Codable, Equatable, Sendable {
    public let lens: CameraLens
    public let deviceName: String
    public let deviceUniqueID: String
    public let isVirtualDevice: Bool
    public let maxPhotoDimension: PhotoDimension?
    public let supportedDimensions: [PhotoDimension]
    public let supportsBayerRAW: Bool
    public let bayerPixelFormats: [UInt32]
    public let supportsAppleProRAW: Bool
    public let proRAWPixelFormats: [UInt32]
    public let supportsDepth: Bool
    public let supportsPortraitEffectsMatte: Bool
    public let supportedSemanticMattes: [String]
    public let maxBracketedPhotoCount: Int
    public let supportsManualExposure: Bool
    public let minISO: Float
    public let maxISO: Float
    public let minExposureSeconds: Double
    public let maxExposureSeconds: Double
    public let supportedDynamicAspectRatios: [String]
    public let supportsSmartFraming: Bool
    public let switchOverZoomFactors: [Double]

    public init(
        lens: CameraLens,
        deviceName: String,
        deviceUniqueID: String,
        isVirtualDevice: Bool,
        maxPhotoDimension: PhotoDimension?,
        supportedDimensions: [PhotoDimension],
        supportsBayerRAW: Bool,
        bayerPixelFormats: [UInt32],
        supportsAppleProRAW: Bool,
        proRAWPixelFormats: [UInt32],
        supportsDepth: Bool,
        supportsPortraitEffectsMatte: Bool,
        supportedSemanticMattes: [String],
        maxBracketedPhotoCount: Int,
        supportsManualExposure: Bool,
        minISO: Float,
        maxISO: Float,
        minExposureSeconds: Double,
        maxExposureSeconds: Double,
        supportedDynamicAspectRatios: [String] = [],
        supportsSmartFraming: Bool = false,
        switchOverZoomFactors: [Double] = []
    ) {
        self.lens = lens
        self.deviceName = deviceName
        self.deviceUniqueID = deviceUniqueID
        self.isVirtualDevice = isVirtualDevice
        self.maxPhotoDimension = maxPhotoDimension
        self.supportedDimensions = supportedDimensions
        self.supportsBayerRAW = supportsBayerRAW
        self.bayerPixelFormats = bayerPixelFormats
        self.supportsAppleProRAW = supportsAppleProRAW
        self.proRAWPixelFormats = proRAWPixelFormats
        self.supportsDepth = supportsDepth
        self.supportsPortraitEffectsMatte = supportsPortraitEffectsMatte
        self.supportedSemanticMattes = supportedSemanticMattes
        self.maxBracketedPhotoCount = maxBracketedPhotoCount
        self.supportsManualExposure = supportsManualExposure
        self.minISO = minISO
        self.maxISO = maxISO
        self.minExposureSeconds = minExposureSeconds
        self.maxExposureSeconds = maxExposureSeconds
        self.supportedDynamicAspectRatios = supportedDynamicAspectRatios
        self.supportsSmartFraming = supportsSmartFraming
        self.switchOverZoomFactors = switchOverZoomFactors
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lens = (try? c.decodeIfPresent(CameraLens.self, forKey: .lens)) ?? .main
        deviceName = (try? c.decodeIfPresent(String.self, forKey: .deviceName)) ?? ""
        deviceUniqueID = (try? c.decodeIfPresent(String.self, forKey: .deviceUniqueID)) ?? ""
        isVirtualDevice = (try? c.decodeIfPresent(Bool.self, forKey: .isVirtualDevice)) ?? false
        maxPhotoDimension = try? c.decodeIfPresent(PhotoDimension.self, forKey: .maxPhotoDimension)
        supportedDimensions = (try? c.decodeIfPresent([PhotoDimension].self, forKey: .supportedDimensions)) ?? []
        supportsBayerRAW = (try? c.decodeIfPresent(Bool.self, forKey: .supportsBayerRAW)) ?? false
        bayerPixelFormats = (try? c.decodeIfPresent([UInt32].self, forKey: .bayerPixelFormats)) ?? []
        supportsAppleProRAW = (try? c.decodeIfPresent(Bool.self, forKey: .supportsAppleProRAW)) ?? false
        proRAWPixelFormats = (try? c.decodeIfPresent([UInt32].self, forKey: .proRAWPixelFormats)) ?? []
        supportsDepth = (try? c.decodeIfPresent(Bool.self, forKey: .supportsDepth)) ?? false
        supportsPortraitEffectsMatte = (try? c.decodeIfPresent(Bool.self, forKey: .supportsPortraitEffectsMatte)) ?? false
        supportedSemanticMattes = (try? c.decodeIfPresent([String].self, forKey: .supportedSemanticMattes)) ?? []
        maxBracketedPhotoCount = (try? c.decodeIfPresent(Int.self, forKey: .maxBracketedPhotoCount)) ?? 0
        supportsManualExposure = (try? c.decodeIfPresent(Bool.self, forKey: .supportsManualExposure)) ?? false
        minISO = (try? c.decodeIfPresent(Float.self, forKey: .minISO)) ?? 32
        maxISO = (try? c.decodeIfPresent(Float.self, forKey: .maxISO)) ?? 6400
        minExposureSeconds = (try? c.decodeIfPresent(Double.self, forKey: .minExposureSeconds)) ?? 1.0 / 10000.0
        maxExposureSeconds = (try? c.decodeIfPresent(Double.self, forKey: .maxExposureSeconds)) ?? 1.0
        supportedDynamicAspectRatios = (try? c.decodeIfPresent([String].self, forKey: .supportedDynamicAspectRatios)) ?? []
        supportsSmartFraming = (try? c.decodeIfPresent(Bool.self, forKey: .supportsSmartFraming)) ?? false
        switchOverZoomFactors = (try? c.decodeIfPresent([Double].self, forKey: .switchOverZoomFactors)) ?? []
    }
}

/// Complete device capability matrix generated dynamically at runtime.
public struct HardwareCapabilityMatrix: Codable, Equatable, Sendable {
    public let deviceModelIdentifier: String
    public let osVersion: String
    public let capturedAt: Date
    public let physicalCapabilities: [CameraLens: LensCapability]
    public let virtualBackDepthCapability: LensCapability?
    public let hasLiDARSupport: Bool

    public init(
        deviceModelIdentifier: String,
        osVersion: String,
        capturedAt: Date = Date(),
        physicalCapabilities: [CameraLens: LensCapability],
        virtualBackDepthCapability: LensCapability?,
        hasLiDARSupport: Bool
    ) {
        self.deviceModelIdentifier = deviceModelIdentifier
        self.osVersion = osVersion
        self.capturedAt = capturedAt
        self.physicalCapabilities = physicalCapabilities
        self.virtualBackDepthCapability = virtualBackDepthCapability
        self.hasLiDARSupport = hasLiDARSupport
    }

    /// Evaluates whether a given mode can genuinely run on the selected lens,
    /// returning a user-facing explanation when unsupported.
    public func modeAvailability(mode: CaptureMode, lens: CameraLens) -> (available: Bool, reason: String?) {
        let physical = physicalCapabilities[lens]
        switch mode {
        case .photo:
            guard physical != nil || (!lens.isFront && virtualBackDepthCapability != nil) else {
                return (false, "\(lens.displayLabel) camera not detected on this device.")
            }
            return (true, nil)

        case .pro:
            guard let cap = physical else {
                return (false, "\(lens.displayLabel) physical camera unavailable.")
            }
            if !cap.supportsManualExposure {
                return (true, "Custom shutter/ISO unavailable on this lens; Auto AE remains active.")
            }
            return (true, nil)

        case .proRAW:
            guard let cap = physical else {
                return (false, "\(lens.displayLabel) physical camera unavailable.")
            }
            if !cap.supportsAppleProRAW {
                return (false, "Apple ProRAW is not supported on \(lens.displayLabel) in this format.")
            }
            return (true, nil)

        case .bayerRAW:
            guard let cap = physical else {
                return (false, "\(lens.displayLabel) physical camera unavailable.")
            }
            if !cap.supportsBayerRAW {
                return (false, "Bayer RAW is not exposed by Apple on \(lens.displayLabel). Use Zero mode for lowest-processing HEIC.")
            }
            return (true, nil)

        case .processZero:
            // Available on ALL 4 lenses: true Bayer RAW DNG where exposed,
            // else lowest-processing HEIC (.speed, fusion/HDR/distortion/depth disabled)!
            guard let cap = physical else {
                return (false, "\(lens.displayLabel) camera unavailable.")
            }
            if !cap.supportsBayerRAW {
                return (true, "No Bayer RAW on \(lens.displayLabel); captures lowest-processing HEIC (.speed, fusion off).")
            }
            return (true, nil)

        case .hdrPlus:
            guard let cap = physical else {
                return (false, "\(lens.displayLabel) physical camera unavailable.")
            }
            if cap.supportsBayerRAW && cap.maxBracketedPhotoCount >= 2 {
                return (true, nil)
            }
            if cap.maxBracketedPhotoCount >= 2 {
                return (true, "Bayer RAW unavailable; will fuse processed exposure brackets.")
            }
            return (true, "Bracketing unavailable; will apply single-frame highlight-balanced HDR.")

        case .nightSight:
            guard let cap = physical else {
                return (false, "\(lens.displayLabel) physical camera unavailable.")
            }
            if cap.supportsBayerRAW && cap.maxBracketedPhotoCount >= 2 {
                return (true, nil)
            }
            if cap.maxBracketedPhotoCount >= 2 {
                return (true, "Bayer RAW unavailable; will merge processed low-light frames.")
            }
            return (false, "Multi-frame bracket capture is unsupported on \(lens.displayLabel).")

        case .portrait:
            if lens.isFront {
                guard let cap = physical, cap.supportsDepth else {
                    return (false, "TrueDepth depth delivery is unavailable on this front camera format.")
                }
                return (true, nil)
            } else {
                if let vCap = virtualBackDepthCapability, vCap.supportsDepth {
                    return (true, nil)
                }
                if hasLiDARSupport {
                    return (true, "No stereo depth on this lens; Portrait bokeh uses AI Depth (Depth Anything V2) fallback.")
                }
                return (false, "No hardware depth source available; Vision-only portrait fallback stays inside the editor.")
            }
        }
    }

    /// Strict guard enforcing Apple's documented rule that ProRAW cannot be used with bracketed capture.
    public static func canBracketCapture(rawKind: RawKind, maxBracketedCount: Int) -> Bool {
        guard maxBracketedCount >= 2 else { return false }
        switch rawKind {
        case .appleProRAW:
            return false
        case .bayer, .none:
            return true
        }
    }

    /// Determines whether the capture session must use a single physical lens topology (exposing
    /// Bayer RAW & manual exposure brackets) instead of the virtual depth multi-cam.
    /// Keeps virtual stereo depth intact for standard Photo and Portrait modes!
    public static func shouldForcePhysicalTopology(
        effectiveMode: CaptureMode,
        lens: CameraLens,
        hdrLabEnabled: Bool,
        hdrLabAIRouterEnabled: Bool,
        hdrLabEngine: HDREngineProfile,
        hdrEnhancedEnabled: Bool,
        hdrEnhancedMethod: HDRMethod,
        hdrToggle: ComputationalToggle,
        nightToggle: ComputationalToggle,
        nightInPortraitEnabled: Bool,
        isLowLight: Bool
    ) -> Bool {
        if effectiveMode == .portrait {
            return nightInPortraitEnabled && isLowLight
        }
        if effectiveMode.requiresPhysicalDeviceTopology {
            return true
        }
        if lens.isFront {
            return false
        }
        if hdrLabAIRouterEnabled && effectiveMode != .proRAW {
            return true
        }
        if hdrLabEnabled && hdrLabEngine != .appleSmartHDR && hdrLabEngine != .appleProRAWPure && hdrLabEngine != .proRAWRescue {
            return true
        }
        if !hdrLabEnabled && hdrEnhancedEnabled && hdrEnhancedMethod != .proRAWTrueTone {
            return true
        }
        if effectiveMode == .photo && (hdrToggle == .on || nightToggle == .on) {
            return true
        }
        return false
    }

    /// Selects the highest supported `PhotoDimension` matching a preset.
    public static func resolveDimension(
        preset: ResolutionPreset,
        supported: [PhotoDimension],
        requireBayerSafeCap: Bool
    ) -> PhotoDimension? {
        guard !supported.isEmpty else { return nil }
        let sorted = supported.sorted { ($0.width * $0.height) < ($1.width * $1.height) }
        if requireBayerSafeCap {
            // Keep multi-frame bursts within 12 MP range unless only larger exists to prevent jetsam OOM.
            if let safe = sorted.last(where: { $0.width * $0.height <= 14_000_000 }) {
                return safe
            }
            return sorted.first
        }
        switch preset {
        case .auto:
            // Prefer 24 MP if available, else closest to 12 MP.
            if let mp24 = sorted.last(where: { $0.width * $0.height <= 26_000_000 && $0.width * $0.height >= 20_000_000 }) {
                return mp24
            }
            return sorted.last(where: { $0.width * $0.height <= 14_000_000 }) ?? sorted.last
        case .mp12:
            return sorted.last(where: { $0.width * $0.height <= 14_000_000 }) ?? sorted.first
        case .mp18:
            return sorted.last(where: { $0.width * $0.height <= 20_500_000 }) ?? sorted.last
        case .mp24:
            return sorted.last(where: { $0.width * $0.height <= 26_000_000 }) ?? sorted.last
        case .mp48:
            return sorted.last
        }
    }
}

/// Camera-reported metadata snapshot preserved alongside every captured asset.
public struct CaptureMetadataRecord: Codable, Equatable, Sendable {
    public let assetID: UUID
    public let capturedAt: Date
    public let mode: CaptureMode
    public let lens: CameraLens
    public let deviceModel: String
    public let focalLengthMM: Double?
    public let equivalentFocalLength35mm: Double?
    public let physicalApertureFNumber: Double?
    public let exposureTimeSeconds: Double?
    public let iso: Double?
    public let exposureBiasEV: Double?
    public let whiteBalanceTempK: Double?
    public let whiteBalanceTint: Double?
    public let focusPosition: Float?
    public let orientation: Int
    public let colorSpaceName: String
    public let pixelDimensions: PhotoDimension
    public let rawKind: RawKind
    public let hasHDRGainMap: Bool
    public let depthSource: DepthSourceType
    public let hasPortraitEffectsMatte: Bool
    public let capturedSemanticMattes: [String]
    public let estimatedMasksGenerated: [String]
    public let burstFramesCaptured: Int
    public let burstFramesMerged: Int
    public let burstFramesRejected: Int
    public let appliedStages: [String]
    public let alignmentMeanResidual: Double?
    public let estimatedSNRBoostDB: Double?
    public let captureDurationMS: Double
    public let processingDurationMS: Double
    public let shalielieExportSummary: String?

    public init(
        assetID: UUID,
        capturedAt: Date = Date(),
        mode: CaptureMode,
        lens: CameraLens,
        deviceModel: String,
        focalLengthMM: Double? = nil,
        equivalentFocalLength35mm: Double? = nil,
        physicalApertureFNumber: Double? = nil,
        exposureTimeSeconds: Double? = nil,
        iso: Double? = nil,
        exposureBiasEV: Double? = nil,
        whiteBalanceTempK: Double? = nil,
        whiteBalanceTint: Double? = nil,
        focusPosition: Float? = nil,
        orientation: Int = 1,
        colorSpaceName: String = "Display P3",
        pixelDimensions: PhotoDimension,
        rawKind: RawKind = .none,
        hasHDRGainMap: Bool = false,
        depthSource: DepthSourceType = .none,
        hasPortraitEffectsMatte: Bool = false,
        capturedSemanticMattes: [String] = [],
        estimatedMasksGenerated: [String] = [],
        burstFramesCaptured: Int = 1,
        burstFramesMerged: Int = 1,
        burstFramesRejected: Int = 0,
        appliedStages: [String] = [],
        alignmentMeanResidual: Double? = nil,
        estimatedSNRBoostDB: Double? = nil,
        captureDurationMS: Double = 0,
        processingDurationMS: Double = 0,
        shalielieExportSummary: String? = nil
    ) {
        self.assetID = assetID
        self.capturedAt = capturedAt
        self.mode = mode
        self.lens = lens
        self.deviceModel = deviceModel
        self.focalLengthMM = focalLengthMM
        self.equivalentFocalLength35mm = equivalentFocalLength35mm
        self.physicalApertureFNumber = physicalApertureFNumber
        self.exposureTimeSeconds = exposureTimeSeconds
        self.iso = iso
        self.exposureBiasEV = exposureBiasEV
        self.whiteBalanceTempK = whiteBalanceTempK
        self.whiteBalanceTint = whiteBalanceTint
        self.focusPosition = focusPosition
        self.orientation = orientation
        self.colorSpaceName = colorSpaceName
        self.pixelDimensions = pixelDimensions
        self.rawKind = rawKind
        self.hasHDRGainMap = hasHDRGainMap
        self.depthSource = depthSource
        self.hasPortraitEffectsMatte = hasPortraitEffectsMatte
        self.capturedSemanticMattes = capturedSemanticMattes
        self.estimatedMasksGenerated = estimatedMasksGenerated
        self.burstFramesCaptured = burstFramesCaptured
        self.burstFramesMerged = burstFramesMerged
        self.burstFramesRejected = burstFramesRejected
        self.appliedStages = appliedStages
        self.alignmentMeanResidual = alignmentMeanResidual
        self.estimatedSNRBoostDB = estimatedSNRBoostDB
        self.captureDurationMS = captureDurationMS
        self.processingDurationMS = processingDurationMS
        self.shalielieExportSummary = shalielieExportSummary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        assetID = try c.decode(UUID.self, forKey: .assetID)
        capturedAt = (try? c.decodeIfPresent(Date.self, forKey: .capturedAt)) ?? Date()
        mode = (try? c.decodeIfPresent(CaptureMode.self, forKey: .mode)) ?? .photo
        lens = (try? c.decodeIfPresent(CameraLens.self, forKey: .lens)) ?? .main
        deviceModel = (try? c.decodeIfPresent(String.self, forKey: .deviceModel)) ?? "iPhone"
        focalLengthMM = try? c.decodeIfPresent(Double.self, forKey: .focalLengthMM)
        equivalentFocalLength35mm = try? c.decodeIfPresent(Double.self, forKey: .equivalentFocalLength35mm)
        physicalApertureFNumber = try? c.decodeIfPresent(Double.self, forKey: .physicalApertureFNumber)
        exposureTimeSeconds = try? c.decodeIfPresent(Double.self, forKey: .exposureTimeSeconds)
        iso = try? c.decodeIfPresent(Double.self, forKey: .iso)
        exposureBiasEV = try? c.decodeIfPresent(Double.self, forKey: .exposureBiasEV)
        whiteBalanceTempK = try? c.decodeIfPresent(Double.self, forKey: .whiteBalanceTempK)
        whiteBalanceTint = try? c.decodeIfPresent(Double.self, forKey: .whiteBalanceTint)
        focusPosition = try? c.decodeIfPresent(Float.self, forKey: .focusPosition)
        orientation = (try? c.decodeIfPresent(Int.self, forKey: .orientation)) ?? 1
        colorSpaceName = (try? c.decodeIfPresent(String.self, forKey: .colorSpaceName)) ?? "Display P3"
        pixelDimensions = (try? c.decodeIfPresent(PhotoDimension.self, forKey: .pixelDimensions)) ?? PhotoDimension(width: 4032, height: 3024)
        rawKind = (try? c.decodeIfPresent(RawKind.self, forKey: .rawKind)) ?? .none
        hasHDRGainMap = (try? c.decodeIfPresent(Bool.self, forKey: .hasHDRGainMap)) ?? false
        depthSource = (try? c.decodeIfPresent(DepthSourceType.self, forKey: .depthSource)) ?? .none
        hasPortraitEffectsMatte = (try? c.decodeIfPresent(Bool.self, forKey: .hasPortraitEffectsMatte)) ?? false
        capturedSemanticMattes = (try? c.decodeIfPresent([String].self, forKey: .capturedSemanticMattes)) ?? []
        estimatedMasksGenerated = (try? c.decodeIfPresent([String].self, forKey: .estimatedMasksGenerated)) ?? []
        burstFramesCaptured = (try? c.decodeIfPresent(Int.self, forKey: .burstFramesCaptured)) ?? 1
        burstFramesMerged = (try? c.decodeIfPresent(Int.self, forKey: .burstFramesMerged)) ?? 1
        burstFramesRejected = (try? c.decodeIfPresent(Int.self, forKey: .burstFramesRejected)) ?? 0
        appliedStages = (try? c.decodeIfPresent([String].self, forKey: .appliedStages)) ?? []
        alignmentMeanResidual = try? c.decodeIfPresent(Double.self, forKey: .alignmentMeanResidual)
        estimatedSNRBoostDB = try? c.decodeIfPresent(Double.self, forKey: .estimatedSNRBoostDB)
        captureDurationMS = (try? c.decodeIfPresent(Double.self, forKey: .captureDurationMS)) ?? 0
        processingDurationMS = (try? c.decodeIfPresent(Double.self, forKey: .processingDurationMS)) ?? 0
        shalielieExportSummary = try? c.decodeIfPresent(String.self, forKey: .shalielieExportSummary)
    }
}
