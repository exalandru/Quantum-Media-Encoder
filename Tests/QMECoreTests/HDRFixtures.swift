import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox
@testable import QMECore

// Generated HDR clips (AVAssetWriter only: no external file, no external tool) with KNOWN code values, plus the
// analytic transfer-function formulas the witnesses compare against. Everything here is computed in Double from
// the published formulas (SMPTE ST 2084, ITU-R BT.2100), never from the engine's own constants.

// MARK: - Known content

enum HDRCarrier { case hevcMain10, proRes422HQ, proRes4444 }
enum HDRPattern { case greyBars, colourBars }

/// 10-bit video-range luma codes of the eight neutral bars (chroma 512): 64 + 876 * (0, 0.15, 0.31, 0.44, 0.52, 0.60, 0.75, 1)
/// rounded; the same values the platform probe used.
let hdrGreyBarCodes: [Int] = [64, 195, 337, 448, 520, 593, 721, 940]

/// Non-linear R'G'B' of the eight saturated colour bars: white, yellow, cyan, green, magenta, red, blue, black.
let hdrColourBarsRGB: [(r: Double, g: Double, b: Double)] = [
    (0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0),
    (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75), (0, 0, 0),
]

/// Independent BT.2020 NCL constants (ITU-R BT.2020 Table 4): Kr = 0.2627, Kb = 0.0593.
let kr2020 = 0.2627
let kb2020 = 0.0593

/// R'G'B' (0...1) to 10-bit video-range (Y, Cb, Cr) codes with the BT.2020 matrix, rounded half up.
func codes2020(r: Double, g: Double, b: Double) -> (y: Int, cb: Int, cr: Int) {
    let y = kr2020 * r + (1 - kr2020 - kb2020) * g + kb2020 * b
    let cb = (b - y) / (2 * (1 - kb2020)), cr = (r - y) / (2 * (1 - kr2020))
    func q(_ v: Double) -> Int { Int((v + 0.5).rounded(.down)) }
    return (q(64 + 876 * y), q(512 + 896 * cb), q(512 + 896 * cr))
}

/// What a generated clip contains, so a test can compare a read-back with what was written.
struct HDRClipTruth {
    var mastering: Data?
    var contentLight: Data?
    var width: Int
    var height: Int
    var pattern: HDRPattern
}

/// ST 2086 mastering display: G, B, R primaries and white point in 0.00002 units, max / min luminance in 0.0001 cd/m².
let hdrMasteringBytes: Data = {
    func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 255), UInt8(v & 255)] }
    func be32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
    return Data(be16(13250) + be16(34500) + be16(7500) + be16(3000) + be16(34000) + be16(16000)
                + be16(15635) + be16(16450) + be32(10_000_000) + be32(50))
}()
/// CTA-861.3: MaxCLL 1000, MaxFALL 400.
let hdrContentLightBytes = Data([0x03, 0xE8, 0x01, 0x90])

struct HDRClipSpec {
    var carrier: HDRCarrier = .proRes422HQ
    var transfer: HDRTransfer = .pq
    var pattern: HDRPattern = .greyBars
    var mastering: Data? = nil
    var contentLight: Data? = nil
    /// HEVC only: leave the encoder's default HDR metadata insertion on. For HLG the writer then adds a Dolby Vision
    /// 8.4 configuration record (measured); otherwise the insertion is switched off.
    var writerInsertsDolbyVision = false
    var frames = 4
    var width = 320
    var height = 180
    var fps: Int32 = 24
}

private func hdrTags(_ t: HDRTransfer) -> (cv: String, av: String) {
    switch t {
    case .pq: return (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String, AVVideoTransferFunction_SMPTE_ST_2084_PQ)
    case .hlg: return (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String, AVVideoTransferFunction_ITU_R_2100_HLG)
    }
}

