import AVFoundation
import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import UIKit
import Vision

/// Core AVFoundation camera capture engine (v4):
/// - **Capture-First, Merge-Later (Battery Saver)**: Saves burst frames to `vault/<id>/burst/` and unlocks
///   shutter immediately! Optionally auto-merges asynchronously or leaves `UNMERGED` for later merge.
/// - **No Auto-Preset**: Saves `EditRecipe.original()` by default so Gallery opens the untouched original.
/// - **Fixes ALL AVFoundation crashes**:
///   1. Bayer RAW / Process Zero enforces `.speed` prioritization, disables virtual fusion, locks zoom `1.0×`,
///      caps to 12MP, and routes to physical lenses (even when selected via Photo+RAW dropdown!).
///   2. ProRAW disables depth/mattes/fast-prioritization and snaps `24MP -> 48MP/12MP` cleanly.
///   3. Night Sight on virtual `builtInTripleCamera` (Portrait mode) uses **AE brackets** (never illegal manual brackets!).
/// - **Manual Per-Frame EV + Pinned Reference Frame + AI Auto EV** anchored directly to measured AE.
/// - **Mirrored Front Camera** baked cleanly into upright pixels (default ON, matching live preview).
/// - **Strict `reconfigure` guard** during `.capturing`/`.processing`.
/// - **Honest `PhotosExportMode` routing** and zero swallowed PhotoKit errors.
@MainActor
public final class CameraCaptureEngine: NSObject, ObservableObject {
    public enum CaptureState: Equatable {
        case idle
        case configuring
        case ready
        case capturing(progressText: String)
        case processing(stageText: String)
        case unauthorized
        case failed(String)
    }

    @Published public private(set) var state: CaptureState = .idle
    @Published public private(set) var capabilityMatrix: HardwareCapabilityMatrix?
    @Published public private(set) var activeDeviceIsVirtual: Bool = false
    @Published public private(set) var activeCaptureDevice: AVCaptureDevice?
    @Published public private(set) var activeDimensionLabel: String = "—"
    @Published public private(set) var activeResolutionPreset: ResolutionPreset = .mp12
    @Published public private(set) var activeSupportedMPs: [ResolutionPreset] = [.mp12, .mp24, .mp48]
    @Published public private(set) var zoomFactor: CGFloat = 1.0
    @Published public private(set) var activeRearZoomPreset: RearZoomPreset = .x1
    @Published public private(set) var isEightXUsingAIDepth: Bool = false
    @Published public private(set) var isZoomLockedToOneX: Bool = false
    @Published public private(set) var isHDREnhancedActive: Bool = false
    @Published public private(set) var activeSensorAspectRatio: Double = 3.0 / 4.0
    @Published public private(set) var liveISO: Float = 100
    @Published public private(set) var liveExposureSeconds: Double = 1.0 / 60.0
    @Published public private(set) var minSupportedISO: Float = 32
    @Published public private(set) var maxSupportedISO: Float = 6400
    @Published public private(set) var minSupportedExposureSeconds: Double = 1.0 / 12500.0
    @Published public private(set) var maxSupportedExposureSeconds: Double = 1.0
    @Published public private(set) var supportsCustomExposure: Bool = false
    @Published public private(set) var isManualExposureActive: Bool = false
    @Published public private(set) var manualShutterSeconds: Double = 1.0 / 30.0
    @Published public private(set) var manualISOValue: Float = 400
    @Published public private(set) var isManualFocusActive: Bool = false
    @Published public private(set) var manualFocusPosition: Float = 0.5
    @Published public private(set) var isBacklitDetected: Bool = false
    @Published public private(set) var isLowLightDetected: Bool = false
    @Published public private(set) var currentMotionClass: MotionClass = .handheldSteady
    @Published public private(set) var isThermalConstrained: Bool = false
    @Published public private(set) var aiHDRSummaryTag: String = ""
    @Published public private(set) var hasTorch: Bool = false
    @Published public private(set) var isTorchActive: Bool = false
    @Published public private(set) var lastCaptureBanner: String?
    @Published public private(set) var lastSavedAssetID: UUID?
    @Published public private(set) var focusIndicatorPoint: CGPoint?
    @Published public private(set) var liveFXOverlayImage: UIImage?

    nonisolated public let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.mindgrind.freshcam.session", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "com.mindgrind.freshcam.processing", qos: .userInitiated)
    nonisolated private let motionQueue = DispatchQueue(label: "com.mindgrind.freshcam.motion", qos: .utility)

    nonisolated(unsafe) private var videoInput: AVCaptureDeviceInput?
    nonisolated private let photoOutput = AVCapturePhotoOutput()
    nonisolated private let videoDataOutput = AVCaptureVideoDataOutput()
    nonisolated private let motionMeter = MotionMeter()
    nonisolated(unsafe) private var activeDevice: AVCaptureDevice?
    nonisolated(unsafe) private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    nonisolated(unsafe) private var activeMaxDimensions: CMVideoDimensions?
    nonisolated(unsafe) private var sessionAllowsHWDepth: Bool = false
    private var lastSessionRestartTime: CFTimeInterval = 0
    nonisolated private let liveFXLock = NSLock()
    nonisolated(unsafe) private var currentLiveFXParams = LiveFXParams()
    nonisolated(unsafe) private var lastFXRenderTime: CFTimeInterval = 0
    nonisolated private let fxCIContext = CIContext(options: [.useSoftwareRenderer: false])

    private var inFlightDelegates: [Int64: PhotoCaptureCoordinator] = [:]
    private var activeMultiPhase: MultiPhaseCaptureState?
    private var hudTimer: Timer?

    private let settings = SettingsManager.shared
    private let assetManager = PhotoAssetManager.shared
    private let diagnostics = CameraDiagnostics.shared
    private let hdrEngine = HDRMergeEngine()
    private let hybridHDREngine = HybridHDREngine()
    private let nightEngine = NightSightEngine()
    private let shalielieBridge = ShalielieBridge()

    private struct LiveFXParams: Sendable {
        var enabled: Bool = false
        var exposureEV: Float = 0.0
        var skinSmoothing: Float = 0.0
        var textureAdjust: Float = 0.0
        var grainIntensity: Float = 0.0
        var wbKelvin: Float? = nil
        var isFrontMirrored: Bool = false
        var previewHDRBalance: Bool = false
        var previewNightBoost: Bool = false
        var previewBlurIntensity: Float = 0.0
    }

