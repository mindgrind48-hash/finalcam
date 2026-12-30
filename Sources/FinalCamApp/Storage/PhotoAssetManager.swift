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
    @Published public private(set) var mergingAssetIDs: Set<UUID> = []

    nonisolated public let containerURL: URL
    nonisolated private let mergeQueue = DispatchQueue(label: "com.mindgrind.freshcam.merge", qos: .utility)
    private var pendingMergeCompletions: [UUID: [(Result<CaptureMetadataRecord, Error>) -> Void]] = [:]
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
            let pendingMerge: Bool = {
                guard fm.fileExists(atPath: bundle.burstManifestURL.path),
                      let bData = try? Data(contentsOf: bundle.burstManifestURL),
                      let manifest = try? decoder.decode(BurstManifest.self, from: bData) else {
                    return false
                }
                return !manifest.isMerged
            }()
            let record = FinalCamAssetRecord(
                id: id,
                metadata: meta,
                editHistory: history,
                hasOriginalRAW: fm.fileExists(atPath: bundle.originalRAWURL.path),
                hasProcessedBase: fm.fileExists(atPath: bundle.processedBaseURL.path),
                hasDepthSidecar: fm.fileExists(atPath: bundle.depthMapURL.path) && fm.fileExists(atPath: bundle.depthHeaderURL.path),
                hasShalielieCompatCopy: fm.fileExists(atPath: bundle.photosCompatExportURL.path),
                hasPendingBurstMerge: pendingMerge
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
        initialRecipe: EditRecipe,
        hasPendingBurstMerge: Bool = false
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
        } else if let src = CGImageSourceCreateWithData((processedBaseData ?? originalHEICData) as CFData, nil),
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
            hasShalielieCompatCopy: false,
            hasPendingBurstMerge: hasPendingBurstMerge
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

    @discardableResult
    public func deleteAsset(_ id: UUID) -> Bool {
        let bundle = layout(for: id)
        switch AssetVaultFileOps.removeDirectoryIfPresent(at: bundle.rootDirectory, fileManager: fm) {
        case .success:
            assets.removeAll { $0.id == id }
            return true
        case .failure(let error):
            CameraDiagnostics.shared.log(
                category: .imageSave,
                severity: .error,
                message: "Delete failed for \(id.uuidString): \(error.localizedDescription)"
            )
            return false
        }
    }

    /// Saves captured burst frames to disk so the shutter unlocks immediately and
    /// merging can run asynchronously OR later on demand (Battery Saver mode).
    nonisolated public static func saveBurstFrames(
        bundle: AssetBundleLayout,
        dngFrames: [(data: Data, evBias: Float)],
        heicFrames: [(data: Data, evBias: Float)],
        isNightMode: Bool,
        isoEstimate: Double,
        hdrStrength: Double,
        pinnedReferenceIndex: Int?,
        targetPortraitAspectRatio: Double?,
        faceBoxes: [FinalCamCore.NormalizedRect]? = nil,
        hdrMethodRaw: String? = nil,
        isMerged: Bool = false
    ) throws -> BurstManifest {
        let fileMgr = FileManager.default
        try fileMgr.createDirectory(at: bundle.burstDirectory, withIntermediateDirectories: true)
        var entries: [BurstManifest.FrameEntry] = []
        for (idx, f) in dngFrames.enumerated() {
            let name = String(format: "frame_%02d.dng", idx)
            try f.data.write(to: bundle.burstDirectory.appendingPathComponent(name), options: [.atomic])
            entries.append(BurstManifest.FrameEntry(filename: name, evBias: f.evBias, isDNG: true))
        }
        for (idx, f) in heicFrames.enumerated() {
            let name = String(format: "frame_%02d.heic", dngFrames.count + idx)
            try f.data.write(to: bundle.burstDirectory.appendingPathComponent(name), options: [.atomic])
            entries.append(BurstManifest.FrameEntry(filename: name, evBias: f.evBias, isDNG: false))
        }
        let manifest = BurstManifest(
            frames: entries,
            isNightMode: isNightMode,
            isoEstimate: isoEstimate,
            hdrStrength: hdrStrength,
            pinnedReferenceIndex: pinnedReferenceIndex,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            faceBoxes: faceBoxes,
            hdrMethodRaw: hdrMethodRaw,
            isMerged: isMerged
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(manifest).write(to: bundle.burstManifestURL, options: [.atomic])
        return manifest
    }

    nonisolated public static func loadBurstManifest(bundle: AssetBundleLayout) -> BurstManifest? {
        guard let data = try? Data(contentsOf: bundle.burstManifestURL) else { return nil }
        return try? JSONDecoder().decode(BurstManifest.self, from: data)
    }

    nonisolated public static func markBurstMerged(bundle: AssetBundleLayout) throws {
        guard var manifest = loadBurstManifest(bundle: bundle) else { return }
        manifest.isMerged = true
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(manifest).write(to: bundle.burstManifestURL, options: [.atomic])
    }

    public func updateMergedBase(
        assetID: UUID,
        processedData: Data,
        thumbnailCGImage: CGImage?,
        metadata: CaptureMetadataRecord
    ) throws {
        let bundle = layout(for: assetID)
        try processedData.write(to: bundle.processedBaseURL, options: [.atomic])
        try processedData.write(to: bundle.renderedPreviewURL, options: [.atomic])
        if let thumb = thumbnailCGImage {
            writeThumbnailJPEG(thumb, to: bundle.thumbnailURL)
        }
        try Self.markBurstMerged(bundle: bundle)
        try encoder.encode(metadata).write(to: bundle.metadataURL, options: [.atomic])
        if let idx = assets.firstIndex(where: { $0.id == assetID }) {
            assets[idx].metadata = metadata
            assets[idx].hasProcessedBase = true
            assets[idx].hasPendingBurstMerge = false
        }
    }

    private func finishPendingMerges(for assetID: UUID, result: Result<CaptureMetadataRecord, Error>) {
        mergingAssetIDs.remove(assetID)
        let callbacks = pendingMergeCompletions.removeValue(forKey: assetID) ?? []
        for cb in callbacks {
            cb(result)
        }
    }

    /// Runs `HDRMergeEngine.mergeBurstFromDisk` on a background serial utility queue
    /// (safe for both immediate auto-merge and battery-saving "Merge Later" from Gallery/Editor).
    public func mergePendingBurst(assetID: UUID, onComplete: ((Result<CaptureMetadataRecord, Error>) -> Void)? = nil) {
        if let cb = onComplete {
            pendingMergeCompletions[assetID, default: []].append(cb)
        }
        guard !mergingAssetIDs.contains(assetID) else { return }
        guard let existing = assets.first(where: { $0.id == assetID }) else {
            let err = NSError(domain: "FinalCam.Merge", code: -3, userInfo: [NSLocalizedDescriptionKey: "Asset not found in Vault."])
            finishPendingMerges(for: assetID, result: .failure(err))
            return
        }
        let bundle = layout(for: assetID)
        guard let manifest = Self.loadBurstManifest(bundle: bundle) else {
            let err = NSError(domain: "FinalCam.Merge", code: -4, userInfo: [NSLocalizedDescriptionKey: "Burst manifest missing or unreadable."])
            finishPendingMerges(for: assetID, result: .failure(err))
            return
        }

        mergingAssetIDs.insert(assetID)
        let originalHEICURL = bundle.originalImageURL
        let baseMeta = existing.metadata

        mergeQueue.async { [weak self] in
            let procStart = CFAbsoluteTimeGetCurrent()
            let merger = HDRMergeEngine()
            guard let merged = merger.mergeBurstFromDisk(bundle: bundle, manifest: manifest, anchorHEICURL: originalHEICURL) else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let err = NSError(domain: "FinalCam.Merge", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to merge saved burst frames."])
                    CameraDiagnostics.shared.log(category: .hdrMerge, severity: .error, message: err.localizedDescription)
                    self.finishPendingMerges(for: assetID, result: .failure(err))
                }
                return
            }

            let auxInspect = (try? Data(contentsOf: originalHEICURL))
                .flatMap { MetadataPreservationManager.inspectAuxiliaryData(in: $0) }
            // Strip spatial aux on merged HEIC if aspect ratio OR exact pixel dimensions changed
            // (e.g., Jetsam RAM budgeter downscaled 24MP -> 3200px) so Apple Photos never mis-blurs faces!
            let baseW = (auxInspect?.properties[kCGImagePropertyPixelWidth] as? Int) ?? merged.image.width
            let baseH = (auxInspect?.properties[kCGImagePropertyPixelHeight] as? Int) ?? merged.image.height
            let baseOri = (auxInspect?.properties[kCGImagePropertyOrientation] as? Int) ?? 1
            let swapped = (baseOri >= 5 && baseOri <= 8)
            let effW = swapped ? baseH : baseW
            let effH = swapped ? baseW : baseH
            let dimsChanged = (effW != merged.image.width || effH != merged.image.height)
            let oriChanged = (baseOri != 1)
            let stripSpatial = (manifest.targetPortraitAspectRatio != nil) || dimsChanged || oriChanged
            guard let encoded = MetadataPreservationManager.encodeHEIC(
                cgImage: merged.image,
                quality: 0.95,
                baseProperties: auxInspect?.properties,
                auxiliaryItems: MetadataPreservationManager.removingGainMaps(auxInspect?.auxiliaryItems ?? []),
                preserveAuxIfAspectMatches: true,
                stripSpatialAux: stripSpatial
            ) else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let err = NSError(domain: "FinalCam.Merge", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode merged Display P3 HEIC."])
                    self.finishPendingMerges(for: assetID, result: .failure(err))
                }
                return
            }

            let procMS = (CFAbsoluteTimeGetCurrent() - procStart) * 1000.0
            let updatedStages = baseMeta.appliedStages + merged.appliedStages
            let updatedMeta = CaptureMetadataRecord(
                assetID: baseMeta.assetID,
                capturedAt: baseMeta.capturedAt,
                mode: manifest.isNightMode ? .nightSight : .hdrPlus,
                lens: baseMeta.lens,
                deviceModel: baseMeta.deviceModel,
                focalLengthMM: baseMeta.focalLengthMM,
                equivalentFocalLength35mm: baseMeta.equivalentFocalLength35mm,
                physicalApertureFNumber: baseMeta.physicalApertureFNumber,
                exposureTimeSeconds: baseMeta.exposureTimeSeconds,
                iso: baseMeta.iso,
                exposureBiasEV: baseMeta.exposureBiasEV,
                focusPosition: baseMeta.focusPosition,
                orientation: 1,
                colorSpaceName: "Display P3",
                pixelDimensions: PhotoDimension(width: merged.image.width, height: merged.image.height),
                rawKind: baseMeta.rawKind,
                hasHDRGainMap: false,
                depthSource: baseMeta.depthSource,
                hasPortraitEffectsMatte: baseMeta.hasPortraitEffectsMatte,
                capturedSemanticMattes: baseMeta.capturedSemanticMattes,
                estimatedMasksGenerated: baseMeta.estimatedMasksGenerated,
                burstFramesCaptured: manifest.frames.count,
                burstFramesMerged: merged.framesMerged,
                burstFramesRejected: merged.framesRejected,
                appliedStages: updatedStages,
                alignmentMeanResidual: merged.meanAlignmentResidual,
                estimatedSNRBoostDB: merged.estimatedSNRBoostDB,
                captureDurationMS: baseMeta.captureDurationMS,
                processingDurationMS: procMS,
                shalielieExportSummary: baseMeta.shalielieExportSummary
            )

            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try self.updateMergedBase(
                        assetID: assetID,
                        processedData: encoded,
                        thumbnailCGImage: merged.image,
                        metadata: updatedMeta
                    )
                    CameraDiagnostics.shared.log(
                        category: manifest.isNightMode ? .nightProcessing : .hdrMerge,
                        message: "Merged \(merged.framesMerged)/\(manifest.frames.count) frames in \(String(format: "%.0f", procMS)) ms.",
                        details: ["stages": merged.appliedStages.joined(separator: ", ")]
                    )
                    self.finishPendingMerges(for: assetID, result: .success(updatedMeta))
                } catch {
                    self.finishPendingMerges(for: assetID, result: .failure(error))
                }
            }
        }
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

    private func writeThumbnailJPEG(_ image: CGImage, to url: URL, maxLongEdge: Int = 480) {
        let thumbImage: CGImage
        let w = image.width, h = image.height
        let longest = max(w, h)
        if longest > maxLongEdge && w > 0 && h > 0 {
            let scale = Double(maxLongEdge) / Double(longest)
            let tw = max(1, Int((Double(w) * scale).rounded()))
            let th = max(1, Int((Double(h) * scale).rounded()))
            let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(
                data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: tw, height: th))
                thumbImage = ctx.makeImage() ?? image
            } else {
                thumbImage = image
            }
        } else {
            thumbImage = image
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, thumbImage, [kCGImageDestinationLossyCompressionQuality: 0.80] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }
}
