#!/bin/bash
# Collects everything needed for diagnosis in one command.
# Before running: open CaptureView and let it run for about ten seconds.
cd "$(dirname "$0")"

echo "=============== SYSTEM ==============="
sw_vers
sysctl -n machdep.cpu.brand_string 2>/dev/null

echo
echo "=============== PLAYER LOG ==============="
# The log restarts on every launch, so its head is the current session.
if [ -f ~/Library/Logs/CaptureView.log ]; then
    head -16 ~/Library/Logs/CaptureView.log
    echo "  ..."
    tail -5 ~/Library/Logs/CaptureView.log
else
    echo "no log yet - the app has not been launched"
fi

echo
echo "=============== SETTINGS ==============="
defaults read local.captureview 2>/dev/null || echo "no settings stored, all defaults"

echo
echo "=============== CARD ON USB ==============="
system_profiler SPUSBDataType 2>/dev/null | grep -i -A 6 "c1-2" || echo "card not found in the USB tree"

echo
echo "=============== CAMERAS AND AUDIO ==============="
system_profiler SPCameraDataType 2>/dev/null | grep -A 2 "C1-2"
system_profiler SPAudioDataType 2>/dev/null | grep -A 4 "C1-2"

echo
echo "=============== DISPLAYS ==============="
system_profiler SPDisplaysDataType 2>/dev/null | grep -E "Resolution:|UI Looks like|Main Display"

echo
echo "=============== CARD FORMATS ==============="
swift tools/formats.swift 2>&1 | grep -v WARNING