    public override init() {
        super.init()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public var isCaptureBusy: Bool {
        if activeMultiPhase != nil { return true }
        if case .capturing = state { return true }
        if case .processing = state { return true }
        return false
    }

    public func start() {
        diagnostics.isLoggingEnabled = settings.defaults.enableDiagnosticsLogging
        Task { [weak self] in
            guard let self else { return }
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            let granted: Bool
            switch status {
            case .authorized:
                granted = true
            case .notDetermined:
                granted = await AVCaptureDevice.requestAccess(for: .video)
            default:
                granted = false
            }

            guard granted else {
                self.state = .unauthorized
                self.diagnostics.log(category: .cameraConfig, severity: .error, message: "Camera permission denied.")
                return
            }

            self.motionMeter.startGyro()
            NotificationCenter.default.removeObserver(self, name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(self.subjectAreaChanged(_:)), name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: AVCaptureSession.runtimeErrorNotification, object: self.session)
            NotificationCenter.default.addObserver(self, selector: #selector(self.sessionRuntimeError(_:)), name: AVCaptureSession.runtimeErrorNotification, object: self.session)
            NotificationCenter.default.removeObserver(self, name: AVCaptureSession.wasInterruptedNotification, object: self.session)
            NotificationCenter.default.addObserver(self, selector: #selector(self.sessionWasInterrupted(_:)), name: AVCaptureSession.wasInterruptedNotification, object: self.session)
            NotificationCenter.default.removeObserver(self, name: AVCaptureSession.interruptionEndedNotification, object: self.session)
            NotificationCenter.default.addObserver(self, selector: #selector(self.sessionInterruptionEnded(_:)), name: AVCaptureSession.interruptionEndedNotification, object: self.session)
            self.state = .configuring
            let matrix = await Task.detached(priority: .userInitiated) {
                CameraCapabilityDetector.detectAll()
            }.value
            self.capabilityMatrix = matrix
            self.diagnostics.recordCapabilityMatrix(matrix)

            self.syncLiveFXParams()
            self.reconfigure(mode: self.settings.sessionMode, lens: self.settings.sessionLens, resolution: self.settings.sessionResolution)

            self.hudTimer?.invalidate()
            self.hudTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let snap = self.motionMeter.currentSnapshot
                    self.isBacklitDetected = snap.scene.isBacklitPortrait
                    self.isLowLightDetected = snap.scene.isLowLight
                    self.currentMotionClass = snap.motion.classification
                    self.aiHDRSummaryTag = self.settings.sessionAIHDR ? snap.aiHDR.summaryTag : ""
                    let thermal = CameraDiagnostics.currentThermalLevel()
                    self.isThermalConstrained = (thermal == .serious || thermal == .critical)
                    if let dev = self.activeCaptureDevice {
                        self.liveISO = dev.iso
                        let d = CMTimeGetSeconds(dev.exposureDuration)
                        if d.isFinite && d > 0 { self.liveExposureSeconds = d }
                    }
                    self.syncLiveFXParams()
                }
            }
        }
    }

    public func stop() {
        hudTimer?.invalidate()
        hudTimer = nil
        motionMeter.stopGyro()
        NotificationCenter.default.removeObserver(self, name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVCaptureSession.runtimeErrorNotification, object: session)
        NotificationCenter.default.removeObserver(self, name: AVCaptureSession.wasInterruptedNotification, object: session)
        NotificationCenter.default.removeObserver(self, name: AVCaptureSession.interruptionEndedNotification, object: session)
        liveFXOverlayImage = nil
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    public func syncLiveFXParams() {
        let skinVal = settings.sessionSkinSmoothing.isAuto ? 0.0 : Float(settings.sessionSkinSmoothing.manualValue)
        let texVal = settings.sessionTexture.isAuto ? 0.0 : Float(settings.sessionTexture.manualValue)
        let grainVal = settings.sessionGrain.isAuto ? 0.0 : Float(settings.sessionGrain.manualValue)
        let mode = settings.sessionMode
        let nightOn = (mode == .nightSight) || (settings.sessionNightToggle == .on) || (settings.sessionNightToggle == .auto && isLowLightDetected)
        let hdrOn = !nightOn && ((mode == .hdrPlus) || (settings.sessionHDRToggle == .on) || (settings.sessionHDRToggle == .auto && isBacklitDetected))
        let blurVal: Float = (mode == .portrait)
            ? (settings.sessionBokehIntensity.isAuto ? 0.55 : Float(settings.sessionBokehIntensity.manualValue))
            : 0.0
        let hasFX = settings.sessionLiveFX && (skinVal > 0.02 || abs(texVal) > 0.03 || grainVal > 0.02 || nightOn || hdrOn || blurVal > 0.05)
        let nextParams = LiveFXParams(
            enabled: hasFX,
            exposureEV: Float(settings.sessionExposureEV),
            skinSmoothing: skinVal,
            textureAdjust: texVal,
            grainIntensity: grainVal,
            wbKelvin: settings.sessionWhiteBalance.isAuto ? nil : Float(settings.sessionWhiteBalance.manualValue),
            isFrontMirrored: settings.sessionLens.isFront && settings.sessionMirrorFront,
            previewHDRBalance: hdrOn,
            previewNightBoost: nightOn,
            previewBlurIntensity: blurVal
        )
        liveFXLock.lock()
        currentLiveFXParams = nextParams
        liveFXLock.unlock()
        if !hasFX && liveFXOverlayImage != nil {
            liveFXOverlayImage = nil
        }
    }

    /// Centralized topology resolver shared by `reconfigure` and `capturePhoto` (delegates to `FinalCamCore`).
    nonisolated public static func resolveEffectiveMode(
        mode: CaptureMode,
        rawPref: RawCaptureFormatPreference,
        hdrToggle: ComputationalToggle,
        nightToggle: ComputationalToggle,
        hdrEnhancedEnabled: Bool,
        hdrMethod: HDRMethod
    ) -> (effectiveMode: CaptureMode, hdrEnhancedActive: Bool) {
        CaptureMode.resolveEffectiveTopology(
            mode: mode,
            rawPref: rawPref,
            hdrToggle: hdrToggle,
            nightToggle: nightToggle,
            hdrEnhancedEnabled: hdrEnhancedEnabled,
            hdrMethod: hdrMethod
        )
    }

    public func selectRearZoomPreset(_ preset: RearZoomPreset) {
        guard !isCaptureBusy else {
            lastCaptureBanner = "Wait for current capture to finish before switching."
            return
        }
        let resolved = Self.resolveEffectiveMode(
            mode: settings.sessionMode,
            rawPref: settings.sessionRawFormat,
            hdrToggle: settings.sessionHDRToggle,
            nightToggle: settings.sessionNightToggle,
            hdrEnhancedEnabled: settings.sessionHDREnhancedEnabled,
            hdrMethod: settings.sessionHDRMethod
        )
        let locked = (resolved.effectiveMode == .bayerRAW || resolved.effectiveMode == .processZero || (resolved.hdrEnhancedActive && settings.sessionHDRMethod == .bayerHDRPlus))
        if preset == .x8 && locked {
            lastCaptureBanner = "8× unavailable in Bayer RAW / Process Zero (locked to 1×)."
            return
        }
        activeRearZoomPreset = preset
        settings.sessionLens = preset.backingLens
        reconfigure(mode: settings.sessionMode, lens: preset.backingLens, resolution: settings.sessionResolution, zoomPreset: preset)
    }

    public func reconfigure(mode: CaptureMode, lens: CameraLens, resolution: ResolutionPreset, zoomPreset: RearZoomPreset? = nil) {
        guard !isCaptureBusy else {
            lastCaptureBanner = "Wait for current capture to finish before switching."
            return
        }
        let requestedPreset: RearZoomPreset? = {
            if lens.isFront { return nil }
            if let zp = zoomPreset { return zp }
            switch lens {
            case .ultraWide: return .x05
            case .main: return .x1
            case .telephoto: return activeRearZoomPreset == .x8 ? .x8 : .x4
            case .front: return nil
            }
        }()
        let rawPref = settings.sessionRawFormat
        let aspectPref = settings.sessionFrontAspectRatio
        let evPref = Float(settings.sessionExposureEV)
        let wbPref = settings.sessionWhiteBalance
        let mirrorFront = settings.sessionMirrorFront
        let hdrToggle = settings.sessionHDRToggle
        let nightToggle = settings.sessionNightToggle
        let hdrEnhancedOn = settings.sessionHDREnhancedEnabled
        let hdrMethod = settings.sessionHDRMethod
        let resolved = Self.resolveEffectiveMode(
            mode: mode,
            rawPref: rawPref,
            hdrToggle: hdrToggle,
            nightToggle: nightToggle,
            hdrEnhancedEnabled: hdrEnhancedOn,
            hdrMethod: hdrMethod
        )
        let effectiveMode = resolved.effectiveMode
        let enhancedActive = resolved.hdrEnhancedActive
        let lockZoom1x = (effectiveMode == .bayerRAW || effectiveMode == .processZero || (enhancedActive && hdrMethod == .bayerHDRPlus))
        let wantEightX = (requestedPreset == .x8) && !lens.isFront && !lockZoom1x

        diagnostics.isLoggingEnabled = settings.defaults.enableDiagnosticsLogging
        state = .configuring
        isZoomLockedToOneX = lockZoom1x
        isHDREnhancedActive = enhancedActive
        if let rp = requestedPreset {
            activeRearZoomPreset = (wantEightX ? .x8 : (rp == .x8 ? .x4 : rp))
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let targetDevice = self.resolveDevice(for: effectiveMode, lens: lens)
            guard let device = targetDevice else {
                Task { @MainActor [weak self] in
                    self?.state = .failed("Camera \(lens.displayLabel) unavailable on this device.")
                }
                return
            }

            self.session.beginConfiguration()
            // Unconditionally clear stale photoOutput flags BEFORE removing/swapping videoInput
            // so switching off Portrait/ProRAW onto an unsupported lens never leaves stale `= true` flags!
            if self.photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                self.photoOutput.isPortraitEffectsMatteDeliveryEnabled = false
            }
            if self.photoOutput.isDepthDataDeliveryEnabled {
                self.photoOutput.isDepthDataDeliveryEnabled = false
            }
            if !self.photoOutput.enabledSemanticSegmentationMatteTypes.isEmpty {
                self.photoOutput.enabledSemanticSegmentationMatteTypes = []
            }
            if self.photoOutput.isAppleProRAWEnabled {
                self.photoOutput.isAppleProRAWEnabled = false
            }
            self.sessionAllowsHWDepth = false

            // Use `.inputPriority` on physical Pro/HDR/Night/RAW/Zero modes so iOS never downgrades
            // our chosen format's `maxISO` (e.g. 20,000+) or `maxExposureDuration` (e.g. 1/15s–1s)!
            // Keep `.photo` on Photo/Portrait so Apple's native virtual depth & AE pipeline runs identically.
            if effectiveMode == .photo || effectiveMode == .portrait {
                self.session.sessionPreset = .photo
            } else {
                self.session.sessionPreset = .inputPriority
            }

            if let existing = self.videoInput {
                self.session.removeInput(existing)
                self.videoInput = nil
            }

            guard let newInput = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(newInput) else {
                self.session.commitConfiguration()
                Task { @MainActor [weak self] in
                    self?.state = .failed("Could not attach input for \(lens.displayLabel).")
                }
                return
            }
            self.session.addInput(newInput)
            self.videoInput = newInput
            self.activeDevice = device
            self.rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)

            let preferHighISO12 = (effectiveMode == .pro || effectiveMode == .nightSight) && (resolution == .mp12 || resolution == .auto)
            let needsDepth = effectiveMode == .portrait
            let bestFmt = (needsDepth ? CameraCapabilityDetector.bestDepthFormat(for: device) : nil)
                ?? CameraCapabilityDetector.bestPhotoFormat(for: device, preferHighISO12MP: preferHighISO12)
            do {
                try device.lockForConfiguration()
                device.activeFormat = bestFmt
                if needsDepth, let d = CameraCapabilityDetector.bestDepthDataFormat(for: bestFmt) {
                    device.activeDepthDataFormat = d
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                // Setting `device.activeFormat` implicitly uses `.inputPriority`, so relax max frame duration
                // on ALL modes (including Photo & Portrait) so Auto AE can drop to 1/15s–1/10s in low light!
                if let slowestRange = bestFmt.videoSupportedFrameRateRanges.min(by: { $0.minFrameRate < $1.minFrameRate }) {
                    let targetMaxDur = min(slowestRange.maxFrameDuration, CMTime(value: 1, timescale: 10))
                    if CMTimeCompare(targetMaxDur, slowestRange.minFrameDuration) >= 0 {
                        device.activeVideoMaxFrameDuration = targetMaxDur
                    }
                }
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = true
                }
                if lockZoom1x {
                    device.videoZoomFactor = max(device.minAvailableVideoZoomFactor, 1.0)
                }
                let clampedEV = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, evPref))
                device.setExposureTargetBias(clampedEV, completionHandler: nil)
                self.applyWhiteBalanceLocked(device: device, setting: wbPref)
                device.unlockForConfiguration()
            } catch {}

            if !self.session.outputs.contains(self.photoOutput), self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
            }

            if !self.session.outputs.contains(self.videoDataOutput) {
                self.videoDataOutput.alwaysDiscardsLateVideoFrames = true
                self.videoDataOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
                self.videoDataOutput.setSampleBufferDelegate(self, queue: self.motionQueue)
                if self.session.canAddOutput(self.videoDataOutput) {
                    self.session.addOutput(self.videoDataOutput)
                }
            }

            if let vConn = self.videoDataOutput.connection(with: .video) {
                let angle = self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
                if vConn.isVideoRotationAngleSupported(angle) {
                    vConn.videoRotationAngle = angle
                }
                if vConn.isVideoMirroringSupported {
                    vConn.isVideoMirrored = lens.isFront && mirrorFront
                }
            }

            // ProRAW reconfigure order: clear mutually-exclusive responsive/fast flags FIRST,
            // set maxPhotoDimensions SECOND, and ONLY THEN query isAppleProRAWSupported & enable ProRAW!
            let wantProRAWRequest = (effectiveMode == .proRAW)
            self.photoOutput.maxPhotoQualityPrioritization = .quality
            if self.photoOutput.isResponsiveCaptureSupported {
                self.photoOutput.isResponsiveCaptureEnabled = !wantProRAWRequest
            }
            if self.photoOutput.isFastCapturePrioritizationSupported {
                self.photoOutput.isFastCapturePrioritizationEnabled = (!wantProRAWRequest && effectiveMode == .photo)
            }

            let supportedCM = bestFmt.supportedMaxPhotoDimensions
            let supportedPD = supportedCM.map { PhotoDimension(width: Int($0.width), height: Int($0.height)) }
            let effectiveResPreset: ResolutionPreset = enhancedActive
                ? .mp12
                : ((wantProRAWRequest && resolution == .mp24)
                    ? (supportedPD.contains(where: { $0.megapixels >= 40.0 }) ? .mp48 : .mp12)
                    : resolution)
            let requireBayerCap = lockZoom1x || enhancedActive || ((effectiveMode == .hdrPlus || effectiveMode == .nightSight) && (resolution == .auto || resolution == .mp12))
            let chosenPD = HardwareCapabilityMatrix.resolveDimension(
                preset: effectiveResPreset,
                supported: supportedPD,
                requireBayerSafeCap: requireBayerCap
            )
            let chosenCM: CMVideoDimensions? = chosenPD.flatMap { pd in
                supportedCM.first { Int($0.width) == pd.width && Int($0.height) == pd.height }
            } ?? supportedCM.first

            if let cm = chosenCM {
                self.photoOutput.maxPhotoDimensions = cm
                self.activeMaxDimensions = cm
            }

