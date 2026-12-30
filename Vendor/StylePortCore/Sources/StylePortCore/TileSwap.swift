#if canImport(ImageIO)
import CoreGraphics
import Foundation
import ImageIO

/// FinalCam addition (MITNC-1.0 compliant): Hybrid ISO-BMFF Primary-Tile Swap.
/// Replaces ONLY the primary tile payloads (`dimg`) and embedded HEVC thumbnail (`thmb`) inside
/// a native iPhone Anchor HEIC with pixels from an Anchor-aligned merged HDR+/Night `CGImage`,
/// keeping 100% of the Anchor's Depth, Disparity, Portrait matte, Semantic mattes, XMP sidecars,
/// Exif, and MakerNote face metadata byte-identical via `Graft.rebuild`.
/// Disables the mismatched unmerged `HDRGainMap` by repointing only `hdrGrid`'s `auxC` property
/// to an inert URI so `StylePorter` treats the merged file as SDR and recomputes linear scene
/// statistics & light maps from the new merged thumbnail.
enum TileSwap {
    static let disabledHDRURI = "urn:finalcam:disabled:hdrgainmap"

    static func replacePrimaryPixels(
        in anchorData: Data,
        with mergedUpright: CGImage,
        dropHDRGainMap: Bool = true
    ) throws -> Data {
        let data = anchorData.stylePortBytes
        let discovery = try HEIF.discover(data)
        guard let thumbID = discovery.thumbnail,
              !discovery.primaryTiles.isEmpty,
              let firstTile = discovery.primaryTiles.first else {
            throw StylePortError.unsupportedPhoto
        }
        guard discovery.locations.version == 1,
              discovery.locations.offsetSize == 4,
              discovery.locations.lengthSize == 4,
              discovery.locations.baseOffsetSize == 0,
              discovery.locations.indexSize == 0 else {
            throw StylePortError.invalidData("Unsupported Anchor iloc layout for tile swap.")
        }
        guard let storedW = HEIF.dimensions(discovery.properties, itemID: discovery.primary).0,
              let storedH = HEIF.dimensions(discovery.properties, itemID: discovery.primary).1,
              storedW > 0, storedH > 0,
              let tileW = HEIF.dimensions(discovery.properties, itemID: firstTile).0,
              let tileH = HEIF.dimensions(discovery.properties, itemID: firstTile).1,
              tileW > 0, tileH > 0 else {
            throw StylePortError.invalidData("Anchor missing primary or tile ispe dimensions.")
        }
        let cols = (storedW + tileW - 1) / tileW
        let rows = (storedH + tileH - 1) / tileH
        guard rows * cols == discovery.primaryTiles.count else {
            throw StylePortError.invalidData("Anchor tile count (\(discovery.primaryTiles.count)) != \(cols)x\(rows).")
        }

        let irot = try HEIF.rotationAngle(data, table: discovery.properties, itemID: discovery.primary)
        let imir = try HEIF.mirrorAxis(data, table: discovery.properties, itemID: discovery.primary)
        let (dispW, dispH) = HEIF.displayDimensions(width: storedW, height: storedH, angle: irot)
        let srcRatio = Double(mergedUpright.width) / Double(max(1, mergedUpright.height))
        let dstRatio = Double(dispW) / Double(max(1, dispH))
        guard abs(srcRatio - dstRatio) <= 0.03 else {
            throw StylePortError.invalidData("Merged aspect mismatch vs Anchor (\(mergedUpright.width)x\(mergedUpright.height) vs \(dispW)x\(dispH)).")
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let storedCanvas = orientToStored(
            mergedUpright,
            storedWidth: storedW,
            storedHeight: storedH,
            irot: irot,
            imir: imir,
            colorSpace: colorSpace
        ) else {
            throw StylePortError.invalidData("Could not reorient merged image to Anchor stored coordinates.")
        }

        // Encode all primary tiles in Display P3 via ImageIO (matching RasterImport.encode).
        var encodedTiles: [RasterImport.EncodedImage] = []
        encodedTiles.reserveCapacity(discovery.primaryTiles.count)
        for row in 0..<rows {
            for col in 0..<cols {
                guard let tileImg = cropTile(storedCanvas, x: col * tileW, y: row * tileH, tileW: tileW, tileH: tileH, colorSpace: colorSpace) else {
                    throw StylePortError.invalidData("Failed to slice tile (\(col),\(row)).")
                }
                encodedTiles.append(try RasterImport.encode(tileImg))
            }
        }

        // Encode thumbnail matching Anchor's exact stored thumbnail dimensions.
        let thumbDims = HEIF.dimensions(discovery.properties, itemID: thumbID)
        let tw = max(2, thumbDims.0 ?? 416)
        let th = max(2, thumbDims.1 ?? 312)
        guard let thumbCG = drawScaled(storedCanvas, width: tw, height: th, colorSpace: colorSpace) else {
            throw StylePortError.invalidData("Failed to render merged thumbnail.")
        }
        let encodedThumb = try RasterImport.encode(thumbCG)

        let ftyp = try topBox(data, type: "ftyp")
        let ftypBytes = try byteSlice(data, ftyp.offset, ftyp.size)
        var meta = try byteSlice(data, discovery.meta.offset, discovery.meta.size)
        var props = try HEIF.parseProperties(meta, meta: topBox(meta, type: "meta"))
        guard props.flags & 1 == 0 else {
            throw StylePortError.invalidData("Wide ipma is not supported for tile swap.")
        }

        // Pre-seed cache with existing `ipco` properties so identical colr/pixi boxes are reused
        // instead of duplicating past the 127-property narrow-`ipma` limit on Portrait photos.
        var appendedCache: [Bytes: Int] = [:]
        for existingProp in props.properties where existingProp.index <= 127 {
            if let existingBox = try? byteSlice(meta, existingProp.box.offset, existingProp.box.size) {
                appendedCache[existingBox] = existingProp.index
            }
        }
        func ensureProp(_ box: Bytes?) throws -> Int? {
            guard let box else { return nil }
            if let existing = appendedCache[box] { return existing }
            guard props.properties.count < 126 else {
                throw StylePortError.invalidData("Anchor ipco exceeded 127-property limit.")
            }
            let res = try HEIF.appendProperty(in: meta, box: box)
            meta = res.0
            props = try HEIF.parseProperties(meta, meta: topBox(meta, type: "meta"))
            appendedCache[box] = res.1
            return res.1
        }

        func repointIfNeeded(itemID: Int, type: String, newBox: Bytes?) throws {
            guard let newIdx = try ensureProp(newBox),
                  let oldProp = HEIF.property(props, itemID: itemID, type: type) else { return }
            if oldProp.index != newIdx {
                meta = try HEIF.repointProperty(in: meta, itemID: itemID, oldIndex: oldProp.index, newIndex: newIdx)
                props = try HEIF.parseProperties(meta, meta: topBox(meta, type: "meta"))
            }
        }

        var payloads: [Int: Bytes] = [:]
        for (idx, itemID) in discovery.primaryTiles.enumerated() {
            let enc = encodedTiles[idx]
            payloads[itemID] = enc.sample
            try repointIfNeeded(itemID: itemID, type: "hvcC", newBox: enc.hvcC)
            try repointIfNeeded(itemID: itemID, type: "colr", newBox: enc.colr)
            try repointIfNeeded(itemID: itemID, type: "pixi", newBox: enc.pixi)
        }
        if let firstEnc = encodedTiles.first {
            try repointIfNeeded(itemID: discovery.primary, type: "colr", newBox: firstEnc.colr)
            try repointIfNeeded(itemID: discovery.primary, type: "pixi", newBox: firstEnc.pixi)
        }

        payloads[thumbID] = encodedThumb.sample
        try repointIfNeeded(itemID: thumbID, type: "hvcC", newBox: encodedThumb.hvcC)
        try repointIfNeeded(itemID: thumbID, type: "colr", newBox: encodedThumb.colr)
        try repointIfNeeded(itemID: thumbID, type: "pixi", newBox: encodedThumb.pixi)

        // Neutralize mismatched unmerged HDRGainMap on hdrGrid AND hide/retype any ISO 21496-1 `tmap`
        // item inside `meta/iinf` so Apple Photos never applies the unmerged anchor's ISO gain map
        // over merged HDR+/Night pixels (and `Graft`/`Texture` stop targeting the stale `tmap`).
        if dropHDRGainMap {
            if let hdrID = discovery.hdrGrid {
                let inertAux = HEIF.auxiliaryTypeBox(disabledHDRURI)
                try repointIfNeeded(itemID: hdrID, type: "auxC", newBox: inertAux)
            }
            meta = try neutralizeTmapItems(in: meta)
        }

        let rebuilt = try Graft.rebuild(data, discovery: discovery, ftyp: ftypBytes, meta: meta, payloads: payloads)
        return rebuilt.stylePortData
    }

    /// Rewrites `infe` entries whose 4-byte item type is `"tmap"` to `"void"` and sets the
    /// ISO 14496-12 hidden flag (`flags |= 1`) in place (exact same byte length — zero offset shift).
    private static func neutralizeTmapItems(in meta: Bytes) throws -> Bytes {
        let metaBox = try topBox(meta, type: "meta")
        let children = try metaChildren(meta, meta: metaBox)
        guard let iinf = children.first(where: { $0.type == "iinf" }) else { return meta }
        var out = meta
        let iinfVersion = Int(out[iinf.offset + iinf.headerSize])
        let start = iinf.offset + iinf.headerSize + 4 + (iinfVersion == 0 ? 2 : 4)
        for entry in try siblingBoxes(out, from: start, to: iinf.offset + iinf.size) where entry.type == "infe" {
            let body = entry.offset + entry.headerSize
            guard body + 4 <= entry.offset + entry.size else { continue }
            let itemVersion = Int(out[body])
            guard itemVersion == 2 || itemVersion == 3 else { continue }
            let typePos = body + 4 + (itemVersion == 2 ? 2 : 4) + 2
            guard typePos + 4 <= entry.offset + entry.size else { continue }
            if try fourCC(out, at: typePos) == "tmap" {
                try writeBytes(Bytes("void".utf8), into: &out, at: typePos)
                out[body + 3] |= 0x01 // ISO-BMFF item_is_hidden flag
            }
        }
        return out
    }

    private static func drawScaled(_ image: CGImage, width: Int, height: Int, colorSpace: CGColorSpace) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private static func cropTile(_ canvas: CGImage, x: Int, y: Int, tileW: Int, tileH: Int, colorSpace: CGColorSpace) -> CGImage? {
        let cw = max(0, min(tileW, canvas.width - x))
        let ch = max(0, min(tileH, canvas.height - y))
        guard cw > 0, ch > 0,
              let part = canvas.cropping(to: CGRect(x: x, y: y, width: cw, height: ch)),
              let ctx = CGContext(
                data: nil, width: tileW, height: tileH, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: tileW, height: tileH))
        ctx.draw(part, in: CGRect(x: 0, y: tileH - ch, width: cw, height: ch))
        return ctx.makeImage()
    }

