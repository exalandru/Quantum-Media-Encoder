# Quantum Media Encoder

![The queue, one job encoding, one waiting and the finished ones verified](assets/screenshots/queue.png)

Quantum Media Encoder (QME) is a native macOS video encoder in the spirit of Apple Compressor: drop your clips, pick a
preset, start the queue. It turns camera files, phone footage and NLE exports into ProRes masters or H.264 / HEVC
deliverables, using the hardware encoders of your Mac. Nothing is uploaded and there is nothing else to install.
Once a day QME asks `api.github.com` whether a newer release exists (one request that carries nothing about you or your files;
it stays silent when you are offline). To turn it off, run `defaults write com.exalandru.qme quantum.updateCheck.enabled -bool NO`.

## What you can do

- **Drop files or whole folders.** Every file is probed on arrival: codec, size, frame rate, duration and colour tags
  show on its card, next to a large thumbnail. Dropping a folder opens an import sheet where you choose which files to
  queue, by type or by name, with or without subfolders.
- **Pick a preset.** Five ship with the app: *ProRes 422 HQ — Master*, *ProRes 4444 — Master*,
  *ProRes 4444 XQ — Grade Master*, *HEVC — Delivery* and *H.264 — Review*. Save your own from any job, then rename,
  duplicate or delete them in the preset manager.
  ProRes 4444 and 4444 XQ do not keep transparency: a source with an alpha channel comes out opaque, and its card says so.
- **Adjust a job when you need to.** The inspector beside the queue edits the selected jobs:
  - **Trim** with In and Out points on a filmstrip, frame-accurate, audio cut to the sample.
  - **Frame rate**: keep the source timing, or conform variable frame rate footage (iPhone) to a constant rate.
  - **Size & crop**: a new width and height with *Fit*, *Fill* or *Stretch*, and a crop on each edge.
  - **Bitrate and keyframes** for H.264 and HEVC: leave them on auto (the inspector shows the value that will be
    written for that clip) or set your own.
  - **Colour**: keep the source's colour tags or declare them yourself. Untagged clips are read as BT.709 in HD and
    BT.601 below, and the card says so.
  - **Audio**: copy it untouched, convert it to AAC, or drop it.
  - **Copy video**: rewrap the video without re-encoding it, to trim or change container in seconds.
- **Keep HDR as HDR.** HLG and PQ (HDR10) sources, iPhone HDR recordings included, can be rewrapped untouched with
  **Copy video** (every tag, the mastering display and light-level metadata and any Dolby Vision record stay as they are),
  or re-encoded to ProRes with the same transfer function, primaries and matrix and the source's HDR metadata carried over.
  8-bit outputs (*H.264 — Review*, *HEVC — Delivery*) cannot hold HDR and refuse it with a message; converting HDR to SDR
  (tone mapping) is not available. Re-encodes never write a Dolby Vision record.
- **Start the queue and walk away.** Jobs run one at a time, in order. Pause whenever you like, and switch on
  **Keep Mac awake** so a long queue does not stop when the Mac goes idle. The queue is still there after you quit,
  and a job interrupted by a crash simply goes back to waiting.
- **Trust the result.** Every output is checked when it finishes: its frame count must match the source and its colour
  tags must be the ones announced, or the job fails and says why. A cancelled or failed job never leaves a half-written
  file behind, and your originals are never touched. Outputs land next to each source as `name – codec.ext` (for example `clip – ProRes 422 HQ.mov`; `clip – copy.mov` for
  Copy video), or in a folder you choose. A name that is taken gets ` 2`, ` 3`, …
- **See what happened.** Every job keeps a Diagnostics log of its last run: what was read, how it was encoded, each
  check that passed, or where and why it failed. One click copies it for a bug report.

| Drop to start | Fine-tune a job |
|---|---|
| ![Empty window with the preset picker](assets/screenshots/empty.png) | ![The inspector on an H.264 job, bitrate and keyframes on auto](assets/screenshots/inspector.png) |

| Import a folder | Manage presets |
|---|---|
| ![Choosing which files of a folder to queue](assets/screenshots/import-folder.png) | ![The preset manager with a user preset](assets/screenshots/presets.png) |

![The Diagnostics log of a finished job](assets/screenshots/diagnostics.png)

## Requirements

- A Mac with Apple Silicon (M1 or later) running macOS 14 or newer.
- Sources: anything macOS itself can play, in MOV, MP4 or M4V (H.264, HEVC, ProRes, ...).

Not in this version: HDR to SDR conversion (tone mapping), SDR clips tagged BT.2020 and Dolby Vision profiles 5 and 7 are
refused with a message rather than converted wrongly; MXF, MKV and AVI files cannot be opened; there are no LUTs, log
conversions or watch folders yet. 10-bit HEVC output exists in the engine but no built-in preset or inspector control selects it yet.

## Install

1. Download `Quantum-Media-Encoder-1.1.0.dmg`, open it and drag **Quantum Media Encoder** onto **Applications**.
2. The app is not notarized yet. The first time, macOS will refuse to open it: go to **System Settings › Privacy & Security** and click **Open Anyway** (shown after the first launch attempt), or clear the quarantine flag once
   with `xattr -dr com.apple.quarantine "/Applications/Quantum Media Encoder.app"`.
3. Launch it and drop a video on the window.

## Where your files are

| What | Where |
|---|---|
| Encoded files | Next to each source, or the folder chosen under **Save to** |
| Queue and presets | `~/Library/Application Support/com.exalandru.qme/` |

To remove QME completely, delete the app and that folder.

## Licence

QME is Apache-2.0 (see [LICENSE](LICENSE)). It bundles no third-party code: every codec it uses is the one built into
macOS.

## Building from source

You need Xcode 16 or later and the suite's shared package, QuantumKit, checked out **next to this folder**: the package
refers to it as `../QuantumKit`.

```sh
git clone https://github.com/exalandru/Quantum-Kit.git QuantumKit   # a sibling of this repository, not inside it
```

QME itself uses only Apple's frameworks (AVFoundation, VideoToolbox, Metal, SwiftUI); the one thing it takes from QuantumKit is
the update check.

```sh
make app       # dist/Quantum Media Encoder.app
make install   # copy it to /Applications
make dmg       # dist/Quantum-Media-Encoder-<version>.dmg
make test      # test suites
make help      # every target
```

Design notes for contributors: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/ROADMAP.md](docs/ROADMAP.md).
