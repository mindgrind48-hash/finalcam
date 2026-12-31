import Foundation

/// Defines the immutable per-photo package layout stored inside FinalCam's local Application Support vault.
/// Originals are NEVER overwritten; edits are stored as JSON recipes + rendered preview caches.
public struct AssetBundleLayout: Sendable {
    public let assetID: UUID
    public let rootDirectory: URL

    public init(assetID: UUID, assetsContainerURL: URL) {
        self.assetID = assetID
        self.rootDirectory = assetsContainerURL.appendingPathComponent(assetID.uuidString, isDirectory: true)
    }

    /// Original camera HEIC/JPEG (untouched bytes).
    public var originalImageURL: URL { rootDirectory.appendingPathComponent("original.heic") }
    /// Original Bayer RAW or Apple ProRAW DNG (when captured).
    public var originalRAWURL: URL { rootDirectory.appendingPathComponent("original.dng") }
    /// Rendered HDR+/Night Sight/processed linear master base (16-bit TIFF or HEIC).
    public var processedBaseURL: URL { rootDirectory.appendingPathComponent("processed_base.heic") }
    /// Latest rendered preview reflecting current EditRecipe (regenerable anytime).
    public var renderedPreviewURL: URL { rootDirectory.appendingPathComponent("rendered_preview.heic") }
    /// Fast thumbnail for Gallery grid.
    public var thumbnailURL: URL { rootDirectory.appendingPathComponent("thumbnail.jpg") }
    /// Optional Shalielie-patched Apple Photos compatibility export copy (never replaces original).
    public var photosCompatExportURL: URL { rootDirectory.appendingPathComponent("photos_compat.heic") }

    // Preserved auxiliary pixel buffers & calibration sidecars
    public var auxDirectory: URL { rootDirectory.appendingPathComponent("aux", isDirectory: true) }
    public var depthMapURL: URL { auxDirectory.appendingPathComponent("depth_f32.bin") }
    public var depthHeaderURL: URL { auxDirectory.appendingPathComponent("depth_header.json") }
    public var portraitMatteURL: URL { auxDirectory.appendingPathComponent("portrait_matte.png") }
    public var skinMatteURL: URL { auxDirectory.appendingPathComponent("skin_matte.png") }
    public var hairMatteURL: URL { auxDirectory.appendingPathComponent("hair_matte.png") }
    public var teethMatteURL: URL { auxDirectory.appendingPathComponent("teeth_matte.png") }
    public var glassesMatteURL: URL { auxDirectory.appendingPathComponent("glasses_matte.png") }
    public var skyMatteURL: URL { auxDirectory.appendingPathComponent("sky_matte.png") }
    public var estimatedPersonMaskURL: URL { auxDirectory.appendingPathComponent("estimated_person_mask.png") }
    public var estimatedSkinMaskURL: URL { auxDirectory.appendingPathComponent("estimated_skin_mask.png") }

    /// Directory storing captured raw/bracket frames for **capture-first, merge-later** battery saving!
    public var burstDirectory: URL { rootDirectory.appendingPathComponent("burst", isDirectory: true) }
    public var burstManifestURL: URL { burstDirectory.appendingPathComponent("manifest.json") }

    // Structured records
    public var metadataURL: URL { rootDirectory.appendingPathComponent("metadata.json") }
    public var editHistoryURL: URL { rootDirectory.appendingPathComponent("edit_history.json") }
    public var exportManifestURL: URL { rootDirectory.appendingPathComponent("manifest.json") }
}

/// Header describing binary float32 depth map dimensions, units, provenance, and calibration intrinsics.
public struct DepthSidecarHeader: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let isDisparity: Bool
    public let source: DepthSourceType
    public let minValue: Float
    public let maxValue: Float
    public let intrinsicMatrix: [Float]? // Row-major 3x3 if available
    public let referenceWidth: Int?
    public let referenceHeight: Int?

    public init(
        width: Int,
        height: Int,
        isDisparity: Bool,
        source: DepthSourceType,
        minValue: Float,
        maxValue: Float,
        intrinsicMatrix: [Float]? = nil,
        referenceWidth: Int? = nil,
        referenceHeight: Int? = nil
    ) {
        self.width = width
        self.height = height
        self.isDisparity = isDisparity
        self.source = source
        self.minValue = minValue
        self.maxValue = maxValue
        self.intrinsicMatrix = intrinsicMatrix
        self.referenceWidth = referenceWidth
        self.referenceHeight = referenceHeight
    }
}

/// Persisted manifest describing unmerged or mergeable burst frames saved on disk.
public struct BurstManifest: Codable, Equatable, Sendable {
    public struct FrameEntry: Codable, Equatable, Sendable {
        public let filename: String
        public let evBias: Float
        public let isDNG: Bool

        public init(filename: String, evBias: Float, isDNG: Bool) {
            self.filename = filename
            self.evBias = evBias
            self.isDNG = isDNG
        }
    }

    public let frames: [FrameEntry]
    public let isNightMode: Bool
    public let isoEstimate: Double
    public let hdrStrength: Double
    public var pinnedReferenceIndex: Int?
    public let targetPortraitAspectRatio: Double?
    public let faceBoxes: [NormalizedRect]?
    public let useTrueRadianceHDR: Bool
    public let hdrMethodRaw: String?
    public let hdrLabEngineRaw: String?
    public let hdrToneMapperRaw: String?
    public let proRAWLocalToneMap: Double?
    public let captureOrientationRaw: UInt32?
    public let useAISemanticFinishing: Bool?
    public let aiRouteReason: String?
    public let enableOpticalDeconv: Bool?
    public let supersample48To24: Bool?
    public let zeroArtificialSharpening: Bool?
    public var isMerged: Bool

