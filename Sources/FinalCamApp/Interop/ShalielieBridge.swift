import FinalCamCore
import Foundation
import ImageIO
import StylePortCore

/// Safe wrapper around Shalielie's pure-Swift `StylePortCore` (`v0.7.5-swift`, MITNC-1.0).
///
/// Verified from `StylePortCore/Exif.swift` & `StylePorter.swift`:
/// - Direct `photo-graph` / `add-texture` requires an embedded thumbnail AND `"Apple iOS"` MakerNote.
///   Untouched native `AVCapturePhotoOutput` HEICs contain both; `CGImageDestination`-encoded processed
///   renders do NOT.
/// - Non-native images (processed HDR+/Night renders or non-standard dimensions) are rejected unless
///   the user explicitly enables `allowContainerConversion` (via `RasterImport.convertedForPort`, SDR).
/// NEVER modifies or overwrites FinalCam's original capture.
public final class ShalielieBridge: Sendable {
    public struct ExportOutcome: Sendable {
        public let outputURL: URL
        public let mode: String
        public let textureSummary: String
        public let estimatedPeople: Bool
        public let usedContainerConversion: Bool
        public let warnings: [String]
        public let auxiliaryPreserved: Bool
    }

    public enum BridgeError: LocalizedError {
        case ineligible(String)
        case decodeValidationFailed
        case auxiliaryDataLost(String)

        public var errorDescription: String? {
            switch self {
            case .ineligible(let reason):
                return "Apple Photos Styles 3 export unavailable: \(reason)"
            case .decodeValidationFailed:
                return "Patched HEIC failed ImageIO decode validation; original was kept untouched."
            case .auxiliaryDataLost(let detail):
                return "Patched HEIC dropped auxiliary data (\(detail)); output discarded and original kept untouched."
            }
        }
    }

    public init() {}

    public func checkEligibility(of heicURL: URL, allowSDR: Bool = true) -> StylePorter.Eligibility {
        guard let data = try? Data(contentsOf: heicURL) else { return .unsupported }
        return StylePorter.eligibility(of: data, allowSDR: allowSDR)
    }

    public func exportCompatibleCopy(
        from originalURL: URL,
        to outputURL: URL,
        allowSDR: Bool = true,
        allowContainerConversion: Bool = false,
        allowExperimentalPeopleEstimation: Bool = false
    ) async throws -> ExportOutcome {
        let rawSourceData = try Data(contentsOf: originalURL)
        var workingData = rawSourceData
        var usedConversion = false

        let initialEligibility = StylePorter.eligibility(of: rawSourceData, allowSDR: allowSDR)
        switch initialEligibility {
        case .alreadyStyled:
            throw BridgeError.ineligible("Photo already contains iOS 27 Texture/Grain metadata.")
        case .unsupported:
            guard allowContainerConversion else {
                throw BridgeError.ineligible("HEIC lacks an embedded thumbnail, Apple iOS MakerNote, or native StyleDeltaMap dimensions. Enable Container Conversion to wrap as an experimental SDR HEIC.")
            }
            if let converted = try RasterImport.convertedForPort(rawSourceData, captureDate: Date(), allowSDR: allowSDR) {
                workingData = converted
                usedConversion = true
            } else {
                throw BridgeError.ineligible("Container conversion returned no compatible HEIC.")
            }
        case .addTexture, .port:
            break
        }

        let beforeAux = MetadataPreservationManager.inspectAuxiliaryData(in: rawSourceData)

        let options = StylePortOptions(
            analyzePhoto: true,
            texture: true,
            livePhoto: false,
            sdr: allowSDR || usedConversion,
            converted: usedConversion,
            detectPeople: allowExperimentalPeopleEstimation
        )

        let result = try StylePorter().patch(workingData, options: options)

        guard let source = CGImageSourceCreateWithData(result.data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              cg.width > 0, cg.height > 0 else {
            throw BridgeError.decodeValidationFailed
        }

        let afterAux = MetadataPreservationManager.inspectAuxiliaryData(in: result.data)
        var lost: [String] = []
        if !usedConversion, let b = beforeAux, let a = afterAux {
            if b.hasHDRGainMap && !a.hasHDRGainMap { lost.append("HDR gain map") }
            if b.hasDepthData && !a.hasDepthData { lost.append("depth map") }
            if b.hasPortraitEffectsMatte && !a.hasPortraitEffectsMatte { lost.append("Portrait matte") }
        }
        if !lost.isEmpty {
            throw BridgeError.auxiliaryDataLost(lost.joined(separator: ", "))
        }

        try result.data.write(to: outputURL, options: [.atomic])

        let didConvert = usedConversion
        await MainActor.run {
            CameraDiagnostics.shared.log(
                category: .shalielie,
                message: "Exported compatible HEIC via StylePortCore (\(result.report.mode.rawValue)).",
                details: [
                    "texture": result.report.texture,
                    "estimatedPeople": "\(result.report.estimatedPeople)",
                    "containerConversion": "\(didConvert)",
                    "warnings": "\(result.report.warnings.count)"
                ]
            )
        }

        return ExportOutcome(
            outputURL: outputURL,
            mode: result.report.mode.rawValue,
            textureSummary: result.report.texture,
            estimatedPeople: result.report.estimatedPeople,
            usedContainerConversion: usedConversion,
            warnings: result.report.warnings,
            auxiliaryPreserved: lost.isEmpty
        )
    }
}