/// Fills a 10-bit bi-planar buffer: `y(x, row)` luma code per pixel, `c(cx, cy)` chroma codes per chroma sample.
private func fill(_ pb: CVPixelBuffer, subX: Int, subY: Int, y: (Int, Int) -> Int, c: (Int, Int) -> (Int, Int)) {
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
    let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
    for row in 0..<h { for x in 0..<w { yp[row * ys + x] = UInt16(y(x, row) << 6) } }
    let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt16.self)
    let cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
    for row in 0..<(h / subY) {
        for x in 0..<(w / subX) {
            let v = c(x * subX, row * subY)
            cp[row * cs + 2 * x] = UInt16(v.0 << 6)
            cp[row * cs + 2 * x + 1] = UInt16(v.1 << 6)
        }
    }
}

/// Writes a clip of `spec.frames` identical frames. Neutral pattern: top three quarters = eight bars, last quarter =
/// a horizontal luma ramp 64...940. Colour pattern: eight saturated BT.2020 bars over the whole frame.
@discardableResult
func makeHDRClip(at url: URL, _ spec: HDRClipSpec = HDRClipSpec()) async throws -> HDRClipTruth {
    try? FileManager.default.removeItem(at: url)
    let W = spec.width, H = spec.height
    let four4 = spec.carrier == .proRes4444
    let format: OSType = four4 ? kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    let tags = hdrTags(spec.transfer)
    var settings: [String: Any] = [
        AVVideoCodecKey: spec.carrier == .hevcMain10 ? "hvc1" : (spec.carrier == .proRes422HQ ? "apch" : "ap4h"),
        AVVideoWidthKey: W, AVVideoHeightKey: H,
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: tags.av,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
        ],
    ]
    var comp: [String: Any] = [:]
    if spec.carrier == .hevcMain10 {
        comp[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        if !spec.writerInsertsDolbyVision {
            comp[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_None as String
        }
    }
    if let m = spec.mastering { comp[kVTCompressionPropertyKey_MasteringDisplayColorVolume as String] = m }
    if let c = spec.contentLight { comp[kVTCompressionPropertyKey_ContentLightLevelInfo as String] = c }
    if !comp.isEmpty { settings[AVVideoCompressionPropertiesKey] = comp }

    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: format, kCVPixelBufferWidthKey as String: W,
        kCVPixelBufferHeightKey as String: H])
    guard writer.canAdd(input) else { throw FixtureError(message: "cannot add HDR fixture input") }
    writer.add(input)
    guard writer.startWriting() else { throw FixtureError(message: "start: \(String(describing: writer.error))") }
    writer.startSession(atSourceTime: .zero)
    for i in 0..<spec.frames {
        var waited = 0
        while !input.isReadyForMoreMediaData && waited < 5000 { try await Task.sleep(nanoseconds: 1_000_000); waited += 1 }
        var out: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, W, H, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out) == kCVReturnSuccess,
              let pb = out else { throw FixtureError(message: "HDR fixture pixel buffer") }
        let bar = { (x: Int) in min(7, x * 8 / W) }
        switch spec.pattern {
        case .greyBars:
            fill(pb, subX: four4 ? 1 : 2, subY: four4 ? 1 : 2,
                 y: { x, row in row < H * 3 / 4 ? hdrGreyBarCodes[bar(x)] : 64 + (940 - 64) * x / (W - 1) },
                 c: { _, _ in (512, 512) })
        case .colourBars:
            let table = hdrColourBarsRGB.map { codes2020(r: $0.r, g: $0.g, b: $0.b) }
            fill(pb, subX: four4 ? 1 : 2, subY: four4 ? 1 : 2,
                 y: { x, _ in table[bar(x)].y }, c: { x, _ in (table[bar(x)].cb, table[bar(x)].cr) })
        }
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, tags.cv as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        guard adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i), timescale: spec.fps)) else {
            throw FixtureError(message: "HDR fixture append \(i): \(String(describing: writer.error))")
        }
    }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else { throw FixtureError(message: "HDR fixture finish: \(String(describing: writer.error))") }
    return HDRClipTruth(mastering: spec.mastering, contentLight: spec.contentLight, width: W, height: H, pattern: spec.pattern)
}

