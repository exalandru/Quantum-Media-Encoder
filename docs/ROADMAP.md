# Roadmap

GUI-first by approved decision; every engine phase is still built as the
QMECore framework with `QMEBench` (internal golden binary) as its witness —
the later CLI `qme` is a facade over the same engine, never a fork of it.
UI phases are gated on approved mockups: mockups are the contract.

## U0 — Mockups (blocks all code in U-phases)

`.hermes/mockups/qme-main.html` + sheets: queue window (drop zone, large
thumbnails, per-job hover overlays, progress/tags), Recipe inspector (codec +
profile + size/crop/fps + audio lane), presets manager, watch folders
settings, job-detail sheet, error/diagnostic sheet. Theme tokens taken from the mockup's `:root` block (`Sources/QMEApp/Theme.swift:9`).

Gate: user approves in the desktop preview; approved HTML recorded as the UI
contract.

**U0 approved 2026-11-28** — with the V1 simplification decided then: simple
conversion only (scale/crop/matrix/tags); no LUTs, log or tone-map in v1.
**Main window revised 2026-11-29**: `qme-main-v2.html` (empty state, queue,
two-tier inspector) supersedes the v1 main window; v1 sheets stay. Rules in
`.hermes/mockups/UI-DIRECTION.md`.

STOP if: a needed interaction has no vocabulary consistent with the approved mockups —
design it in HTML first, never invent it in SwiftUI mid-build.

## E1 — Engine spine: probe → decode → encode, one file, no filters

AVURLAsset probe model (codec/dims/fps/timescale/color tags/audio), reader
decode lane into recycled IOSurface pools, AVAssetWriter lane, pixel-format
capability probe (the ARCHITECTURE matrix measured, not assumed), `.part`
vending + frame-count assertion. Source of truth for ProRes profile encodable
set + supported pixel formats on this machine.

Gate (QMEBench): MP4(H.264)→ProRes 422 HQ .mov, frame count exact, color tags
invariant, 1↔N concurrency determinism per ARCHITECTURE invariants; probe
report matches expectations on a corpus incl. one VFR iPhone file.
STOP if: the ProRes pixel-format contract cannot be met on real files, or the
IOSurface recycle path forces an architectural decision not made here.

## E2 — Metal filter chain (V1: simple conversion only)

Single-command-buffer chain: format conversion → crop → scale → color matrix
→ output format. No LUT parsing, no log workflows, no tone-map in v1 (decision
2026-11-28); the chain keeps its pass structure so a LUT/tone-map pass is an
addition, not a redesign. Shared math constants with goldens.

HDR sources (HLG/PQ, incl. default iPhone recording): superseded. They stay HDR
(commit `5b7e937`); unsupported combinations get a typed refusal naming the reason.

Gate: goldens per stage (synthetic vectors first, ffmpeg-as-offline-oracle
second, on real files); color-tag invariants for every output format; HDR
clip → typed-refusal witness.
STOP if: required precision exceeds what goldens can assert (witness
insufficient — re-open the witness, not the tolerance).

## E3 — Timing, audio, passthrough

Source-PTS timing authority, VFR→CFR conform, `-ss`/duration-equivalent
sample-accurate trims; audio lanes: passthrough copy (AAC/ALAC), PCM→AAC
transcode, resample via AudioToolbox. Remux/conform lane end-to-end.

Gate: sync witness (<½ frame over 30-min VFR file with known events); trim
accuracy; passthrough byte-copy audio verified; remux corpus accepted by
`ffprobe -v error`.

## G1 — GUI v1: queue and go

SwiftUI shell on approved mockups: drop files → auto-probe → pick preset →
queue → progress → finished items with hover actions (reveal, re-run, remove).
Presets: shipped set (ProRes 422 HQ / 4444 / 4444 XQ, H.264, HEVC, each with
SDR tag defaults) + user presets (save/duplicate/delete). All state visible
as Tags/stats, HandBrake-style simplicity preserved where the user asked,
Compressor depth available in the inspector.

Gate: full manual workflow on real material (probe→preset→queue→done), job
store survives app restart mid-run, cancel mid-job leaves no final file.

## E4 — Watch folders + destinations + resume (moved to v2, decision 2026-11-29)

