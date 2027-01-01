import AVFoundation
import CoreGraphics
import CoreImage
import CoreLocation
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
    @Published public private(set) var activeSupportedMPs: [ResolutionPreset] = [.mp12, .mp24, .mp48]
    @Published public private(set) var zoomFactor: CGFloat = 1.0
    @Published public private(set) var displayZoomFactor: CGFloat = 1.0
    @Published public private(set) var isPortrait8xActive: Bool = false
    @Published public private(set) var isZoomLockedToOneX: Bool = false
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
    @Published public private(set) var aiRoutedEngineShort: String = ""
    @Published public private(set) var aiRoutedReasonText: String = ""
    @Published public private(set) var hasTorch: Bool = false
    @Published public private(set) var isTorchActive: Bool = false
    @Published public private(set) var lastCaptureBanner: String?
    @Published public private(set) var lastSavedAssetID: UUID?
    @Published public private(set) var focusIndicatorPoint: CGPoint?
    @Published public private(set) var isAEAFLocked: Bool = false
    @Published public private(set) var selfTimerCountdown: Int = 0
    @Published public private(set) var liveHistogram: [Float] = []
    @Published public private(set) var liveZebraImage: UIImage?
    @Published public private(set) var livePeakingImage: UIImage?
    @Published public private(set) var liveRollDegrees: Double = 0.0
    @Published public private(set) var liveIconRotationDegrees: Double = 0.0
    @Published public private(set) var liveFXOverlayImage: UIImage?
    @Published public private(set) var supportsSmartFramingOnActiveDevice: Bool = false
    @Published public private(set) var smartFramingRecommendationTag: String = ""
    @Published public private(set) var dynamicAspectRatiosAvailable: Bool = false
    @Published public var isSmartFramingEnabled: Bool = false

    nonisolated public let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.mindgrind.freshcam.session", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "com.mindgrind.freshcam.processing", qos: .userInitiated)
    nonisolated private let motionQueue = DispatchQueue(label: "com.mindgrind.freshcam.motion", qos: .utility)

    nonisolated(unsafe) private var videoInput: AVCaptureDeviceInput?
    nonisolated private let photoOutput = AVCapturePhotoOutput()
    nonisolated private let videoDataOutput = AVCaptureVideoDataOutput()
    nonisolated private let motionMeter = MotionMeter()
    nonisolated(unsafe) private let cameraControls = CameraControlBridge()
    nonisolated(unsafe) private var activeDevice: AVCaptureDevice?
    nonisolated(unsafe) private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    nonisolated(unsafe) private var previewRotationAngle: CGFloat = 90
    nonisolated(unsafe) private var activeMaxDimensions: CMVideoDimensions?
    nonisolated private let liveFXLock = NSLock()
    nonisolated(unsafe) private var currentLiveFXParams = LiveFXParams()
    nonisolated(unsafe) private var lastFXRenderTime: CFTimeInterval = 0
    nonisolated private let fxCIContext = CIContext(options: [.useSoftwareRenderer: false])
    nonisolated private let inFlightLock = NSLock()
    nonisolated(unsafe) private var inFlightDelegates: [Int64: PhotoCaptureCoordinator] = [:]

    nonisolated private func storeInFlightDelegate(_ coordinator: PhotoCaptureCoordinator, for uid: Int64) {
        inFlightLock.lock()
        inFlightDelegates[uid] = coordinator
        inFlightLock.unlock()
    }

    nonisolated private func removeInFlightDelegate(for uid: Int64) {
        inFlightLock.lock()
        inFlightDelegates.removeValue(forKey: uid)
        inFlightLock.unlock()
    }

    /// Receives live `videoRotationAngleForHorizonLevelPreview` from `CameraPreviewView`'s
    /// preview-layer-bound `RotationCoordinator` (since `previewLayer: nil` cannot compute it).
    public func updatePreviewRotationAngle(_ angle: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.previewRotationAngle = angle
            if let vConn = self.videoDataOutput.connection(with: .video),
               vConn.isVideoRotationAngleSupported(angle),
               abs(vConn.videoRotationAngle - angle) > 0.5 {
                vConn.videoRotationAngle = angle
            }
        }
    }
    private var activeMultiPhase: MultiPhaseCaptureState?
    private var hudTimer: Timer?
    private var startTask: Task<Void, Never>?
    private var focusDismissTask: Task<Void, Never>?
    private var selfTimerTask: Task<Void, Never>?
    private var lastHapticZoomStop: Int = -1
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)

    private let settings = SettingsManager.shared
    private let assetManager = PhotoAssetManager.shared
    private let diagnostics = CameraDiagnostics.shared
    private let hdrEngine = HDRMergeEngine()
    private let nightEngine = NightSightEngine()
    private let shalielieBridge = ShalielieBridge()

    private struct LiveFXParams: Sendable {
        var enabled: Bool = false
        var skinSmoothing: Float = 0.0
        var textureAdjust: Float = 0.0
        var grainIntensity: Float = 0.0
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
        startTask?.cancel()
        startTask = Task { [weak self] in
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
            guard !Task.isCancelled else { return }

            guard granted else {
                self.state = .unauthorized
                self.diagnostics.log(category: .cameraConfig, severity: .error, message: "Camera permission denied.")
                return
            }

            self.motionMeter.startGyro()
            self.motionMeter.startLevelUpdates()
            LocationProvider.shared.setEnabled(self.settings.sessionEnableGPS)
            self.cameraControls.onZoomChange = { [weak self] factor in
                // System zoom slider already mutates `device.videoZoomFactor`; only mirror UI state (zero feedback jitter!).
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.zoomFactor = factor
                    if let dev = self.activeCaptureDevice {
                        let disp = Self.computeDisplayZoom(device: dev, rawZoom: factor, teleNominalMultiplier: Self.teleNominalFactor(from: self.capabilityMatrix))
                        self.displayZoomFactor = disp
                        self.isPortrait8xActive = (dev.position != .front) && disp >= 6.0
                    }
                }
            }
            self.cameraControls.onExposureBiasChange = { [weak self] bias in
                // System exposure bias slider already mutates `device.exposureTargetBias`; only mirror UI state.
                Task { @MainActor [weak self] in self?.settings.sessionExposureEV = Double(bias) }
            }
            self.cameraControls.onManualFocusChange = { [weak self] pos in
                Task { @MainActor [weak self] in self?.setManualFocus(lensPosition: pos) }
            }
            self.installSessionObservers()
            self.state = .configuring
            let matrix = await Task.detached(priority: .userInitiated) {
                CameraCapabilityDetector.detectAll()
            }.value
            guard !Task.isCancelled else { return }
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
                    if self.settings.sessionHDRLabAIRouter {
                        let cap = self.capabilityMatrix?.physicalCapabilities[self.settings.sessionLens]
                        let isProRAWNow = (self.settings.sessionMode == .proRAW || self.settings.sessionRawFormat == .appleProRAW)
                        let d = AISceneRouter.route(
                            mode: self.settings.sessionMode,
                            lens: self.settings.sessionLens,
                            isZoomAtOne: abs(self.displayZoomFactor - 1.0) < 0.08,
                            isVirtualDevice: self.activeDeviceIsVirtual,
                            isProRAWActive: isProRAWNow,
                            hasBayerRAW: cap?.supportsBayerRAW ?? false,
                            supportsProRAW: cap?.supportsAppleProRAW ?? false,
                            scene: snap.scene,
                            motion: snap.motion,
                            thermal: thermal,
                            allowTopologySwitch: false
                        )
                        self.aiRoutedEngineShort = d.engine.shortLabel
                        self.aiRoutedReasonText = "\(d.engine.displayName) (\(d.engine.scoreOutOf100)/100) — \(d.plainEnglishReason)"
                    } else if !self.aiRoutedEngineShort.isEmpty {
                        self.aiRoutedEngineShort = ""
                        self.aiRoutedReasonText = ""
                    }
                    if let dev = self.activeCaptureDevice {
                        let newISO = dev.iso
                        let d = CMTimeGetSeconds(dev.exposureDuration)
                        let newDur = (d.isFinite && d > 0) ? d : self.liveExposureSeconds
                        self.liveISO = newISO
                        self.liveExposureSeconds = newDur

                        // Shutter-Priority (`Tv`) / ISO-Priority (`Sv`) closed-loop auto-balance via live exposureTargetOffset.
                        // Seed from live AE when `!isManualExposureActive` so first step never jumps from stale manual values (FC-BUG-0070).
                        let prio = self.settings.sessionExposurePriority
                        if self.supportsCustomExposure && !self.isCaptureBusy
                            && (self.isManualExposureActive || self.settings.sessionMode == .pro),
                           let next = MotionMeterMath.stepPriorityExposure(
                               priority: prio,
                               exposureTargetOffsetEV: dev.exposureTargetOffset,
                               currentDurationSeconds: self.isManualExposureActive ? self.manualShutterSeconds : newDur,
                               currentISO: self.isManualExposureActive ? self.manualISOValue : newISO,
                               minDurationSeconds: self.minSupportedExposureSeconds,
                               maxDurationSeconds: self.maxSupportedExposureSeconds,
                               minISO: self.minSupportedISO,
                               maxISO: self.maxSupportedISO
                           ) {
                            self.setManualExposure(durationSeconds: next.durationSeconds, iso: next.iso)
                        }
                    }

                    // Viewfinder aids (histogram, zebras, focus peaking, horizon level, icon rotation).
                    let wantZ = self.settings.sessionShowZebras
                    let wantP = self.settings.sessionShowFocusPeaking && self.isManualFocusActive
                    self.motionMeter.setViewfinderOverlayFlags(zebras: wantZ, focusPeaking: wantP)
                    let aid = self.motionMeter.aidSnapshot
                    if self.settings.sessionShowHistogram {
                        self.liveHistogram = aid.histogram
                    }
                    self.liveZebraImage = wantZ ? aid.zebraImage.map { UIImage(cgImage: $0) } : nil
                    self.livePeakingImage = wantP ? aid.peakingImage.map { UIImage(cgImage: $0) } : nil
                    if self.settings.sessionShowLevel {
                        self.liveRollDegrees = aid.rollDegrees
                    }
                    if self.settings.sessionRotateIcons {
                        self.liveIconRotationDegrees = aid.iconRotationDegrees
                    } else if self.liveIconRotationDegrees != 0 {
                        self.liveIconRotationDegrees = 0
                    }
                    self.syncLiveFXParams()
                    self.pollSmartFramingRecommendation()
                }
            }
        }
    }

    public func stop() {
        startTask?.cancel()
        startTask = nil
        focusDismissTask?.cancel()
        focusDismissTask = nil
        cancelSelfTimer()
        hudTimer?.invalidate()
        hudTimer = nil
        motionMeter.stopGyro()
        NotificationCenter.default.removeObserver(self)
        liveFXOverlayImage = nil
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    public func pauseSession() {
        cancelSelfTimer()
        motionMeter.stopGyro()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stopSmartFramingMonitor()
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    public func resumeSession() {
        switch state {
        case .ready, .idle:
            break
        default:
            return
        }
        motionMeter.startGyro()
        motionMeter.startLevelUpdates()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func installSessionObservers() {
        NotificationCenter.default.removeObserver(self)
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(self.subjectAreaChanged(_:)), name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(self.sessionWasInterrupted(_:)), name: AVCaptureSession.wasInterruptedNotification, object: session)
        nc.addObserver(self, selector: #selector(self.sessionInterruptionEnded(_:)), name: AVCaptureSession.interruptionEndedNotification, object: session)
        nc.addObserver(self, selector: #selector(self.sessionRuntimeError(_:)), name: AVCaptureSession.runtimeErrorNotification, object: session)
    }

    @objc nonisolated private func sessionWasInterrupted(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.cancelSelfTimer()
            if let orphanID = self.activeMultiPhase?.preallocatedAssetID {
                let orphanDir = AssetBundleLayout(assetID: orphanID, assetsContainerURL: self.assetManager.containerURL).rootDirectory
                try? FileManager.default.removeItem(at: orphanDir)
            }
            if self.activeMultiPhase != nil || self.isCaptureBusy {
                self.activeMultiPhase = nil
                self.state = .ready
            }
            self.lastCaptureBanner = "Camera paused (system interruption)"
            self.diagnostics.log(category: .cameraConfig, severity: .warning, message: "AVCaptureSession interrupted.")
        }
    }

    @objc nonisolated private func sessionInterruptionEnded(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lastCaptureBanner = nil
            self.resumeSession()
        }
    }

    @objc nonisolated private func sessionRuntimeError(_ notification: Notification) {
        let err = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
        let msg = err?.localizedDescription ?? "Unknown capture runtime error"
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.diagnostics.log(category: .captureError, severity: .error, message: "Session runtime error: \(msg)")
            if err?.code == AVError.Code.mediaServicesWereReset.rawValue {
                self.reconfigure(mode: self.settings.sessionMode, lens: self.settings.sessionLens, resolution: self.settings.sessionResolution)
            } else {
                self.resumeSession()
            }
        }
    }

    nonisolated private static func computeDisplayZoom(device: AVCaptureDevice, rawZoom: CGFloat, teleNominalMultiplier: CGFloat = 4.0) -> CGFloat {
        if device.isVirtualDevice {
            if #available(iOS 18.0, *) {
                return rawZoom * device.displayVideoZoomFactorMultiplier
            }
            let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
            if let oneX = switches.first, oneX > 0 {
                return rawZoom / oneX
            }
        } else if device.deviceType == .builtInTelephotoCamera {
            return rawZoom * teleNominalMultiplier
        } else if device.deviceType == .builtInUltraWideCamera && device.position == .back {
            return rawZoom * 0.5
        }
        return rawZoom
    }

    nonisolated private static func isZoomEffectively1x(device: AVCaptureDevice, rawZoom: CGFloat) -> Bool {
        abs(rawZoom - 1.0) < 0.02
    }

    nonisolated private static func teleNominalFactor(from matrix: HardwareCapabilityMatrix?) -> CGFloat {
        if let switches = matrix?.virtualBackDepthCapability?.switchOverZoomFactors,
           switches.count >= 2, switches[0] > 0 {
            return CGFloat(switches[1] / switches[0])
        }
        return 4.0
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
            skinSmoothing: skinVal,
            textureAdjust: texVal,
            grainIntensity: grainVal,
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

    public func reconfigure(mode: CaptureMode, lens: CameraLens, resolution: ResolutionPreset) {
        guard !isCaptureBusy else {
            lastCaptureBanner = "Wait for current capture to finish before switching."
            return
        }
        cancelSelfTimer()
        let rawPref = settings.sessionRawFormat
        let aspectPref = settings.sessionFrontAspectRatio
        let evPref = Float(settings.sessionExposureEV)
        let wbPref = settings.sessionWhiteBalance
        let mirrorFront = settings.sessionMirrorFront
        let hdrEnhancedPref = settings.sessionHDREnhancedEnabled
        let hdrEnhancedMethodPref = settings.sessionHDREnhancedMethod
        let hdrLabPref = settings.sessionHDRLabEnabled
        let hdrLabAIRouterPref = settings.sessionHDRLabAIRouter
        let hdrLabEnginePref = settings.sessionHDRLabEngine
        let nightInPortraitPref = settings.sessionNightInPortrait
        let lowLightNow = isLowLightDetected
        let smartFramingWant = isSmartFramingEnabled
        let teleMult = Self.teleNominalFactor(from: capabilityMatrix)
        let effectiveMode: CaptureMode = {
            if mode == .photo && rawPref == .appleProRAW { return .proRAW }
            if mode == .photo && rawPref == .bayerDNG { return .bayerRAW }
            return mode
        }()
        // Route explicit rear 48 MP Photo mode to physical Fusion lens so virtual triple camera doesn't downgrade it (FC-BUG-0057).
        let explicit48MPPhoto = (effectiveMode == .photo && resolution == .mp48 && !lens.isFront)
        // Keep virtual stereo depth intact for Portrait & default Photo; force physical lens when
        // Bayer RAW, explicit 48 MP, manual brackets, or explicit HDR+/Night toggles require it.
        let forcePhysicalForLab = explicit48MPPhoto || HardwareCapabilityMatrix.shouldForcePhysicalTopology(
            effectiveMode: effectiveMode,
            lens: lens,
            hdrLabEnabled: hdrLabPref,
            hdrLabAIRouterEnabled: hdrLabAIRouterPref,
            hdrLabEngine: hdrLabEnginePref,
            hdrEnhancedEnabled: hdrEnhancedPref,
            hdrEnhancedMethod: hdrEnhancedMethodPref,
            hdrToggle: settings.sessionHDRToggle,
            nightToggle: settings.sessionNightToggle,
            nightInPortraitEnabled: nightInPortraitPref,
            isLowLight: lowLightNow
        )
        let lockZoom1x = (effectiveMode == .bayerRAW || effectiveMode == .processZero)

        diagnostics.isLoggingEnabled = settings.defaults.enableDiagnosticsLogging
        focusDismissTask?.cancel()
        focusDismissTask = nil
        focusIndicatorPoint = nil
        isAEAFLocked = false
        settings.sessionTorchEnabled = false
        isTorchActive = false
        state = .configuring
        isZoomLockedToOneX = lockZoom1x

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stopSmartFramingMonitor()
            let targetDevice = self.resolveDevice(for: effectiveMode, lens: lens, resolution: resolution, forcePhysical: forcePhysicalForLab)
            guard let device = targetDevice else {
                Task { @MainActor [weak self] in
                    self?.state = .failed("Camera \(lens.displayLabel) unavailable on this device.")
                }
                return
            }
            self.motionMeter.reset()

            self.session.beginConfiguration()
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
            // Select depth-capable device format for BOTH `.portrait` AND `.photo` (not just `.portrait`!).
            let wantDepthTopology = !lockZoom1x && !forcePhysicalForLab && (effectiveMode == .portrait || effectiveMode == .photo)
            let needsDepth = wantDepthTopology && (device.isVirtualDevice || lens.isFront)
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
                if lockZoom1x || !device.isVirtualDevice {
                    device.videoZoomFactor = max(device.minAvailableVideoZoomFactor, 1.0)
                }
                let clampedEV = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, evPref))
                device.setExposureTargetBias(clampedEV, completionHandler: nil)
                self.applyWhiteBalanceLocked(device: device, setting: wbPref)
                device.unlockForConfiguration()
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Format lock failed: \(msg)")
                }
            }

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
                let angle = self.previewRotationAngle
                if vConn.isVideoRotationAngleSupported(angle) {
                    vConn.videoRotationAngle = angle
                }
                if vConn.isVideoMirroringSupported {
                    vConn.isVideoMirrored = lens.isFront && mirrorFront
                }
            }

            // ProRAW reconfigure order: clear mutually-exclusive depth/mattes/responsive/fast flags FIRST,
            // set maxPhotoDimensions SECOND, and ONLY THEN query isAppleProRAWSupported & enable ProRAW!
            let wantProRAWRequest = (effectiveMode == .proRAW)
                || (hdrLabPref
                    && !hdrLabAIRouterPref
                    && (hdrLabEnginePref == .appleProRAWPure || hdrLabEnginePref == .proRAWRescue)
                    && effectiveMode != .portrait
                    && effectiveMode != .bayerRAW
                    && effectiveMode != .processZero)
                || (!hdrLabPref
                    && !hdrLabAIRouterPref
                    && hdrEnhancedPref
                    && effectiveMode != .portrait
                    && effectiveMode != .bayerRAW
                    && effectiveMode != .processZero
                    && hdrEnhancedMethodPref == .proRAWTrueTone)
            self.photoOutput.maxPhotoQualityPrioritization = .quality
            if self.photoOutput.isPortraitEffectsMatteDeliverySupported {
                self.photoOutput.isPortraitEffectsMatteDeliveryEnabled = false
            }
            if self.photoOutput.isDepthDataDeliverySupported {
                self.photoOutput.isDepthDataDeliveryEnabled = false
            }
            self.photoOutput.enabledSemanticSegmentationMatteTypes = []
            if !wantProRAWRequest && self.photoOutput.isAppleProRAWEnabled {
                self.photoOutput.isAppleProRAWEnabled = false
            }
            if self.photoOutput.isResponsiveCaptureSupported {
                self.photoOutput.isResponsiveCaptureEnabled = !wantProRAWRequest
            }
            if self.photoOutput.isFastCapturePrioritizationSupported {
                self.photoOutput.isFastCapturePrioritizationEnabled = (!wantProRAWRequest && effectiveMode == .photo)
            }

            // Read LIVE activeFormat dimensions after lockForConfiguration so a failed lock can never crash maxPhotoDimensions (FC-BUG-0056).
            let liveFmt = device.activeFormat
            let supportedCM = liveFmt.supportedMaxPhotoDimensions
            let supportedPD = supportedCM.map { PhotoDimension(width: Int($0.width), height: Int($0.height)) }
            let hdrLabLock12 = (hdrLabPref && hdrLabEnginePref.requires12MP || hdrLabAIRouterPref)
                && (effectiveMode == .photo || effectiveMode == .hdrPlus || effectiveMode == .nightSight || effectiveMode == .portrait || effectiveMode == .proRAW)
            let hdrEnhancedLock12 = !hdrLabPref && hdrEnhancedPref
                && (effectiveMode == .photo || effectiveMode == .hdrPlus || effectiveMode == .nightSight || effectiveMode == .portrait)
            let effectiveResPreset: ResolutionPreset = (hdrLabLock12 || hdrEnhancedLock12)
                ? .mp12
                : ((wantProRAWRequest && resolution == .mp24)
                    ? (supportedPD.contains(where: { $0.megapixels >= 40.0 }) ? .mp48 : .mp12)
                    : resolution)
            let requireBayerCap = lockZoom1x || hdrLabLock12 || hdrEnhancedLock12 || ((effectiveMode == .hdrPlus || effectiveMode == .nightSight) && (resolution == .auto || resolution == .mp12))
            let chosenPD = HardwareCapabilityMatrix.resolveDimension(
                preset: effectiveResPreset,
                supported: supportedPD,
                requireBayerSafeCap: requireBayerCap
            )
            let chosenCM: CMVideoDimensions? = chosenPD.flatMap { pd in
                supportedCM.first { Int($0.width) == pd.width && Int($0.height) == pd.height }
            } ?? supportedCM.first

            var finalCM = chosenCM
            var finalPD = chosenPD
            if let cm = chosenCM {
                self.photoOutput.maxPhotoDimensions = cm
                self.activeMaxDimensions = cm
            }

            let wantProRAW = wantProRAWRequest && self.photoOutput.isAppleProRAWSupported
            if wantProRAW {
                self.photoOutput.isAppleProRAWEnabled = true
            }
            let wantDepth = !wantProRAW && !lockZoom1x && !explicit48MPPhoto && (effectiveMode == .portrait || effectiveMode == .photo) && (device.isVirtualDevice || lens.isFront)
            let mpOptions: [ResolutionPreset] = {
                if wantProRAW {
                    var list: [ResolutionPreset] = [.mp12]
                    if supportedPD.contains(where: { $0.megapixels >= 40.0 }) { list.append(.mp48) }
                    return list
                }
                if lockZoom1x || hdrLabLock12 || hdrEnhancedLock12 {
                    return [.mp12]
                }
                var list: [ResolutionPreset] = [.mp12]
                if supportedPD.contains(where: { $0.megapixels >= 15.0 && $0.megapixels < 20.0 }) { list.append(.mp18) }
                if supportedPD.contains(where: { $0.megapixels >= 20.0 }) { list.append(.mp24) }
                if supportedPD.contains(where: { $0.megapixels >= 40.0 }) { list.append(.mp48) }
                return list
            }()

            if wantDepth && self.photoOutput.isDepthDataDeliverySupported {
                self.photoOutput.isDepthDataDeliveryEnabled = true
                if self.photoOutput.isPortraitEffectsMatteDeliverySupported {
                    self.photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
                }
                self.photoOutput.enabledSemanticSegmentationMatteTypes = self.photoOutput.availableSemanticSegmentationMatteTypes
            } else if wantDepth && !wantProRAW {
                // On iPhone 15/16/17 Pro, 24/48 MP maxPhotoDimensions can hide stereo depth delivery; step down to 12 MP
                // ONLY if depth actually becomes supported, otherwise restore chosenCM so 24/48 MP isn't silently lost!
                if let safe12 = supportedCM
                    .filter({ Int($0.width) * Int($0.height) <= 14_000_000 })
                    .max(by: { (Int($0.width) * Int($0.height)) < (Int($1.width) * Int($1.height)) }) {
                    self.photoOutput.maxPhotoDimensions = safe12
                    if self.photoOutput.isDepthDataDeliverySupported {
                        self.activeMaxDimensions = safe12
                        finalCM = safe12
                        finalPD = PhotoDimension(width: Int(safe12.width), height: Int(safe12.height))
                        self.photoOutput.isDepthDataDeliveryEnabled = true
                        if self.photoOutput.isPortraitEffectsMatteDeliverySupported {
                            self.photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
                        }
                        self.photoOutput.enabledSemanticSegmentationMatteTypes = self.photoOutput.availableSemanticSegmentationMatteTypes
                    } else if let cm = chosenCM {
                        self.photoOutput.maxPhotoDimensions = cm
                        self.activeMaxDimensions = cm
                    }
                }
            }

            // Register hardware Camera Control sliders on iPhone 16 / 17 Pro Max (iOS 18+).
            self.cameraControls.configure(session: self.session, device: device, queue: self.sessionQueue, lockZoom1x: lockZoom1x)

            self.session.commitConfiguration()

            if device.isVirtualDevice && !lens.isFront {
                let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
                let targetZoom: CGFloat
                switch lens {
                case .ultraWide: targetZoom = device.minAvailableVideoZoomFactor
                case .main: targetZoom = switches.first ?? 2.0
                case .telephoto: targetZoom = switches.count >= 2 ? switches[1] : (switches.last ?? 4.0)
                case .front: targetZoom = 1.0
                }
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

            var hasDynRatios = false
            var hasSmartFrame = false
            if #available(iOS 26.0, *) {
                hasDynRatios = !liveFmt.supportedDynamicAspectRatios.isEmpty
                hasSmartFrame = liveFmt.isSmartFramingSupported
                if hasSmartFrame && smartFramingWant {
                    self.startSmartFramingMonitorIfSupported(device: device)
                }
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let isVirtual = device.isVirtualDevice
            let dimText: String = {
                if let pd = finalPD { return pd.formatted }
                if let cm = finalCM { return "\(cm.width)×\(cm.height)" }
                return "Auto"
            }()
            let currentZoom = device.videoZoomFactor
            let currentDispZoom = Self.computeDisplayZoom(device: device, rawZoom: currentZoom, teleNominalMultiplier: teleMult)
            let is8xNow = !lens.isFront && currentDispZoom >= 6.0
            let fmtMinISO = liveFmt.minISO
            let fmtMaxISO = liveFmt.maxISO
            let fmtMinDur = max(1e-6, CMTimeGetSeconds(liveFmt.minExposureDuration))
            let fmtMaxDur = max(fmtMinDur, CMTimeGetSeconds(liveFmt.maxExposureDuration))
            let customOK = !device.isVirtualDevice && device.isExposureModeSupported(.custom)
            let deviceHasTorch = device.hasTorch && !lens.isFront
            let curISO = device.iso
            let curDur = max(fmtMinDur, CMTimeGetSeconds(device.exposureDuration))
            let sensorRatio: Double = {
                if let cm = finalCM, cm.width > 0, cm.height > 0 {
                    return Double(min(cm.width, cm.height)) / Double(max(cm.width, cm.height))
                }
                return 3.0 / 4.0
            }()
            let snapProRAWEnabled = self.photoOutput.isAppleProRAWEnabled
            let snapProRAWSupported = self.photoOutput.isAppleProRAWSupported
            let snapRawFmtCount = self.photoOutput.availableRawPhotoPixelFormatTypes.count
            let snapDepthEnabled = self.photoOutput.isDepthDataDeliveryEnabled
            let snapMaxBracket = self.photoOutput.maxBracketedCapturePhotoCount
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeDeviceIsVirtual = isVirtual
                self.activeCaptureDevice = device
                self.activeDimensionLabel = dimText
                self.activeSupportedMPs = mpOptions
                self.activeSensorAspectRatio = sensorRatio
                self.zoomFactor = currentZoom
                self.displayZoomFactor = currentDispZoom
                self.isPortrait8xActive = is8xNow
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
                self.dynamicAspectRatiosAvailable = hasDynRatios
                self.supportsSmartFramingOnActiveDevice = hasSmartFrame
                if !hasSmartFrame { self.smartFramingRecommendationTag = "" }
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
                        "proRAWEnabled": "\(snapProRAWEnabled)",
                        "proRAWSupported": "\(snapProRAWSupported)",
                        "rawFmtCount": "\(snapRawFmtCount)",
                        "zoomLocked1x": "\(lockZoom1x)",
                        "depthEnabled": "\(snapDepthEnabled)",
                        "maxBracket": "\(snapMaxBracket)"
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
        let teleMult = Self.teleNominalFactor(from: capabilityMatrix)
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            let clamped = max(device.minAvailableVideoZoomFactor, min(device.maxAvailableVideoZoomFactor, factor))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                let disp = Self.computeDisplayZoom(device: device, rawZoom: clamped, teleNominalMultiplier: teleMult)
                let is8x = device.position != .front && disp >= 6.0
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.zoomFactor = clamped
                    self.displayZoomFactor = disp
                    self.isPortrait8xActive = is8x
                    // Subtle tactile tick when crossing optical stops (0.5×, 1×, 2×, 4×, 8×).
                    let bucket = Int((disp * 2.0).rounded())
                    if [1, 2, 4, 8, 16].contains(bucket) && bucket != self.lastHapticZoomStop {
                        self.lastHapticZoomStop = bucket
                        self.lightHaptic.impactOccurred()
                    } else if ![1, 2, 4, 8, 16].contains(bucket) {
                        self.lastHapticZoomStop = -1
                    }
                }
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Zoom lock failed: \(msg)")
                }
            }
        }
    }

    /// Sets optical-quality **8× (200mm)** zoom on virtual triple camera or 2× digital crop on physical 4× telephoto;
    /// Portrait uses hardware depth when within `supportedVideoZoomRangesForDepthDataDelivery`,
    /// seamlessly falling back to Depth Anything V2 + Vision neural depth inside the editor.
    public func setPortrait8xZoom() {
        let teleMult = Self.teleNominalFactor(from: capabilityMatrix)
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            let target: CGFloat
            if device.isVirtualDevice {
                let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
                let fourX = switches.count >= 2 ? switches[1] : (switches.last ?? 4.0)
                target = min(device.maxAvailableVideoZoomFactor, fourX * 2.0)
            } else {
                target = min(device.maxAvailableVideoZoomFactor, 2.0)
            }
            let clamped = max(device.minAvailableVideoZoomFactor, target)
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                let disp = Self.computeDisplayZoom(device: device, rawZoom: clamped, teleNominalMultiplier: teleMult)
                Task { @MainActor [weak self] in
                    self?.zoomFactor = clamped
                    self?.displayZoomFactor = disp
                    self?.isPortrait8xActive = true
                    self?.lastCaptureBanner = "8× (200mm) Portrait — AI Depth ready if outside Apple depth range"
                }
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "8x zoom lock failed: \(msg)")
                }
            }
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

    /// Switches back to native iPhone Camera continuous Auto Exposure (resets Tv/Sv priority too).
    public func setAutoExposure() {
        isManualExposureActive = false
        settings.sessionExposurePriority = .auto
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Auto exposure lock failed: \(msg)")
                }
            }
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
            let hwISO = min(max(clampedISO, fmt.minISO), fmt.maxISO)
            let legalRange = CMTimeRange(start: fmt.minExposureDuration, end: fmt.maxExposureDuration)
            let cmDur = CMTimeClampToRange(CMTimeMakeWithSeconds(dur, preferredTimescale: 1_000_000_000), range: legalRange)
            do {
                try device.lockForConfiguration()
                device.setExposureModeCustom(duration: cmDur, iso: hwISO, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Manual exposure lock failed: \(msg)")
                }
            }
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
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Auto focus lock failed: \(msg)")
                }
            }
        }
    }

    public func setManualFocus(lensPosition: Float) {
        let clamped = min(1.0, max(0.0, lensPosition))
        isManualFocusActive = true
        manualFocusPosition = clamped
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice, device.isLockingFocusWithCustomLensPositionSupported else { return }
            do {
                try device.lockForConfiguration()
                device.setFocusModeLocked(lensPosition: clamped, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Manual focus lock failed: \(msg)")
                }
            }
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
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "WB lock failed: \(msg)")
                }
            }
        }
    }

    nonisolated private func applyWhiteBalanceLocked(device: AVCaptureDevice, setting: AutoOrManual<Double>) {
        if setting.isAuto {
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        } else if device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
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
        isAEAFLocked = false
        lightHaptic.impactOccurred()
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
        focusDismissTask?.cancel()
        focusDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            if self?.isAEAFLocked == false {
                self?.focusIndicatorPoint = nil
            }
        }
    }

    public func lockAEAF(at devicePoint: CGPoint, uiPoint: CGPoint) {
        focusDismissTask?.cancel()
        focusDismissTask = nil
        focusIndicatorPoint = uiPoint
        isAEAFLocked = true
        mediumHaptic.impactOccurred()
        sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "AE/AF focus step failed: \(msg)")
                }
            }
            // Allow autofocus/autoexposure to converge on the tapped point before locking (FC-BUG-0079).
            let lockedDeviceID = device.uniqueID
            self.sessionQueue.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isAEAFLocked else { return }
                    self.sessionQueue.async { [weak self] in
                        guard let dev = self?.activeDevice, dev.uniqueID == lockedDeviceID else { return }
                        do {
                            try dev.lockForConfiguration()
                            if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                            if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                            dev.unlockForConfiguration()
                        } catch {}
                    }
                }
            }
        }
        lastCaptureBanner = "AE/AF Locked — tap preview to unlock"
    }

    @objc nonisolated private func subjectAreaChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self, !self.isAEAFLocked else { return }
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
        case .auto:
            target = supported.contains(.ratio3x4) ? .ratio3x4 : (supported.contains(.ratio4x3) ? .ratio4x3 : supported.first)
        }
        guard let chosen = target, supported.contains(chosen) else { return }
        let updatedRatio: Double? = {
            switch chosen {
            case .ratio1x1: return 1.0
            case .ratio3x4: return 3.0 / 4.0
            case .ratio4x3: return 4.0 / 3.0
            case .ratio9x16: return 9.0 / 16.0
            case .ratio16x9: return 16.0 / 9.0
            default: return nil
            }
        }()
        let targetDeviceID = device.uniqueID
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
                } else if let r = updatedRatio {
                    Task { @MainActor [weak self] in
                        guard let self, self.activeCaptureDevice?.uniqueID == targetDeviceID else { return }
                        self.activeSensorAspectRatio = r
                    }
                }
            }
            device.unlockForConfiguration()
        } catch {
            let msg = error.localizedDescription
            Task { @MainActor [weak self] in
                self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Dynamic aspect lock failed: \(msg)")
            }
        }
    }

    // MARK: - iOS 26+ Center Stage Smart Framing Monitor (FC-BUG-0061)

    public func toggleSmartFraming(_ enabled: Bool) {
        isSmartFramingEnabled = enabled
        sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice else { return }
            if enabled {
                self.startSmartFramingMonitorIfSupported(device: device)
            } else {
                self.stopSmartFramingMonitor()
            }
        }
        if !enabled { smartFramingRecommendationTag = "" }
    }

    nonisolated private func startSmartFramingMonitorIfSupported(device: AVCaptureDevice) {
        guard #available(iOS 26.0, *),
              device.activeFormat.isSmartFramingSupported,
              let monitor = device.smartFramingMonitor else { return }
        let supported = monitor.supportedFramings
        guard !supported.isEmpty else { return }
        monitor.enabledFramings = supported
        do {
            try monitor.startMonitoring()
        } catch {
            let msg = error.localizedDescription
            Task { @MainActor [weak self] in
                self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Smart Framing start failed: \(msg)")
            }
        }
    }

    nonisolated private func stopSmartFramingMonitor() {
        guard #available(iOS 26.0, *),
              let monitor = activeDevice?.smartFramingMonitor else { return }
        monitor.stopMonitoring()
    }

    private func pollSmartFramingRecommendation() {
        guard isSmartFramingEnabled, #available(iOS 26.0, *),
              let device = activeCaptureDevice,
              device.activeFormat.isSmartFramingSupported,
              let rec = device.smartFramingMonitor?.recommendedFraming else {
            if !smartFramingRecommendationTag.isEmpty { smartFramingRecommendationTag = "" }
            return
        }
        let ratioLabel: String = {
            switch rec.aspectRatio {
            case .ratio1x1: return "1:1"
            case .ratio3x4: return "3:4"
            case .ratio4x3: return "4:3"
            case .ratio9x16: return "9:16"
            case .ratio16x9: return "16:9"
            default: return "Auto"
            }
        }()
        smartFramingRecommendationTag = String(format: "%@ · %.1f×", ratioLabel, rec.zoomFactor)
    }

    public func applyRecommendedSmartFraming() {
        guard #available(iOS 26.0, *),
              let device = activeCaptureDevice,
              let rec = device.smartFramingMonitor?.recommendedFraming else { return }
        let targetAspect = rec.aspectRatio
        let targetZoom = CGFloat(rec.zoomFactor)
        let targetDeviceID = device.uniqueID
        sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice, device.uniqueID == targetDeviceID else { return }
            do {
                try device.lockForConfiguration()
                if device.activeFormat.supportedDynamicAspectRatios.contains(targetAspect) {
                    device.setDynamicAspectRatio(targetAspect) { [weak self] _, _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeCaptureDevice?.uniqueID == targetDeviceID else { return }
                            let r: Double? = {
                                switch targetAspect {
                                case .ratio1x1: return 1.0
                                case .ratio3x4: return 3.0 / 4.0
                                case .ratio4x3: return 4.0 / 3.0
                                case .ratio9x16: return 9.0 / 16.0
                                case .ratio16x9: return 16.0 / 9.0
                                default: return nil
                                }
                            }()
                            if let r { self.activeSensorAspectRatio = r }
                        }
                    }
                }
                let clamped = max(device.minAvailableVideoZoomFactor, min(device.maxAvailableVideoZoomFactor, targetZoom))
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                Task { @MainActor [weak self] in
                    guard let self, let activeDev = self.activeCaptureDevice, activeDev.uniqueID == targetDeviceID else { return }
                    let teleMult = Self.teleNominalFactor(from: self.capabilityMatrix)
                    self.zoomFactor = clamped
                    self.displayZoomFactor = Self.computeDisplayZoom(device: activeDev, rawZoom: clamped, teleNominalMultiplier: teleMult)
                }
            } catch {
                let msg = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Smart Framing apply failed: \(msg)")
                }
            }
        }
    }

    public func cancelSelfTimer() {
        selfTimerTask?.cancel()
        selfTimerTask = nil
        selfTimerCountdown = 0
    }

    public func capturePhoto(bypassTimer: Bool = false) {
        guard case .ready = state else { return }
        if !bypassTimer && selfTimerCountdown > 0 {
            cancelSelfTimer()
            lastCaptureBanner = "Timer cancelled"
            return
        }
        if !bypassTimer && settings.sessionSelfTimerSeconds > 0 {
            let secs = settings.sessionSelfTimerSeconds
            selfTimerCountdown = secs
            selfTimerTask?.cancel()
            selfTimerTask = Task { @MainActor [weak self] in
                guard let self else { return }
                for rem in stride(from: secs, through: 1, by: -1) {
                    self.selfTimerCountdown = rem
                    self.lightHaptic.impactOccurred()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled {
                        self.selfTimerCountdown = 0
                        return
                    }
                }
                self.selfTimerCountdown = 0
                self.capturePhoto(bypassTimer: true)
            }
            return
        }
        mediumHaptic.impactOccurred()
        let mode = settings.sessionMode
        let longExpMode = settings.sessionLongExposureMode
        let lens = settings.sessionLens
        let flashPref = settings.sessionFlash
        let rawPref = settings.sessionRawFormat
        let resChoice = settings.sessionResolution
        let hdrToggle = settings.sessionHDRToggle
        let aiHDREnabled = settings.sessionAIHDR
        let nightToggle = settings.sessionNightToggle
        let framePref = settings.sessionFrameCount
        let strategyPref = settings.sessionExposureStrategy
        let autoMerge = settings.sessionAutoMerge
        let manualEVMode = settings.sessionManualEVMode
        let manualEVs = settings.sessionManualEVOffsets
        let pinnedRefIdx = (manualEVMode && settings.sessionPinnedRefIndex >= 0) ? settings.sessionPinnedRefIndex : nil
        let exposureBiasEV = Float(settings.sessionExposureEV)
        let wbSetting = settings.sessionWhiteBalance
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
        let captureLocation = defaults.enableGPSTagging ? LocationProvider.shared.currentLocation : nil
        let thermal = CameraDiagnostics.currentThermalLevel()
        let lensCap = capabilityMatrix?.physicalCapabilities[lens]

        let effectiveMode: CaptureMode = {
            if mode == .photo && rawPref == .appleProRAW { return .proRAW }
            if mode == .photo && rawPref == .bayerDNG { return .bayerRAW }
            return mode
        }()
        let hdrLabAIRouterOn = settings.sessionHDRLabAIRouter
            && (effectiveMode == .photo || effectiveMode == .hdrPlus || effectiveMode == .nightSight || effectiveMode == .portrait || effectiveMode == .proRAW)
        let hdrLabAIFinishing = settings.sessionHDRLabAIFinishing
        let hdrLabDeconv = settings.sessionHDRLabOpticalDeconv
        let hdrLabSupersample = settings.sessionHDRLabSupersample48To24
        let hdrLabZeroSharpen = settings.sessionRawZeroSharpen
        let hdrLabOn = (settings.sessionHDRLabEnabled || hdrLabAIRouterOn)
            && (effectiveMode == .photo || effectiveMode == .hdrPlus || effectiveMode == .nightSight || effectiveMode == .portrait || effectiveMode == .proRAW)
        let hdrLabEngine = settings.sessionHDRLabEngine
        let hdrToneMapper = settings.sessionHDRToneMapper
        let proRAWLocalToneMap = settings.sessionProRAWLocalToneMap
        let nightInPortraitOn = settings.sessionNightInPortrait
            && effectiveMode == .portrait
            && motionSnap.scene.isLowLight
        let hdrEnhancedOn = !hdrLabOn && settings.sessionHDREnhancedEnabled
            && (effectiveMode == .photo || effectiveMode == .hdrPlus || effectiveMode == .nightSight || effectiveMode == .portrait)
        let hdrEnhancedMethod = settings.sessionHDREnhancedMethod

        let suppressForProPriority = (effectiveMode == .pro && settings.sessionExposurePriority != .auto)
        let wantsNight: Bool = {
            if effectiveMode == .processZero || (effectiveMode == .pro && (isManualExposureActive || suppressForProPriority)) { return false }
            if effectiveMode == .nightSight || nightInPortraitOn { return true }
            if hdrLabOn && !hdrLabAIRouterOn && hdrLabEngine == .appleSmartHDR { return false }
            switch nightToggle {
            case .on: return true
            case .off: return false
            case .auto: return motionSnap.scene.isLowLight
            }
        }()
        let wantsHDR: Bool = {
            if longExpMode != .off || effectiveMode == .processZero || wantsNight || (effectiveMode == .pro && (isManualExposureActive || suppressForProPriority)) { return false }
            if hdrLabOn { return hdrLabAIRouterOn ? true : (hdrLabEngine != .appleSmartHDR) }
            if hdrEnhancedOn || effectiveMode == .hdrPlus { return true }
            switch hdrToggle {
            case .on: return true
            case .off: return false
            case .auto:
                return motionSnap.scene.isBacklitPortrait
                    || motionSnap.scene.dynamicRangeStops >= 7.2
                    || motionSnap.scene.clippedHighlightFraction > 0.02
            }
        }()
        let captureIsManual = isManualExposureActive && supportsCustomExposure

        let bannerProgress: String = {
            if longExpMode != .off { return "Long Exp (\(longExpMode.displayLabel))…" }
            if hdrLabAIRouterOn { return "AI HDR (\(aiRoutedEngineShort.isEmpty ? "Routing" : aiRoutedEngineShort))…" }
            if hdrLabOn { return "HDR Lab (\(hdrLabEngine.shortLabel))…" }
            if nightInPortraitOn { return "Night Portrait capturing…" }
            if hdrEnhancedOn { return "HDR Enhanced (\(hdrEnhancedMethod.shortLabel))…" }
            if wantsNight { return "Night Sight capturing…" }
            if wantsHDR { return "HDR+ capturing…" }
            return "Capturing \(effectiveMode.displayName)…"
        }()
        state = .capturing(progressText: bannerProgress)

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

            var captureOriRaw: UInt32 = 1
            var captureAngleDeg: Double = Double(self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90)
            if let pConn = self.photoOutput.connection(with: .video) {
                let angle = self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
                if pConn.isVideoRotationAngleSupported(angle) {
                    pConn.videoRotationAngle = angle
                }
                captureAngleDeg = Double(pConn.videoRotationAngle)
                // Match live mirrored front selfie preview!
                if pConn.isVideoMirroringSupported {
                    pConn.isVideoMirrored = lens.isFront && mirrorFront
                }
                switch Int(pConn.videoRotationAngle.rounded()) {
                case 90: captureOriRaw = 6
                case 270: captureOriRaw = 8
                case 180: captureOriRaw = 3
                default: captureOriRaw = 1
                }
            }
            let previewAngleDeg = Double(self.previewRotationAngle)
            let isFrontMirroredNow = lens.isFront && mirrorFront
            let rotatedFaceBoxes = motionSnap.faces.map {
                MotionMeterMath.rotateNormalizedRect($0, fromAngleDegrees: previewAngleDeg, toAngleDegrees: captureAngleDeg, mirrored: isFrontMirroredNow)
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

            let bayerDimSafe = hdrLabOn || hdrEnhancedOn || nightInPortraitOn || (resChoice == .auto || resChoice == .mp12)
            let isZoomAtOne = Self.isZoomEffectively1x(device: device, rawZoom: device.videoZoomFactor)
            var useBayerForBracket = false

            var resolvedHDREnhancedMethod: HDRMethod? = nil
            var resolvedHDRLabEngineRaw: String? = nil
            var resolvedAIRouteReason: String? = nil
            var activeLabEngine = hdrLabEngine
            var captureBayerSamples = false
            var pendingProRAWRescueEV: Float? = nil
            var streamAssetID: UUID? = nil
            var streamBurstURL: URL? = nil

            if longExpMode != .off && !isProRAWActive && maxBracket >= 2 {
                useBayerForBracket = false
                let targetCount = isThermalCap ? min(4, max(2, maxBracket)) : 15
                plannedEVChunks.append(contentsOf: HDRLabMath.chunkBalanced(Array(repeating: Float(0.0), count: targetCount), maxChunk: maxBracket))
                stageTags.append("long_exp:\(longExpMode.rawValue)_\(targetCount)f")
            } else if hdrLabOn {
                if hdrLabAIRouterOn {
                    let decision = AISceneRouter.route(
                        mode: effectiveMode,
                        lens: lens,
                        isZoomAtOne: isZoomAtOne,
                        isVirtualDevice: device.isVirtualDevice,
                        isProRAWActive: isProRAWActive,
                        hasBayerRAW: bayerAvailable,
                        supportsProRAW: self.photoOutput.isAppleProRAWSupported,
                        scene: motionSnap.scene,
                        motion: motionSnap.motion,
                        thermal: thermal,
                        allowTopologySwitch: false
                    )
                    activeLabEngine = decision.engine
                    resolvedAIRouteReason = decision.reasonTag
                    stageTags.append("ai_route:\(decision.reasonTag)")
                } else if isProRAWActive && activeLabEngine != .appleProRAWPure && activeLabEngine != .proRAWRescue {
                    // Inside a ProRAW session, never leave a Bayer-only label on a single ProRAW capture.
                    activeLabEngine = .appleProRAWPure
                    stageTags.append("proraw_session_clamp")
                }
                useBayerForBracket = bayerAvailable && !device.isVirtualDevice && bayerDimSafe && isZoomAtOne
                    && activeLabEngine != .appleSmartHDR && activeLabEngine != .appleProRAWPure && activeLabEngine != .proRAWRescue
                resolvedHDRLabEngineRaw = activeLabEngine.rawValue
                stageTags.append("hdr_lab:\(activeLabEngine.shortLabel)")
                if activeLabEngine == .appleSmartHDR {
                    stageTags.append("smart_hdr_native")
                } else if activeLabEngine == .appleProRAWPure {
                    stageTags.append("proraw_pure_single")
                } else if activeLabEngine == .proRAWRescue {
                    if isProRAWActive && device.exposureMode == .continuousAutoExposure {
                        // Compute rescue bias RELATIVE to current viewfinder bias (FC-BUG-0063).
                        pendingProRAWRescueEV = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, exposureBiasEV - 2.5))
                        stageTags.append("proraw_seq_rescue")
                    } else if isProRAWActive {
                        stageTags.append("proraw_rescue_skipped_manual_ae")
                    } else {
                        stageTags.append("proraw_rescue_unavailable")
                    }
                } else if !isProRAWActive && maxBracket >= 2 {
                    let hasEmitter = motionSnap.scene.clippedHighlightFraction > 0.012 || motionSnap.scene.isBacklitPortrait
                    let rawBiases = activeLabEngine.plannedEVBiases(
                        isLowLight: motionSnap.scene.isLowLight,
                        hasBrightEmitter: hasEmitter,
                        maxBracket: maxBracket
                    )
                    var clampedBiases = rawBiases.map { max(device.minExposureTargetBias, min(device.maxExposureTargetBias, $0)) }
                    // Cap non-Bayer Indigo/MFSR to 6 frames up front (FC-BUG-0087) and enforce thermal caps (FC-BUG-0085).
                    if !useBayerForBracket && (activeLabEngine == .indigoUltraStack || activeLabEngine == .mfsrSuperRes15) {
                        clampedBiases = Array(clampedBiases.prefix(6))
                    }
                    if isThermalCap && clampedBiases.count > 3 {
                        clampedBiases = [clampedBiases.first!, 0.0, clampedBiases.last!]
                    }
                    plannedEVChunks.append(contentsOf: HDRLabMath.chunkBalanced(clampedBiases, maxChunk: maxBracket))
                    captureBayerSamples = useBayerForBracket
                    if activeLabEngine.streamsToDiskDuringCapture || clampedBiases.count >= 6 {
                        let aid = UUID()
                        let tmpBundle = AssetBundleLayout(assetID: aid, assetsContainerURL: self.assetManager.containerURL)
                        try? FileManager.default.createDirectory(at: tmpBundle.burstDirectory, withIntermediateDirectories: true)
                        streamAssetID = aid
                        streamBurstURL = tmpBundle.burstDirectory
                        stageTags.append("stream_disk")
                    }
                    stageTags.append("lab_ev:\(clampedBiases.count)f")
                    if useBayerForBracket { stageTags.append("bayer_cfa") }
                }
            } else if nightInPortraitOn && !isProRAWActive && maxBracket >= 2 {
                useBayerForBracket = bayerAvailable && !device.isVirtualDevice && bayerDimSafe && isZoomAtOne
                let rawCount = max(2, min(6, isThermalCap ? 3 : (maxBracket >= 4 ? 4 : maxBracket)))
                let rawBiases = Array(repeating: Float(0.0), count: rawCount)
                plannedEVChunks.append(contentsOf: HDRLabMath.chunkBalanced(rawBiases, maxChunk: maxBracket))
                if useBayerForBracket {
                    resolvedHDRLabEngineRaw = HDREngineProfile.googleHDRPlus.rawValue
                    captureBayerSamples = true
                    stageTags.append("night_portrait_bayer:\(rawCount)f")
                } else {
                    stageTags.append("night_portrait_ae:\(rawCount)f")
                }
            } else if hdrEnhancedOn {
                useBayerForBracket = bayerAvailable && !device.isVirtualDevice && bayerDimSafe && isZoomAtOne
                let isMoving = motionSnap.motion.classification == .fastAction || motionSnap.motion.classification == .movingSubject
                let picked: HDRMethod
                if hdrEnhancedMethod == .adaptiveTrueHDR {
                    let brightScene = motionSnap.scene.clippedHighlightFraction > 0.015 || motionSnap.scene.isBacklitPortrait
                    if isMoving && isProRAWActive {
                        picked = .proRAWTrueTone
                    } else if motionSnap.scene.isLowLight || motionSnap.scene.dynamicRangeStops >= 7.2 {
                        picked = .multiEVBayerStack
                    } else if brightScene {
                        picked = .dualRawSunRescue
                    } else {
                        picked = .dualRawSunRescue
                    }
                } else {
                    picked = hdrEnhancedMethod
                }
                resolvedHDREnhancedMethod = picked
                stageTags.append("hdr_enhanced:\(picked.rawValue)")

                if isMoving && hdrEnhancedMethod == .adaptiveTrueHDR && !isProRAWActive {
                    stageTags.append("tr_moving_single_fallback")
                } else if !isProRAWActive && maxBracket >= 2 && picked != .proRAWTrueTone {
                    var rawBiases: [Float]
                    if picked == .dualRawSunRescue {
                        let highlightEV: Float = motionSnap.scene.isLowLight ? -2.5 : -3.0
                        rawBiases = (motionSnap.scene.dynamicRangeStops >= 7.6 && maxBracket >= 3 && !isThermalCap)
                            ? [highlightEV, -1.2, 0.0]
                            : [highlightEV, 0.0]
                    } else {
                        if motionSnap.scene.isLowLight {
                            rawBiases = (motionSnap.scene.clippedHighlightFraction > 0.015 && !isThermalCap)
                                ? [-2.2, -0.8, 0.0, 0.0]
                                : Array(repeating: Float(0.0), count: isThermalCap ? 2 : 4)
                        } else {
                            rawBiases = (maxBracket >= 4 && !isThermalCap)
                                ? [-3.0, -1.2, 0.0, 1.2]
                                : [-2.8, 0.0, 1.2]
                        }
                    }
                    if isThermalCap && rawBiases.count > 2 {
                        rawBiases = [rawBiases.first!, 0.0]
                    }
                    let clampedBiases = rawBiases.map { max(device.minExposureTargetBias, min(device.maxExposureTargetBias, $0)) }
                    plannedEVChunks.append(contentsOf: HDRLabMath.chunkBalanced(clampedBiases, maxChunk: maxBracket))
                    stageTags.append("tr_ev:\(clampedBiases.count)f")
                } else if isProRAWActive {
                    stageTags.append("tr_proraw_single")
                }
            } else if !isProRAWActive && maxBracket >= 2 {
                // Include `.photo` when Photo mode forces physical topology for HDR+/Night (FC-BUG-0065).
                useBayerForBracket = bayerAvailable && !device.isVirtualDevice && bayerDimSafe && isZoomAtOne
                    && (effectiveMode == .bayerRAW || effectiveMode == .hdrPlus || effectiveMode == .nightSight || (effectiveMode == .photo && (wantsHDR || wantsNight)))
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
                        // Stream large Night Sight DNG bursts directly to disk to avoid ~300 MB Jetsam OOM (FC-BUG-0054).
                        if plan.frameCount >= 6 || useBayerForBracket {
                            let aid = UUID()
                            let tmpBundle = AssetBundleLayout(assetID: aid, assetsContainerURL: self.assetManager.containerURL)
                            try? FileManager.default.createDirectory(at: tmpBundle.burstDirectory, withIntermediateDirectories: true)
                            streamAssetID = aid
                            streamBurstURL = tmpBundle.burstDirectory
                            stageTags.append("stream_disk")
                        }
                        if device.isVirtualDevice || !device.isExposureModeSupported(.custom) {
                            plannedEVChunks.append(contentsOf: HDRLabMath.chunkBalanced(plan.evOffsets, maxChunk: maxBracket))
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
                        let aiCap = isThermalCap ? min(2, maxBracket) : (framePref.rawValue >= 2 ? min(framePref.rawValue, maxBracket) : maxBracket)
                        let clampedAll = ai.evBiases.map {
                            max(device.minExposureTargetBias, min(device.maxExposureTargetBias, $0))
                        }
                        let anchorIdx = max(0, min(clampedAll.count - 1, ai.pinnedMainIndex))
                        let rawBiases: [Float]
                        let safePin: Int
                        if clampedAll.count <= max(2, aiCap) {
                            rawBiases = clampedAll
                            safePin = anchorIdx
                        } else if aiCap <= 2 {
                            // Keep anchor (0.0 EV) + furthest extreme EV under thermal cap (FC-BUG-0066).
                            let anchorEV = clampedAll[anchorIdx]
                            let extremeIdx = clampedAll.indices.max(by: { abs(clampedAll[$0] - anchorEV) < abs(clampedAll[$1] - anchorEV) }) ?? 0
                            if extremeIdx < anchorIdx {
                                rawBiases = [clampedAll[extremeIdx], anchorEV]; safePin = 1
                            } else {
                                rawBiases = [anchorEV, clampedAll[extremeIdx]]; safePin = 0
                            }
                        } else {
                            rawBiases = Array(clampedAll.prefix(aiCap))
                            safePin = min(anchorIdx, max(0, rawBiases.count - 1))
                        }
                        plan = HDRCapturePlan(
                            strategy: .hybridExposureBracket,
                            evBiases: rawBiases,
                            frameCount: rawBiases.count,
                            rationale: "AI HDR \(ai.summaryTag)"
                        )
                        aiPin = safePin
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
                        plannedEVChunks.append(contentsOf: HDRLabMath.chunkBalanced(plan.evBiases, maxChunk: maxBracket))
                        stageTags.append("hdr:\(plan.evBiases.count)f")
                        if let pin = aiPin {
                            stageTags.append("ai_pin:\(pin)")
                        }
                    }
                }
            } else if isProRAWActive && (wantsHDR || wantsNight) {
                stageTags.append("proraw_single(apple_blocks_brackets)")
            }

            let needMultiFrame = !plannedEVChunks.isEmpty || nightManualSpec != nil || pendingProRAWRescueEV != nil
            let needAnchor = !needMultiFrame
                || effectiveMode == .portrait
                || (self.photoOutput.isDepthDataDeliveryEnabled && effectiveMode == .photo)
                || defaults.enableShalielieCompatibilityExport
                || (hdrLabOn && (activeLabEngine == .appleProRAWPure || activeLabEngine == .proRAWRescue))

            let resolvedWantsHDR = hdrLabOn ? (activeLabEngine != .appleSmartHDR) : wantsHDR
            let multiState = MultiPhaseCaptureState(
                effectiveMode: effectiveMode,
                lens: lens,
                wantsHDR: resolvedWantsHDR,
                wantsNight: wantsNight,
                useTrueRadianceHDR: hdrEnhancedOn,
                hdrMethodRaw: resolvedHDREnhancedMethod?.rawValue,
                hdrLabEngineRaw: resolvedHDRLabEngineRaw,
                hdrToneMapperRaw: (hdrLabOn || hdrEnhancedOn) ? hdrToneMapper.rawValue : (nightInPortraitOn && captureBayerSamples ? HDRToneMapperChoice.agxHDR60.rawValue : nil),
                proRAWLocalToneMap: (hdrLabOn && activeLabEngine == .appleProRAWPure) ? proRAWLocalToneMap : nil,
                captureOrientationRaw: captureOriRaw,
                useAISemanticFinishing: hdrLabAIFinishing,
                aiRouteReason: resolvedAIRouteReason,
                enableOpticalDeconv: hdrLabDeconv,
                supersample48To24: hdrLabSupersample,
                zeroArtificialSharpening: hdrLabZeroSharpen,
                captureBayerSamples: captureBayerSamples,
                pendingProRAWRescueEV: pendingProRAWRescueEV,
                preallocatedAssetID: streamAssetID,
                streamingBurstDirectory: streamBurstURL,
                useBayerForBracket: useBayerForBracket,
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
                exposureBiasEV: exposureBiasEV,
                whiteBalanceSetting: wbSetting,
                focusPositionHint: device.lensPosition,
                faceBoxes: rotatedFaceBoxes,
                aspectChoice: aspectPref,
                exportMode: exportMode,
                initialSkin: sessionSkin,
                initialTexture: sessionTex,
                initialGrain: sessionGrain,
                initialBokehIntensity: sessionBokehInt,
                initialAperture: sessionAperture,
                initialBokehProfile: sessionProfile,
                longExposureMode: longExpMode,
                captureLocation: captureLocation,
                defaults: defaults
            )

            Task { @MainActor [weak self] in
                self?.activeMultiPhase = multiState
                self?.dispatchNextPhase()
            }
        }
    }

    nonisolated private func canFirePhotoCapture() -> Bool {
        session.isRunning && (photoOutput.connection(with: .video)?.isActive == true)
    }

    private func dispatchNextPhase() {
        guard var st = activeMultiPhase else { return }

        if st.needAnchorPhase && !st.anchorDone {
            st.anchorDone = true
            activeMultiPhase = st
            state = .capturing(progressText: st.effectiveMode == .portrait ? "Capturing Depth & Native HEIC…" : "Capturing Reference…")

            sessionQueue.async { [weak self] in
                guard let self else { return }
                guard self.canFirePhotoCapture() else {
                    Task { @MainActor [weak self] in
                        self?.activeMultiPhase?.firstError = NSError(domain: "FinalCam.Capture", code: -10, userInfo: [NSLocalizedDescriptionKey: "Camera session paused or inactive."])
                        self?.activeMultiPhase?.pendingEVChunks.removeAll()
                        self?.activeMultiPhase?.nightManualSpec?.chunks.removeAll()
                        self?.activeMultiPhase?.pendingProRAWRescueEV = nil
                        self?.dispatchNextPhase()
                    }
                    return
                }
                let isLabProRAW = self.photoOutput.isAppleProRAWEnabled
                    && (st.hdrLabEngineRaw == HDREngineProfile.appleProRAWPure.rawValue || st.hdrLabEngineRaw == HDREngineProfile.proRAWRescue.rawValue)
                let includeDepth = self.photoOutput.isDepthDataDeliveryEnabled
                    && st.effectiveMode != .proRAW
                    && st.effectiveMode != .bayerRAW
                    && st.effectiveMode != .processZero
                    && !isLabProRAW
                let anchorMode: CaptureMode = {
                    if isLabProRAW { return .proRAW }
                    if st.hdrMethodRaw == HDRMethod.proRAWTrueTone.rawValue && self.photoOutput.isAppleProRAWEnabled {
                        return .proRAW
                    }
                    if st.effectiveMode == .proRAW || st.effectiveMode == .bayerRAW || st.effectiveMode == .processZero {
                        return st.effectiveMode
                    }
                    return .photo
                }()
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
                    self?.removeInFlightDelegate(for: uid)
                    Task { @MainActor [weak self] in
                        guard let self, var cur = self.activeMultiPhase else { return }
                        if cur.anchorHEIC == nil { cur.anchorHEIC = result.heicFrames.first?.data }
                        if cur.anchorRAW == nil { cur.anchorRAW = result.dngFrames.first?.data }
                        if cur.anchorPhoto == nil { cur.anchorPhoto = result.referencePhoto }
                        if cur.rawKind == .none { cur.rawKind = result.rawKind }
                        if cur.firstError == nil { cur.firstError = result.error }
                        self.activeMultiPhase = cur
                        self.dispatchNextPhase()
                    }
                }
                self.storeInFlightDelegate(coord, for: uid)
                self.photoOutput.capturePhoto(with: req.settings, delegate: coord)
            }
            return
        }

        if let rescueEV = st.pendingProRAWRescueEV {
            st.pendingProRAWRescueEV = nil
            activeMultiPhase = st
            state = .capturing(progressText: "ProRAW Rescue (-2.5 EV)…")
            let restoreEV = Float(settings.sessionExposureEV)

            sessionQueue.async { [weak self] in
                guard let self, let device = self.activeDevice else {
                    Task { @MainActor [weak self] in self?.dispatchNextPhase() }
                    return
                }
                let restoreBias: () -> Void = { [weak self] in
                    self?.sessionQueue.async { [weak self] in
                        guard let dev = self?.activeDevice, dev === device else { return }
                        do {
                            try dev.lockForConfiguration()
                            dev.setExposureTargetBias(max(dev.minExposureTargetBias, min(dev.maxExposureTargetBias, restoreEV)), completionHandler: nil)
                            dev.unlockForConfiguration()
                        } catch {
                            let msg = error.localizedDescription
                            Task { @MainActor [weak self] in
                                self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Rescue EV restore failed: \(msg)")
                            }
                        }
                    }
                }
                do {
                    try device.lockForConfiguration()
                    device.setExposureTargetBias(max(device.minExposureTargetBias, min(device.maxExposureTargetBias, rescueEV)), completionHandler: nil)
                    device.unlockForConfiguration()
                } catch {
                    let msg = error.localizedDescription
                    Task { @MainActor [weak self] in
                        self?.diagnostics.log(category: .cameraConfig, severity: .warning, message: "Rescue EV lock failed: \(msg)")
                        self?.dispatchNextPhase()
                    }
                    return
                }
                // Wait ~0.30s for AE pipeline to settle at -2.5 EV (Apple blocks ProRAW inside AVCapturePhotoBracketSettings!).
                self.sessionQueue.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                    guard let self else { return }
                    guard self.canFirePhotoCapture() else {
                        restoreBias()
                        Task { @MainActor [weak self] in self?.dispatchNextPhase() }
                        return
                    }
                    let req = RawCaptureEngine.makePhotoSettings(
                        mode: .proRAW,
                        output: self.photoOutput,
                        maxDimensions: self.activeMaxDimensions,
                        flashMode: .off,
                        includeDepthAndMattes: false,
                        isManualExposure: false
                    )
                    let uid = req.settings.uniqueID
                    let coord = PhotoCaptureCoordinator(rawKind: req.rawKind, evBiases: [rescueEV], isAnchor: false) { [weak self] result in
                        self?.removeInFlightDelegate(for: uid)
                        restoreBias()
                        Task { @MainActor [weak self] in
                            guard let self, var cur = self.activeMultiPhase else { return }
                            cur.dngFrames.append(contentsOf: result.dngFrames)
                            if cur.firstError == nil { cur.firstError = result.error }
                            self.activeMultiPhase = cur
                            self.dispatchNextPhase()
                        }
                    }
                    self.storeInFlightDelegate(coord, for: uid)
                    self.photoOutput.capturePhoto(with: req.settings, delegate: coord)
                }
            }
            return
        }

        if !st.pendingEVChunks.isEmpty {
            let chunkEVs = st.pendingEVChunks.removeFirst()
            activeMultiPhase = st
            let doneCount = st.streamedEntries.count + st.dngFrames.count + st.heicFrames.count
            state = .capturing(progressText: "\(st.wantsNight ? "Night AE" : (st.hdrLabEngineRaw == HDREngineProfile.indigoUltraStack.rawValue ? "Indigo Stack" : "HDR+")) (\(doneCount)f · \(chunkEVs.count)f)…")

            sessionQueue.async { [weak self] in
                guard let self else { return }
                guard self.canFirePhotoCapture() else {
                    Task { @MainActor [weak self] in
                        self?.activeMultiPhase?.pendingEVChunks.removeAll()
                        self?.dispatchNextPhase()
                    }
                    return
                }
                let safeDims: CMVideoDimensions? = st.useBayerForBracket ? nil : self.activeMaxDimensions
                guard let bracket = BurstCaptureController.makeAutoExposureBracketSettings(
                    output: self.photoOutput,
                    evBiases: chunkEVs,
                    useBayerRAW: st.useBayerForBracket,
                    maxDimensions: safeDims,
                    device: self.activeDevice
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
                    isAnchor: false,
                    captureBayerSamples: st.captureBayerSamples
                ) { [weak self] result in
                    self?.removeInFlightDelegate(for: uid)
                    Task { @MainActor [weak self] in
                        guard let self, var cur = self.activeMultiPhase else { return }
                        if let burstDir = cur.streamingBurstDirectory {
                            // Offload heavy 12 MP Bayer writes onto processingQueue so MainActor never stalls!
                            let startIdx = cur.streamedEntries.count
                            let refProd = cur.streamedRefExposureProduct
                            let refEV = cur.streamedRefEVBias
                            self.processingQueue.async { [weak self] in
                                var newEntries: [BurstManifest.FrameEntry] = []
                                var firstRaw: Data? = nil
                                var firstHeic: Data? = nil
                                var chosenRefProd = refProd
                                var chosenRefEV = refEV
                                for df in result.dngFrames {
                                    let idx = startIdx + newEntries.count
                                    let name = String(format: "frame_%02d.dng", idx)
                                    let url = burstDir.appendingPathComponent(name)
                                    try? df.data.write(to: url, options: [.atomic])
                                    if let bf = df.bayer {
                                        try? BayerDNGReader.saveBayerSidecar(bf, baseURL: url)
                                    }
                                    if firstRaw == nil { firstRaw = df.data }
                                    var calEV = df.evBias
                                    if let prod = df.exposureProduct, prod > 0 {
                                        if let rp = chosenRefProd, rp > 0 {
                                            calEV = chosenRefEV + Float(log2(prod / rp))
                                        } else {
                                            chosenRefProd = prod
                                            chosenRefEV = df.evBias
                                        }
                                    }
                                    newEntries.append(BurstManifest.FrameEntry(filename: name, evBias: calEV, isDNG: true))
                                }
                                for hf in result.heicFrames {
                                    let idx = startIdx + newEntries.count
                                    let name = String(format: "frame_%02d.heic", idx)
                                    let url = burstDir.appendingPathComponent(name)
                                    try? hf.data.write(to: url, options: [.atomic])
                                    if firstHeic == nil { firstHeic = hf.data }
                                    var calEV = hf.evBias
                                    if let prod = hf.exposureProduct, prod > 0 {
                                        if let rp = chosenRefProd, rp > 0 {
                                            calEV = chosenRefEV + Float(log2(prod / rp))
                                        } else {
                                            chosenRefProd = prod
                                            chosenRefEV = hf.evBias
                                        }
                                    }
                                    newEntries.append(BurstManifest.FrameEntry(filename: name, evBias: calEV, isDNG: false))
                                }
                                Task { @MainActor [weak self] in
                                    guard let self, var next = self.activeMultiPhase else { return }
                                    next.streamedEntries.append(contentsOf: newEntries)
                                    next.streamedCount += newEntries.count
                                    if next.anchorRAW == nil { next.anchorRAW = firstRaw }
                                    if next.anchorHEIC == nil { next.anchorHEIC = firstHeic }
                                    next.streamedRefExposureProduct = chosenRefProd
                                    next.streamedRefEVBias = chosenRefEV
                                    if next.rawKind == .none { next.rawKind = result.rawKind }
                                    if next.firstError == nil { next.firstError = result.error }
                                    if CameraDiagnostics.currentThermalLevel() == .critical { next.pendingEVChunks.removeAll() }
                                    self.activeMultiPhase = next
                                    self.dispatchNextPhase()
                                }
                            }
                            return
                        }
                        cur.dngFrames.append(contentsOf: result.dngFrames)
                        cur.heicFrames.append(contentsOf: result.heicFrames)
                        if cur.anchorRAW == nil { cur.anchorRAW = result.dngFrames.first?.data }
                        if cur.rawKind == .none { cur.rawKind = result.rawKind }
                        if cur.firstError == nil { cur.firstError = result.error }
                        if CameraDiagnostics.currentThermalLevel() == .critical { cur.pendingEVChunks.removeAll() }
                        self.activeMultiPhase = cur
                        self.dispatchNextPhase()
                    }
                }
                self.storeInFlightDelegate(coord, for: uid)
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
            let doneCount = st.streamedEntries.count + st.dngFrames.count + st.heicFrames.count
            state = .capturing(progressText: "Night Sight (\(doneCount)f captured)…")

            sessionQueue.async { [weak self] in
                guard let self, let device = self.activeDevice, self.canFirePhotoCapture() else {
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
                    maxDimensions: safeDims,
                    maxHandheldShutterSeconds: max(nightSpec.duration, 1.0 / 15.0)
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
                    isAnchor: false,
                    captureBayerSamples: st.captureBayerSamples
                ) { [weak self] result in
                    self?.removeInFlightDelegate(for: uid)
                    Task { @MainActor [weak self] in
                        guard let self, var cur = self.activeMultiPhase else { return }
                        if let burstDir = cur.streamingBurstDirectory {
                            let startIdx = cur.streamedEntries.count
                            let refProd = cur.streamedRefExposureProduct
                            let refEV = cur.streamedRefEVBias
                            self.processingQueue.async { [weak self] in
                                var newEntries: [BurstManifest.FrameEntry] = []
                                var firstRaw: Data? = nil
                                var firstHeic: Data? = nil
                                var chosenRefProd = refProd
                                var chosenRefEV = refEV
                                for df in result.dngFrames {
                                    let idx = startIdx + newEntries.count
                                    let name = String(format: "frame_%02d.dng", idx)
                                    let url = burstDir.appendingPathComponent(name)
                                    try? df.data.write(to: url, options: [.atomic])
                                    if let bf = df.bayer { try? BayerDNGReader.saveBayerSidecar(bf, baseURL: url) }
                                    if firstRaw == nil { firstRaw = df.data }
                                    var calEV = df.evBias
                                    if let prod = df.exposureProduct, prod > 0 {
                                        if let rp = chosenRefProd, rp > 0 {
                                            calEV = chosenRefEV + Float(log2(prod / rp))
                                        } else {
                                            chosenRefProd = prod; chosenRefEV = df.evBias
                                        }
                                    }
                                    newEntries.append(BurstManifest.FrameEntry(filename: name, evBias: calEV, isDNG: true))
                                }
                                for hf in result.heicFrames {
                                    let idx = startIdx + newEntries.count
                                    let name = String(format: "frame_%02d.heic", idx)
                                    let url = burstDir.appendingPathComponent(name)
                                    try? hf.data.write(to: url, options: [.atomic])
                                    if firstHeic == nil { firstHeic = hf.data }
                                    var calEV = hf.evBias
                                    if let prod = hf.exposureProduct, prod > 0 {
                                        if let rp = chosenRefProd, rp > 0 {
                                            calEV = chosenRefEV + Float(log2(prod / rp))
                                        } else {
                                            chosenRefProd = prod; chosenRefEV = hf.evBias
                                        }
                                    }
                                    newEntries.append(BurstManifest.FrameEntry(filename: name, evBias: calEV, isDNG: false))
                                }
                                Task { @MainActor [weak self] in
                                    guard let self, var next = self.activeMultiPhase else { return }
                                    next.streamedEntries.append(contentsOf: newEntries)
                                    next.streamedCount += newEntries.count
                                    if next.anchorRAW == nil { next.anchorRAW = firstRaw }
                                    if next.anchorHEIC == nil { next.anchorHEIC = firstHeic }
                                    next.streamedRefExposureProduct = chosenRefProd
                                    next.streamedRefEVBias = chosenRefEV
                                    if next.rawKind == .none { next.rawKind = result.rawKind }
                                    if next.firstError == nil { next.firstError = result.error }
                                    if CameraDiagnostics.currentThermalLevel() == .critical { next.nightManualSpec?.chunks.removeAll() }
                                    self.activeMultiPhase = next
                                    self.dispatchNextPhase()
                                }
                            }
                            return
                        }
                        cur.dngFrames.append(contentsOf: result.dngFrames)
                        cur.heicFrames.append(contentsOf: result.heicFrames)
                        if cur.anchorRAW == nil { cur.anchorRAW = result.dngFrames.first?.data }
                        if cur.rawKind == .none { cur.rawKind = result.rawKind }
                        if cur.firstError == nil { cur.firstError = result.error }
                        if CameraDiagnostics.currentThermalLevel() == .critical { cur.nightManualSpec?.chunks.removeAll() }
                        self.activeMultiPhase = cur
                        self.dispatchNextPhase()
                    }
                }
                self.storeInFlightDelegate(coord, for: uid)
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
        if st.anchorHEIC == nil && st.anchorRAW == nil && st.dngFrames.isEmpty && st.heicFrames.isEmpty && st.streamedEntries.isEmpty {
            if let orphanID = st.preallocatedAssetID {
                let orphanDir = AssetBundleLayout(assetID: orphanID, assetsContainerURL: assetManager.containerURL).rootDirectory
                try? FileManager.default.removeItem(at: orphanDir)
            }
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
        let hasStreamedBurst = !st.streamedEntries.isEmpty
        let hasProRAWRescuePair = (st.hdrLabEngineRaw == HDREngineProfile.proRAWRescue.rawValue) && st.anchorRAW != nil && !st.dngFrames.isEmpty
        let hasMultiBurst = (hasStreamedBurst || (st.dngFrames.count + st.heicFrames.count) >= 2)
            && (st.wantsHDR || st.wantsNight || (st.hdrLabEngineRaw != nil && st.hdrLabEngineRaw != HDREngineProfile.appleSmartHDR.rawValue))
        let hasSingleProRAWEnhanced = st.useTrueRadianceHDR && !hasMultiBurst && st.anchorRAW != nil
        let hasSingleLabProRAW = st.hdrLabEngineRaw == HDREngineProfile.appleProRAWPure.rawValue && st.anchorRAW != nil

        processingQueue.async { [weak self] in
            guard let self else { return }
            let assetID = st.preallocatedAssetID ?? UUID()
            let bundle = AssetBundleLayout(assetID: assetID, assetsContainerURL: vaultURL)
            try? FileManager.default.createDirectory(at: bundle.auxDirectory, withIntermediateDirectories: true)

            var stages = st.stageTags
            // Prefer nominal 0 EV frame (not .first which can be -2.0 EV) when anchorHEIC is absent.
            let nominalHEIC = st.heicFrames.min(by: { abs($0.evBias) < abs($1.evBias) })?.data
            var originalHEIC = st.anchorHEIC ?? nominalHEIC
            // Keep untouched native HEIC bytes when Styles 3 export is enabled; PhotoKit sets `PHAssetCreationRequest.location` cleanly.
            if st.defaults.enableGPSTagging, !st.defaults.enableShalielieCompatibilityExport, let origD = originalHEIC {
                originalHEIC = LocationProvider.embeddingGPS(into: origD, location: st.captureLocation)
            }
            let rawData = st.anchorRAW ?? st.dngFrames.first?.data
            if originalHEIC == nil, let raw = rawData,
               let previewCG = self.hdrEngine.decodeLinearRAW(dngData: raw, draftMode: false, maxLongEdge: 4032, linear: false) {
                let rawProps = CGImageSourceCreateWithData(raw as CFData, nil)
                    .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
                originalHEIC = MetadataPreservationManager.encodeHEIC(cgImage: previewCG, quality: 0.94, baseProperties: rawProps, stripSpatialAux: true)
            }
            guard let finalOriginalHEIC = originalHEIC else {
                if st.preallocatedAssetID != nil {
                    try? FileManager.default.removeItem(at: bundle.rootDirectory)
                }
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
                Task { @MainActor [weak self] in
                    self?.diagnostics.log(
                        category: .cameraConfig,
                        message: "Capture aux summary (\(st.effectiveMode.displayName) \(st.lens.displayLabel))",
                        details: [
                            "hasPhoto": "\(st.anchorPhoto != nil)",
                            "depthSource": auxSummary.depthSource.rawValue,
                            "portraitMatte": "\(auxSummary.hasPortraitEffectsMatte)",
                            "semanticMattes": auxSummary.savedSemanticMattes.joined(separator: ",")
                        ]
                    )
                }
            }

            let auxInspect = MetadataPreservationManager.inspectAuxiliaryData(in: finalOriginalHEIC)
            var croppedBase: Data?
            if !hasMultiBurst, let ratio = targetRatio, let upCG = HDRMergeEngine.decodeUprightData(finalOriginalHEIC, maxLongEdge: 8064) {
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
            let effectiveBaseInspect = croppedBase.flatMap { MetadataPreservationManager.inspectAuxiliaryData(in: $0) } ?? auxInspect

            // Save burst frames with global cross-chunk EV calibration anchored to the nominal 0 EV frame!
            var savedManifest: BurstManifest?
            var longExpMergedCount: Int? = nil
            // Handheld Long Exposure merge (`waterCrowdAvg` / `lightTrailsMax`) when requested!
            if st.longExposureMode != .off && st.heicFrames.count >= 2 {
                let longEng = HandheldLongExposureEngine()
                if let leRes = longEng.merge(frames: st.heicFrames.map(\.data), mode: st.longExposureMode, maxLongEdge: 3024) {
                    let leCropped = MetadataPreservationManager.cropToAspectRatio(leRes.image, portraitRatio: targetRatio)
                    let leProps = MetadataPreservationManager.sanitizedCIProperties(
                        from: auxInspect?.properties,
                        pixelWidth: leCropped.width,
                        pixelHeight: leCropped.height
                    )
                    if let leHEIC = MetadataPreservationManager.encodeHEIC(cgImage: leCropped, quality: 0.95, baseProperties: leProps, stripSpatialAux: true) {
                        croppedBase = st.defaults.enableGPSTagging
                            ? LocationProvider.embeddingGPS(into: leHEIC, location: st.captureLocation)
                            : leHEIC
                        longExpMergedCount = leRes.framesMerged
                        stages.append("long_exp_merged(\(leRes.framesMerged)f,\(leRes.framesRejected)rej)")
                    }
                }
            } else if hasStreamedBurst {
                let manifest = BurstManifest(
                    frames: st.streamedEntries,
                    isNightMode: st.wantsNight,
                    isoEstimate: st.isoHint,
                    hdrStrength: hdrStrength,
                    pinnedReferenceIndex: st.pinnedReferenceIndex,
                    targetPortraitAspectRatio: targetRatio,
                    faceBoxes: st.faceBoxes,
                    useTrueRadianceHDR: false,
                    hdrMethodRaw: nil,
                    hdrLabEngineRaw: st.hdrLabEngineRaw,
                    hdrToneMapperRaw: st.hdrToneMapperRaw,
                    proRAWLocalToneMap: nil,
                    captureOrientationRaw: st.captureOrientationRaw,
                    useAISemanticFinishing: st.useAISemanticFinishing,
                    aiRouteReason: st.aiRouteReason,
                    enableOpticalDeconv: st.enableOpticalDeconv,
                    supersample48To24: st.supersample48To24,
                    zeroArtificialSharpening: st.zeroArtificialSharpening,
                    isMerged: false
                )
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let d = try? enc.encode(manifest), (try? d.write(to: bundle.burstManifestURL, options: [.atomic])) != nil {
                    savedManifest = manifest
                }
                stages.append(st.autoMergeAfterCapture ? "queued_bg_stream_merge" : "deferred_stream_merge")
            } else if hasProRAWRescuePair, let primaryRaw = st.anchorRAW {
                var pair: [(data: Data, evBias: Float)] = [(primaryRaw, 0.0)]
                if let rescueRaw = st.dngFrames.first { pair.append((rescueRaw.data, rescueRaw.evBias)) }
                savedManifest = try? PhotoAssetManager.saveBurstFrames(
                    bundle: bundle,
                    dngFrames: pair,
                    heicFrames: [],
                    isNightMode: st.wantsNight,
                    isoEstimate: st.isoHint,
                    hdrStrength: hdrStrength,
                    pinnedReferenceIndex: 0,
                    targetPortraitAspectRatio: targetRatio,
                    faceBoxes: st.faceBoxes,
                    hdrLabEngineRaw: st.hdrLabEngineRaw,
                    hdrToneMapperRaw: st.hdrToneMapperRaw,
                    captureOrientationRaw: st.captureOrientationRaw,
                    useAISemanticFinishing: st.useAISemanticFinishing,
                    aiRouteReason: st.aiRouteReason,
                    enableOpticalDeconv: st.enableOpticalDeconv,
                    supersample48To24: st.supersample48To24,
                    zeroArtificialSharpening: st.zeroArtificialSharpening,
                    isMerged: false
                )
                stages.append(st.autoMergeAfterCapture ? "queued_proraw_rescue" : "deferred_proraw_rescue")
            } else if hasMultiBurst || hasSingleProRAWEnhanced || hasSingleLabProRAW {
                let isSingleRaw = hasSingleProRAWEnhanced || hasSingleLabProRAW
                let calDNGs: [(data: Data, evBias: Float)] = {
                    if isSingleRaw, let raw = st.anchorRAW { return [(raw, 0.0)] }
                    return Self.calibrateFramesAcrossChunks(st.dngFrames)
                }()
                let calHEICs: [(data: Data, evBias: Float)] = isSingleRaw ? [] : Self.calibrateFramesAcrossChunks(st.heicFrames)
                let matchedBayers: [BayerDNGReader.RawBayerFrame] = {
                    guard !isSingleRaw, !st.dngFrames.isEmpty, st.dngFrames.allSatisfy({ $0.bayer != nil }) else { return [] }
                    return st.dngFrames.compactMap { $0.bayer }
                }()
                savedManifest = try? PhotoAssetManager.saveBurstFrames(
                    bundle: bundle,
                    dngFrames: calDNGs,
                    heicFrames: calHEICs,
                    bayerFrames: matchedBayers,
                    isNightMode: st.wantsNight,
                    isoEstimate: st.isoHint,
                    hdrStrength: hdrStrength,
                    pinnedReferenceIndex: st.pinnedReferenceIndex,
                    targetPortraitAspectRatio: targetRatio,
                    faceBoxes: st.faceBoxes,
                    useTrueRadianceHDR: st.useTrueRadianceHDR,
                    hdrMethodRaw: st.hdrMethodRaw,
                    hdrLabEngineRaw: st.hdrLabEngineRaw,
                    hdrToneMapperRaw: st.hdrToneMapperRaw,
                    proRAWLocalToneMap: st.proRAWLocalToneMap,
                    captureOrientationRaw: st.captureOrientationRaw,
                    useAISemanticFinishing: st.useAISemanticFinishing,
                    aiRouteReason: st.aiRouteReason,
                    enableOpticalDeconv: st.enableOpticalDeconv,
                    supersample48To24: st.supersample48To24,
                    zeroArtificialSharpening: st.zeroArtificialSharpening,
                    isMerged: false
                )
                stages.append(st.autoMergeAfterCapture ? "queued_bg_merge" : "deferred_merge_battery_saver")
            }

            let fileProps: [CFString: Any]? = CGImageSourceCreateWithData((croppedBase ?? finalOriginalHEIC) as CFData, nil)
                .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            let encodedOri: Int = (fileProps?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let dims: PhotoDimension = {
                if let p = fileProps,
                   let rawW = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                   let rawH = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue {
                    let swapped = (encodedOri >= 5 && encodedOri <= 8)
                    return PhotoDimension(width: swapped ? rawH : rawW, height: swapped ? rawW : rawH)
                }
                return PhotoDimension(width: 0, height: 0)
            }()
            let exifDict = fileProps?[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let metaFocal = (exifDict?[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue ?? st.lens.nominalFocalLengthMM
            let metaFocal35 = (exifDict?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue ?? st.lens.nominalFocalLengthMM
            let metaExpTime = (exifDict?[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue ?? st.exposureHint
            let metaISO: Double = {
                if let arr = exifDict?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = arr.first { return first.doubleValue }
                return (exifDict?[kCGImagePropertyExifISOSpeedRatings] as? NSNumber)?.doubleValue ?? st.isoHint
            }()
            let metaBias = (exifDict?[kCGImagePropertyExifExposureBiasValue] as? NSNumber)?.doubleValue ?? Double(st.exposureBiasEV)
            let metaWBKelvin: Double? = !st.whiteBalanceSetting.isAuto ? st.whiteBalanceSetting.manualValue : nil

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
                    initialRecipe.applyBokehStyle(st.initialBokehProfile)
                    if !st.initialBokehIntensity.isAuto { initialRecipe.bokehIntensity = st.initialBokehIntensity.manualValue }
                    if !st.initialAperture.isAuto { initialRecipe.simulatedApertureFStop = st.initialAperture.manualValue }
                }
            }

            let totalBurst = max(1, st.streamedCount + st.dngFrames.count + st.heicFrames.count + (hasProRAWRescuePair ? 1 : 0))
            let meta = CaptureMetadataRecord(
                assetID: assetID,
                mode: st.wantsNight ? .nightSight : (st.wantsHDR ? .hdrPlus : st.effectiveMode),
                lens: st.lens,
                deviceModel: CameraDiagnostics.hardwareIdentifier(),
                focalLengthMM: metaFocal,
                equivalentFocalLength35mm: metaFocal35,
                physicalApertureFNumber: st.lens.nominalPhysicalAperture,
                exposureTimeSeconds: metaExpTime,
                iso: metaISO,
                exposureBiasEV: metaBias,
                whiteBalanceTempK: metaWBKelvin,
                focusPosition: st.focusPositionHint,
                orientation: encodedOri,
                colorSpaceName: "Display P3",
                pixelDimensions: dims,
                rawKind: st.rawKind,
                hasHDRGainMap: (effectiveBaseInspect?.hasHDRGainMap ?? false) || (effectiveBaseInspect?.hasISOGainMap ?? false),
                depthSource: auxSummary.depthSource,
                hasPortraitEffectsMatte: auxSummary.hasPortraitEffectsMatte,
                capturedSemanticMattes: auxSummary.savedSemanticMattes,
                burstFramesCaptured: totalBurst,
                burstFramesMerged: longExpMergedCount ?? (hasMultiBurst ? 0 : 1),
                burstFramesRejected: 0,
                appliedStages: stages,
                alignmentMeanResidual: nil,
                estimatedSNRBoostDB: nil,
                captureDurationMS: captureMS,
                processingDurationMS: 0,
                shalielieExportSummary: nil
            )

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
                                self.lastCaptureBanner = "Merge failed: \(err.localizedDescription) (saving original)"
                                self.handleAutoExportAfterCapture(saved: saved, st: st, bundle: bundle, rawData: rawData, isMergedNow: false)
                            }
                        }
                        return
                    } else {
                        let fmtLabel: String = {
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

                    // For single-frame or deferred-merge captures, handle Styles 3 / Photos export now.
                    self.handleAutoExportAfterCapture(saved: saved, st: st, bundle: bundle, rawData: rawData, isMergedNow: false)
                } catch {
                    if st.preallocatedAssetID != nil {
                        try? FileManager.default.removeItem(at: bundle.rootDirectory)
                    }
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
        let isPureRAWCapture = (st.effectiveMode == .proRAW || st.effectiveMode == .bayerRAW || st.effectiveMode == .processZero || st.hdrLabEngineRaw == HDREngineProfile.appleProRAWPure.rawValue || st.hdrLabEngineRaw == HDREngineProfile.proRAWRescue.rawValue)
        let wantStyles3 = !isPureRAWCapture && (
            st.defaults.enableShalielieCompatibilityExport
                || st.exportMode == .styles3Native
                || st.exportMode == .styles3TextureOnly
                || st.exportMode == .styles3ExperimentalMerged
        )
        guard wantStyles3 || st.defaults.saveCopyToPhotosLibrary else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            var compatReady = false
            var usedHybridGraft = false
            // Always fetch the live asset record; abort if user deleted the photo mid-merge (FC-BUG-0071).
            guard var currentRecord = self.assetManager.assets.first(where: { $0.id == saved.id }) else { return }

            if wantStyles3 {
                do {
                    let hasMergedBase = isMergedNow && FileManager.default.fileExists(atPath: bundle.processedBaseURL.path)
                    var graftedOutcome: ShalielieBridge.ExportOutcome? = nil
                    if hasMergedBase && st.exportMode != .styles3TextureOnly {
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
                    let compat: ShalielieBridge.ExportOutcome
                    if let g = graftedOutcome {
                        compat = g
                    } else {
                        let isMergedExport = (st.exportMode == .styles3ExperimentalMerged && hasMergedBase)
                        var sourceForPatch = isMergedExport ? bundle.processedBaseURL : bundle.originalImageURL
                        var tempNoDepthURL: URL? = nil
                        defer { if let tmp = tempNoDepthURL { try? FileManager.default.removeItem(at: tmp) } }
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
                            allowContainerConversion: isMergedExport || st.exportMode == .styles3TextureOnly,
                            allowExperimentalPeopleEstimation: st.defaults.allowExperimentalEstimatedPeopleForShalielie
                        )
                    }
                    compatReady = true
                    currentRecord.hasShalielieCompatCopy = true
                    let m = currentRecord.metadata
                    currentRecord.metadata = CaptureMetadataRecord(
                        assetID: m.assetID, capturedAt: m.capturedAt, mode: m.mode, lens: m.lens,
                        deviceModel: m.deviceModel, focalLengthMM: m.focalLengthMM,
                        equivalentFocalLength35mm: m.equivalentFocalLength35mm,
                        physicalApertureFNumber: m.physicalApertureFNumber,
                        exposureTimeSeconds: m.exposureTimeSeconds, iso: m.iso,
                        exposureBiasEV: m.exposureBiasEV,
                        whiteBalanceTempK: m.whiteBalanceTempK, whiteBalanceTint: m.whiteBalanceTint,
                        focusPosition: m.focusPosition,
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
                        shalielieExportSummary: "\(compat.mode)\(usedHybridGraft ? " [Hybrid]" : "")\(compat.usedContainerConversion ? " [SDR wrap]" : "") · skin:\(compat.hasSkinMatte) portrait:\(compat.hasPortraitMatte): \(compat.textureSummary)"
                    )
                    try? self.assetManager.updateRecord(currentRecord)
                } catch {
                    self.diagnostics.log(category: .shalielie, severity: .warning, message: "Styles 3 patch skipped: \(error.localizedDescription)")
                }
            }

            if st.defaults.saveCopyToPhotosLibrary,
               self.assetManager.assets.contains(where: { $0.id == saved.id }) {
                let hasMerged = FileManager.default.fileExists(atPath: bundle.processedBaseURL.path)
                let exportURL: URL
                var exportRAW: URL? = nil
                switch st.exportMode {
                case .styles3Native, .styles3TextureOnly, .styles3ExperimentalMerged:
                    // Honor compatReady across all Styles 3 modes so Texture Only & fallback Native exports aren't dropped (FC-BUG-0058).
                    exportURL = compatReady ? bundle.photosCompatExportURL : (hasMerged ? bundle.processedBaseURL : bundle.originalImageURL)
                case .mergedHDR:
                    exportURL = hasMerged ? bundle.processedBaseURL : bundle.originalImageURL
                case .heicAndRAW:
                    exportURL = hasMerged ? bundle.processedBaseURL : bundle.originalImageURL
                    exportRAW = rawData != nil ? bundle.originalRAWURL : nil
                }
                // Only attach companion .DNG for pure RAW captures or explicit HEIC+RAW export mode.
                if (isPureRAWCapture || st.exportMode == .heicAndRAW) && rawData != nil {
                    exportRAW = bundle.originalRAWURL
                }
                do {
                    try await self.assetManager.exportToPhotosLibrary(
                        fileURL: exportURL,
                        rawURL: exportRAW,
                        location: st.captureLocation,
                        creationDate: currentRecord.metadata.capturedAt
                    )
                    var banner = (self.lastCaptureBanner ?? "Saved") + " · Photos ✓"
                    if wantStyles3 && compatReady && hasMerged && !usedHybridGraft && st.exportMode == .styles3Native {
                        banner += " (anchor)"
                    }
                    if st.defaults.autoDeleteAfterExport && !currentRecord.hasPendingBurstMerge && (!wantStyles3 || compatReady) {
                        self.assetManager.deleteAsset(saved.id)
                        banner += " (Removed from Vault)"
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
        _ frames: [(data: Data, evBias: Float, exposureProduct: Double?, bayer: BayerDNGReader.RawBayerFrame?)]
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

    nonisolated private func resolveDevice(for effectiveMode: CaptureMode, lens: CameraLens, resolution: ResolutionPreset = .auto, forcePhysical: Bool = false) -> AVCaptureDevice? {
        if lens.isFront {
            let td = CameraCapabilityDetector.findDevice(type: .builtInTrueDepthCamera, position: .front)
            let uw = CameraCapabilityDetector.findDevice(type: .builtInUltraWideCamera, position: .front)
            let wide = CameraCapabilityDetector.findDevice(type: .builtInWideAngleCamera, position: .front)
            // Prefer front UltraWide Center Stage (18 MP / Dynamic Aspect / Smart Framing) when explicitly requested (FC-BUG-0061).
            if resolution == .mp18, let uw {
                return uw
            }
            // On iOS 27, `.builtInTrueDepthCamera` can be virtual or silently ignore custom Shutter/ISO;
            // route non-depth modes (`Pro`, `Night`, `RAW`, `Zero`, or forced physical Lab/Night-Portrait) to `.builtInWideAngleCamera` first.
            if forcePhysical || effectiveMode == .pro || effectiveMode == .nightSight || effectiveMode == .bayerRAW || effectiveMode == .processZero {
                return wide ?? uw ?? td
            }
            return td ?? uw ?? wide
        }
        if !forcePhysical && effectiveMode.prefersVirtualDepthTopology {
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

        // Downscale preview buffer to <= 480 px long edge BEFORE filtering/segmentation (FC-BUG-0080).
        var ci = CIImage(cvPixelBuffer: pb)
        let fxLongest = max(ci.extent.width, ci.extent.height)
        if fxLongest > 480.0 {
            let s = 480.0 / fxLongest
            ci = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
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
        if fx.textureAdjust > 0.03 {
            ci = ci.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: Double(fx.textureAdjust) * 0.55])
        } else if fx.textureAdjust < -0.03 {
            // CISharpenLuminance only accepts non-negative sharpness; use mild noise reduction for negative texture softness.
            ci = ci.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": Double(-fx.textureAdjust) * 0.025,
                "inputSharpness": 0.25
            ])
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
            // CIRandomGenerator emits uniform RGBA [0,1] including random alpha; produce properly
            // premultiplied RGBA (RGB = a * noise, A = a) for CISoftLightBlendMode so preview never blows out!
            let gAlpha = Double(fx.grainIntensity) * 0.28
            let grain = noise
                .cropped(to: ci.extent)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0, kCIInputContrastKey: 1.0])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: gAlpha, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: gAlpha, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: gAlpha, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: gAlpha)
                ])
            ci = grain.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: ci])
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
    let useTrueRadianceHDR: Bool
    let hdrMethodRaw: String?
    let hdrLabEngineRaw: String?
    let hdrToneMapperRaw: String?
    let proRAWLocalToneMap: Double?
    let captureOrientationRaw: UInt32
    let useAISemanticFinishing: Bool
    let aiRouteReason: String?
    let enableOpticalDeconv: Bool
    let supersample48To24: Bool
    let zeroArtificialSharpening: Bool
    let captureBayerSamples: Bool
    var pendingProRAWRescueEV: Float?
    let preallocatedAssetID: UUID?
    let streamingBurstDirectory: URL?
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
    let exposureBiasEV: Float
    let whiteBalanceSetting: AutoOrManual<Double>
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
    let longExposureMode: LongExposureMode
    let captureLocation: CLLocation?
    let defaults: CameraSettingsProfile

    var anchorHEIC: Data?
    var anchorRAW: Data?
    var anchorPhoto: AVCapturePhoto?
    var dngFrames: [(data: Data, evBias: Float, exposureProduct: Double?, bayer: BayerDNGReader.RawBayerFrame?)] = []
    var heicFrames: [(data: Data, evBias: Float, exposureProduct: Double?)] = []
    var streamedEntries: [BurstManifest.FrameEntry] = []
    var streamedCount: Int = 0
    var streamedRefExposureProduct: Double? = nil
    var streamedRefEVBias: Float = 0.0
    var rawKind: RawKind = .none
    var firstError: Error?
}

private struct CoordinatorBatchResult: @unchecked Sendable {
    let rawKind: RawKind
    let dngFrames: [(data: Data, evBias: Float, exposureProduct: Double?, bayer: BayerDNGReader.RawBayerFrame?)]
    let heicFrames: [(data: Data, evBias: Float, exposureProduct: Double?)]
    let referencePhoto: AVCapturePhoto?
    let error: Error?
}

private final class PhotoCaptureCoordinator: NSObject, AVCapturePhotoCaptureDelegate {
    private let rawKind: RawKind
    private let evBiases: [Float]
    private let isAnchor: Bool
    private let captureBayerSamples: Bool
    private let completion: (CoordinatorBatchResult) -> Void

    private var dngFrames: [(data: Data, evBias: Float, exposureProduct: Double?, bayer: BayerDNGReader.RawBayerFrame?)] = []
    private var heicFrames: [(data: Data, evBias: Float, exposureProduct: Double?)] = []
    private var referencePhoto: AVCapturePhoto?
    private var firstError: Error?

    init(
        rawKind: RawKind,
        evBiases: [Float],
        isAnchor: Bool,
        captureBayerSamples: Bool = false,
        completion: @escaping (CoordinatorBatchResult) -> Void
    ) {
        self.rawKind = rawKind
        self.evBiases = evBiases
        self.isAnchor = isAnchor
        self.captureBayerSamples = captureBayerSamples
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
        // Read exact exposure bias from `photo.bracketSettings` when present instead of relying on sequenceCount (FC-BUG-0076).
        let frameIndex = max(0, photo.sequenceCount - 1)
        let reqEV: Float = {
            if let ae = photo.bracketSettings as? AVCaptureAutoExposureBracketedStillImageSettings {
                return ae.exposureTargetBias
            }
            return frameIndex < evBiases.count ? evBiases[frameIndex] : (evBiases.first ?? 0.0)
        }()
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
            let bayer = captureBayerSamples ? BayerDNGReader.extractBayer(from: photo, dngData: data) : nil
            dngFrames.append((data: data, evBias: reqEV, exposureProduct: prod, bayer: bayer))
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