            let wantProRAW = wantProRAWRequest && self.photoOutput.isAppleProRAWSupported
            if wantProRAW {
                self.photoOutput.isAppleProRAWEnabled = true
            }
            // Compute planned zoom factor BEFORE enabling depth delivery so we never violate
            // Apple's `supportedVideoZoomRangesForDepthDataDelivery` (prevents 8× 200mm exceptions!).
            let plannedTargetZoom: CGFloat = {
                if lockZoom1x { return max(device.minAvailableVideoZoomFactor, 1.0) }
                if device.isVirtualDevice && !lens.isFront {
                    let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
                    let teleSwitch = switches.count >= 2 ? switches[1] : (switches.last ?? 4.0)
                    let rawTarget: CGFloat
                    switch lens {
                    case .ultraWide: rawTarget = device.minAvailableVideoZoomFactor
                    case .main: rawTarget = switches.first ?? 2.0
                    case .telephoto: rawTarget = wantEightX ? (teleSwitch * 2.0) : teleSwitch
                    case .front: rawTarget = 1.0
                    }
                    return max(device.minAvailableVideoZoomFactor, min(device.maxAvailableVideoZoomFactor, rawTarget))
                }
                if wantEightX && !device.isVirtualDevice && lens == .telephoto {
                    return max(device.minAvailableVideoZoomFactor, min(device.maxAvailableVideoZoomFactor, 2.0))
                }
                return device.videoZoomFactor
            }()
            let depthZoomSupported: Bool = {
                if #available(iOS 17.2, *) {
                    let ranges = bestFmt.supportedVideoZoomRangesForDepthDataDelivery.map {
                        (min: Double($0.lowerBound), max: Double($0.upperBound))
                    }
                    if ranges.isEmpty { return true }
                    return RearZoomPreset.isZoomFactor(Double(plannedTargetZoom), withinDepthRanges: ranges)
                }
                return true
            }()
            let wantDepth = !wantProRAW && !lockZoom1x && (effectiveMode == .portrait || effectiveMode == .photo || effectiveMode == .pro || effectiveMode == .hdrPlus || effectiveMode == .nightSight)
            self.sessionAllowsHWDepth = wantDepth && self.photoOutput.isDepthDataDeliverySupported
            let enableHWDepth = self.sessionAllowsHWDepth && depthZoomSupported
            let eightXFallbackAI = wantEightX && !enableHWDepth
            let actualResPreset: ResolutionPreset = {
                guard let pd = chosenPD else { return .mp12 }
                let mp = pd.megapixels
                if mp >= 40.0 { return .mp48 }
                if mp >= 20.0 { return .mp24 }
                return .mp12
            }()
            let mpOptions: [ResolutionPreset] = {
                if enhancedActive || lockZoom1x {
                    return [.mp12]
                }
                if wantProRAW {
                    var list: [ResolutionPreset] = [.mp12]
                    if supportedPD.contains(where: { $0.megapixels >= 40.0 }) { list.append(.mp48) }
                    return list
                }
                var list: [ResolutionPreset] = [.mp12]
                if supportedPD.contains(where: { $0.megapixels >= 20.0 }) { list.append(.mp24) }
                if supportedPD.contains(where: { $0.megapixels >= 40.0 }) { list.append(.mp48) }
                return list
            }()

            if enableHWDepth {
                self.photoOutput.isDepthDataDeliveryEnabled = true
                if self.photoOutput.isPortraitEffectsMatteDeliverySupported {
                    self.photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
                }
                self.photoOutput.enabledSemanticSegmentationMatteTypes = self.photoOutput.availableSemanticSegmentationMatteTypes
            }

            self.session.commitConfiguration()

            if (device.isVirtualDevice && !lens.isFront) || (wantEightX && !device.isVirtualDevice && lens == .telephoto) || (!wantEightX && !device.isVirtualDevice && lens == .telephoto && device.videoZoomFactor > 1.05) {
                let targetZoom = (wantEightX || (device.isVirtualDevice && !lens.isFront)) ? plannedTargetZoom : 1.0
                let clampedZoom = max(device.minAvailableVideoZoomFactor, min(device.maxAvailableVideoZoomFactor, targetZoom))
                do {
                    try device.lockForConfiguration()
                    device.videoZoomFactor = clampedZoom
                    device.unlockForConfiguration()
                } catch {}
            }

            if needsDepth, #available(iOS 17.2, *) {
                let rangesDesc = "\(bestFmt.supportedVideoZoomRangesForDepthDataDelivery)"
                let zoomVal = device.videoZoomFactor
                print("Depth zoom ranges: \(rangesDesc), zoom: \(zoomVal)")
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(
                        category: .cameraConfig,
                        message: "Depth zoom ranges (\(lens.displayLabel))",
                        details: ["ranges": rangesDesc, "zoom": String(format: "%.2f", zoomVal)]
                    )
                }
            }

            self.applyDynamicAspectRatioInternal(device: device, choice: aspectPref)

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let isVirtual = device.isVirtualDevice
            let dimText = chosenPD?.formatted ?? "Auto"
            let currentZoom = device.videoZoomFactor
            let fmtMinISO = bestFmt.minISO
            let fmtMaxISO = bestFmt.maxISO
            let fmtMinDur = max(1e-6, CMTimeGetSeconds(bestFmt.minExposureDuration))
            let fmtMaxDur = max(fmtMinDur, CMTimeGetSeconds(bestFmt.maxExposureDuration))
            let customOK = !device.isVirtualDevice && device.isExposureModeSupported(.custom)
            let deviceHasTorch = device.hasTorch && !lens.isFront
            let curISO = device.iso
            let curDur = max(fmtMinDur, CMTimeGetSeconds(device.exposureDuration))
            let sensorRatio: Double = {
                if let pd = chosenPD, pd.width > 0, pd.height > 0 {
                    return Double(min(pd.width, pd.height)) / Double(max(pd.width, pd.height))
                }
                return 3.0 / 4.0
            }()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeDeviceIsVirtual = isVirtual
                self.activeCaptureDevice = device
                self.activeDimensionLabel = dimText
                self.activeResolutionPreset = actualResPreset
                self.activeSupportedMPs = mpOptions
                self.activeSensorAspectRatio = sensorRatio
                self.zoomFactor = currentZoom
                self.isEightXUsingAIDepth = eightXFallbackAI
                self.minSupportedISO = fmtMinISO
                self.maxSupportedISO = fmtMaxISO
                self.minSupportedExposureSeconds = fmtMinDur
                self.maxSupportedExposureSeconds = fmtMaxDur
                self.supportsCustomExposure = customOK
                self.hasTorch = deviceHasTorch
                self.isTorchActive = false
                self.liveISO = curISO
                self.liveExposureSeconds = curDur
                if effectiveMode == .pro {
                    if self.isManualExposureActive && customOK {
                        self.setManualExposure(durationSeconds: self.manualShutterSeconds, iso: self.manualISOValue)
                    } else if !customOK {
                        self.isManualExposureActive = false
                    }
                    if self.isManualFocusActive {
                        self.setManualFocus(lensPosition: self.manualFocusPosition)
                    }
                } else {
                    self.isManualExposureActive = false
                    self.isManualFocusActive = false
                }
                if !self.isManualExposureActive {
                    self.manualISOValue = min(fmtMaxISO, max(fmtMinISO, curISO))
                    self.manualShutterSeconds = min(fmtMaxDur, max(fmtMinDur, curDur))
                }
                self.state = .ready
                self.diagnostics.log(
                    category: .cameraSwitch,
                    message: "Configured \(effectiveMode.displayName) on \(lens.displayLabel) (\(device.localizedName)).",
                    details: [
                        "virtual": "\(isVirtual)",
                        "maxDimensions": dimText,
                        "isoRange": "\(Int(fmtMinISO))-\(Int(fmtMaxISO))",
                        "shutterMaxS": String(format: "%.3f", fmtMaxDur),
                        "customExposure": "\(customOK)",
                        "proRAWEnabled": "\(self.photoOutput.isAppleProRAWEnabled)",
                        "proRAWSupported": "\(self.photoOutput.isAppleProRAWSupported)",
                        "rawFmtCount": "\(self.photoOutput.availableRawPhotoPixelFormatTypes.count)",
                        "zoomLocked1x": "\(lockZoom1x)",
                        "depthEnabled": "\(self.photoOutput.isDepthDataDeliveryEnabled)",
                        "maxBracket": "\(self.photoOutput.maxBracketedCapturePhotoCount)"
                    ]
                )
            }
        }
    }

    public func setZoom(_ factor: CGFloat) {
        if isZoomLockedToOneX {
            lastCaptureBanner = "Zoom locked at 1× for Bayer RAW / Process Zero."
            return
        }
        let allowDepthReenable = !isCaptureBusy
        sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            let clamped = max(device.minAvailableVideoZoomFactor, min(device.maxAvailableVideoZoomFactor, factor))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                // Keep rear zoom preset & 8× AI Depth badge synced with pinch-to-zoom!
                let eqPreset: RearZoomPreset? = {
                    guard device.position == .back else { return nil }
                    if device.isVirtualDevice {
                        let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
                        let mainSwitch = switches.first ?? 2.0
                        let teleSwitch = switches.count >= 2 ? switches[1] : (switches.last ?? 4.0)
                        if clamped >= teleSwitch * 1.85 { return .x8 }
                        if clamped >= teleSwitch * 0.85 { return .x4 }
                        if clamped >= mainSwitch * 0.85 { return .x1 }
                        return .x05
                    }
                    if device.deviceType == .builtInTelephotoCamera { return clamped >= 1.85 ? .x8 : .x4 }
                    if device.deviceType == .builtInUltraWideCamera { return .x05 }
                    return .x1
                }()
                let withinDepthNow: Bool = {
                    if #available(iOS 17.2, *) {
                        let ranges = device.activeFormat.supportedVideoZoomRangesForDepthDataDelivery.map {
                            (min: Double($0.lowerBound), max: Double($0.upperBound))
                        }
                        if ranges.isEmpty { return true }
                        return RearZoomPreset.isZoomFactor(Double(clamped), withinDepthRanges: ranges)
                    }
                    return true
                }()
                let eightXAIDepth = (eqPreset == .x8) && !withinDepthNow
                // Re-enable hardware depth/mattes automatically when pinching back from 8× into a depth-supported zoom range (never mid-capture!).
                if allowDepthReenable && self.sessionAllowsHWDepth && withinDepthNow && !self.photoOutput.isDepthDataDeliveryEnabled && self.photoOutput.isDepthDataDeliverySupported {
                    self.session.beginConfiguration()
                    self.photoOutput.isDepthDataDeliveryEnabled = true
                    if self.photoOutput.isPortraitEffectsMatteDeliverySupported {
                        self.photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
                    }
                    self.photoOutput.enabledSemanticSegmentationMatteTypes = self.photoOutput.availableSemanticSegmentationMatteTypes
                    self.session.commitConfiguration()
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.zoomFactor = clamped
                    if let p = eqPreset { self.activeRearZoomPreset = p }
                    self.isEightXUsingAIDepth = eightXAIDepth
                }
            } catch {}
        }
    }

    public func setTorch(enabled: Bool, level: Float) {
        let clampedLevel = min(max(level, 0.01), 1.0)
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice, device.hasTorch, device.isTorchAvailable else {
                Task { @MainActor [weak self] in
                    self?.isTorchActive = false
                    if enabled {
                        self?.lastCaptureBanner = "Continuous torch unavailable on this camera (rear LED only)."
                    }
                }
                return
            }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if enabled {
                    let safeMax = min(clampedLevel, AVCaptureDevice.maxAvailableTorchLevel)
                    try device.setTorchModeOn(level: max(0.01, safeMax))
                } else {
                    device.torchMode = .off
                }
                Task { @MainActor [weak self] in
                    self?.isTorchActive = enabled
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.isTorchActive = false
                    self?.lastCaptureBanner = "Torch error: \(error.localizedDescription)"
                }
            }
        }
    }

    public func setExposureBias(_ ev: Float) {
        syncLiveFXParams()
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            let clamped = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, ev))
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(clamped, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}
        }
    }

    /// Switches back to native iPhone Camera continuous Auto Exposure (exact same AE behavior as native Camera).
    public func setAutoExposure() {
        isManualExposureActive = false
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    /// Sets real manual Shutter Speed & ISO strictly bounded to the active format's hardware range
    /// (supports full `format.maxISO` — e.g. ISO 20,000+ if exposed by hardware — and `format.maxExposureDuration`).
    public func setManualExposure(durationSeconds: Double, iso: Float) {
        guard supportsCustomExposure else {
            lastCaptureBanner = "Switch to Pro mode (physical lens) for manual Shutter & ISO."
            return
        }
        let clampedDur = min(max(durationSeconds, minSupportedExposureSeconds), maxSupportedExposureSeconds)
        let clampedISO = min(max(iso, minSupportedISO), maxSupportedISO)
        isManualExposureActive = true
        manualShutterSeconds = clampedDur
        manualISOValue = clampedISO
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice, !device.isVirtualDevice, device.isExposureModeSupported(.custom) else { return }
            let fmt = device.activeFormat
            let dur = min(max(clampedDur, CMTimeGetSeconds(fmt.minExposureDuration)), CMTimeGetSeconds(fmt.maxExposureDuration))
            guard dur.isFinite, dur > 0 else { return }
            let hwISO = min(max(clampedISO, fmt.minISO), fmt.maxISO)
            let rawCM = CMTimeMakeWithSeconds(dur, preferredTimescale: 1_000_000_000)
            let cmDur = CMTimeMaximum(fmt.minExposureDuration, CMTimeMinimum(fmt.maxExposureDuration, rawCM))
            do {
                try device.lockForConfiguration()
                device.setExposureModeCustom(duration: cmDur, iso: hwISO, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}
        }
    }

    public func setAutoFocus() {
        isManualFocusActive = false
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    public func setManualFocus(lensPosition: Float) {
        let clamped = min(1.0, max(0.0, lensPosition))
        isManualFocusActive = true
        manualFocusPosition = clamped
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice, device.isFocusModeSupported(.locked) else { return }
            do {
                try device.lockForConfiguration()
                device.setFocusModeLocked(lensPosition: clamped, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}
        }
    }

    public func setWhiteBalance(_ wb: AutoOrManual<Double>) {
        syncLiveFXParams()
        sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                self.applyWhiteBalanceLocked(device: device, setting: wb)
                device.unlockForConfiguration()
            } catch {}
        }
    }

    nonisolated private func applyWhiteBalanceLocked(device: AVCaptureDevice, setting: AutoOrManual<Double>) {
        if setting.isAuto {
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        } else if device.isWhiteBalanceModeSupported(.locked) {
            let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                temperature: Float(min(9000, max(2500, setting.manualValue))),
                tint: 0.0
            )
            var gains = device.deviceWhiteBalanceGains(for: tempTint)
            let mx = device.maxWhiteBalanceGain
            gains.redGain = min(mx, max(1.0, gains.redGain))
            gains.greenGain = min(mx, max(1.0, gains.greenGain))
            gains.blueGain = min(mx, max(1.0, gains.blueGain))
            device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        }
    }

    public func setLiveMirrorFront(_ enabled: Bool) {
        syncLiveFXParams()
        sessionQueue.async { [weak self] in
            guard let self, let vConn = self.videoDataOutput.connection(with: .video), vConn.isVideoMirroringSupported else { return }
            let isFront = (self.activeDevice?.position == .front)
            vConn.isVideoMirrored = isFront && enabled
        }
    }

    public func focus(at devicePoint: CGPoint, uiPoint: CGPoint) {
        focusIndicatorPoint = uiPoint
        let manualFocus = isManualFocusActive
        let manualExposure = isManualExposureActive
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                if !manualFocus, device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .autoFocus
                }
                if !manualExposure, device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {}
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self?.focusIndicatorPoint = nil
        }
    }

    @objc nonisolated private func subjectAreaChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let manualFocus = self.isManualFocusActive
            let manualExposure = self.isManualExposureActive
            self.sessionQueue.async { [weak self] in
                guard let device = self?.activeDevice else { return }
                do {
                    try device.lockForConfiguration()
                    let center = CGPoint(x: 0.5, y: 0.5)
                    if !manualFocus, device.isFocusModeSupported(.continuousAutoFocus) {
                        if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = center }
                        device.focusMode = .continuousAutoFocus
                    }
                    if !manualExposure, device.isExposureModeSupported(.continuousAutoExposure) {
                        if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = center }
                        device.exposureMode = .continuousAutoExposure
                    }
                    device.unlockForConfiguration()
                } catch {}
            }
        }
    }

    @objc nonisolated private func sessionRuntimeError(_ notification: Notification) {
        let nsErr = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
        let msg = nsErr?.localizedDescription ?? "Unknown capture session error"
        let isMediaReset = (nsErr?.code == AVError.Code.mediaServicesWereReset.rawValue)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.diagnostics.log(category: .captureError, severity: .error, message: "AVCaptureSession runtime error: \(msg)")
            if self.activeMultiPhase != nil || !self.inFlightDelegates.isEmpty {
                self.activeMultiPhase = nil
                self.inFlightDelegates.removeAll()
                self.lastCaptureBanner = "Camera interrupted — recovered (\(msg))"
            }
            if case .capturing = self.state { self.state = .ready }
            if case .processing = self.state { self.state = .ready }
            let now = CFAbsoluteTimeGetCurrent()
            if isMediaReset || now - self.lastSessionRestartTime >= 5.0 {
                self.lastSessionRestartTime = now
                self.sessionQueue.async { [weak self] in
                    guard let self, !self.session.isRunning else { return }
                    self.session.startRunning()
                }
            }
        }
    }

    @objc nonisolated private func sessionWasInterrupted(_ notification: Notification) {
        let rawReason = (notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue ?? -1
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.diagnostics.log(category: .cameraConfig, severity: .warning, message: "AVCaptureSession interrupted (reason=\(rawReason)).")
            if case .capturing = self.state {
                self.activeMultiPhase = nil
                self.inFlightDelegates.removeAll()
                self.state = .ready
                self.lastCaptureBanner = "Capture interrupted by iOS."
            }
        }
    }

    @objc nonisolated private func sessionInterruptionEnded(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.diagnostics.log(category: .cameraConfig, message: "AVCaptureSession interruption ended.")
            self.sessionQueue.async { [weak self] in
                guard let self, !self.session.isRunning else { return }
                self.session.startRunning()
            }
        }
    }

    public func applyAspectRatio(_ choice: FrontAspectRatioChoice) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            self.applyDynamicAspectRatioInternal(device: device, choice: choice)
        }
    }

    nonisolated private func applyDynamicAspectRatioInternal(device: AVCaptureDevice, choice: FrontAspectRatioChoice) {
        guard #available(iOS 26.0, *) else { return }
        let supported = device.activeFormat.supportedDynamicAspectRatios
        guard !supported.isEmpty else { return }
        let target: AVCaptureDevice.AspectRatio?
        switch choice {
        case .ratio1x1: target = .ratio1x1
        case .ratio3x4: target = .ratio3x4
        case .ratio4x3: target = .ratio4x3
        case .ratio9x16: target = .ratio9x16
        case .ratio16x9: target = .ratio16x9
        case .auto: target = supported.first
        }
        guard let chosen = target, supported.contains(chosen) else { return }
        do {
            try device.lockForConfiguration()
            device.setDynamicAspectRatio(chosen) { [weak self] _, error in
                if let error {
                    Task { @MainActor [weak self] in
                        self?.diagnostics.log(
                            category: .cameraConfig,
                            severity: .warning,
                            message: "Dynamic aspect ratio update failed: \(error.localizedDescription)"
                        )
                    }
                }
            }
            device.unlockForConfiguration()
        } catch {}
    }

    public func capturePhoto() {
        guard case .ready = state else { return }
        let mode = settings.sessionMode
        let lens = settings.sessionLens
        let flashPref = settings.sessionFlash
        let rawPref = settings.sessionRawFormat
        let resChoice = settings.sessionResolution
        let hdrToggle = settings.sessionHDRToggle
        let hdrEnhancedOn = settings.sessionHDREnhancedEnabled
        let selectedHDRMethod = settings.sessionHDRMethod
        let aiHDREnabled = settings.sessionAIHDR
        let nightToggle = settings.sessionNightToggle
        let framePref = settings.sessionFrameCount
        let strategyPref = settings.sessionExposureStrategy
        let autoMerge = settings.sessionAutoMerge
        let manualEVMode = settings.sessionManualEVMode
        let manualEVs = settings.sessionManualEVOffsets
        let pinnedRefIdx = settings.sessionPinnedRefIndex >= 0 ? settings.sessionPinnedRefIndex : nil
        let mirrorFront = settings.sessionMirrorFront
        let applyPreset = settings.sessionApplyPresetToGallery
        let aspectPref = settings.sessionFrontAspectRatio
        let exportMode = settings.sessionPhotosExportMode
        let sessionSkin = settings.sessionSkinSmoothing
        let sessionTex = settings.sessionTexture
        let sessionGrain = settings.sessionGrain
        let sessionBokehInt = settings.sessionBokehIntensity
        let sessionAperture = settings.sessionSimulatedAperture
        let sessionProfile = settings.sessionBokehProfile
        let defaults = settings.defaults
        let motionSnap = motionMeter.currentSnapshot
        let thermal = CameraDiagnostics.currentThermalLevel()
        let lensCap = capabilityMatrix?.physicalCapabilities[lens]

        let resolvedMode = Self.resolveEffectiveMode(
            mode: mode,
            rawPref: rawPref,
            hdrToggle: hdrToggle,
            nightToggle: nightToggle,
            hdrEnhancedEnabled: hdrEnhancedOn,
            hdrMethod: selectedHDRMethod
        )
        let effectiveMode = resolvedMode.effectiveMode
        let enhancedActive = resolvedMode.hdrEnhancedActive

        let wantsNight: Bool = {
            if effectiveMode == .processZero || enhancedActive || (effectiveMode == .pro && isManualExposureActive) { return false }
            if effectiveMode == .nightSight { return true }
            switch nightToggle {
            case .on: return true
            case .off: return false
            case .auto: return motionSnap.scene.isLowLight
            }
        }()
        let wantsClassicHDREnhanced = CaptureMode.wantsClassicHDREnhanced(
            mode: mode,
            rawPref: rawPref,
            hdrEnhancedEnabled: hdrEnhancedOn,
            hdrMethod: selectedHDRMethod
        )
        let wantsHDR: Bool = {
            if effectiveMode == .processZero || wantsNight || (effectiveMode == .pro && isManualExposureActive) { return false }
            if enhancedActive || wantsClassicHDREnhanced || effectiveMode == .hdrPlus { return true }
            switch hdrToggle {
            case .on: return true
            case .off: return false
            case .auto:
                return motionSnap.scene.isBacklitPortrait
                    || motionSnap.scene.dynamicRangeStops > 4.2
                    || motionSnap.scene.clippedHighlightFraction > 0.02
            }
        }()
        let isEightXCapture = !lens.isFront && activeRearZoomPreset == .x8
        let captureIsManual = isManualExposureActive && supportsCustomExposure

        // Resolve adaptive **HDR Enhanced #1 Max HDR** method dynamically using live motion + scene DR + lens.
        let resolvedHDRMethod: HDRMethod? = {
            guard enhancedActive else { return nil }
            if selectedHDRMethod != .maxHybrid { return selectedHDRMethod }
            let isMoving = (motionSnap.motion.classification == .movingSubject || motionSnap.motion.classification == .fastAction)
            let hasClippedHighlights = motionSnap.scene.clippedHighlightFraction > 0.02 || motionSnap.aiHDR.backgroundClippedFraction > 0.04
            if lens.isFront {
                return (!isMoving && (motionSnap.scene.isBacklitPortrait || hasClippedHighlights)) ? .dualRAWRescue : .proRAWFusion
            }
            if isMoving { return .proRAWFusion }
            if motionSnap.scene.isLowLight && !hasClippedHighlights { return .proRAWFusion }
            return .dualRAWRescue
        }()

        state = .capturing(progressText: enhancedActive ? "HDR-E (\(resolvedHDRMethod?.shortLabel ?? "MAX"))…" : (wantsNight ? "Night Sight capturing…" : (wantsHDR ? "HDR+ capturing…" : "Capturing \(effectiveMode.displayName)…")))

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = self.activeDevice else {
                Task { @MainActor [weak self] in
                    self?.state = .ready
                    self?.lastCaptureBanner = "Camera unavailable; try switching lens."
                }
                return
            }

                // Force zoom 1.0 only on physical lenses when Bayer RAW / Process Zero captures raw sensor data.
                if (effectiveMode == .bayerRAW || effectiveMode == .processZero) && !device.isVirtualDevice {
                    do {
                        try device.lockForConfiguration()
                        device.videoZoomFactor = max(device.minAvailableVideoZoomFactor, 1.0)
                        device.unlockForConfiguration()
                    } catch {}
                }

            if let pConn = self.photoOutput.connection(with: .video) {
                let angle = self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
                if pConn.isVideoRotationAngleSupported(angle) {
                    pConn.videoRotationAngle = angle
                }
                // Match live mirrored front selfie preview!
                if pConn.isVideoMirroringSupported {
                    pConn.isVideoMirrored = lens.isFront && mirrorFront
                }
            }

            let startTime = CFAbsoluteTimeGetCurrent()
            let flashMode: AVCaptureDevice.FlashMode = {
                switch flashPref {
                case .off: return .off
                case .auto: return .auto
                case .on: return .on
                }
            }()

            let isThermalCap = (thermal == .serious || thermal == .critical) && defaults.preferThermalSafeBursts
            let bayerAvailable = RawCaptureEngine.preferredBayerFormat(in: self.photoOutput) != nil
            let maxBracket = self.photoOutput.maxBracketedCapturePhotoCount
            let isProRAWActive = self.photoOutput.isAppleProRAWEnabled
            let measuredDur = CMTimeGetSeconds(device.exposureDuration)
            let measuredISO = device.iso

            var plannedEVChunks: [[Float]] = []
            var nightManualSpec: (duration: Double, iso: Float, chunks: [Int], evOffsets: [Float])? = nil
            var stageTags: [String] = [effectiveMode.rawValue]
            var aiPin: Int? = nil

            let bayerDimSafe = enhancedActive || (resChoice == .auto || resChoice == .mp12)
            let isZoomAtOne = abs(device.videoZoomFactor - 1.0) < 0.01
            let useBayerForBracket = bayerAvailable && !device.isVirtualDevice && bayerDimSafe && isZoomAtOne
                && (effectiveMode == .bayerRAW || effectiveMode == .hdrPlus || effectiveMode == .nightSight)
            var wantDualProRAWRescue = false
            var dualHEICRescue = false

            if let rm = resolvedHDRMethod, rm != .legacyMertens {
                stageTags.append("hdr_enhanced:\(rm.rawValue)")
                if rm == .dualRAWRescue {
                    if isProRAWActive && !device.isVirtualDevice && device.isExposureModeSupported(.custom) {
                        wantDualProRAWRescue = true
                        stageTags.append("dual_proraw_0_-2.5ev")
                    } else if maxBracket >= 2 {
                        plannedEVChunks = [[-2.0, 0.0]]
                        dualHEICRescue = true
                        stageTags.append("dual_heic_rescue_fallback")
                    } else {
                        stageTags.append("dual_single_fallback")
                    }
                } else if rm == .bayerHDRPlus && maxBracket >= 2 {
                    let bPlan = SceneAnalyzer.planHDRCapture(
                        scene: motionSnap.scene,
                        motionMagnitudePX: max(motionSnap.motion.globalHandshakePX, motionSnap.motion.localSubjectMotionPX),
                        supportsBayerRAW: useBayerForBracket,
                        maxBracketCount: maxBracket,
                        thermalConstrained: isThermalCap,
                        desiredFrameCount: framePref.rawValue,
                        strategyPref: strategyPref,
                        manualEVOffsets: manualEVMode ? manualEVs : nil
                    )
                    var remaining = bPlan.evBiases
                    while !remaining.isEmpty {
                        let take = min(remaining.count, maxBracket)
                        plannedEVChunks.append(Array(remaining.prefix(take)))
                        remaining.removeFirst(take)
                    }
                    stageTags.append("bayer_hdr_plus:\(bPlan.evBiases.count)f")
                } else {
                    stageTags.append("proraw_fusion_single")
                }
            } else if !isProRAWActive && maxBracket >= 2 {
                if wantsNight, let cap = lensCap {
                    let plan = self.nightEngine.planCapture(
                        scene: motionSnap.scene,
                        motion: motionSnap.motion,
                        behavior: defaults.nightBehavior,
                        capability: cap,
                        thermal: thermal,
                        desiredFrameCount: framePref.rawValue,
                        strategyPref: strategyPref,
                        measuredExposureSeconds: measuredDur > 0 ? measuredDur : nil,
                        measuredISO: measuredISO > 0 ? measuredISO : nil,
                        manualEVOffsets: manualEVMode ? manualEVs : nil
                    )
                    if (plan.chunkSizes.first ?? 0) >= 2 {
                        // Virtual camera (`builtInTripleCamera` in Portrait) forbids manual exposure brackets -> use AE brackets!
                        if device.isVirtualDevice || !device.isExposureModeSupported(.custom) {
                            var remaining = plan.evOffsets
                            while !remaining.isEmpty {
                                let take = min(remaining.count, maxBracket)
                                plannedEVChunks.append(Array(remaining.prefix(take)))
                                remaining.removeFirst(take)
                            }
                            stageTags.append("night_ae_bracket:\(plan.frameCount)f")
                        } else {
                            nightManualSpec = (plan.exposureDurationSeconds, plan.targetISO, plan.chunkSizes, plan.evOffsets)
                            stageTags.append("night_manual:\(plan.frameCount)f")
                        }
                    }
                } else if wantsHDR {
                    let aiOn = aiHDREnabled && !manualEVMode && !captureIsManual
                    let plan: HDRCapturePlan
                    if aiOn {
                        let ai = motionSnap.aiHDR
                        let biases = ai.evBiases.map {
                            max(device.minExposureTargetBias, min(device.maxExposureTargetBias, $0))
                        }
                        plan = HDRCapturePlan(
                            strategy: .hybridExposureBracket,
                            evBiases: biases,
                            frameCount: biases.count,
                            rationale: "AI HDR \(ai.summaryTag)"
                        )
                        aiPin = ai.pinnedMainIndex
                        stageTags.append("ai_hdr:\(ai.summaryTag)")
                    } else {
                        plan = SceneAnalyzer.planHDRCapture(
                            scene: motionSnap.scene,
                            motionMagnitudePX: max(motionSnap.motion.globalHandshakePX, motionSnap.motion.localSubjectMotionPX),
                            supportsBayerRAW: useBayerForBracket,
                            maxBracketCount: maxBracket,
                            thermalConstrained: isThermalCap,
                            desiredFrameCount: framePref.rawValue,
                            strategyPref: strategyPref,
                            manualEVOffsets: manualEVMode ? manualEVs : nil
                        )
                    }
                    if plan.evBiases.count >= 2 {
                        var remaining = plan.evBiases
                        while !remaining.isEmpty {
                            let take = min(remaining.count, maxBracket)
                            plannedEVChunks.append(Array(remaining.prefix(take)))
                            remaining.removeFirst(take)
                        }
                        stageTags.append("hdr:\(plan.evBiases.count)f")
                        if let pin = aiPin {
                            stageTags.append("ai_pin:\(pin)")
                        }
                    }
                }
            } else if isProRAWActive && (wantsHDR || wantsNight) {
                stageTags.append("proraw_single(apple_blocks_brackets)")
            }

            let needMultiFrame = !plannedEVChunks.isEmpty || nightManualSpec != nil
            let needAnchor = wantDualProRAWRescue
                || (enhancedActive && resolvedHDRMethod == .proRAWFusion)
                || !needMultiFrame
                || effectiveMode == .portrait
                || (self.photoOutput.isDepthDataDeliveryEnabled && effectiveMode == .photo)
                || defaults.enableShalielieCompatibilityExport

            let multiState = MultiPhaseCaptureState(
                effectiveMode: effectiveMode,
                lens: lens,
                wantsHDR: wantsHDR,
                wantsNight: wantsNight,
                useBayerForBracket: dualHEICRescue ? false : useBayerForBracket,
                isManualExposure: captureIsManual,
                autoMergeAfterCapture: autoMerge,
                pinnedReferenceIndex: pinnedRefIdx ?? aiPin,
                applyPresetToGallery: applyPreset,
                needAnchorPhase: needAnchor,
                anchorDone: !needAnchor,
                pendingEVChunks: plannedEVChunks,
                nightManualSpec: nightManualSpec,
                flashMode: flashMode,
                stageTags: stageTags,
                startTime: startTime,
                isoHint: Double(measuredISO),
                exposureHint: measuredDur,
                focusPositionHint: device.lensPosition,
                faceBoxes: motionSnap.faces,
                aspectChoice: aspectPref,
                exportMode: exportMode,
                initialSkin: sessionSkin,
                initialTexture: sessionTex,
                initialGrain: sessionGrain,
                initialBokehIntensity: sessionBokehInt,
                initialAperture: sessionAperture,
                initialBokehProfile: sessionProfile,
                defaults: defaults,
                hdrEnhancedMethod: resolvedHDRMethod,
                dualRescuePending: wantDualProRAWRescue,
                dualHEICRescue: dualHEICRescue,
                isLowLightScene: motionSnap.scene.isLowLight,
                isEightXCapture: isEightXCapture
            )

            Task { @MainActor [weak self] in
                self?.activeMultiPhase = multiState
                self?.dispatchNextPhase()
            }
        }
    }

    private func dispatchNextPhase() {
        guard var st = activeMultiPhase else { return }

        if st.needAnchorPhase && !st.anchorDone {
            st.anchorDone = true
            activeMultiPhase = st
            state = .capturing(progressText: st.effectiveMode == .portrait ? "Capturing Depth & Native HEIC…" : "Capturing Reference…")

            sessionQueue.async { [weak self] in
                guard let self else { return }
                let depthZoomOKNow: Bool = {
                    if #available(iOS 17.2, *), let dev = self.activeDevice {
                        let ranges = dev.activeFormat.supportedVideoZoomRangesForDepthDataDelivery.map {
                            (min: Double($0.lowerBound), max: Double($0.upperBound))
                        }
                        if ranges.isEmpty { return true }
                        return RearZoomPreset.isZoomFactor(Double(dev.videoZoomFactor), withinDepthRanges: ranges)
                    }
                    return true
                }()
                let includeDepth = self.photoOutput.isDepthDataDeliveryEnabled
                    && depthZoomOKNow
                    && st.effectiveMode != .proRAW
                    && st.effectiveMode != .bayerRAW
                    && st.effectiveMode != .processZero
                let anchorMode: CaptureMode = (st.effectiveMode == .proRAW || st.effectiveMode == .bayerRAW || st.effectiveMode == .processZero)
                    ? st.effectiveMode
                    : .photo
                let req = RawCaptureEngine.makePhotoSettings(
                    mode: anchorMode,
                    output: self.photoOutput,
                    maxDimensions: self.activeMaxDimensions,
                    flashMode: st.flashMode,
                    includeDepthAndMattes: includeDepth,
                    isManualExposure: st.isManualExposure
                )
                let uid = req.settings.uniqueID
                let coord = PhotoCaptureCoordinator(
                    rawKind: req.rawKind,
                    evBiases: [0.0],
                    isAnchor: true
                ) { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.inFlightDelegates.removeValue(forKey: uid)
                        guard var cur = self.activeMultiPhase else { return }
                        if cur.anchorHEIC == nil { cur.anchorHEIC = result.heicFrames.first?.data }
                        if cur.anchorRAW == nil { cur.anchorRAW = result.dngFrames.first?.data }
                        if cur.anchorEVProd == nil { cur.anchorEVProd = result.dngFrames.first?.exposureProduct ?? result.heicFrames.first?.exposureProduct }
                        if cur.anchorPhoto == nil { cur.anchorPhoto = result.referencePhoto }
                        if cur.rawKind == .none { cur.rawKind = result.rawKind }
                        if cur.firstError == nil { cur.firstError = result.error }
                        self.activeMultiPhase = cur
                        self.dispatchNextPhase()
                    }
                }
                Task { @MainActor [weak self] in
                    self?.inFlightDelegates[uid] = coord
                }
                self.photoOutput.capturePhoto(with: req.settings, delegate: coord)
            }
            return
        }

        // Phase B for **HDR Enhanced #2 Dual-ProRAW Rescue**: fire -2.5 EV `.speed` ProRAW in the
        // exact same 12 MP session (zero reconfig lag!) with a 0.45s timeout guard so shutter never hangs.
        if st.dualRescuePending {
            st.dualRescuePending = false
            activeMultiPhase = st
            state = .capturing(progressText: "HDR-E Highlight Rescue (-2.5 EV)…")
            let anchorProd = st.anchorEVProd ?? (st.exposureHint * st.isoHint)
            sessionQueue.async { [weak self] in
                guard let self, let device = self.activeDevice,
                      !device.isVirtualDevice, device.isExposureModeSupported(.custom),
                      self.photoOutput.isAppleProRAWEnabled else {
                    Task { @MainActor [weak self] in self?.dispatchNextPhase() }
                    return
                }
                let fmt = device.activeFormat
                let minDur = max(1e-6, CMTimeGetSeconds(fmt.minExposureDuration))
                let maxDur = max(minDur, CMTimeGetSeconds(fmt.maxExposureDuration))
                let baseISO = max(fmt.minISO, min(fmt.maxISO, Float(st.isoHint)))
                let targetProd = max(1e-7, anchorProd * pow(2.0, -2.5))
                var rDur = targetProd / Double(max(1.0, baseISO))
                var rISO = baseISO
                if rDur < minDur {
                    rDur = minDur
                    rISO = min(fmt.maxISO, max(fmt.minISO, Float(targetProd / rDur)))
                }
                rDur = min(maxDur, max(minDur, rDur))
                let rawCM = CMTimeMakeWithSeconds(rDur, preferredTimescale: 1_000_000_000)
                let cmDur = CMTimeMaximum(fmt.minExposureDuration, CMTimeMinimum(fmt.maxExposureDuration, rawCM))

                let restoreAutoAESync: () -> Void = { [weak self] in
                    guard let self, let dev = self.activeDevice, !st.isManualExposure else { return }
                    do {
                        try dev.lockForConfiguration()
                        if dev.isExposureModeSupported(.continuousAutoExposure) {
                            dev.exposureMode = .continuousAutoExposure
                        }
                        dev.unlockForConfiguration()
                    } catch {}
                }
                let restoreAutoAE: () -> Void = { [weak self] in
                    self?.sessionQueue.async {
                        restoreAutoAESync()
                    }
                }
                var fired = false
                let fireRescueShot: () -> Void = { [weak self] in
                    guard let self, !fired else { return }
                    fired = true
                    // Only mix Bayer RAW with ProRAW at 1.0× zoom (avoids zoom/geometry mismatch on 2×/4×).
                    let isZoomAtOne = abs(device.videoZoomFactor - 1.0) < 0.01
                    let rescueUseBayer = isZoomAtOne && (RawCaptureEngine.preferredBayerFormat(in: self.photoOutput) != nil)
                    let req = RawCaptureEngine.makePhotoSettings(
                        mode: rescueUseBayer ? .bayerRAW : .proRAW,
                        output: self.photoOutput,
                        maxDimensions: rescueUseBayer ? nil : self.activeMaxDimensions,
                        flashMode: .off,
                        includeDepthAndMattes: false,
                        isManualExposure: true
                    )
                    let uid = req.settings.uniqueID
                    let coord = PhotoCaptureCoordinator(rawKind: req.rawKind, evBiases: [-2.5], isAnchor: false) { [weak self] result in
                        restoreAutoAE()
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.inFlightDelegates.removeValue(forKey: uid)
                            guard var cur = self.activeMultiPhase else { return }
                            cur.dualRescueDNG = result.dngFrames.first?.data
                            cur.dualRescueHEIC = result.heicFrames.first?.data
                            cur.dualRescueEVProd = result.dngFrames.first?.exposureProduct ?? result.heicFrames.first?.exposureProduct
                            if cur.firstError == nil { cur.firstError = result.error }
                            self.activeMultiPhase = cur
                            self.dispatchNextPhase()
                        }
                    }
                    Task { @MainActor [weak self] in
                        self?.inFlightDelegates[uid] = coord
                    }
                    self.photoOutput.capturePhoto(with: req.settings, delegate: coord)
                }

                let timeout = DispatchWorkItem { [weak self] in
                    self?.sessionQueue.async {
                        guard !fired else { return }
                        fired = true
                        restoreAutoAESync()
                        Task { @MainActor [weak self] in
                            self?.diagnostics.log(category: .hdrMerge, severity: .warning, message: "Dual-ProRAW -2.5 EV exposure lock timed out; falling back to single-frame fusion.")
                            self?.dispatchNextPhase()
                        }
                    }
                }
                self.sessionQueue.asyncAfter(deadline: .now() + 0.45, execute: timeout)
                do {
                    try device.lockForConfiguration()
                    device.setExposureModeCustom(duration: cmDur, iso: rISO) { [weak self] _ in
                        timeout.cancel()
                        self?.sessionQueue.async { fireRescueShot() }
                    }
                    device.unlockForConfiguration()
                } catch {
                    timeout.cancel()
                    fired = true
                    restoreAutoAESync()
                    Task { @MainActor [weak self] in
                        self?.diagnostics.log(category: .hdrMerge, severity: .warning, message: "Dual-ProRAW custom exposure failed (\(error.localizedDescription)); falling back to single-frame fusion.")
                        self?.dispatchNextPhase()
                    }
                }
            }
            return
        }

        if !st.pendingEVChunks.isEmpty {
            let chunkEVs = st.pendingEVChunks.removeFirst()
            activeMultiPhase = st
            let doneCount = st.dngFrames.count + st.heicFrames.count
            state = .capturing(progressText: "\(st.wantsNight ? "Night AE" : "HDR+") (\(doneCount)f · \(chunkEVs.count) EV)…")

            sessionQueue.async { [weak self] in
                guard let self else { return }
                let safeDims: CMVideoDimensions? = st.useBayerForBracket ? nil : self.activeMaxDimensions
                guard let bracket = BurstCaptureController.makeAutoExposureBracketSettings(
                    output: self.photoOutput,
                    evBiases: chunkEVs,
                    useBayerRAW: st.useBayerForBracket,
                    maxDimensions: safeDims
                ) else {
                    Task { @MainActor [weak self] in
                        self?.activeMultiPhase?.pendingEVChunks.removeAll()
                        self?.dispatchNextPhase()
                    }
                    return
                }
                let uid = bracket.settings.uniqueID
                let coord = PhotoCaptureCoordinator(
                    rawKind: bracket.rawKind,
                    evBiases: chunkEVs,
                    isAnchor: false
                ) { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.inFlightDelegates.removeValue(forKey: uid)
                        guard var cur = self.activeMultiPhase else { return }
                        cur.dngFrames.append(contentsOf: result.dngFrames)
                        cur.heicFrames.append(contentsOf: result.heicFrames)
                        if cur.rawKind == .none { cur.rawKind = result.rawKind }
                        if cur.firstError == nil { cur.firstError = result.error }
                        if CameraDiagnostics.currentThermalLevel() == .critical { cur.pendingEVChunks.removeAll() }
                        self.activeMultiPhase = cur
                        self.dispatchNextPhase()
                    }
                }
                Task { @MainActor [weak self] in
                    self?.inFlightDelegates[uid] = coord
                }
                self.photoOutput.capturePhoto(with: bracket.settings, delegate: coord)
            }
            return
        }

        if var nightSpec = st.nightManualSpec, !nightSpec.chunks.isEmpty {
            let chunkSize = nightSpec.chunks.removeFirst()
            let takeEVs = Array(nightSpec.evOffsets.prefix(chunkSize))
            if nightSpec.evOffsets.count >= chunkSize {
                nightSpec.evOffsets.removeFirst(chunkSize)
            } else {
                nightSpec.evOffsets.removeAll()
            }
            st.nightManualSpec = nightSpec
            activeMultiPhase = st
            let doneCount = st.dngFrames.count + st.heicFrames.count
            state = .capturing(progressText: "Night Sight (\(doneCount)f captured)…")

            sessionQueue.async { [weak self] in
                guard let self, let device = self.activeDevice else {
                    Task { @MainActor [weak self] in
                        self?.activeMultiPhase?.nightManualSpec?.chunks.removeAll()
                        self?.dispatchNextPhase()
                    }
                    return
                }
                let safeDims: CMVideoDimensions? = st.useBayerForBracket ? nil : self.activeMaxDimensions
                guard let bracket = BurstCaptureController.makeManualExposureBracketSettings(
                    output: self.photoOutput,
                    device: device,
                    frameCount: chunkSize,
                    exposureDurationSeconds: nightSpec.duration,
                    targetISO: nightSpec.iso,
                    evOffsets: takeEVs,
                    useBayerRAW: st.useBayerForBracket,
                    maxDimensions: safeDims
                ) else {
                    Task { @MainActor [weak self] in
                        self?.activeMultiPhase?.nightManualSpec?.chunks.removeAll()
                        self?.dispatchNextPhase()
                    }
                    return
                }
                let uid = bracket.settings.uniqueID
                let coord = PhotoCaptureCoordinator(
                    rawKind: bracket.rawKind,
                    evBiases: takeEVs.isEmpty ? Array(repeating: 0.0, count: chunkSize) : takeEVs,
                    isAnchor: false
                ) { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.inFlightDelegates.removeValue(forKey: uid)
                        guard var cur = self.activeMultiPhase else { return }
                        cur.dngFrames.append(contentsOf: result.dngFrames)
                        cur.heicFrames.append(contentsOf: result.heicFrames)
                        if cur.rawKind == .none { cur.rawKind = result.rawKind }
                        if cur.firstError == nil { cur.firstError = result.error }
                        if CameraDiagnostics.currentThermalLevel() == .critical { cur.nightManualSpec?.chunks.removeAll() }
                        self.activeMultiPhase = cur
                        self.dispatchNextPhase()
                    }
                }
                Task { @MainActor [weak self] in
                    self?.inFlightDelegates[uid] = coord
                }
                self.photoOutput.capturePhoto(with: bracket.settings, delegate: coord)
            }
            return
        }

        activeMultiPhase = nil
        finalizeCaptureFast(st)
    }

    /// **Capture-First, Merge-Later**: Saves original + cropped depth/mattes + `burst/` manifest fast
    /// so the shutter unlocks immediately! Merges asynchronously if `autoMergeAfterCapture` is ON.
    private func finalizeCaptureFast(_ st: MultiPhaseCaptureState) {
        if st.anchorHEIC == nil && st.anchorRAW == nil && st.dngFrames.isEmpty && st.heicFrames.isEmpty {
            state = .ready
            let msg = st.firstError?.localizedDescription ?? "No image data returned."
            lastCaptureBanner = "Capture failed: \(msg)"
            diagnostics.log(category: .captureError, severity: .error, message: msg)
            return
        }

        state = .processing(stageText: "Saving capture…")
        let vaultURL = assetManager.containerURL
        let captureMS = (CFAbsoluteTimeGetCurrent() - st.startTime) * 1000.0
        let targetRatio = st.aspectChoice.portraitWidthOverHeight
        let hdrStrength = st.defaults.hdrStrength.isAuto ? 0.80 : st.defaults.hdrStrength.manualValue
        let isHybridDirectFuse: Bool = {
            guard let rm = st.hdrEnhancedMethod else { return false }
            return rm == .dualRAWRescue || rm == .proRAWFusion || st.dualHEICRescue
        }()
        let hasMultiBurst = !isHybridDirectFuse && (st.dngFrames.count + st.heicFrames.count) >= 2 && (st.wantsHDR || st.wantsNight)

        processingQueue.async { [weak self] in
            guard let self else { return }
            let assetID = UUID()
            let bundle = AssetBundleLayout(assetID: assetID, assetsContainerURL: vaultURL)
            try? FileManager.default.createDirectory(at: bundle.auxDirectory, withIntermediateDirectories: true)

            var stages = st.stageTags
            // Prefer nominal 0 EV frame (not .first which can be -2.0 EV) when anchorHEIC / anchorRAW is absent.
            let nominalHEIC = st.heicFrames.min(by: { abs($0.evBias) < abs($1.evBias) })?.data
            var originalHEIC = st.anchorHEIC ?? nominalHEIC
            let rawData = st.anchorRAW ?? st.dngFrames.min(by: { abs($0.evBias) < abs($1.evBias) })?.data
            if originalHEIC == nil, let raw = rawData,
               let previewCG = self.hdrEngine.decodeLinearRAW(dngData: raw, draftMode: false, maxLongEdge: 4032, linear: st.effectiveMode == .processZero) {
                originalHEIC = MetadataPreservationManager.encodeHEIC(cgImage: previewCG, quality: 0.94, stripSpatialAux: true)
            }
            guard let finalOriginalHEIC = originalHEIC else {
                Task { @MainActor [weak self] in
                    self?.state = .ready
                    self?.lastCaptureBanner = "Failed to encode captured image."
                }
                return
            }

            // Save upright AND aspect-cropped Depth, Portrait Matte & Semantic Mattes!
            var auxSummary = DepthCaptureEngine.SavedAuxSummary(depthSource: .none, hasPortraitEffectsMatte: false, savedSemanticMattes: [])
            if let refPhoto = st.anchorPhoto {
                auxSummary = DepthCaptureEngine.saveCapturedDepthAndMattes(
                    photo: refPhoto,
                    lens: st.lens,
                    targetPortraitAspectRatio: targetRatio,
                    bundle: bundle
                )
            }
            if st.isEightXCapture && !auxSummary.depthSource.isPhysicallyCaptured {
                stages.append("8x_optical_ai_depth")
            }

            let auxInspect = MetadataPreservationManager.inspectAuxiliaryData(in: finalOriginalHEIC)
            var croppedBase: Data?
            var hybridSNRAvg: Double? = nil
            var hybridAlignRes: Double? = nil
            var hybridProcMS: Double = 0

            // Run **HDR Enhanced** 16-bit extended-linear float fusion directly when single/dual ProRAW or HEIC rescue!
            if isHybridDirectFuse, let rm = st.hdrEnhancedMethod {
                let hStart = CFAbsoluteTimeGetCurrent()
                let tag = "hdre_\(rm.shortLabel.lowercased())"
                let hybridRes: HybridHDREngine.HybridResult?
                if rm == .dualRAWRescue {
                    let pHEIC: Data?
                    let rHEIC: Data?
                    var pProd = st.anchorEVProd
                    var rProd = st.dualRescueEVProd
                    if st.dualHEICRescue && st.heicFrames.count >= 2 {
                        let sorted = st.heicFrames.sorted { $0.evBias < $1.evBias }
                        rHEIC = sorted.first?.data
                        pHEIC = sorted.last?.data
                        rProd = sorted.first?.exposureProduct
                        pProd = sorted.last?.exposureProduct
                    } else {
                        pHEIC = st.anchorHEIC
                        rHEIC = st.dualRescueHEIC
                    }
                    hybridRes = self.hybridHDREngine.fuseDualRescue(
                        primaryDNG: st.anchorRAW,
                        rescueDNG: st.dualRescueDNG,
                        primaryHEIC: pHEIC,
                        rescueHEIC: rHEIC,
                        primaryEVProd: pProd,
                        rescueEVProd: rProd,
                        hdrStrength: hdrStrength,
                        isLowLight: st.isLowLightScene,
                        targetPortraitAspectRatio: targetRatio,
                        faceBoxes: st.faceBoxes,
                        maxLongEdge: 4096,
                        tagPrefix: tag
                    )
                } else {
                    hybridRes = self.hybridHDREngine.fuseSingle(
                        dngData: st.anchorRAW,
                        heicData: st.anchorHEIC,
                        hdrStrength: hdrStrength,
                        isLowLight: st.isLowLightScene,
                        targetPortraitAspectRatio: targetRatio,
                        faceBoxes: st.faceBoxes,
                        maxLongEdge: 4096,
                        tagPrefix: tag
                    )
                }
                if let hr = hybridRes,
                   let enc = MetadataPreservationManager.encodeHEIC(
                       cgImage: hr.image,
                       quality: 0.95,
                       baseProperties: auxInspect?.properties,
                       auxiliaryItems: MetadataPreservationManager.removingGainMaps(auxInspect?.auxiliaryItems ?? []),
                       preserveAuxIfAspectMatches: true,
                       stripSpatialAux: true
                   ) {
                    croppedBase = enc
                    stages.append(contentsOf: hr.appliedStages)
                    hybridSNRAvg = hr.estimatedSNRBoostDB
                    hybridAlignRes = hr.meanAlignmentResidual
                    hybridProcMS = (CFAbsoluteTimeGetCurrent() - hStart) * 1000.0
                }
            } else if !hasMultiBurst, let ratio = targetRatio, let upCG = HDRMergeEngine.decodeUprightData(finalOriginalHEIC, maxLongEdge: 8064) {
                let cropped = MetadataPreservationManager.cropToAspectRatio(upCG, portraitRatio: ratio)
                if cropped.width != upCG.width || cropped.height != upCG.height {
                    croppedBase = MetadataPreservationManager.encodeHEIC(
                        cgImage: cropped,
                        quality: 0.95,
                        baseProperties: auxInspect?.properties,
                        auxiliaryItems: [],
                        preserveAuxIfAspectMatches: false,
                        stripSpatialAux: true
                    )
                    stages.append("crop(\(String(format: "%.2f", ratio)))")
                }
            }

            // Save burst frames with global cross-chunk EV calibration anchored to the nominal 0 EV frame!
            var savedManifest: BurstManifest?
            if hasMultiBurst {
                let calDNGs = Self.calibrateFramesAcrossChunks(st.dngFrames)
                let calHEICs = Self.calibrateFramesAcrossChunks(st.heicFrames)
                savedManifest = try? PhotoAssetManager.saveBurstFrames(
                    bundle: bundle,
                    dngFrames: calDNGs,
                    heicFrames: calHEICs,
                    isNightMode: st.wantsNight,
                    isoEstimate: st.isoHint,
                    hdrStrength: hdrStrength,
                    pinnedReferenceIndex: st.pinnedReferenceIndex,
                    targetPortraitAspectRatio: targetRatio,
                    faceBoxes: st.faceBoxes,
                    hdrMethodRaw: st.hdrEnhancedMethod?.rawValue,
                    isMerged: false
                )
                stages.append(st.autoMergeAfterCapture ? "queued_bg_merge" : "deferred_merge_battery_saver")
            }

            let dims: PhotoDimension = {
                let d = croppedBase ?? finalOriginalHEIC
                if let src = CGImageSourceCreateWithData(d as CFData, nil),
                   let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                   let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                   let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue {
                    return PhotoDimension(width: w, height: h)
                }
                return PhotoDimension(width: 0, height: 0)
            }()

            // NO auto-applied preset! Gallery opens untouched ORIGINAL / MERGED ORIGINAL unless user explicitly enables it.
            let seed = MetadataPreservationManager.hashSeed(from: assetID)
            var initialRecipe = EditRecipe.original(seed: seed)
            if st.applyPresetToGallery {
                var enabledSkin = false
                if !st.initialSkin.isAuto { initialRecipe.skinSmoothing = st.initialSkin.manualValue; enabledSkin = enabledSkin || st.initialSkin.manualValue > 0.001 }
                if !st.initialTexture.isAuto { initialRecipe.textureAdjust = st.initialTexture.manualValue; enabledSkin = enabledSkin || abs(st.initialTexture.manualValue) > 0.001 }
                if !st.initialGrain.isAuto { initialRecipe.filmGrainIntensity = st.initialGrain.manualValue; enabledSkin = enabledSkin || st.initialGrain.manualValue > 0.001 }
                initialRecipe.skinTextureEnabled = enabledSkin
                if st.effectiveMode == .portrait {
                    initialRecipe.bokehEnabled = true
                    initialRecipe.bokehProfile = st.initialBokehProfile
                    if !st.initialBokehIntensity.isAuto { initialRecipe.bokehIntensity = st.initialBokehIntensity.manualValue }
                    if !st.initialAperture.isAuto { initialRecipe.simulatedApertureFStop = st.initialAperture.manualValue }
                }
            }

            let totalBurst = isHybridDirectFuse
                ? ((st.dualRescueDNG != nil || st.dualRescueHEIC != nil || st.heicFrames.count >= 2) ? 2 : 1)
                : max(1, st.dngFrames.count + st.heicFrames.count)
            let meta = CaptureMetadataRecord(
                assetID: assetID,
                mode: st.wantsNight ? .nightSight : (st.wantsHDR ? .hdrPlus : st.effectiveMode),
                lens: st.lens,
                deviceModel: CameraDiagnostics.hardwareIdentifier(),
                focalLengthMM: st.lens.nominalFocalLengthMM,
                equivalentFocalLength35mm: st.isEightXCapture ? 200.0 : st.lens.nominalFocalLengthMM,
                physicalApertureFNumber: st.lens.nominalPhysicalAperture,
                exposureTimeSeconds: st.exposureHint,
                iso: st.isoHint,
                focusPosition: st.focusPositionHint,
                orientation: 1,
                colorSpaceName: "Display P3",
                pixelDimensions: dims,
                rawKind: st.rawKind,
                hasHDRGainMap: auxInspect?.hasHDRGainMap ?? false,
                depthSource: auxSummary.depthSource,
                hasPortraitEffectsMatte: auxSummary.hasPortraitEffectsMatte,
                capturedSemanticMattes: auxSummary.savedSemanticMattes,
                burstFramesCaptured: totalBurst,
                burstFramesMerged: hasMultiBurst ? 0 : totalBurst,
                burstFramesRejected: 0,
                appliedStages: stages,
                alignmentMeanResidual: hybridAlignRes,
                estimatedSNRBoostDB: hybridSNRAvg,
                captureDurationMS: captureMS,
                processingDurationMS: hybridProcMS,
                shalielieExportSummary: nil
            )

            let hasDirectBase = (croppedBase != nil)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let saved = try self.assetManager.saveCapturedAsset(
                        assetID: assetID,
                        originalHEICData: finalOriginalHEIC,
                        originalRAWData: rawData,
                        processedBaseData: croppedBase,
                        thumbnailCGImage: nil,
                        metadata: meta,
                        initialRecipe: initialRecipe,
                        hasPendingBurstMerge: savedManifest != nil
                    )
                    self.lastSavedAssetID = assetID
                    // UNLOCK SHUTTER IMMEDIATELY!
                    self.state = .ready

                    let depthText = auxSummary.depthSource.isPhysicallyCaptured ? " · Depth ✓" : ""
                    if savedManifest != nil && !st.autoMergeAfterCapture {
                        self.lastCaptureBanner = "Saved \(totalBurst)f burst (Merge later in Gallery)\(depthText)"
                    } else if savedManifest != nil {
                        self.lastCaptureBanner = "Captured \(totalBurst)f · Merging in background…\(depthText)"
                        self.assetManager.mergePendingBurst(assetID: assetID) { [weak self] mergeRes in
                            guard let self else { return }
                            switch mergeRes {
                            case .success(let updatedMeta):
                                self.lastCaptureBanner = "\(updatedMeta.mode.displayName) merged \(updatedMeta.burstFramesMerged)/\(updatedMeta.burstFramesCaptured)f ✓"
                                self.handleAutoExportAfterCapture(saved: saved, st: st, bundle: bundle, rawData: rawData, isMergedNow: true)
                            case .failure(let err):
                                self.lastCaptureBanner = "Merge failed: \(err.localizedDescription)"
                            }
                        }
                        return
                    } else {
                        let fmtLabel: String = {
                            if let rm = st.hdrEnhancedMethod {
                                return "HDR-E (\(rm.shortLabel))"
                            }
                            if st.effectiveMode == .processZero {
                                return st.rawKind == .bayer ? "Zero (Bayer DNG)" : "Zero (Min-Proc HEIC)"
                            }
                            if st.effectiveMode == .proRAW {
                                return st.rawKind == .appleProRAW ? "ProRAW DNG" : "ProRAW unavailable → HEIC"
                            }
                            if st.effectiveMode == .bayerRAW {
                                return st.rawKind == .bayer ? "Bayer RAW DNG" : "Bayer unavailable → HEIC"
                            }
                            return meta.mode.displayName
                        }()
                        self.lastCaptureBanner = "Saved \(fmtLabel)\(depthText)"
                    }

                    // For single-frame, direct HDR Enhanced fusion, or deferred-merge captures, handle Styles 3 / Photos export now.
                    self.handleAutoExportAfterCapture(saved: saved, st: st, bundle: bundle, rawData: rawData, isMergedNow: isHybridDirectFuse && hasDirectBase)
                } catch {
                    self.lastCaptureBanner = "Save failed: \(error.localizedDescription)"
                    self.diagnostics.log(category: .imageSave, severity: .error, message: error.localizedDescription)
                    self.state = .ready
                }
            }
        }
    }

    private func handleAutoExportAfterCapture(
        saved: FinalCamAssetRecord,
        st: MultiPhaseCaptureState,
        bundle: AssetBundleLayout,
        rawData: Data?,
        isMergedNow: Bool
    ) {
        let isPureRAWCapture = (st.hdrEnhancedMethod == nil) && (st.effectiveMode == .proRAW || st.effectiveMode == .bayerRAW || st.effectiveMode == .processZero)
        let isHDREnhancedShot = (st.hdrEnhancedMethod != nil)
        let wantStyles3 = !isPureRAWCapture && (
            (!isHDREnhancedShot && st.defaults.enableShalielieCompatibilityExport)
                || st.exportMode == .styles3Native
                || st.exportMode == .styles3TextureOnly
                || st.exportMode == .styles3ExperimentalMerged
        )
        guard wantStyles3 || st.defaults.saveCopyToPhotosLibrary else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            var compatReady = false
            var usedHybridGraft = false
            var skippedStyles3ByDesign = false
            // Always fetch the live asset record so completed background merges are NEVER overwritten back to UNMERGED!
            var currentRecord = self.assetManager.assets.first(where: { $0.id == saved.id }) ?? saved

            if wantStyles3 {
                do {
                    let hasMergedBase = isMergedNow && FileManager.default.fileExists(atPath: bundle.processedBaseURL.path)
                    let anchorHasGrid: Bool = {
                        guard let raw = try? Data(contentsOf: bundle.originalImageURL) else { return false }
                        return raw.range(of: Data("dimg".utf8)) != nil
                    }()
                    var graftedOutcome: ShalielieBridge.ExportOutcome? = nil
                    if hasMergedBase && st.exportMode != .styles3TextureOnly && anchorHasGrid {
                        do {
                            graftedOutcome = try await self.shalielieBridge.exportMergedWithAnchorMetadata(
                                anchorURL: bundle.originalImageURL,
                                mergedURL: bundle.processedBaseURL,
                                to: bundle.photosCompatExportURL,
                                allowExperimentalPeopleEstimation: st.defaults.allowExperimentalEstimatedPeopleForShalielie
                            )
                            usedHybridGraft = true
                        } catch {
                            self.diagnostics.log(
                                category: .shalielie,
                                severity: .warning,
                                message: "Hybrid Tile Swap skipped, falling back: \(error.localizedDescription)"
                            )
                        }
                    }
                    let compat: ShalielieBridge.ExportOutcome?
                    if let g = graftedOutcome {
                        compat = g
                    } else if isHDREnhancedShot && !anchorHasGrid && st.exportMode != .styles3ExperimentalMerged {
                        // Avoid wastefully SDR-wrapping bare HDR Enhanced preview HEICs when user did not request SDR wrap!
                        compat = nil
                        skippedStyles3ByDesign = true
                    } else {
                        let isMergedExport = (st.exportMode == .styles3ExperimentalMerged && hasMergedBase)
                        var sourceForPatch = isMergedExport ? bundle.processedBaseURL : bundle.originalImageURL
                        var tempNoDepthURL: URL? = nil
                        if st.exportMode == .styles3TextureOnly,
                           let rawBytes = try? Data(contentsOf: bundle.originalImageURL),
                           let stripped = MetadataPreservationManager.stripDepthAuxiliary(from: rawBytes) {
                            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_NoDepth_\(saved.id.uuidString).heic")
                            try stripped.write(to: tmp, options: [.atomic])
                            sourceForPatch = tmp
                            tempNoDepthURL = tmp
                        }
                        compat = try await self.shalielieBridge.exportCompatibleCopy(
                            from: sourceForPatch,
                            to: bundle.photosCompatExportURL,
                            allowSDR: true,
                            allowContainerConversion: isMergedExport || st.exportMode == .styles3TextureOnly || st.defaults.allowExperimentalEstimatedPeopleForShalielie,
                            allowExperimentalPeopleEstimation: st.defaults.allowExperimentalEstimatedPeopleForShalielie
                        )
                        if let tmp = tempNoDepthURL { try? FileManager.default.removeItem(at: tmp) }
                    }
                    if let compat {
                        compatReady = true
                        currentRecord.hasShalielieCompatCopy = true
                        let m = currentRecord.metadata
                        currentRecord.metadata = CaptureMetadataRecord(
                            assetID: m.assetID, capturedAt: m.capturedAt, mode: m.mode, lens: m.lens,
                            deviceModel: m.deviceModel, focalLengthMM: m.focalLengthMM,
                            equivalentFocalLength35mm: m.equivalentFocalLength35mm,
                            physicalApertureFNumber: m.physicalApertureFNumber,
                            exposureTimeSeconds: m.exposureTimeSeconds, iso: m.iso,
                            exposureBiasEV: m.exposureBiasEV, focusPosition: m.focusPosition,
                            orientation: m.orientation, colorSpaceName: m.colorSpaceName,
                            pixelDimensions: m.pixelDimensions, rawKind: m.rawKind,
                            hasHDRGainMap: m.hasHDRGainMap, depthSource: m.depthSource,
                            hasPortraitEffectsMatte: m.hasPortraitEffectsMatte,
                            capturedSemanticMattes: m.capturedSemanticMattes,
                            estimatedMasksGenerated: m.estimatedMasksGenerated,
                            burstFramesCaptured: m.burstFramesCaptured,
                            burstFramesMerged: m.burstFramesMerged,
                            burstFramesRejected: m.burstFramesRejected,
                            appliedStages: m.appliedStages,
                            alignmentMeanResidual: m.alignmentMeanResidual,
                            estimatedSNRBoostDB: m.estimatedSNRBoostDB,
                            captureDurationMS: m.captureDurationMS,
                            processingDurationMS: m.processingDurationMS,
                            shalielieExportSummary: "\(compat.mode)\(compat.usedContainerConversion ? " [SDR wrap]" : "") · skin:\(compat.hasSkinMatte) portrait:\(compat.hasPortraitMatte): \(compat.textureSummary)"
                        )
                        try? self.assetManager.updateRecord(currentRecord)
                    }
                } catch {
                    self.diagnostics.log(category: .shalielie, severity: .warning, message: "Styles 3 patch skipped: \(error.localizedDescription)")
                }
            }

            if st.defaults.saveCopyToPhotosLibrary {
                let hasMerged = FileManager.default.fileExists(atPath: bundle.processedBaseURL.path)
                let exportURL: URL
                var exportRAW: URL? = nil
                switch st.exportMode {
                case .styles3Native, .styles3TextureOnly, .styles3ExperimentalMerged:
                    let compatMatches = compatReady && (usedHybridGraft || !isMergedNow || st.exportMode == .styles3ExperimentalMerged)
                    exportURL = compatMatches ? bundle.photosCompatExportURL : (hasMerged ? bundle.processedBaseURL : bundle.originalImageURL)
                case .mergedHDR:
                    exportURL = hasMerged ? bundle.processedBaseURL : bundle.originalImageURL
                case .heicAndRAW:
                    exportURL = hasMerged ? bundle.processedBaseURL : bundle.originalImageURL
                    exportRAW = rawData != nil ? bundle.originalRAWURL : nil
                }
                // Only attach companion .DNG on pure RAW captures (or explicit HEIC+RAW mode) so HDR Enhanced
                // doesn't dump 50 MB DNGs into Apple Photos uninvited (DNG stays safe inside FinalCam Vault!).
                if isPureRAWCapture && (st.rawKind == .appleProRAW || st.rawKind == .bayer) && rawData != nil {
                    exportRAW = bundle.originalRAWURL
                }
                do {
                    try await self.assetManager.exportToPhotosLibrary(fileURL: exportURL, rawURL: exportRAW)
                    var banner = (self.lastCaptureBanner ?? "Saved") + " · Photos ✓"
                    if st.defaults.autoDeleteAfterExport && !currentRecord.hasPendingBurstMerge && (!wantStyles3 || compatReady || skippedStyles3ByDesign) {
                        if self.assetManager.deleteAsset(saved.id) {
                            banner += " (Removed from Vault)"
                        }
                    }
                    self.lastCaptureBanner = banner
                } catch {
                    self.lastCaptureBanner = "Photos export failed: \(error.localizedDescription)"
                    self.diagnostics.log(category: .imageSave, severity: .error, message: "PhotoKit export error: \(error.localizedDescription)")
                }
            }
        }
    }

    nonisolated private static func calibrateFramesAcrossChunks(
        _ frames: [(data: Data, evBias: Float, exposureProduct: Double?)]
    ) -> [(data: Data, evBias: Float)] {
        let valid = frames.enumerated().compactMap { idx, f -> (Int, Float, Double)? in
            guard let p = f.exposureProduct, p > 0 else { return nil }
            return (idx, f.evBias, p)
        }
        guard let ref = valid.min(by: { abs($0.1) < abs($1.1) }) else {
            return frames.map { ($0.data, $0.evBias) }
        }
        return frames.map { f in
            if let p = f.exposureProduct, p > 0 {
                return (f.data, ref.1 + Float(log2(p / ref.2)))
            }
            return (f.data, f.evBias)
        }
    }

    nonisolated private func resolveDevice(for effectiveMode: CaptureMode, lens: CameraLens) -> AVCaptureDevice? {
        if lens.isFront {
            let td = CameraCapabilityDetector.findDevice(type: .builtInTrueDepthCamera, position: .front)
            let wide = CameraCapabilityDetector.findDevice(type: .builtInWideAngleCamera, position: .front)
            // On iOS 27, `.builtInTrueDepthCamera` can be virtual or silently ignore custom Shutter/ISO;
            // route non-depth modes (`Pro`, `Night`, `RAW`, `Zero`) to `.builtInWideAngleCamera` first.
            if effectiveMode == .pro || effectiveMode == .nightSight || effectiveMode == .bayerRAW || effectiveMode == .processZero {
                return wide ?? td
            }
            return td ?? wide
        }
        if effectiveMode.prefersVirtualDepthTopology {
            return CameraCapabilityDetector.findDevice(type: .builtInTripleCamera, position: .back)
                ?? CameraCapabilityDetector.findDevice(type: .builtInDualWideCamera, position: .back)
                ?? CameraCapabilityDetector.findDevice(type: .builtInWideAngleCamera, position: .back)
        }
        switch lens {
        case .ultraWide:
            return CameraCapabilityDetector.findDevice(type: .builtInUltraWideCamera, position: .back)
        case .main:
            return CameraCapabilityDetector.findDevice(type: .builtInWideAngleCamera, position: .back)
        case .telephoto:
            return CameraCapabilityDetector.findDevice(type: .builtInTelephotoCamera, position: .back)
        case .front:
            return nil
        }
    }
}

