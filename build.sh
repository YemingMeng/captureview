#!/bin/bash
# Builds CaptureView.app next to the source.
set -euo pipefail
cd "$(dirname "$0")"

APP="CaptureView.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# The icon is built from icon.png on every run, so only the source image is kept
# in the repository. Regenerate icon.png itself with: swift tools/make-icon.swift
if [ -f icon.png ]; then
    ICONSET=$(mktemp -d)/AppIcon.iconset
    mkdir -p "$ICONSET"
    for SIZE in 16 32 128 256 512; do
        sips -z $SIZE $SIZE icon.png --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null
        sips -z $((SIZE * 2)) $((SIZE * 2)) icon.png \
            --out "$ICONSET/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
    rm -rf "$(dirname "$ICONSET")"
else
    echo "warning: icon.png not found, building without an icon"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>CaptureView</string>
    <key>CFBundleDisplayName</key>       <string>CaptureView</string>
    <key>CFBundleExecutable</key>        <string>CaptureView</string>
    <key>CFBundleIconFile</key>          <string>AppIcon</string>
    <key>CFBundleIdentifier</key>        <string>local.captureview</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key>           <string>1</string>
    <!-- 15.0 exactly: sampleBufferRenderer and isBackgroundReplacementActive are used. -->
    <key>LSMinimumSystemVersion</key>    <string>15.0</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>NSCameraUsageDescription</key>
    <string>To show the picture from your capture card.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>To play sound from the capture card's audio input. The built-in microphone is never used.</string>

    <!-- Opting out of Reactions: the card shows a game, gesture-fired confetti is
         not wanted. The second key disables gesture detection until the user
         turns it on themselves. -->
    <key>NSCameraReactionEffectsEnabled</key>
    <false/>
    <key>NSCameraReactionEffectGesturesEnabledDefault</key>
    <false/>
</dict>
</plist>
PLIST

# Build both architectures and stitch them together, otherwise the app simply
# will not launch on an Intel Mac. The target is pinned to 15.0 rather than this
# machine's version, so the binary runs on any macOS 15, not only an equally new one.
FLAGS=(-O -framework AppKit -framework AVFoundation -framework CoreMedia)
SOURCES=(main.swift MirrorEnhancement.swift CaptureMonitor.swift)
BUILT=()
for ARCH in arm64 x86_64; do
    if swiftc "${FLAGS[@]}" -target "$ARCH-apple-macos15.0" \
        -o "/tmp/CaptureView-$ARCH" "${SOURCES[@]}" 2>/dev/null; then
        BUILT+=("/tmp/CaptureView-$ARCH")
    else
        echo "warning: could not build the $ARCH slice, skipping"
    fi
done

if [ ${#BUILT[@]} -eq 0 ]; then
    echo "error: no slice could be built"
    swiftc "${FLAGS[@]}" -o "$APP/Contents/MacOS/CaptureView" "${SOURCES[@]}"
    exit 1
fi
lipo -create "${BUILT[@]}" -output "$APP/Contents/MacOS/CaptureView"
rm -f "${BUILT[@]}"

# A stable ad-hoc signature: without it macOS treats every build as a new app
# and asks for camera and audio access again.
codesign --force --sign - --identifier local.captureview "$APP"

echo "Done: $(pwd)/$APP"
