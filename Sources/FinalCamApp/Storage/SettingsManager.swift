import Foundation
import FinalCamCore

/// Persists global default settings separately from temporary camera-session overrides
/// and per-photo editing recipes. Survives app restarts cleanly via atomic JSON storage.
@MainActor
public final class SettingsManager: ObservableObject {
    public static let shared = SettingsManager()

    @Published public var defaults: CameraSettingsProfile {
        didSet { scheduleSaveDefaults() }
    }

    /// Temporary session overrides reset when returning to defaults or relaunching.
    @Published public var sessionMode: CaptureMode
    @Published public var sessionLens: CameraLens
    @Published public var sessionResolution: ResolutionPreset
    @Published public var sessionRawFormat: RawCaptureFormatPreference
    @Published public var sessionFlash: FlashPreference
    @Published public var sessionExposureEV: Double
    @Published public var sessionWhiteBalance: AutoOrManual<Double>
    @Published public var sessionFrontAspectRatio: FrontAspectRatioChoice
    @Published public var sessionHDRToggle: ComputationalToggle
    @Published public var sessionHDREnhancedEnabled: Bool
    @Published public var sessionHDREnhancedMethod: HDRMethod
    @Published public var sessionHDRLabEnabled: Bool
    @Published public var sessionHDRLabAIRouter: Bool
    @Published public var sessionHDRLabAIFinishing: Bool
    @Published public var sessionHDRLabOpticalDeconv: Bool
    @Published public var sessionHDRLabSupersample48To24: Bool
    @Published public var sessionRawZeroSharpen: Bool
    @Published public var sessionHDRLabEngine: HDREngineProfile
    @Published public var sessionHDRToneMapper: HDRToneMapperChoice
    @Published public var sessionProRAWLocalToneMap: Double
    @Published public var sessionNightInPortrait: Bool
    @Published public var sessionAIHDR: Bool
    @Published public var sessionNightToggle: ComputationalToggle
    @Published public var sessionTorchEnabled: Bool
    @Published public var sessionTorchLevel: Float
    @Published public var sessionFrameCount: FrameCountPreference
    @Published public var sessionExposureStrategy: ExposureStrategyPreference
    @Published public var sessionAutoMerge: Bool
    @Published public var sessionManualEVMode: Bool
    @Published public var sessionManualEVOffsets: [Float]
    @Published public var sessionPinnedRefIndex: Int
    @Published public var sessionMirrorFront: Bool
    @Published public var sessionApplyPresetToGallery: Bool
    @Published public var sessionPhotosExportMode: PhotosExportMode
    @Published public var sessionLiveFX: Bool
    @Published public var sessionSkinSmoothing: AutoOrManual<Double>
    @Published public var sessionTexture: AutoOrManual<Double>
    @Published public var sessionGrain: AutoOrManual<Double>
    @Published public var sessionBokehIntensity: AutoOrManual<Double>
    @Published public var sessionSimulatedAperture: AutoOrManual<Double>
    @Published public var sessionBokehProfile: OpticalBokehProfile
    @Published public var sessionEnableGPS: Bool
    @Published public var sessionShowHistogram: Bool
    @Published public var sessionShowZebras: Bool
    @Published public var sessionShowFocusPeaking: Bool
    @Published public var sessionGrid: CompositionGridMode
    @Published public var sessionShowLevel: Bool
    @Published public var sessionRotateIcons: Bool
    @Published public var sessionSelfTimerSeconds: Int
    @Published public var sessionLongExposureMode: LongExposureMode
    @Published public var sessionExposurePriority: ExposurePriorityMode

