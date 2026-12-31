import CoreLocation
import FinalCamCore
import Foundation
import ImageIO
import Photos
import StylePortCore
import UniformTypeIdentifiers

/// Safe wrapper around Shalielie's pure-Swift `StylePortCore` (`v0.7.5-swift`, MITNC-1.0).
///
/// v4 fix:
/// - `StylePortCore/Texture.swift` now forwards `options.detectPeople` into `softSkinPeople`,
///   so **Soft Skin** works alongside Glow & Grain on native iPhone 16/17 HEICs!
/// - Exposes `findFacesSkipped`, `estimatedPeople`, `warnings`, and `mode`.
/// - Adds `importAndPatchPHAsset(...)` mirroring Palettify's exact `PHAssetResourceManager`
///   untouched-original bytes import workflow (preserving date, location, favorite & albums!).
/// NEVER modifies or overwrites FinalCam's original capture.
public final class ShalielieBridge: Sendable {
    public struct ExportOutcome: Sendable {
        public let outputURL: URL
        public let mode: String
        public let textureSummary: String
        public let estimatedPeople: Bool
        public let findFacesSkipped: String?
        public let hasSkinMatte: Bool
        public let hasPortraitMatte: Bool
        public let usedContainerConversion: Bool
        public let warnings: [String]
        public let auxiliaryPreserved: Bool
    }

    public struct LibraryImportOutcome: Sendable {
        public let createdAssetIdentifier: String?
        public let mode: String
        public let textureSummary: String
        public let estimatedPeople: Bool
        public let findFacesSkipped: String?
        public let hasSkinMatte: Bool
        public let hasPortraitMatte: Bool
        public let usedContainerConversion: Bool
        public let warnings: [String]
    }

    public enum BridgeError: LocalizedError {
        case ineligible(String)
        case decodeValidationFailed
        case auxiliaryDataLost(String)
        case photoLibraryDenied
        case originalResourceUnavailable

        public var errorDescription: String? {
            switch self {
            case .ineligible(let reason):
                return "Apple Photos Styles 3 export unavailable: \(reason)"
            case .decodeValidationFailed:
                return "Patched HEIC failed ImageIO decode validation; original was kept untouched."
            case .auxiliaryDataLost(let detail):
                return "Patched HEIC dropped auxiliary data (\(detail)); output discarded and original kept untouched."
            case .photoLibraryDenied:
                return "Photo Library read/write permission denied. Allow access in iOS Settings."
            case .originalResourceUnavailable:
                return "Could not read original photo bytes from Apple Photos."
            }
        }
    }

    public init() {}

    public func checkEligibility(of heicURL: URL, allowSDR: Bool = true) -> StylePorter.Eligibility {
        guard let data = try? Data(contentsOf: heicURL) else { return .unsupported }
        return StylePorter.eligibility(of: data, allowSDR: allowSDR)
    }

    public func checkEligibility(of data: Data, allowSDR: Bool = true, allowAnyImage: Bool = false) -> StylePorter.Eligibility {
        let elig = StylePorter.eligibility(of: data, allowSDR: allowSDR)
        if elig == .unsupported, allowAnyImage, CGImageSourceCreateWithData(data as CFData, nil) != nil {
            return .port
        }
        return elig
    }

    public func exportCompatibleCopy(
        from originalURL: URL,
        to outputURL: URL,
        allowSDR: Bool = true,
        allowContainerConversion: Bool = false,
        allowExperimentalPeopleEstimation: Bool = true
    ) async throws -> ExportOutcome {
        let rawSourceData = try Data(contentsOf: originalURL)
        return try await patchAndWrite(
            rawSourceData: rawSourceData,
            to: outputURL,
            captureDate: Self.extractCaptureDate(from: rawSourceData) ?? Date(),
            allowSDR: allowSDR,
            allowContainerConversion: allowContainerConversion,
            allowExperimentalPeopleEstimation: allowExperimentalPeopleEstimation
        )
    }

