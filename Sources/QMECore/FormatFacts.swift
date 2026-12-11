import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// Color facts of a video track, read from the format description extensions
/// (the container-level truth), never from a decoded frame.
struct VideoColorFacts: Equatable, Sendable {
    var primaries: String?
    var transfer: String?
    var matrix: String?
    /// Raw `FullRangeVideo` flag; nil when the extension is absent.
    var fullRangeFlag: Bool?

    /// "full" only when the flag says so. An absent flag is the QuickTime
    /// default: video (limited) range.
    var range: String { fullRangeFlag == true ? "full" : "video" }

    init(primaries: String?, transfer: String?, matrix: String?, fullRangeFlag: Bool?) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.fullRangeFlag = fullRangeFlag
    }

    init(_ fd: CMFormatDescription) {
        func string(_ key: CFString) -> String? {
            CMFormatDescriptionGetExtension(fd, extensionKey: key) as? String
        }
        primaries = string(kCMFormatDescriptionExtension_ColorPrimaries)
        transfer = string(kCMFormatDescriptionExtension_TransferFunction)
        matrix = string(kCMFormatDescriptionExtension_YCbCrMatrix)
        fullRangeFlag = (CMFormatDescriptionGetExtension(
            fd, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? NSNumber)?.boolValue
    }

    /// PQ or HLG when the transfer function says so; nil for every other (or absent) transfer.
    var hdrTransfer: HDRTransfer? {
        if transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) { return .pq }
        if transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) { return .hlg }
        return nil
    }

    /// BT.2020 primaries or matrix declared WITHOUT an HDR transfer: wide-gamut SDR, a different thing from HDR.
    var isWideGamutSDR: Bool {
        guard hdrTransfer == nil else { return false }
        return primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as String)
            || matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
    }
}

/// The HDR transfer function of a source (what its transfer tag says).
public enum HDRTransfer: String, Codable, Sendable, Equatable {
    case pq, hlg

    /// "PQ" / "HLG".
    public var label: String { self == .pq ? "PQ" : "HLG" }

    /// The domain the filter chain resamples a source of this transfer function in.
    var light: ColorMath.ResampleLight { self == .pq ? .pq : .hlg }

    /// The CoreVideo / AVFoundation transfer-function tag.
    var tag: String {
        (self == .pq ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_2100_HLG) as String
    }
}

/// The Dolby Vision configuration record (`dvcC` / `dvvC` / `dvwC`) of a sample description.
public struct DolbyVisionConfig: Codable, Equatable, Sendable {
    /// The atom the record came from ("dvcC", "dvvC", "dvwC").
    public var box: String
    public var profile: Int
    public var level: Int
    public var rpuPresent: Bool
    public var elPresent: Bool
    public var blPresent: Bool
    /// `dv_bl_signal_compatibility_id`: 0 none, 1 HDR10, 2 SDR, 4 HLG; nil when the record is too short to hold it.
    public var blCompatibilityID: Int?

    /// Parses the record: [0] major, [1] minor, then 16 bits profile(7) level(6) rpu(1) el(1) bl(1),
    /// then the high 4 bits of the next byte are the base-layer compatibility id. Nil when shorter than 4 bytes.
    static func parse(box: String, data: Data) -> DolbyVisionConfig? {
        guard data.count >= 4 else { return nil }
        let b = data.startIndex
        let word = (Int(data[b + 2]) << 8) | Int(data[b + 3])
        return DolbyVisionConfig(
            box: box, profile: word >> 9, level: (word >> 3) & 0x3f,
            rpuPresent: word & 0x4 != 0, elPresent: word & 0x2 != 0, blPresent: word & 0x1 != 0,
            blCompatibilityID: data.count >= 5 ? Int(data[b + 4] >> 4) : nil)
    }
}

/// HDR metadata a format description carries besides its colour tags: mastering display colour volume
/// (ST 2086, 24 bytes), content light level (CTA-861.3, 4 bytes) and the Dolby Vision record. Raw bytes are
/// kept as they are in the file, so they can be copied and compared exactly.
struct HDRMetadataFacts: Equatable, Sendable {
    var masteringDisplay: Data?
    var contentLight: Data?
    var dolbyVision: DolbyVisionConfig?
    /// The configuration record exactly as stored (a copy must keep it bit for bit).
    var dolbyVisionRecord: Data?

