# Looprix

A small macOS menu-bar mixer for teaching music lessons over Zoom.

Looprix sends your voice mic, your instruments (audio inputs and AU software
instruments) and the sound playing on your Mac to Zoom through a single
virtual audio device, also named "Looprix", while you keep hearing your
instruments with low latency.

> Status: early and personal. It is built for one teacher's setup and is not
> yet signed or packaged. Expect rough edges.

## What it does

- **Voice mic → call**, through a chain of Apple's built-in Audio Units
  (reorderable, each can be bypassed, knobs work while sound is playing)
- **Instruments → call and your ears**: audio inputs and AU software
  instruments, monitored with a small buffer
- **Mac audio → call**, captured with a process tap (selected apps can be
  excluded)
- Global hotkeys: ⌃⌥V mutes the voice mic, ⌃⌥I toggles the software instrument
- Recovers by itself when a software instrument keeps overloading
  (e.g. after heavy memory pressure): it reloads the instrument
- Logs buffer underruns, overloads and recoveries to `~/Library/Logs/Looprix/`

## Requirements

- macOS 15 or later, Swift toolchain (Xcode or Command Line Tools)
- Xcode, to build the driver

## Build

```sh
./driver/build_driver.sh      # builds driver/build/Looprix.driver
./driver/install_local.sh     # installs it (admin password; restarts coreaudiod)
./build.sh                    # builds build/Looprix.app
```

Then pick **Looprix** as the microphone in Zoom.

## The Looprix driver

The virtual device is [BlackHole](https://github.com/ExistentialAudio/BlackHole)
0.7.1 by Existential Audio, built under a different name and identifiers.
See `driver/UPSTREAM.txt` for exactly what was changed. Looprix is not
affiliated with or endorsed by Existential Audio, and does not use the
BlackHole name or artwork in what it builds.

## License

GPL-3.0. See `LICENSE`. The bundled BlackHole source keeps its own notice in
`driver/BlackHole/LICENSE`.
