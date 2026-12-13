import Foundation

/// v1 does not carry source transparency. ProRes 4444 / 4444 XQ can hold alpha, but the encode path reads frames in a pixel
/// format without an alpha plane and the writer is given no alpha mode, so the output is opaque. This is the one place that
/// decides when that has to be said; the engine (Diagnostics warning) and the job card both call it.
public enum AlphaPolicy {
    /// The sentence shown on the job card and written to Diagnostics.
    public static let transparencyNotKept = "Transparency is not kept: the output is opaque."

    /// True when a source with an alpha channel would be written as ProRes 4444 or 4444 XQ without it.
    /// Copy video keeps the stream as it is, so it never drops anything.
    public static func warnsTransparencyLost(sourceHasAlpha: Bool, codec: OutputCodec, copyVideo: Bool) -> Bool {
        guard sourceHasAlpha, !copyVideo else { return false }
        return codec == .proRes4444 || codec == .proRes4444XQ
    }

    /// The warning for any re-encode of a source with alpha (nil when the source has none or the video is copied).
    /// The two 4444 codecs get the card sentence; the codecs that never had alpha keep the longer engine wording.
    public static func engineWarning(sourceHasAlpha: Bool, codec: OutputCodec, copyVideo: Bool) -> String? {
        guard sourceHasAlpha, !copyVideo else { return nil }
        if warnsTransparencyLost(sourceHasAlpha: sourceHasAlpha, codec: codec, copyVideo: copyVideo) { return transparencyNotKept }
        return "the source has an alpha channel; the \(codec.displayName) output is written without alpha (transparency is dropped)"
    }
}
