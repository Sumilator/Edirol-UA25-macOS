#!/bin/sh
# Install UA25-Native. Run from the project root after `make` (sudo make install).
set -e
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
cd "$(dirname "$0")/.."

# Roland's old driver must not be present (it can't load on modern macOS anyway).
for p in /Library/Extensions/RDUSB0074Dev.kext /System/Library/Extensions/RDUSB0074Dev.kext \
         "/Library/Audio/MIDI Drivers/RDUSB0074Midi.plugin" /Library/PreferencePanes/RDUSB0074Pref.prefPane \
         /Library/StartupItems/RDUSB0074Startup; do
  [ -e "$p" ] && echo "note: Roland driver component still installed: $p (remove it with Roland's Uninstaller or by hand)"
done

install -d /Library/Audio/Plug-Ins/HAL "/Library/Audio/MIDI Drivers" /usr/local/bin
rm -rf /Library/Audio/Plug-Ins/HAL/UA25.driver "/Library/Audio/MIDI Drivers/UA25MIDI.plugin"
cp -R build/UA25.driver /Library/Audio/Plug-Ins/HAL/
cp -R build/UA25MIDI.plugin "/Library/Audio/MIDI Drivers/"
install -m 755 build/ua25tool build/ua25ctl /usr/local/bin/
chown -R root:wheel /Library/Audio/Plug-Ins/HAL/UA25.driver "/Library/Audio/MIDI Drivers/UA25MIDI.plugin"

echo "restarting coreaudiod and the MIDI server..."
launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod || true
killall MIDIServer 2>/dev/null || true
echo "done. Logs:  log stream --predicate 'subsystem == \"com.sumilator.ua25\"'"
