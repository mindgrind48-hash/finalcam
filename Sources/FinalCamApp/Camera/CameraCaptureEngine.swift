import AVFoundation
import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import UIKit

/// Core AVFoundation camera capture engine managing session lifecycle, hardware topology switching
/// (physical single cameras for Bayer RAW/bursts/manual vs virtual cameras for Portrait depth),
/// live motion metering, zoom, focus/exposure, capture execution, and non-blocking post-processing.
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
    @Published public private(set) var lastCaptureBanner: String?
    @Published public private(set) var lastSavedAssetID: UUID?
    @Published public private(set) var focusIndicatorPoint: CGPoint?

    public let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.mindgrind.freshcam.session", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "com.mindgrind.freshcam.processing", qos: .userInitiated)

    private var videoInput: AVCaptureDeviceInput?
    private let photoOutput = AVCapturePhotoOutput()
    private let videoDataOutput = AVCaptureVideoDataOutput()
    nonisolated private let motionMeter = MotionMeter()
    private var activeDevice: AVCaptureDevice?
    private var activeLens: CameraLens = .main
    private var activeMode: CaptureMode = .hdrPlus
    private var activeMaxDimensions: CMVideoDimensions?
    private var inFlightDelegates: [Int64: PhotoCaptureCoordinator] = [:]

    private let settings = SettingsManager.shared
    private let assetManager = PhotoAssetManager.shared
    private let diagnostics = CameraDiagnostics.shared
    private let hdrEngine = HDRMergeEngine()
    private let nightEngine = NightSightEngine()
    private let pipeline = ProcessingPipeline()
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

            state = .configuring
            // Run dynamic capability detection once off main thread.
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
                }
            }
        }
    }

    public func stop() {
        hudTimer?.invalidate()
        hudTimer = nil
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

            // Lock format BEFORE configuring photoOutput caps.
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
                self.videoDataOutput.setSampleBufferDelegate(self, queue: DispatchQueue(label: "com.mindgrind.freshcam.motion"))
                if self.session.canAddOutput(self.videoDataOutput) {
                    self.session.addOutput(self.videoDataOutput)
                }
            }

            // Mandatory pre-startRunning() order on AVCapturePhotoOutput:
            self.photoOutput.maxPhotoQualityPrioritization = (mode == .processZero) ? .balanced : .quality

            // ProRAW MUST be toggled before reading availableRawPhotoPixelFormatTypes or startRunning.
            let wantProRAW = (mode == .proRAW) && self.photoOutput.isAppleProRAWSupported
            self.photoOutput.isAppleProRAWEnabled = wantProRAW

            // Resolve maxPhotoDimensions safely from active format.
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

            // Depth delivery: enabled when Portrait mode or supported without ProRAW conflict.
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
                        "maxBracket": "\(self.photoOutput.maxBracketedCapturePhotoCount)"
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
            guard let self, let device = self.activeDevice else { return }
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
            } else if effectiveMode == .nightSight, let cap = lensCap {
                let nightPlan = self.nightEngine.planCapture(
                    scene: motionSnap.scene,
                    motion: motionSnap.motion,
                    behavior: defaults.nightBehavior,
                    capability: cap,
                    thermal: thermal
                )
                if let firstChunk = nightPlan.chunkSizes.first,
                   firstChunk >= 2,
                   let bracket = BurstCaptureController.makeManualExposureBracketSettings(
                       output: self.photoOutput,
                       device: device,
                       frameCount: firstChunk,
                       exposureDurationSeconds: nightPlan.exposureDurationSeconds,
                       targetISO: nightPlan.targetISO,
                       useBayerRAW: bayerAvailable,
                       maxDimensions: self.activeMaxDimensions
                   ) {
                    chosenRequest = (bracket.settings, bracket.rawKind, firstChunk, ["night_plan:\(firstChunk)f"])
                } else {
                    let single = RawCaptureEngine.makePhotoSettings(
                        mode: .photo,
                        output: self.photoOutput,
                        maxDimensions: self.activeMaxDimensions,
                        flashMode: .off,
                        includeDepthAndMattes: false
                    )
                    chosenRequest = (single.settings, single.rawKind, 1, ["night_single_fallback"])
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
            let coordinator = PhotoCaptureCoordinator(
                expectedCount: chosenRequest.2,
                rawKind: chosenRequest.1,
                mode: effectiveMode,
                lens: lens,
                initialStages: chosenRequest.3,
                captureStartTime: startTime,
                isoHint: Double(device.iso),
                exposureHint: CMTimeGetSeconds(device.exposureDuration),
                focusPositionHint: device.lensPosition,
                faceBoxes: motionSnap.faces,
                defaults: defaults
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

    private func handleCaptureCompletion(_ captured: CapturedBundlePayload) {
        if let err = captured.error {
            state = .ready
            lastCaptureBanner = "Capture failed: \(err.localizedDescription)"
            diagnostics.log(category: .captureError, severity: .error, message: err.localizedDescription)
            return
        }

        state = .processing(stageText: "Processing \(captured.mode.displayName)…")

        processingQueue.async { [weak self] in
            guard let self else { return }
            let procStart = CFAbsoluteTimeGetCurrent()
            let assetID = UUID()
            let bundle = self.assetManager.layout(for: assetID)
            try? FileManager.default.createDirectory(at: bundle.auxDirectory, withIntermediateDirectories: true)

            var stages = captured.initialStages
            var primaryHEIC = captured.processedFrames.first
            var rawData = captured.rawFrames.first
            var mergedCG: CGImage?
            var mergedCount = max(1, captured.processedFrames.count + captured.rawFrames.count)
            var rejectedCount = 0
            var alignResidual: Double?
            var snrDB: Double?

            // Multi-frame HDR+ or Night Sight merge (supports Bayer DNG linear decode OR processed frames).
            if captured.mode == .hdrPlus || captured.mode == .nightSight {
                var linearFrames: [CGImage] = []
                if !captured.rawFrames.isEmpty {
                    for dng in captured.rawFrames {
                        if let cg = self.hdrEngine.decodeLinearRAW(dngData: dng, draftMode: false) {
                            linearFrames.append(cg)
                        }
                    }
                    stages.append("bayer_linear_decode(\(linearFrames.count))")
                } else {
                    for data in captured.processedFrames {
                        if let src = CGImageSourceCreateWithData(data as CFData, nil),
                           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                            linearFrames.append(cg)
                        }
                    }
                    stages.append("processed_frame_decode(\(linearFrames.count))")
                }

                if let merged = (captured.mode == .nightSight)
                    ? self.nightEngine.processBurst(frameImages: linearFrames, isoEstimate: captured.isoHint, faceBoxes: captured.faceBoxes)
                    : self.hdrEngine.mergeAndToneMap(
                        frameImages: linearFrames,
                        isoEstimate: captured.isoHint,
                        isNightMode: false,
                        hdrStrength: captured.defaults.hdrStrength.isAuto ? 0.72 : captured.defaults.hdrStrength.manualValue,
                        faceBoxes: captured.faceBoxes
                    ) {
                    mergedCG = merged.image
                    mergedCount = merged.framesMerged
                    rejectedCount = merged.framesRejected
                    alignResidual = merged.meanAlignmentResidual
                    snrDB = merged.estimatedSNRBoostDB
                    stages.append(contentsOf: merged.appliedStages)
                }
            }

            // Ensure an original HEIC image always exists (Process Zero keeps untouched DNG + minimal preview).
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

            // Save depth, Portrait matte & semantic mattes from reference photo.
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
                exposureBiasEV: nil,
                focusPosition: captured.focusPositionHint,
                orientation: 1,
                colorSpaceName: "Display P3",
                pixelDimensions: dims,
                rawKind: captured.rawKind,
                hasHDRGainMap: auxInspect?.hasHDRGainMap ?? false,
                depthSource: auxSummary.depthSource,
                hasPortraitEffectsMatte: auxSummary.hasPortraitEffectsMatte,
                capturedSemanticMattes: auxSummary.savedSemanticMattes,
                burstFramesCaptured: captured.rawFrames.count + captured.processedFrames.count,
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
                                allowExperimentalPeopleEstimation: captured.defaults.allowExperimentalEstimatedPeopleForShalielie
                            )
                            saved.hasShalielieCompatCopy = true
                            let updatedMeta = CaptureMetadataRecord(
                                assetID: saved.metadata.assetID,
                                capturedAt: saved.metadata.capturedAt,
                                mode: saved.metadata.mode,
                                lens: saved.metadata.lens,
                                deviceModel: saved.metadata.deviceModel,
                                focalLengthMM: saved.metadata.focalLengthMM,
                                equivalentFocalLength35mm: saved.metadata.equivalentFocalLength35mm,
                                physicalApertureFNumber: saved.metadata.physicalApertureFNumber,
                                exposureTimeSeconds: saved.metadata.exposureTimeSeconds,
                                iso: saved.metadata.iso,
                                exposureBiasEV: saved.metadata.exposureBiasEV,
                                focusPosition: saved.metadata.focusPosition,
                                orientation: saved.metadata.orientation,
                                colorSpaceName: saved.metadata.colorSpaceName,
                                pixelDimensions: saved.metadata.pixelDimensions,
                                rawKind: saved.metadata.rawKind,
                                hasHDRGainMap: saved.metadata.hasHDRGainMap,
                                depthSource: saved.metadata.depthSource,
                                hasPortraitEffectsMatte: saved.metadata.hasPortraitEffectsMatte,
                                capturedSemanticMattes: saved.metadata.capturedSemanticMattes,
                                estimatedMasksGenerated: saved.metadata.estimatedMasksGenerated,
                                burstFramesCaptured: saved.metadata.burstFramesCaptured,
                                burstFramesMerged: saved.metadata.burstFramesMerged,
                                burstFramesRejected: saved.metadata.burstFramesRejected,
                                appliedStages: saved.metadata.appliedStages,
                                alignmentMeanResidual: saved.metadata.alignmentMeanResidual,
                                estimatedSNRBoostDB: saved.metadata.estimatedSNRBoostDB,
                                captureDurationMS: saved.metadata.captureDurationMS,
                                processingDurationMS: saved.metadata.processingDurationMS,
                                shalielieExportSummary: "\(compat.mode): \(compat.textureSummary)"
                            )
                            saved.metadata = updatedMeta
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

    private func resolveDevice(for mode: CaptureMode, lens: CameraLens) -> AVCaptureDevice? {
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

private struct CapturedBundlePayload: @unchecked Sendable {
    let mode: CaptureMode
    let lens: CameraLens
    let rawKind: RawKind
    let initialStages: [String]
    let processedFrames: [Data]
    let rawFrames: [Data]
    let referencePhoto: AVCapturePhoto?
    let isoHint: Double
    let exposureHint: Double
    let focusPositionHint: Float
    let faceBoxes: [NormalizedRect]
    let captureDurationMS: Double
    let defaults: CameraSettingsProfile
    let error: Error?
}

private final class PhotoCaptureCoordinator: NSObject, AVCapturePhotoCaptureDelegate {
    private let expectedCount: Int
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
    private let completion: (CapturedBundlePayload) -> Void

    private var processedFrames: [Data] = []
    private var rawFrames: [Data] = []
    private var referencePhoto: AVCapturePhoto?
    private var firstError: Error?

    init(
        expectedCount: Int,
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
        completion: @escaping (CapturedBundlePayload) -> Void
    ) {
        self.expectedCount = expectedCount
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
        guard let data = photo.fileDataRepresentation() else { return }
        if photo.isRawPhoto {
            rawFrames.append(data)
        } else {
            processedFrames.append(data)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let elapsed = (CFAbsoluteTimeGetCurrent() - captureStartTime) * 1000.0
        _ = expectedCount
        completion(CapturedBundlePayload(
            mode: mode,
            lens: lens,
            rawKind: rawKind,
            initialStages: initialStages,
            processedFrames: processedFrames,
            rawFrames: rawFrames,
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
