#!/bin/sh
set -e
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
rm -rf /Library/Audio/Plug-Ins/HAL/UA25.driver "/Library/Audio/MIDI Drivers/UA25MIDI.plugin"
rm -f /usr/local/bin/ua25tool /usr/local/bin/ua25ctl
launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod || true
killall MIDIServer 2>/dev/null || true
echo "UA25-Native removed."
