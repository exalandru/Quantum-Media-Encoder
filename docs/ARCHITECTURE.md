# Architecture

Depth choice: FULL plan. Derived from the approved decisions: AVFoundation-only
ingest v1, ProRes 422HQ/4444/4444XQ + H.264/HEVC 8-bit SDR outputs in MOV/MP4,
color tags end-to-end (the Metal 3D LUT was deferred 2026-11-28: no LUT code exists, `git grep -iw lut -- Sources` is empty), Compressor-style queue UX, GUI first /
CLI deferred.

## Objective

An app (and a reusable engine framework behind it) that takes N files, applies
a Recipe (decode → Metal filters → encode) and writes a verified output. Running
unattended from watch folders is planned for v2 (ROADMAP E4); no watcher exists in the tree (the toolbar button is
disabled: `Sources/QMEApp/ToolbarView.swift:36`). It is v1-finished when it replaces HandBrake
in the user's real post-production workflow (iPhone/BMD/NLE-sourced media).

## Non-goals (scope, not defects)

No MXF/XAVC ingest (deferred by decision), no MKV/WebM/HLS, no codec
implementations (the engine uses the macOS codecs only), no NLE project ingest, no MAS
sandboxing claim, no byte-identical outputs guaranteed across macOS versions
(VideoToolbox rate control may evolve; frame count, duration and tags are the
guarantees). No color transforms beyond matrix in V1 (decision 2026-11-28):
3D LUTs, log workflows and HDR tone-mapping are deferred to their own phase;
HDR sources (HLG/PQ, incl. default iPhone recording) stay HDR: copied, or
re-encoded to ProRes or 10-bit HEVC (commit `5b7e937`). Unsupported combinations are refused with a typed
message before any file is written.

## Stack and targets

Pure Swift + SwiftUI + AVFoundation + CoreMedia + Metal (VideoToolbox is reached only through
AVAssetWriter / AVAssetReader; no `VTCompressionSession` is created: `git grep VTCompressionSession -- Sources` is
empty). One SwiftPM package, zero external dependencies (`Package.swift` declares none; no audit script or CI job
enforces it: `git ls-files scripts` lists only the DMG and test-runner scripts).

```
Sources/
  QMEApp/       SwiftUI GUI app (product QMEApp; bundle executable QME): views, AppModel (queue runner, quit handling)
  QMEAppModel/  GUI logic without SwiftUI: job/preset stores, queue persistence and launch recovery, validation, folder scan
  QMECore/      engine library  — probe, recipe, pipeline, lanes, pixel-format capability
  QMEBench/     internal golden-test binary (test harness, not the shipped CLI)
Tests/
  QMECoreTests/ engine tests (mostly synthesized fixtures; three ffmpeg-made AAC files in Fixtures/)
  QMEAppTests/  tests of QMEAppModel (stores, validation, import selection, inspector model)
```

The CLI `qme` (approved as a later phase) will be a third facade over
QMECore; nothing may live in the GUI that automation needs. Not yet true: the queue runner (`AppModel.pump` /
`start`, `Sources/QMEApp/AppModel.swift:286-340`), output naming (`OutputNaming`, `Sources/QMEApp/Support.swift:64`)
and the probe scheduler (`Sources/QMEApp/ProbeScheduler.swift`) live in the GUI target.

## Per-job data path

```
AVURLAsset inspection (probe: codec, dims, fps/VFR, color tags, audio layout)
→ Job (source + Recipe; the destination is a plain URL, there is no DestinationProfile type)
→ AVAssetReader
    ├─ video copy (recipe.copyVideo): no reader/writer pair; an AVAssetExportSession with
    │  AVAssetExportPresetPassthrough writes the `.part` (Pipeline.executeRemux, Pipeline.swift:1121)
    ├─ decode lane: reader output in the encoder's pixel format (IOSurface-backed when the chain runs)
    └─ audio lane: compressed samples copied to a passthrough AVAssetWriterInput, or PCM → AAC
→ Metal filter chain, only when crop / size / matrix conversion is asked (otherwise decoded frames go straight
  to the writer, Pipeline.swift:559):  decode planes → float32 R'G'B' → resample H → resample V → encode Y →
  encode C, one command buffer per frame, output buffers from a CVPixelBufferPool (FilterChain.swift:9-14)
→ AVAssetWriterInput (outputSettings: codec, size, colour properties, bitrate / key-frame interval; append with
  source PTS timeline). VideoToolbox picks the encoder; the engine does not create a compression session.
→ AVAssetWriter finish + read-back verification + frame-count assertion + .part → rename
```

