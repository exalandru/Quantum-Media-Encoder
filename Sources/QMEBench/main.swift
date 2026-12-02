import Foundation
import QMECore

// QMEBench: the internal golden binary for the QME engine.
// Subcommands:
//   qmebench probe <file>
//   qmebench convert <file> --codec prores422hq|proRes4444|proRes4444XQ|h264|hevc \
//       --container mov|mp4 --out <path> [--audio passthrough|none] [--overwrite]
//       [--color-primaries X --color-transfer Y --color-matrix Z --color-range video|full]
//       [--crop l,r,t,b] [--size WxH] [--fit fit|fill|stretch] [--matrix 709|601]
//       [--trim start,duration] [--conform 23.976|24|25|29.97|30|50|59.94|60]
//       [--audio copy|passthrough|none|aac:<kbps>]   (--codec copy = rewrap the compressed video)
//       [--bitrate <Mb/s>] [--keyframe <seconds>]   (H.264 / HEVC only; default: auto bitrate, 2 s)
//       [--events]   (print the engine event log to stderr as it happens)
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

/// `--codec copy` is the video remux: the recipe's codec is then ignored.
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
    print("qmebench 1.0.0 (QME E3)")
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
    let copyVideo = flags["codec"]?.lowercased() == "copy"
    let codec = copyVideo ? OutputCodec.hevc : parseCodec(flags["codec"])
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
    case nil, "passthrough", "copy": audio = .passthrough
    case "none": audio = .none
    case let value? where value.hasPrefix("aac:"):
        guard let kbps = Int(value.dropFirst(4)), kbps > 0 else { fail("--audio aac:<kbps> expects a positive integer") }
        audio = .aac(bitrate: kbps * 1000)
    default: fail("unknown --audio value: \(flags["audio"] ?? "") (copy|none|aac:<kbps>)")
    }
    var trim: Trim?
    if let raw = flags["trim"] {
        let v = raw.split(separator: ",").compactMap { Double($0) }
        guard v.count == 2 else { fail("--trim expects start,duration (seconds)") }
        trim = Trim(startSeconds: v[0], durationSeconds: v[1])
    }
    var conformFPS: Double?
    if let raw = flags["conform"] {
        guard let fps = Double(raw) else { fail("--conform expects a frame rate") }
        conformFPS = fps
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
    var bitrateMbps: Double?
    if let raw = flags["bitrate"] {
        guard let value = Double(raw) else { fail("--bitrate expects Mb/s (e.g. 12.5)") }
        bitrateMbps = value
    }
    var keyframeSeconds: Double?
    if let raw = flags["keyframe"] {
        guard let value = Double(raw) else { fail("--keyframe expects seconds (e.g. 2)") }
        keyframeSeconds = value
    }
    let recipe = Recipe(
        container: container,
        codec: codec,
        audio: audio,
        colorTags: colorTags,
        conformFPS: conformFPS,
        crop: crop,
        size: size,
        fit: fit,
        trim: trim,
        copyVideo: copyVideo,
        bitrateMbps: bitrateMbps,
        keyframeIntervalSeconds: keyframeSeconds
    )
    do {
        var sink: (@Sendable (PipelineEvent) -> Void)?
        if flags["events"] != nil {
            sink = { @Sendable (event: PipelineEvent) in
                let line = "[" + event.stage.rawValue + "] " + event.message + "\n"
                FileHandle.standardError.write(Data(line.utf8))
            }
        }
        let result = try await Pipeline.convert(url: sourceURL, recipe: recipe, destination: destination,
                                                  overwrite: flags["overwrite"] != nil, events: sink)
        let assumed = result.assumedColorFields.isEmpty ? "none"
            : result.assumedColorFields.map { "\($0)=\(result.assumedColorValues[$0] ?? "?")" }.joined(separator: ",")
        print("OK frames=\(result.framesWritten) source=\(String(format: "%.2f", result.sourceDuration))s written=\(String(format: "%.2f", result.writtenDuration))s audio=\(result.audioPassedThrough) out=\(result.outputURL.path) assumed=\(assumed) audioTranscoded=\(result.audioTranscoded) videoCopied=\(result.videoCopied) dup=\(result.conformDuplicated) drop=\(result.conformDropped)")
        if let target = result.bitrateMbps {
            let measured: String = result.measuredBitrateMbps.map { Readable.mbps($0) } ?? "n/a"
            let every = result.keyframeIntervalFrames ?? 0
            let gap = result.maxKeyframeDistanceFrames ?? 0
            print("RATE target=\(Readable.mbps(target)) measured=\(measured) keyframeEvery=\(every)f longestGap=\(gap)f")
        }
        for warning in result.warnings { print("WARNING \(warning)") }
    } catch {
        fail("convert failed: \(error.localizedDescription)", 2)
    }
case "syncwitness":
    // qmebench syncwitness --seconds 1800 --fps 25 [--audio copy|aac:<kbps>] [--dir <scratch dir>]
    // Synthesizes a VFR clip with 10 flash+beep events, conforms it, and measures the events in the output.
    let (_, flags) = parseArgs(Array(args.dropFirst()))
    let seconds = Double(flags["seconds"] ?? "60") ?? 60
    guard let fps = Double(flags["fps"] ?? "30") else { fail("--fps expects a rate") }
    let dir = URL(fileURLWithPath: flags["dir"] ?? NSTemporaryDirectory())
    let sourceURL = dir.appendingPathComponent("syncwitness-source.mov")
    let outURL = dir.appendingPathComponent("syncwitness-out.mov")
    var audio = AudioMode.passthrough
    if let raw = flags["audio"], raw.hasPrefix("aac:"), let k = Int(raw.dropFirst(4)) { audio = .aac(bitrate: k * 1000) }
    do {
        let started = Date()
        let events = try await SyncWitness.synthesize(to: sourceURL, seconds: seconds)
        print("synthesized \(seconds) s in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        let recipe = Recipe(container: .mov, codec: .h264, audio: audio, conformFPS: fps)
        let result = try await Pipeline.convert(url: sourceURL, recipe: recipe, destination: outURL, overwrite: true)
        print("converted frames=\(result.framesWritten) dup=\(result.conformDuplicated) drop=\(result.conformDropped)")
        let m = try await SyncWitness.measure(url: outURL)
        let report = try SyncWitness.compare(events: events, measurement: m)
        let frame = 1 / fps
        print("events=\(report.events) fps=\(fps) maxAVError=\(String(format: "%.5f", report.maxAVError)) s = \(String(format: "%.3f", report.maxAVError / frame)) output frames; maxFlashError=\(String(format: "%.5f", report.maxFlashError)) maxBeepError=\(String(format: "%.5f", report.maxBeepError))")
        try? FileManager.default.removeItem(at: sourceURL)
        try? FileManager.default.removeItem(at: outURL)
    } catch {
        fail("syncwitness failed: \(error)", 2)
    }
default:
    fail("unknown command: \(command)")
}
