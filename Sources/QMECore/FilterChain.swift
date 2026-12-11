import Foundation
import CoreVideo
import Metal
import AVFoundation
import CoreMedia

// E2 Metal filter chain: crop · scale · matrix, one command buffer per frame.
//
// Passes (all float32 R'G'B' between passes, no CPU readback):
//   1. decode   — read the reader's YCbCr planes (crop window), upsample chroma to
//                 full resolution with Lanczos-3, convert to R'G'B' with the SOURCE matrix
//   2. resample H — separable Lanczos-3 (support scaled by the shrink factor), edge clamp
//   3. resample V — same, vertical (float intermediate between 2 and 3)
//   4. encode Y   — output-matrix luma, video range; outside the content rectangle
//                   (letterbox) R'G'B' = 0, i.e. exact video-range black
//   5. encode C   — output-matrix chroma, box average over the subsampled footprint
//
// Light domain: for a PQ or HLG source the decode pass converts R'G'B' to linear light and the encode pass converts
// back, so both resamples average light, not code values; their output is limited to the range of the samples they
// read (no overshoot, no negative lobe). Chroma planes are still resampled as Y'CbCr, the usual encoding domain.
//
// Chroma siting (R4): the decode side reads chroma at the SOURCE siting and the encode
// side writes it at the OUTPUT siting (ColorMath.Siting: Left, Center, TopLeft). A
// co-sited axis is upsampled with Lanczos-3 around the luma sample and downsampled with
// [1 2 1]/4; a centred axis with the half-pixel-shifted Lanczos-3 and a pair box average.
// Source Left → output Left therefore keeps a chroma feature at the same luma position.

/// Output frame layout resolved from crop / size / fit.
struct ChainGeometry: Equatable {
    var srcW: Int, srcH: Int
    var cropL: Int, cropT: Int, cropW: Int, cropH: Int
    var outW: Int, outH: Int
    /// Content rectangle inside the output frame (== output unless letterboxed).
    var contentW: Int, contentH: Int, offX: Int, offY: Int
    /// Source window (in cropped-image coordinates) mapped onto the content rectangle.
    var winX: Double, winY: Double, winW: Double, winH: Double

    static let maxEdge = 8192

    var isIdentityGeometry: Bool {
        cropL == 0 && cropT == 0 && cropW == srcW && cropH == srcH && outW == srcW && outH == srcH
    }

    /// Validates and resolves. Throws `PipelineError.invalidGeometry` before anything is created.
    static func resolve(sourceWidth: Int, sourceHeight: Int, crop: Crop?, size: OutputSize?, fit: FitMode,
                        chroma: String) throws -> ChainGeometry {
        let c = crop ?? Crop(left: 0, right: 0, top: 0, bottom: 0)
        guard c.left >= 0, c.right >= 0, c.top >= 0, c.bottom >= 0 else {
            throw PipelineError.invalidGeometry("crop values must be >= 0")
        }
        let cw = sourceWidth - c.left - c.right
        let ch = sourceHeight - c.top - c.bottom
        guard cw >= 2, ch >= 2 else {
            throw PipelineError.invalidGeometry(
                "crop \(c.left),\(c.right),\(c.top),\(c.bottom) leaves \(cw)x\(ch) of \(sourceWidth)x\(sourceHeight); at least 2x2 must remain")
        }
        let outW = size?.width ?? cw
        let outH = size?.height ?? ch
        guard outW >= 2, outH >= 2 else { throw PipelineError.invalidGeometry("output size \(outW)x\(outH) is below 2x2") }
        guard outW <= maxEdge, outH <= maxEdge else {
            throw PipelineError.invalidGeometry("output size \(outW)x\(outH) exceeds \(maxEdge)x\(maxEdge)")
        }
        if chroma != "444", outW % 2 != 0 {
            throw PipelineError.invalidGeometry("output width \(outW) must be even for 4:\(chroma == "420" ? "2:0" : "2:2") output")
        }
        if chroma == "420", outH % 2 != 0 {
            throw PipelineError.invalidGeometry("output height \(outH) must be even for 4:2:0 output")
        }

        var g = ChainGeometry(srcW: sourceWidth, srcH: sourceHeight, cropL: c.left, cropT: c.top, cropW: cw, cropH: ch,
                              outW: outW, outH: outH, contentW: outW, contentH: outH, offX: 0, offY: 0,
                              winX: 0, winY: 0, winW: Double(cw), winH: Double(ch))
        guard size != nil else { return g }
        switch fit {
        case .stretch:
            break
        case .fit:
            let sx = Double(outW) / Double(cw), sy = Double(outH) / Double(ch)
            if sx <= sy {
                g.contentW = outW
                g.contentH = min(outH, max(1, Int((Double(ch) * sx).rounded())))
            } else {
                g.contentH = outH
                g.contentW = min(outW, max(1, Int((Double(cw) * sy).rounded())))
            }
            g.offX = (outW - g.contentW) / 2
            g.offY = (outH - g.contentH) / 2
        case .fill:
            let s = max(Double(outW) / Double(cw), Double(outH) / Double(ch))
            g.winW = Double(outW) / s
            g.winH = Double(outH) / s
            g.winX = (Double(cw) - g.winW) / 2
            g.winY = (Double(ch) - g.winH) / 2
        }
        return g
    }
}

