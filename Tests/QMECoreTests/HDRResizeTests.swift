import XCTest
import CoreVideo
@testable import QMECore

/// A6 witnesses: HDR frames are resized in linear light. Expectations come from the PQ / HLG formulas in Double
/// (HDRFixtures), never from the chain's own constants.
final class HDRResizeTests: XCTestCase {
    private let x420 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    private let w = 64, h = 32

    private func frame(_ lumaAt: (Int, Int) -> Int) -> TestFrame {
        var f = TestFrame(bits: 10, subX: 2, subY: 2, w: w, h: h, y: [], cb: [], cr: [])
        for row in 0..<h { for x in 0..<w { f.y.append(Double(lumaAt(x, row))) } }
        f.cb = [Double](repeating: 512, count: f.cw * f.ch)
        f.cr = f.cb
        return f
    }

    private func halve(_ f: TestFrame, light: ColorMath.ResampleLight) throws -> TestFrame {
        let g = try ChainGeometry.resolve(sourceWidth: w, sourceHeight: h, crop: nil, size: OutputSize(width: w / 2, height: h / 2),
                                          fit: .fit, chroma: "420")
        return try runChain(f, osType: x420, geometry: g, source: ColorMath.bt2020, destination: ColorMath.bt2020, light: light)
    }

    /// 10-bit video-range luma code of a non-linear signal.
    private func code(_ signal: Double) -> Int { Int((64 + 876 * signal + 0.5).rounded(.down)) }
    private func signal(_ code: Int) -> Double { Double(code - 64) / 876 }

    /// Output pixels away from the frame edge (edge clamping breaks the checker's symmetry within 6 source pixels).
    private var interior: [(x: Int, row: Int)] {
        (4..<(w / 2 - 4)).flatMap { x in (4..<(h / 2 - 4)).map { (x: x, row: $0) } }
    }

    // MARK: 1-pixel checker: the result is the mean of LIGHT

    private func checkerWitness(_ light: ColorMath.ResampleLight, bright: Int, label: String) throws {
        let dark = 64
        let input = frame { x, row in (x + row) % 2 == 0 ? bright : dark }
        let out = try halve(input, light: light)
        // Light of the two input codes, averaged, back to a code (independent formulas, in Double).
        func lightOf(_ c: Int) -> Double { light == .pq ? pqEOTF(signal(c)) : hlgInverseOETF(signal(c)) }
        func codeOfLight(_ l: Double) -> Int { code(light == .pq ? pqInverseEOTF(l) : hlgOETF(l)) }
        let expectedLinear = codeOfLight((lightOf(bright) + lightOf(dark)) / 2)
        let expectedOld = (bright + dark) / 2   // what averaging the code values gives
        var worstLinear = 0.0
        var oldDistance = Double.infinity
        let linearOut = out
        for p in interior {
            worstLinear = max(worstLinear, abs(linearOut.y[p.row * (w / 2) + p.x] - Double(expectedLinear)))
        }
        // Negative control: the previous behaviour (resampling code values) on the same input.
        let old = try halve(input, light: .signal)
        var worstOld = 0.0
        for p in interior {
            let v = old.y[p.row * (w / 2) + p.x]
            worstOld = max(worstOld, abs(v - Double(expectedOld)))
            oldDistance = min(oldDistance, abs(v - Double(expectedLinear)))
        }
        print("A6 witness \(label) checker \(bright)/\(dark): linear-light result vs formula \(worstLinear) (limit 1); formula code \(expectedLinear), code-value mean \(expectedOld), old path differs from the formula by at least \(oldDistance)")
        XCTAssertLessThanOrEqual(worstLinear, 1, label)
        XCTAssertLessThanOrEqual(worstOld, 1, "\(label): the negative control really averages code values")
        XCTAssertGreaterThan(oldDistance, 20, "\(label): the old non-linear result must differ clearly from the linear one")
    }

