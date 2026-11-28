#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -whole-module-optimization -module-cache-path "${TMPDIR:-/tmp}/midi-epiano-module-cache" \
    Voices.swift MIDI.swift main.swift -o build/midi-epiano