    /// Maps an upright `CGImage` back into the Anchor HEIC's stored pixel space `(storedWidth, storedHeight)`
    /// matching `PeopleDetection.toStored` / `HEIF.rotationAngle` & optional `imir` mirror axis.
    private static func orientToStored(
        _ upright: CGImage,
        storedWidth: Int,
        storedHeight: Int,
        irot: Int,
        imir: Int?,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let (upW, upH) = HEIF.displayDimensions(width: storedWidth, height: storedHeight, angle: irot)
        guard let scaled = drawScaled(upright, width: upW, height: upH, colorSpace: colorSpace) else { return nil }
        if irot == 0 && imir == nil { return scaled }

        let bpp = 4
        var src = [UInt8](repeating: 0, count: upW * upH * bpp)
        let ok = src.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: upW, height: upH, bitsPerComponent: 8,
                bytesPerRow: upW * bpp, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.draw(scaled, in: CGRect(x: 0, y: 0, width: upW, height: upH))
            return true
        }
        guard ok else { return nil }

        var dst = [UInt8](repeating: 0, count: storedWidth * storedHeight * bpp)
        for y in 0..<storedHeight {
            for x in 0..<storedWidth {
                // First undo irot (exact match with PeopleDetection.toStored), then undo imir if present.
                var dx: Int
                var dy: Int
                switch irot {
                case 90:
                    dx = y; dy = storedWidth - 1 - x
                case 180:
                    dx = storedWidth - 1 - x; dy = storedHeight - 1 - y
                case 270:
                    dx = storedHeight - 1 - y; dy = x
                default:
                    dx = x; dy = y
                }
                if let axis = imir {
                    if axis == 1 { dx = upW - 1 - dx } else { dy = upH - 1 - dy }
                }
                dx = max(0, min(upW - 1, dx))
                dy = max(0, min(upH - 1, dy))
                let from = (dy * upW + dx) * bpp
                let to = (y * storedWidth + x) * bpp
                dst[to] = src[from]
                dst[to + 1] = src[from + 1]
                dst[to + 2] = src[from + 2]
                dst[to + 3] = src[from + 3]
            }
        }
        guard let provider = CGDataProvider(data: Data(dst) as CFData) else { return nil }
        return CGImage(
            width: storedWidth, height: storedHeight, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: storedWidth * bpp, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}
#endif