    private let fileURL: URL
    private let saveQueue = DispatchQueue(label: "com.mindgrind.freshcam.settings", qos: .utility)
    private var pendingSaveWorkItem: DispatchWorkItem?

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("FinalCam", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("settings_defaults.json")

        let loaded = Self.load(from: fileURL) ?? .factoryDefault
        self.defaults = loaded
        self.sessionMode = loaded.defaultMode
        self.sessionLens = loaded.defaultLens
        self.sessionResolution = loaded.resolution
        self.sessionRawFormat = loaded.rawFormat
        self.sessionFlash = loaded.flash
        self.sessionExposureEV = loaded.exposureCompensationEV
        self.sessionWhiteBalance = loaded.whiteBalanceKelvin
        self.sessionFrontAspectRatio = loaded.frontAspectRatio
        self.sessionHDRToggle = loaded.hdrToggle
        self.sessionHDREnhancedEnabled = loaded.hdrEnhancedEnabled
        self.sessionHDREnhancedMethod = loaded.hdrEnhancedMethod
        self.sessionHDRLabEnabled = loaded.hdrLabEnabled
        self.sessionHDRLabAIRouter = loaded.hdrLabAIRouterEnabled
        self.sessionHDRLabAIFinishing = loaded.hdrLabAIFinishingEnabled
        self.sessionHDRLabOpticalDeconv = loaded.hdrLabOpticalDeconv
        self.sessionHDRLabSupersample48To24 = loaded.hdrLabSupersample48To24
        self.sessionRawZeroSharpen = loaded.rawZeroArtificialSharpening
        self.sessionHDRLabEngine = loaded.hdrLabEngine
        self.sessionHDRToneMapper = loaded.hdrToneMapper
        self.sessionProRAWLocalToneMap = loaded.proRAWLocalToneMap
        self.sessionNightInPortrait = loaded.enableNightInPortrait
        self.sessionAIHDR = loaded.aiHDREnabled
        self.sessionNightToggle = loaded.nightToggle
        self.sessionTorchEnabled = loaded.torchEnabled
        self.sessionTorchLevel = loaded.torchLevel
        self.sessionFrameCount = loaded.frameCountPreference
        self.sessionExposureStrategy = loaded.exposureStrategy
        self.sessionAutoMerge = loaded.autoMergeAfterCapture
        self.sessionManualEVMode = loaded.manualEVMode
        self.sessionManualEVOffsets = loaded.manualEVOffsets
        self.sessionPinnedRefIndex = loaded.pinnedReferenceFrameIndex
        self.sessionMirrorFront = loaded.mirrorFrontCamera
        self.sessionApplyPresetToGallery = loaded.applyViewfinderPresetToGallery
        self.sessionPhotosExportMode = loaded.photosExportMode
        self.sessionLiveFX = loaded.liveViewfinderFX
        self.sessionSkinSmoothing = loaded.skinSmoothingIntensity
        self.sessionTexture = loaded.textureIntensity
        self.sessionGrain = loaded.grainIntensity
        self.sessionBokehIntensity = loaded.bokehIntensity
        self.sessionSimulatedAperture = loaded.simulatedAperture
        self.sessionBokehProfile = loaded.bokehProfile
        self.sessionEnableGPS = loaded.enableGPSTagging
        self.sessionShowHistogram = loaded.showHistogram
        self.sessionShowZebras = loaded.showHighlightZebras
        self.sessionShowFocusPeaking = loaded.showFocusPeaking
        self.sessionGrid = loaded.compositionGrid
        self.sessionShowLevel = loaded.showHorizonLevel
        self.sessionRotateIcons = loaded.rotateIconsWithGravity
        self.sessionSelfTimerSeconds = loaded.selfTimerSeconds
        self.sessionLongExposureMode = loaded.longExposureMode
        self.sessionExposurePriority = loaded.exposurePriorityMode
    }