    func testPQCheckerOf0And203NitsDownscalesToTheLinearMean() throws {
        let c203 = code(pqInverseEOTF(203))
        // The brightest code is 203 nits within code rounding (about 0.5 %).
        XCTAssertEqual(pqEOTF(signal(c203)), 203, accuracy: 2)
        try checkerWitness(.pq, bright: c203, label: "PQ")
    }

    func testHLGCheckerOfBlackAndQuarterSceneLightDownscalesToTheLinearMean() throws {
        try checkerWitness(.hlg, bright: code(hlgOETF(0.25)), label: "HLG")
    }

    // MARK: step edge: no ringing

    /// Ringing (codes beyond the two plateaus) of a 0 -> 203 nit PQ step resampled to `outWidth` columns, by the chain
    /// and by plain Lanczos-3 in linear light (Double, taps from ColorMath, no range limit).
    private func stepEdgeRinging(outWidth: Int) throws -> (chain: Double, plain: Double) {
        let bright = code(pqInverseEOTF(203)), dark = 64
        let input = frame { x, _ in x < w / 2 ? dark : bright }
        let g = try ChainGeometry.resolve(sourceWidth: w, sourceHeight: h, crop: nil,
                                          size: OutputSize(width: outWidth, height: h), fit: .stretch, chroma: "420")
        let out = try runChain(input, osType: x420, geometry: g, source: ColorMath.bt2020, destination: ColorMath.bt2020, light: .pq)
        var chain = 0.0
        for v in out.y { chain = max(chain, v - Double(bright), Double(dark) - v) }

        let values = (0..<w).map { $0 < w / 2 ? pqEOTF(signal(dark)) : pqEOTF(signal(bright)) }
        var plain = 0.0
        for i in 0..<outWidth {
            let (first, weights) = ColorMath.taps(index: i, origin: 0, scale: Double(w) / Double(outWidth))
            var acc = 0.0, sum = 0.0
            for (k, wt) in weights.enumerated() { acc += wt * values[min(max(first + k, 0), w - 1)]; sum += wt }
            let c = 64 + 876 * pqInverseEOTF(max(acc / sum, 0))
            plain = max(plain, c - Double(bright), Double(dark) - c)
        }
        return (chain, plain)
    }

    func testAStepEdgeDoesNotRingInLinearLight() throws {
        for (label, outWidth) in [("2:1 down", 32), ("1:2 up", 128), ("3:2 down", 43 + 1)] {
            let r = try stepEdgeRinging(outWidth: outWidth)
            print("A6 witness PQ step edge 0 -> 203 nits, \(label): chain ringing \(r.chain) codes (limit 2); plain Lanczos-3 in linear light would ring \(r.plain) codes")
            XCTAssertLessThanOrEqual(r.chain, 2, label)
            if outWidth == 128 {
                // Why the chain limits each resample to the range of the samples it read: upscaling a step with
                // plain Lanczos-3 in linear light overshoots the 203-nit plateau by several codes.
                XCTAssertGreaterThan(r.plain, 2, "plain linear-light Lanczos-3 rings beyond the limit when upscaling")
            }
        }
    }

    // MARK: Metal against a Double-precision reference

    /// A smooth picture with real contrast (luma 15 %...85 % of the signal, gentle colour): what the float32 chain
    /// must reproduce to within one code against the Double reference.
    private func smoothFrame() -> TestFrame {
        var f = TestFrame(bits: 10, subX: 2, subY: 2, w: 64, h: 36, y: [], cb: [], cr: [])
        for row in 0..<36 { for x in 0..<64 {
            let v = 0.5 + 0.35 * sin(Double(x) / 4.7) * cos(Double(row) / 6.1)
            f.y.append((64 + 876 * v).rounded())
        } }
        for cy in 0..<f.ch { for cx in 0..<f.cw {
            f.cb.append((512 + 50 * sin(Double(cx) / 3.1)).rounded())
            f.cr.append((512 + 50 * cos(Double(cy) / 2.3)).rounded())
        } }
        return f
    }

