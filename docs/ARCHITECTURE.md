# Architecture

Depth choice: FULL plan. Derived from the approved decisions: AVFoundation-only
ingest v1, ProRes 422HQ/4444/4444XQ + H.264/HEVC 8-bit SDR outputs in MOV/MP4,
color tags end-to-end + Metal 3D LUT, Compressor-style queue UX, GUI first /
CLI deferred.

## Objective

An app (and a reusable engine framework behind it) that takes N files, applies
a Recipe (decode → Metal filters → encode), writes a verified output, and can
run unattended from watch folders. It is v1-finished when it replaces HandBrake
in the user's real post-production workflow (iPhone/BMD/NLE-sourced media).

## Non-goals (scope, not defects)

No MXF/XAVC ingest (deferred by decision), no MKV/WebM/HLS, no codec
implementations (that is rmpg's domain), no NLE project ingest, no MAS
sandboxing claim, no byte-identical outputs guaranteed across macOS versions
(VideoToolbox rate control may evolve; frame count, duration and tags are the
guarantees). No color transforms beyond matrix in V1 (decision 2026-11-28):
3D LUTs, log workflows and HDR tone-mapping are deferred to their own phase;
HDR sources (HLG/PQ, incl. default iPhone recording) are refused with
`Unsupported` rather than silently washed out.

## Stack and targets

Pure Swift + SwiftUI + AVFoundation + CoreMedia + VideoToolbox + Metal.
SwiftPM workspace, zero external dependencies (enforced: Package.swift audit).

```
Sources/
  QMEApp/       SwiftUI GUI app (product QMEApp; bundle executable QME) — facades only
  QMECore/      engine library  — probe, recipe, pipeline, lanes, pixel-format capability
  QMEBench/     internal golden-test binary (test harness, not the shipped CLI)
Tests/
  QMECoreTests/ engine tests on synthesized fixtures (no external media files)
```

The CLI `qme` (approved as a later phase) will be a third facade over
QMECore; nothing may live in the GUI that automation needs.

## Per-job data path

```
AVURLAsset inspection (probe: codec, dims, fps/VFR, color tags, audio layout)
→ Job (source + Recipe + DestinationProfile)
→ AVAssetReader
    ├─ passthrough lane: compressed sample buffers copied straight to a
    │  passthrough AVAssetWriterInput (remux/conform, no decode)
    └─ decode lane: CVPixelBuffer from a reused CVPixelBufferPool (IOSurface)
→ Metal filter chain (one command buffer / frame):
    pixel-format → working RGBA16F → crop → scale → color matrix
    → output pixel format for the encoder (format matrix below)
→ VTCompressionSession / AVAssetWriterInput (append with source PTS timeline)
→ audio lane: passthrough, or PCM → AAC via AudioToolbox settings
→ AVAssetWriter finish + frame-count assertion + .part → rename
```

Key mechanism choices:
- **One frame, one command buffer, pass-ordered kernels.** Format conversion,
  crop, scale and matrix run as one encode of the same render pipeline
  state into the destination CVMetalTexture — no intermediate textures, no CPU
  paths after decode. Working format RGBA16F; all matrices are explicit
  fixed-point-equivalent constants shared with the golden tests.
- **Timing authority is always the source timeline.** Samples carry source PTS;
  VFR→CFR conform accumulates real durations and re-stamps. Frame counting is
  never a timing source (this is where naive tools drift A/V on iPhone VFR).
- **Vending discipline (QVU-proven):** output is `<final>.part`, closed, frame
  count verified against the schedule, then atomically renamed. A cancelled or
  failed job never leaves a plausible-looking file.
- **Fail-closed media policy:** unsupported combination (e.g. HDR source in v1
  beyond the declared policy below, 4444 profile from a source whose pixels
  can't be produced) ⇒ explicit typed error naming the refusal reason.
  No silent format fallback, ever.

## Pixel-format matrix (encoder input contract, verified in E1)

| Output | Pixel format into AVAssetWriter | Notes |
|---|---|---|
| ProRes 422 / HQ | 422 bi-planar (v210/422ayuv per AVAssetWriter support) | probe supported formats at runtime, no guesses |
| ProRes 4444 / XQ | 444 path (ARGB/AYUV/x444 family; XQ 12-bit from RGBA16F) | runtime capability probe in E1 golden |
| H.264 / HEVC 8-bit | 420 bi-planar video range | limited-range tv tags written |
| Audio passthrough | compressed copy | AAC/ALAC preserved; transcode ⇒ AAC |

V1 color scope (decided 2026-11-28): simple conversion only — format, scale,
crop, matrix, tags. 3D LUTs, log workflows (S-Log3/C-Log → Rec.709) and tone-
mapping return as their own phase when real usage demands; HDR sources are
`Unsupported` until then. iPhone HDR material will be the falsifier that
schedules that phase.

## Target invariants (falsifiable)

1. **Color integrity.** Output color tags (primaries/transfer/matrix/range)
   equal the Recipe's declared values; no tag drift anywhere. Witness: golden
   probe of every test output.
2. **Completeness.** Written frame count == scheduled frame count == duration
   math; output never renamed on mismatch. Witness: testbed asserts + corpus.
3. **Sync authority.** A/V drift < ½ frame across a 30-min VFR test file;
   trim ranges stay sample-accurate. Witness: generated test files with known
   events (clicks/flashes per second) checked programmatically.
4. **Zero-copy video.** No CPU pixel access (no `CVPixelBufferLockBaseAddress`)
   on the video lane. Witness: lint of QMECore sources + runtime counters.
5. **Zero dependencies.** Package.swift declares none; build audit script fails
   otherwise.
6. **Fail-closed.** Corpus of unsupported inputs/recipes must produce typed
   errors, never output files.

## Rejected mechanisms (causal reasons)

- **AVAssetExportSession** — black-box presets; cannot control pixel formats,
  color tags, filter chain, or timing. Cannot enforce invariant 1/3.
- **Bundled ffmpeg/x264 under the app** — GPL/LGPL surface, bundled-binary
  weight, software-encode speed, and it is precisely the HandBrake design being
  replaced. (ffmpeg stays permitted as an offline *test oracle* only.)
- **CoreImage as the filter engine** — acceptable fallback, rejected as primary:
  per-pass format conversions and precision control are opaque; Metal-native
  keeps one-pass determinism and the same math the goldens assert.
- **AVFoundation MXF/XAVC "support" workarounds** (transcode via QuickTime
  Convert APIs) — out of scope by decision, no hidden dependency.

## UI contract

- Theme tokens are a direct copy of QVU's `Theme.swift` (bg #0d1117, panel
  #151b24, accent #5eb8ff, spacing scale s1..s5, radii, Tag/HeaderLabel/
  QVUButtonStyle/SegmentedPill/ProgressBars vocabulary). Renamed `Theme`, no
  visual drift from QVU.
- Layout: one unified toolbar, empty state with drop zone + preset cards,
  queue grouped Running / Waiting / Finished with large 16:9 thumbnails and
  hover-overlay controls, two-tier right inspector (preset / destination /
  output card, then collapsible Video / Size & crop / Colour / Audio), stats
  as Tags, generous spacing, shadows+blur consistent with QVU.
- **Mockups are the contract**: main window = `.hermes/mockups/qme-main-v2.html`
  (approved 2026-11-29, supersedes the v1 main window); preset manager, watch
  folders, diagnostics and history sheets = `.hermes/mockups/qme-main.html`
  (v1, approved 2026-11-28). Size system, icon map and layout rules:
  `.hermes/mockups/UI-DIRECTION.md`. Later UI regressions are judged against
  the mockups, as in QVU.