    public init(
        frames: [FrameEntry],
        isNightMode: Bool,
        isoEstimate: Double,
        hdrStrength: Double,
        pinnedReferenceIndex: Int? = nil,
        targetPortraitAspectRatio: Double? = nil,
        faceBoxes: [NormalizedRect]? = nil,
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
    ) {
        self.frames = frames
        self.isNightMode = isNightMode
        self.isoEstimate = isoEstimate
        self.hdrStrength = hdrStrength
        self.pinnedReferenceIndex = pinnedReferenceIndex
        self.targetPortraitAspectRatio = targetPortraitAspectRatio
        self.faceBoxes = faceBoxes
        self.useTrueRadianceHDR = useTrueRadianceHDR
        self.hdrMethodRaw = hdrMethodRaw
        self.hdrLabEngineRaw = hdrLabEngineRaw
        self.hdrToneMapperRaw = hdrToneMapperRaw
        self.proRAWLocalToneMap = proRAWLocalToneMap
        self.captureOrientationRaw = captureOrientationRaw
        self.useAISemanticFinishing = useAISemanticFinishing
        self.aiRouteReason = aiRouteReason
        self.enableOpticalDeconv = enableOpticalDeconv
        self.supersample48To24 = supersample48To24
        self.zeroArtificialSharpening = zeroArtificialSharpening
        self.isMerged = isMerged
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        frames = try c.decode([FrameEntry].self, forKey: .frames)
        isNightMode = try c.decode(Bool.self, forKey: .isNightMode)
        isoEstimate = try c.decode(Double.self, forKey: .isoEstimate)
        hdrStrength = try c.decode(Double.self, forKey: .hdrStrength)
        pinnedReferenceIndex = try c.decodeIfPresent(Int.self, forKey: .pinnedReferenceIndex)
        targetPortraitAspectRatio = try c.decodeIfPresent(Double.self, forKey: .targetPortraitAspectRatio)
        faceBoxes = try c.decodeIfPresent([NormalizedRect].self, forKey: .faceBoxes)
        useTrueRadianceHDR = (try? c.decodeIfPresent(Bool.self, forKey: .useTrueRadianceHDR)) ?? false
        hdrMethodRaw = try? c.decodeIfPresent(String.self, forKey: .hdrMethodRaw)
        hdrLabEngineRaw = try? c.decodeIfPresent(String.self, forKey: .hdrLabEngineRaw)
        hdrToneMapperRaw = try? c.decodeIfPresent(String.self, forKey: .hdrToneMapperRaw)
        proRAWLocalToneMap = try? c.decodeIfPresent(Double.self, forKey: .proRAWLocalToneMap)
        captureOrientationRaw = try? c.decodeIfPresent(UInt32.self, forKey: .captureOrientationRaw)
        useAISemanticFinishing = try? c.decodeIfPresent(Bool.self, forKey: .useAISemanticFinishing)
        aiRouteReason = try? c.decodeIfPresent(String.self, forKey: .aiRouteReason)
        enableOpticalDeconv = try? c.decodeIfPresent(Bool.self, forKey: .enableOpticalDeconv)
        supersample48To24 = try? c.decodeIfPresent(Bool.self, forKey: .supersample48To24)
        zeroArtificialSharpening = try? c.decodeIfPresent(Bool.self, forKey: .zeroArtificialSharpening)
        isMerged = (try? c.decodeIfPresent(Bool.self, forKey: .isMerged)) ?? false
    }
}

/// Complete portable record used for Gallery display, persistence, and editable project export/import.
public struct FinalCamAssetRecord: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var metadata: CaptureMetadataRecord
    public var editHistory: EditHistoryStack
    public var hasOriginalRAW: Bool
    public var hasProcessedBase: Bool
    public var hasDepthSidecar: Bool
    public var hasShalielieCompatCopy: Bool
    public var hasPendingBurstMerge: Bool
    public var isFavorite: Bool

    public init(
        id: UUID,
        metadata: CaptureMetadataRecord,
        editHistory: EditHistoryStack,
        hasOriginalRAW: Bool = false,
        hasProcessedBase: Bool = false,
        hasDepthSidecar: Bool = false,
        hasShalielieCompatCopy: Bool = false,
        hasPendingBurstMerge: Bool = false,
        isFavorite: Bool = false
    ) {
        self.id = id
        self.metadata = metadata
        self.editHistory = editHistory
        self.hasOriginalRAW = hasOriginalRAW
        self.hasProcessedBase = hasProcessedBase
        self.hasDepthSidecar = hasDepthSidecar
        self.hasShalielieCompatCopy = hasShalielieCompatCopy
        self.hasPendingBurstMerge = hasPendingBurstMerge
        self.isFavorite = isFavorite
    }

    public var currentRecipe: EditRecipe { editHistory.currentRecipe }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        metadata = try c.decode(CaptureMetadataRecord.self, forKey: .metadata)
        editHistory = (try? c.decode(EditHistoryStack.self, forKey: .editHistory)) ?? EditHistoryStack(originalRecipe: .original())
        hasOriginalRAW = (try? c.decodeIfPresent(Bool.self, forKey: .hasOriginalRAW)) ?? false
        hasProcessedBase = (try? c.decodeIfPresent(Bool.self, forKey: .hasProcessedBase)) ?? false
        hasDepthSidecar = (try? c.decodeIfPresent(Bool.self, forKey: .hasDepthSidecar)) ?? false
        hasShalielieCompatCopy = (try? c.decodeIfPresent(Bool.self, forKey: .hasShalielieCompatCopy)) ?? false
        hasPendingBurstMerge = (try? c.decodeIfPresent(Bool.self, forKey: .hasPendingBurstMerge)) ?? false
        isFavorite = (try? c.decodeIfPresent(Bool.self, forKey: .isFavorite)) ?? false
    }
}
