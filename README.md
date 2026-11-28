# MIDI electric piano

Plug in a USB MIDI keyboard and it plays. No window. It starts when you log in, follows the keyboard being plugged and unplugged, and keeps sustain as the hold pedal.

Five presses of the same C, within about two seconds of each other and with no other note in between, move to the next sound. Those five notes still play. The next note is the new sound. One more cycle returns to the FM piano.

The rightmost key on a 25-key keyboard is always a C. The octave buttons do not send MIDI, so repeating any one C works, including a lower one. Mixing two different C's does not count.

## Sounds

These are community FM voices from Jean-Marc Desprez's SynprezFM banks, in `cartridges/`. They are not the Yamaha factory ROM. See `cartridges/CREDITS.md`.

| Order | Sound | File | Voice index | Level |
| --- | --- | --- | --- | --- |
| 1 | FM piano (`E.-PIANO`) | `SynprezFM_02.syx` | 23 | 0.60 |
| 2 | Synth bass (`BASS 1`) | `SynprezFM_20.syx` | 3 | 1.00 |
| 3 | Bells (`BELLS`) | `SynprezFM_24.syx` | 19 | 0.55 |
| 4 | Synth brass (`BRASS`) | `SynprezFM_04.syx` | 7 | 0.25 |
| 5 | Synth pad (`OB8 PAD`) | `SynprezFM_02.syx` | 4 | 0.75 |
| 6 | Synth lead (`LEAD SNYTH`) | `SynprezFM_08.syx` | 22 | 0.65 |
| 7 | Rhodes (`DL RHODES4`) | `SynprezFM_08.syx` | 0 | 0.60 |

Voice index is the patch inside that 32-voice bank, starting at 0. Level is the output gain. Several notes add up, and past full scale the top of the wave flattens into a crackle. These levels keep a six-note chord under that ceiling. The computer's speaker volume stays wherever it was set.

The FM piano is the only voice whose key-velocity curve is eased. The AKAI LPK25 mk2 has short keys and no velocity curve of its own, so a small change in force used to open the metallic layer. On that voice, operators 6, 4, and 2 go from velocity 6 to 3, and operators 3 and 1 go from 2 to 1. Operator 5 stays at 0. A hard hit still reaches the full voice. The cartridge file on disk is not modified.

Program change is ignored. On the LPK25 mk2, Function plus a Program Select key only recalls an arpeggiator setup stored in the keyboard. It does not send a program change.

## Linux

The running program is `linux/midi-epiano`. On this machine it is installed at `~/.local/bin/midi-epiano` and started by `linux/midi-epiano.service`.

It hosts Dexed through Carla and plays into the normal PipeWire session. Audio latency is requested only for that process (`PIPEWIRE_LATENCY=256/48000`). Install the unit with:

```sh
mkdir -p ~/.config/systemd/user ~/.local/bin
cp linux/midi-epiano ~/.local/bin/midi-epiano
chmod +x ~/.local/bin/midi-epiano
cp linux/midi-epiano.service ~/.config/systemd/user/midi-epiano.service
systemctl --user daemon-reload
systemctl --user enable --now midi-epiano.service
```

Dexed's own cartridge directory is also searched, at `~/.local/share/DigitalSuburban/Dexed/Cartridges/SynprezFM`. A checkout uses the `cartridges/` folder beside this repo first.

## Mac

Install the Dexed Audio Unit and the Xcode Command Line Tools. From this checkout, run:

```sh
mac/install.sh
```

The installer builds the host, copies it to `~/.local/bin/midi-epiano`, and starts a LaunchAgent that runs at login. It plays through the Mac’s default output. Keep the checkout’s `cartridges/` folder in place, or set `MIDI_EPIANO_CARTRIDGES` to another bank directory when running the installer.

Watch connections and sound changes with `tail -f ~/Library/Logs/midi-epiano.log`. Run `mac/uninstall.sh` to stop the host and remove the LaunchAgent and installed binary.
