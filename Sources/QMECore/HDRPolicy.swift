import Foundation
import CoreVideo

/// What may be done with a PQ / HLG source. One pure decision, called by the engine right after the probe, before any
/// file exists. Scope: HDR stays HDR (copy, or re-encode into 10-bit HEVC / ProRes with the same transfer function,
/// primaries and matrix).
enum HDRPolicy {
    /// The recipe's bit depth must be 8 or 10, and only HEVC has one.
    static func validateBitDepth(_ recipe: Recipe) throws {
        guard let depth = recipe.bitDepth, !recipe.copyVideo else { return }
        guard recipe.codec == .hevc, depth == 8 || depth == 10 else {
            throw PipelineError.bitDepthUnsupported(codec: recipe.codec.displayName, bitDepth: depth)
        }
    }

    /// The refusal for converting `report` with `recipe`, or nil when the recipe may run. Sources that are not
    /// PQ / HLG are never refused here.
    static func refusal(report: ProbeReport, recipe: Recipe) -> PipelineError? {
        guard let transfer = report.hdrTransfer else { return nil }
        // Video copy decodes nothing: every tag, the mastering metadata and any Dolby Vision record stay as they are.
        if recipe.copyVideo { return nil }

        // A Dolby Vision stream whose base layer is not HDR10 / HLG compatible would come out with wrong colours.
        if let dv = report.dolbyVision, !hasHDRBaseLayer(dv) {
            return .dolbyVisionBaseLayerUnsupported(profile: dv.profile)
        }
        // 8-bit output cannot hold PQ / HLG.
        let tenBit = recipe.codec.isProRes || (recipe.codec == .hevc && recipe.bitDepth == 10)
        guard tenBit else {
            return .hdrNeedsTenBitOutput(transfer: transfer.label,
                                         codec: recipe.codec == .hevc ? "HEVC 8-bit" : recipe.codec.displayName)
        }
        // The colour tags are not converted: HDR in, the same HDR out.
        if let wanted = recipe.colorTags.transfer, wanted != report.transfer {
            let isHDRTag = wanted == HDRTransfer.pq.tag || wanted == HDRTransfer.hlg.tag
            return isHDRTag ? .colorConversionUnsupported(field: "transfer") : .hdrToSDRUnsupported
        }
        if let wanted = recipe.colorTags.primaries, let have = report.primaries, wanted != have {
            return .colorConversionUnsupported(field: "primaries")
        }
        if let wanted = recipe.colorTags.matrix, let have = report.matrix, wanted != have {
            return .hdrMatrixChangeUnsupported
        }
        // A tag neither the file nor the recipe states must not be guessed (an assumed BT.709 would be wrong here).
        var missing: [String] = []
        if (recipe.colorTags.primaries ?? report.primaries) == nil { missing.append("primaries") }
        if (recipe.colorTags.matrix ?? report.matrix) == nil { missing.append("matrix") }
        if !missing.isEmpty { return .colorTagsIncomplete(missing: missing) }
        // Full-range PQ / HLG is not carried (the encoders here write video range).
        if report.range == "full" || recipe.colorTags.range == "full" {
            return .colorRangeConflict(requested: "full", produced: "video")
        }
        return nil
    }

    /// Dolby Vision streams that carry an HDR10 (id 1) or HLG (id 4) compatible base layer. Profile 5 (id 0, IPT-PQ)
    /// and profile 7 (two layers) do not.
    static func hasHDRBaseLayer(_ dv: DolbyVisionConfig) -> Bool {
        guard dv.profile != 5, dv.profile != 7 else { return false }
        guard let id = dv.blCompatibilityID else { return true }
        return id == 1 || id == 4
    }
}
