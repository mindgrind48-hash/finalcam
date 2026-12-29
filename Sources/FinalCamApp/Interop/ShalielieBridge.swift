import FinalCamCore
import Foundation
import ImageIO
import StylePortCore

/// Safe wrapper around Shalielie's pure-Swift `StylePortCore` (`v0.7.5-swift`, MITNC-1.0).
/// NEVER modifies or overwrites FinalCam's original capture; validates decoding & auxiliary preservation
/// before persisting `<id>/photos_compat.heic`.
public final class ShalielieBridge: Sendable {
    public struct ExportOutcome: Sendable {
        public let outputURL: URL
        public let mode: String
        public let textureSummary: String
        public let estimatedPeople: Bool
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

    /// Exports an Apple Photos iOS 27 Texture/Grain-compatible HEIC copy alongside the original.
    /// `allowExperimentalPeopleEstimation` defaults to `false` so FinalCam never fabricates Apple's private mattes silently.
    public func exportCompatibleCopy(
        from originalURL: URL,
        to outputURL: URL,
        allowSDR: Bool = true,
        allowExperimentalPeopleEstimation: Bool = false
    ) async throws -> ExportOutcome {
        let originalData = try Data(contentsOf: originalURL)
        let eligibility = StylePorter.eligibility(of: originalData, allowSDR: allowSDR)

        switch eligibility {
        case .unsupported:
            throw BridgeError.ineligible("HEIC lacks supported thumbnail, Apple MakerNote, or native StyleDeltaMap dimensions.")
        case .alreadyStyled:
            throw BridgeError.ineligible("Photo already contains iOS 27 Texture/Grain metadata.")
        case .addTexture, .port:
            break
        }

        let beforeAux = MetadataPreservationManager.inspectAuxiliaryData(in: originalData)

        let options = StylePortOptions(
            analyzePhoto: true,
            texture: true,
            livePhoto: false,
            sdr: allowSDR,
            converted: false,
            detectPeople: allowExperimentalPeopleEstimation
        )

        let result = try StylePorter().patch(originalData, options: options)

        // Validate patched HEIC actually decodes cleanly.
        guard let source = CGImageSourceCreateWithData(result.data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              cg.width > 0, cg.height > 0 else {
            throw BridgeError.decodeValidationFailed
        }

        // Verify source auxiliary items were not silently dropped.
        let afterAux = MetadataPreservationManager.inspectAuxiliaryData(in: result.data)
        var lost: [String] = []
        if let b = beforeAux, let a = afterAux {
            if b.hasHDRGainMap && !a.hasHDRGainMap { lost.append("HDR gain map") }
            if b.hasDepthData && !a.hasDepthData { lost.append("depth map") }
            if b.hasPortraitEffectsMatte && !a.hasPortraitEffectsMatte { lost.append("Portrait matte") }
        }
        if !lost.isEmpty {
            throw BridgeError.auxiliaryDataLost(lost.joined(separator: ", "))
        }

        try result.data.write(to: outputURL, options: [.atomic])

        await MainActor.run {
            CameraDiagnostics.shared.log(
                category: .shalielie,
                message: "Exported compatible HEIC via StylePortCore (\(result.report.mode.rawValue)).",
                details: [
                    "texture": result.report.texture,
                    "estimatedPeople": "\(result.report.estimatedPeople)",
                    "warnings": "\(result.report.warnings.count)"
                ]
            )
        }

        return ExportOutcome(
            outputURL: outputURL,
            mode: result.report.mode.rawValue,
            textureSummary: result.report.texture,
            estimatedPeople: result.report.estimatedPeople,
            warnings: result.report.warnings,
            auxiliaryPreserved: lost.isEmpty
        )
    }
}