    /// **Hybrid Tile Swap**: Grafts an Anchor-aligned merged HDR+/Night image's pixels into the
    /// Anchor HEIC's intact ISO-BMFF item graph (preserving Depth, Disparity, Portrait matte,
    /// Semantic mattes, XMP sidecars, Exif, and MakerNote face metadata), drops the mismatched
    /// unmerged `HDRGainMap`, recomputes Styles 3 linear scene stats from the new merged thumbnail,
    /// and patches with `StylePorter` (`sdr: true`, `converted: false`).
    public func exportMergedWithAnchorMetadata(
        anchorURL: URL,
        mergedURL: URL,
        to outputURL: URL,
        allowExperimentalPeopleEstimation: Bool = true
    ) async throws -> ExportOutcome {
        guard let mergedCG = ProcessingPipeline.loadDisplayCGImage(from: mergedURL, maxDimension: 8064) else {
            throw BridgeError.decodeValidationFailed
        }
        return try await exportMergedWithAnchorCG(
            anchorURL: anchorURL,
            mergedCGImage: mergedCG,
            to: outputURL,
            allowExperimentalPeopleEstimation: allowExperimentalPeopleEstimation
        )
    }

    /// Hybrid Tile Swap entry point accepting an already-rendered `CGImage` (e.g., **Merged + Gallery Edits**).
    public func exportMergedWithAnchorCG(
        anchorURL: URL,
        mergedCGImage: CGImage,
        to outputURL: URL,
        allowExperimentalPeopleEstimation: Bool = true
    ) async throws -> ExportOutcome {
        let anchorData = try Data(contentsOf: anchorURL)
        let swappedData = try StylePorter.replacePrimaryPixels(
            in: anchorData,
            with: mergedCGImage,
            dropHDRGainMap: true
        )
        return try await patchAndWrite(
            rawSourceData: swappedData,
            to: outputURL,
            captureDate: Self.extractCaptureDate(from: anchorData) ?? Date(),
            allowSDR: true,
            allowContainerConversion: false,
            allowExperimentalPeopleEstimation: allowExperimentalPeopleEstimation,
            expectHDRGainMapDropped: true
        )
    }

    /// Reads untouched original bytes from an Apple Photos `PHAsset` via `PHAssetResourceManager`
    /// (identical to Palettify's `PhotoLibraryService`), patches with `StylePortCore` (including
    /// **Soft Skin + Glow + Grain**), and saves a new `_PhotographicStyle.HEIC` preserving date,
    /// GPS location, favorite flag, and album memberships!
    public func importAndPatchPHAsset(
        _ asset: PHAsset,
        allowSDR: Bool = true,
        allowAnyImage: Bool = false,
        detectPeople: Bool = true,
        textureOnly: Bool = false
    ) async throws -> LibraryImportOutcome {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw BridgeError.photoLibraryDenied
        }

        let resources = PHAssetResource.assetResources(for: asset)
        guard let photoRes = resources.first(where: { $0.type == .photo }) else {
            throw BridgeError.originalResourceUnavailable
        }
        var rawData = try await Self.readResourceData(photoRes)
        let origEligibility = StylePorter.eligibility(of: rawData, allowSDR: allowSDR)
        let isAddTex = origEligibility == .addTexture
        // Only strip depth AFTER verifying source is readable & eligible (or Any Image enabled) (FC-BUG-0165).
        if textureOnly, (origEligibility != .unsupported || allowAnyImage),
           let stripped = MetadataPreservationManager.stripDepthAuxiliary(from: rawData) {
            rawData = stripped
        }

        let baseName = (photoRes.originalFilename as NSString).deletingPathExtension
        let outName = baseName + (isAddTex ? "_TextureGrain.HEIC" : "_PhotographicStyle.HEIC")
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinalCam_Import_\(UUID().uuidString)_\(outName)")
        defer { try? FileManager.default.removeItem(at: outURL) }

        let outcome = try await patchAndWrite(
            rawSourceData: rawData,
            to: outURL,
            captureDate: asset.creationDate ?? Date(),
            allowSDR: allowSDR,
            allowContainerConversion: allowAnyImage || textureOnly,
            allowExperimentalPeopleEstimation: detectPeople
        )

