#!/bin/bash
# Prepares a CaptureView archive for moving to another Mac.
set -euo pipefail
cd "$(dirname "$0")"

[ -d CaptureView.app ] || ./build.sh

# ditto specifically: a plain zip loses extended attributes and breaks the signature.
rm -f CaptureView.zip
ditto -c -k --sequesterRsrc --keepParent CaptureView.app CaptureView.zip

codesign --verify --deep --strict CaptureView.app && echo "signature intact"
echo
echo "Archive: $(pwd)/CaptureView.zip  ($(du -h CaptureView.zip | cut -f1))"
echo "Slices: $(lipo -archs CaptureView.app/Contents/MacOS/CaptureView)"
echo
echo "On the other Mac (macOS 15 or newer required):"
echo "  1. Unpack and move CaptureView.app to /Applications"
echo "  2. Clear the quarantine flag, or Gatekeeper will call the app damaged:"
echo "       xattr -dr com.apple.quarantine /Applications/CaptureView.app"
echo "  3. Open it. Allow camera and microphone access."
