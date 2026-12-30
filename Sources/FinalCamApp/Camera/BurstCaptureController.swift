import AVFoundation
import FinalCamCore
import Foundation

/// Constructs hardware-legal `AVCapturePhotoBracketSettings` for HDR+ and Night Sight bursts.
/// Enforces Apple's documented rule that ProRAW cannot be used with bracketed capture and
/// never exceeds `maxBracketedCapturePhotoCount`.
public enum BurstCaptureController {
    public static func makeAutoExposureBracketSettings(
        output: AVCapturePhotoOutput,
        evBiases: [Float],
        useBayerRAW: Bool,
        maxDimensions: CMVideoDimensions?
    ) -> (settings: AVCapturePhotoBracketSettings, rawKind: RawKind)? {
        let maxCount = output.maxBracketedCapturePhotoCount
        guard maxCount >= 2, !evBiases.isEmpty else { return nil }

        let safeBiases = Array(evBiases.prefix(maxCount))
        let bracketItems: [AVCaptureBracketedStillImageSettings] = safeBiases.map { bias in
            AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: bias)
        }

        let bayerFmt = useBayerRAW ? RawCaptureEngine.preferredBayerFormat(in: output) : nil
        let rawKind: RawKind = bayerFmt != nil ? .bayer : .none
        guard HardwareCapabilityMatrix.canBracketCapture(rawKind: rawKind, maxBracketedCount: maxCount) else {
            return nil
        }

        let processedFmt: [String: Any]? = output.availablePhotoCodecTypes.contains(.hevc)
            ? [AVVideoCodecKey: AVVideoCodecType.hevc]
            : [AVVideoCodecKey: AVVideoCodecType.jpeg]

        let bracket = AVCapturePhotoBracketSettings(
            rawPixelFormatType: bayerFmt ?? 0,
            processedFormat: bayerFmt != nil ? nil : processedFmt,
            bracketedSettings: bracketItems
        )
        if bayerFmt != nil {
            bracket.photoQualityPrioritization = .speed
            bracket.isAutoVirtualDeviceFusionEnabled = false
            bracket.isAutoContentAwareDistortionCorrectionEnabled = false
        } else if bracket.availableEmbeddedThumbnailPhotoCodecTypes.contains(.hevc) {
            bracket.embeddedThumbnailPhotoFormat = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: 416,
                AVVideoHeightKey: 416
            ]
        }
        bracket.isLensStabilizationEnabled = output.isLensStabilizationDuringBracketedCaptureSupported
        if let dims = maxDimensions, bayerFmt == nil {
            bracket.maxPhotoDimensions = dims
        }
        return (bracket, rawKind)
    }

    public static func makeManualExposureBracketSettings(
        output: AVCapturePhotoOutput,
        device: AVCaptureDevice,
        frameCount: Int,
        exposureDurationSeconds: Double,
        targetISO: Float,
        evOffsets: [Float] = [],
        useBayerRAW: Bool,
        maxDimensions: CMVideoDimensions?
    ) -> (settings: AVCapturePhotoBracketSettings, rawKind: RawKind)? {
        let maxCount = output.maxBracketedCapturePhotoCount
        guard maxCount >= 2, frameCount >= 2 else { return nil }
        // Virtual multi-lens cameras (`builtInTripleCamera` in Portrait mode) explicitly forbid
        // `AVCaptureManualExposureBracketedStillImageSettings` -> caller must use AE brackets!
        guard !device.isVirtualDevice, device.isExposureModeSupported(.custom) else { return nil }
        let safeCount = min(frameCount, maxCount)

        let format = device.activeFormat
        let minDur = CMTimeGetSeconds(format.minExposureDuration)
        let maxDur = CMTimeGetSeconds(format.maxExposureDuration)
        let clampedISO = min(max(targetISO, format.minISO), format.maxISO)

        // Apply per-frame EV multipliers so Night Sight captures highlight-protecting (-1.2 EV)
        // frames alongside dark-shadow frames instead of identical clipped streetlights!
        let bracketItems: [AVCaptureBracketedStillImageSettings] = (0..<safeCount).map { idx in
            let ev = idx < evOffsets.count ? Double(evOffsets[idx]) : 0.0
            let scaledDur = exposureDurationSeconds * pow(2.0, ev)
            let clampedDur = min(max(scaledDur, minDur), maxDur)
            let rawCM = CMTimeMakeWithSeconds(clampedDur, preferredTimescale: 1_000_000_000)
            let cmDur = CMTimeMaximum(format.minExposureDuration, CMTimeMinimum(format.maxExposureDuration, rawCM))
            return AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                exposureDuration: cmDur,
                iso: clampedISO
            )
        }

        let bayerFmt = useBayerRAW ? RawCaptureEngine.preferredBayerFormat(in: output) : nil
        let rawKind: RawKind = bayerFmt != nil ? .bayer : .none
        guard HardwareCapabilityMatrix.canBracketCapture(rawKind: rawKind, maxBracketedCount: maxCount) else {
            return nil
        }

        let processedFmt: [String: Any]? = output.availablePhotoCodecTypes.contains(.hevc)
            ? [AVVideoCodecKey: AVVideoCodecType.hevc]
            : [AVVideoCodecKey: AVVideoCodecType.jpeg]

        let bracket = AVCapturePhotoBracketSettings(
            rawPixelFormatType: bayerFmt ?? 0,
            processedFormat: bayerFmt != nil ? nil : processedFmt,
            bracketedSettings: bracketItems
        )
        if bayerFmt != nil {
            bracket.photoQualityPrioritization = .speed
            bracket.isAutoVirtualDeviceFusionEnabled = false
            bracket.isAutoContentAwareDistortionCorrectionEnabled = false
        } else if bracket.availableEmbeddedThumbnailPhotoCodecTypes.contains(.hevc) {
            bracket.embeddedThumbnailPhotoFormat = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: 416,
                AVVideoHeightKey: 416
            ]
        }
        bracket.isLensStabilizationEnabled = output.isLensStabilizationDuringBracketedCaptureSupported
        if let dims = maxDimensions, bayerFmt == nil {
            bracket.maxPhotoDimensions = dims
        }
        return (bracket, rawKind)
    }
}
