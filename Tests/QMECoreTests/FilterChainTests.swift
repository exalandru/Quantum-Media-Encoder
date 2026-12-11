import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
@testable import QMECore

// MARK: - Frames, buffers, CPU reference (double precision, same ColorMath constants)

struct TestFrame {
    var bits: Int
    var subX: Int
    var subY: Int
    var w: Int
    var h: Int
    var y: [Double]
    var cb: [Double]
    var cr: [Double]
    var cw: Int { w / subX }
    var ch: Int { h / subY }
}

private let allFormats: [OSType] = [
    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
    kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
]

func layoutOf(_ osType: OSType) -> ChainBufferLayout { ChainBufferLayout.of(osType)! }

/// Deterministic pseudo-random legal video-range frame (worst case for ringing).
func noiseFrame(osType: OSType, w: Int, h: Int, seed: UInt64) -> TestFrame {
    let l = layoutOf(osType)
    let q = ColorMath.Quant(bits: l.bits)
    var state = seed
    func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double((state >> 33) & 0xFFFF) / 65535.0
    }
    func code(_ off: Double, _ rng: Double) -> Double { (off + next() * rng).rounded() }
    var f = TestFrame(bits: l.bits, subX: l.subX, subY: l.subY, w: w, h: h, y: [], cb: [], cr: [])
    f.y = (0..<(w * h)).map { _ in code(q.yOffset, q.yRange) }
    f.cb = (0..<(f.cw * f.ch)).map { _ in code(q.yOffset, q.cRange) }
    f.cr = (0..<(f.cw * f.ch)).map { _ in code(q.yOffset, q.cRange) }
    return f
}

func solidFrame(osType: OSType, w: Int, h: Int, y: Double, cb: Double, cr: Double) -> TestFrame {
    let l = layoutOf(osType)
    let n = (w / l.subX) * (h / l.subY)
    return TestFrame(bits: l.bits, subX: l.subX, subY: l.subY, w: w, h: h,
                     y: [Double](repeating: y, count: w * h),
                     cb: [Double](repeating: cb, count: n), cr: [Double](repeating: cr, count: n))
}

func makeBuffer(_ f: TestFrame, osType: OSType) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                                  kCVPixelBufferMetalCompatibilityKey: true]
    precondition(CVPixelBufferCreate(kCFAllocatorDefault, f.w, f.h, osType, attrs as CFDictionary, &pb) == kCVReturnSuccess)
    let buffer = pb!
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
    let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    for row in 0..<f.h {
        for col in 0..<f.w {
            let v = f.y[row * f.w + col]
            if f.bits == 8 { lumaBase.advanced(by: row * lumaStride + col).storeBytes(of: UInt8(v), as: UInt8.self) }
            else { lumaBase.advanced(by: row * lumaStride + col * 2).storeBytes(of: UInt16(v) << 6, as: UInt16.self) }
        }
    }
    for row in 0..<f.ch {
        for col in 0..<f.cw {
            let i = row * f.cw + col
            if f.bits == 8 {
                chromaBase.advanced(by: row * chromaStride + col * 2).storeBytes(of: UInt8(f.cb[i]), as: UInt8.self)
                chromaBase.advanced(by: row * chromaStride + col * 2 + 1).storeBytes(of: UInt8(f.cr[i]), as: UInt8.self)
            } else {
                chromaBase.advanced(by: row * chromaStride + col * 4).storeBytes(of: UInt16(f.cb[i]) << 6, as: UInt16.self)
                chromaBase.advanced(by: row * chromaStride + col * 4 + 2).storeBytes(of: UInt16(f.cr[i]) << 6, as: UInt16.self)
            }
        }
    }
    return buffer
}

func readFrame(_ pb: CVPixelBuffer) -> TestFrame {
    let l = layoutOf(CVPixelBufferGetPixelFormatType(pb))
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    var f = TestFrame(bits: l.bits, subX: l.subX, subY: l.subY, w: w, h: h, y: [], cb: [], cr: [])
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let lumaBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!
    let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let chromaBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
    for row in 0..<h {
        for col in 0..<w {
            if l.bits == 8 { f.y.append(Double(lumaBase.load(fromByteOffset: row * lumaStride + col, as: UInt8.self))) }
            else { f.y.append(Double(lumaBase.load(fromByteOffset: row * lumaStride + col * 2, as: UInt16.self) >> 6)) }
        }
    }
    for row in 0..<f.ch {
        for col in 0..<f.cw {
            if l.bits == 8 {
                f.cb.append(Double(chromaBase.load(fromByteOffset: row * chromaStride + col * 2, as: UInt8.self)))
                f.cr.append(Double(chromaBase.load(fromByteOffset: row * chromaStride + col * 2 + 1, as: UInt8.self)))
            } else {
                f.cb.append(Double(chromaBase.load(fromByteOffset: row * chromaStride + col * 4, as: UInt16.self) >> 6))
                f.cr.append(Double(chromaBase.load(fromByteOffset: row * chromaStride + col * 4 + 2, as: UInt16.self) >> 6))
            }
        }
    }
    return f
}

/// 1-D Lanczos-3 resample with normalised weights and clamped reads.
private func resample1D(_ values: [Double], origin: Double, scale: Double, dstLen: Int, limitToRange: Bool = false) -> [Double] {
    (0..<dstLen).map { i in
        let (first, weights) = ColorMath.taps(index: i, origin: origin, scale: scale)
        var acc = 0.0, sum = 0.0, lowest = Double.infinity, highest = -Double.infinity
        for (k, w) in weights.enumerated() {
            let j = min(max(first + k, 0), values.count - 1)
            acc += w * values[j]
            sum += w
            lowest = min(lowest, values[j]); highest = max(highest, values[j])
        }
        let result = acc / sum
        return limitToRange ? min(max(result, lowest), highest) : result
    }
}

