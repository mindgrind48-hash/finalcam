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
        let transformOrder = HEIF.transformOrder(discovery.properties, itemID: discovery.primary)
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
            transformOrder: transformOrder,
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

        // Encode thumbnail matching Anchor's exact stored thumbnail dimensions and its own irot/imir.
        let thumbDims = HEIF.dimensions(discovery.properties, itemID: thumbID)
        let tw = max(2, thumbDims.0 ?? 416)
        let th = max(2, thumbDims.1 ?? 312)
        let thumbIrot = try HEIF.rotationAngle(data, table: discovery.properties, itemID: thumbID)
        let thumbImir = try HEIF.mirrorAxis(data, table: discovery.properties, itemID: thumbID)
        let thumbOrder = HEIF.transformOrder(discovery.properties, itemID: thumbID)
        guard let thumbCG = orientToStored(
            mergedUpright,
            storedWidth: tw,
            storedHeight: th,
            irot: thumbIrot,
            imir: thumbImir,
            transformOrder: thumbOrder,
            colorSpace: colorSpace
        ) else {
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
            guard let newBox,
                  let oldProp = HEIF.property(props, itemID: itemID, type: type),
                  let newIdx = try ensureProp(newBox) else { return }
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

        // Neutralize mismatched unmerged HDRGainMap ONLY on hdrGrid so Apple Photos never boosts
        // a tone-mapped HDR+/Night merge using the single unmerged anchor's gain curve.
        if dropHDRGainMap, let hdrID = discovery.hdrGrid {
            let inertAux = HEIF.auxiliaryTypeBox(disabledHDRURI)
            try repointIfNeeded(itemID: hdrID, type: "auxC", newBox: inertAux)
        }

        let rebuilt = try Graft.rebuild(data, discovery: discovery, ftyp: ftypBytes, meta: meta, payloads: payloads)
        return rebuilt.stylePortData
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
    /// by forwarding `irot`/`imir` in exact `ipma` property order (ISO/IEC 23008-12 §6.5.9, FC-BUG-0169).
    private static func orientToStored(
        _ upright: CGImage,
        storedWidth: Int,
        storedHeight: Int,
        irot: Int,
        imir: Int?,
        transformOrder: [String],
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

        let steps: [String] = transformOrder.isEmpty ? ["irot", "imir"] : transformOrder
        var dst = [UInt8](repeating: 0, count: storedWidth * storedHeight * bpp)
        for y in 0..<storedHeight {
            for x in 0..<storedWidth {
                // Evaluate stored(x,y) = upright(forward(x,y)) by applying ipma transforms in exact forward order
                // (equivalent to inverting them in reverse ipma order).
                var dx = x
                var dy = y
                var curW = storedWidth
                var curH = storedHeight
                for step in steps {
                    if step == "irot", irot != 0 {
                        let nx: Int
                        let ny: Int
                        switch irot {
                        case 90:
                            nx = dy; ny = curW - 1 - dx
                            swap(&curW, &curH)
                        case 180:
                            nx = curW - 1 - dx; ny = curH - 1 - dy
                        case 270:
                            nx = curH - 1 - dy; ny = dx
                            swap(&curW, &curH)
                        default:
                            nx = dx; ny = dy
                        }
                        dx = nx; dy = ny
                    } else if step == "imir", let axis = imir {
                        if axis == 1 { dx = curW - 1 - dx } else { dy = curH - 1 - dy }
                    }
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
