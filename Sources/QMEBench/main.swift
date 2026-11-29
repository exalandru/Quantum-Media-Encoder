import Foundation
import QMECore

// QMEBench: the internal golden binary for the QME engine.
// Subcommands:
//   qmebench probe <file>
//   qmebench convert <file> --codec prores422hq|proRes4444|proRes4444XQ|h264|hevc \
//       --container mov|mp4 --out <path> [--audio passthrough|none] [--overwrite]
//       [--color-primaries X --color-transfer Y --color-matrix Z --color-range video|full]
//       [--crop l,r,t,b] [--size WxH] [--fit fit|fill|stretch] [--matrix 709|601]
//   qmebench version

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("qmebench: \(message)\n".utf8))
    exit(code)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { fail("usage: qmebench <probe|convert|version> …") }

func parseArgs(_ args: [String]) -> (positional: [String], flags: [String: String]) {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var i = 0
    while i < args.count {
        let a = args[i]
        if a.hasPrefix("--") {
            let key = String(a.dropFirst(2))
            if i + 1 < args.count && !args[i + 1].hasPrefix("--") {
                flags[key] = args[i + 1]
                i += 2
            } else {
                flags[key] = "true"
                i += 1
            }
        } else {
            positional.append(a)
            i += 1
        }
    }
    return (positional, flags)
}

func parseCodec(_ raw: String?) -> OutputCodec {
    guard let raw else { fail("--codec required (prores422hq|proRes4444|proRes4444XQ|h264|hevc)") }
    let normalized = raw.lowercased()
    switch normalized {
    case "prores422hq": return .proRes422HQ
    case "prores4444": return .proRes4444
    case "prores4444xq": return .proRes4444XQ
    case "h264": return .h264
    case "hevc": return .hevc
    default: fail("unknown codec: \(raw)")
    }
}

func parseContainer(_ raw: String?) -> OutputContainer {
    guard let raw else { return .mov }
    switch raw.lowercased() {
    case "mov", "qt", "quicktime": return .mov
    case "mp4": return .mp4
    default: fail("unknown container: \(raw)")
    }
}

switch command {
case "version":
    print("qmebench 1.0.0 (QME E1)")
case "probe":
    let (positional, _) = parseArgs(Array(args.dropFirst()))
    guard let file = positional.first else { fail("usage: qmebench probe <file>") }
    let url = URL(fileURLWithPath: file)
    do {
        let report = try await Pipeline.probe(url)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        print(String(data: data, encoding: .utf8) ?? "{}")
        if !report.supported { exit(2) }
    } catch {
        fail("probe failed: \(error)", 2)
    }
case "convert":
    let (positional, flags) = parseArgs(Array(args.dropFirst()))
    guard let file = positional.first else { fail("usage: qmebench convert <file> --codec … --out <path>") }
    let codec = parseCodec(flags["codec"])
    let container = parseContainer(flags["container"])
    guard let outPath = flags["out"] else { fail("--out required") }

    let sourceURL = URL(fileURLWithPath: file)
    let destination = URL(fileURLWithPath: outPath)

    let tags = ColorTags(
        primaries: flags["color-primaries"],
        transfer: flags["color-transfer"],
        matrix: flags["color-matrix"],
        range: flags["color-range"]
    )
    let audio: AudioMode
    switch flags["audio"]?.lowercased() {
    case nil, "passthrough": audio = .passthrough
    case "none": audio = .none
    default: fail("unknown --audio value: \(flags["audio"] ?? "") (passthrough|none)")
    }
    var crop: Crop?
    if let raw = flags["crop"] {
        let v = raw.split(separator: ",").compactMap { Int($0) }
        guard v.count == 4 else { fail("--crop expects l,r,t,b (four integers)") }
        crop = Crop(left: v[0], right: v[1], top: v[2], bottom: v[3])
    }
    var size: OutputSize?
    if let raw = flags["size"] {
        let v = raw.lowercased().split(separator: "x").compactMap { Int($0) }
        guard v.count == 2 else { fail("--size expects WxH") }
        size = OutputSize(width: v[0], height: v[1])
    }
    var fit = FitMode.fit
    if let raw = flags["fit"] {
        guard let mode = FitMode(rawValue: raw.lowercased()) else { fail("--fit expects fit|fill|stretch") }
        fit = mode
    }
    var colorTags = tags
    if let raw = flags["matrix"] {
        guard colorTags.matrix == nil else { fail("use either --matrix or --color-matrix, not both") }
        switch raw {
        case "709": colorTags.matrix = "ITU_R_709_2"
        case "601": colorTags.matrix = "ITU_R_601_4"
        default: fail("--matrix expects 709|601")
        }
    }
    let recipe = Recipe(
        container: container,
        codec: codec,
        audio: audio,
        colorTags: colorTags,
        crop: crop,
        size: size,
        fit: fit
    )
    do {
        let result = try await Pipeline.convert(url: sourceURL, recipe: recipe, destination: destination,
                                                  overwrite: flags["overwrite"] != nil)
        let assumed = result.assumedColorFields.isEmpty ? "none" : result.assumedColorFields.joined(separator: ",")
        print("OK frames=\(result.framesWritten) source=\(String(format: "%.2f", result.sourceDuration))s written=\(String(format: "%.2f", result.writtenDuration))s audio=\(result.audioPassedThrough) out=\(result.outputURL.path) assumed=\(assumed)")
    } catch {
        fail("convert failed: \(error.localizedDescription) [\(error)]", 2)
    }
default:
    fail("unknown command: \(command)")
}
