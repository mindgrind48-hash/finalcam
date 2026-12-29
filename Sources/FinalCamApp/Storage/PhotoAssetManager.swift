import CoreGraphics
import FinalCamCore
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Manages FinalCam's local immutable photo vault, gallery index, PhotoKit library export,
/// and editable project package export/import.
@MainActor
public final class PhotoAssetManager: ObservableObject {
    public static let shared = PhotoAssetManager()

    @Published public private(set) var assets: [FinalCamAssetRecord] = []

    nonisolated public let containerURL: URL
    private let fm = FileManager.default
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private init() {
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        self.containerURL = appSupport.appendingPathComponent("FinalCam/Vault", isDirectory: true)
        try? fm.createDirectory(at: containerURL, withIntermediateDirectories: true)
        reloadAssets()
    }

    public func layout(for assetID: UUID) -> AssetBundleLayout {
        AssetBundleLayout(assetID: assetID, assetsContainerURL: containerURL)
    }

    public func reloadAssets() {
        guard let entries = try? fm.contentsOfDirectory(at: containerURL, includingPropertiesForKeys: nil) else {
            assets = []
            return
        }
        var loaded: [FinalCamAssetRecord] = []
        for dir in entries where dir.hasDirectoryPath {
            guard let id = UUID(uuidString: dir.lastPathComponent) else { continue }
            let bundle = layout(for: id)
            guard let mData = try? Data(contentsOf: bundle.metadataURL),
                  let meta = try? decoder.decode(CaptureMetadataRecord.self, from: mData) else {
                continue
            }
            let history: EditHistoryStack
            if let hData = try? Data(contentsOf: bundle.editHistoryURL),
               let parsed = try? decoder.decode(EditHistoryStack.self, from: hData) {
                history = parsed
            } else {
                history = EditHistoryStack(originalRecipe: .original(seed: MetadataPreservationManager.hashSeed(from: id)))
            }
            let record = FinalCamAssetRecord(
                id: id,
                metadata: meta,
                editHistory: history,
                hasOriginalRAW: fm.fileExists(atPath: bundle.originalRAWURL.path),
                hasProcessedBase: fm.fileExists(atPath: bundle.processedBaseURL.path),
                hasDepthSidecar: fm.fileExists(atPath: bundle.depthMapURL.path) && fm.fileExists(atPath: bundle.depthHeaderURL.path),
                hasShalielieCompatCopy: fm.fileExists(atPath: bundle.photosCompatExportURL.path)
            )
            loaded.append(record)
        }
        assets = loaded.sorted { $0.metadata.capturedAt > $1.metadata.capturedAt }
    }

    /// Saves a new immutable capture bundle atomically.
    public func saveCapturedAsset(
        assetID: UUID,
        originalHEICData: Data,
        originalRAWData: Data?,
        processedBaseData: Data?,
        thumbnailCGImage: CGImage?,
        metadata: CaptureMetadataRecord,
        initialRecipe: EditRecipe
    ) throws -> FinalCamAssetRecord {
        let bundle = layout(for: assetID)
        try fm.createDirectory(at: bundle.auxDirectory, withIntermediateDirectories: true)

        try originalHEICData.write(to: bundle.originalImageURL, options: [.atomic])
        if let rawData = originalRAWData, !rawData.isEmpty {
            try rawData.write(to: bundle.originalRAWURL, options: [.atomic])
        }
        if let proc = processedBaseData, !proc.isEmpty {
            try proc.write(to: bundle.processedBaseURL, options: [.atomic])
            try proc.write(to: bundle.renderedPreviewURL, options: [.atomic])
        }
        if let thumb = thumbnailCGImage {
            writeThumbnailJPEG(thumb, to: bundle.thumbnailURL)
        } else if let src = CGImageSourceCreateWithData(originalHEICData as CFData, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 480
                  ] as CFDictionary) {
            writeThumbnailJPEG(thumb, to: bundle.thumbnailURL)
        }

        let history = EditHistoryStack(originalRecipe: initialRecipe)
        try encoder.encode(metadata).write(to: bundle.metadataURL, options: [.atomic])
        try encoder.encode(history).write(to: bundle.editHistoryURL, options: [.atomic])

        let record = FinalCamAssetRecord(
            id: assetID,
            metadata: metadata,
            editHistory: history,
            hasOriginalRAW: originalRAWData != nil,
            hasProcessedBase: processedBaseData != nil,
            hasDepthSidecar: fm.fileExists(atPath: bundle.depthMapURL.path) && fm.fileExists(atPath: bundle.depthHeaderURL.path),
            hasShalielieCompatCopy: false
        )
        assets.insert(record, at: 0)
        CameraDiagnostics.shared.log(
            category: .imageSave,
            message: "Saved asset \(assetID.uuidString) (\(metadata.mode.displayName)).",
            details: [
                "dimensions": metadata.pixelDimensions.formatted,
                "hasRAW": "\(originalRAWData != nil)",
                "hasHDRGainMap": "\(metadata.hasHDRGainMap)",
                "depthSource": metadata.depthSource.rawValue
            ]
        )
        return record
    }

    public func updateRecord(_ updated: FinalCamAssetRecord, renderedPreviewData: Data? = nil) throws {
        let bundle = layout(for: updated.id)
        try encoder.encode(updated.metadata).write(to: bundle.metadataURL, options: [.atomic])
        try encoder.encode(updated.editHistory).write(to: bundle.editHistoryURL, options: [.atomic])
        if let preview = renderedPreviewData {
            try preview.write(to: bundle.renderedPreviewURL, options: [.atomic])
        }
        if let idx = assets.firstIndex(where: { $0.id == updated.id }) {
            assets[idx] = updated
        }
    }

    public func deleteAsset(_ id: UUID) {
        let bundle = layout(for: id)
        try? fm.removeItem(at: bundle.rootDirectory)
        assets.removeAll { $0.id == id }
    }

    /// Saves a copy of an image (and optional paired RAW DNG) into Apple Photos without modifying FinalCam's vault.
    public func exportToPhotosLibrary(fileURL: URL, rawURL: URL? = nil) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "FinalCam.Photos", code: -1, userInfo: [NSLocalizedDescriptionKey: "Photo Library add permission denied."])
        }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: fileURL, options: nil)
            if let raw = rawURL, FileManager.default.fileExists(atPath: raw.path) {
                let opts = PHAssetResourceCreationOptions()
                opts.shouldMoveFile = false
                request.addResource(with: .alternatePhoto, fileURL: raw, options: opts)
            }
        }
    }

    /// Exports an editable FinalCam folder copy (original + sidecars + edit history JSON).
    public func exportEditablePackageURL(for id: UUID) throws -> URL {
        let bundle = layout(for: id)
        let exportRoot = fm.temporaryDirectory.appendingPathComponent("FinalCam_Export_\(id.uuidString)", isDirectory: true)
        if fm.fileExists(atPath: exportRoot.path) {
            try fm.removeItem(at: exportRoot)
        }
        try fm.copyItem(at: bundle.rootDirectory, to: exportRoot)
        return exportRoot
    }

    private func writeThumbnailJPEG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.80] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }
}
