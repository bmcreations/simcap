// Fast parallel PNG encoder for live simulator IOSurface captures.
// Foundation + zlib only, so `make test` can build and test it standalone.
//
// Splits scanlines into up to 8 horizontal bands, converts 32-bit BGRA to
// upright 24-bit RGB (applying 0/90/180/270 clockwise rotation on the fly)
// with PNG filter None, compresses each band concurrently with raw level-1
// DEFLATE (Z_SYNC_FLUSH on non-final bands, Z_FINISH on the last), and joins
// the bands into one valid zlib stream using adler32_combine.

import CoreGraphics
import Foundation
import zlib

let maxScreenshotDim = 8192
let maxScreenshotPixels = 16 * 1024 * 1024

/// Map CoreSimulator's `screenProperties.uiOrientation` (1..4) to clockwise
/// degrees needed to stand a portrait framebuffer upright.
func uiOrientationTurn(_ orientation: Int) -> Int? {
    switch orientation {
    case 1: return 0    // portrait
    case 2: return 180  // portraitUpsideDown
    case 3: return 90   // landscapeLeft
    case 4: return 270  // landscapeRight
    default: return nil
    }
}

private struct EncodedBand {
    var bytes: UnsafeMutablePointer<UInt8>?
    var size: Int = 0
    var rawSize: Int = 0
    var adler: uLong = 1
}

/// Write upright RGB scanlines (with leading 0 = PNG Filter None byte per row)
/// for rows `firstRow..<endRow` into `dst`. Returns false if any pixel has
/// alpha != 255, so callers fall back rather than dropping transparency or
/// exposing hidden RGB bytes.
private func writeBandRows(
    base: UnsafePointer<UInt8>,
    width: Int,
    height: Int,
    bytesPerRow: Int,
    turn: Int,
    requireOpaque: Bool,
    firstRow: Int,
    endRow: Int,
    dst: UnsafeMutablePointer<UInt8>
) -> Bool {
    var opaque: UInt8 = 255
    var outIdx = 0
    switch turn {
    case 0:
        for y in firstRow..<endRow {
            dst[outIdx] = 0
            outIdx += 1
            var src = base.advanced(by: y * bytesPerRow)
            for _ in 0..<width {
                let b = src[0]
                let g = src[1]
                let r = src[2]
                opaque &= src[3]
                dst[outIdx] = r
                dst[outIdx + 1] = g
                dst[outIdx + 2] = b
                outIdx += 3
                src = src.advanced(by: 4)
            }
        }
    case 90:
        // Output (x, y) of size (height, width) reads source (y, height - 1 - x).
        for y in firstRow..<endRow {
            dst[outIdx] = 0
            outIdx += 1
            let colOffset = y * 4
            var sy = height - 1
            for _ in 0..<height {
                let src = base.advanced(by: sy * bytesPerRow + colOffset)
                let b = src[0]
                let g = src[1]
                let r = src[2]
                opaque &= src[3]
                dst[outIdx] = r
                dst[outIdx + 1] = g
                dst[outIdx + 2] = b
                outIdx += 3
                sy -= 1
            }
        }
    case 180:
        // Output (x, y) of size (width, height) reads source (width - 1 - x, height - 1 - y).
        for y in firstRow..<endRow {
            dst[outIdx] = 0
            outIdx += 1
            var src = base.advanced(by: (height - 1 - y) * bytesPerRow + (width - 1) * 4)
            for _ in 0..<width {
                let b = src[0]
                let g = src[1]
                let r = src[2]
                opaque &= src[3]
                dst[outIdx] = r
                dst[outIdx + 1] = g
                dst[outIdx + 2] = b
                outIdx += 3
                src = src.advanced(by: -4)
            }
        }
    case 270:
        // Output (x, y) of size (height, width) reads source (width - 1 - y, x).
        for y in firstRow..<endRow {
            dst[outIdx] = 0
            outIdx += 1
            let colOffset = (width - 1 - y) * 4
            var sy = 0
            for _ in 0..<height {
                let src = base.advanced(by: sy * bytesPerRow + colOffset)
                let b = src[0]
                let g = src[1]
                let r = src[2]
                opaque &= src[3]
                dst[outIdx] = r
                dst[outIdx + 1] = g
                dst[outIdx + 2] = b
                outIdx += 3
                sy += 1
            }
        }
    default:
        return false
    }
    return !requireOpaque || opaque == 255
}