// MARK: - Reading back

/// One decoded 10-bit frame as integer codes (full-resolution luma, chroma at its own resolution).
struct HDRFrameCodes {
    var width: Int, height: Int, chromaWidth: Int, chromaHeight: Int
    var y: [Int], cb: [Int], cr: [Int]
    func luma(_ x: Int, _ row: Int) -> Int { y[row * width + x] }
    func chroma(_ x: Int, _ row: Int) -> (cb: Int, cr: Int) {
        let i = (row * chromaHeight / height) * chromaWidth + x * chromaWidth / width
        return (cb[i], cr[i])
    }
}

/// Decodes frame `index` of the first video track into `format` (a 10-bit bi-planar video-range format), no colour
/// conversion requested: the reader passes the code values through (measured).
func readHDRFrame(_ url: URL, format: OSType, index: Int = 0) async throws -> HDRFrameCodes {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw FixtureError(message: "no track") }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
    reader.add(output)
    guard reader.startReading() else { throw FixtureError(message: "reader: \(String(describing: reader.error))") }
    var n = 0
    while let sample = output.copyNextSampleBuffer() {
        guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
        if n < index { n += 1; continue }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let cw = CVPixelBufferGetWidthOfPlane(pb, 1), ch = CVPixelBufferGetHeightOfPlane(pb, 1)
        var f = HDRFrameCodes(width: w, height: h, chromaWidth: cw, chromaHeight: ch, y: [], cb: [], cr: [])
        let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
        for row in 0..<h { for x in 0..<w { f.y.append(Int(yp[row * ys + x] >> 6)) } }
        let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt16.self)
        let cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
        for row in 0..<ch { for x in 0..<cw { f.cb.append(Int(cp[row * cs + 2 * x] >> 6)); f.cr.append(Int(cp[row * cs + 2 * x + 1] >> 6)) } }
        reader.cancelReading()
        return f
    }
    throw FixtureError(message: "no frame \(index)")
}

/// The first format description of a file (all extensions visible), for byte-level comparisons.
func videoFormatDescription(_ url: URL) async throws -> CMFormatDescription {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first,
          let fd = try await track.load(.formatDescriptions).first else { throw FixtureError(message: "no format description") }
    return fd
}

// MARK: - Analytic transfer functions (Double)

/// SMPTE ST 2084 (PQ): non-linear signal 0...1 to display luminance in cd/m² (nits), 0...10000.
func pqEOTF(_ e: Double) -> Double {
    let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
    let p = pow(max(e, 0), 1 / m2)
    return 10000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
}

/// Inverse of `pqEOTF`: luminance in nits to non-linear signal 0...1.
func pqInverseEOTF(_ nits: Double) -> Double {
    let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
    let y = pow(max(nits, 0) / 10000, m1)
    return pow((c1 + c2 * y) / (1 + c3 * y), m2)
}

/// ITU-R BT.2100 HLG OETF: scene light 0...1 to non-linear signal 0...1.
func hlgOETF(_ e: Double) -> Double {
    let a = 0.17883277, b = 1 - 4 * a, c = 0.5 - a * log(4 * a)
    return e <= 1.0 / 12 ? sqrt(3 * max(e, 0)) : a * log(12 * e - b) + c
}

/// Inverse of `hlgOETF`: non-linear signal to scene light.
func hlgInverseOETF(_ v: Double) -> Double {
    let a = 0.17883277, b = 1 - 4 * a, c = 0.5 - a * log(4 * a)
    return v <= 0.5 ? v * v / 3 : (exp((v - c) / a) + b) / 12
}

/// Collects the engine's events of one conversion.
final class HDREventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [PipelineEvent] = []
    var sink: @Sendable (PipelineEvent) -> Void { { [self] e in lock.withLock { items.append(e) } } }
    var events: [PipelineEvent] { lock.withLock { items } }
    var messages: [String] { events.map(\.message) }
}
