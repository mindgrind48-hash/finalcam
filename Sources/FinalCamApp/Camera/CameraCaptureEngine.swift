import AVFoundation
import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import UIKit

/// Core AVFoundation camera capture engine (v3):
/// - Uses `AVCaptureDevice.RotationCoordinator` (iOS 17+) for upright captures & depth/mattes (fixes 90° bugs).
/// - Decouples `HDR+` and `Night` toggles so they work across **Photo, Portrait, RAW, and ProRAW** modes.
/// - Two-Phase Hybrid Capture: Phase 1 captures untouched native HEIC + real Depth/Portrait/Semantic mattes
///   (enabling **BOTH** Portrait Blur AND Apple Photos iOS 27 Styles 3 Texture/Soft Skin!),
///   Phase 2 captures REAL multi-exposure EV brackets (or manual shutter+EV Night Sight sequences, 2–12 frames).
/// - Uses `CIRAWFilter`-calibrated Display P3 merging (`HDRMergeEngine` v3) — zero uncalibrated sensor-RGB casts.
/// - Drives live resolution (`12/24/48MP`), back+front aspect ratio, manual WB Kelvin, EV bias, and real-time FX preview.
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
    @Published public private(set) var isBacklitDetected: Bool = false
    @Published public private(set) var isLowLightDetected: Bool = false
    @Published public private(set) var currentMotionClass: MotionClass = .handheldSteady
    @Published public private(set) var isThermalConstrained: Bool = false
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
    }

    public override init() {
        super.init()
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
                    let thermal = CameraDiagnostics.currentThermalLevel()
                    self.isThermalConstrained = (thermal == .serious || thermal == .critical)
                    self.syncLiveFXParams()
                }
            }
        }
    }

    public func stop() {
        hudTimer?.invalidate()
        hudTimer = nil
        motionMeter.stopGyro()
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
        let hasFX = settings.sessionLiveFX && (skinVal > 0.02 || abs(texVal) > 0.03 || grainVal > 0.02)
        currentLiveFXParams = LiveFXParams(
            enabled: hasFX,
            exposureEV: Float(settings.sessionExposureEV),
            skinSmoothing: skinVal,
            textureAdjust: texVal,
            grainIntensity: grainVal,
            wbKelvin: settings.sessionWhiteBalance.isAuto ? nil : Float(settings.sessionWhiteBalance.manualValue),
            isFrontMirrored: settings.sessionLens.isFront
        )
        if !hasFX && liveFXOverlayImage != nil {
            liveFXOverlayImage = nil
        }
    }

    public func reconfigure(mode: CaptureMode, lens: CameraLens, resolution: ResolutionPreset) {
        guard activeMultiPhase == nil else { return }
        let rawPref = settings.sessionRawFormat
        let aspectPref = settings.sessionFrontAspectRatio
        let evPref = Float(settings.sessionExposureEV)
        let wbPref = settings.sessionWhiteBalance
        diagnostics.isLoggingEnabled = settings.defaults.enableDiagnosticsLogging
        state = .configuring

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let targetDevice = self.resolveDevice(for: mode, lens: lens)
            guard let device = targetDevice else {
                Task { @MainActor [weak self] in
                    self?.state = .failed("Camera \(lens.displayLabel) unavailable on this device.")
                }
                return
            }

            self.session.beginConfiguration()
            self.session.sessionPreset = .photo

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

            let bestFmt = CameraCapabilityDetector.bestPhotoFormat(for: device)
            do {
                try device.lockForConfiguration()
                device.activeFormat = bestFmt
                device.isSubjectAreaChangeMonitoringEnabled = true
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = true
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

            // Always apply live video orientation for accurate MotionMeter & live FX preview!
            if let vConn = self.videoDataOutput.connection(with: .video) {
                let angle = self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
                if vConn.isVideoRotationAngleSupported(angle) {
                    vConn.videoRotationAngle = angle
                }
                if vConn.isVideoMirroringSupported {
                    vConn.isVideoMirrored = lens.isFront
                }
            }

            self.photoOutput.maxPhotoQualityPrioritization = (mode == .processZero) ? .balanced : .quality

            if self.photoOutput.isResponsiveCaptureSupported {
                self.photoOutput.isResponsiveCaptureEnabled = true
            }
            if self.photoOutput.isFastCapturePrioritizationSupported && mode == .photo {
                self.photoOutput.isFastCapturePrioritizationEnabled = true
            }

            let wantProRAW = ((mode == .proRAW) || (mode == .photo && rawPref == .appleProRAW)) && self.photoOutput.isAppleProRAWSupported
            self.photoOutput.isAppleProRAWEnabled = wantProRAW

            let supportedCM = bestFmt.supportedMaxPhotoDimensions
            let supportedPD = supportedCM.map { PhotoDimension(width: Int($0.width), height: Int($0.height)) }
            let mpOptions: [ResolutionPreset] = {
                var list: [ResolutionPreset] = [.mp12]
                if supportedPD.contains(where: { $0.megapixels >= 20.0 }) { list.append(.mp24) }
                if supportedPD.contains(where: { $0.megapixels >= 40.0 }) { list.append(.mp48) }
                return list
            }()

            // At 24MP / 48MP in HDR+/Night, keep full resolution and use calibrated HEIC EV brackets
            // so we never trigger unsupported 48MP Bayer bracket exceptions on iPhone sensors.
            let requireBayerCap = (mode == .hdrPlus || mode == .nightSight) && (resolution == .auto || resolution == .mp12)
            let chosenPD = HardwareCapabilityMatrix.resolveDimension(
                preset: resolution,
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

            // Keep depth + Portrait + semantic mattes enabled on BOTH Photo and Portrait (when not ProRAW).
            let wantDepth = !wantProRAW && (mode == .portrait || mode == .photo || mode == .hdrPlus || mode == .nightSight)
            if wantDepth && self.photoOutput.isDepthDataDeliverySupported {
                self.photoOutput.isDepthDataDeliveryEnabled = true
                if self.photoOutput.isPortraitEffectsMatteDeliverySupported {
                    self.photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
                }
                self.photoOutput.enabledSemanticSegmentationMatteTypes = self.photoOutput.availableSemanticSegmentationMatteTypes
            } else if self.photoOutput.isDepthDataDeliverySupported {
                self.photoOutput.isDepthDataDeliveryEnabled = false
            }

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

            // Apply iOS 26+ dynamic aspect ratio on BOTH front and back cameras where supported!
            self.applyDynamicAspectRatioInternal(device: device, choice: aspectPref)

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let isVirtual = device.isVirtualDevice
            let dimText = chosenPD?.formatted ?? "Auto"
            let currentZoom = device.videoZoomFactor
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeDeviceIsVirtual = isVirtual
                self.activeCaptureDevice = device
                self.activeDimensionLabel = dimText
                self.activeSupportedMPs = mpOptions
                self.zoomFactor = currentZoom
                self.state = .ready
                self.diagnostics.log(
                    category: .cameraSwitch,
                    message: "Configured \(mode.displayName) on \(lens.displayLabel) (\(device.localizedName)).",
                    details: [
                        "virtual": "\(isVirtual)",
                        "maxDimensions": dimText,
                        "proRAWEnabled": "\(wantProRAW)",
                        "depthEnabled": "\(self.photoOutput.isDepthDataDeliveryEnabled)",
                        "maxBracket": "\(self.photoOutput.maxBracketedCapturePhotoCount)",
                        "responsive": "\(self.photoOutput.isResponsiveCaptureEnabled)"
                    ]
                )
            }
        }
    }

    public func setZoom(_ factor: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            let clamped = max(device.minAvailableVideoZoomFactor, min(device.maxAvailableVideoZoomFactor, factor))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                Task { @MainActor [weak self] in
                    self?.zoomFactor = clamped
                }
            } catch {}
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

    public func focus(at devicePoint: CGPoint, uiPoint: CGPoint) {
        focusIndicatorPoint = uiPoint
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.autoExpose) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {}
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self?.focusIndicatorPoint = nil
        }
    }

    /// Works on **BOTH Back and Front cameras** (iOS 26+ dynamic aspect ratio where supported;
    /// falls back cleanly to lossless centered upright crop + live viewfinder frame mask).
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
        let nightToggle = settings.sessionNightToggle
        let framePref = settings.sessionFrameCount
        let strategyPref = settings.sessionExposureStrategy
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

        let effectiveMode: CaptureMode
        if mode == .photo && rawPref == .appleProRAW {
            effectiveMode = .proRAW
        } else if mode == .photo && rawPref == .bayerDNG {
            effectiveMode = .bayerRAW
        } else {
            effectiveMode = mode
        }

        // Evaluate independent HDR+ & Night toggles across ALL modes (Photo, Portrait, RAW, ProRAW)!
        let wantsNight: Bool = {
            if effectiveMode == .processZero { return false }
            if effectiveMode == .nightSight { return true }
            switch nightToggle {
            case .on: return true
            case .off: return false
            case .auto: return motionSnap.scene.isLowLight
            }
        }()
        let wantsHDR: Bool = {
            if effectiveMode == .processZero || wantsNight { return false }
            if effectiveMode == .hdrPlus { return true }
            switch hdrToggle {
            case .on: return true
            case .off: return false
            case .auto:
                return motionSnap.scene.isBacklitPortrait
                    || motionSnap.scene.dynamicRangeStops > 4.2
                    || motionSnap.scene.clippedHighlightFraction > 0.02
            }
        }()

        state = .capturing(progressText: wantsNight ? "Night Sight capturing…" : (wantsHDR ? "HDR+ capturing…" : "Capturing \(effectiveMode.displayName)…"))

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = self.activeDevice else {
                Task { @MainActor [weak self] in
                    self?.state = .ready
                    self?.lastCaptureBanner = "Camera unavailable; try switching lens."
                }
                return
            }

            // Always apply horizon-level capture rotation angle before taking a shot!
            if let pConn = self.photoOutput.connection(with: .video) {
                let angle = self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
                if pConn.isVideoRotationAngleSupported(angle) {
                    pConn.videoRotationAngle = angle
                }
                // Keep front capture un-mirrored by default so Shalielie PeopleDetection & text stay intact.
                if pConn.isVideoMirroringSupported {
                    pConn.isVideoMirrored = false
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
            let isProRAWActive = self.photoOutput.isAppleProRAWEnabled || effectiveMode == .proRAW

            // Decide multi-frame plan (for Photo, Portrait, RAW, HDR+, Night Sight — NOT ProRAW which Apple blocks).
            var plannedEVChunks: [[Float]] = []
            var nightManualSpec: (duration: Double, iso: Float, chunks: [Int], evOffsets: [Float])? = nil
            var stageTags: [String] = [effectiveMode.rawValue]
            // Only use Bayer RAW brackets at <=12MP (Apple sensors restrict Bayer brackets to native binned sizes);
            // at 24MP / 48MP, use calibrated multi-EV HEIC brackets so full resolution never crashes!
            let bayerDimSafe = (resChoice == .auto || resChoice == .mp12)
            let useBayerForBracket = bayerAvailable && !device.isVirtualDevice && bayerDimSafe && (effectiveMode == .bayerRAW || effectiveMode == .hdrPlus || effectiveMode == .nightSight)

            if !isProRAWActive && maxBracket >= 2 {
                if wantsNight, let cap = lensCap {
                    let plan = self.nightEngine.planCapture(
                        scene: motionSnap.scene,
                        motion: motionSnap.motion,
                        behavior: defaults.nightBehavior,
                        capability: cap,
                        thermal: thermal,
                        desiredFrameCount: framePref.rawValue,
                        strategyPref: strategyPref
                    )
                    if (plan.chunkSizes.first ?? 0) >= 2 {
                        nightManualSpec = (plan.exposureDurationSeconds, plan.targetISO, plan.chunkSizes, plan.evOffsets)
                        stageTags.append("night:\(plan.frameCount)f_ev[\(plan.evOffsets.map { String(format: "%.1f", $0) }.joined(separator: ","))]")
                    }
                } else if wantsHDR {
                    let plan = SceneAnalyzer.planHDRCapture(
                        scene: motionSnap.scene,
                        motionMagnitudePX: max(motionSnap.motion.globalHandshakePX, motionSnap.motion.localSubjectMotionPX),
                        supportsBayerRAW: useBayerForBracket,
                        maxBracketCount: maxBracket,
                        thermalConstrained: isThermalCap,
                        desiredFrameCount: framePref.rawValue,
                        strategyPref: strategyPref
                    )
                    if plan.evBiases.count >= 2 {
                        // Chunk EV biases into hardware-legal batches (`<= maxBracket`)
                        var remaining = plan.evBiases
                        while !remaining.isEmpty {
                            let take = min(remaining.count, maxBracket)
                            plannedEVChunks.append(Array(remaining.prefix(take)))
                            remaining.removeFirst(take)
                        }
                        stageTags.append("hdr:\(plan.evBiases.count)f_ev[\(plan.evBiases.map { String(format: "%.1f", $0) }.joined(separator: ","))]")
                    }
                }
            } else if isProRAWActive && (wantsHDR || wantsNight) {
                stageTags.append("proraw_single(apple_blocks_brackets)")
            }

            let needMultiFrame = !plannedEVChunks.isEmpty || nightManualSpec != nil
            // Phase 1 native anchor captures untouched HEIC (for Styles 3 Texture+Blur!) + real AVDepthData & mattes!
            let needAnchor = (effectiveMode == .portrait)
                || (self.photoOutput.isDepthDataDeliveryEnabled && (effectiveMode == .photo || !needMultiFrame))
                || (needMultiFrame && defaults.enableShalielieCompatibilityExport)

            let multiState = MultiPhaseCaptureState(
                effectiveMode: effectiveMode,
                lens: lens,
                wantsHDR: wantsHDR,
                wantsNight: wantsNight,
                useBayerForBracket: useBayerForBracket,
                needAnchorPhase: needAnchor,
                anchorDone: !needAnchor,
                pendingEVChunks: plannedEVChunks,
                nightManualSpec: nightManualSpec,
                flashMode: flashMode,
                stageTags: stageTags,
                startTime: startTime,
                isoHint: Double(device.iso),
                exposureHint: CMTimeGetSeconds(device.exposureDuration),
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
                defaults: defaults
            )

            Task { @MainActor [weak self] in
                self?.activeMultiPhase = multiState
                self?.dispatchNextPhase()
            }
        }
    }

    private func dispatchNextPhase() {
        guard var st = activeMultiPhase else { return }

        // Phase 1: Native anchor shot (untouched HEIC + MakerNote + HDR gain map + Depth + Portrait/semantic mattes)
        if st.needAnchorPhase && !st.anchorDone {
            st.anchorDone = true
            activeMultiPhase = st
            state = .capturing(progressText: st.effectiveMode == .portrait ? "Capturing Depth & Native HEIC…" : "Capturing Reference…")

            sessionQueue.async { [weak self] in
                guard let self else { return }
                let includeDepth = self.photoOutput.isDepthDataDeliveryEnabled && st.effectiveMode != .proRAW && st.effectiveMode != .processZero
                let anchorMode: CaptureMode = (st.effectiveMode == .proRAW || st.effectiveMode == .bayerRAW || st.effectiveMode == .processZero)
                    ? st.effectiveMode
                    : .photo
                let req = RawCaptureEngine.makePhotoSettings(
                    mode: anchorMode,
                    output: self.photoOutput,
                    maxDimensions: self.activeMaxDimensions,
                    flashMode: st.flashMode,
                    includeDepthAndMattes: includeDepth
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

        // Phase 2a: HDR+ real multi-exposure EV bracket chunks!
        if !st.pendingEVChunks.isEmpty {
            let chunkEVs = st.pendingEVChunks.removeFirst()
            activeMultiPhase = st
            let doneCount = st.dngFrames.count + st.heicFrames.count
            state = .capturing(progressText: "HDR+ (\(doneCount)f · \(chunkEVs.count) EV)…")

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
                        if cur.anchorRAW == nil { cur.anchorRAW = result.dngFrames.first?.data }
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

        // Phase 2b: Night Sight sequential multi-frame / mixed-EV manual bracket chunks!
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
                        if cur.anchorRAW == nil { cur.anchorRAW = result.dngFrames.first?.data }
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

        // All capture phases complete -> process & save!
        activeMultiPhase = nil
        finalizeCapture(st)
    }

    private func finalizeCapture(_ st: MultiPhaseCaptureState) {
        if st.anchorHEIC == nil && st.anchorRAW == nil && st.dngFrames.isEmpty && st.heicFrames.isEmpty {
            state = .ready
            let msg = st.firstError?.localizedDescription ?? "No image data returned."
            lastCaptureBanner = "Capture failed: \(msg)"
            diagnostics.log(category: .captureError, severity: .error, message: msg)
            return
        }

        state = .processing(stageText: st.wantsNight ? "Merging Night Sight…" : (st.wantsHDR ? "Fusing HDR+ EV Bracket…" : "Saving Photo…"))
        let vaultURL = assetManager.containerURL
        let captureMS = (CFAbsoluteTimeGetCurrent() - st.startTime) * 1000.0
        let targetRatio = st.aspectChoice.portraitWidthOverHeight

        processingQueue.async { [weak self] in
            guard let self else { return }
            let procStart = CFAbsoluteTimeGetCurrent()
            let assetID = UUID()
            let bundle = AssetBundleLayout(assetID: assetID, assetsContainerURL: vaultURL)
            try? FileManager.default.createDirectory(at: bundle.auxDirectory, withIntermediateDirectories: true)

            var stages = st.stageTags
            let hdrStrength = st.defaults.hdrStrength.isAuto ? 0.78 : st.defaults.hdrStrength.manualValue
            var mergedCG: CGImage?
            var mergedCount = max(1, st.dngFrames.count + st.heicFrames.count)
            var rejectedCount = 0
            var alignResidual: Double?
            var snrDB: Double?
            var capturedEVs: [Float] = []

            if !st.dngFrames.isEmpty && (st.wantsHDR || st.wantsNight) {
                if let merged = st.wantsNight
                    ? self.nightEngine.processCalibratedDNGs(dngFrames: st.dngFrames, isoEstimate: st.isoHint, faceBoxes: st.faceBoxes, targetPortraitAspectRatio: targetRatio)
                    : self.hdrEngine.mergeCalibratedDNGFrames(dngFrames: st.dngFrames, isoEstimate: st.isoHint, isNightMode: false, hdrStrength: hdrStrength, faceBoxes: st.faceBoxes, targetPortraitAspectRatio: targetRatio) {
                    mergedCG = merged.image
                    mergedCount = merged.framesMerged
                    rejectedCount = merged.framesRejected
                    alignResidual = merged.meanAlignmentResidual
                    snrDB = merged.estimatedSNRBoostDB
                    capturedEVs = merged.evBiasesCaptured
                    stages.append(contentsOf: merged.appliedStages)
                }
            } else if !st.heicFrames.isEmpty && (st.wantsHDR || st.wantsNight) {
                var decoded: [(image: CGImage, evBias: Float)] = []
                for f in st.heicFrames {
                    if let cg = self.decodeUprightCGImage(from: f.data) {
                        decoded.append((cg, f.evBias))
                    }
                }
                if !decoded.isEmpty, let merged = self.hdrEngine.mergeCalibratedCGFrames(
                    frames: decoded,
                    isoEstimate: st.isoHint,
                    isNightMode: st.wantsNight,
                    hdrStrength: hdrStrength,
                    faceBoxes: st.faceBoxes,
                    targetPortraitAspectRatio: targetRatio,
                    sourceTag: "heic_bracket"
                ) {
                    mergedCG = merged.image
                    mergedCount = merged.framesMerged
                    rejectedCount = merged.framesRejected
                    alignResidual = merged.meanAlignmentResidual
                    snrDB = merged.estimatedSNRBoostDB
                    capturedEVs = merged.evBiasesCaptured
                    stages.append(contentsOf: merged.appliedStages)
                }
            }

            // Preserve untouched native HEIC whenever available (critical for Portrait blur + Styles 3!).
            var originalHEIC = st.anchorHEIC ?? st.heicFrames.first?.data
            let rawData = st.anchorRAW ?? st.dngFrames.first?.data
            if originalHEIC == nil, let raw = rawData,
               let previewCG = self.hdrEngine.decodeLinearRAW(dngData: raw, draftMode: false) {
                originalHEIC = MetadataPreservationManager.encodeHEIC(cgImage: previewCG, quality: 0.94)
            }
            if originalHEIC == nil, let m = mergedCG {
                originalHEIC = MetadataPreservationManager.encodeHEIC(cgImage: m, quality: 0.95)
            }
            guard let finalOriginalHEIC = originalHEIC else {
                Task { @MainActor [weak self] in
                    self?.state = .ready
                    self?.lastCaptureBanner = "Failed to encode captured image."
                }
                return
            }

            // Save upright EXIF-oriented Depth, Portrait Matte, and Semantic Mattes!
            var auxSummary = DepthCaptureEngine.SavedAuxSummary(depthSource: .none, hasPortraitEffectsMatte: false, savedSemanticMattes: [])
            if let refPhoto = st.anchorPhoto {
                auxSummary = DepthCaptureEngine.saveCapturedDepthAndMattes(photo: refPhoto, lens: st.lens, bundle: bundle)
            }

            // If user picked an explicit crop ratio on a non-merged capture, produce a cleanly cropped processed base.
            let auxInspect = MetadataPreservationManager.inspectAuxiliaryData(in: finalOriginalHEIC)
            var processedData: Data?
            if let mCG = mergedCG {
                processedData = MetadataPreservationManager.encodeHEIC(
                    cgImage: mCG,
                    quality: 0.95,
                    baseProperties: auxInspect?.properties,
                    auxiliaryItems: auxInspect?.auxiliaryItems ?? [],
                    preserveAuxIfAspectMatches: true
                )
            } else if let ratio = targetRatio, let upCG = self.decodeUprightCGImage(from: finalOriginalHEIC) {
                let cropped = MetadataPreservationManager.cropToAspectRatio(upCG, portraitRatio: ratio)
                if cropped.width != upCG.width || cropped.height != upCG.height {
                    processedData = MetadataPreservationManager.encodeHEIC(
                        cgImage: cropped,
                        quality: 0.95,
                        baseProperties: auxInspect?.properties,
                        auxiliaryItems: [],
                        preserveAuxIfAspectMatches: false
                    )
                    stages.append("crop(\(String(format: "%.2f", ratio)))")
                }
            }

            let dims: PhotoDimension = {
                let data = processedData ?? finalOriginalHEIC
                if let src = CGImageSourceCreateWithData(data as CFData, nil),
                   let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                   let w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                   let h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue {
                    return PhotoDimension(width: w, height: h)
                }
                return PhotoDimension(width: 0, height: 0)
            }()

            let procMS = (CFAbsoluteTimeGetCurrent() - procStart) * 1000.0
            let seed = MetadataPreservationManager.hashSeed(from: assetID)
            var initialRecipe = EditRecipe.original(seed: seed)
            // Apply live viewfinder Auto/Manual tuning as the initial NON-DESTRUCTIVE recipe!
            if !st.initialSkin.isAuto { initialRecipe.skinSmoothing = st.initialSkin.manualValue }
            if !st.initialTexture.isAuto { initialRecipe.textureAdjust = st.initialTexture.manualValue }
            if !st.initialGrain.isAuto { initialRecipe.filmGrainIntensity = st.initialGrain.manualValue }
            if st.effectiveMode == .portrait {
                initialRecipe.bokehEnabled = true
                initialRecipe.bokehProfile = st.initialBokehProfile
                if !st.initialBokehIntensity.isAuto { initialRecipe.bokehIntensity = st.initialBokehIntensity.manualValue }
                if !st.initialAperture.isAuto { initialRecipe.simulatedApertureFStop = st.initialAperture.manualValue }
            }

            let meta = CaptureMetadataRecord(
                assetID: assetID,
                mode: st.wantsNight ? .nightSight : (st.wantsHDR ? .hdrPlus : st.effectiveMode),
                lens: st.lens,
                deviceModel: CameraDiagnostics.hardwareIdentifier(),
                focalLengthMM: st.lens.nominalFocalLengthMM,
                equivalentFocalLength35mm: st.lens.nominalFocalLengthMM,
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
                burstFramesCaptured: max(1, st.dngFrames.count + st.heicFrames.count),
                burstFramesMerged: mergedCount,
                burstFramesRejected: rejectedCount,
                appliedStages: stages,
                alignmentMeanResidual: alignResidual,
                estimatedSNRBoostDB: snrDB,
                captureDurationMS: captureMS,
                processingDurationMS: procMS,
                shalielieExportSummary: nil
            )

            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    var saved = try self.assetManager.saveCapturedAsset(
                        assetID: assetID,
                        originalHEICData: finalOriginalHEIC,
                        originalRAWData: rawData,
                        processedBaseData: processedData,
                        thumbnailCGImage: mergedCG,
                        metadata: meta,
                        initialRecipe: initialRecipe
                    )

                    var compatReady = false
                    let wantStyles3 = st.defaults.enableShalielieCompatibilityExport
                        || st.exportMode == .styles3WithBlur
                        || st.exportMode == .styles3TextureOnly

                    if wantStyles3 {
                        do {
                            var sourceForPatch = bundle.originalImageURL
                            var tempNoDepthURL: URL? = nil
                            if st.exportMode == .styles3TextureOnly,
                               let stripped = MetadataPreservationManager.stripDepthAuxiliary(from: finalOriginalHEIC) {
                                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_NoDepth_\(assetID.uuidString).heic")
                                try stripped.write(to: tmp, options: [.atomic])
                                sourceForPatch = tmp
                                tempNoDepthURL = tmp
                            }
                            let compat = try await self.shalielieBridge.exportCompatibleCopy(
                                from: sourceForPatch,
                                to: bundle.photosCompatExportURL,
                                allowSDR: true,
                                allowContainerConversion: st.exportMode == .styles3TextureOnly,
                                allowExperimentalPeopleEstimation: st.defaults.allowExperimentalEstimatedPeopleForShalielie
                            )
                            if let tmp = tempNoDepthURL { try? FileManager.default.removeItem(at: tmp) }
                            saved.hasShalielieCompatCopy = true
                            compatReady = true
                            let m = saved.metadata
                            saved.metadata = CaptureMetadataRecord(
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
                                shalielieExportSummary: "\(compat.mode): \(compat.textureSummary)"
                            )
                            try self.assetManager.updateRecord(saved)
                        } catch {
                            self.diagnostics.log(
                                category: .shalielie,
                                severity: .warning,
                                message: "Styles 3 export skipped: \(error.localizedDescription)"
                            )
                        }
                    }

                    // Route Apple Photos export according to user's `PhotosExportMode`!
                    if st.defaults.saveCopyToPhotosLibrary {
                        let exportURL: URL
                        var exportRAW: URL? = nil
                        switch st.exportMode {
                        case .styles3WithBlur, .styles3TextureOnly:
                            exportURL = compatReady ? bundle.photosCompatExportURL : (processedData != nil ? bundle.processedBaseURL : bundle.originalImageURL)
                        case .standardHEIC:
                            exportURL = processedData != nil ? bundle.processedBaseURL : bundle.originalImageURL
                        case .heicAndRAW:
                            exportURL = compatReady ? bundle.photosCompatExportURL : (processedData != nil ? bundle.processedBaseURL : bundle.originalImageURL)
                            exportRAW = rawData != nil ? bundle.originalRAWURL : nil
                        }
                        try? await self.assetManager.exportToPhotosLibrary(fileURL: exportURL, rawURL: exportRAW)
                    }

                    let evText = capturedEVs.isEmpty ? "" : " [\(capturedEVs.map { String(format: "%+.1f", $0) }.joined(separator: ","))EV]"
                    let depthText = auxSummary.depthSource.isPhysicallyCaptured ? " · Depth ✓" : ""
                    let s3Text = compatReady ? " · Styles3 ✓" : ""
                    self.lastSavedAssetID = assetID
                    self.lastCaptureBanner = "\(meta.mode.displayName) \(mergedCount)f\(evText)\(depthText)\(s3Text)"
                } catch {
                    self.lastCaptureBanner = "Save failed: \(error.localizedDescription)"
                    self.diagnostics.log(category: .imageSave, severity: .error, message: error.localizedDescription)
                }
                self.state = .ready
            }
        }
    }

    nonisolated private func decodeUprightCGImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 1
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 1
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h, 1)
        ] as CFDictionary)
    }

    nonisolated private func resolveDevice(for mode: CaptureMode, lens: CameraLens) -> AVCaptureDevice? {
        if lens.isFront {
            return CameraCapabilityDetector.findDevice(type: .builtInTrueDepthCamera, position: .front)
                ?? CameraCapabilityDetector.findDevice(type: .builtInWideAngleCamera, position: .front)
        }
        if mode.prefersVirtualDepthTopology {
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

        // Real-time throttled Core Image viewfinder FX preview (WYSIWYG for Skin / Texture / Grain).
        let fx = currentLiveFXParams
        guard fx.enabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastFXRenderTime >= 0.08 else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFXRenderTime = now

        var ci = CIImage(cvPixelBuffer: pb)
        if abs(fx.textureAdjust) > 0.03 {
            ci = ci.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: Double(fx.textureAdjust) * 0.55])
        }
        if fx.skinSmoothing > 0.02 {
            ci = ci.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": Double(fx.skinSmoothing) * 0.04,
                "inputSharpness": 0.45
            ])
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
                guard let self, self.currentLiveFXParams.enabled else { return }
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

    var anchorHEIC: Data?
    var anchorRAW: Data?
    var anchorPhoto: AVCapturePhoto?
    var dngFrames: [(data: Data, evBias: Float)] = []
    var heicFrames: [(data: Data, evBias: Float)] = []
    var rawKind: RawKind = .none
    var firstError: Error?
}