/// The golden: independent double-precision implementation of the documented
/// chain, built on the SAME ColorMath constants and tap enumeration.
/// Chroma plane to full resolution (horizontal then vertical) at the given siting.
func upsampleChroma(_ f: TestFrame, _ plane: [Double], siting: ColorMath.Siting) -> [Double] {
    var rows = plane
    var width = f.cw
    if f.subX == 2 {
        rows = []
        let origin = ColorMath.upsampleOrigin(shift: siting.shiftX)
        for r in 0..<f.ch {
            rows += resample1D(Array(plane[(r * f.cw)..<((r + 1) * f.cw)]), origin: origin, scale: 0.5, dstLen: f.w)
        }
        width = f.w
    }
    guard f.subY == 2 else { return rows }
    var out = [Double](repeating: 0, count: width * f.h)
    let origin = ColorMath.upsampleOrigin(shift: siting.shiftY)
    for c in 0..<width {
        let col = (0..<f.ch).map { rows[$0 * width + c] }
        let up = resample1D(col, origin: origin, scale: 0.5, dstLen: f.h)
        for r in 0..<f.h { out[r * width + c] = up[r] }
    }
    return out
}

func referenceChain(_ f: TestFrame, geometry g: ChainGeometry,
                    source: ColorMath.Matrix, destination: ColorMath.Matrix,
                    sourceSiting: ColorMath.Siting = .left,
                    destinationSiting: ColorMath.Siting = .left,
                    light: ColorMath.ResampleLight = .signal) -> TestFrame {
    let q = ColorMath.Quant(bits: f.bits)
    // Linear light of a non-linear signal value (independent Double formulas, see HDRFixtures).
    func toLinear(_ v: Double) -> Double {
        let e = min(max(v, 0), 1.1)
        switch light {
        case .signal: return v
        case .pq: return pqEOTF(e) / 10000
        case .hlg: return hlgInverseOETF(e)
        }
    }
    func fromLinear(_ x: Double) -> Double {
        let l = max(x, 0)
        switch light {
        case .signal: return x
        case .pq: return pqInverseEOTF(l * 10000)
        case .hlg: return hlgOETF(l)
        }
    }
    let cbFull = upsampleChroma(f, f.cb, siting: sourceSiting)
    let crFull = upsampleChroma(f, f.cr, siting: sourceSiting)

    // Crop window → R'G'B'.
    var rgb = [[Double]](repeating: [Double](repeating: 0, count: g.cropW * g.cropH), count: 3)
    for y in 0..<g.cropH {
        for x in 0..<g.cropW {
            let X = x + g.cropL, Y = y + g.cropT
            let yn = (f.y[Y * f.w + X] - q.yOffset) / q.yRange
            let cbn = (cbFull[Y * f.w + X] - q.cOffset) / q.cRange
            let crn = (crFull[Y * f.w + X] - q.cOffset) / q.cRange
            let c = ColorMath.yCbCrToRGB(yn, cbn, crn, source)
            rgb[0][y * g.cropW + x] = toLinear(c.r); rgb[1][y * g.cropW + x] = toLinear(c.g); rgb[2][y * g.cropW + x] = toLinear(c.b)
        }
    }
    // Horizontal then vertical resample into the content rectangle.
    var content = [[Double]](repeating: [Double](repeating: 0, count: g.contentW * g.contentH), count: 3)
    for ch in 0..<3 {
        var wide = [Double](repeating: 0, count: g.contentW * g.cropH)
        for y in 0..<g.cropH {
            let row = Array(rgb[ch][(y * g.cropW)..<((y + 1) * g.cropW)])
            let r = resample1D(row, origin: g.winX, scale: g.winW / Double(g.contentW), dstLen: g.contentW, limitToRange: light != .signal)
            for x in 0..<g.contentW { wide[y * g.contentW + x] = r[x] }
        }
        for x in 0..<g.contentW {
            let col = (0..<g.cropH).map { wide[$0 * g.contentW + x] }
            let r = resample1D(col, origin: g.winY, scale: g.winH / Double(g.contentH), dstLen: g.contentH, limitToRange: light != .signal)
            for y in 0..<g.contentH { content[ch][y * g.contentW + x] = r[y] }
        }
    }
    // Output frame: Y per pixel, chroma = box average over the footprint.
    var out = TestFrame(bits: f.bits, subX: f.subX, subY: f.subY, w: g.outW, h: g.outH, y: [], cb: [], cr: [])
    var yccFull = [(y: Double, cb: Double, cr: Double)]()
    for y in 0..<g.outH {
        for x in 0..<g.outW {
            let cx = x - g.offX, cy = y - g.offY
            var px = (0.0, 0.0, 0.0)
            if cx >= 0, cy >= 0, cx < g.contentW, cy < g.contentH {
                let i = cy * g.contentW + cx
                px = (fromLinear(content[0][i]), fromLinear(content[1][i]), fromLinear(content[2][i]))
            }
            let v = ColorMath.rgbToYCbCr(px.0, px.1, px.2, destination)
            yccFull.append(v)
            out.y.append(ColorMath.quantise(q.yOffset + q.yRange * v.y, maxCode: q.maxCode))
        }
    }
    // Chroma at the output siting: ColorMath's downsample taps per subsampled axis, clamped reads.
    let tx = f.subX == 2 ? ColorMath.downsampleTaps(cosited: destinationSiting.cositedX) : (first: 0, weights: [1.0])
    let ty = f.subY == 2 ? ColorMath.downsampleTaps(cosited: destinationSiting.cositedY) : (first: 0, weights: [1.0])
    for cy in 0..<out.ch {
        for cx in 0..<out.cw {
            var sb = 0.0, sr = 0.0
            for (iy, wy) in ty.weights.enumerated() {
                for (ix, wx) in tx.weights.enumerated() {
                    let yy = min(max(cy * f.subY + ty.first + iy, 0), g.outH - 1)
                    let xx = min(max(cx * f.subX + tx.first + ix, 0), g.outW - 1)
                    let v = yccFull[yy * g.outW + xx]
                    sb += wx * wy * v.cb; sr += wx * wy * v.cr
                }
            }
            out.cb.append(ColorMath.quantise(q.cOffset + q.cRange * sb, maxCode: q.maxCode))
            out.cr.append(ColorMath.quantise(q.cOffset + q.cRange * sr, maxCode: q.maxCode))
        }
    }
    return out
}

