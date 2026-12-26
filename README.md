# Acouplet XM3

A menu bar app for Sony Bluetooth headphones, earbuds and speakers.

- Noise cancellation, ambient sound and voice focus.
- Battery levels, equalizer, DSEE and listening presets.
- Multipoint connections and audio-source selection.
- Touch controls, device settings and earbud fit tests where supported.
- Experimental LDAC playback.
- English and Turkish interfaces.

This fork is developed and tested with the WH-1000XM3. Other Sony models are
recognized, but not every feature is tested on them, and the available controls
depend on what each device supports.

## About this fork

This fork of [Acouplet](https://github.com/baglayan/acouplet) focuses on the
Sony WH-1000XM3, especially LDAC playback. It adds:

- Reconnecting the headphones during LDAC recovery instead of giving up.
- Handing audio back to the Mac right away when the headphones are switched
  off, and showing them as disconnected rather than as a control failure.
- Reopening the control link when the music volume stays unreadable.
- Running the LDAC sender with real-time scheduling, so playback holds up
  under CPU load.
- Restarting LDAC audio capture when it goes silent after a Core Audio
  overload while music is still playing.
- Keeping the headphone battery level that macOS shows up to date after an old
  reading expires.
- Keeping Acouplet running after an update is installed, instead of leaving it
  closed until the next login.
- Switching noise control modes on the WH-1000XM3, which acknowledged the
  previous command without applying it and left the controls locked.
- Setting the LDAC stream up again on the spot when the headphones abort it
  mid-setup, for example while macOS connects its own audio to them at the
  same moment, instead of disconnecting and reconnecting them.
- Applying the WH-1000XM3 equalizer to LDAC audio in Acouplet, since the
  headphones turn their own equalizer off for LDAC. The chosen preset or custom
  curve is put back on the headphones when LDAC stops.
- A graphic equalizer for LDAC on the WH-1000XM3, in the Equalizer window: up
  to 31 bands at any frequencies from 20 Hz to 20 kHz, a preamp, saved presets
  and a limiter that keeps boosts from clipping. It reads headphone
  measurements (`frequency,raw`), which it corrects towards a neutral sound, and
  AutoEq's GraphicEQ, ParametricEQ and FixedBandEQ files.
- Turning the sound down only as much as an equalizer boost needs. A treble
  boost no longer makes everything else quieter.
- Starting LDAC again right after stopping it without waiting for the
  headphone volume, by no longer asking the WH-1000XM3 for track details it
  never answers.
- No automatic updates, since the upstream update feed would replace this
  build.

Build it from source as described below.

## Getting started for users

Requires macOS 15.4 or later. Testing has primarily used Apple silicon and
macOS 27.2.

After downloading the release .dmg file, drag Acouplet to Applications,
open it, and allow Bluetooth access. Pair your device in
macOS Bluetooth settings first. If another headphone-control app is
running, close it before connecting through Acouplet.

LDAC currently requires a macOS administrator account. Enable the experimental
feature in "More Settings…". The app includes its audio driver installer; follow
the setup prompt and restart the Mac after installation. Restarting only the app
does not reload the driver.

When reporting a problem, you may open an issue on this repository.
Please include your device model, macOS version, app version
and steps to reproduce it.

## LDAC audio driver

LDAC uses an optional virtual audio output: a software device that macOS can send
sound to while Acouplet plays it through your headphones using LDAC. The driver
provides the output's timing and volume controls and coordinates Bluetooth
playback priority. Audio capture, LDAC encoding and transmission run in separate
Acouplet helper processes.

The driver is a Core Audio HAL plug-in, loaded by macOS into a sandboxed audio
service. All Acouplet code runs in user space; it installs no kernel extension
and does not replace Apple's Bluetooth driver. Installing it does not require
disabling System Integrity Protection or reducing startup security.

Administrator authorization is needed to install the plug-in in
`/Library/Audio/Plug-Ins/HAL/`. The driver is only needed for LDAC;
headphone controls and ordinary Bluetooth playback work without it.

To remove the driver, stop LDAC, then choose "Remove LDAC Audio Driver…" in
More Settings > General. Acouplet quits and opens macOS Installer for removal.
Restart the Mac afterward.

## Building from source

See [Development](NATIVE_MACOS.md) for build requirements, options and tests.

Sony product photographs are not included in the current source tree. They are
third-party artwork and are not covered by this project's MIT license. Source
builds use the included vector icons. An external photo catalog can be supplied
at build time.

## License

Built upon [Maadlou/xm5-control-macos](https://github.com/Maadlou/xm5-control-macos).
Application code is MIT-licensed. See [LICENSE](LICENSE) and
[third-party notices](THIRD-PARTY-NOTICES.md).

Acouplet is an independent project, not affiliated with Sony or Apple.