private func compressBand(
    base: UnsafePointer<UInt8>,
    width: Int,
    height: Int,
    bytesPerRow: Int,
    turn: Int,
    requireOpaque: Bool,
    outWidth: Int,
    firstRow: Int,
    endRow: Int,
    isLast: Bool
) -> EncodedBand {
    let rawLen = (endRow - firstRow) * (outWidth * 3 + 1)
    let rows = UnsafeMutablePointer<UInt8>.allocate(capacity: rawLen)
    defer { rows.deallocate() }

    guard writeBandRows(
        base: base, width: width, height: height, bytesPerRow: bytesPerRow,
        turn: turn, requireOpaque: requireOpaque, firstRow: firstRow, endRow: endRow, dst: rows
    ) else {
        return EncodedBand()
    }

    let cap = Int(compressBound(uLong(rawLen))) + 64
    let out = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)

    var stream = z_stream()
    stream.next_in = rows
    stream.avail_in = uInt(rawLen)
    stream.next_out = out
    stream.avail_out = uInt(cap)

    let initRC = deflateInit2_(
        &stream,
        1, // Z_BEST_SPEED
        Z_DEFLATED,
        -15, // raw DEFLATE, no zlib header/trailer
        8,
        Z_DEFAULT_STRATEGY,
        ZLIB_VERSION,
        Int32(MemoryLayout<z_stream>.size)
    )
    guard initRC == Z_OK else {
        out.deallocate()
        return EncodedBand()
    }
    let flush = isLast ? Z_FINISH : Z_SYNC_FLUSH
    let rc = deflate(&stream, flush)
    let totalOut = Int(stream.total_out)
    let availIn = stream.avail_in
    let availOut = stream.avail_out
    deflateEnd(&stream)

    let wantRC = isLast ? Z_STREAM_END : Z_OK
    guard rc == wantRC, availIn == 0, availOut > 0, totalOut > 0 else {
        out.deallocate()
        return EncodedBand()
    }

    let checksum = adler32(1, rows, uInt(rawLen))
    return EncodedBand(bytes: out, size: totalOut, rawSize: rawLen, adler: checksum)
}