    private struct GeometryCase { var name: String; var crop: Crop?; var size: OutputSize?; var fit: FitMode }
    private let geometryCases = [
        GeometryCase(name: "down", crop: nil, size: OutputSize(width: 32, height: 18), fit: .fit),
        GeometryCase(name: "up", crop: nil, size: OutputSize(width: 96, height: 54), fit: .fit),
        GeometryCase(name: "fill", crop: nil, size: OutputSize(width: 80, height: 80), fit: .fill),
        GeometryCase(name: "crop", crop: Crop(left: 8, right: 8, top: 4, bottom: 4), size: nil, fit: .fit),
        GeometryCase(name: "letterbox", crop: nil, size: OutputSize(width: 80, height: 80), fit: .fit),
    ]

    private func worstAgainstReference(_ input: (Int) -> TestFrame, label: String, lights: [ColorMath.ResampleLight]) throws -> Double {
        var worst = 0.0
        for light in lights {
            for (n, c) in geometryCases.enumerated() {
                let g = try ChainGeometry.resolve(sourceWidth: 64, sourceHeight: 36, crop: c.crop, size: c.size, fit: c.fit, chroma: "420")
                let frame = input(n)
                let got = try runChain(frame, osType: x420, geometry: g, source: ColorMath.bt2020, destination: ColorMath.bt2020, light: light)
                let want = referenceChain(frame, geometry: g, source: ColorMath.bt2020, destination: ColorMath.bt2020, light: light)
                let d = max(maxAbsDiff(got.y, want.y), maxAbsDiff(got.cb, want.cb), maxAbsDiff(got.cr, want.cr))
                worst = max(worst, d)
                if label == "smooth" { XCTAssertLessThanOrEqual(d, 1, "\(light) \(c.name)") }
            }
        }
        return worst
    }

    func testLinearLightChainMatchesTheDoublePrecisionReferenceWithinOneCodeOnSmoothContent() throws {
        let worst = try worstAgainstReference({ _ in self.smoothFrame() }, label: "smooth", lights: [.pq, .hlg])
        print("A6 witness linear-light chain vs Double reference (smooth picture, PQ and HLG, 5 geometries): worst code difference \(worst) (limit 1)")
    }

    /// Stress: random luma AND random chroma, neighbouring pixels 0.0001 to 10000 nits apart. The float32 sum of
    /// Lanczos lobes loses relative precision in the dark pixels there; the measured worst is printed and bounded.
    func testLinearLightChainOnExtremeNoiseStaysWithinAMeasuredBound() throws {
        let worst = try worstAgainstReference({ n in noiseFrame(osType: self.x420, w: 64, h: 36, seed: UInt64(n + 1) * 15485863) },
                                              label: "noise", lights: [.pq, .hlg])
        print("A6 stress linear-light chain vs Double reference (random noise, PQ and HLG): worst code difference \(worst) (measured bound 6)")
        XCTAssertLessThanOrEqual(worst, 6)
    }

    func testBlackLetterboxBarsStayBlackInLinearLight() throws {
        let g = try ChainGeometry.resolve(sourceWidth: 64, sourceHeight: 36, crop: nil, size: OutputSize(width: 80, height: 80), fit: .fit, chroma: "420")
        let input = noiseFrame(osType: x420, w: 64, h: 36, seed: 99)
        for light in [ColorMath.ResampleLight.pq, .hlg] {
            let out = try runChain(input, osType: x420, geometry: g, source: ColorMath.bt2020, destination: ColorMath.bt2020, light: light)
            XCTAssertEqual(out.y[0], 64, "\(light) top-left bar luma is video-range black")
            XCTAssertEqual(out.cb[0], 512); XCTAssertEqual(out.cr[0], 512)
        }
    }
}