/// Planar layout facts of the supported bi-planar video-range formats.
struct ChainBufferLayout: Equatable {
    let osType: OSType
    let bits: Int
    let subX: Int
    let subY: Int

    var lumaFormat: MTLPixelFormat { bits == 8 ? .r8Unorm : .r16Unorm }
    var chromaFormat: MTLPixelFormat { bits == 8 ? .rg8Unorm : .rg16Unorm }

    static func of(_ osType: OSType) -> ChainBufferLayout? {
        switch osType {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: return .init(osType: osType, bits: 8, subX: 2, subY: 2)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: return .init(osType: osType, bits: 10, subX: 2, subY: 2)
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: return .init(osType: osType, bits: 10, subX: 2, subY: 1)
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange: return .init(osType: osType, bits: 10, subX: 1, subY: 1)
        default: return nil
        }
    }
}

// Mirrors of the Metal structs in ColorMath.metalSource (32-bit scalars, same order).
private struct DecodeParams {
    var cropL: UInt32, cropT: UInt32, cropW: UInt32, cropH: UInt32
    var subX: UInt32, subY: UInt32, chromaW: UInt32, chromaH: UInt32
    var readMul: Float, readDiv: Float
    var yOff: Float, yRng: Float, cOff: Float, cRng: Float
    var kr: Float, kb: Float
    var shiftX: Float, shiftY: Float
    var light: UInt32
}

private struct ResampleParams {
    var srcLen: UInt32, dstLen: UInt32
    var origin: Float, scale: Float
    var clampToRange: UInt32
}

private struct EncodeParams {
    var outW: UInt32, outH: UInt32, contentW: UInt32, contentH: UInt32, offX: UInt32, offY: UInt32
    var subX: UInt32, subY: UInt32, chromaW: UInt32, chromaH: UInt32
    var yOff: Float, yRng: Float, cOff: Float, cRng: Float, maxCode: Float
    var writeMul: Float, writeDiv: Float
    var kr: Float, kb: Float
    var cositedX: UInt32, cositedY: UInt32
    var light: UInt32
}

/// One chain instance per conversion. `process` is synchronous (one command
/// buffer, waited on) and must be called from one queue at a time.
final class FilterChain: @unchecked Sendable {
    let geometry: ChainGeometry
    let sourceLayout: ChainBufferLayout
    let destinationLayout: ChainBufferLayout
    let sourceSiting: ColorMath.Siting
    let destinationSiting: ColorMath.Siting

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let decodePSO: MTLComputePipelineState
    private let resampleHPSO: MTLComputePipelineState
    private let resampleVPSO: MTLComputePipelineState
    private let encodeYPSO: MTLComputePipelineState
    private let encodeCPSO: MTLComputePipelineState
    private let rgbCropped: MTLTexture   // cropW x cropH
    private let rgbWide: MTLTexture      // contentW x cropH
    private let rgbContent: MTLTexture   // contentW x contentH
    private let decode: DecodeParams
    private let resampleH: ResampleParams
    private let resampleV: ResampleParams
    private let encode: EncodeParams