func maxAbsDiff(_ a: [Double], _ b: [Double]) -> Double {
    precondition(a.count == b.count)
    return zip(a, b).map { abs($0 - $1) }.max() ?? 0
}

func psnr(_ a: TestFrame, _ b: TestFrame) -> Double {
    let peak = Double((1 << a.bits) - 1)
    var se = 0.0, n = 0.0
    for (p, q) in [(a.y, b.y), (a.cb, b.cb), (a.cr, b.cr)] {
        for (x, y) in zip(p, q) { se += (x - y) * (x - y); n += 1 }
    }
    let mse = se / n
    return mse == 0 ? 200 : 10 * log10(peak * peak / mse)
}

/// Runs the real Metal chain on CVPixelBuffers.
func runChain(_ frame: TestFrame, osType: OSType, geometry g: ChainGeometry,
              source: ColorMath.Matrix, destination: ColorMath.Matrix,
              sourceSiting: ColorMath.Siting = .left, destinationSiting: ColorMath.Siting = .left,
              light: ColorMath.ResampleLight = .signal) throws -> TestFrame {
    let chain = try FilterChain(geometry: g, sourceFormat: osType, destinationFormat: osType,
                                sourceMatrix: source, destinationMatrix: destination,
                                sourceSiting: sourceSiting, destinationSiting: destinationSiting, light: light)
    let src = makeBuffer(frame, osType: osType)
    let dst = makeBuffer(solidFrame(osType: osType, w: g.outW, h: g.outH, y: 0, cb: 0, cr: 0), osType: osType)
    try chain.process(source: src, destination: dst)
    return readFrame(dst)
}

// MARK: - Chain golden (Metal on CVPixelBuffers vs CPU reference)

final class FilterChainGoldenTests: XCTestCase {
    private struct Case {
        var name: String
        var w = 64, h = 36
        var crop: Crop?
        var size: OutputSize?
        var fit: FitMode = .fit
        var src = ColorMath.bt709
        var dst = ColorMath.bt709
    }

    private let cases: [Case] = [
        Case(name: "down 64x36 -> 32x18", size: OutputSize(width: 32, height: 18)),
        Case(name: "up 64x36 -> 96x54", size: OutputSize(width: 96, height: 54)),
        Case(name: "crop 8/8/4/4", crop: Crop(left: 8, right: 8, top: 4, bottom: 4)),
        Case(name: "fit 80x80", size: OutputSize(width: 80, height: 80), fit: .fit),
        Case(name: "fill 80x80", size: OutputSize(width: 80, height: 80), fit: .fill),
        Case(name: "stretch 80x80", size: OutputSize(width: 80, height: 80), fit: .stretch),
        Case(name: "709 -> 601", src: ColorMath.bt709, dst: ColorMath.bt601),
        Case(name: "601 -> 709", src: ColorMath.bt601, dst: ColorMath.bt709),
        Case(name: "crop + fill + 709->601", crop: Crop(left: 6, right: 10, top: 2, bottom: 4),
             size: OutputSize(width: 50, height: 40), fit: .fill, src: ColorMath.bt709, dst: ColorMath.bt601),
    ]

    func testMetalChainMatchesDoublePrecisionReferenceWithinOneCodeValue() throws {
        var worst = 0.0
        defer { print("GOLDEN worst abs diff over all cases/formats/planes: \(worst) code values") }
        // Siting pairs (source, output): Left and Center on both sides, mixed, and TopLeft (4:2:0 only has a vertical axis).
        let sitings: [(ColorMath.Siting, ColorMath.Siting)] = [(.left, .left), (.center, .center), (.left, .center), (.center, .left), (.topLeft, .left), (.left, .topLeft)]
        for osType in allFormats {
            let l = layoutOf(osType)
            // 4:4:4 has no siting: one pair is enough.
            for (si, (srcSiting, dstSiting)) in (l.subX == 1 ? Array(sitings.prefix(1)) : sitings).enumerated() {
              for (n, c) in cases.enumerated() {
                let chroma = l.subY == 2 ? "420" : (l.subX == 2 ? "422" : "444")
                let g = try ChainGeometry.resolve(sourceWidth: c.w, sourceHeight: c.h, crop: c.crop, size: c.size,
                                                  fit: c.fit, chroma: chroma)
                let input = noiseFrame(osType: osType, w: c.w, h: c.h, seed: UInt64(n + 1) * 7919 + UInt64(si))
                let got = try runChain(input, osType: osType, geometry: g, source: c.src, destination: c.dst,
                                       sourceSiting: srcSiting, destinationSiting: dstSiting)
                let want = referenceChain(input, geometry: g, source: c.src, destination: c.dst,
                                          sourceSiting: srcSiting, destinationSiting: dstSiting)
                let tag = "\(fourccString(osType)) \(c.name) \(srcSiting.cvName)->\(dstSiting.cvName)"
                XCTAssertEqual(got.w, want.w, tag)
                XCTAssertEqual(got.h, want.h, tag)
                worst = max(worst, maxAbsDiff(got.y, want.y), maxAbsDiff(got.cb, want.cb), maxAbsDiff(got.cr, want.cr))
                XCTAssertLessThanOrEqual(maxAbsDiff(got.y, want.y), 1, "Y \(tag)")
                XCTAssertLessThanOrEqual(maxAbsDiff(got.cb, want.cb), 1, "Cb \(tag)")
                XCTAssertLessThanOrEqual(maxAbsDiff(got.cr, want.cr), 1, "Cr \(tag)")
              }
            }
        }
    }