    init(masteringDisplay: Data? = nil, contentLight: Data? = nil, dolbyVision: DolbyVisionConfig? = nil,
         dolbyVisionRecord: Data? = nil) {
        self.masteringDisplay = masteringDisplay
        self.contentLight = contentLight
        self.dolbyVision = dolbyVision
        self.dolbyVisionRecord = dolbyVisionRecord
    }

    init(_ fd: CMFormatDescription) {
        masteringDisplay = CMFormatDescriptionGetExtension(
            fd, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume) as? Data
        contentLight = CMFormatDescriptionGetExtension(
            fd, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo) as? Data
        let atoms = CMFormatDescriptionGetExtension(
            fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        for box in ["dvcC", "dvvC", "dvwC"] {
            if let data = atoms?[box] as? Data, let config = DolbyVisionConfig.parse(box: box, data: data) {
                dolbyVision = config
                dolbyVisionRecord = data
                break
            }
        }
    }
}

/// Chroma location declared by a format description (`ChromaLocationTopField` /
/// `ChromaLocationBottomField`, values `kCVImageBufferChromaLocation_*`).
struct ChromaLocationFacts: Equatable, Sendable {
    var topField: String?
    var bottomField: String?

    init(topField: String?, bottomField: String?) {
        self.topField = topField
        self.bottomField = bottomField
    }

    init(_ fd: CMFormatDescription) {
        func string(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(fd, extensionKey: key) as? String }
        topField = string(kCVImageBufferChromaLocationTopFieldKey)
        bottomField = string(kCVImageBufferChromaLocationBottomFieldKey)
    }

    /// The declared location; nil when nothing is declared. When both fields are
    /// declared and differ, the description is reported as "Top=<a>,Bottom=<b>"
    /// (never a supported siting).
    var declared: String? {
        switch (topField, bottomField) {
        case (nil, nil): return nil
        case (let t?, nil): return t
        case (nil, let b?): return b
        case (let t?, let b?): return t == b ? t : "Top=\(t),Bottom=\(b)"
        }
    }

    /// Declared or the industry default for 4:2:0 / 4:2:2 video (Left). Never Center.
    var resolved: (name: String, assumed: Bool) {
        if let declared { return (declared, false) }
        return (ColorMath.Siting.left.cvName, true)
    }
}

/// What an encoded video stream actually is, read back from its sample
/// description (codec fourcc + codec configuration record).
struct EncodedVideoFacts: Equatable, Sendable {
    var codec: String
    /// "420" / "422" / "444"; nil when the description does not say.
    var chroma: String?
    var bitDepth: Int?

    init(codec: String, chroma: String?, bitDepth: Int?) {
        self.codec = codec
        self.chroma = chroma
        self.bitDepth = bitDepth
    }

    init(_ fd: CMFormatDescription) {
        let codec = fourccString(CMFormatDescriptionGetMediaSubType(fd))
        self.codec = codec
        let atoms = CMFormatDescriptionGetExtension(
            fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        switch codec {
        case "avc1", "avc3":
            // avcC: [0]=1, [1]=AVCProfileIndication. Baseline/Main/Extended/High
            // are 8-bit 4:2:0 by definition; High 10 / 4:2:2 / 4:4:4 are not.
            if let avcC = atoms?["avcC"] as? Data, avcC.count >= 2 {
                switch avcC[avcC.startIndex + 1] {
                case 66, 77, 88, 100: chroma = "420"; bitDepth = 8
                case 110: chroma = "420"; bitDepth = 10
                case 122: chroma = "422"; bitDepth = 10
                case 244: chroma = "444"; bitDepth = nil
                default: chroma = nil; bitDepth = nil
                }
            }
        case "hvc1", "hev1", "dvh1", "dvhe":
            // hvcC: [16] chroma_format_idc (2 low bits), [17] luma depth - 8 (3 low bits).
            if let hvcC = atoms?["hvcC"] as? Data, hvcC.count >= 19 {
                let base = hvcC.startIndex
                switch hvcC[base + 16] & 0x03 {
                case 0: chroma = "400"
                case 1: chroma = "420"
                case 2: chroma = "422"
                default: chroma = "444"
                }
                bitDepth = Int(hvcC[base + 17] & 0x07) + 8
            }
        case "apch", "apcn", "apcs", "apco":
            chroma = "422"
        case "ap4h", "ap4x":
            chroma = "444"
        default:
            break
        }
    }
}

extension CMFormatDescription {
    /// Pixel dimensions of a video format description.
    var videoDimensions: CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(self) }
}