    init(geometry: ChainGeometry, sourceFormat: OSType, destinationFormat: OSType,
         sourceMatrix: ColorMath.Matrix, destinationMatrix: ColorMath.Matrix,
         sourceSiting: ColorMath.Siting = .left,
         destinationSiting: ColorMath.Siting = ColorMath.outputSiting,
         light: ColorMath.ResampleLight = .signal) throws {
        guard let sl = ChainBufferLayout.of(sourceFormat), let dl = ChainBufferLayout.of(destinationFormat) else {
            throw PipelineError.filterChainUnavailable("pixel format \(fourccString(sourceFormat))/\(fourccString(destinationFormat)) is not supported by the Metal chain")
        }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw PipelineError.filterChainUnavailable("no Metal device")
        }
        var cacheOut: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cacheOut) == kCVReturnSuccess,
              let cache = cacheOut else {
            throw PipelineError.filterChainUnavailable("CVMetalTextureCache creation failed")
        }
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: ColorMath.metalSource, options: options)
        } catch {
            throw PipelineError.filterChainUnavailable("Metal shader compilation failed: \(error.localizedDescription)")
        }
        func pso(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw PipelineError.filterChainUnavailable("missing Metal function \(name)")
            }
            do { return try device.makeComputePipelineState(function: fn) } catch {
                throw PipelineError.filterChainUnavailable("pipeline \(name): \(error.localizedDescription)")
            }
        }
        self.geometry = geometry
        self.sourceLayout = sl
        self.destinationLayout = dl
        self.sourceSiting = sourceSiting
        self.destinationSiting = destinationSiting
        self.device = device
        self.queue = queue
        self.cache = cache
        decodePSO = try pso("qme_decode")
        resampleHPSO = try pso("qme_resample_h")
        resampleVPSO = try pso("qme_resample_v")
        encodeYPSO = try pso("qme_encode_y")
        encodeCPSO = try pso("qme_encode_c")

        func intermediate(_ w: Int, _ h: Int) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            guard let t = device.makeTexture(descriptor: d) else {
                throw PipelineError.filterChainUnavailable("cannot allocate \(w)x\(h) intermediate texture")
            }
            return t
        }
        rgbCropped = try intermediate(geometry.cropW, geometry.cropH)
        rgbWide = try intermediate(geometry.contentW, geometry.cropH)
        rgbContent = try intermediate(geometry.contentW, geometry.contentH)

        let sq = ColorMath.Quant(bits: sl.bits)
        let dq = ColorMath.Quant(bits: dl.bits)
        decode = DecodeParams(
            cropL: UInt32(geometry.cropL), cropT: UInt32(geometry.cropT),
            cropW: UInt32(geometry.cropW), cropH: UInt32(geometry.cropH),
            subX: UInt32(sl.subX), subY: UInt32(sl.subY),
            chromaW: UInt32(geometry.srcW / sl.subX), chromaH: UInt32(geometry.srcH / sl.subY),
            readMul: sl.bits == 8 ? 255 : 65535, readDiv: sl.bits == 8 ? 1 : 64,
            yOff: Float(sq.yOffset), yRng: Float(sq.yRange), cOff: Float(sq.cOffset), cRng: Float(sq.cRange),
            kr: Float(sourceMatrix.kr), kb: Float(sourceMatrix.kb),
            shiftX: Float(sourceSiting.shiftX), shiftY: Float(sourceSiting.shiftY), light: light.rawValue)
        resampleH = ResampleParams(srcLen: UInt32(geometry.cropW), dstLen: UInt32(geometry.contentW),
                                   origin: Float(geometry.winX), scale: Float(geometry.winW / Double(geometry.contentW)),
                                   clampToRange: light == .signal ? 0 : 1)
        resampleV = ResampleParams(srcLen: UInt32(geometry.cropH), dstLen: UInt32(geometry.contentH),
                                   origin: Float(geometry.winY), scale: Float(geometry.winH / Double(geometry.contentH)),
                                   clampToRange: light == .signal ? 0 : 1)
        encode = EncodeParams(
            outW: UInt32(geometry.outW), outH: UInt32(geometry.outH),
            contentW: UInt32(geometry.contentW), contentH: UInt32(geometry.contentH),
            offX: UInt32(geometry.offX), offY: UInt32(geometry.offY),
            subX: UInt32(dl.subX), subY: UInt32(dl.subY),
            chromaW: UInt32(geometry.outW / dl.subX), chromaH: UInt32(geometry.outH / dl.subY),
            yOff: Float(dq.yOffset), yRng: Float(dq.yRange), cOff: Float(dq.cOffset), cRng: Float(dq.cRange),
            maxCode: Float(dq.maxCode),
            writeMul: dl.bits == 8 ? 1 : 64, writeDiv: dl.bits == 8 ? 255 : 65535,
            kr: Float(destinationMatrix.kr), kb: Float(destinationMatrix.kb),
            cositedX: destinationSiting.cositedX ? 1 : 0, cositedY: destinationSiting.cositedY ? 1 : 0,
            light: light.rawValue)
    }

    /// Wraps one plane of an IOSurface-backed buffer as a Metal texture (no copy).
    private func texture(_ pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat, write: Bool,
                         keepAlive: inout [CVMetalTexture]) throws -> MTLTexture {
        let usage: MTLTextureUsage = write ? [.shaderRead, .shaderWrite] : .shaderRead
        let attrs: [String: Any] = [kCVMetalTextureUsage as String: usage.rawValue]
        var out: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pb, attrs as CFDictionary, format,
            CVPixelBufferGetWidthOfPlane(pb, plane), CVPixelBufferGetHeightOfPlane(pb, plane), plane, &out)
        guard status == kCVReturnSuccess, let cvTexture = out, let texture = CVMetalTextureGetTexture(cvTexture) else {
            throw PipelineError.filterChainUnavailable(
                "cannot wrap plane \(plane) of an \(fourccString(CVPixelBufferGetPixelFormatType(pb))) buffer as a Metal texture (status \(status)); the buffer is not IOSurface/Metal compatible")
        }
        keepAlive.append(cvTexture)
        return texture
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pso: MTLComputePipelineState, width: Int, height: Int) {
        encoder.setComputePipelineState(pso)
        let tw = min(16, pso.threadExecutionWidth)
        let th = max(1, min(16, pso.maxTotalThreadsPerThreadgroup / tw))
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    func process(source: CVPixelBuffer, destination: CVPixelBuffer) throws {
        let g = geometry
        guard CVPixelBufferGetPixelFormatType(source) == sourceLayout.osType,
              CVPixelBufferGetWidth(source) == g.srcW, CVPixelBufferGetHeight(source) == g.srcH else {
            throw PipelineError.readerFailed("decoded frame \(CVPixelBufferGetWidth(source))x\(CVPixelBufferGetHeight(source)) \(fourccString(CVPixelBufferGetPixelFormatType(source))) does not match the expected \(g.srcW)x\(g.srcH) \(fourccString(sourceLayout.osType))")
        }
        guard CVPixelBufferGetPixelFormatType(destination) == destinationLayout.osType,
              CVPixelBufferGetWidth(destination) == g.outW, CVPixelBufferGetHeight(destination) == g.outH else {
            throw PipelineError.filterChainUnavailable("destination buffer does not match \(g.outW)x\(g.outH) \(fourccString(destinationLayout.osType))")
        }
        var keepAlive: [CVMetalTexture] = []
        let srcY = try texture(source, plane: 0, format: sourceLayout.lumaFormat, write: false, keepAlive: &keepAlive)
        let srcC = try texture(source, plane: 1, format: sourceLayout.chromaFormat, write: false, keepAlive: &keepAlive)
        let dstY = try texture(destination, plane: 0, format: destinationLayout.lumaFormat, write: true, keepAlive: &keepAlive)
        let dstC = try texture(destination, plane: 1, format: destinationLayout.chromaFormat, write: true, keepAlive: &keepAlive)

        guard let commandBuffer = queue.makeCommandBuffer(), let enc = commandBuffer.makeComputeCommandEncoder() else {
            throw PipelineError.filterChainUnavailable("cannot create a Metal command buffer")
        }
        var d = decode, rh = resampleH, rv = resampleV, e = encode

        enc.setTexture(srcY, index: 0); enc.setTexture(srcC, index: 1); enc.setTexture(rgbCropped, index: 2)
        enc.setBytes(&d, length: MemoryLayout<DecodeParams>.stride, index: 0)
        dispatch(enc, decodePSO, width: g.cropW, height: g.cropH)

        enc.setTexture(rgbCropped, index: 0); enc.setTexture(rgbWide, index: 1)
        enc.setBytes(&rh, length: MemoryLayout<ResampleParams>.stride, index: 0)
        dispatch(enc, resampleHPSO, width: g.contentW, height: g.cropH)

        enc.setTexture(rgbWide, index: 0); enc.setTexture(rgbContent, index: 1)
        enc.setBytes(&rv, length: MemoryLayout<ResampleParams>.stride, index: 0)
        dispatch(enc, resampleVPSO, width: g.contentW, height: g.contentH)

        enc.setTexture(rgbContent, index: 0); enc.setTexture(dstY, index: 1)
        enc.setBytes(&e, length: MemoryLayout<EncodeParams>.stride, index: 0)
        dispatch(enc, encodeYPSO, width: g.outW, height: g.outH)

        enc.setTexture(dstC, index: 1)
        dispatch(enc, encodeCPSO, width: g.outW / destinationLayout.subX, height: g.outH / destinationLayout.subY)

        enc.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        withExtendedLifetime(keepAlive) {}
        if commandBuffer.status != .completed {
            throw PipelineError.filterChainUnavailable("Metal command buffer failed: \(commandBuffer.error?.localizedDescription ?? "status \(commandBuffer.status.rawValue)")")
        }
    }
}

