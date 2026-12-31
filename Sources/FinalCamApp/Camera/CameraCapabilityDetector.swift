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

        // Front: probe TrueDepth, UltraWide (iPhone 17 Pro Max 18 MP Center Stage on iOS 26/27), and Wide front cameras.
        var frontProbes: [AVCaptureDevice.DeviceType: (AVCaptureDevice, LensCapability)] = [:]
        for ft in [AVCaptureDevice.DeviceType.builtInTrueDepthCamera, .builtInUltraWideCamera, .builtInWideAngleCamera] {
            if let fDev = findDevice(type: ft, position: .front) {
                let cap = probeDevice(fDev, lens: .front)
                frontProbes[ft] = (fDev, cap)
                let msg = "Front probe: \(fDev.localizedName) type=\(ft.rawValue) customExp=\(fDev.isExposureModeSupported(.custom)) max=\(cap.maxPhotoDimension.map { "\($0.width)x\($0.height)" } ?? "nil") dynRatios=\(cap.supportedDynamicAspectRatios.count) smartFraming=\(cap.supportsSmartFraming) formats=\(fDev.formats.count)"
                Task { @MainActor in
                    CameraDiagnostics.shared.log(category: .cameraConfig, message: msg)
                }
            }
        }
        let frontWideCap = frontProbes[.builtInWideAngleCamera]?.1
        let frontUWCap = frontProbes[.builtInUltraWideCamera]?.1
        let primaryFrontBase: LensCapability? = frontProbes[.builtInTrueDepthCamera]?.1 ?? frontUWCap ?? frontWideCap
        if let base = primaryFrontBase {
            let expDonor = [frontWideCap, frontUWCap].compactMap { $0 }.first(where: { $0.supportsManualExposure })
            let useManual = base.supportsManualExposure || (expDonor != nil)
            let mergedDims: [PhotoDimension] = {
                var set = base.supportedDimensions
                for donor in [frontUWCap, frontWideCap].compactMap({ $0 }) {
                    for d in donor.supportedDimensions where !set.contains(d) {
                        set.append(d)
                    }
                }
                return set
            }()
            let mergedMax = mergedDims.max { ($0.width * $0.height) < ($1.width * $1.height) } ?? base.maxPhotoDimension
            let dynRatios = !base.supportedDynamicAspectRatios.isEmpty ? base.supportedDynamicAspectRatios : (frontUWCap?.supportedDynamicAspectRatios ?? [])
            let smartFrame = base.supportsSmartFraming || (frontUWCap?.supportsSmartFraming ?? false)
            physical[.front] = LensCapability(
                lens: base.lens, deviceName: base.deviceName, deviceUniqueID: base.deviceUniqueID,
                isVirtualDevice: base.isVirtualDevice, maxPhotoDimension: mergedMax,
                supportedDimensions: mergedDims, supportsBayerRAW: base.supportsBayerRAW,
                bayerPixelFormats: base.bayerPixelFormats, supportsAppleProRAW: base.supportsAppleProRAW,
                proRAWPixelFormats: base.proRAWPixelFormats, supportsDepth: base.supportsDepth,
                supportsPortraitEffectsMatte: base.supportsPortraitEffectsMatte,
                supportedSemanticMattes: base.supportedSemanticMattes,
                maxBracketedPhotoCount: base.maxBracketedPhotoCount,
                supportsManualExposure: useManual,
                minISO: base.supportsManualExposure ? base.minISO : (expDonor?.minISO ?? base.minISO),
                maxISO: base.supportsManualExposure ? base.maxISO : (expDonor?.maxISO ?? base.maxISO),
                minExposureSeconds: base.supportsManualExposure ? base.minExposureSeconds : (expDonor?.minExposureSeconds ?? base.minExposureSeconds),
                maxExposureSeconds: base.supportsManualExposure ? base.maxExposureSeconds : (expDonor?.maxExposureSeconds ?? base.maxExposureSeconds),
                supportedDynamicAspectRatios: dynRatios,
                supportsSmartFraming: smartFrame,
                switchOverZoomFactors: base.switchOverZoomFactors
            )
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

        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osStr = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return HardwareCapabilityMatrix(
            deviceModelIdentifier: CameraDiagnostics.hardwareIdentifier(),
            osVersion: osStr,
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

    /// Probes a specific camera device using a temporary photo-preset session to accurately query
    /// `AVCapturePhotoOutput` flags (Bayer RAW, ProRAW, Depth, Mattes, Bracket count).
    private static func probeDevice(_ device: AVCaptureDevice, lens: CameraLens) -> LensCapability {
        let format = bestPhotoFormat(for: device)
        let dims = format.supportedMaxPhotoDimensions.map {
            PhotoDimension(width: Int($0.width), height: Int($0.height))
        }
        let maxDim = dims.max { ($0.width * $0.height) < ($1.width * $1.height) }

        var dynamicRatios: [String] = []
        var smartFraming = false
        if #available(iOS 26.0, *) {
            dynamicRatios = format.supportedDynamicAspectRatios.map { "\($0.rawValue)" }
            smartFraming = format.isSmartFramingSupported
        }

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
            try? device.lockForConfiguration()
            device.activeFormat = format
            device.unlockForConfiguration()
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
                    try? device.lockForConfiguration()
                    device.activeFormat = format
                    device.unlockForConfiguration()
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

                // Query bracketed capture count on `bestPhotoFormat` BEFORE switching to depth format (FC-BUG-0060).
                maxBracket = photoOut.maxBracketedCapturePhotoCount

                // 3) Inspect Depth, Portrait matte, and Semantic segmentation mattes.
                // 48 MP maxPhotoDimensions disables depth delivery on Pro iPhones, so fall back to bayerDim (12 MP)
                // and `bestDepthFormat(for:)` when probing depth capability honestly.
                if !photoOut.isDepthDataDeliverySupported, let bd = bayerDim {
                    photoOut.maxPhotoDimensions = bd
                }
                if !photoOut.isDepthDataDeliverySupported, let df = bestDepthFormat(for: device) {
                    try? device.lockForConfiguration()
                    device.activeFormat = df
                    if let ddf = bestDepthDataFormat(for: df) {
                        device.activeDepthDataFormat = ddf
                    }
                    device.unlockForConfiguration()
                    if let dMax = df.supportedMaxPhotoDimensions
                        .filter({ Int($0.width) * Int($0.height) <= 13_000_000 })
                        .max(by: { (Int($0.width) * Int($0.height)) < (Int($1.width) * Int($1.height)) }) {
                        photoOut.maxPhotoDimensions = dMax
                    }
                }
                if photoOut.isDepthDataDeliverySupported {
                    supportsDepth = true
                    photoOut.isDepthDataDeliveryEnabled = true
                    supportsPortraitMatte = photoOut.isPortraitEffectsMatteDeliverySupported
                    if supportsPortraitMatte {
                        photoOut.isPortraitEffectsMatteDeliveryEnabled = true
                    }
                    semanticMattes = photoOut.availableSemanticSegmentationMatteTypes.map { $0.rawValue }
                }
                if maxBracket == 0 {
                    maxBracket = photoOut.maxBracketedCapturePhotoCount
                }
            }
        }
        tempSession.commitConfiguration()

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
        // Require >= 11 MP so 4K 16:9 video formats (8.29 MP) never hijack 12 MP still capture (FC-BUG-0059).
        let photoCandidates = device.formats.filter { fmt in
            guard let maxD = fmt.supportedMaxPhotoDimensions.max(by: { (Int($0.width) * Int($0.height)) < (Int($1.width) * Int($1.height)) }) else {
                return false
            }
            return Int(maxD.width) * Int(maxD.height) >= 11_000_000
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