    public func saveSessionAsDefault() {
        var next = defaults
        next.defaultMode = sessionMode
        next.defaultLens = sessionLens
        next.resolution = sessionResolution
        next.rawFormat = sessionRawFormat
        next.flash = sessionFlash
        next.exposureCompensationEV = sessionExposureEV
        next.whiteBalanceKelvin = sessionWhiteBalance
        next.frontAspectRatio = sessionFrontAspectRatio
        next.hdrToggle = sessionHDRToggle
        next.hdrEnhancedEnabled = sessionHDREnhancedEnabled
        next.hdrEnhancedMethod = sessionHDREnhancedMethod
        next.hdrLabEnabled = sessionHDRLabEnabled
        next.hdrLabAIRouterEnabled = sessionHDRLabAIRouter
        next.hdrLabAIFinishingEnabled = sessionHDRLabAIFinishing
        next.hdrLabOpticalDeconv = sessionHDRLabOpticalDeconv
        next.hdrLabSupersample48To24 = sessionHDRLabSupersample48To24
        next.rawZeroArtificialSharpening = sessionRawZeroSharpen
        next.hdrLabEngine = sessionHDRLabEngine
        next.hdrToneMapper = sessionHDRToneMapper
        next.proRAWLocalToneMap = sessionProRAWLocalToneMap
        next.enableNightInPortrait = sessionNightInPortrait
        next.aiHDREnabled = sessionAIHDR
        next.nightToggle = sessionNightToggle
        next.torchEnabled = sessionTorchEnabled
        next.torchLevel = sessionTorchLevel
        next.frameCountPreference = sessionFrameCount
        next.exposureStrategy = sessionExposureStrategy
        next.autoMergeAfterCapture = sessionAutoMerge
        next.manualEVMode = sessionManualEVMode
        next.manualEVOffsets = sessionManualEVOffsets
        next.pinnedReferenceFrameIndex = sessionPinnedRefIndex
        next.mirrorFrontCamera = sessionMirrorFront
        next.applyViewfinderPresetToGallery = sessionApplyPresetToGallery
        next.photosExportMode = sessionPhotosExportMode
        next.liveViewfinderFX = sessionLiveFX
        next.skinSmoothingIntensity = sessionSkinSmoothing
        next.textureIntensity = sessionTexture
        next.grainIntensity = sessionGrain
        next.bokehIntensity = sessionBokehIntensity
        next.simulatedAperture = sessionSimulatedAperture
        next.bokehProfile = sessionBokehProfile
        next.enableGPSTagging = sessionEnableGPS
        next.showHistogram = sessionShowHistogram
        next.showHighlightZebras = sessionShowZebras
        next.showFocusPeaking = sessionShowFocusPeaking
        next.compositionGrid = sessionGrid
        next.showHorizonLevel = sessionShowLevel
        next.rotateIconsWithGravity = sessionRotateIcons
        next.selfTimerSeconds = sessionSelfTimerSeconds
        next.longExposureMode = sessionLongExposureMode
        next.exposurePriorityMode = sessionExposurePriority
        defaults = next
        CameraDiagnostics.shared.log(
            category: .cameraConfig,
            message: "Saved current session configuration as global defaults."
        )
    }

    public func resetCurrentSessionToDefaults() {
        syncSessionFromDefaults()
    }

