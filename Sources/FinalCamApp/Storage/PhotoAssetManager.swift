import CoreGraphics
import CoreLocation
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
        reloadAssetsAsync()
    }

    public func layout(for assetID: UUID) -> AssetBundleLayout {
        AssetBundleLayout(assetID: assetID, assetsContainerURL: containerURL)
    }

    /// Loads vault records asynchronously off `@MainActor` (FC-BUG-0110).
    public func reloadAssetsAsync() {
        let root = containerURL
        mergeQueue.async { [weak self] in
            let loaded = Self.scanVaultRecords(containerURL: root)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.assets = loaded
            }
        }
    }

    public func reloadAssets() {
        assets = Self.scanVaultRecords(containerURL: containerURL)
    }

    nonisolated private static func scanVaultRecords(containerURL: URL) -> [FinalCamAssetRecord] {
        let fileMgr = FileManager.default
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let entries = try? fileMgr.contentsOfDirectory(at: containerURL, includingPropertiesForKeys: nil) else {
            return []
        }
        var loaded: [FinalCamAssetRecord] = []
        for dir in entries where dir.hasDirectoryPath {
            guard let id = UUID(uuidString: dir.lastPathComponent) else { continue }
            let bundle = AssetBundleLayout(assetID: id, assetsContainerURL: containerURL)
            guard let mData = try? Data(contentsOf: bundle.metadataURL),
                  let meta = try? dec.decode(CaptureMetadataRecord.self, from: mData) else {
                continue
            }
            let history: EditHistoryStack
            if let hData = try? Data(contentsOf: bundle.editHistoryURL),
               let parsed = try? dec.decode(EditHistoryStack.self, from: hData) {
                history = parsed
            } else {
                history = EditHistoryStack(originalRecipe: .original(seed: MetadataPreservationManager.hashSeed(from: id)))
            }
            let pendingMerge: Bool = {
                guard fileMgr.fileExists(atPath: bundle.burstManifestURL.path),
                      let bData = try? Data(contentsOf: bundle.burstManifestURL),
                      let manifest = try? dec.decode(BurstManifest.self, from: bData) else {
                    return false
                }
                return !manifest.isMerged
            }()
            let favURL = bundle.rootDirectory.appendingPathComponent("favorite.flag")
            let isFav = fileMgr.fileExists(atPath: favURL.path)
            let record = FinalCamAssetRecord(
                id: id,
                metadata: meta,
                editHistory: history,
                hasOriginalRAW: fileMgr.fileExists(atPath: bundle.originalRAWURL.path),
                hasProcessedBase: fileMgr.fileExists(atPath: bundle.processedBaseURL.path),
                hasDepthSidecar: fileMgr.fileExists(atPath: bundle.depthMapURL.path) && fileMgr.fileExists(atPath: bundle.depthHeaderURL.path),
                hasShalielieCompatCopy: fileMgr.fileExists(atPath: bundle.photosCompatExportURL.path),
                hasPendingBurstMerge: pendingMerge,
                isFavorite: isFav
            )
            loaded.append(record)
        }
        return loaded.sorted { $0.metadata.capturedAt > $1.metadata.capturedAt }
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
        let hasRAW = (originalRAWData?.isEmpty == false)
        let hasProc = (processedBaseData?.isEmpty == false)
        let history = EditHistoryStack(originalRecipe: initialRecipe)

        // Write files synchronously when called from background capture queue or off main when large.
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
            Self.writeThumbnailJPEG(thumb, to: bundle.thumbnailURL)
        } else if let src = CGImageSourceCreateWithData((hasProc ? processedBaseData! : originalHEICData) as CFData, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 480
                  ] as CFDictionary) {
            Self.writeThumbnailJPEG(thumb, to: bundle.thumbnailURL)
        }

        try encoder.encode(metadata).write(to: bundle.metadataURL, options: [.atomic])
        try encoder.encode(history).write(to: bundle.editHistoryURL, options: [.atomic])

        let record = FinalCamAssetRecord(
            id: assetID,
            metadata: metadata,
            editHistory: history,
            hasOriginalRAW: hasRAW,
            hasProcessedBase: hasProc,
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
                "hasRAW": "\(hasRAW)",
                "hasHDRGainMap": "\(metadata.hasHDRGainMap)",
                "depthSource": metadata.depthSource.rawValue
            ]
        )
        return record
    }

    public func updateRecord(_ updated: FinalCamAssetRecord, renderedPreviewData: Data? = nil) throws {
        var safeRecord = updated
        if let live = assets.first(where: { $0.id == updated.id }) {
            // Never let a stale editor snapshot regress background-merge completion flags or metadata.
            safeRecord.hasProcessedBase = safeRecord.hasProcessedBase || live.hasProcessedBase
            safeRecord.hasShalielieCompatCopy = safeRecord.hasShalielieCompatCopy || live.hasShalielieCompatCopy
            if live.hasProcessedBase && !live.hasPendingBurstMerge {
                safeRecord.hasPendingBurstMerge = false
            }
            if live.hasProcessedBase || live.metadata.burstFramesMerged > safeRecord.metadata.burstFramesMerged {
                let lm = live.metadata
                let sm = safeRecord.metadata
                let preferLiveMerge = (lm.burstFramesMerged > sm.burstFramesMerged) || (live.hasProcessedBase && !live.hasPendingBurstMerge && sm.processingDurationMS < lm.processingDurationMS)
                safeRecord.metadata = CaptureMetadataRecord(
                    assetID: sm.assetID, capturedAt: sm.capturedAt,
                    mode: preferLiveMerge ? lm.mode : sm.mode, lens: sm.lens,
                    deviceModel: sm.deviceModel, focalLengthMM: sm.focalLengthMM,
                    equivalentFocalLength35mm: sm.equivalentFocalLength35mm,
                    physicalApertureFNumber: sm.physicalApertureFNumber,
                    exposureTimeSeconds: sm.exposureTimeSeconds, iso: sm.iso,
                    exposureBiasEV: sm.exposureBiasEV,
                    whiteBalanceTempK: sm.whiteBalanceTempK, whiteBalanceTint: sm.whiteBalanceTint,
                    focusPosition: sm.focusPosition,
                    orientation: preferLiveMerge ? lm.orientation : sm.orientation,
                    colorSpaceName: sm.colorSpaceName,
                    pixelDimensions: preferLiveMerge ? lm.pixelDimensions : sm.pixelDimensions,
                    rawKind: sm.rawKind,
                    hasHDRGainMap: preferLiveMerge ? lm.hasHDRGainMap : sm.hasHDRGainMap,
                    depthSource: sm.depthSource,
                    hasPortraitEffectsMatte: sm.hasPortraitEffectsMatte,
                    capturedSemanticMattes: sm.capturedSemanticMattes,
                    estimatedMasksGenerated: sm.estimatedMasksGenerated,
                    burstFramesCaptured: preferLiveMerge ? lm.burstFramesCaptured : sm.burstFramesCaptured,
                    burstFramesMerged: preferLiveMerge ? lm.burstFramesMerged : sm.burstFramesMerged,
                    burstFramesRejected: preferLiveMerge ? lm.burstFramesRejected : sm.burstFramesRejected,
                    appliedStages: preferLiveMerge ? lm.appliedStages : sm.appliedStages,
                    alignmentMeanResidual: preferLiveMerge ? lm.alignmentMeanResidual : sm.alignmentMeanResidual,
                    estimatedSNRBoostDB: preferLiveMerge ? lm.estimatedSNRBoostDB : sm.estimatedSNRBoostDB,
                    captureDurationMS: sm.captureDurationMS,
                    processingDurationMS: preferLiveMerge ? lm.processingDurationMS : sm.processingDurationMS,
                    shalielieExportSummary: sm.shalielieExportSummary ?? lm.shalielieExportSummary
                )
            }
        }
        let bundle = layout(for: safeRecord.id)
        try encoder.encode(safeRecord.metadata).write(to: bundle.metadataURL, options: [.atomic])
        try encoder.encode(safeRecord.editHistory).write(to: bundle.editHistoryURL, options: [.atomic])
        let favURL = bundle.rootDirectory.appendingPathComponent("favorite.flag")
        if safeRecord.isFavorite {
            try? Data([1]).write(to: favURL, options: [.atomic])
        } else if fm.fileExists(atPath: favURL.path) {
            try? fm.removeItem(at: favURL)
        }
        if let preview = renderedPreviewData, !preview.isEmpty {
            try preview.write(to: bundle.renderedPreviewURL, options: [.atomic])
            if let src = CGImageSourceCreateWithData(preview as CFData, nil),
               let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                   kCGImageSourceCreateThumbnailFromImageAlways: true,
                   kCGImageSourceCreateThumbnailWithTransform: true,
                   kCGImageSourceThumbnailMaxPixelSize: 480
               ] as CFDictionary) {
                Self.writeThumbnailJPEG(thumb, to: bundle.thumbnailURL)
            }
        }
        if let idx = assets.firstIndex(where: { $0.id == safeRecord.id }) {
            assets[idx] = safeRecord
        }
    }

    public func deleteAsset(_ id: UUID) {
        let bundle = layout(for: id)
        assets.removeAll { $0.id == id }
        // Synchronize physical directory deletion on mergeQueue so active merges never race mid-write (FC-BUG-0111).
        mergeQueue.async {
            try? FileManager.default.removeItem(at: bundle.rootDirectory)
        }
    }

    /// Saves captured burst frames to disk so the shutter unlocks immediately and
    /// merging can run asynchronously OR later on demand (Battery Saver mode).
    nonisolated public static func saveBurstFrames(
        bundle: AssetBundleLayout,
        dngFrames: [(data: Data, evBias: Float)],
        heicFrames: [(data: Data, evBias: Float)],
        bayerFrames: [BayerDNGReader.RawBayerFrame] = [],
        isNightMode: Bool,
        isoEstimate: Double,
        hdrStrength: Double,
        pinnedReferenceIndex: Int?,
        targetPortraitAspectRatio: Double?,
        faceBoxes: [FinalCamCore.NormalizedRect]? = nil,
        useTrueRadianceHDR: Bool = false,
        hdrMethodRaw: String? = nil,
        hdrLabEngineRaw: String? = nil,
        hdrToneMapperRaw: String? = nil,
        proRAWLocalToneMap: Double? = nil,
        captureOrientationRaw: UInt32? = nil,
        useAISemanticFinishing: Bool? = nil,
        aiRouteReason: String? = nil,
        enableOpticalDeconv: Bool? = nil,
        supersample48To24: Bool? = nil,
        zeroArtificialSharpening: Bool? = nil,
        isMerged: Bool = false
    ) throws -> BurstManifest {
        let fileMgr = FileManager.default
        try fileMgr.createDirectory(at: bundle.burstDirectory, withIntermediateDirectories: true)
        var entries: [BurstManifest.FrameEntry] = []
        for (idx, f) in dngFrames.enumerated() {
            let name = String(format: "frame_%02d.dng", idx)
            let url = bundle.burstDirectory.appendingPathComponent(name)
            try f.data.write(to: url, options: [.atomic])
            if idx < bayerFrames.count {
                try? BayerDNGReader.saveBayerSidecar(bayerFrames[idx], baseURL: url)
            }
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
            useTrueRadianceHDR: useTrueRadianceHDR,
            hdrMethodRaw: hdrMethodRaw,
            hdrLabEngineRaw: hdrLabEngineRaw,
            hdrToneMapperRaw: hdrToneMapperRaw,
            proRAWLocalToneMap: proRAWLocalToneMap,
            captureOrientationRaw: captureOrientationRaw,
            useAISemanticFinishing: useAISemanticFinishing,
            aiRouteReason: aiRouteReason,
            enableOpticalDeconv: enableOpticalDeconv,
            supersample48To24: supersample48To24,
            zeroArtificialSharpening: zeroArtificialSharpening,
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

    nonisolated public static func markBurstMerged(bundle: AssetBundleLayout) {
        guard var manifest = loadBurstManifest(bundle: bundle) else { return }
        manifest.isMerged = true
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(manifest).write(to: bundle.burstManifestURL, options: [.atomic])
    }

    public func updateMergedBase(
        assetID: UUID,
        processedData: Data,
        thumbnailCGImage: CGImage?,
        metadata: CaptureMetadataRecord
    ) throws {
        // Avoid resurrecting deleted asset directories if the user deleted a photo while background merge ran.
        guard let idx = assets.firstIndex(where: { $0.id == assetID }) else { return }
        let bundle = layout(for: assetID)
        try processedData.write(to: bundle.processedBaseURL, options: [.atomic])
        // Preserve already-edited previews instead of overwriting with unedited merged base (FC-BUG-0112).
        let hasUserEdits = assets[idx].currentRecipe.hasVisualEdits
        if !hasUserEdits || !fm.fileExists(atPath: bundle.renderedPreviewURL.path) {
            try processedData.write(to: bundle.renderedPreviewURL, options: [.atomic])
            if let thumb = thumbnailCGImage {
                Self.writeThumbnailJPEG(thumb, to: bundle.thumbnailURL)
            }
        }
        Self.markBurstMerged(bundle: bundle)
        try encoder.encode(metadata).write(to: bundle.metadataURL, options: [.atomic])
        assets[idx].metadata = metadata
        assets[idx].hasProcessedBase = true
        assets[idx].hasPendingBurstMerge = false
    }

    /// Runs `HDRMergeEngine.mergeBurstFromDisk` on a background serial utility queue
    /// (safe for both immediate auto-merge and battery-saving "Merge Later" from Gallery/Editor).
    public func mergePendingBurst(assetID: UUID, onComplete: ((Result<CaptureMetadataRecord, Error>) -> Void)? = nil) {
        guard !mergingAssetIDs.contains(assetID) else {
            onComplete?(.failure(NSError(domain: "FinalCam.Merge", code: -10, userInfo: [NSLocalizedDescriptionKey: "Merge already in progress."])))
            return
        }
        guard let existing = assets.first(where: { $0.id == assetID }) else {
            onComplete?(.failure(NSError(domain: "FinalCam.Merge", code: -11, userInfo: [NSLocalizedDescriptionKey: "Asset not found."])))
            return
        }
        let bundle = layout(for: assetID)
        guard let manifest = Self.loadBurstManifest(bundle: bundle) else {
            onComplete?(.failure(NSError(domain: "FinalCam.Merge", code: -12, userInfo: [NSLocalizedDescriptionKey: "Burst manifest missing."])))
            return
        }

        mergingAssetIDs.insert(assetID)
        let originalHEICURL = bundle.originalImageURL
        let baseMeta = existing.metadata

        mergeQueue.async { [weak self] in
            let procStart = CFAbsoluteTimeGetCurrent()
            let origSourceProps: [CFString: Any]? = CGImageSourceCreateWithURL(originalHEICURL as CFURL, nil)
                .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            let hasDNGFrames = manifest.frames.contains(where: { $0.isDNG })
            let runTrueRadiance = manifest.useTrueRadianceHDR || hasDNGFrames

            let encodedData: Data
            let thumbCG: CGImage
            let framesMerged: Int
            let framesRejected: Int
            let meanRes: Double
            let outW: Int
            let outH: Int
            let outHasGainMap: Bool
            let outStages: [String]
            let snrDB: Double?

            if let labRaw = manifest.hdrLabEngineRaw,
               let labEngine = HDREngineProfile(rawValue: labRaw),
               labEngine != .appleSmartHDR {
                // Lazy disk-URL frames keep peak RAM < 140 MB even for 16-frame Adobe Project Indigo stacks!
                let labFrames: [HDRLabEngine.LabFrame] = manifest.frames.map { entry in
                    let url = bundle.burstDirectory.appendingPathComponent(entry.filename)
                    return HDRLabEngine.LabFrame(
                        bayer: nil,
                        bayerURL: entry.isDNG ? url : nil,
                        data: nil,
                        dataURL: url,
                        isDNG: entry.isDNG,
                        requestedEV: entry.evBias,
                        exifExposureProduct: nil
                    )
                }
                let toneChoice = manifest.hdrToneMapperRaw.flatMap { HDRToneMapperChoice(rawValue: $0) } ?? .auto
                let ori = CGImagePropertyOrientation(rawValue: manifest.captureOrientationRaw ?? 1) ?? .up
                let lab = HDRLabEngine()
                if let res = lab.process(
                    engine: labEngine,
                    toneMapperChoice: toneChoice,
                    proRAWLocalToneMap: manifest.proRAWLocalToneMap ?? 0.55,
                    frames: labFrames,
                    isoEstimate: manifest.isoEstimate,
                    isNightMode: manifest.isNightMode,
                    faceBoxes: manifest.faceBoxes ?? [],
                    targetPortraitAspectRatio: manifest.targetPortraitAspectRatio,
                    orientation: ori,
                    pinnedReferenceIndex: manifest.pinnedReferenceIndex,
                    useAISemanticFinishing: manifest.useAISemanticFinishing ?? true,
                    aiRouteReason: manifest.aiRouteReason,
                    enableOpticalDeconv: manifest.enableOpticalDeconv ?? false,
                    supersample48To24: manifest.supersample48To24 ?? true,
                    zeroArtificialSharpening: manifest.zeroArtificialSharpening ?? true,
                    sourceProperties: origSourceProps
                ) {
                    encodedData = res.encodedHEIC
                    thumbCG = res.sdrImage
                    framesMerged = res.framesMerged
                    framesRejected = res.framesRejected
                    meanRes = res.meanResidual
                    outW = res.sdrImage.width
                    outH = res.sdrImage.height
                    outHasGainMap = res.hasISOGainMap
                    outStages = res.appliedStages
                    snrDB = res.framesMerged > 1 ? 10.0 * log10(Double(res.framesMerged)) : 0.0
                } else {
                    Task { @MainActor [weak self] in
                        self?.mergingAssetIDs.remove(assetID)
                        let err = NSError(domain: "FinalCam.Merge", code: -4, userInfo: [NSLocalizedDescriptionKey: "HDR Lab (\(labEngine.shortLabel)) merge failed."])
                        CameraDiagnostics.shared.log(category: .hdrMerge, severity: .error, message: err.localizedDescription)
                        onComplete?(.failure(err))
                    }
                    return
                }
            } else if runTrueRadiance {
                // Lazy disk-URL frames prevent ~300 MB RAM spikes on 12-frame Night Sight DNG bursts (FC-BUG-0054).
                let inputs: [TrueRadianceHDREngine.InputFrame] = manifest.frames.map { entry in
                    let url = bundle.burstDirectory.appendingPathComponent(entry.filename)
                    return TrueRadianceHDREngine.InputFrame(data: nil, dataURL: url, isDNG: entry.isDNG, requestedEV: entry.evBias)
                }
                let trEngine = TrueRadianceHDREngine()
                let trTone = HDRToneMapperChoice(rawValue: manifest.hdrToneMapperRaw ?? "") ?? .auto
                if let res = trEngine.process(
                    frames: inputs,
                    isNightMode: manifest.isNightMode,
                    hdrStrength: manifest.hdrStrength,
                    faceBoxes: manifest.faceBoxes ?? [],
                    targetPortraitAspectRatio: manifest.targetPortraitAspectRatio,
                    pinnedReferenceIndex: manifest.pinnedReferenceIndex,
                    methodTag: manifest.hdrMethodRaw ?? (manifest.isNightMode ? "tr_night" : "tr_hdr"),
                    toneMapper: trTone,
                    sourceProperties: origSourceProps
                ) {
                    encodedData = res.encodedHDRHEIC
                    thumbCG = res.sdrImage
                    framesMerged = res.framesMerged
                    framesRejected = res.framesRejected
                    meanRes = res.meanResidual
                    outW = res.sdrImage.width
                    outH = res.sdrImage.height
                    outHasGainMap = res.hasISOGainMap
                    outStages = res.appliedStages
                    snrDB = res.framesMerged > 1 ? 10.0 * log10(Double(res.framesMerged)) : 0.0
                } else {
                    Task { @MainActor [weak self] in
                        self?.mergingAssetIDs.remove(assetID)
                        let err = NSError(domain: "FinalCam.Merge", code: -3, userInfo: [NSLocalizedDescriptionKey: "TrueRadiance HDR merge failed."])
                        CameraDiagnostics.shared.log(category: .hdrMerge, severity: .error, message: err.localizedDescription)
                        onComplete?(.failure(err))
                    }
                    return
                }
            } else {
                let merger = HDRMergeEngine()
                guard let merged = merger.mergeBurstFromDisk(bundle: bundle, manifest: manifest, anchorHEICURL: originalHEICURL) else {
                    Task { @MainActor [weak self] in
                        self?.mergingAssetIDs.remove(assetID)
                        let err = NSError(domain: "FinalCam.Merge", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to merge saved burst frames."])
                        CameraDiagnostics.shared.log(category: .hdrMerge, severity: .error, message: err.localizedDescription)
                        onComplete?(.failure(err))
                    }
                    return
                }
                let auxInspect = (try? Data(contentsOf: originalHEICURL))
                    .flatMap { MetadataPreservationManager.inspectAuxiliaryData(in: $0) }
                let baseW = (auxInspect?.properties[kCGImagePropertyPixelWidth] as? Int) ?? merged.image.width
                let baseH = (auxInspect?.properties[kCGImagePropertyPixelHeight] as? Int) ?? merged.image.height
                let baseOri = (auxInspect?.properties[kCGImagePropertyOrientation] as? Int) ?? 1
                let swapped = (baseOri >= 5 && baseOri <= 8)
                let effW = swapped ? baseH : baseW
                let effH = swapped ? baseW : baseH
                let stripSpatial = (manifest.targetPortraitAspectRatio != nil) || (effW != merged.image.width || effH != merged.image.height) || (baseOri != 1)
                guard let enc = MetadataPreservationManager.encodeHEIC(
                    cgImage: merged.image,
                    quality: 0.95,
                    baseProperties: auxInspect?.properties,
                    auxiliaryItems: MetadataPreservationManager.removingGainMaps(auxInspect?.auxiliaryItems ?? []),
                    preserveAuxIfAspectMatches: true,
                    stripSpatialAux: stripSpatial
                ) else {
                    Task { @MainActor [weak self] in
                        self?.mergingAssetIDs.remove(assetID)
                        let err = NSError(domain: "FinalCam.Merge", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode merged Display P3 HEIC."])
                        onComplete?(.failure(err))
                    }
                    return
                }
                encodedData = enc
                thumbCG = merged.image
                framesMerged = merged.framesMerged
                framesRejected = merged.framesRejected
                meanRes = merged.meanAlignmentResidual
                outW = merged.image.width
                outH = merged.image.height
                outHasGainMap = false
                outStages = merged.appliedStages
                snrDB = merged.estimatedSNRBoostDB
            }

            let procMS = (CFAbsoluteTimeGetCurrent() - procStart) * 1000.0
            let mergePrefixes = [
                "hdrlab:", "tone:", "ai_route(", "ai_mask(", "hdrlab_out(",
                "bayer_", "mfsr_", "proraw_", "rcd_demosaic", "tr_",
                "linear_nonbayer", "zero_sharpen", "rl_deconv", "supersample_",
                "tiled_", "night_", "hdr_day_", "chroma_safe_", "guided_base",
                "crop(", "rot(", "single_"
            ]
            let keptStages = baseMeta.appliedStages.filter { st in !mergePrefixes.contains(where: { st.hasPrefix($0) }) }
            let updatedStages = keptStages + outStages
            let preservedMode: CaptureMode = (baseMeta.mode == .proRAW || baseMeta.mode == .portrait)
                ? baseMeta.mode
                : (manifest.isNightMode ? .nightSight : .hdrPlus)
            let updatedMeta = CaptureMetadataRecord(
                assetID: baseMeta.assetID,
                capturedAt: baseMeta.capturedAt,
                mode: preservedMode,
                lens: baseMeta.lens,
                deviceModel: baseMeta.deviceModel,
                focalLengthMM: baseMeta.focalLengthMM,
                equivalentFocalLength35mm: baseMeta.equivalentFocalLength35mm,
                physicalApertureFNumber: baseMeta.physicalApertureFNumber,
                exposureTimeSeconds: baseMeta.exposureTimeSeconds,
                iso: baseMeta.iso,
                exposureBiasEV: baseMeta.exposureBiasEV,
                whiteBalanceTempK: baseMeta.whiteBalanceTempK,
                whiteBalanceTint: baseMeta.whiteBalanceTint,
                focusPosition: baseMeta.focusPosition,
                orientation: 1,
                colorSpaceName: "Display P3",
                pixelDimensions: PhotoDimension(width: outW, height: outH),
                rawKind: baseMeta.rawKind,
                hasHDRGainMap: outHasGainMap,
                depthSource: baseMeta.depthSource,
                hasPortraitEffectsMatte: baseMeta.hasPortraitEffectsMatte,
                capturedSemanticMattes: baseMeta.capturedSemanticMattes,
                estimatedMasksGenerated: baseMeta.estimatedMasksGenerated,
                burstFramesCaptured: manifest.frames.count,
                burstFramesMerged: framesMerged,
                burstFramesRejected: framesRejected,
                appliedStages: updatedStages,
                alignmentMeanResidual: meanRes,
                estimatedSNRBoostDB: snrDB,
                captureDurationMS: baseMeta.captureDurationMS,
                processingDurationMS: procMS,
                shalielieExportSummary: baseMeta.shalielieExportSummary
            )

            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try self.updateMergedBase(
                        assetID: assetID,
                        processedData: encodedData,
                        thumbnailCGImage: thumbCG,
                        metadata: updatedMeta
                    )
                    self.mergingAssetIDs.remove(assetID)
                    CameraDiagnostics.shared.log(
                        category: manifest.isNightMode ? .nightProcessing : .hdrMerge,
                        message: "Merged \(framesMerged)/\(manifest.frames.count) frames in \(String(format: "%.0f", procMS)) ms (isoGM:\(outHasGainMap)).",
                        details: ["stages": outStages.joined(separator: ", ")]
                    )
                    onComplete?(.success(updatedMeta))
                } catch {
                    self.mergingAssetIDs.remove(assetID)
                    onComplete?(.failure(error))
                }
            }
        }
    }

    /// Saves a copy of an image (and optional paired RAW DNG) into Apple Photos without modifying FinalCam's vault.
    public func exportToPhotosLibrary(fileURL: URL, rawURL: URL? = nil, location: CLLocation? = nil, creationDate: Date? = nil) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "FinalCam.Photos", code: -1, userInfo: [NSLocalizedDescriptionKey: "Photo Library add permission denied."])
        }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: fileURL, options: nil)
            if let loc = location {
                request.location = loc
            }
            if let date = creationDate {
                request.creationDate = date
            }
            if let raw = rawURL, FileManager.default.fileExists(atPath: raw.path) {
                let opts = PHAssetResourceCreationOptions()
                opts.shouldMoveFile = false
                request.addResource(with: .alternatePhoto, fileURL: raw, options: opts)
            }
        }
    }

    /// Exports an editable FinalCam folder copy (original + sidecars + edit history JSON, excluding bulky `burst/`).
    public func exportEditablePackageURL(for id: UUID) throws -> URL {
        let bundle = layout(for: id)
        // Clean up any stale prior temp export folders first (FC-BUG-0116).
        if let tmpItems = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil) {
            for u in tmpItems where u.lastPathComponent.hasPrefix("FinalCam_Export_") {
                try? fm.removeItem(at: u)
            }
        }
        let exportRoot = fm.temporaryDirectory.appendingPathComponent("FinalCam_Export_\(id.uuidString)", isDirectory: true)
        try fm.copyItem(at: bundle.rootDirectory, to: exportRoot)
        let burstCopy = exportRoot.appendingPathComponent("burst", isDirectory: true)
        if fm.fileExists(atPath: burstCopy.path) {
            try? fm.removeItem(at: burstCopy)
        }
        return exportRoot
    }

    /// Strictly downscales any CGImage to <= 480 px long edge before writing `thumbnail.jpg` (FC-BUG-0108).
    nonisolated private static func writeThumbnailJPEG(_ image: CGImage, to url: URL, maxLongEdge: Int = 480) {
        let long = max(image.width, image.height)
        let thumbCG: CGImage
        if long > maxLongEdge && maxLongEdge > 0 {
            let scale = Double(maxLongEdge) / Double(long)
            let tw = max(1, Int((Double(image.width) * scale).rounded()))
            let th = max(1, Int((Double(image.height) * scale).rounded()))
            let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(
                data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: tw * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: tw, height: th))
                thumbCG = ctx.makeImage() ?? image
            } else {
                thumbCG = image
            }
        } else {
            thumbCG = image
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, thumbCG, [kCGImageDestinationLossyCompressionQuality: 0.80] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }
}
