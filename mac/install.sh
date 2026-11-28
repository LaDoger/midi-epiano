#!/bin/sh
set -eu
mac=$(CDPATH= cd "$(dirname "$0")" && pwd -P)
"$mac/build.sh"

label=com.ladoger.midi-epiano
domain="gui/$(id -u)"
binary="$HOME/.local/bin/midi-epiano"
plist="$HOME/Library/LaunchAgents/$label.plist"
log="$HOME/Library/Logs/midi-epiano.log"
cartridges=$(CDPATH= cd "${MIDI_EPIANO_CARTRIDGES:-$mac/../cartridges}" && pwd -P)
mkdir -p "$(dirname "$binary")" "$(dirname "$plist")" "$(dirname "$log")"

temp=$(mktemp "${plist}.XXXXXX")
trap 'rm -f "$temp"' EXIT
cp "$mac/$label.plist" "$temp"
plutil -remove ProgramArguments.0 "$temp"
plutil -insert ProgramArguments.0 -string "$binary" "$temp"
plutil -replace EnvironmentVariables.MIDI_EPIANO_CARTRIDGES -string "$cartridges" "$temp"
plutil -replace StandardOutPath -string "$log" "$temp"
plutil -replace StandardErrorPath -string "$log" "$temp"
plutil -lint "$temp"

if launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl bootout "$domain/$label"
    # bootout returns before the old job is gone; bootstrapping too early fails with error 5.
    while launchctl print "$domain/$label" >/dev/null 2>&1; do sleep 0.2; done
fi
install -m 755 "$mac/build/midi-epiano" "$binary"
mv "$temp" "$plist"
launchctl bootstrap "$domain" "$plist"
