<div align="center">

<img src="icon.png" width="132" alt="CaptureView">

# CaptureView

**A small, low-latency macOS viewer for cheap USB HDMI capture sticks.**

[![Download](https://img.shields.io/badge/Download-for%20macOS-4C8EDA?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/IuriiRubtsov/captureview/releases/latest)
[![License](https://img.shields.io/badge/license-MIT-555555?style=for-the-badge)](LICENSE)

![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)
![Universal](https://img.shields.io/badge/Apple%20Silicon%20%2B%20Intel-universal-4C8EDA)
![Swift](https://img.shields.io/badge/Swift-AppKit%20%2B%20AVFoundation-F05138?logo=swift&logoColor=white)
![Dependencies](https://img.shields.io/badge/dependencies-none-3DA639)

<img src="screenshot.png" width="880" alt="CaptureView showing a PlayStation 5 at 1920x1080 and 60 fps">

[Русская версия](README.ru.md) · [Why this card misbehaves](FINDINGS.md)

</div>

---

Picture **and** the card's audio in one window, at 1920×1080 / 60 fps, without ever
opening your microphone.

---

## The problem

Plug a $15 "USB3 Video" capture stick into a Mac and you will probably meet some of this:

| Symptom | What is actually happening |
|---|---|
| QuickTime shows a soft, upscaled image | It silently picks a low resolution and stretches it |
| Choosing the card's audio in QuickTime kills the frame rate | Video and audio in one capture session make AVFoundation synchronise them, and video loses |
| Watching in QuickTime + streaming in OBS breaks mic **Voice Isolation** | QuickTime has grabbed an audio input device |
| The stream locks at **30 fps**, or **20 fps** | The card keeps its frame duration between launches, and a session preset does not reset it |
| The picture is **slightly squashed** | The card is stuck in a non-16:9 format and the system repacks the raster |

CaptureView fixes all of them. The last two are the interesting ones —
[FINDINGS.md](FINDINGS.md) explains the causes rather than the workarounds.

---

## What it does

- **1920×1080 at 60 fps**, native uncompressed 4:2:2 capture
- **Audio from the card** through your normal output, in a *separate* capture session
  so it cannot drag the frame rate down
- **Never opens the microphone**, so Voice Isolation keeps working in OBS and Zoom
- **Low-latency path** — frames go straight into an `AVSampleBufferDisplayLayer`
  flagged `DisplayImmediately`, skipping the buffering a preview layer does for smoothness
- **Optional 1.5× Apple AI Super Resolution** for 720p and 1080p previews on supported Macs
- **Optional capture monitor** for input fps, delivery latency and capture drops
- **Auto-hiding volume slider** — drag it, or scroll over it
- Survives unplugging and replugging the card
- Forces **Center Stage** off and opts out of gesture-fired **Reactions**, because
  confetti does not belong in a gameplay capture

---

## Latency

Measured on an M4 Pro, from a frame's capture timestamp to the moment it reaches the app:

| Link in the chain | Cost | Can it be removed? |
|---|---|---|
| Card + USB + system stack | **~22 ms** at 1080p60 | No — the stick buffers a whole frame before sending |
| 1080p instead of 480p | 2–3 ms | Not worth the sharpness |
| Preview layer buffering | 1–2 frames | **Yes, and it is** |
| Display VSync | 8–10 ms | Partly: fullscreen, and 120 Hz beats 100 Hz |

Good enough to play on. It will never match a cable straight to the TV.

---

## Requirements

- **macOS 15 or newer** — uses `sampleBufferRenderer`
- Apple Silicon, or an Intel Mac new enough for macOS 15 — the binary is universal.
  Only Apple Silicon has been tested; the Intel slice builds and should run, but nobody
  has tried it. Reports either way are welcome.
- Any UVC capture device should work, but only MS2130 has been tested

---

## Install

Download from [Releases](https://github.com/IuriiRubtsov/captureview/releases), unpack, move `CaptureView.app` to
`/Applications`, then clear the quarantine flag:

```bash
xattr -dr com.apple.quarantine /Applications/CaptureView.app
```

That step is needed because the app is ad-hoc signed rather than notarised — Apple
charges $99/year for a Developer ID and this is a weekend project. Without it
Gatekeeper calls the app "damaged", which it is not.

---

## Build from source

Build with the macOS 26 SDK or newer. Only Apple system frameworks are required.

```bash
xcode-select --install
./build.sh
```

`build.sh` produces a universal, ad-hoc signed `CaptureView.app` next to the source
and renders the icon into it. `package.sh` also makes a zip for copying to another Mac.

---

## Shortcuts

| Key | Action |
|-----|--------|
| `Cmd+F` | Fullscreen |
| `Cmd+0` | Actual size — one source pixel per screen pixel |
| `Cmd+T` | Keep the window on top |
| `Cmd+M` | Toggle card audio |
| `Cmd+±` | Volume |
| `Cmd+L` | Toggle the low-latency rendering path |

Resolution and input device live in the **Video** and **Audio** menus.

**Video → Pixel Format** lists the card’s supported YUV formats for the selected
resolution. Choose **YUY2 (yuvs)** or **NV12 (420v)** to request native capture
buffers. The choice is saved per device. **Automatic** uses the default
uncompressed output and also applies when a saved format is unavailable.

**Video → Capture Monitor** shows incoming fps and average time from the capture
timestamp to the app’s video callback, updated once a second in windowed and
full-screen previews. **Capture drops** counts frames AVFoundation reports as dropped.
**Gaps** counts interruptions of unknown length and timestamp gaps longer than
1.5 frame intervals when a fixed capture rate is negotiated. Totals reset when
monitoring starts or the capture source or preset changes. Repeated pictures
from the HDMI source count as delivered frames. **AI fps** measures enhanced frames
sent to the preview. **AI drops** counts inputs skipped in the enhancement stage,
including older pending frames replaced by fresher captures. Frames shown directly
during model warm-up do not increment this count. The monitor is off by default.

For an 11-inch M2 iPad Pro mirrored in landscape, **Video → Crop** shows the
central picture (about 1392 × 972 pixels on a 1080p input). In a window it
fits the preview height, so narrow windows can clip the sides. In full screen
the whole picture fits within the display’s safe area, below the camera housing
on MacBooks that have one. Crop is off at launch.

The crop is calibrated specifically for the **11-inch M2 iPad Pro**. For other
iPad screen sizes, measure the mirrored picture on your capture card, adjust
the aspect ratio and height fraction in `PreviewView.visibleSourceSize` in
`main.swift`, and test the result in both windowed and full-screen modes.

On a supported Mac running macOS 26 or later, select **1280 × 720** or
**1920 × 1080** and **Low latency**, then enable **Video → Apple AI Super
Resolution (1.5×)**. Full-frame output is 1920 × 1080 from 720p, or 2880 × 1620
from 1080p. **Crop** limits enhancement to the central iPad picture. Changing
Crop keeps enhancement enabled and warms up the model for the new area.

Capture stays at the selected resolution. The preview shows raw video during
warm-up, then holds each enhanced image until the next is ready. When the model
requires two tiles, CaptureView submits them together and uses a separate
VideoToolbox session for each tile when available. While one frame is processing,
only the newest capture waits. Enhancement is off by default and uses the system
model without third-party packages or separately installed weights.

---

## Troubleshooting

A fresh log is written on every launch to `~/Library/Logs/CaptureView.log`. Start
there — it records the negotiated format, frame rate, effect state and latency.
`./diagnose.sh` collects that log plus the card's USB link speed, its full format
list and your display setup in one go.

<details>
<summary><strong>Stuck at 30 or 20 fps, or the picture is squashed</strong></summary>

This should fix itself at startup. If it comes back, look for the lines
`frame rate pinned` and `card format switched to` in the log. If they are missing
while the stream sits at 30, the tuning step did not run — see
[FINDINGS.md](FINDINGS.md), sections 2 and 3.

</details>

<details>
<summary><strong>Only 30 fps, and the log shows a 480 Mb/s USB link</strong></summary>

The card is behind a hub or a USB-C to USB-A adapter that negotiated USB 2.0.
Uncompressed 1080p60 is about 250 MB/s and does not fit. Plug it straight into the Mac.

</details>

<details>
<summary><strong>Black picture from a games console</strong></summary>

Some sources enforce HDCP. A PlayStation disables it for games but keeps it on for
video apps and parts of the system interface.

</details>

<details>
<summary><strong>The green camera light is on</strong></summary>

It cannot be turned off, and not by this app either. On Apple Silicon the indicator
is wired to camera power in firmware, below the operating system. macOS treats a
capture card as a camera, so it lights up.

</details>

---

## The source

The capture session lives in `main.swift`. Its comments are
worth reading before changing anything — several of them mark traps that cost days
to find.

---

## License

MIT — see [LICENSE](LICENSE).
