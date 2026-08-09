// Lists the capture card's formats and their support for system video effects.
// Run with: swift tools/formats.swift
// Enumerating devices does not require camera permission.

import AVFoundation
import CoreMedia

func fourCC(_ code: FourCharCode) -> String {
    let bytes = [UInt8((code >> 24) & 255), UInt8((code >> 16) & 255),
                 UInt8((code >> 8) & 255), UInt8(code & 255)]
    return String(bytes: bytes, encoding: .ascii) ?? "????"
}

let discovery = AVCaptureDevice.DiscoverySession(
    deviceTypes: [.external, .builtInWideAngleCamera],
    mediaType: .video, position: .unspecified)

print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
print("effects enabled by system: center=\(AVCaptureDevice.isCenterStageEnabled)"
      + " portrait=\(AVCaptureDevice.isPortraitEffectEnabled)"
      + " light=\(AVCaptureDevice.isStudioLightEnabled)"
      + " background=\(AVCaptureDevice.isBackgroundReplacementEnabled)"
      + " reactions=\(AVCaptureDevice.reactionEffectsEnabled)"
      + " gestures=\(AVCaptureDevice.reactionEffectGesturesEnabled)")

for device in discovery.devices {
    print("\n=== \(device.localizedName)  [\(device.uniqueID)]")
    print("in use by another application: \(device.isInUseByAnotherApplication)")

    let active = device.activeFormat
    let activeDims = CMVideoFormatDescriptionGetDimensions(active.formatDescription)
    print("active format: \(activeDims.width)x\(activeDims.height) "
          + fourCC(CMFormatDescriptionGetMediaSubType(active.formatDescription)))
    print("active now: center=\(device.isCenterStageActive)"
          + " portrait=\(device.isPortraitEffectActive)"
          + " light=\(device.isStudioLightActive)"
          + " background=\(device.isBackgroundReplacementActive)")

    print("format               fps            aspect     effects")
    for format in device.formats {
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let cc = fourCC(CMFormatDescriptionGetMediaSubType(format.formatDescription))
        let fps = format.videoSupportedFrameRateRanges
            .map { String(format: "%.0f", $0.maxFrameRate) }
            .joined(separator: "/")
        let ratio = Double(dims.width) / Double(dims.height)
        let shape = abs(ratio - 16.0 / 9.0) < 0.01 ? "16:9" : String(format: "%.2f", ratio)
        let effects = format.reactionEffectsSupported || format.isPortraitEffectSupported
            || format.isStudioLightSupported || format.isCenterStageSupported ? "yes" : "no"
        print(String(format: "%5dx%-5d %-5@ %-14@ %-9@ %@",
                     dims.width, dims.height, cc as NSString,
                     fps as NSString, shape as NSString, effects as NSString))
    }
}

// Which presets the session is willing to accept for this card.
let session = AVCaptureSession()
let presets: [(AVCaptureSession.Preset, String)] = [
    (.hd1920x1080, "1920x1080"), (.hd1280x720, "1280x720"),
    (.vga640x480, "640x480"), (.high, "high"), (.medium, "medium"), (.photo, "photo"),
]
if let card = discovery.devices.first(where: { $0.localizedName.contains("USB") }),
   let input = try? AVCaptureDeviceInput(device: card), session.canAddInput(input) {
    session.addInput(input)
    print("\n=== presets available for the card")
    for (preset, name) in presets {
        print("  \(name): \(session.canSetSessionPreset(preset))")
    }
} else {
    print("\ncard not found or busy - preset list skipped")
}