    /// Pushes edited global defaults live into the active camera session (no app restart needed).
    public func syncSessionFromDefaults() {
        sessionMode = defaults.defaultMode
        sessionLens = defaults.defaultLens
        sessionResolution = defaults.resolution
        sessionRawFormat = defaults.rawFormat
        sessionFlash = defaults.flash
        sessionExposureEV = defaults.exposureCompensationEV
        sessionWhiteBalance = defaults.whiteBalanceKelvin
        sessionFrontAspectRatio = defaults.frontAspectRatio
        sessionHDRToggle = defaults.hdrToggle
        sessionHDREnhancedEnabled = defaults.hdrEnhancedEnabled
        sessionHDREnhancedMethod = defaults.hdrEnhancedMethod
        sessionHDRLabEnabled = defaults.hdrLabEnabled
        sessionHDRLabAIRouter = defaults.hdrLabAIRouterEnabled
        sessionHDRLabAIFinishing = defaults.hdrLabAIFinishingEnabled
        sessionHDRLabOpticalDeconv = defaults.hdrLabOpticalDeconv
        sessionHDRLabSupersample48To24 = defaults.hdrLabSupersample48To24
        sessionRawZeroSharpen = defaults.rawZeroArtificialSharpening
        sessionHDRLabEngine = defaults.hdrLabEngine
        sessionHDRToneMapper = defaults.hdrToneMapper
        sessionProRAWLocalToneMap = defaults.proRAWLocalToneMap
        sessionNightInPortrait = defaults.enableNightInPortrait
        sessionAIHDR = defaults.aiHDREnabled
        sessionNightToggle = defaults.nightToggle
        sessionTorchEnabled = defaults.torchEnabled
        sessionTorchLevel = defaults.torchLevel
        sessionFrameCount = defaults.frameCountPreference
        sessionExposureStrategy = defaults.exposureStrategy
        sessionAutoMerge = defaults.autoMergeAfterCapture
        sessionManualEVMode = defaults.manualEVMode
        sessionManualEVOffsets = defaults.manualEVOffsets
        sessionPinnedRefIndex = defaults.pinnedReferenceFrameIndex
        sessionMirrorFront = defaults.mirrorFrontCamera
        sessionApplyPresetToGallery = defaults.applyViewfinderPresetToGallery
        sessionPhotosExportMode = defaults.photosExportMode
        sessionLiveFX = defaults.liveViewfinderFX
        sessionSkinSmoothing = defaults.skinSmoothingIntensity
        sessionTexture = defaults.textureIntensity
        sessionGrain = defaults.grainIntensity
        sessionBokehIntensity = defaults.bokehIntensity
        sessionSimulatedAperture = defaults.simulatedAperture
        sessionBokehProfile = defaults.bokehProfile
        sessionEnableGPS = defaults.enableGPSTagging
        sessionShowHistogram = defaults.showHistogram
        sessionShowZebras = defaults.showHighlightZebras
        sessionShowFocusPeaking = defaults.showFocusPeaking
        sessionGrid = defaults.compositionGrid
        sessionShowLevel = defaults.showHorizonLevel
        sessionRotateIcons = defaults.rotateIconsWithGravity
        sessionSelfTimerSeconds = defaults.selfTimerSeconds
        sessionLongExposureMode = defaults.longExposureMode
        sessionExposurePriority = defaults.exposurePriorityMode
    }

    public func saveLastBokehSettings(from recipe: EditRecipe) {
        guard defaults.rememberLastBokehSettings else { return }
        defaults.lastUsedBokehRecipe = recipe
        defaults.bokehProfile = recipe.bokehProfile
        defaults.bokehIntensity = .manual(recipe.bokehIntensity)
        defaults.simulatedAperture = .manual(recipe.simulatedApertureFStop)
        sessionBokehProfile = recipe.bokehProfile
        sessionBokehIntensity = .manual(recipe.bokehIntensity)
        sessionSimulatedAperture = .manual(recipe.simulatedApertureFStop)
    }

    public func resetBokehToNaturalDefaults() {
        let d = CameraSettingsProfile.factoryDefault
        var next = defaults
        next.bokehProfile = d.bokehProfile
        next.bokehIntensity = d.bokehIntensity
        next.simulatedAperture = d.simulatedAperture
        next.depthStrength = d.depthStrength
        next.lastUsedBokehRecipe = nil
        defaults = next
        sessionBokehProfile = d.bokehProfile
        sessionBokehIntensity = d.bokehIntensity
        sessionSimulatedAperture = d.simulatedAperture
    }

    public func resetAllToFactoryDefaults() {
        defaults = .factoryDefault
        resetCurrentSessionToDefaults()
        CameraDiagnostics.shared.log(
            category: .cameraConfig,
            message: "Reset all FinalCam settings to factory defaults."
        )
    }

    /// Debounces slider drags and persists defaults JSON off `@MainActor` (FC-BUG-0148, 0155).
    private func scheduleSaveDefaults() {
        pendingSaveWorkItem?.cancel()
        let snapshot = defaults
        let url = fileURL
        let item = DispatchWorkItem { [weak self] in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                let data = try encoder.encode(snapshot)
                try data.write(to: url, options: [.atomic])
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    _ = self
                    CameraDiagnostics.shared.log(
                        category: .cameraConfig,
                        severity: .error,
                        message: "Failed to persist default settings: \(msg)"
                    )
                }
            }
        }
        pendingSaveWorkItem = item
        saveQueue.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    private static func load(from url: URL) -> CameraSettingsProfile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CameraSettingsProfile.self, from: data)
    }
}