extension CameraCaptureEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        motionMeter.processSampleBuffer(sampleBuffer)

        liveFXLock.lock()
        let fx = currentLiveFXParams
        liveFXLock.unlock()
        guard fx.enabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let interval: CFTimeInterval = fx.previewBlurIntensity > 0.05 ? 0.14 : 0.09
        guard now - lastFXRenderTime >= interval else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFXRenderTime = now

        var ci = CIImage(cvPixelBuffer: pb)
        // Approximate real-time HDR+ / Night Sight preview (final capture uses multi-frame merge).
        if fx.previewNightBoost {
            ci = ci.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.65])
            ci = ci.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputShadowAmount": 0.45,
                "inputHighlightAmount": 0.78
            ])
        } else if fx.previewHDRBalance {
            ci = ci.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputShadowAmount": 0.28,
                "inputHighlightAmount": 0.72
            ])
        }
        if abs(fx.textureAdjust) > 0.03 {
            ci = ci.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: Double(fx.textureAdjust) * 0.55])
        }
        if fx.skinSmoothing > 0.02 {
            ci = ci.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": Double(fx.skinSmoothing) * 0.04,
                "inputSharpness": 0.45
            ])
        }
        // Approximate real-time Portrait background blur preview via fast Vision person segmentation.
        if fx.previewBlurIntensity > 0.05 {
            let segReq = VNGeneratePersonSegmentationRequest()
            segReq.qualityLevel = .fast
            segReq.outputPixelFormat = kCVPixelFormatType_OneComponent8
            let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
            if (try? handler.perform([segReq])) != nil,
               let maskPB = segReq.results?.first?.pixelBuffer {
                let radius = Double(fx.previewBlurIntensity) * 14.0
                let blurred = ci.clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: ci.extent)
                let maskCI = CIImage(cvPixelBuffer: maskPB)
                    .transformed(by: CGAffineTransform(
                        scaleX: ci.extent.width / max(1.0, CGFloat(CVPixelBufferGetWidth(maskPB))),
                        y: ci.extent.height / max(1.0, CGFloat(CVPixelBufferGetHeight(maskPB)))
                    ))
                ci = ci.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: blurred,
                    kCIInputMaskImageKey: maskCI
                ])
            }
        }
        if fx.grainIntensity > 0.02, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            let grain = noise
                .cropped(to: ci.extent)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0, kCIInputContrastKey: 1.0])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: Double(fx.grainIntensity) * 0.08, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: Double(fx.grainIntensity) * 0.08, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: Double(fx.grainIntensity) * 0.08, w: 0)
                ])
            ci = grain.applyingFilter("CISourceOverCompositing", parameters: [kCIInputBackgroundImageKey: ci])
        }
        if let cg = fxCIContext.createCGImage(ci, from: ci.extent) {
            let img = UIImage(cgImage: cg)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let stillEnabled = self.liveFXLock.withLock { self.currentLiveFXParams.enabled }
                guard stillEnabled else { return }
                self.liveFXOverlayImage = img
            }
        }
    }
}

