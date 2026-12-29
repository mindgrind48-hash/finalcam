import AVFoundation
import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import UIKit

/// Core AVFoundation camera capture engine managing session lifecycle, hardware topology switching
/// (physical single cameras for Bayer RAW/bursts/manual vs virtual cameras for Portrait depth),
/// CoreMotion + optical-flow motion metering, sequential multi-batch bracket chaining (up to 12 frames),
/// direct un-demosaiced Bayer `CVPixelBuffer` GPU routing, and non-blocking post-processing.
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
    @Published public private(set) var activeDimensionLabel: String = "—"
    @Published public private(set) var zoomFactor: CGFloat = 1.0
    @Published public private(set) var isBacklitDetected: Bool = false
    @Published public private(set) var currentMotionClass: MotionClass = .handheldSteady
    @Published public private(set) var isThermalConstrained: Bool = false
    @Published public private(set) var lastCaptureBanner: String?
    @Published public private(set) var lastSavedAssetID: UUID?
    @Published public private(set) var focusIndicatorPoint: CGPoint?

    nonisolated public let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.mindgrind.freshcam.session", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "com.mindgrind.freshcam.processing", qos: .userInitiated)
    nonisolated private let motionQueue = DispatchQueue(label: "com.mindgrind.freshcam.motion", qos: .utility)

    nonisolated(unsafe) private var videoInput: AVCaptureDeviceInput?
    nonisolated private let photoOutput = AVCapturePhotoOutput()
    nonisolated private let videoDataOutput = AVCaptureVideoDataOutput()
    nonisolated private let motionMeter = MotionMeter()
    nonisolated(unsafe) private var activeDevice: AVCaptureDevice?
    private var activeLens: CameraLens = .main
    private var activeMode: CaptureMode = .hdrPlus
    nonisolated(unsafe) private var activeMaxDimensions: CMVideoDimensions?
    private var inFlightDelegates: [Int64: PhotoCaptureCoordinator] = [:]

    // Sequential multi-batch Night Sight accumulator (bounded up to 12 frames total).
    private var activeSequentialBurst: SequentialBurstState?

    private let settings = SettingsManager.shared
    private let assetManager = PhotoAssetManager.shared
    private let diagnostics = CameraDiagnostics.shared
    private let hdrEngine = HDRMergeEngine()
    private let nightEngine = NightSightEngine()
    private let shalielieBridge = ShalielieBridge()

    private var hudTimer: Timer?

    public override init() {
        super.init()
    }

    public func start() {
        Task {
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
                state = .unauthorized
                diagnostics.log(category: .cameraConfig, severity: .error, message: "Camera permission denied.")
                return
            }

            motionMeter.startGyro()
            state = .configuring
            let matrix = await Task.detached(priority: .userInitiated) {
                CameraCapabilityDetector.detectAll()
            }.value
            capabilityMatrix = matrix
            diagnostics.recordCapabilityMatrix(matrix)

            reconfigure(mode: settings.sessionMode, lens: settings.sessionLens, resolution: settings.sessionResolution)

            hudTimer?.invalidate()
            hudTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let snap = self.motionMeter.currentSnapshot
                    self.isBacklitDetected = snap.scene.isBacklitPortrait
                    self.currentMotionClass = snap.motion.classification
                    let thermal = CameraDiagnostics.currentThermalLevel()
                    self.isThermalConstrained = (thermal == .serious || thermal == .critical)
                }
            }
        }
    }

    public func stop() {
        hudTimer?.invalidate()
        hudTimer = nil
        motionMeter.stopGyro()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    public func reconfigure(mode: CaptureMode, lens: CameraLens, resolution: ResolutionPreset) {
        activeMode = mode
        activeLens = lens
        let rawPref = settings.sessionRawFormat
        state = .configuring

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let targetDevice = self.resolveDevice(for: mode, lens: lens)
            guard let device = targetDevice else {
                Task { @MainActor in
                    self.state = .failed("Camera \(lens.displayLabel) unavailable on this device.")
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
                Task { @MainActor in
                    self.state = .failed("Could not attach input for \(lens.displayLabel).")
                }
                return
            }
            self.session.addInput(newInput)
            self.videoInput = newInput
            self.activeDevice = device

            let bestFmt = CameraCapabilityDetector.bestPhotoFormat(for: device)
            do {
                try device.lockForConfiguration()
                device.activeFormat = bestFmt
                device.isSubjectAreaChangeMonitoringEnabled = true
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = true
                }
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

            // Mandatory pre-startRunning() order on AVCapturePhotoOutput:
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
            let burstMode = (mode == .hdrPlus || mode == .nightSight)
            let chosenPD = HardwareCapabilityMatrix.resolveDimension(
                preset: resolution,
                supported: supportedPD,
                requireBayerSafeCap: burstMode
            )
            let chosenCM: CMVideoDimensions? = chosenPD.flatMap { pd in
                supportedCM.first { Int($0.width) == pd.width && Int($0.height) == pd.height }
            } ?? supportedCM.first

            if let cm = chosenCM {
                self.photoOutput.maxPhotoDimensions = cm
                self.activeMaxDimensions = cm
            }

            let wantDepth = (mode == .portrait) || (mode == .photo && !wantProRAW)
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

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let isVirtual = device.isVirtualDevice
            let dimText = chosenPD?.formatted ?? "Auto"
            let currentZoom = device.videoZoomFactor
            Task { @MainActor in
                self.activeDeviceIsVirtual = isVirtual
                self.activeDimensionLabel = dimText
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
                Task { @MainActor in
                    self?.zoomFactor = clamped
                }
            } catch {}
        }
    }

    public func setExposureBias(_ ev: Float) {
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
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self.focusIndicatorPoint = nil
        }
    }

    public func applyFrontAspectRatio(_ choice: FrontAspectRatioChoice) {
        guard #available(iOS 26.0, *) else { return }
        sessionQueue.async { [weak self] in
            guard let device = self?.activeDevice, device.position == .front else { return }
            let supported = device.activeFormat.supportedDynamicAspectRatios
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
                device.setDynamicAspectRatio(chosen) { _, error in
                    if let error {
                        Task { @MainActor in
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
    }

    public func capturePhoto() {
        guard case .ready = state else { return }
        let mode = settings.sessionMode
        let lens = settings.sessionLens
        let flashPref = settings.sessionFlash
        let rawPref = settings.sessionRawFormat
        let defaults = settings.defaults
        let motionSnap = motionMeter.currentSnapshot
        let thermal = CameraDiagnostics.currentThermalLevel()

        let effectiveMode: CaptureMode
        if mode == .photo && rawPref == .appleProRAW {
            effectiveMode = .proRAW
        } else if mode == .photo && rawPref == .bayerDNG {
            effectiveMode = .bayerRAW
        } else {
            effectiveMode = mode
        }

        state = .capturing(progressText: "Capturing \(effectiveMode.displayName)…")

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = self.activeDevice else {
                Task { @MainActor in
                    self.state = .ready
                    self.lastCaptureBanner = "Camera unavailable; try switching lens."
                }
                return
            }
            let startTime = CFAbsoluteTimeGetCurrent()
            let flashMode: AVCaptureDevice.FlashMode = {
                switch flashPref {
                case .off: return .off
                case .auto: return .auto
                case .on: return .on
                }
            }()

            let lensCap = self.capabilityMatrix?.physicalCapabilities[lens]
            let isThermalConstrained = (thermal == .serious || thermal == .critical)
            let bayerAvailable = RawCaptureEngine.preferredBayerFormat(in: self.photoOutput) != nil

            // Multi-batch sequential Night Sight chaining (up to 12 frames across chunkSizes).
            if effectiveMode == .nightSight, let cap = lensCap {
                let nightPlan = self.nightEngine.planCapture(
                    scene: motionSnap.scene,
                    motion: motionSnap.motion,
                    behavior: defaults.nightBehavior,
                    capability: cap,
                    thermal: thermal
                )
                if (nightPlan.chunkSizes.first ?? 0) >= 2 {
                    let seq = SequentialBurstState(
                        remainingChunks: nightPlan.chunkSizes,
                        exposureDurationSeconds: nightPlan.exposureDurationSeconds,
                        targetISO: nightPlan.targetISO,
                        useBayerRAW: bayerAvailable,
                        mode: .nightSight,
                        lens: lens,
                        initialStages: ["night_plan:\(nightPlan.frameCount)f_chunks\(nightPlan.chunkSizes)"],
                        startTime: startTime,
                        faceBoxes: motionSnap.faces,
                        defaults: defaults
                    )
                    Task { @MainActor in
                        self.activeSequentialBurst = seq
                        self.dispatchNextSequentialChunk()
                    }
                    return
                }
            }

            let chosenRequest: (AVCapturePhotoSettings, RawKind, Int, [String])
            if effectiveMode == .hdrPlus {
                let plan = SceneAnalyzer.planHDRCapture(
                    scene: motionSnap.scene,
                    motionMagnitudePX: max(motionSnap.motion.globalHandshakePX, motionSnap.motion.localSubjectMotionPX),
                    supportsBayerRAW: bayerAvailable,
                    maxBracketCount: self.photoOutput.maxBracketedCapturePhotoCount,
                    thermalConstrained: isThermalConstrained
                )
                if let bracket = BurstCaptureController.makeAutoExposureBracketSettings(
                    output: self.photoOutput,
                    evBiases: plan.evBiases,
                    useBayerRAW: bayerAvailable,
                    maxDimensions: self.activeMaxDimensions
                ) {
                    chosenRequest = (bracket.settings, bracket.rawKind, plan.evBiases.count, ["hdr_plan:\(plan.strategy.rawValue)"])
                } else {
                    let single = RawCaptureEngine.makePhotoSettings(
                        mode: .photo,
                        output: self.photoOutput,
                        maxDimensions: self.activeMaxDimensions,
                        flashMode: flashMode,
                        includeDepthAndMattes: false
                    )
                    chosenRequest = (single.settings, single.rawKind, 1, ["hdr_single_fallback"])
                }
            } else {
                let includeDepth = (effectiveMode == .portrait || effectiveMode == .photo) && self.photoOutput.isDepthDataDeliveryEnabled
                let req = RawCaptureEngine.makePhotoSettings(
                    mode: effectiveMode,
                    output: self.photoOutput,
                    maxDimensions: self.activeMaxDimensions,
                    flashMode: flashMode,
                    includeDepthAndMattes: includeDepth
                )
                chosenRequest = (req.settings, req.rawKind, 1, [effectiveMode.rawValue])
            }

            let reqSettings = chosenRequest.0
            let uid = reqSettings.uniqueID
            let isoHint = Double(device.iso)
            let expHint = CMTimeGetSeconds(device.exposureDuration)
            let focusHint = device.lensPosition

            let coordinator = PhotoCaptureCoordinator(
                rawKind: chosenRequest.1,
                mode: effectiveMode,
                lens: lens,
                initialStages: chosenRequest.3,
                captureStartTime: startTime,
                isoHint: isoHint,
                exposureHint: expHint,
                focusPositionHint: focusHint,
                faceBoxes: motionSnap.faces,
                defaults: defaults,
                bayerExtractor: { [weak self] photo in
                    self?.hdrEngine.extractBayerFrame(from: photo, isoHint: isoHint)
                }
            ) { [weak self] captured in
                Task { @MainActor in
                    guard let self else { return }
                    self.inFlightDelegates.removeValue(forKey: uid)
                    self.handleCaptureCompletion(captured)
                }
            }

            Task { @MainActor in
                self.inFlightDelegates[uid] = coordinator
            }
            self.photoOutput.capturePhoto(with: reqSettings, delegate: coordinator)
        }
    }

    private func dispatchNextSequentialChunk() {
        guard var seq = activeSequentialBurst else { return }
        guard !seq.remainingChunks.isEmpty else {
            activeSequentialBurst = nil
            let elapsed = (CFAbsoluteTimeGetCurrent() - seq.startTime) * 1000.0
            let payload = CapturedBundlePayload(
                mode: seq.mode,
                lens: seq.lens,
                rawKind: seq.useBayerRAW ? .bayer : .none,
                initialStages: seq.initialStages,
                processedFrames: seq.processedFrames,
                rawFrames: seq.rawFrames,
                bayerFrames: seq.bayerFrames,
                referencePhoto: seq.referencePhoto,
                isoHint: Double(seq.targetISO),
                exposureHint: seq.exposureDurationSeconds,
                focusPositionHint: seq.focusPositionHint,
                faceBoxes: seq.faceBoxes,
                captureDurationMS: elapsed,
                defaults: seq.defaults,
                error: seq.firstError
            )
            handleCaptureCompletion(payload)
            return
        }

        let chunkSize = seq.remainingChunks.removeFirst()
        activeSequentialBurst = seq
        let totalSoFar = seq.bayerFrames.count + seq.processedFrames.count
        state = .capturing(progressText: "Night Sight (\(totalSoFar)f captured…)")

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = self.activeDevice else {
                Task { @MainActor in
                    self.activeSequentialBurst?.remainingChunks.removeAll()
                    self.dispatchNextSequentialChunk()
                }
                return
            }
            let isoHint = Double(seq.targetISO)
            guard let bracket = BurstCaptureController.makeManualExposureBracketSettings(
                output: self.photoOutput,
                device: device,
                frameCount: chunkSize,
                exposureDurationSeconds: seq.exposureDurationSeconds,
                targetISO: seq.targetISO,
                useBayerRAW: seq.useBayerRAW,
                maxDimensions: self.activeMaxDimensions
            ) else {
                Task { @MainActor in
                    self.activeSequentialBurst?.remainingChunks.removeAll()
                    self.dispatchNextSequentialChunk()
                }
                return
            }

            let uid = bracket.settings.uniqueID
            let focusPos = device.lensPosition
            let coordinator = PhotoCaptureCoordinator(
                rawKind: bracket.rawKind,
                mode: seq.mode,
                lens: seq.lens,
                initialStages: seq.initialStages,
                captureStartTime: seq.startTime,
                isoHint: isoHint,
                exposureHint: seq.exposureDurationSeconds,
                focusPositionHint: focusPos,
                faceBoxes: seq.faceBoxes,
                defaults: seq.defaults,
                bayerExtractor: { [weak self] photo in
                    self?.hdrEngine.extractBayerFrame(from: photo, isoHint: isoHint)
                }
            ) { [weak self] chunk in
                Task { @MainActor in
                    guard let self else { return }
                    self.inFlightDelegates.removeValue(forKey: uid)
                    if var current = self.activeSequentialBurst {
                        if current.rawFrames.isEmpty, let firstDNG = chunk.rawFrames.first {
                            current.rawFrames.append(firstDNG)
                        }
                        if current.processedFrames.count < 1, let firstProc = chunk.processedFrames.first {
                            current.processedFrames.append(firstProc)
                        } else if !chunk.useRawOnly {
                            current.processedFrames.append(contentsOf: chunk.processedFrames)
                        }
                        current.bayerFrames.append(contentsOf: chunk.bayerFrames)
                        if current.referencePhoto == nil { current.referencePhoto = chunk.referencePhoto }
                        if current.firstError == nil { current.firstError = chunk.error }
                        current.focusPositionHint = chunk.focusPositionHint
                        // Abort extra batches gracefully if thermal hits critical.
                        if CameraDiagnostics.currentThermalLevel() == .critical {
                            current.remainingChunks.removeAll()
                        }
                        self.activeSequentialBurst = current
                        self.dispatchNextSequentialChunk()
                    }
                }
            }

            Task { @MainActor in
                self.inFlightDelegates[uid] = coordinator
            }
            self.photoOutput.capturePhoto(with: bracket.settings, delegate: coordinator)
        }
    }

    private func handleCaptureCompletion(_ captured: CapturedBundlePayload) {
        if let err = captured.error, captured.bayerFrames.isEmpty && captured.processedFrames.isEmpty && captured.rawFrames.isEmpty {
            state = .ready
            lastCaptureBanner = "Capture failed: \(err.localizedDescription)"
            diagnostics.log(category: .captureError, severity: .error, message: err.localizedDescription)
            return
        }

        state = .processing(stageText: "Processing \(captured.mode.displayName)…")
        let vaultURL = assetManager.containerURL

        processingQueue.async { [weak self] in
            guard let self else { return }
            let procStart = CFAbsoluteTimeGetCurrent()
            let assetID = UUID()
            let bundle = AssetBundleLayout(assetID: assetID, assetsContainerURL: vaultURL)
            try? FileManager.default.createDirectory(at: bundle.auxDirectory, withIntermediateDirectories: true)

            var stages = captured.initialStages
            var primaryHEIC = captured.processedFrames.first
            let rawData = captured.rawFrames.first
            var mergedCG: CGImage?
            var mergedCount = max(1, captured.bayerFrames.count + captured.processedFrames.count)
            var rejectedCount = 0
            var alignResidual: Double?
            var snrDB: Double?

            if captured.mode == .hdrPlus || captured.mode == .nightSight {
                let hdrStrength = captured.defaults.hdrStrength.isAuto ? 0.72 : captured.defaults.hdrStrength.manualValue
                let result: HDRMergeEngine.MergeResult?
                if !captured.bayerFrames.isEmpty {
                    // PRIMARY TRUE GPU BAYER PIPELINE!
                    result = (captured.mode == .nightSight)
                        ? self.nightEngine.processRawBurst(bayerFrames: captured.bayerFrames, faceBoxes: captured.faceBoxes)
                        : self.hdrEngine.mergeRawBayerBurst(
                            frames: captured.bayerFrames,
                            isNightMode: false,
                            hdrStrength: hdrStrength,
                            faceBoxes: captured.faceBoxes
                        )
                } else {
                    // SECONDARY FALLBACK (processed frames -> vDSP 2D FFT Wiener merge + Mertens fusion)
                    var imgs: [CGImage] = []
                    for data in captured.processedFrames {
                        if let src = CGImageSourceCreateWithData(data as CFData, nil),
                           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                            imgs.append(cg)
                        }
                    }
                    result = (captured.mode == .nightSight)
                        ? self.nightEngine.processBurst(frameImages: imgs, isoEstimate: captured.isoHint, faceBoxes: captured.faceBoxes)
                        : self.hdrEngine.mergeAndToneMap(
                            frameImages: imgs,
                            isoEstimate: captured.isoHint,
                            isNightMode: false,
                            hdrStrength: hdrStrength,
                            faceBoxes: captured.faceBoxes
                        )
                }

                if let merged = result {
                    mergedCG = merged.image
                    mergedCount = merged.framesMerged
                    rejectedCount = merged.framesRejected
                    alignResidual = merged.meanAlignmentResidual
                    snrDB = merged.estimatedSNRBoostDB
                    stages.append(contentsOf: merged.appliedStages)
                }
            }

            if primaryHEIC == nil, let raw = rawData, let previewCG = self.hdrEngine.decodeLinearRAW(dngData: raw, draftMode: true) {
                primaryHEIC = MetadataPreservationManager.encodeHEIC(cgImage: previewCG, quality: 0.92)
            }
            if primaryHEIC == nil, let m = mergedCG {
                primaryHEIC = MetadataPreservationManager.encodeHEIC(cgImage: m, quality: 0.95)
            }

            guard let originalHEIC = primaryHEIC else {
                Task { @MainActor in
                    self.state = .ready
                    self.lastCaptureBanner = "Failed to encode captured image."
                }
                return
            }

            var auxSummary = DepthCaptureEngine.SavedAuxSummary(depthSource: .none, hasPortraitEffectsMatte: false, savedSemanticMattes: [])
            if let refPhoto = captured.referencePhoto {
                auxSummary = DepthCaptureEngine.saveCapturedDepthAndMattes(photo: refPhoto, lens: captured.lens, bundle: bundle)
            }

            let auxInspect = MetadataPreservationManager.inspectAuxiliaryData(in: originalHEIC)
            var processedData: Data?
            if let mCG = mergedCG {
                processedData = MetadataPreservationManager.encodeHEIC(
                    cgImage: mCG,
                    quality: 0.95,
                    baseProperties: auxInspect?.properties,
                    auxiliaryItems: auxInspect?.auxiliaryItems ?? []
                )
            }

            let imgSource = CGImageSourceCreateWithData((processedData ?? originalHEIC) as CFData, nil)
            let dims: PhotoDimension = {
                if let src = imgSource,
                   let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                   let w = p[kCGImagePropertyPixelWidth] as? Int,
                   let h = p[kCGImagePropertyPixelHeight] as? Int {
                    return PhotoDimension(width: w, height: h)
                }
                return PhotoDimension(width: 0, height: 0)
            }()

            let procMS = (CFAbsoluteTimeGetCurrent() - procStart) * 1000.0
            let seed = MetadataPreservationManager.hashSeed(from: assetID)
            let initialRecipe = EditRecipe.original(seed: seed)

            let meta = CaptureMetadataRecord(
                assetID: assetID,
                mode: captured.mode,
                lens: captured.lens,
                deviceModel: CameraDiagnostics.hardwareIdentifier(),
                focalLengthMM: captured.lens.nominalFocalLengthMM,
                equivalentFocalLength35mm: captured.lens.nominalFocalLengthMM,
                physicalApertureFNumber: captured.lens.nominalPhysicalAperture,
                exposureTimeSeconds: captured.exposureHint,
                iso: captured.isoHint,
                focusPosition: captured.focusPositionHint,
                orientation: 1,
                colorSpaceName: "Display P3",
                pixelDimensions: dims,
                rawKind: captured.rawKind,
                hasHDRGainMap: auxInspect?.hasHDRGainMap ?? false,
                depthSource: auxSummary.depthSource,
                hasPortraitEffectsMatte: auxSummary.hasPortraitEffectsMatte,
                capturedSemanticMattes: auxSummary.savedSemanticMattes,
                burstFramesCaptured: max(captured.bayerFrames.count, captured.processedFrames.count, captured.rawFrames.count),
                burstFramesMerged: mergedCount,
                burstFramesRejected: rejectedCount,
                appliedStages: stages,
                alignmentMeanResidual: alignResidual,
                estimatedSNRBoostDB: snrDB,
                captureDurationMS: captured.captureDurationMS,
                processingDurationMS: procMS,
                shalielieExportSummary: nil
            )

            Task { @MainActor in
                do {
                    var saved = try self.assetManager.saveCapturedAsset(
                        assetID: assetID,
                        originalHEICData: originalHEIC,
                        originalRAWData: rawData,
                        processedBaseData: processedData,
                        thumbnailCGImage: mergedCG,
                        metadata: meta,
                        initialRecipe: initialRecipe
                    )
                    if captured.defaults.enableShalielieCompatibilityExport {
                        do {
                            let compat = try await self.shalielieBridge.exportCompatibleCopy(
                                from: bundle.originalImageURL,
                                to: bundle.photosCompatExportURL,
                                allowSDR: true,
                                allowContainerConversion: false,
                                allowExperimentalPeopleEstimation: captured.defaults.allowExperimentalEstimatedPeopleForShalielie
                            )
                            saved.hasShalielieCompatCopy = true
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
                                message: "Optional Styles 3 export skipped: \(error.localizedDescription)"
                            )
                        }
                    }
                    if captured.defaults.saveCopyToPhotosLibrary {
                        try? await self.assetManager.exportToPhotosLibrary(
                            fileURL: processedData != nil ? bundle.processedBaseURL : bundle.originalImageURL,
                            rawURL: rawData != nil ? bundle.originalRAWURL : nil
                        )
                    }
                    self.lastSavedAssetID = assetID
                    self.lastCaptureBanner = "Saved \(captured.mode.displayName) (\(mergedCount)f)"
                } catch {
                    self.lastCaptureBanner = "Save failed: \(error.localizedDescription)"
                    self.diagnostics.log(category: .imageSave, severity: .error, message: error.localizedDescription)
                }
                self.state = .ready
            }
        }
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
    }
}

