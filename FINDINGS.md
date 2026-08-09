# What is actually wrong with MS2130 capture sticks on macOS

Notes from debugging a MACROSILICON MS2130 ("C1-2 USB3 Video", VID `0x345f`,
PID `0x2130`) on macOS 15 and macOS 26. Written down because every explanation we
found online was a workaround, and most of them were wrong about the cause.

If you are writing your own capture app with AVFoundation, these will save you a
weekend.

## The card

Two separate USB devices: `C1-2 USB3 Video` (UVC) and `C1-2 USB3 Audio` (UAC).
It offers **only uncompressed** `yuvs` and `420v` — there is no MJPEG mode. Thirty
formats from 640×480 up to 3840×2160, at 60/50/30/20/10 fps, with 1440p capped at
50 and 4K at 18.

Uncompressed 1080p60 is roughly 250 MB/s, so a genuine USB 3 link is mandatory. If
`system_profiler SPUSBDataType` reports 480 Mb/s, the card is behind a hub or an
adapter that fell back to USB 2.0, and no amount of software will give you 60 fps.

## 1. Audio in the same capture session destroys the frame rate

Put the card's video and the card's audio into one `AVCaptureSession` and the frame
rate collapses. AVFoundation starts synchronising the two streams and video is what
gives.

This is exactly what QuickTime Player does when you select the capture card as the
audio source, and it is why everyone ends up with the two-app workaround.

**Fix:** run audio in its own `AVCaptureSession` with an
`AVCaptureAudioPreviewOutput`. The two sessions never learn about each other, and
60 fps holds with sound playing.

As a bonus, never open the actual microphone. macOS Voice Isolation is a per-app
microphone mode, and an app holding an input device for unrelated reasons is enough
to disturb it in other apps.

## 2. Setting `activeFormat` resets the frame duration to 1/20

Assign `device.activeFormat` and the card drops to 20 fps. Measured at every
resolution, including 640×480 where bandwidth cannot possibly be the constraint,
and on both pixel formats. Meanwhile the device cheerfully reports `min 60, max 60`.

For a long time we concluded "never touch `activeFormat` on this card". That was the
right observation and the wrong explanation, and it cost days.

What actually happens: **changing the format resets
`activeVideoMinFrameDuration` / `activeVideoMaxFrameDuration` to the device default
of 1/20.** Set the format, and you must set the frame duration immediately after.

Two traps hide inside that fix:

- **Do it outside `beginConfiguration` / `commitConfiguration`, with the session
  already running.** `commitConfiguration` rolls back both the format and the frame
  duration. Our first attempt set them inside the configuration block, watched the
  commit silently undo the frame duration, and blamed the hardware.

- **Take the duration from `activeFormat.videoSupportedFrameRateRanges`, never
  construct it.** This card measures 60 fps as `1000000/60000240`. A clean
  `CMTime(value: 1, timescale: 60)` is rejected with an `NSInvalidArgumentException`,
  which in Swift means your app terminates — you cannot catch it without an
  Objective-C shim.

## 3. The card remembers its state between launches — and between reboots

This is the one that will waste your time.

The card's active format and frame duration live in the system capture layer, not in
your process. They survive quitting your app, and they survive a reboot. Whatever
the last application left the card in is what you inherit.

The same binary produced 60 fps on one Mac and 30 fps on another, with identical
settings, because the card had been left in a different state on each.

**A session preset does not rescue you.** It lowers the *minimum* frame duration and
leaves the *maximum* alone. If the maximum is still 1/30, you get 30 fps no matter
which preset you ask for, and the log will happily show the preset you requested.

**Fix:** after the session is running, pin *both* bounds explicitly:

```swift
guard let fastest = device.activeFormat.videoSupportedFrameRateRanges
        .max(by: { $0.maxFrameRate < $1.maxFrameRate }) else { return }
let duration = fastest.minFrameDuration
try device.lockForConfiguration()
device.activeVideoMinFrameDuration = duration   // lower bound first —
device.activeVideoMaxFrameDuration = duration   // the reverse order is rejected
device.unlockForConfiguration()
```

Give the session about half a second after `startRunning()` before doing this;
immediately afterwards it is still holding the previous format.

## 4. The "slightly squashed" picture is the same bug wearing a different hat

Symptom: the image is horizontally compressed by a few percent. Not enough to look
broken, enough to feel wrong.

Cause: the card was left in `2048×1080` — an aspect ratio of 1.90, not 16:9. Asking
for a 1920×1080 preset does **not** switch the format. The system repacks the
foreign raster into the requested buffer, and the frame gets squeezed by about 6%.

The trap is that every diagnostic looks correct. The log says
`AVCaptureSessionPreset1920x1080`, the delivered buffer really is 1920×1080 and
really is 16:9. The squashing happened one step earlier.

**Fix:** compare the aspect ratio of `activeFormat` against what you asked for, and
if it disagrees, switch to a native format with the right dimensions — then set the
frame rate again, per finding 2.

## 5. System video effects: what you can and cannot turn off

macOS offers Portrait, Studio Light, Reactions, Background and Center Stage for any
camera, including a capture stick pointed at a games console. On this card, 22 of
its 30 formats advertise support for them; only the 1440p and 4K modes do not.

- **Center Stage** is the only one an app can control:
  set `AVCaptureDevice.centerStageControlMode = .app`, then
  `AVCaptureDevice.isCenterStageEnabled = false`.
- **Portrait, Studio Light and Background** are `class, readonly`. They belong to the
  user in Control Center and an app cannot switch them off. The best you can do is
  watch `isPortraitEffectActive` and friends and tell the user something is on.
- **Reactions cannot be declined on macOS.** The `NSCameraReactionEffectsEnabled`
  Info.plist key is documented as an opt-*in* for iOS; setting it to `false` on macOS
  is ignored, and `reactionEffectsEnabled` stays `true`. What does work is
  `NSCameraReactionEffectGesturesEnabledDefault` set to `false`, which disables the
  gesture detection that would otherwise trigger them — and without gestures nothing
  fires unless the app asks for it.

## 6. Latency budget

Measured as the gap between a frame's presentation timestamp and its arrival in the
app, which covers the card, USB and the system stack:

| | |
|---|---|
| Card + USB + system | **~22 ms** at 1080p60 |
| Dropping 1080p to 480p | saves 2–3 ms |
| Preview layer buffering | 1–2 frames, avoidable |
| Display VSync | 8–10 ms |

The 22 ms is a hardware property: the stick buffers a complete frame before it
begins transmitting. Nothing in software touches it.

The buffering is worth attacking. `AVCaptureVideoPreviewLayer` queues frames by
timestamp to look smooth, which is the opposite of what you want when a controller
is in your hands. Pull frames from an `AVCaptureVideoDataOutput` instead and enqueue
them into an `AVSampleBufferDisplayLayer` with the
`kCMSampleAttachmentKey_DisplayImmediately` attachment set.

On macOS 15 and later, that queue moved: use `layer.sampleBufferRenderer.enqueue(_:)`
rather than the deprecated `layer.enqueue(_:)`.

## 7. Things that looked guilty and were not

- **USB bandwidth.** The frame rate was identical at 1080p and at 640×480. When the
  data volume changes by a factor of ten and the rate does not move, it is not
  bandwidth.
- **Pixel format.** `yuvs` and `420v` behaved the same.
- **The extra `AVCaptureVideoDataOutput`** used for counting frames. Recording
  straight to a file with no data output produced the same 20 fps.
- **HDCP.** A PlayStation disables it for games; the picture was visible throughout.
- **Center Stage.** This card does not support it at all.