@inline(__always)
private func appendBE32(_ data: inout Data, _ v: UInt32) {
    var be = v.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

private func appendPNGChunk(_ png: inout Data, type: (UInt8, UInt8, UInt8, UInt8), payload: [UInt8]) {
    appendBE32(&png, UInt32(payload.count))
    let typeBytes = [type.0, type.1, type.2, type.3]
    png.append(contentsOf: typeBytes)
    var crc = typeBytes.withUnsafeBufferPointer { crc32(0, $0.baseAddress, 4) }
    if !payload.isEmpty {
        png.append(contentsOf: payload)
        crc = payload.withUnsafeBufferPointer { crc32(crc, $0.baseAddress, uInt($0.count)) }
    }
    appendBE32(&png, UInt32(crc))
}

/// Encode a 32-bit opaque BGRA pixel buffer into an upright RGB PNG.
/// `turn` is clockwise degrees (0, 90, 180, or 270). Returns nil if dimensions,
/// stride, turn, or alpha values are unsupported.
func encodeBGRAtoPNG(
    base: UnsafePointer<UInt8>,
    width: Int,
    height: Int,
    bytesPerRow: Int,
    turn: Int,
    requireOpaque: Bool = true
) -> Data? {
    guard width > 0, height > 0,
          width <= maxScreenshotDim, height <= maxScreenshotDim,
          width * height <= maxScreenshotPixels,
          bytesPerRow >= width * 4,
          turn == 0 || turn == 90 || turn == 180 || turn == 270
    else { return nil }

    let outWidth = (turn == 90 || turn == 270) ? height : width
    let outHeight = (turn == 90 || turn == 270) ? width : height
    let bandCount = min(outHeight, 8)

    let bands = UnsafeMutablePointer<EncodedBand>.allocate(capacity: bandCount)
    bands.initialize(repeating: EncodedBand(), count: bandCount)
    defer {
        for i in 0..<bandCount {
            bands[i].bytes?.deallocate()
        }
        bands.deinitialize(count: bandCount)
        bands.deallocate()
    }

    if bandCount == 1 {
        bands[0] = compressBand(
            base: base, width: width, height: height, bytesPerRow: bytesPerRow,
            turn: turn, requireOpaque: requireOpaque, outWidth: outWidth, firstRow: 0, endRow: outHeight, isLast: true
        )
    } else {
        DispatchQueue.concurrentPerform(iterations: bandCount) { i in
            let first = outHeight * i / bandCount
            let end = outHeight * (i + 1) / bandCount
            bands[i] = compressBand(
                base: base, width: width, height: height, bytesPerRow: bytesPerRow,
                turn: turn, requireOpaque: requireOpaque, outWidth: outWidth, firstRow: first, endRow: end, isLast: i + 1 == bandCount
            )
        }
    }

    var idatBodyLen = 2 + 4 // zlib header + adler32 trailer
    var combinedAdler: uLong = 1
    for i in 0..<bandCount {
        let b = bands[i]
        guard b.bytes != nil else { return nil }
        idatBodyLen += b.size
        combinedAdler = adler32_combine(combinedAdler, b.adler, b.rawSize)
    }

    // Exact capacity: 8 sig + 25 IHDR + 13 sRGB + (12 + idatBodyLen) IDAT + 12 IEND
    var png = Data()
    png.reserveCapacity(8 + 25 + 13 + 12 + idatBodyLen + 12)
    png.append(contentsOf: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])

    // IHDR: width, height, 8-bit, colorType 2 (RGB), deflate, filter 0, no interlace
    var ihdr = [UInt8](repeating: 0, count: 13)
    let wBE = UInt32(outWidth).bigEndian
    let hBE = UInt32(outHeight).bigEndian
    withUnsafeBytes(of: wBE) { for i in 0..<4 { ihdr[i] = $0[i] } }
    withUnsafeBytes(of: hBE) { for i in 0..<4 { ihdr[4 + i] = $0[i] } }
    ihdr[8] = 8
    ihdr[9] = 2
    appendPNGChunk(&png, type: (0x49, 0x48, 0x44, 0x52), payload: ihdr)

    // sRGB: perceptual rendering intent
    appendPNGChunk(&png, type: (0x73, 0x52, 0x47, 0x42), payload: [0])

    // IDAT: stream bands directly into final Data with incremental CRC32
    appendBE32(&png, UInt32(idatBodyLen))
    let idatType: [UInt8] = [0x49, 0x44, 0x41, 0x54] // "IDAT"
    png.append(contentsOf: idatType)
    var idatCRC = idatType.withUnsafeBufferPointer { crc32(0, $0.baseAddress, 4) }

    let zlibHdr: [UInt8] = [0x78, 0x01]
    png.append(contentsOf: zlibHdr)
    idatCRC = zlibHdr.withUnsafeBufferPointer { crc32(idatCRC, $0.baseAddress, 2) }

    for i in 0..<bandCount {
        let b = bands[i]
        let ptr = b.bytes!
        png.append(ptr, count: b.size)
        idatCRC = crc32(idatCRC, ptr, uInt(b.size))
    }

    var adlerBE = UInt32(truncatingIfNeeded: combinedAdler).bigEndian
    withUnsafeBytes(of: &adlerBE) { raw in
        let p = raw.bindMemory(to: UInt8.self)
        png.append(p.baseAddress!, count: 4)
        idatCRC = crc32(idatCRC, p.baseAddress!, 4)
    }
    appendBE32(&png, UInt32(idatCRC))

    // IEND
    appendPNGChunk(&png, type: (0x49, 0x45, 0x4e, 0x44), payload: [])

    return png
}

/// Encode a CGImage (e.g. from CoreDevice's CaptureScreenshotOutput) into an
/// sRGB PNG using the fast parallel banded encoder.
func encodeCGImageToPNG(_ image: CGImage) -> Data? {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0, w <= maxScreenshotDim, h <= maxScreenshotDim, w * h <= maxScreenshotPixels else {
        return nil
    }
    // Zero-copy fast path when the CGImage is already 8-bit little-endian BGRA/BGRX.
    if image.bitsPerComponent == 8,
       image.bitsPerPixel == 32,
       image.bitmapInfo.contains(.byteOrder32Little),
       (image.alphaInfo == .noneSkipFirst || image.alphaInfo == .premultipliedFirst),
       let cfData = image.dataProvider?.data,
       let ptr = CFDataGetBytePtr(cfData),
       image.bytesPerRow >= w * 4,
       CFDataGetLength(cfData) >= (h - 1) * image.bytesPerRow + w * 4 {
        return encodeBGRAtoPNG(
            base: ptr, width: w, height: h, bytesPerRow: image.bytesPerRow,
            turn: 0, requireOpaque: false
        )
    }
    // Fallback: draw once into an sRGB 32-bit BGRA bitmap and encode in parallel.
    let stride = w * 4
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: h * stride)
    defer { buf.deallocate() }
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let ctx = CGContext(
        data: buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: stride,
        space: space, bitmapInfo: info
    ) else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return encodeBGRAtoPNG(base: buf, width: w, height: h, bytesPerRow: stride, turn: 0, requireOpaque: false)
}
