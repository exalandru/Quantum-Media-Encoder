import XCTest
import CoreVideo
@testable import QMECore

/// A5 witnesses: the Metal chain handles 10-bit 4:2:0 (x420) and the BT.2020 matrix. Bars and colours are checked
/// against formulas computed in Double with INDEPENDENT constants (the test's own 0.2627 / 0.0593 and 709 values).
final class HDRChainTests: XCTestCase {
    private let x420 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    private let w = 320, h = 180

    private func identityGeometry() throws -> ChainGeometry {
        try ChainGeometry.resolve(sourceWidth: w, sourceHeight: h, crop: nil, size: nil, fit: .fit, chroma: "420")
    }

    /// A frame whose luma/chroma come from `y(x, row)` and `c(cx, cy)` (chroma sample coordinates).
    private func frame(y: (Int, Int) -> Int, c: (Int, Int) -> (Int, Int)) -> TestFrame {
        var f = TestFrame(bits: 10, subX: 2, subY: 2, w: w, h: h, y: [], cb: [], cr: [])
        for row in 0..<h { for x in 0..<w { f.y.append(Double(y(x, row))) } }
        for cy in 0..<f.ch { for cx in 0..<f.cw { let v = c(cx, cy); f.cb.append(Double(v.0)); f.cr.append(Double(v.1)) } }
        return f
    }

    // MARK: neutral bars, identity

    func testNeutralBarsThroughTheChainAtIdentityGeometryReturnTheSameCodes() throws {
        let input = frame(y: { x, row in row < 135 ? hdrGreyBarCodes[min(7, x * 8 / 320)] : 64 + 876 * x / 319 },
                          c: { _, _ in (512, 512) })
        let out = try runChain(input, osType: x420, geometry: try identityGeometry(),
                               source: ColorMath.bt2020, destination: ColorMath.bt2020)
        let worst = max(maxAbsDiff(out.y, input.y), maxAbsDiff(out.cb, input.cb), maxAbsDiff(out.cr, input.cr))
        print("A5 witness neutral bars x420 BT.2020 identity: worst code difference \(worst) (limit 1)")
        XCTAssertLessThanOrEqual(worst, 1)
        // The eight bar centres are exactly the codes the clip fixture writes.
        for i in 0..<8 { XCTAssertEqual(out.y[(h / 4) * w + i * 40 + 20], Double(hdrGreyBarCodes[i]), accuracy: 1) }
    }

    // MARK: saturated BT.2020 colours

    /// Interior pixels (at least 6 luma pixels from a bar edge, where chroma interpolation is not flat).
    private func interior(_ f: TestFrame) -> [(x: Int, row: Int)] {
        var points: [(Int, Int)] = []
        for bar in 0..<8 { for x in [bar * 40 + 8, bar * 40 + 20, bar * 40 + 32] { for row in [10, 90, 170] { points.append((x, row)) } } }
        return points.map { (x: $0.0, row: $0.1) }
    }

    private func colourBarFrame() -> TestFrame {
        let table = hdrColourBarsRGB.map { codes2020(r: $0.r, g: $0.g, b: $0.b) }
        return frame(y: { x, _ in table[min(7, x * 8 / 320)].y },
                     c: { cx, _ in let t = table[min(7, (cx * 2) * 8 / 320)]; return (t.cb, t.cr) })
    }

    func testSaturatedBT2020ColourBarsKeepTheirCodesThroughTheIdentityChain() throws {
        let input = colourBarFrame()
        let out = try runChain(input, osType: x420, geometry: try identityGeometry(),
                               source: ColorMath.bt2020, destination: ColorMath.bt2020)
        var worst = 0.0
        for p in interior(input) {
            let i = p.row * w + p.x, ci = (p.row / 2) * (w / 2) + p.x / 2
            worst = max(worst, abs(out.y[i] - input.y[i]), abs(out.cb[ci] - input.cb[ci]), abs(out.cr[ci] - input.cr[ci]))
        }
        print("A5 witness saturated BT.2020 colour bars, identity: worst code difference \(worst) (limit 1)")
        XCTAssertLessThanOrEqual(worst, 1)
    }