/// Product-path glue: decoded sample in → pool buffer from the writer's pixel
/// buffer adaptor → chain → sample out with the SAME timing (PTS, duration, DTS)
/// and the resolved color tags attached. No CPU readback anywhere.
final class ChainStage: @unchecked Sendable {
    private let chain: FilterChain
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let tags: (primaries: String, transfer: String, matrix: String)
    private let chromaLocation: String?
    private var formatDescription: CMVideoFormatDescription?

    init(chain: FilterChain, adaptor: AVAssetWriterInputPixelBufferAdaptor,
         tags: (primaries: String, transfer: String, matrix: String), chromaLocation: String?) {
        self.chain = chain
        self.chromaLocation = chromaLocation
        self.adaptor = adaptor
        self.tags = tags
    }

    func map(_ sample: CMSampleBuffer) throws -> CMSampleBuffer {
        guard let image = CMSampleBufferGetImageBuffer(sample) else {
            throw PipelineError.readerFailed("decoded sample without an image buffer")
        }
        guard let pool = adaptor.pixelBufferPool else {
            throw PipelineError.filterChainUnavailable("the writer provided no pixel buffer pool")
        }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess, let dest = out else {
            throw PipelineError.filterChainUnavailable("pixel buffer pool exhausted")
        }
        try chain.process(source: image, destination: dest)
        CVBufferSetAttachment(dest, kCVImageBufferColorPrimariesKey, tags.primaries as CFString, .shouldPropagate)
        CVBufferSetAttachment(dest, kCVImageBufferTransferFunctionKey, tags.transfer as CFString, .shouldPropagate)
        CVBufferSetAttachment(dest, kCVImageBufferYCbCrMatrixKey, tags.matrix as CFString, .shouldPropagate)
        if let chromaLocation {
            CVBufferSetAttachment(dest, kCVImageBufferChromaLocationTopFieldKey, chromaLocation as CFString, .shouldPropagate)
            CVBufferSetAttachment(dest, kCVImageBufferChromaLocationBottomFieldKey, chromaLocation as CFString, .shouldPropagate)
        }

        if formatDescription == nil {
            var fd: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: dest,
                                                               formatDescriptionOut: &fd) == noErr, let fd else {
                throw PipelineError.filterChainUnavailable("cannot describe the output buffer")
            }
            formatDescription = fd
        }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else {
            throw PipelineError.readerFailed("decoded sample without timing")
        }
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: dest, dataReady: true, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: formatDescription!, sampleTiming: &timing, sampleBufferOut: &result) == noErr,
              let result else {
            throw PipelineError.filterChainUnavailable("cannot wrap the output buffer in a sample")
        }
        return result
    }
}
