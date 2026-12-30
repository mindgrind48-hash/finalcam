import ARKit
import AVFoundation
import FinalCamCore
import Foundation
import UIKit

/// Dynamically queries actual iPhone hardware capabilities via AVFoundation and ARKit.
/// Never guesses or hardcodes resolution, RAW, ProRAW, depth, or bracket support.
public enum CameraCapabilityDetector {
    public static func detectAll() -> HardwareCapabilityMatrix {
        var physical: [CameraLens: LensCapability] = [:]

        let mapping: [(CameraLens, AVCaptureDevice.DeviceType, AVCaptureDevice.Position)] = [
            (.ultraWide, .builtInUltraWideCamera, .back),
            (.main, .builtInWideAngleCamera, .back),
            (.telephoto, .builtInTelephotoCamera, .back)
        ]

        for (lens, type, pos) in mapping {
            if let device = findDevice(type: type, position: pos) {
                physical[lens] = probeDevice(device, lens: lens)
            }
        }

        // Front: prefer TrueDepth (provides hardware depth + Portrait mattes), else wide front camera.
        // Log custom exposure capability on ALL front camera devices for diagnostics.
        for ft in [AVCaptureDevice.DeviceType.builtInTrueDepthCamera, .builtInWideAngleCamera] {
            if let fDev = findDevice(type: ft, position: .front) {
                let msg = "Front probe: \(fDev.localizedName) type=\(ft.rawValue) customExp=\(fDev.isExposureModeSupported(.custom)) formats=\(fDev.formats.count)"
                Task { @MainActor in
                    CameraDiagnostics.shared.log(category: .cameraConfig, message: msg)
                }
            }
        }
        let frontManualOK = findDevice(type: .builtInWideAngleCamera, position: .front)?.isExposureModeSupported(.custom) ?? false
        if let frontTrueDepth = findDevice(type: .builtInTrueDepthCamera, position: .front) {
            var cap = probeDevice(frontTrueDepth, lens: .front)
            if !cap.supportsManualExposure && frontManualOK {
                cap = LensCapability(
                    lens: cap.lens, deviceName: cap.deviceName, deviceUniqueID: cap.deviceUniqueID,
                    isVirtualDevice: cap.isVirtualDevice, maxPhotoDimension: cap.maxPhotoDimension,
                    supportedDimensions: cap.supportedDimensions, supportsBayerRAW: cap.supportsBayerRAW,
                    bayerPixelFormats: cap.bayerPixelFormats, supportsAppleProRAW: cap.supportsAppleProRAW,
                    proRAWPixelFormats: cap.proRAWPixelFormats, supportsDepth: cap.supportsDepth,
                    supportsPortraitEffectsMatte: cap.supportsPortraitEffectsMatte,
                    supportedSemanticMattes: cap.supportedSemanticMattes,
                    maxBracketedPhotoCount: cap.maxBracketedPhotoCount,
                    supportsManualExposure: true, minISO: cap.minISO, maxISO: cap.maxISO,
                    minExposureSeconds: cap.minExposureSeconds, maxExposureSeconds: cap.maxExposureSeconds,
                    supportedDynamicAspectRatios: cap.supportedDynamicAspectRatios,
                    supportsSmartFraming: cap.supportsSmartFraming,
                    switchOverZoomFactors: cap.switchOverZoomFactors
                )
            }
            physical[.front] = cap
        } else if let frontWide = findDevice(type: .builtInWideAngleCamera, position: .front) {
            physical[.front] = probeDevice(frontWide, lens: .front)
        }

        var virtualBack: LensCapability?
        if let triple = findDevice(type: .builtInTripleCamera, position: .back) {
            virtualBack = probeDevice(triple, lens: .main)
        } else if let dualWide = findDevice(type: .builtInDualWideCamera, position: .back) {
            virtualBack = probeDevice(dualWide, lens: .main)
        } else if let dual = findDevice(type: .builtInDualCamera, position: .back) {
            virtualBack = probeDevice(dual, lens: .main)
        }

        let hasLiDAR = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
            || ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)