    func testBT2020ColoursDecodedInTheChainMatchTheFormulaInBT709() throws {
        // Chain: BT.2020 YCbCr in, BT.709 YCbCr out. Expected: the colour's own R'G'B' encoded with BT.709 (Kr 0.2126,
        // Kb 0.0722), in 10-bit video range. The input codes are rounded to integers, so 2 codes are allowed.
        let input = colourBarFrame()
        let out = try runChain(input, osType: x420, geometry: try identityGeometry(),
                               source: ColorMath.bt2020, destination: ColorMath.bt709)
        let kr = 0.2126, kb = 0.0722
        var worst = 0.0
        for p in interior(input) {
            let c = hdrColourBarsRGB[min(7, p.x * 8 / 320)]
            let y = kr * c.r + (1 - kr - kb) * c.g + kb * c.b
            let cb = (c.b - y) / (2 * (1 - kb)), cr = (c.r - y) / (2 * (1 - kr))
            let want = (y: (64 + 876 * y).rounded(), cb: (512 + 896 * cb).rounded(), cr: (512 + 896 * cr).rounded())
            let i = p.row * w + p.x, ci = (p.row / 2) * (w / 2) + p.x / 2
            worst = max(worst, abs(out.y[i] - want.y), abs(out.cb[ci] - want.cb), abs(out.cr[ci] - want.cr))
        }
        print("A5 witness BT.2020 -> BT.709 colour bars vs formula: worst code difference \(worst) (limit 2)")
        XCTAssertLessThanOrEqual(worst, 2)
    }

    // MARK: Metal against the Double reference for the new layout and matrix

    func testX420AndBT2020MatchTheDoublePrecisionReferenceWithinOneCode() throws {
        struct Case { var name: String; var crop: Crop?; var size: OutputSize?; var fit: FitMode; var src: ColorMath.Matrix; var dst: ColorMath.Matrix }
        let cases = [
            Case(name: "identity 2020", crop: nil, size: nil, fit: .fit, src: ColorMath.bt2020, dst: ColorMath.bt2020),
            Case(name: "down 2020", crop: nil, size: OutputSize(width: 32, height: 18), fit: .fit, src: ColorMath.bt2020, dst: ColorMath.bt2020),
            Case(name: "up fill 2020", crop: nil, size: OutputSize(width: 80, height: 80), fit: .fill, src: ColorMath.bt2020, dst: ColorMath.bt2020),
            Case(name: "crop 2020", crop: Crop(left: 8, right: 8, top: 4, bottom: 4), size: nil, fit: .fit, src: ColorMath.bt2020, dst: ColorMath.bt2020),
            Case(name: "2020 -> 709", crop: nil, size: nil, fit: .fit, src: ColorMath.bt2020, dst: ColorMath.bt709),
            Case(name: "709 -> 2020 fit", crop: nil, size: OutputSize(width: 90, height: 60), fit: .fit, src: ColorMath.bt709, dst: ColorMath.bt2020),
        ]
        var worst = 0.0
        for (n, c) in cases.enumerated() {
            for (srcSiting, dstSiting) in [(ColorMath.Siting.left, ColorMath.Siting.left), (.center, .topLeft)] {
                let g = try ChainGeometry.resolve(sourceWidth: 64, sourceHeight: 36, crop: c.crop, size: c.size, fit: c.fit, chroma: "420")
                let input = noiseFrame(osType: x420, w: 64, h: 36, seed: UInt64(n + 1) * 104729)
                let got = try runChain(input, osType: x420, geometry: g, source: c.src, destination: c.dst,
                                       sourceSiting: srcSiting, destinationSiting: dstSiting)
                let want = referenceChain(input, geometry: g, source: c.src, destination: c.dst,
                                          sourceSiting: srcSiting, destinationSiting: dstSiting)
                let d = max(maxAbsDiff(got.y, want.y), maxAbsDiff(got.cb, want.cb), maxAbsDiff(got.cr, want.cr))
                worst = max(worst, d)
                XCTAssertLessThanOrEqual(d, 1, "\(c.name) \(srcSiting.cvName)->\(dstSiting.cvName)")
            }
        }
        print("A5 witness x420 + BT.2020 golden vs Double reference: worst code difference \(worst) (limit 1)")
    }

    func testBT2020MatrixConstantsAndTags() {
        XCTAssertEqual(ColorMath.bt2020.kr, 0.2627)
        XCTAssertEqual(ColorMath.bt2020.kb, 0.0593)
        XCTAssertEqual(ColorMath.matrix(tag: "ITU_R_2020"), ColorMath.bt2020)
        XCTAssertEqual(ChainBufferLayout.of(x420), ChainBufferLayout(osType: x420, bits: 10, subX: 2, subY: 2))
    }

    func testAnSDRSourceStillCannotConvertToOrFromBT2020() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qme-bt2020-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("sdr.mov")
        try await makeClip(at: source, ClipSpec(codec: "apch", tags: tags709))
        do {
            _ = try await Pipeline.convert(url: source,
                                           recipe: Recipe(container: .mov, codec: .proRes422HQ,
                                                          colorTags: ColorTags(matrix: "ITU_R_2020")),
                                           destination: dir.appendingPathComponent("out.mov"))
            XCTFail("an SDR 709 source must not be converted to the BT.2020 matrix")
        } catch let e as PipelineError {
            XCTAssertEqual(e, .colorConversionUnsupported(field: "matrix"))
        }
        XCTAssertEqual(listing(dir), ["sdr.mov"])
    }
}