Key mechanism choices:
- **One frame, one command buffer, pass-ordered kernels.** Decode-to-RGB, horizontal and vertical
  resample, and luma / chroma encode are compute passes of one command buffer per frame, writing into the
  destination CVMetalTexture; the passes hand over float32 R'G'B' intermediates (not RGBA16F: `rgba16Float`
  appears nowhere in Sources), and there is no CPU pixel path after decode. All matrices are explicit constants
  shared with the golden tests (`FilterChain.swift:9-14`, `ColorMath.swift`).
- **Timing authority is always the source timeline.** Samples carry source PTS;
  VFR→CFR conform accumulates real durations and re-stamps. Frame counting is
  never a timing source (this is where naive tools drift A/V on iPhone VFR).
- **Vending discipline:** output is `<final>.part`, closed, frame
  count verified against the schedule, then renamed (`Pipeline.publish`, `Pipeline.swift:822`). A cancelled or
  failed job never leaves a plausible-looking file.
- **Fail-closed media policy:** unsupported combination (e.g. HDR source in v1
  beyond the declared policy below, 4444 profile from a source whose pixels
  can't be produced) ⇒ explicit typed error naming the refusal reason.
  No silent format fallback, ever.

## Pixel-format matrix (encoder input contract, verified in E1)

| Output | Pixel format into AVAssetWriter | Notes |
|---|---|---|
| ProRes 422 / HQ | 422 bi-planar (v210/422ayuv per AVAssetWriter support) | probe supported formats at runtime, no guesses |
| ProRes 4444 / XQ | 444 bi-planar 10-bit (`x444`), else 16-bit `y416`; XQ uses the same candidates (no 12-bit path) | runtime capability probe, first accepted candidate wins (`Recipe.swift:103-109`); `x444` has no alpha plane, so source alpha is not carried |
| H.264 / HEVC 8-bit | 420 bi-planar video range | limited-range tv tags written |
| Audio passthrough | compressed copy | any codec the container's writer accepts is copied (`AudioTranscode.swift:214`); otherwise a typed refusal before any file is written; transcode ⇒ AAC |

V1 color scope (decided 2026-11-28): simple conversion only — format, scale,
crop, matrix, tags. 3D LUTs, log workflows (S-Log3/C-Log → Rec.709) and tone-
mapping return as their own phase when real usage demands; HDR sources are
kept as HDR (commit `5b7e937`), and HDR-to-SDR tone-mapping is that deferred phase. iPhone HDR material will be the falsifier that
schedules that phase.

## Rules added in R1a (engine fixes for v1)

- **Untagged colour is assumed, visibly, per missing field.** Declared fields are never changed. Height ≥ 720:
  BT.709 primaries/transfer/matrix. Height < 720: BT.601 matrix, BT.709 transfer (601 and 709 share it),
  primaries EBU 3213 at 576 lines, SMPTE C otherwise. The assumed fields and values are in `ProbeReport`
  (`assumedColorFields`, `assumedColorValues`, `assumedColorLabel`) and in `ConvertResult`; the file carries
  them and verification checks them like any tag. `colorTagsIncomplete` stays as the closed-fail guard but no
  untagged source reaches it any more.
- **AAC copy: the priming is removed once.** When a source has no authoritative priming information (no edit
  list skipping into the media), AVFoundation still presents the track minus 2112 samples by attaching
  `TrimDurationAtStart` to the first packet with `IsGradualDecoderRefreshAuthoritative = 0`; the writer honours
  that trim on the copy and AVFoundation removes the implicit priming a second time when it reads the copy.
  The engine drops the start trim from the first copied packet exactly in that non-authoritative case
  (`AudioPlanner.startTrimIsImplicit`). Authoritative sources (Apple, AVAssetWriter) are copied unchanged, trims
  keep their attachments.
- **Video copy (export-session remux) fixes the same audio case after the export.** The export writes the audio edit
  `media_time 0, duration = presented length` while the first packet keeps the implicit trim, so AVFoundation declares
  the copied track one priming (44 ms) short. `AudioEditPatch` lengthens that first edit by the priming (capped at the
  media end) in the unpublished `.part` header — size-preserving, no sample or video byte touched — then verification
  re-reads the file. Not applied to trims (verified by decoded samples). Stating the skip as `media_time = priming`
  was measured and is wrong (the packet trim stacks: sound 44 ms early).
- **H.264 / HEVC rate control is always written.** Average bitrate = `RateControl.autoBitrateMbps` (0.20 bits
  per pixel per frame H.264, 0.10 HEVC, output size and rate, nearest 0.5 Mb/s, minimum 1) unless the recipe
  asks for one (0.5…800 Mb/s); max key-frame interval 2 s unless asked (0.1…60 s), passed as frames and
  duration. ProRes and video copy refuse any value (typed). Verification fails closed when the longest gap
  between consecutive sync samples (presentation order) exceeds the interval; the measured average bitrate is
  reported, never enforced.
- **Engine events.** `Pipeline.convert(…, events:)` emits `PipelineEvent` (date, stage, message), a handful per
  job, in the stage order probe, plan, filter, write, encode, read, verify, publish. A failure adds `Failed: …`
  at the stage it happened (`PipelineError.stage`; cancel lands at the stage reached) and one line saying
  whether the `.part` was removed (or where it is stuck).
- **Readable messages.** All numbers in error text go through `Readable` (seconds `50.279 s`, milliseconds,
  `29.97 fps`, thousands separators).
- **Failure matrix.** Disk full → `destinationVolumeFull` (ENOSPC / out-of-space / free space < 1 MB); folder
  turned read-only → `destinationNotWritable(folder:partLeftAt:)` — when the folder is read-only the `.part` cannot be
  removed, and the error says where it is; truncated or garbage sources are refused at probe (`ProbeError`,
  including a file whose index points beyond its end).

## Target invariants (falsifiable)

1. **Color integrity.** Output color tags (primaries/transfer/matrix/range)
   equal the Recipe's declared values; no tag drift anywhere. Witness: golden
   probe of every test output.
2. **Completeness.** Written frame count == scheduled frame count == duration
   math; output never renamed on mismatch. Witness: testbed asserts + corpus.
3. **Sync authority.** A/V drift < ½ frame across a 30-min VFR test file;
   trim ranges stay sample-accurate. Witness: generated test files with known
   events (clicks/flashes per second) checked programmatically (`SyncWitness`; the test suite uses 60 s,
   `Tests/QMECoreTests/E3Tests.swift:787`; the 30-min run is `qmebench syncwitness --seconds 1800`,
   `Sources/QMEBench/main.swift:199`).
4. **Zero-copy video.** No CPU pixel access (no `CVPixelBufferLockBaseAddress`)
   on the video lane. Witness: none automated today (no lint, no counters); by reading, the only lock calls in
   QMECore are in `SyncWitness.swift:78,191` (test-media synthesis and measurement, not the video lane).
5. **Zero dependencies.** Package.swift declares none. Witness: `Package.swift` itself; no audit script exists.
6. **Fail-closed.** Corpus of unsupported inputs/recipes must produce typed
   errors, never output files.

## Rejected mechanisms (causal reasons)

- **AVAssetExportSession** as the encode path — black-box presets; cannot control pixel formats,
  color tags, filter chain, or timing. Cannot enforce invariant 1/3. It is used for one thing only: the
  compressed-video copy (`AVAssetExportPresetPassthrough`, `Pipeline.swift:1121`), whose output is then verified
  sample by sample.
- **Bundled ffmpeg/x264 under the app** — GPL/LGPL surface, bundled-binary
  weight, software-encode speed, and it is precisely the HandBrake design being
  replaced. (ffmpeg stays permitted as an offline *test oracle* only.)
- **CoreImage as the filter engine** — acceptable fallback, rejected as primary:
  per-pass format conversions and precision control are opaque; Metal-native
  keeps one-pass determinism and the same math the goldens assert.
- **AVFoundation MXF/XAVC "support" workarounds** (transcode via QuickTime
  Convert APIs) — out of scope by decision, no hidden dependency.

## UI contract

- Theme tokens are copied from the `:root` block of `qme-main-v2.html` (`Sources/QMEApp/Theme.swift:9`: bg #0d1117,
  panel #151b24, accent #5eb8ff, spacing scale s1..s5, radii; Tag / HeaderLabel / QMEButtonStyle / QMESegmented /
  QMEProgressBar vocabulary in `Components.swift`). The app icon is green (#4ade80, QME's suite colour); the UI
  accent stays blue.
- Layout: one unified toolbar, empty state with drop zone + preset cards,
  queue grouped Running / Waiting / Finished with large 16:9 thumbnails and
  hover-overlay controls, two-tier right inspector (preset / destination /
  output card, then collapsible Video / Size & crop / Colour / Audio; a Trim section was added from
  `qme-inspector-e3.html`), stats as Tags, generous spacing, shadows+blur.
- **Mockups are the contract**: main window = `.hermes/mockups/qme-main-v2.html`
  (approved 2026-11-29, supersedes the v1 main window); preset manager, watch
  folders, diagnostics and history sheets = `.hermes/mockups/qme-main.html`
  (v1, approved 2026-11-28); of those sheets only the preset manager and the Diagnostics sheet are built (watch
  folders: v2; history: no code, `git grep -i history -- Sources` is empty). Size system, icon map and layout
  rules: `.hermes/mockups/UI-DIRECTION.md`. Later UI regressions are judged against the mockups.