private struct SequentialBurstState {
    var remainingChunks: [Int]
    let exposureDurationSeconds: Double
    let targetISO: Float
    let useBayerRAW: Bool
    let mode: CaptureMode
    let lens: CameraLens
    let initialStages: [String]
    let startTime: CFAbsoluteTime
    let faceBoxes: [NormalizedRect]
    let defaults: CameraSettingsProfile

    var processedFrames: [Data] = []
    var rawFrames: [Data] = []
    var bayerFrames: [HDRMergeEngine.BayerFrame] = []
    var referencePhoto: AVCapturePhoto?
    var focusPositionHint: Float = 0.5
    var firstError: Error?
}

private struct CapturedBundlePayload: @unchecked Sendable {
    let mode: CaptureMode
    let lens: CameraLens
    let rawKind: RawKind
    let initialStages: [String]
    let processedFrames: [Data]
    let rawFrames: [Data]
    let bayerFrames: [HDRMergeEngine.BayerFrame]
    let referencePhoto: AVCapturePhoto?
    let isoHint: Double
    let exposureHint: Double
    let focusPositionHint: Float
    let faceBoxes: [NormalizedRect]
    let captureDurationMS: Double
    let defaults: CameraSettingsProfile
    let error: Error?

    var useRawOnly: Bool { !bayerFrames.isEmpty }
}

