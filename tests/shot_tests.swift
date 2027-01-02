import CoreGraphics
import Foundation
import ImageIO

// make test: parallel banded PNG encoder (shot.swift), verifying decoded pixels
// through Apple's ImageIO across all 4 rotations, padded strides, small/tall
// shapes, and rejection of non-opaque pixels.

var failures = 0
func check(_ ok: Bool, _ what: @autoclosure () -> String, line: Int = #line) {
    if !ok { failures += 1; print("FAIL line \(line): \(what())") }
}

func decodePNG(_ data: Data) -> (width: Int, height: Int, rgba: [UInt8])? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else { return nil }
    let w = img.width
    let h = img.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(
        data: &rgba,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else { return nil }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (w, h, rgba)
}

func makeTestBGRA(width: Int, height: Int, stride: Int, alpha: UInt8 = 255) -> [UInt8] {
    var buf = [UInt8](repeating: 0xAA, count: height * stride)
    for y in 0..<height {
        for x in 0..<width {
            let off = y * stride + x * 4
            buf[off + 0] = UInt8((x * 7 + y * 13) & 0xFF) // B
            buf[off + 1] = UInt8((x * 11 + y * 5) & 0xFF) // G
            buf[off + 2] = UInt8((x * 3 + y * 17) & 0xFF) // R
            buf[off + 3] = alpha                          // A
        }
    }
    return buf
}

func expectedRGB(src: [UInt8], width: Int, height: Int, stride: Int, turn: Int, x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
    let sx: Int, sy: Int
    switch turn {
    case 0:   sx = x;              sy = y
    case 90:  sx = y;              sy = height - 1 - x
    case 180: sx = width - 1 - x;  sy = height - 1 - y
    case 270: sx = width - 1 - y;  sy = x
    default:  fatalError("bad turn")
    }
    let off = sy * stride + sx * 4
    return (src[off + 2], src[off + 1], src[off + 0])
}

@main
struct ShotTests {
    static func main() {
        // Test all 4 rotations with non-trivial stride padding and multi-band height.
        let w = 73, h = 119, stride = w * 4 + 28
        let bgra = makeTestBGRA(width: w, height: h, stride: stride)

        for turn in [0, 90, 180, 270] {
            let png = bgra.withUnsafeBufferPointer { p in
                encodeBGRAtoPNG(base: p.baseAddress!, width: w, height: h, bytesPerRow: stride, turn: turn)
            }
            check(png != nil, "encode turn=\(turn) returned nil")
            guard let png else { continue }
            guard let dec = decodePNG(png) else {
                check(false, "ImageIO failed to decode turn=\(turn)")
                continue
            }
            let wantW = (turn == 90 || turn == 270) ? h : w
            let wantH = (turn == 90 || turn == 270) ? w : h
            check(dec.width == wantW && dec.height == wantH, "turn=\(turn) dims \(dec.width)x\(dec.height) != \(wantW)x\(wantH)")
            var mismatch = 0
            for y in 0..<wantH {
                for x in 0..<wantW {
                    let (er, eg, eb) = expectedRGB(src: bgra, width: w, height: h, stride: stride, turn: turn, x: x, y: y)
                    let off = (y * wantW + x) * 4
                    if dec.rgba[off] != er || dec.rgba[off + 1] != eg || dec.rgba[off + 2] != eb || dec.rgba[off + 3] != 255 {
                        mismatch += 1
                    }
                }
            }
            check(mismatch == 0, "turn=\(turn) had \(mismatch) mismatched pixels")
        }

        // Single-band (height < 8) and 1x1 edge cases.
        for (sw, sh) in [(1, 1), (5, 3), (17, 7)] {
            let small = makeTestBGRA(width: sw, height: sh, stride: sw * 4)
            let png = small.withUnsafeBufferPointer {
                encodeBGRAtoPNG(base: $0.baseAddress!, width: sw, height: sh, bytesPerRow: sw * 4, turn: 0)
            }
            let dec = png.flatMap(decodePNG)
            check(dec?.width == sw && dec?.height == sh, "small \(sw)x\(sh) failed")
        }

        // Non-opaque pixel must be rejected so caller falls back to simctl.
        var nonOpaque = makeTestBGRA(width: 16, height: 16, stride: 64)
        nonOpaque[10 * 64 + 3 * 4 + 3] = 254
        let rej = nonOpaque.withUnsafeBufferPointer {
            encodeBGRAtoPNG(base: $0.baseAddress!, width: 16, height: 16, bytesPerRow: 64, turn: 0)
        }
        check(rej == nil, "non-opaque buffer should return nil")

        // Invalid turn and stride rejected.
        let badTurn = bgra.withUnsafeBufferPointer {
            encodeBGRAtoPNG(base: $0.baseAddress!, width: w, height: h, bytesPerRow: stride, turn: 45)
        }
        check(badTurn == nil, "invalid turn should return nil")
        let badStride = bgra.withUnsafeBufferPointer {
            encodeBGRAtoPNG(base: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4 - 4, turn: 0)
        }
        check(badStride == nil, "short stride should return nil")

        // Orientation turn mapping.
        check(uiOrientationTurn(1) == 0, "portrait")
        check(uiOrientationTurn(2) == 180, "upsideDown")
        check(uiOrientationTurn(3) == 90, "landscapeLeft")
        check(uiOrientationTurn(4) == 270, "landscapeRight")
        check(uiOrientationTurn(0) == nil && uiOrientationTurn(5) == nil, "unknown orientations")

        // CGImage fast path (round-trip through ImageIO CGImage).
        if let firstPNG = bgra.withUnsafeBufferPointer({ encodeBGRAtoPNG(base: $0.baseAddress!, width: w, height: h, bytesPerRow: stride, turn: 0) }),
           let src = CGImageSourceCreateWithData(firstPNG as CFData, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            let reencoded = encodeCGImageToPNG(cg)
            check(reencoded != nil, "encodeCGImageToPNG returned nil")
            if let reencoded, let dec = decodePNG(reencoded) {
                check(dec.width == w && dec.height == h, "CGImage dims \(dec.width)x\(dec.height) != \(w)x\(h)")
                var bad = 0
                for y in 0..<h {
                    for x in 0..<w {
                        let (er, eg, eb) = expectedRGB(src: bgra, width: w, height: h, stride: stride, turn: 0, x: x, y: y)
                        let off = (y * w + x) * 4
                        if dec.rgba[off] != er || dec.rgba[off + 1] != eg || dec.rgba[off + 2] != eb { bad += 1 }
                    }
                }
                check(bad == 0, "CGImage roundtrip had \(bad) mismatched pixels")
            }
        } else {
            check(false, "failed to create test CGImage")
        }

        if failures > 0 { exit(1) }
        print("shot_tests: ok")
    }
}
