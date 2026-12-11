import Foundation
import CoreVideo

/// The ONE source of the E2 filter-chain math: matrix coefficients, video-range
/// quantisation, chroma siting, the Lanczos-3 kernel and its tap enumeration. The Metal source
/// (`metalSource`) is generated from these values and the test reference uses
/// these same functions, so the GPU code and the golden cannot drift apart on
/// a constant.
enum ColorMath {
    // MARK: Matrices

    /// Luma coefficients of a Y'CbCr matrix (ITU-T H.273 "Kr, Kb").
    struct Matrix: Equatable {
        let kr: Double
        let kb: Double
        var kg: Double { 1 - kr - kb }
    }

    static let bt709 = Matrix(kr: 0.2126, kb: 0.0722)
    /// BT.601 / SMPTE 170M (the 525 and 625 matrices share these coefficients).
    static let bt601 = Matrix(kr: 0.299, kb: 0.114)

    /// BT.2020 non-constant luminance (ITU-R BT.2020 Table 4; also used by PQ and HLG HDR).
    static let bt2020 = Matrix(kr: 0.2627, kb: 0.0593)

    /// The matrix for a color-tag string; nil for anything the chain cannot do
    /// (e.g. SMPTE 240M). Never guessed.
    static func matrix(tag: String?) -> Matrix? {
        guard let tag else { return nil }
        if tag == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) { return bt709 }
        if tag == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) { return bt601 }
        if tag == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) { return bt2020 }
        return nil
    }

    /// Normalised R'G'B' (0…1 nominal) → (Y', Cb, Cr) with Y' in 0…1, Cb/Cr in -0.5…0.5.
    static func rgbToYCbCr(_ r: Double, _ g: Double, _ b: Double, _ m: Matrix) -> (y: Double, cb: Double, cr: Double) {
        let y = m.kr * r + m.kg * g + m.kb * b
        return (y, (b - y) / (2 * (1 - m.kb)), (r - y) / (2 * (1 - m.kr)))
    }

    static func yCbCrToRGB(_ y: Double, _ cb: Double, _ cr: Double, _ m: Matrix) -> (r: Double, g: Double, b: Double) {
        let r = y + 2 * (1 - m.kr) * cr
        let b = y + 2 * (1 - m.kb) * cb
        let g = (y - m.kr * r - m.kb * b) / m.kg
        return (r, g, b)
    }

    // MARK: Light domain of the resampling

    /// The values the chain resamples. SDR resamples the non-linear signal as it always did. A PQ or HLG signal is
    /// converted to linear light first and back after: PQ to display light (1.0 = 10 000 cd/m²), HLG to scene light.
    /// Averaging code values would average the encoding curve, not light.
    enum ResampleLight: UInt32, Equatable {
        case signal = 0, pq = 1, hlg = 2
    }

    /// SMPTE ST 2084 constants (m1 = 2610/16384, m2 = 2523/4096 * 128, c1 = 3424/4096, c2 = 2413/4096 * 32,
    /// c3 = 2392/4096 * 32).
    static let pqM1 = 2610.0 / 16384
    static let pqM2 = 2523.0 / 4096 * 128
    static let pqC1 = 3424.0 / 4096
    static let pqC2 = 2413.0 / 4096 * 32
    static let pqC3 = 2392.0 / 4096 * 32
    /// ITU-R BT.2100 HLG constants (a = 0.17883277, b = 1 - 4a, c = 0.5 - a ln(4a)).
    static let hlgA = 0.17883277
    static let hlgB = 1 - 4 * 0.17883277
    static let hlgC = 0.5 - 0.17883277 * log(4 * 0.17883277)

    // MARK: Video-range quantisation

    /// Video (limited) range code values for a bit depth: luma 16…235, chroma
    /// 16…240 centred on 128, scaled by 2^(depth-8).
    struct Quant: Equatable {
        let bits: Int
        var shift: Double { Double(1 << (bits - 8)) }
        var yOffset: Double { 16 * shift }
        var yRange: Double { 219 * shift }
        var cOffset: Double { 128 * shift }
        var cRange: Double { 224 * shift }
        var maxCode: Double { Double((1 << bits) - 1) }
    }

    /// Code values are rounded half up and clamped to the representable range.
    static func quantise(_ value: Double, maxCode: Double) -> Double {
        min(max((value + 0.5).rounded(.down), 0), maxCode)
    }

    // MARK: Lanczos-3

    static let lanczosA = 3.0

    static func lanczos(_ xIn: Double) -> Double {
        let x = abs(xIn)
        if x >= lanczosA { return 0 }
        if x < 1e-7 { return 1 }
        let px = Double.pi * x
        return (sin(px) * sin(px / lanczosA)) / (px * px / lanczosA)
    }

    /// Taps (first index, weights) of destination pixel `index` when resampling
    /// a source window that starts at `origin` (continuous coordinates, pixel j
    /// covers j…j+1) with `scale` = source pixels per destination pixel. The
    /// support widens by max(scale, 1) when shrinking (anti-aliasing). Weights
    /// are NOT normalised and indices are NOT clamped: the caller sums and
    /// divides, and clamps the read position (edge handling: clamp).
    static func taps(index: Int, origin: Double, scale: Double) -> (first: Int, weights: [Double]) {
        let center = origin + (Double(index) + 0.5) * scale
        let filterScale = max(scale, 1)
        let support = lanczosA * filterScale
        let lo = Int((center - support - 0.5).rounded(.up))
        let hi = Int((center + support - 0.5).rounded(.down))
        var weights: [Double] = []
        weights.reserveCapacity(max(hi - lo + 1, 0))
        for j in lo...max(lo, hi) { weights.append(lanczos((Double(j) + 0.5 - center) / filterScale)) }
        return (lo, weights)
    }

    // MARK: Chroma siting

    /// Where a subsampled chroma sample sits inside its luma footprint.
    /// `center`: halfway between the footprint's luma samples (both axes).
    /// `left`: horizontally co-sited with the left luma column, vertically centred
    /// (MPEG-2 / H.264 / HEVC 4:2:0 default, and ProRes 4:2:2).
    /// `topLeft`: co-sited with the top-left luma sample (both axes).
    /// Every other `kCVImageBufferChromaLocation_*` value is unsupported.
    enum Siting: String, Equatable, CaseIterable {
        case left = "Left"
        case center = "Center"
        case topLeft = "TopLeft"

        /// The CoreVideo chroma-location string (`kCVImageBufferChromaLocation_*`).
        var cvName: String { rawValue }

        init?(cvName: String) {
            if cvName == (kCVImageBufferChromaLocation_Left as String) { self = .left }
            else if cvName == (kCVImageBufferChromaLocation_Center as String) { self = .center }
            else if cvName == (kCVImageBufferChromaLocation_TopLeft as String) { self = .topLeft }
            else { return nil }
        }

        /// Chroma sample position minus the centred position, in LUMA pixels, on a
        /// subsampled axis (a 4:4:4 axis has no siting).
        var shiftX: Double { self == .center ? 0 : -0.5 }
        var shiftY: Double { self == .topLeft ? -0.5 : 0 }
        /// A co-sited axis is reconstructed/filtered around a luma sample, a centred one around a pair.
        var cositedX: Bool { shiftX != 0 }
        var cositedY: Bool { shiftY != 0 }
    }

    /// Siting of every produced buffer: Left for 4:2:0 and 4:2:2, none for 4:4:4.
    static let outputSiting = Siting.left

    /// Chroma downsample taps along one 2:1 axis (luma pixels, relative to the first
    /// luma pixel `2i` of chroma sample `i`): centred = box over the pair, co-sited =
    /// [1 2 1]/4 around the co-sited luma sample. Reads are clamped by the caller.
    static func downsampleTaps(cosited: Bool) -> (first: Int, weights: [Double]) {
        cosited ? (-1, [0.25, 0.5, 0.25]) : (0, [0.5, 0.5])
    }

    /// Origin (in chroma-pixel units) of the chroma→luma resample on a 2:1 axis:
    /// chroma sample i sits at luma 2i + 1 + shift, so luma centre X+0.5 maps to
    /// chroma coordinate (X + 0.5 - shift) / 2 = origin + (X + 0.5) * 0.5.
    static func upsampleOrigin(shift: Double) -> Double { -shift / 2 }

    // MARK: Metal source (generated from the values above)

    static var metalSource: String {
        """
        #include <metal_stdlib>
        using namespace metal;

        constant float PI_F = \(Float.pi)f;
        constant float LANCZOS_A = \(Float(lanczosA))f;
        constant int DS_CENTRE_FIRST = \(downsampleTaps(cosited: false).first);
        constant float DS_CENTRE_W[2] = {\(downsampleTaps(cosited: false).weights.map { "\(Float($0))f" }.joined(separator: ", "))};
        constant int DS_COSITED_FIRST = \(downsampleTaps(cosited: true).first);
        constant float DS_COSITED_W[3] = {\(downsampleTaps(cosited: true).weights.map { "\(Float($0))f" }.joined(separator: ", "))};

        constant float PQ_M1 = \(Float(pqM1))f;
        constant float PQ_M2 = \(Float(pqM2))f;
        constant float PQ_C1 = \(Float(pqC1))f;
        constant float PQ_C2 = \(Float(pqC2))f;
        constant float PQ_C3 = \(Float(pqC3))f;
        constant float HLG_A = \(Float(hlgA))f;
        constant float HLG_B = \(Float(hlgB))f;
        constant float HLG_C = \(Float(hlgC))f;
        // Signal values above 1.1 (a code above super-white) are not meaningful and would leave the curve's domain.
        constant float SIGNAL_MAX = 1.1f;

        // Non-linear signal to linear light: PQ (1.0 = 10000 nits), HLG (scene light).
        inline float3 toLinear(float3 v, uint light) {
            v = clamp(v, 0.0f, SIGNAL_MAX);
            if (light == 1u) {
                float3 p = precise::pow(v, float3(1.0f / PQ_M2));
                return precise::pow(max(p - PQ_C1, 0.0f) / (PQ_C2 - PQ_C3 * p), float3(1.0f / PQ_M1));
            }
            float3 low = v * v / 3.0f;
            float3 high = (precise::exp((v - HLG_C) / HLG_A) + HLG_B) / 12.0f;
            return select(high, low, v <= 0.5f);
        }

        // Linear light back to the non-linear signal; negative values (filter lobes) are black.
        inline float3 fromLinear(float3 x, uint light) {
            x = max(x, 0.0f);
            if (light == 1u) {
                float3 y = precise::pow(x, float3(PQ_M1));
                return precise::pow((PQ_C1 + PQ_C2 * y) / (1.0f + PQ_C3 * y), float3(PQ_M2));
            }
            float3 low = precise::sqrt(3.0f * x);
            float3 high = HLG_A * precise::log(12.0f * x - HLG_B) + HLG_C;
            return select(high, low, x <= 1.0f / 12.0f);
        }

        inline float lanczos3(float xIn) {
            float x = fabs(xIn);
            if (x >= LANCZOS_A) { return 0.0f; }
            if (x < 1e-7f) { return 1.0f; }
            float px = PI_F * x;
            return (precise::sin(px) * precise::sin(px / LANCZOS_A)) / (px * px / LANCZOS_A);
        }

        // All fields are 32-bit scalars; the Swift mirrors (FilterChain.swift) have the same order.
        struct DecodeParams {
            uint cropL, cropT, cropW, cropH;
            uint subX, subY, chromaW, chromaH;
            float readMul, readDiv;
            float yOff, yRng, cOff, cRng;
            float kr, kb;
            float shiftX, shiftY;
            uint light;
        };

        struct ResampleParams {
            uint srcLen, dstLen;
            float origin, scale;
            uint clampToRange;
        };

        struct EncodeParams {
            uint outW, outH, contentW, contentH, offX, offY;
            uint subX, subY, chromaW, chromaH;
            float yOff, yRng, cOff, cRng, maxCode;
            float writeMul, writeDiv;
            float kr, kb;
            uint cositedX, cositedY;
            uint light;
        };

        inline float readCode(float u, constant DecodeParams& p) {
            return rint(u * p.readMul) / p.readDiv;
        }

        // Pass 1: crop + chroma upsample (Lanczos-3, chroma at the declared siting)
        // + source-matrix conversion to R'G'B' float.
        kernel void qme_decode(texture2d<float, access::read> yTex [[texture(0)]],
                               texture2d<float, access::read> cTex [[texture(1)]],
                               texture2d<float, access::write> rgbOut [[texture(2)]],
                               constant DecodeParams& p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= p.cropW || gid.y >= p.cropH) { return; }
            int X = int(gid.x + p.cropL);
            int Y = int(gid.y + p.cropT);
            float yCode = readCode(yTex.read(uint2(X, Y)).r, p);
            float y = (yCode - p.yOff) / p.yRng;

            float wx[8]; float wy[8];
            int loX = X, hiX = X, loY = Y, hiY = Y;
            wx[0] = 1.0f; wy[0] = 1.0f;
            if (p.subX == 2) {
                float c = (float(X) + 0.5f - p.shiftX) / 2.0f;
                loX = int(ceil(c - LANCZOS_A - 0.5f)); hiX = int(floor(c + LANCZOS_A - 0.5f));
                for (int j = loX; j <= hiX; ++j) { wx[j - loX] = lanczos3(float(j) + 0.5f - c); }
            }
            if (p.subY == 2) {
                float c = (float(Y) + 0.5f - p.shiftY) / 2.0f;
                loY = int(ceil(c - LANCZOS_A - 0.5f)); hiY = int(floor(c + LANCZOS_A - 0.5f));
                for (int j = loY; j <= hiY; ++j) { wy[j - loY] = lanczos3(float(j) + 0.5f - c); }
            }
            float2 acc = float2(0.0f);
            float wsum = 0.0f;
            for (int jy = loY; jy <= hiY; ++jy) {
                int ry = clamp(jy, 0, int(p.chromaH) - 1);
                for (int jx = loX; jx <= hiX; ++jx) {
                    int rx = clamp(jx, 0, int(p.chromaW) - 1);
                    float w = wx[jx - loX] * wy[jy - loY];
                    float2 raw = cTex.read(uint2(rx, ry)).rg;
                    acc += w * float2(readCode(raw.r, p), readCode(raw.g, p));
                    wsum += w;
                }
            }
            float2 cc = acc / wsum;
            float cb = (cc.x - p.cOff) / p.cRng;
            float cr = (cc.y - p.cOff) / p.cRng;
            float kg = 1.0f - p.kr - p.kb;
            float r = y + 2.0f * (1.0f - p.kr) * cr;
            float b = y + 2.0f * (1.0f - p.kb) * cb;
            float g = (y - p.kr * r - p.kb * b) / kg;
            float3 rgb = float3(r, g, b);
            if (p.light != 0u) { rgb = toLinear(rgb, p.light); }
            rgbOut.write(float4(rgb, 1.0f), gid);
        }

        // Passes 2/3: separable Lanczos-3, support scaled by the shrink factor, edge clamp.
        kernel void qme_resample_h(texture2d<float, access::read> src [[texture(0)]],
                                   texture2d<float, access::write> dst [[texture(1)]],
                                   constant ResampleParams& p [[buffer(0)]],
                                   uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= p.dstLen || gid.y >= src.get_height()) { return; }
            float center = p.origin + (float(gid.x) + 0.5f) * p.scale;
            float fs = max(p.scale, 1.0f);
            float support = LANCZOS_A * fs;
            int lo = int(ceil(center - support - 0.5f));
            int hi = int(floor(center + support - 0.5f));
            float3 acc = float3(0.0f);
            float wsum = 0.0f;
            float3 lowest = float3(INFINITY), highest = float3(-INFINITY);
            for (int j = lo; j <= hi; ++j) {
                float w = lanczos3((float(j) + 0.5f - center) / fs);
                int jj = clamp(j, 0, int(p.srcLen) - 1);
                float3 v = src.read(uint2(jj, gid.y)).rgb;
                acc += w * v;
                wsum += w;
                lowest = min(lowest, v); highest = max(highest, v);
            }
            float3 result = acc / wsum;
            if (p.clampToRange != 0u) { result = clamp(result, lowest, highest); }
            dst.write(float4(result, 1.0f), gid);
        }

        kernel void qme_resample_v(texture2d<float, access::read> src [[texture(0)]],
                                   texture2d<float, access::write> dst [[texture(1)]],
                                   constant ResampleParams& p [[buffer(0)]],
                                   uint2 gid [[thread_position_in_grid]]) {
            if (gid.y >= p.dstLen || gid.x >= src.get_width()) { return; }
            float center = p.origin + (float(gid.y) + 0.5f) * p.scale;
            float fs = max(p.scale, 1.0f);
            float support = LANCZOS_A * fs;
            int lo = int(ceil(center - support - 0.5f));
            int hi = int(floor(center + support - 0.5f));
            float3 acc = float3(0.0f);
            float wsum = 0.0f;
            float3 lowest = float3(INFINITY), highest = float3(-INFINITY);
            for (int j = lo; j <= hi; ++j) {
                float w = lanczos3((float(j) + 0.5f - center) / fs);
                int jj = clamp(j, 0, int(p.srcLen) - 1);
                float3 v = src.read(uint2(gid.x, jj)).rgb;
                acc += w * v;
                wsum += w;
                lowest = min(lowest, v); highest = max(highest, v);
            }
            float3 result = acc / wsum;
            if (p.clampToRange != 0u) { result = clamp(result, lowest, highest); }
            dst.write(float4(result, 1.0f), gid);
        }

        // Output-matrix conversion of one frame position; outside the content
        // rectangle the pixel is R'G'B' = 0 (video-range black after conversion).
        inline float3 ycc(texture2d<float, access::read> content, int x, int y, constant EncodeParams& p) {
            int cx = x - int(p.offX);
            int cy = y - int(p.offY);
            float3 rgb = float3(0.0f);
            if (cx >= 0 && cy >= 0 && cx < int(p.contentW) && cy < int(p.contentH)) {
                rgb = content.read(uint2(cx, cy)).rgb;
                if (p.light != 0u) { rgb = fromLinear(rgb, p.light); }
            }
            float kg = 1.0f - p.kr - p.kb;
            float yy = p.kr * rgb.r + kg * rgb.g + p.kb * rgb.b;
            return float3(yy, (rgb.b - yy) / (2.0f * (1.0f - p.kb)), (rgb.r - yy) / (2.0f * (1.0f - p.kr)));
        }

        kernel void qme_encode_y(texture2d<float, access::read> content [[texture(0)]],
                                 texture2d<float, access::write> yOut [[texture(1)]],
                                 constant EncodeParams& p [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= p.outW || gid.y >= p.outH) { return; }
            float3 v = ycc(content, int(gid.x), int(gid.y), p);
            float code = clamp(floor(p.yOff + p.yRng * v.x + 0.5f), 0.0f, p.maxCode);
            yOut.write(float4(code * p.writeMul / p.writeDiv, 0.0f, 0.0f, 1.0f), gid);
        }

        inline int dsFirst(uint sub, uint cosited) { return sub == 1 ? 0 : (cosited != 0 ? DS_COSITED_FIRST : DS_CENTRE_FIRST); }
        inline int dsCount(uint sub, uint cosited) { return sub == 1 ? 1 : (cosited != 0 ? 3 : 2); }
        inline float dsWeight(uint sub, uint cosited, int i) {
            return sub == 1 ? 1.0f : (cosited != 0 ? DS_COSITED_W[i] : DS_CENTRE_W[i]);
        }

        // Chroma downsampling at the output siting: box average over the pair
        // (centred) or [1 2 1]/4 around the co-sited luma sample; reads clamp to the frame.
        kernel void qme_encode_c(texture2d<float, access::read> content [[texture(0)]],
                                 texture2d<float, access::write> cOut [[texture(1)]],
                                 constant EncodeParams& p [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= p.chromaW || gid.y >= p.chromaH) { return; }
            float2 acc = float2(0.0f);
            int fx = dsFirst(p.subX, p.cositedX), nx = dsCount(p.subX, p.cositedX);
            int fy = dsFirst(p.subY, p.cositedY), ny = dsCount(p.subY, p.cositedY);
            for (int iy = 0; iy < ny; ++iy) {
                int yy = clamp(int(gid.y * p.subY) + fy + iy, 0, int(p.outH) - 1);
                float wy = dsWeight(p.subY, p.cositedY, iy);
                for (int ix = 0; ix < nx; ++ix) {
                    int xx = clamp(int(gid.x * p.subX) + fx + ix, 0, int(p.outW) - 1);
                    float3 v = ycc(content, xx, yy, p);
                    acc += wy * dsWeight(p.subX, p.cositedX, ix) * v.yz;
                }
            }
            float cb = clamp(floor(p.cOff + p.cRng * acc.x + 0.5f), 0.0f, p.maxCode);
            float cr = clamp(floor(p.cOff + p.cRng * acc.y + 0.5f), 0.0f, p.maxCode);
            cOut.write(float4(cb * p.writeMul / p.writeDiv, cr * p.writeMul / p.writeDiv, 0.0f, 1.0f), gid);
        }
        """
    }
}
