import AVFoundation
import FinalCamCore
import Foundation

/// Builds validated single-frame RAW/ProRAW/Process Zero `AVCapturePhotoSettings`
/// strictly honoring runtime-discovered `availableRawPhotoPixelFormatTypes`.
public enum RawCaptureEngine {
    public static func preferredBayerFormat(in output: AVCapturePhotoOutput) -> OSType? {
        output.availableRawPhotoPixelFormatTypes.first {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }
    }

    public static func preferredProRAWFormat(in output: AVCapturePhotoOutput) -> OSType? {
        guard output.isAppleProRAWEnabled else { return nil }
        return output.availableRawPhotoPixelFormatTypes.first {
            AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
        }
    }

    public static func makePhotoSettings(
        mode: CaptureMode,
        output: AVCapturePhotoOutput,
        maxDimensions: CMVideoDimensions?,
        flashMode: AVCaptureDevice.FlashMode,
        includeDepthAndMattes: Bool,
        preferProcessedCompanion: Bool = true,
        isManualExposure: Bool = false
    ) -> (settings: AVCapturePhotoSettings, rawKind: RawKind) {
        let hevcFormat: [String: Any]? = (output.availablePhotoCodecTypes.contains(.hevc) && preferProcessedCompanion)
            ? [AVVideoCodecKey: AVVideoCodecType.hevc]
            : (preferProcessedCompanion ? [AVVideoCodecKey: AVVideoCodecType.jpeg] : nil)

        var settings: AVCapturePhotoSettings
        var rawKind: RawKind = .none

        switch mode {
        case .proRAW:
            if let proFmt = preferredProRAWFormat(in: output) {
                // Pure DNG (`processedFormat: nil`) avoids codec/dimension conflicts across 0.5× / 1× / 4× lenses.
                settings = AVCapturePhotoSettings(rawPixelFormatType: proFmt)
                rawKind = .appleProRAW
            } else {
                settings = AVCapturePhotoSettings(format: hevcFormat ?? [AVVideoCodecKey: AVVideoCodecType.jpeg])
            }

        case .bayerRAW:
            if let bayerFmt = preferredBayerFormat(in: output) {
                settings = AVCapturePhotoSettings(rawPixelFormatType: bayerFmt)
                rawKind = .bayer
            } else {
                settings = AVCapturePhotoSettings(format: hevcFormat ?? [AVVideoCodecKey: AVVideoCodecType.jpeg])
            }

        case .processZero:
            // On lenses with Bayer RAW (rear 0.5×/1×/4×): pure un-fused sensor DNG (`processedFormat: nil`).
            // On lenses without Bayer RAW (Front TrueDepth): lowest-processing HEIC Apple permits!
            if let bayerFmt = preferredBayerFormat(in: output) {
                settings = AVCapturePhotoSettings(rawPixelFormatType: bayerFmt)
                rawKind = .bayer
            } else {
                settings = AVCapturePhotoSettings(format: hevcFormat ?? [AVVideoCodecKey: AVVideoCodecType.jpeg])
            }

        case .photo, .pro, .portrait, .hdrPlus, .nightSight:
            settings = AVCapturePhotoSettings(format: hevcFormat ?? [AVVideoCodecKey: AVVideoCodecType.jpeg])
        }

        if let dims = maxDimensions, rawKind != .bayer {
            settings.maxPhotoDimensions = dims
        }

        // Request an embedded HEVC thumbnail item (`thmb` with `hvcC`/`ispe`/`pixi`) so Shalielie's
        // StylePortCore can graft Styles 3 directly onto FinalCam's native HEIC item graph while
        // preserving HDR gain maps, depth, Portrait matte, and semantic mattes (zero SDR wrap!).
        if rawKind == .none, settings.availableEmbeddedThumbnailPhotoCodecTypes.contains(.hevc) {
            settings.embeddedThumbnailPhotoFormat = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: 416,
                AVVideoHeightKey: 416
            ]
        }

        if output.supportedFlashModes.contains(flashMode) {
            settings.flashMode = flashMode
        }

        // Use `.balanced` (or max) on Apple ProRAW when manual exposure is active instead of `.speed`
        // to avoid hardware/format-specific ProRAW `.speed` rejections on iPhone.
        // Traditional Bayer RAW and minimal-processing Zero mode continue using `.speed`.
        if rawKind == .appleProRAW {
            settings.photoQualityPrioritization = isManualExposure ? .balanced : output.maxPhotoQualityPrioritization
        } else if rawKind == .bayer || mode == .processZero || isManualExposure {
            settings.photoQualityPrioritization = .speed
            settings.isAutoVirtualDeviceFusionEnabled = false
            settings.isAutoContentAwareDistortionCorrectionEnabled = false
            settings.isAutoRedEyeReductionEnabled = false
        } else {
            settings.photoQualityPrioritization = output.maxPhotoQualityPrioritization
        }

        // Never request depth delivery alongside Bayer RAW or Apple ProRAW (unsupported combinations).
        if includeDepthAndMattes && rawKind == .none && output.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
            if output.isPortraitEffectsMatteDeliveryEnabled {
                settings.isPortraitEffectsMatteDeliveryEnabled = true
                settings.embedsPortraitEffectsMatteInPhoto = true
            }
            if !output.enabledSemanticSegmentationMatteTypes.isEmpty {
                settings.enabledSemanticSegmentationMatteTypes = output.enabledSemanticSegmentationMatteTypes
            }
        }

        return (settings, rawKind)
    }
}