        // Capture metadata & albums before saving the new styled copy.
        let creationDate = asset.creationDate
        let location = asset.location
        let isFavorite = asset.isFavorite
        var albumIDs: [String] = []
        let albums = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        albums.enumerateObjects { col, _, _ in
            if col.canPerform(.addContent) { albumIDs.append(col.localIdentifier) }
        }
        var fetchedAlbums: [PHAssetCollection] = []
        if !albumIDs.isEmpty {
            let colFetch = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: albumIDs, options: nil)
            colFetch.enumerateObjects { col, _, _ in fetchedAlbums.append(col) }
        }

        let createdBox = CreatedIDBox()
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let opts = PHAssetResourceCreationOptions()
            opts.originalFilename = outName
            opts.uniformTypeIdentifier = UTType.heic.identifier
            opts.shouldMoveFile = false
            req.addResource(with: .photo, fileURL: outURL, options: opts)
            req.creationDate = creationDate
            req.location = location
            req.isFavorite = isFavorite
            if let placeholder = req.placeholderForCreatedAsset {
                createdBox.identifier = placeholder.localIdentifier
                for album in fetchedAlbums {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                }
            }
        }

        return LibraryImportOutcome(
            createdAssetIdentifier: createdBox.identifier,
            mode: outcome.mode,
            textureSummary: outcome.textureSummary,
            estimatedPeople: outcome.estimatedPeople,
            findFacesSkipped: outcome.findFacesSkipped,
            hasSkinMatte: outcome.hasSkinMatte,
            hasPortraitMatte: outcome.hasPortraitMatte,
            usedContainerConversion: outcome.usedContainerConversion,
            warnings: outcome.warnings
        )
    }

    public static func readResourceData(_ resource: PHAssetResource, allowNetwork: Bool = true) async throws -> Data {
        let reqBox = RequestIDBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = allowNetwork
                let box = DataCollectorBox()
                let rid = PHAssetResourceManager.default().requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { chunk in box.append(chunk) },
                    completionHandler: { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(returning: box.snapshot())
                        }
                    }
                )
                reqBox.set(rid)
            }
        } onCancel: {
            if let rid = reqBox.get() {
                PHAssetResourceManager.default().cancelDataRequest(rid)
            }
        }
    }

    private static func extractCaptureDate(from data: Data) -> Date? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.calendar = Calendar(identifier: .gregorian)
        df.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return df.date(from: raw)
    }

    private func patchAndWrite(
        rawSourceData: Data,
        to outputURL: URL,
        captureDate: Date,
        allowSDR: Bool,
        allowContainerConversion: Bool,
        allowExperimentalPeopleEstimation: Bool,
        expectHDRGainMapDropped: Bool = false
    ) async throws -> ExportOutcome {
        var workingData = rawSourceData
        var usedConversion = false

        let initialEligibility = StylePorter.eligibility(of: rawSourceData, allowSDR: allowSDR)
        switch initialEligibility {
        case .alreadyStyled:
            throw BridgeError.ineligible("Photo already contains iOS 27 Texture/Grain metadata.")
        case .unsupported:
            let detail = Self.describeUnsupportedReason(rawSourceData)
            guard allowContainerConversion else {
                throw BridgeError.ineligible("HEIC incompatible (\(detail)). Enable SDR Wrap or Find Faces conversion to wrap as an experimental SDR HEIC.")
            }
            if let converted = try RasterImport.convertedForPort(rawSourceData, captureDate: captureDate, allowSDR: allowSDR) {
                workingData = converted
                usedConversion = true
            } else {
                throw BridgeError.ineligible("Container conversion returned no compatible HEIC (\(detail)).")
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

        var result = try StylePorter().patch(workingData, options: options)
        var extraWarnings: [String] = []

        // Front mirrored selfie Soft Skin fix: NEVER destroy intact native Depth/HDR with an SDR wrap (FC-BUG-0166).
        let sourceHasNativeDepthOrHDR = (beforeAux?.hasDepthData ?? false) || (beforeAux?.hasHDRGainMap ?? false) || (beforeAux?.hasISOGainMap ?? false)
        if allowExperimentalPeopleEstimation,
           allowContainerConversion,
           !sourceHasNativeDepthOrHDR,
           !usedConversion,
           result.report.findFacesSkipped == "the picture is mirrored",
           let src = CGImageSourceCreateWithData(workingData as CFData, nil) {
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let sw = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
            let sh = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
            if let uprightCG = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(sw, sh, 1)
            ] as CFDictionary),
               let unmirrored = try? RasterImport.heic(from: uprightCG, captureDate: captureDate, source: workingData) {
                let retryOpts = StylePortOptions(
                    analyzePhoto: true,
                    texture: true,
                    livePhoto: false,
                    sdr: true,
                    converted: true,
                    detectPeople: true
                )
                if let retryRes = try? StylePorter().patch(unmirrored, options: retryOpts) {
                    result = retryRes
                    usedConversion = true
                    extraWarnings.append("Mirrored selfie was re-wrapped as SDR HEIC (native depth/HDR aux dropped) to enable Soft Skin.")
                }
            }
        }

        guard let source = CGImageSourceCreateWithData(result.data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              cg.width > 0, cg.height > 0 else {
            throw BridgeError.decodeValidationFailed
        }

        let afterAux = MetadataPreservationManager.inspectAuxiliaryData(in: result.data)
        // Report ImageIO auxiliary matte presence honestly (never lie about PortraitEffectsMatte — FC-BUG-0167).
        let imageIOHasSkin = afterAux?.semanticMatteTypes.contains("skin") ?? false
        let imageIOHasPortrait = afterAux?.hasPortraitEffectsMatte ?? false
        var lost: [String] = []
        if !usedConversion, let b = beforeAux, let a = afterAux {
            let bHasGM = b.hasHDRGainMap || b.hasISOGainMap
            let aHasGM = a.hasHDRGainMap || a.hasISOGainMap
            if !expectHDRGainMapDropped && bHasGM && !aHasGM { lost.append("HDR gain map") }
            if b.hasDepthData && !a.hasDepthData { lost.append("depth map") }
            if b.hasPortraitEffectsMatte && !a.hasPortraitEffectsMatte { lost.append("Portrait matte") }
        }
        if !lost.isEmpty {
            throw BridgeError.auxiliaryDataLost(lost.joined(separator: ", "))
        }

        try result.data.write(to: outputURL, options: [.atomic])

        let finalResult = result
        let didConvert = usedConversion
        let allWarnings = result.report.warnings + extraWarnings
        await MainActor.run {
            CameraDiagnostics.shared.log(
                category: .shalielie,
                message: "Patched HEIC via StylePortCore (\(finalResult.report.mode.rawValue)).",
                details: [
                    "texture": finalResult.report.texture,
                    "estimatedPeople": "\(finalResult.report.estimatedPeople)",
                    "findFacesSkipped": finalResult.report.findFacesSkipped ?? "none",
                    "imageIOSkinMatte": "\(imageIOHasSkin)",
                    "imageIOPortraitMatte": "\(imageIOHasPortrait)",
                    "containerConversion": "\(didConvert)",
                    "warnings": "\(allWarnings.count)"
                ]
            )
        }

        return ExportOutcome(
            outputURL: outputURL,
            mode: result.report.mode.rawValue,
            textureSummary: result.report.texture,
            estimatedPeople: result.report.estimatedPeople,
            findFacesSkipped: result.report.findFacesSkipped,
            hasSkinMatte: imageIOHasSkin,
            hasPortraitMatte: imageIOHasPortrait,
            usedContainerConversion: usedConversion,
            warnings: allWarnings,
            auxiliaryPreserved: lost.isEmpty
        )
    }

    private static func describeUnsupportedReason(_ data: Data) -> String {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return "unreadable image"
        }
        var reasons: [String] = []
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        if data.range(of: Data("thmb".utf8)) == nil { reasons.append("no embedded thmb") }
        if props[kCGImagePropertyExifDictionary] == nil { reasons.append("no Exif") }
        if props[kCGImagePropertyMakerAppleDictionary] == nil { reasons.append("no Apple MakerNote") }
        let hasHDR = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
        if !hasHDR {
            let nativeSizes: Set<String> = ["4032x3024", "3024x4032", "5712x4284", "4284x5712", "3088x2316", "2316x3088", "8064x6048", "6048x8064"]
            if !nativeSizes.contains("\(w)x\(h)") {
                reasons.append("SDR non-native size \(w)x\(h)")
            } else {
                reasons.append("no HDR gain map")
            }
        }
        if data.range(of: Data("dimg".utf8)) == nil { reasons.append("non-grid HEIC") }
        return reasons.isEmpty ? "unsupported HEIC layout (\(w)x\(h))" : reasons.joined(separator: ", ")
    }
}

private final class DataCollectorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    func append(_ chunk: Data) {
        lock.lock(); buffer.append(chunk); lock.unlock()
    }
    func snapshot() -> Data {
        lock.lock(); defer { lock.unlock() }; return buffer
    }
}

private final class RequestIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: PHAssetResourceDataRequestID?
    func set(_ value: PHAssetResourceDataRequestID) { lock.lock(); id = value; lock.unlock() }
    func get() -> PHAssetResourceDataRequestID? { lock.lock(); defer { lock.unlock() }; return id }
}

private final class CreatedIDBox: @unchecked Sendable {
    var identifier: String?
}