private struct MultiPhaseCaptureState {
    let effectiveMode: CaptureMode
    let lens: CameraLens
    let wantsHDR: Bool
    let wantsNight: Bool
    let useBayerForBracket: Bool
    let isManualExposure: Bool
    let autoMergeAfterCapture: Bool
    let pinnedReferenceIndex: Int?
    let applyPresetToGallery: Bool
    let needAnchorPhase: Bool
    var anchorDone: Bool
    var pendingEVChunks: [[Float]]
    var nightManualSpec: (duration: Double, iso: Float, chunks: [Int], evOffsets: [Float])?
    let flashMode: AVCaptureDevice.FlashMode
    let stageTags: [String]
    let startTime: CFAbsoluteTime
    let isoHint: Double
    let exposureHint: Double
    let focusPositionHint: Float
    let faceBoxes: [FinalCamCore.NormalizedRect]
    let aspectChoice: FrontAspectRatioChoice
    let exportMode: PhotosExportMode
    let initialSkin: AutoOrManual<Double>
    let initialTexture: AutoOrManual<Double>
    let initialGrain: AutoOrManual<Double>
    let initialBokehIntensity: AutoOrManual<Double>
    let initialAperture: AutoOrManual<Double>
    let initialBokehProfile: OpticalBokehProfile
    let defaults: CameraSettingsProfile
    var hdrEnhancedMethod: HDRMethod? = nil
    var dualRescuePending: Bool = false
    var dualHEICRescue: Bool = false
    var isLowLightScene: Bool = false
    var isEightXCapture: Bool = false