private struct CoordinatorBatchResult: @unchecked Sendable {
    let rawKind: RawKind
    let dngFrames: [(data: Data, evBias: Float)]
    let heicFrames: [(data: Data, evBias: Float)]
    let referencePhoto: AVCapturePhoto?
    let error: Error?
}

private final class PhotoCaptureCoordinator: NSObject, AVCapturePhotoCaptureDelegate {
    private let rawKind: RawKind
    private let evBiases: [Float]
    private let isAnchor: Bool
    private let completion: (CoordinatorBatchResult) -> Void

    private var dngFrames: [(data: Data, evBias: Float)] = []
    private var heicFrames: [(data: Data, evBias: Float)] = []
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
        // `sequenceCount` is the 1-based bracket frame index (`photoCount` is the total count).
        let frameIndex = max(0, photo.sequenceCount - 1)
        let ev = frameIndex < evBiases.count ? evBiases[frameIndex] : (evBiases.first ?? 0.0)
        guard let data = photo.fileDataRepresentation() else { return }
        if photo.isRawPhoto {
            dngFrames.append((data: data, evBias: ev))
        } else {
            heicFrames.append((data: data, evBias: ev))
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        completion(CoordinatorBatchResult(
            rawKind: rawKind,
            dngFrames: dngFrames,
            heicFrames: heicFrames,
            referencePhoto: referencePhoto,
            error: error ?? firstError
        ))
    }
}