    // MARK: Chroma siting witness (R4)

    /// Signed centroid (continuous luma coordinate, pixel x covers x…x+1) of the red
    /// deviation of the RECONSTRUCTED RGB, i.e. what a viewer sees after decoding the frame
    /// with chroma at `siting` and the BT.709 matrix, minus the line-free background.
    private func chromaLineCentroid(_ f: TestFrame, siting: ColorMath.Siting, background: Double) -> Double {
        let q = ColorMath.Quant(bits: f.bits)
        let cb = upsampleChroma(f, f.cb, siting: siting), cr = upsampleChroma(f, f.cr, siting: siting)
        let row = f.h / 2
        var sum = 0.0, moment = 0.0
        for x in 0..<f.w {
            let i = row * f.w + x
            let rgb = ColorMath.yCbCrToRGB((f.y[i] - q.yOffset) / q.yRange, (cb[i] - q.cOffset) / q.cRange,
                                           (cr[i] - q.cOffset) / q.cRange, ColorMath.bt709)
            let dev = rgb.r - background
            sum += dev
            moment += dev * (Double(x) + 0.5)
        }
        return moment / sum
    }

    /// One 1-px-wide vertical colour line (a single chroma column) at the even luma column 2k, LEFT-sited:
    /// the chroma line lives at luma coordinate 2k + 0.5. After a 2x upscale left->left the line must
    /// still be at 2 * (2k + 0.5) = 4k + 1 within 0.25 px. The old centred assumption (centre->centre on both
    /// sides, output then viewed as Left) lands 0.5 px off; both numbers are measured and printed.
    func testLeftSitedChromaLineKeepsItsLumaPositionAfter2xUpscale() throws {
        for osType in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange] {
            let l = layoutOf(osType)
            let q = ColorMath.Quant(bits: l.bits)
            let chroma = l.subY == 2 ? "420" : "422"
            let w = 32, h = 16, k = 8              // luma column 2k = 16 (even); chroma column 8 of 16
            var f = solidFrame(osType: osType, w: w, h: h, y: (q.yOffset + 0.4 * q.yRange).rounded(), cb: q.cOffset, cr: q.cOffset)
            let lineCr = (q.cOffset + 0.4 * q.cRange).rounded()
            for r in 0..<f.ch { f.cr[r * f.cw + k] = lineCr }
            let g = try ChainGeometry.resolve(sourceWidth: w, sourceHeight: h, crop: nil,
                                              size: OutputSize(width: 2 * w, height: 2 * h), fit: .stretch, chroma: chroma)
            let background = ColorMath.yCbCrToRGB((f.y[0] - q.yOffset) / q.yRange, 0, 0, ColorMath.bt709).r

            let inputPosition = chromaLineCentroid(f, siting: .left, background: background)
            XCTAssertEqual(inputPosition, Double(2 * k) + 0.5, accuracy: 0.05, "input centroid reads as 2k + 0.5 under Left siting")

            let left = try runChain(f, osType: osType, geometry: g, source: ColorMath.bt709, destination: ColorMath.bt709,
                                    sourceSiting: .left, destinationSiting: .left)
            let centred = try runChain(f, osType: osType, geometry: g, source: ColorMath.bt709, destination: ColorMath.bt709,
                                       sourceSiting: .center, destinationSiting: .center)
            // Both outputs are DECLARED Left, so they are viewed with Left siting.
            let leftCentroid = chromaLineCentroid(left, siting: .left, background: background)
            let centredCentroid = chromaLineCentroid(centred, siting: .left, background: background)
            let want = 2 * inputPosition
            let tag = "\(fourccString(osType))"
            print("SITING \(tag): input \(inputPosition) x2 = \(want); left->left \(leftCentroid) (err \(leftCentroid - want)); old centred assumption \(centredCentroid) (err \(centredCentroid - want))")
            XCTAssertEqual(leftCentroid, want, accuracy: 0.25, "\(tag) left->left keeps the line position")
            XCTAssertGreaterThan(abs(centredCentroid - want), 0.25, "\(tag) the centred assumption must be visibly off")
            XCTAssertEqual(abs(centredCentroid - want), 0.5, accuracy: 0.25, "\(tag) and by about half a pixel")
        }
    }

    func testSitingSupportTable() {
        XCTAssertEqual(ColorMath.Siting(cvName: kCVImageBufferChromaLocation_Left as String), .left)
        XCTAssertEqual(ColorMath.Siting(cvName: kCVImageBufferChromaLocation_Center as String), .center)
        XCTAssertEqual(ColorMath.Siting(cvName: kCVImageBufferChromaLocation_TopLeft as String), .topLeft)
        for other in [kCVImageBufferChromaLocation_Top, kCVImageBufferChromaLocation_Bottom,
                      kCVImageBufferChromaLocation_BottomLeft, kCVImageBufferChromaLocation_DV420] {
            XCTAssertNil(ColorMath.Siting(cvName: other as String), other as String)
        }
        XCTAssertEqual([ColorMath.Siting.left.shiftX, ColorMath.Siting.left.shiftY], [-0.5, 0])
        XCTAssertEqual([ColorMath.Siting.center.shiftX, ColorMath.Siting.center.shiftY], [0, 0])
        XCTAssertEqual([ColorMath.Siting.topLeft.shiftX, ColorMath.Siting.topLeft.shiftY], [-0.5, -0.5])
    }

    // MARK: Pattern witnesses

    func testLetterboxBarsAreExactVideoRangeBlack() throws {
        for osType in allFormats {
            let l = layoutOf(osType)
            let q = ColorMath.Quant(bits: l.bits)
            let chroma = l.subY == 2 ? "420" : (l.subX == 2 ? "422" : "444")
            let g = try ChainGeometry.resolve(sourceWidth: 64, sourceHeight: 36, crop: nil,
                                              size: OutputSize(width: 80, height: 80), fit: .fit, chroma: chroma)
            XCTAssertEqual(g.contentH, 45)
            XCTAssertEqual(g.offY, 17)
            let input = noiseFrame(osType: osType, w: 64, h: 36, seed: 99)
            let out = try runChain(input, osType: osType, geometry: g, source: ColorMath.bt709, destination: ColorMath.bt709)
            let expectY = l.bits == 8 ? 16.0 : 64.0
            XCTAssertEqual(q.yOffset, expectY)
            let barRows = Array(0..<g.offY) + Array((g.offY + g.contentH)..<80)
            for r in barRows {
                for x in 0..<80 { XCTAssertEqual(out.y[r * 80 + x], expectY, "\(fourccString(osType)) Y row \(r)") }
            }
            let mid = q.cOffset
            for r in 0..<out.ch {
                // A chroma row is a pure bar row when its whole footprint is bars.
                let top = r * l.subY, bottom = top + l.subY - 1
                let isBar = bottom < g.offY || top >= g.offY + g.contentH
                guard isBar else { continue }
                for x in 0..<out.cw {
                    XCTAssertEqual(out.cb[r * out.cw + x], mid, "\(fourccString(osType)) Cb row \(r)")
                    XCTAssertEqual(out.cr[r * out.cw + x], mid, "\(fourccString(osType)) Cr row \(r)")
                }
            }
        }
    }

    func testSolidColourSurvivesScaleUnchanged() throws {
        for osType in allFormats {
            let l = layoutOf(osType)
            let q = ColorMath.Quant(bits: l.bits)
            let chroma = l.subY == 2 ? "420" : (l.subX == 2 ? "422" : "444")
            let y = (q.yOffset + 0.5 * q.yRange).rounded()
            let cb = (q.cOffset - 0.2 * q.cRange).rounded()
            let cr = (q.cOffset + 0.3 * q.cRange).rounded()
            for size in [OutputSize(width: 32, height: 18), OutputSize(width: 96, height: 54)] {
                let g = try ChainGeometry.resolve(sourceWidth: 64, sourceHeight: 36, crop: nil, size: size, fit: .stretch, chroma: chroma)
                let out = try runChain(solidFrame(osType: osType, w: 64, h: 36, y: y, cb: cb, cr: cr), osType: osType,
                                       geometry: g, source: ColorMath.bt709, destination: ColorMath.bt709)
                XCTAssertLessThanOrEqual(maxAbsDiff(out.y, [Double](repeating: y, count: out.y.count)), 1, "\(fourccString(osType)) Y")
                XCTAssertLessThanOrEqual(maxAbsDiff(out.cb, [Double](repeating: cb, count: out.cb.count)), 1, "\(fourccString(osType)) Cb")
                XCTAssertLessThanOrEqual(maxAbsDiff(out.cr, [Double](repeating: cr, count: out.cr.count)), 1, "\(fourccString(osType)) Cr")
            }
        }
    }

    /// Anti-aliasing witness: a 1-px checkerboard shrunk 2x must average to flat grey.
    /// The Lanczos taps at scale 2 are symmetric around each output centre while the
    /// pattern alternates sign, so the AC part cancels exactly away from the edges
    /// (edge clamping breaks the symmetry on purpose: the border is excluded).
    func testCheckerboardDownscaledTwiceBecomesFlatGrey() throws {
        for osType in allFormats {
            let l = layoutOf(osType)
            let q = ColorMath.Quant(bits: l.bits)
            let chroma = l.subY == 2 ? "420" : (l.subX == 2 ? "422" : "444")
            let lo = q.yOffset, hi = q.yOffset + q.yRange
            var f = solidFrame(osType: osType, w: 64, h: 36, y: lo, cb: q.cOffset, cr: q.cOffset)
            for y in 0..<36 { for x in 0..<64 { f.y[y * 64 + x] = (x + y) % 2 == 0 ? lo : hi } }
            let g = try ChainGeometry.resolve(sourceWidth: 64, sourceHeight: 36, crop: nil,
                                              size: OutputSize(width: 32, height: 18), fit: .stretch, chroma: chroma)
            let out = try runChain(f, osType: osType, geometry: g, source: ColorMath.bt709, destination: ColorMath.bt709)
            let grey = ((lo + hi) / 2)
            var worst = 0.0
            for y in 3..<15 { for x in 3..<29 { worst = max(worst, abs(out.y[y * 32 + x] - grey)) } }
            XCTAssertLessThanOrEqual(worst, 1, "\(fourccString(osType)) interior of the 2x shrunk checkerboard must be flat grey")
            // Without anti-aliasing (plain point sampling) the result would be lo or hi everywhere.
            XCTAssertLessThan(abs(out.y[10 * 32 + 10] - lo), (hi - lo) * 0.75)
            for v in out.cb { XCTAssertLessThanOrEqual(abs(v - q.cOffset), 1) }
        }
    }

    func testGeometryResolution() throws {
        let fit = try ChainGeometry.resolve(sourceWidth: 1920, sourceHeight: 1080, crop: nil,
                                            size: OutputSize(width: 1080, height: 1080), fit: .fit, chroma: "420")
        XCTAssertEqual([fit.contentW, fit.contentH, fit.offX, fit.offY], [1080, 608, 0, 236])
        let fill = try ChainGeometry.resolve(sourceWidth: 1920, sourceHeight: 1080, crop: nil,
                                             size: OutputSize(width: 1080, height: 1080), fit: .fill, chroma: "420")
        XCTAssertEqual(fill.winW, 1080, accuracy: 1e-9)
        XCTAssertEqual(fill.winX, 420, accuracy: 1e-9)
        let cropped = try ChainGeometry.resolve(sourceWidth: 1920, sourceHeight: 1080,
                                                crop: Crop(left: 240, right: 240, top: 0, bottom: 0),
                                                size: nil, fit: .fit, chroma: "420")
        XCTAssertEqual([cropped.outW, cropped.outH], [1440, 1080])
    }
}

