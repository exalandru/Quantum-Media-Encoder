# Quantum Media Encoder (QME)

A native macOS media encoder in the spirit of Apple Compressor / Adobe Media
Encoder — batch queue, presets, watch folders — built entirely on Apple's own
media stack: AVFoundation + VideoToolbox + Metal + SwiftUI. Zero third-party
dependencies, zero bundled binaries, zero codec licensing exposure (all encode
paths are Apple's licensed implementations).

Why: HandBrake (bundled ffmpeg, software encode) is too slow and its UX is not
pro. QME targets Apple Silicon hardware encode speed, a Compressor-style queue,
and pixel-exact color-tag discipline.

- Architecture and invariants: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- Phased plan and gates: [docs/ROADMAP.md](docs/ROADMAP.md)

Status: U0 (UI mockups) approved. E1 (engine spine: probe, recipe, pipeline with
audio passthrough, color-tag verification, cancel, progress) is implemented and
under test; `make test` runs the engine suite, `make app` builds `dist/QME.app`.
Queue, presets, watch folders and the Metal filter chain are not built yet
(see [docs/ROADMAP.md](docs/ROADMAP.md)).
