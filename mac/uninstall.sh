#!/bin/sh
set -eu
label=com.ladoger.midi-epiano
service="gui/$(id -u)/$label"
if launchctl print "$service" >/dev/null 2>&1; then
    launchctl bootout "$service"
fi
rm -f "$HOME/Library/LaunchAgents/$label.plist" "$HOME/.local/bin/midi-epiano"