        return HardwareCapabilityMatrix(
            deviceModelIdentifier: CameraDiagnostics.hardwareIdentifier(),
            osVersion: UIDevice.current.systemVersion,
            physicalCapabilities: physical,
            virtualBackDepthCapability: virtualBack,
            hasLiDARSupport: hasLiDAR
        )
    }

    public static func findDevice(type: AVCaptureDevice.DeviceType, position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [type],
            mediaType: .video,
            position: position
        ).devices.first
    }

    /// Safely acquires `AVCaptureDevice` configuration lock before running `body`;
    /// never calls `unlockForConfiguration()` or modifies hardware properties if locking fails.
    @discardableResult
    public static func withDeviceLock<T>(_ device: AVCaptureDevice, _ body: () throws -> T) rethrows -> T? {
        try DeviceLockHelper.withLock(
            lock: { try device.lockForConfiguration() },
            unlock: { device.unlockForConfiguration() },
            onLockFailure: { error in
                let msg = "Device lockForConfiguration failed on \(device.localizedName): \(error.localizedDescription)"
                Task { @MainActor in
                    CameraDiagnostics.shared.log(category: .cameraConfig, severity: .warning, message: msg)
                }
            },
            body
        )
    }

    /// Probes a specific camera device using a temporary photo-preset session to accurately query
    /// `AVCapturePhotoOutput` flags (Bayer RAW, ProRAW, Depth, Mattes, Bracket count).
    private static func probeDevice(_ device: AVCaptureDevice, lens: CameraLens) -> LensCapability {
        let preferredFormat = bestPhotoFormat(for: device)
        var format = preferredFormat
        var dynamicRatios: [String] = []
        var smartFraming = false

        var supportsBayer = false
        var bayerFormats: [UInt32] = []
        var supportsProRAW = false
        var proRAWFormats: [UInt32] = []
        var supportsDepth = false
        var supportsPortraitMatte = false
        var semanticMattes: [String] = []
        var maxBracket = 0

        let tempSession = AVCaptureSession()
        tempSession.beginConfiguration()
        tempSession.sessionPreset = .inputPriority
        if let input = try? AVCaptureDeviceInput(device: device), tempSession.canAddInput(input) {
            tempSession.addInput(input)
            let lockedInitial = withDeviceLock(device) {
                device.activeFormat = preferredFormat
            } != nil
            if !lockedInitial {
                format = device.activeFormat
            }
            let photoOut = AVCapturePhotoOutput()
            if tempSession.canAddOutput(photoOut) {
                tempSession.addOutput(photoOut)
                photoOut.maxPhotoQualityPrioritization = .quality

                // 1) CRITICAL FIX: On iPhone 15/16/17 Pro 48 MP Fusion sensors, Apple exposes Bayer RAW
                // ONLY at 12 MP (4032×3024), NOT at 48 MP (8064×6048) — and `availableRawPhotoPixelFormatTypes`
                // is filtered dynamically by `photoOut.maxPhotoDimensions`! Probe at 12 MP FIRST.
                let bayerDim = format.supportedMaxPhotoDimensions
                    .filter { Int($0.width) * Int($0.height) <= 13_000_000 }
                    .max(by: { (Int($0.width) * Int($0.height)) < (Int($1.width) * Int($1.height)) })
                    ?? format.supportedMaxPhotoDimensions.min(by: { (Int($0.width) * Int($0.height)) < (Int($1.width) * Int($1.height)) })
                if let bd = bayerDim {
                    photoOut.maxPhotoDimensions = bd
                }
                for fmt in photoOut.availableRawPhotoPixelFormatTypes {
                    if AVCapturePhotoOutput.isBayerRAWPixelFormat(fmt) {
                        supportsBayer = true
                        if !bayerFormats.contains(fmt) { bayerFormats.append(fmt) }
                    }
                }
                // Secondary fallback: probe `.photo` preset if `.inputPriority` hid Bayer RAW.
                if !supportsBayer && !lens.isFront {
                    tempSession.sessionPreset = .photo
                    if let bd = bayerDim { photoOut.maxPhotoDimensions = bd }
                    for fmt in photoOut.availableRawPhotoPixelFormatTypes {
                        if AVCapturePhotoOutput.isBayerRAWPixelFormat(fmt) {
                            supportsBayer = true
                            if !bayerFormats.contains(fmt) { bayerFormats.append(fmt) }
                        }
                    }
                    tempSession.sessionPreset = .inputPriority
                    if lockedInitial {
                        let restored = withDeviceLock(device) {
                            device.activeFormat = preferredFormat
                        } != nil
                        if !restored {
                            format = device.activeFormat
                        }
                    } else {
                        format = device.activeFormat
                    }
                }

                // 2) Now switch to max dimensions (48 MP if supported) to inspect Apple ProRAW.
                if let maxD = format.supportedMaxPhotoDimensions.max(by: { (Int($0.width) * Int($0.height)) < (Int($1.width) * Int($1.height)) }) {
                    photoOut.maxPhotoDimensions = maxD
                }
                if photoOut.isAppleProRAWSupported {
                    supportsProRAW = true
                    photoOut.isAppleProRAWEnabled = true
                    for fmt in photoOut.availableRawPhotoPixelFormatTypes {
                        if AVCapturePhotoOutput.isAppleProRAWPixelFormat(fmt) {
                            proRAWFormats.append(fmt)
                        }
                    }
                    photoOut.isAppleProRAWEnabled = false
                }

                // 3) Inspect Depth, Portrait matte, and Semantic segmentation mattes.
                if photoOut.isDepthDataDeliverySupported {
                    supportsDepth = true
                    photoOut.isDepthDataDeliveryEnabled = true
                    supportsPortraitMatte = photoOut.isPortraitEffectsMatteDeliverySupported
                    if supportsPortraitMatte {
                        photoOut.isPortraitEffectsMatteDeliveryEnabled = true
                    }
                    semanticMattes = photoOut.availableSemanticSegmentationMatteTypes.map { $0.rawValue }
                }

                maxBracket = photoOut.maxBracketedCapturePhotoCount
            }
        }
        tempSession.commitConfiguration()

        let dims = format.supportedMaxPhotoDimensions.map {
            PhotoDimension(width: Int($0.width), height: Int($0.height))
        }
        let maxDim = dims.max { ($0.width * $0.height) < ($1.width * $1.height) }
        if #available(iOS 26.0, *) {
            dynamicRatios = format.supportedDynamicAspectRatios.map { "\($0.rawValue)" }
            smartFraming = format.isSmartFramingSupported
        }

        let switchFactors = device.isVirtualDevice
            ? device.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
            : []

        return LensCapability(
            lens: lens,
            deviceName: device.localizedName,
            deviceUniqueID: device.uniqueID,
            isVirtualDevice: device.isVirtualDevice,
            maxPhotoDimension: maxDim,
            supportedDimensions: dims,
            supportsBayerRAW: supportsBayer,
            bayerPixelFormats: bayerFormats,
            supportsAppleProRAW: supportsProRAW,
            proRAWPixelFormats: proRAWFormats,
            supportsDepth: supportsDepth,
            supportsPortraitEffectsMatte: supportsPortraitMatte,
            supportedSemanticMattes: semanticMattes,
            maxBracketedPhotoCount: maxBracket,
            supportsManualExposure: device.isExposureModeSupported(.custom),
            minISO: format.minISO,
            maxISO: format.maxISO,
            minExposureSeconds: CMTimeGetSeconds(format.minExposureDuration),
            maxExposureSeconds: CMTimeGetSeconds(format.maxExposureDuration),
            supportedDynamicAspectRatios: dynamicRatios,
            supportsSmartFraming: smartFraming,
            switchOverZoomFactors: switchFactors
        )
    }

    /// Selects a true high-quality 4:3 **still photo** format (never preferring `isVideoHDRSupported` video formats!).
    /// Breaks ties by highest `maxISO` (e.g. ISO 20,000+) and longest `maxExposureDuration`.
    /// When `preferHighISO12MP == true` (12MP Pro/Night), prioritizes highest `maxISO` among `>= 12 MP` photo formats!
    public static func bestPhotoFormat(for device: AVCaptureDevice, preferHighISO12MP: Bool = false) -> AVCaptureDevice.Format {
        let photoCandidates = device.formats.filter { fmt in
            guard let maxD = fmt.supportedMaxPhotoDimensions.max(by: { (Int($0.width) * Int($0.height)) < (Int($1.width) * Int($1.height)) }) else {
                return false
            }
            return Int(maxD.width) * Int(maxD.height) >= 8_000_000
        }
        let pool = photoCandidates.isEmpty ? device.formats : photoCandidates

        return pool.max { a, b in
            if preferHighISO12MP {
                if a.isHighestPhotoQualitySupported != b.isHighestPhotoQualitySupported {
                    return !a.isHighestPhotoQualitySupported && b.isHighestPhotoQualitySupported
                }
                if abs(a.maxISO - b.maxISO) > 50 { return a.maxISO < b.maxISO }
            }
            let aMax = a.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
            let bMax = b.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
            if aMax != bMax { return aMax < bMax }
            if a.isHighestPhotoQualitySupported != b.isHighestPhotoQualitySupported {
                return !a.isHighestPhotoQualitySupported && b.isHighestPhotoQualitySupported
            }
            if abs(a.maxISO - b.maxISO) > 50 { return a.maxISO < b.maxISO }
            let aDur = CMTimeGetSeconds(a.maxExposureDuration)
            let bDur = CMTimeGetSeconds(b.maxExposureDuration)
            return aDur < bDur
        } ?? device.activeFormat
    }

    public static func bestDepthFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func pixels(_ f: AVCaptureDevice.Format) -> Int {
            f.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
        }
        return device.formats.filter { !$0.supportedDepthDataFormats.isEmpty }
            .max { a, b in
                let pa = pixels(a), pb = pixels(b)
                if pa != pb { return pa < pb }
                if a.isHighestPhotoQualitySupported != b.isHighestPhotoQualitySupported {
                    return !a.isHighestPhotoQualitySupported && b.isHighestPhotoQualitySupported
                }
                if abs(a.maxISO - b.maxISO) > 50 { return a.maxISO < b.maxISO }
                return CMTimeGetSeconds(a.maxExposureDuration) < CMTimeGetSeconds(b.maxExposureDuration)
            }
    }

    public static func bestDepthDataFormat(for format: AVCaptureDevice.Format) -> AVCaptureDevice.Format? {
        format.supportedDepthDataFormats.filter {
            let t = CMFormatDescriptionGetMediaSubType($0.formatDescription)
            return t == kCVPixelFormatType_DepthFloat16 || t == kCVPixelFormatType_DisparityFloat16
        }.max {
            CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
        }
    }
}