// MARK: - Pipeline-level witnesses

final class FilterChainPipelineTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-e2-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    private func makeSource(_ name: String = "source.mov", frames: Int = 12, audio: AudioKind? = nil,
                            mutate: (inout ClipSpec) -> Void = { _ in }) async throws -> URL {
        var spec = ClipSpec()
        spec.frames = frames
        spec.audio = audio
        spec.tags = tags709
        mutate(&spec)
        let u = url(name)
        try await makeClip(at: u, spec)
        return u
    }

    private func outputDimensions(_ u: URL) async throws -> (Int, Int) {
        let asset = AVURLAsset(url: u)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let fd = try await track.load(.formatDescriptions).first!
        return (Int(fd.videoDimensions.width), Int(fd.videoDimensions.height))
    }

    private func assertGeometryRefusal(_ recipe: Recipe, source: URL, _ message: String,
                                       file: StaticString = #filePath, line: UInt = #line) async {
        let before = listing(dir)
        do {
            _ = try await Pipeline.convert(url: source, recipe: recipe, destination: url("out.mov"))
            XCTFail("\(message): expected refusal", file: file, line: line)
        } catch let PipelineError.invalidGeometry(reason) {
            XCTAssertFalse(reason.isEmpty, file: file, line: line)
        } catch {
            XCTFail("\(message): expected invalidGeometry, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(listing(dir), before, "\(message): directory must be unchanged", file: file, line: line)
    }

    // MARK: Refusals

    func testGeometryRefusalsLeaveTheDirectoryUnchanged() async throws {
        let source = try await makeSource()
        // Odd width / height for 4:2:0 H.264.
        await assertGeometryRefusal(Recipe(container: .mp4, codec: .h264, size: OutputSize(width: 81, height: 80)),
                                    source: source, "odd width for H.264")
        await assertGeometryRefusal(Recipe(container: .mp4, codec: .h264, size: OutputSize(width: 80, height: 81)),
                                    source: source, "odd height for H.264")
        // Odd width for 4:2:2 ProRes.
        await assertGeometryRefusal(Recipe(container: .mov, codec: .proRes422HQ, size: OutputSize(width: 81, height: 80)),
                                    source: source, "odd width for ProRes 422")
        // Crop larger than the source / leaving less than 2x2 / negative.
        await assertGeometryRefusal(Recipe(container: .mov, codec: .h264, crop: Crop(left: 100, right: 100, top: 0, bottom: 0)),
                                    source: source, "crop wider than the source")
        await assertGeometryRefusal(Recipe(container: .mov, codec: .h264, crop: Crop(left: 0, right: 0, top: 47, bottom: 48)),
                                    source: source, "crop leaving 1 row")
        await assertGeometryRefusal(Recipe(container: .mov, codec: .h264, crop: Crop(left: -2, right: 0, top: 0, bottom: 0)),
                                    source: source, "negative crop")
        // Above the maximum.
        await assertGeometryRefusal(Recipe(container: .mov, codec: .h264, size: OutputSize(width: 8194, height: 100)),
                                    source: source, "wider than 8192")
    }

    func testRetaggingKnownPrimariesOrTransferIsRefused() async throws {
        let source = try await makeSource()
        let before = listing(dir)
        for (field, tags) in [
            ("primaries", ColorTags(primaries: AVVideoColorPrimaries_SMPTE_C)),
            ("transfer", ColorTags(transfer: AVVideoTransferFunction_SMPTE_240M_1995)),
        ] {
            do {
                _ = try await Pipeline.convert(
                    url: source,
                    recipe: Recipe(container: .mov, codec: .h264, colorTags: tags, size: OutputSize(width: 80, height: 48)),
                    destination: url("out.mov"))
                XCTFail("retag of \(field) must be refused")
            } catch {
                XCTAssertEqual(error as? PipelineError, .colorConversionUnsupported(field: field))
            }
            XCTAssertEqual(listing(dir), before)
        }
    }

    func testDeclaringAnUntaggedFieldWithAResizeIsAllowed() async throws {
        let source = try await makeSource("hd.mov", frames: 3) {
            $0.tags = (nil, nil, tags709.matrix); $0.width = 1280; $0.height = 720
        }
        let out = url("declared.mov")
        _ = try await Pipeline.convert(
            url: source,
            recipe: Recipe(container: .mov, codec: .h264, colorTags: ColorTags(primaries: tags709.primaries),
                           size: OutputSize(width: 640, height: 360)),
            destination: out)
        let facts = try await readFacts(out)
        XCTAssertEqual(facts.tags.primaries, tags709.primaries)
        let dims = try await outputDimensions(out)
        XCTAssertEqual([dims.0, dims.1], [640, 360])
    }

    // MARK: Equivalence with the bypass path

    func testResizedJobKeepsFrameCountPTSAndAudioOfTheBypassPath() async throws {
        let source = try await makeSource(frames: 15, audio: .pcm) { $0.videoOffset = 0.25 }
        let bypass = url("bypass.mov")
        let resized = url("resized.mov")
        let a = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264), destination: bypass)
        let b = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .h264, size: OutputSize(width: 80, height: 48)),
            destination: resized)
        XCTAssertEqual(a.framesWritten, 15)
        XCTAssertEqual(b.framesWritten, a.framesWritten)
        XCTAssertTrue(a.audioPassedThrough && b.audioPassedThrough)
        let fa = try await readFacts(bypass), fb = try await readFacts(resized)
        XCTAssertEqual(fb.videoPTS, fa.videoPTS, "PTS list identical to the bypass path")
        XCTAssertEqual(fb.contentStart, fa.contentStart, accuracy: 1e-9)
        XCTAssertEqual(fb.audioCodec, fa.audioCodec)
        XCTAssertEqual(fb.audioTrackCount, fa.audioTrackCount)
        XCTAssertEqual(try XCTUnwrap(fb.audioDuration), try XCTUnwrap(fa.audioDuration), accuracy: 1e-6)
        let dims = try await outputDimensions(resized)
        XCTAssertEqual([dims.0, dims.1], [80, 48])
    }

    func testCropOnlyOutputHasTheCroppedSizeAndTags() async throws {
        let source = try await makeSource()
        let out = url("cropped.mov")
        _ = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ, crop: Crop(left: 8, right: 8, top: 4, bottom: 4)),
            destination: out)
        let dims = try await outputDimensions(out)
        XCTAssertEqual([dims.0, dims.1], [144, 88])
        let tags = try await readFacts(out).tags
        XCTAssertEqual(tags.primaries, tags709.primaries)
        XCTAssertEqual(tags.matrix, tags709.matrix)
    }

    func testMatrixConversionTagsTheOutputWithTheNewMatrixInEveryCodec() async throws {
        let source = try await makeSource(frames: 4)
        for codec in [OutputCodec.h264, .hevc, .proRes422HQ, .proRes4444] {
            let out = url("m-\(codec.rawValue).mov")
            _ = try await Pipeline.convert(
                url: source,
                recipe: Recipe(container: .mov, codec: codec, colorTags: ColorTags(matrix: AVVideoYCbCrMatrix_ITU_R_601_4)),
                destination: out)
            let tags = try await readFacts(out).tags
            XCTAssertEqual(tags.matrix, AVVideoYCbCrMatrix_ITU_R_601_4, "\(codec)")
            XCTAssertEqual(tags.primaries, tags709.primaries, "\(codec)")
            XCTAssertEqual(tags.transfer, tags709.transfer, "\(codec)")
        }
    }

    // MARK: Chroma siting (R4)

    private func declaredLocation(_ u: URL) async throws -> String? {
        let track = try await AVURLAsset(url: u).loadTracks(withMediaType: .video).first!
        let fd = try await track.load(.formatDescriptions).first!
        return ChromaLocationFacts(fd).declared
    }

    /// Every chain output carries the chroma-location extension in its format description
    /// (H.264 / HEVC; measured: AVAssetWriter writes no such extension for ProRes at all, for any
    /// attachment, so ProRes files cannot declare it and stay un-asserted here).
    func testChainOutputsDeclareLeftChromaLocation() async throws {
        let source = try await makeSource(frames: 3)
        for codec in [OutputCodec.h264, .hevc] {
            let out = url("loc-\(codec.rawValue).mov")
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: codec, size: OutputSize(width: 80, height: 48)),
                                           destination: out)
            let declared = try await declaredLocation(out)
            XCTAssertEqual(declared, kCVImageBufferChromaLocation_Left as String, "\(codec)")
        }
        // A Center-declared source resampled by the chain is DELIVERED and DECLARED as Left.
        let centred = try await makeSource("centre.mov", frames: 3) { $0.codec = "avc1"; $0.chromaLocation = "Center" }
        let declaredCentre = try await declaredLocation(centred)
        XCTAssertEqual(declaredCentre, "Center", "fixture: the source really declares Center")
        let out = url("from-centre.mov")
        _ = try await Pipeline.convert(url: centred, recipe: Recipe(container: .mov, codec: .h264, size: OutputSize(width: 80, height: 48)),
                                       destination: out)
        let declaredOut = try await declaredLocation(out)
        XCTAssertEqual(declaredOut, kCVImageBufferChromaLocation_Left as String)
    }

    func testProbeReportsDeclaredAndAssumedChromaLocation() async throws {
        let declared = try await makeSource("declared.mov", frames: 3) { $0.codec = "avc1"; $0.chromaLocation = "Center" }
        let report = try await Probe.probe(declared)
        XCTAssertEqual(report.chromaLocation, "Center")
        XCTAssertFalse(report.chromaLocationAssumed)
        // ProRes files carry no chroma-location extension: the Left default is recorded as ASSUMED.
        let prores = try await makeSource("prores.mov", frames: 3)
        let assumed = try await Probe.probe(prores)
        XCTAssertEqual(assumed.chromaLocation, "Left")
        XCTAssertTrue(assumed.chromaLocationAssumed)
    }

    func testUnsupportedDeclaredChromaLocationIsRefusedBeforeAnyFileExists() async throws {
        for location in ["Top", "Bottom", "BottomLeft"] {
            let source = try await makeSource("loc-\(location).mov", frames: 3) { $0.codec = "avc1"; $0.chromaLocation = location }
            let declared = try await declaredLocation(source)
            XCTAssertEqual(declared, location, "fixture: the source really declares \(location)")
            let before = listing(dir)
            do {
                _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264, size: OutputSize(width: 80, height: 48)),
                                               destination: url("out.mov"))
                XCTFail("\(location): expected a refusal")
            } catch {
                XCTAssertEqual(error as? PipelineError, .unsupportedChromaLocation(location))
            }
            XCTAssertEqual(listing(dir), before, "\(location): directory must be unchanged")
            // The bypass path does not resample chroma: the same source converts untouched.
            let bypass = url("bypass-\(location).mov")
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264), destination: bypass)
            XCTAssertTrue(FileManager.default.fileExists(atPath: bypass.path))
        }
    }

    // MARK: End to end vs the reference (lossy codec: PSNR floor)

    /// Writes a ProRes 4444 clip repeating one 10-bit 4:4:4 frame.
    private func writeProRes4444(_ name: String, frame f: TestFrame, frames: Int) async throws -> URL {
        let u = url(name)
        let writer = try AVAssetWriter(outputURL: u, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: "ap4h", AVVideoWidthKey: f.w, AVVideoHeightKey: f.h,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: tags709.primaries,
                                        AVVideoTransferFunctionKey: tags709.transfer,
                                        AVVideoYCbCrMatrixKey: tags709.matrix],
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let osType = kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            let pb = makeBuffer(f, osType: osType)
            var fd: CMFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fd)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                            presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30),
                                            decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            CMSampleBufferCreateForImageBuffer(allocator: nil, imageBuffer: pb, dataReady: true, makeDataReadyCallback: nil,
                                               refcon: nil, formatDescription: fd!, sampleTiming: &timing, sampleBufferOut: &sample)
            XCTAssertTrue(input.append(sample!))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return u
    }

    private func patternFrame(w: Int, h: Int) -> TestFrame {
        var f = solidFrame(osType: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, w: w, h: h, y: 0, cb: 0, cr: 0)
        for y in 0..<h {
            for x in 0..<w {
                let u = Double(x) / Double(w), v = Double(y) / Double(h)
                let wave: Double = 0.5 + 0.5 * sin(6.0 * u + 3.0 * v)
                let tile: Double = Double((x / 8 + y / 8) % 2) * 60.0
                let cbWave: Double = 250.0 * sin(4.0 * u - 2.0 * v)
                let crWave: Double = 250.0 * cos(5.0 * v + u)
                f.y[y * w + x] = (64.0 + 700.0 * wave + tile).rounded()
                f.cb[y * w + x] = (512.0 + cbWave).rounded()
                f.cr[y * w + x] = (512.0 + crWave).rounded()
            }
        }
        return f
    }

    private func firstDecodedFrame(_ u: URL, osType: OSType) async throws -> TestFrame {
        let asset = AVURLAsset(url: u)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: osType])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        let sample = try XCTUnwrap(output.copyNextSampleBuffer())
        return readFrame(try XCTUnwrap(CMSampleBufferGetImageBuffer(sample)))
    }

    private func rms(_ a: TestFrame, _ b: TestFrame) -> Double {
        var se = 0.0, n = 0.0
        for (p, q) in [(a.y, b.y), (a.cb, b.cb), (a.cr, b.cr)] {
            for (x, y) in zip(p, q) { se += (x - y) * (x - y); n += 1 }
        }
        return (se / n).squareRoot()
    }

    /// End to end through Pipeline + ProRes 4444. The golden is the double-precision reference of the
    /// decoded source frame. Error budget (RMS errors add at most linearly, triangle inequality):
    ///   e2e = chain(decoded) -> ProRes -> decode;  want = reference(decoded)
    ///   rms(e2e - want) <= rms(chain - want) + rms(codec(chain) - chain)
    /// Both terms on the right are MEASURED here (chain directly on CVPixelBuffers; codec by
    /// encoding/decoding the chain output through the same ProRes 4444 writer settings), so the
    /// floor is derived, not chosen: it fails only if the Pipeline adds error beyond chain + codec.
    func testEndToEndProRes4444AgainstReference() async throws {
        let osType = kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        let source = try await writeProRes4444("pattern.mov", frame: patternFrame(w: 128, h: 72), frames: 3)
        let decoded = try await firstDecodedFrame(source, osType: osType)

        struct Job { var name: String; var recipe: Recipe; var matrix: (ColorMath.Matrix, ColorMath.Matrix) }
        let jobs: [Job] = [
            Job(name: "fit 96x96 + 709->601",
                recipe: Recipe(container: .mov, codec: .proRes4444, colorTags: ColorTags(matrix: AVVideoYCbCrMatrix_ITU_R_601_4),
                               size: OutputSize(width: 96, height: 96), fit: .fit),
                matrix: (ColorMath.bt709, ColorMath.bt601)),
            Job(name: "crop 8/8/4/4 -> 64x36",
                recipe: Recipe(container: .mov, codec: .proRes4444, crop: Crop(left: 8, right: 8, top: 4, bottom: 4),
                               size: OutputSize(width: 64, height: 36), fit: .stretch),
                matrix: (ColorMath.bt709, ColorMath.bt709)),
            Job(name: "fill 80x80",
                recipe: Recipe(container: .mov, codec: .proRes4444, size: OutputSize(width: 80, height: 80), fit: .fill),
                matrix: (ColorMath.bt709, ColorMath.bt709)),
        ]
        for (i, job) in jobs.enumerated() {
            let out = url("e2e\(i).mov")
            _ = try await Pipeline.convert(url: source, recipe: job.recipe, destination: out)
            let got = try await firstDecodedFrame(out, osType: osType)
            let g = try ChainGeometry.resolve(sourceWidth: 128, sourceHeight: 72, crop: job.recipe.crop, size: job.recipe.size,
                                              fit: job.recipe.fit, chroma: "444")
            let want = referenceChain(decoded, geometry: g, source: job.matrix.0, destination: job.matrix.1)
            let chainOut = try runChain(decoded, osType: osType, geometry: g, source: job.matrix.0, destination: job.matrix.1)
            let reEncoded = try await writeProRes4444("chain\(i).mov", frame: chainOut, frames: 1)
            let codecLoss = rms(try await firstDecodedFrame(reEncoded, osType: osType), chainOut)
            let chainErr = rms(chainOut, want)
            let e2eErr = rms(got, want)
            print("E2E \(job.name): rms e2e \(e2eErr), chain \(chainErr), codec \(codecLoss), PSNR \(psnr(got, want)) dB")
            XCTAssertEqual([got.w, got.h], [want.w, want.h])
            XCTAssertLessThanOrEqual(e2eErr, chainErr + codecLoss + 1e-9, job.name)
        }
    }
}
