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
        maxDimensions: CMVideoDimensions?,
        device: AVCaptureDevice? = nil
    ) -> (settings: AVCapturePhotoBracketSettings, rawKind: RawKind)? {
        let maxCount = output.maxBracketedCapturePhotoCount
        guard maxCount >= 2, !evBiases.isEmpty else { return nil }

        let minBias = device?.minExposureTargetBias ?? -8.0
        let maxBias = device?.maxExposureTargetBias ?? 8.0
        let safeBiases = Array(evBiases.prefix(maxCount)).map { min(maxBias, max(minBias, $0)) }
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
        maxDimensions: CMVideoDimensions?,
        maxHandheldShutterSeconds: Double? = nil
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
        let posShutterCap = min(maxDur, max(minDur, maxHandheldShutterSeconds ?? maxDur))
        let clampedISO = min(max(targetISO, format.minISO), format.maxISO)
        let legalRange = CMTimeRange(start: format.minExposureDuration, end: format.maxExposureDuration)

        // Apply per-frame EV offsets cleanly: negative EVs shorten shutter (crisp highlights);
        // positive EVs raise ISO up to maxISO FIRST and respect `maxHandheldShutterSeconds` (FC-BUG-0053, 0073).
        let bracketItems: [AVCaptureBracketedStillImageSettings] = (0..<safeCount).map { idx in
            let ev = min(4.0, max(-4.0, idx < evOffsets.count ? Double(evOffsets[idx]) : 0.0))
            let dur: Double
            let iso: Float
            if ev > 0 {
                let targetProduct = exposureDurationSeconds * Double(clampedISO) * pow(2.0, ev)
                let boostedISO = min(Double(format.maxISO), max(Double(format.minISO), targetProduct / max(minDur, exposureDurationSeconds)))
                iso = Float(boostedISO)
                dur = min(max(targetProduct / max(1.0, boostedISO), minDur), posShutterCap)
            } else {
                iso = clampedISO
                dur = min(max(exposureDurationSeconds * pow(2.0, ev), minDur), maxDur)
            }
            let rawCM = CMTimeMakeWithSeconds(dur, preferredTimescale: 1_000_000_000)
            let cmDur = CMTimeClampToRange(rawCM, range: legalRange)
            return AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                exposureDuration: cmDur,
                iso: iso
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
