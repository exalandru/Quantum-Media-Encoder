import Foundation

/// OSType → fourcc string (a fourcc is big-endian; OSType is a host integer).
/// The single helper used by probe, capability probe and pipeline. Values that
/// are not four printable ASCII bytes are rendered as their decimal number.
func fourccString(_ osType: OSType) -> String {
    let bytes = [UInt8((osType >> 24) & 0xff), UInt8((osType >> 16) & 0xff),
                 UInt8((osType >> 8) & 0xff), UInt8(osType & 0xff)]
    guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return "\(osType)" }
    return String(decoding: bytes, as: UTF8.self)
}