    var anchorHEIC: Data?
    var anchorRAW: Data?
    var anchorEVProd: Double?
    var dualRescueDNG: Data?
    var dualRescueHEIC: Data?
    var dualRescueEVProd: Double?
    var anchorPhoto: AVCapturePhoto?
    var dngFrames: [(data: Data, evBias: Float, exposureProduct: Double?)] = []
    var heicFrames: [(data: Data, evBias: Float, exposureProduct: Double?)] = []
    var rawKind: RawKind = .none
    var firstError: Error?
}

private struct CoordinatorBatchResult: @unchecked Sendable {
    let rawKind: RawKind
    let dngFrames: [(data: Data, evBias: Float, exposureProduct: Double?)]
    let heicFrames: [(data: Data, evBias: Float, exposureProduct: Double?)]
    let referencePhoto: AVCapturePhoto?
    let error: Error?
}

private final class PhotoCaptureCoordinator: NSObject, AVCapturePhotoCaptureDelegate {
    private let rawKind: RawKind
    private let evBiases: [Float]
    private let isAnchor: Bool
    private let completion: (CoordinatorBatchResult) -> Void

    private var dngFrames: [(data: Data, evBias: Float, exposureProduct: Double?)] = []
    private var heicFrames: [(data: Data, evBias: Float, exposureProduct: Double?)] = []
    private var referencePhoto: AVCapturePhoto?
    private var firstError: Error?