Not part of v1: the user ranks it a v2 idea. The Watch folders toolbar button stays
"Coming soon" until then.

FSEvents watcher with settle-detection (files still copying are never picked
up), per-folder recipe binding, destination rules (fixed dir / alongside /
folder tokens), pause/resume/retry semantics, failure isolation (one poisoned
file never stalls the queue).

Gate: kill-switch tests: partial file drop, disk-full simulation, permission
loss mid-run (security-scoped bookmarks if sandboxed — see distribution note),
poisoned file isolation.

## E5 — Multi-job concurrency + performance honesty (dropped, decision 2026-11-30)

Dropped by the user: jobs run one at a time, in order. The anti-sleep part moved to G2 ("Keep Mac
awake" toolbar switch, `AppModel.updateAwake`).

Queue scheduler with bounded parallel encodes; per-job byte-count progress;
energy/thermal consideration (App Sleep disable during encode). Benchmark
records (minutes-per-hour-of-media per codec) kept in the repo as reference
data for the user, not merge gates.

Gate: concurrent determinism (identical outputs vs solo), no UI stutter at
queue depth 50, thermal-throttle behavior logged honestly in job diagnostics.

## Later phases (decided later, ADR-gated)

CLI `qme` (approved intent, deferred until GUI stable); MXF/XAVC ingest via
in-house reader (decision: only if real material requires it); 3D LUT (.cube,
tetrahedral), log workflows (S-Log3/C-Log → Rec.709) and BT.2390 tone-map —
deferred 2026-11-28 with U0 approval ("conversion simple d'abord", scheduled
by real usage, first trigger expected: iPhone HDR arrivals); HDR10/HLG
delivery presets; delivery/upload destinations; App Store variant (forces
sandbox redesign of watch folders); Developer ID notarization (v1 ships
ad-hoc signed, decision 2026-12-02); preset import/export (hidden in v1,
decision 2026-12-02).

## R1 — v1 release (decided 2026-12-02) — delivered (R1a engine, R1b app)

Found by running the 1.0.0 build on real files. Everything below is v1 and is in the tree;
what remains for the release is the acceptance week below, on real work:

- **Audio copy of AAC without an edit list**: the output loses the 2112-sample
  priming twice (MP4 1080p25, source 50.323 s, output 50.279 s) and the job
  fails its audio check. All presets copy audio by default.
- **Untagged sources below 720 lines** (web/AI clips, 854×480, 1248×704) assume
  BT.601 visibly, like untagged HD assumes BT.709, instead of failing at Start.
- **Rate control for H.264/HEVC**: bitrate (Mb/s) and keyframe interval, in
  presets and the inspector (fields already in `qme-main-v2.html`).
- **Diagnostics sheet** per job (`qme-main.html`, Diagnostics chip): stage
  reached, engine event log, Copy diagnostics, Retry.
- **Readable failures**: no raw floating-point numbers in messages.
- **Failure matrix** run and witnessed: disk full, poisoned file, permission loss
  on the destination, app restart mid-queue.
- Apache-2.0 `LICENSE`; product README with screenshots.

## Acceptance boundary for v1

Replaces HandBrake for the user's real week of work: iPhone/BMD/NLE sources →
ProRes masters and H.264/HEVC deliverables, correct tags, exact frames,
no perceptible sync drift (watch-folder automation moved to v2). If it does that while
HandBrake runs circles slower (hardware encode), v1 is done.

## Validation matrix

| Axis | Variants |
|---|---|
| Sources | iPhone VFR (SDR), BMD fixed-fps, NLE exports, alpha ProRes, audio passthrough vs transcode; one HDR clip as refusal witness |
| Outputs | ProRes 422HQ/4444/4444XQ, H.264, HEVC — MOV and MP4 |
| Recipes | scale up/down, crop, fit mode |
| Failure | cancel mid-job, disk full, poisoned file, permission loss, app restart mid-queue |

## Remaining non-guarantees (explicit)

No MXF/XAVC/HLS/MKV, no HDR master outputs, no HDR-to-SDR conversion in v1
(HDR sources are kept as HDR), no LUT/log/tone-map in v1, no NLE project ingest, no upload
destinations, no byte-exactness across macOS versions, no CLI until its phase.
Loudness normalization (EBU R128) is out of v1 — simple levels/rename only.
