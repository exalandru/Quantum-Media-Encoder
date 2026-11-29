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

    var isHDR: Bool {
        transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            || transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
            || primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as String)
            || matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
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
        case "hvc1", "hev1":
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