private final class PhotoCaptureCoordinator: NSObject, AVCapturePhotoCaptureDelegate {
    private let rawKind: RawKind
    private let mode: CaptureMode
    private let lens: CameraLens
    private let initialStages: [String]
    private let captureStartTime: CFAbsoluteTime
    private let isoHint: Double
    private let exposureHint: Double
    private let focusPositionHint: Float
    private let faceBoxes: [NormalizedRect]
    private let defaults: CameraSettingsProfile
    private let bayerExtractor: (AVCapturePhoto) -> HDRMergeEngine.BayerFrame?
    private let completion: (CapturedBundlePayload) -> Void

    private var processedFrames: [Data] = []
    private var rawFrames: [Data] = []
    private var bayerFrames: [HDRMergeEngine.BayerFrame] = []
    private var referencePhoto: AVCapturePhoto?
    private var firstError: Error?

    init(
        rawKind: RawKind,
        mode: CaptureMode,
        lens: CameraLens,
        initialStages: [String],
        captureStartTime: CFAbsoluteTime,
        isoHint: Double,
        exposureHint: Double,
        focusPositionHint: Float,
        faceBoxes: [NormalizedRect],
        defaults: CameraSettingsProfile,
        bayerExtractor: @escaping (AVCapturePhoto) -> HDRMergeEngine.BayerFrame?,
        completion: @escaping (CapturedBundlePayload) -> Void
    ) {
        self.rawKind = rawKind
        self.mode = mode
        self.lens = lens
        self.initialStages = initialStages
        self.captureStartTime = captureStartTime
        self.isoHint = isoHint
        self.exposureHint = exposureHint
        self.focusPositionHint = focusPositionHint
        self.faceBoxes = faceBoxes
        self.defaults = defaults
        self.bayerExtractor = bayerExtractor
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            firstError = error
            return
        }
        if referencePhoto == nil {
            referencePhoto = photo
        }
        if photo.isRawPhoto {
            if let bayer = bayerExtractor(photo) {
                bayerFrames.append(bayer)
            }
            if rawFrames.isEmpty, let dng = photo.fileDataRepresentation() {
                rawFrames.append(dng)
            }
        } else if let data = photo.fileDataRepresentation() {
            processedFrames.append(data)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let elapsed = (CFAbsoluteTimeGetCurrent() - captureStartTime) * 1000.0
        completion(CapturedBundlePayload(
            mode: mode,
            lens: lens,
            rawKind: rawKind,
            initialStages: initialStages,
            processedFrames: processedFrames,
            rawFrames: rawFrames,
            bayerFrames: bayerFrames,
            referencePhoto: referencePhoto,
            isoHint: isoHint,
            exposureHint: exposureHint,
            focusPositionHint: focusPositionHint,
            faceBoxes: faceBoxes,
            captureDurationMS: elapsed,
            defaults: defaults,
            error: error ?? firstError
        ))
    }
}
