import Foundation
import AVFoundation
import VideoToolbox

/// Writer settings of an HDR (or 10-bit) output. One function builds them, for the real conversion and for the
/// pixel-format capability probe, so the probe measures what the engine writes.
enum HDROutput {
    /// Compression properties for `AVVideoCompressionPropertiesKey`.
    /// - HEVC at 10 bit: Main10 profile.
    /// - HDR source: the encoder's own HDR metadata insertion is OFF (measured: with it on, an HLG HEVC file gets a
    ///   Dolby Vision 8.4 record the engine never asked for), and the source's mastering display colour volume and
    ///   content light level are written as they are. Buffer attachments do not reach the file (measured), only these
    ///   properties do. A source without them gets none: nothing is invented.
    static func compressionProperties(codec: OutputCodec, bitDepth: Int?, hdr: Bool,
                                      mastering: Data?, contentLight: Data?) -> [String: Any] {
        var properties: [String: Any] = [:]
        if codec == .hevc, bitDepth == 10 {
            properties[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        }
        guard hdr else { return properties }
        if codec == .hevc {
            properties[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_None as String
        }
        if let mastering { properties[kVTCompressionPropertyKey_MasteringDisplayColorVolume as String] = mastering }
        if let contentLight { properties[kVTCompressionPropertyKey_ContentLightLevelInfo as String] = contentLight }
        return properties
    }
}