    init(
        rawKind: RawKind,
        evBiases: [Float],
        isAnchor: Bool,
        completion: @escaping (CoordinatorBatchResult) -> Void
    ) {
        self.rawKind = rawKind
        self.evBiases = evBiases
        self.isAnchor = isAnchor
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            firstError = error
            return
        }
        if isAnchor || referencePhoto == nil {
            referencePhoto = photo
        }
        let frameIndex = max(0, photo.sequenceCount - 1)
        let reqEV = frameIndex < evBiases.count ? evBiases[frameIndex] : (evBiases.first ?? 0.0)
        // Read ACTUAL captured ExposureTime * ISO from EXIF so clamped Night Sight brackets
        // never lie to Mertens deghosting about EV deltas!
        let exif = photo.metadata["{Exif}"] as? [String: Any]
        let expTime = (exif?["ExposureTime"] as? NSNumber)?.doubleValue
        let isoVal: Double? = {
            if let arr = exif?["ISOSpeedRatings"] as? [NSNumber], let first = arr.first { return first.doubleValue }
            return (exif?["ISOSpeedRatings"] as? NSNumber)?.doubleValue
        }()
        let prod: Double? = (expTime != nil && isoVal != nil && expTime! > 0 && isoVal! > 0) ? (expTime! * isoVal!) : nil
        guard let data = photo.fileDataRepresentation() else { return }
        if photo.isRawPhoto {
            dngFrames.append((data: data, evBias: reqEV, exposureProduct: prod))
        } else {
            heicFrames.append((data: data, evBias: reqEV, exposureProduct: prod))
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        // Return raw EXIF exposureProduct values so `finalizeCaptureFast` calibrates ALL chunks
        // together against a single nominal 0 EV reference frame!
        completion(CoordinatorBatchResult(
            rawKind: rawKind,
            dngFrames: dngFrames,
            heicFrames: heicFrames,
            referencePhoto: referencePhoto,
            error: error ?? firstError
        ))
    }
}
