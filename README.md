<p align="center">
  <img src="app/icon/AppIcon-preview.png" width="160" alt="UA-25 Driver icon">
</p>

# Edirol-UA25-macOS (UA25-Native)

A native (Apple Silicon and Intel) macOS driver for the **Roland/EDIROL UA-25 in ADVANCE
mode**: 24-bit, 44.1/48/96 kHz, MIDI, hardware input pass-through, and Roland's
"Driver Settings" (buffer size, recording margin, recording timing). It does what
Roland's abandoned 2013 OS X 10.9 driver did, rebuilt on current, supported macOS
APIs. Nothing runs in the kernel.

| Roland 1.0.1 (dead) | UA25-Native |
|---|---|
| `RDUSB0074Dev.kext` (IOAudioFamily + IOUSBFamily, x86_64) | `UA25.driver` — CoreAudio **AudioServerPlugIn** (user space, inside coreaudiod) using **IOUSBHost** isochronous pipes |
| `RDUSB0074Midi.plugin` + kext user client | `UA25MIDI.plugin` — CoreMIDI driver using IOUSBHost bulk pipes |
| `RDUSB0074Pref.prefPane` + `RDUSB0074Setupd` StartupItem | `ua25ctl` — same settings, stored by coreaudiod; **changes apply immediately** (no app restart) |
| — | `ua25tool` — bench tool that drives the hardware directly, for verification and calibration |

All binaries are universal (arm64 + x86_64) and need macOS 11 or later. No kext, no
reduced security, no SIP changes. Licence: MIT.

How the protocol was recovered, with every constant traced to Roland's binaries:
[`docs/PROTOCOL.md`](docs/PROTOCOL.md).

## Advance Mode

The UA-25 has a rear-panel ADVANCE switch that chooses between two ways of working. With it
off, the unit is a standard class-compliant device that any OS can use without a driver, but
Roland limited that mode to 16-bit at 44.1 kHz only, ignoring the sample-rate switch, with no
MIDI. With it on, the unit needs Roland's own driver and runs as Roland intended: 24-bit audio
at 44.1, 48 or 96 kHz, working MIDI IN/OUT, and low-latency driver settings. Roland's manual
recommended this mode for serious recording, describing it as giving high quality and stable
timing, and steered users of ASIO, MIDI and 24-bit software towards it. Roland's last Mac
driver for ADVANCE mode was 1.0.1 for OS X 10.9, and it no longer loads on modern macOS,
which left the switch useless on current Macs. This project brings it back.

## Install (no Terminal needed)

1. **[Download UA-25-Driver.pkg](https://github.com/Sumilator/Edirol-UA25-macOS/releases/latest/download/UA-25-Driver.pkg)** and double-click it.
2. The installer isn't signed with an Apple Developer ID, so the first time macOS says it
   can't verify it. Click **Done**, open **System Settings → Privacy & Security**, scroll down
   and click **Open Anyway** next to UA-25-Driver.pkg, then enter your password.
3. Follow the installer. When it's finished, set the **ADVANCE** switch on the back of the
   UA-25 to on and plug it in (or unplug and reconnect it).
4. Choose **UA-25** as the input and output in your music app or in System Settings → Sound.
   **UA-25 Driver Settings** is in Applications.

To remove it, run [UA-25-Driver-Uninstall.pkg](https://github.com/Sumilator/Edirol-UA25-macOS/releases/latest/download/UA-25-Driver-Uninstall.pkg) the same way.
Universal (Apple Silicon and Intel), macOS 11 or later. Building from source is below.

## Status

Working on real hardware: UA-25 firmware 1.07 on an M1 MacBook Pro (macOS 15.8),
tested November 2026.

| | Result |
|---|---|
| Audio, 24-bit / 48 kHz (ADVANCE mode) | Stable in a heavy Reaper session (VST/AU synth, many plugins): 0 USB errors, 0 resyncs |
| Latency calibration | Measured round trip 152–153 frames at 48 kHz, matching Roland's own delay model to the sample |
| Default buffer (7 ms) | Clean in standard mode. Low-latency mode at 7 ms: about 15 ms driver output latency |
| MIDI IN / OUT | Working (OUT→IN loopback; notes, velocities, aftertouch) |
| Input pass-through (vendor request 0x40/0x02) | Verified: controls the hardware direct monitor from the computer |
| 44.1 / 96 kHz | Should work (rate is read from the descriptors) but not yet tested |
| Intel Macs | Universal build; not yet tested on Intel hardware |

Things that matter in practice:

- **Memory pressure causes dropouts.** On an 8 GB Mac with a big browser session open, the
  system stalled user-space threads for 40–80 ms. Low-latency mode's 100 ms queue rides out
  most of that, but keeping memory pressure green is the real fix.
- **Don't combine direct monitoring with a loopback cable.** The monitor switch (or
  pass-through) plus an OUT→IN cable is a hardware feedback loop, and it sounds like clicks.
- If you hear clicks, check **Late ring accesses** in the settings app or `ua25ctl`. If it
  climbs, raise the Audio Buffer Size one step.

## Build

```sh
xcode-select --install          # if needed
make                            # -> build/UA25.driver, UA25MIDI.plugin, ua25tool, ua25ctl
make test                       # core unit tests
```

Binaries are ad-hoc signed, which is enough for local use on Apple Silicon. To sign with
your own identity: `make SIGN="Apple Development: you@example.com (TEAMID)"`.

## Bring-up on the bench (do these in order)

The UA-25 must be in **ADVANCE** mode (switch on, then replug). With ADVANCE off it shows
up as 0582:0073, which macOS already supports (16-bit / 44.1 kHz, no MIDI).

1. **Descriptors and configuration:** `build/ua25tool info`
   - It should report `0582:0074`, playback IF0 / capture IF1 with an iso endpoint each,
     the rate read from the FORMAT_TYPE descriptor, and MIDI IF2 with bulk OUT and interrupt IN.
   - Note whether it says it had to send SET_CONFIGURATION. That tells us whether macOS
     leaves this vendor-class device unconfigured.
   - Please send me the raw descriptor dump. It confirms the parser against the real
     device.
2. **Streaming and clock:** `build/ua25tool stats 30`
   - Capture packet counts should sit at 44/45 (44.1 k), 48 (48 k) or 96 (96 k), with no
     errors or resyncs, and the measured rate within about ±50 ppm of nominal.
   - Run it once more with `--implicit` (mirror capture packet sizes instead of Roland's
     nominal pattern) and compare.
   - `slack` is how many ms the queue stayed ahead of the bus at worst. Tune the queue with
     `--out K LEAD` (K ms per playback transfer, kept LEAD ms ahead by the real-time feeder;
     default 2 8) and `--in K N` (capture: N transfers of K ms; default 4 8).
     The smallest values that give zero resyncs over a few minutes set the CoreAudio
     driver's defaults.
3. **Playback:** `build/ua25tool tone 10 1000 -20`. You should hear a clean 1 kHz tone on
   both outputs. With an audio analyser, this is the place to check THD+N and level,
   before CoreAudio is involved at all.
4. **Capture:** `build/ua25tool record test.wav 10`, then inspect the 24-bit file.
5. **Round-trip latency:** loop OUTPUT → INPUT with a cable, then run
   `build/ua25tool loopback`. It prints the measured round trip next to Roland's latency
   model, and the Recording Timing value that would align them.
6. **Pass-through (vendor request 0x40/0x02):**
   `build/ua25tool thru both on` / `... off`, with a source on the inputs. This confirms
   the "pass-through = hardware monitoring" reading of Roland's control. If the request
   fails through the interface, the tool retries through the device object and says
   which one worked.
7. **MIDI:** `build/ua25tool midi-monitor`, and `build/ua25tool midi-send 90 3c 64` then
   `... 80 3c 00`.

Then install the drivers: `sudo make install`. This restarts coreaudiod and the MIDI
server.

8. In **Audio MIDI Setup**, the device appears as **"UA-25 44.1kHz"** (named after the
   rate switch, like Roland's). Play and record through it. Watch the log while you do:
   `log stream --predicate 'subsystem == "com.sumilator.ua25"'`
9. Run `ua25ctl` to show the settings and live stream counters (errors, resyncs, clock
   jumps).

`ua25tool` and the installed driver both need exclusive use of the interfaces. Quit
audio apps, or `sudo make uninstall`, before using the tool once the driver is installed.

## Driver settings

**UA-25 Driver Settings** (installed to /Applications) is a stand-alone version of Roland's
"Driver Settings" preference pane: Audio Buffer Size, Recording Margin, Recording Timing,
Default / Revert / Apply, plus input pass-through L/R, the experimental low-latency mode and
live stream counters. The same settings are available from the command line:

| Command | Roland panel item | Range (default) |
|---|---|---|
| `ua25ctl buffer 0-8` or `ua25ctl buffer 5.5ms` | Audio Buffer Size | 1, 1.5, 2, 3, 4, 5.5, **7**, 10, 15 ms |
| `ua25ctl margin N` | Recording Margin | 0–64 (**2**) |
| `ua25ctl timing N` | Recording Timing | −999…+999 samples (**0**) |
| `ua25ctl thru left/right/both on/off` | (Audio MIDI Setup "Thru" in Roland's driver) | off |
| `ua25ctl lowlatency on/off` | (new) experimental late-fill playback | off |
| `ua25ctl defaults` | Default button | |

The output volume and mute are software controls, as in Roland's driver, so the Mac's
volume keys work.

## How it works (short)

- **Device discovery:** an IOKit notification on 0582:0074. If the device is unconfigured,
  the driver sends SET_CONFIGURATION(1), but never reconfigures a device that's already
  configured, because other processes may have its interfaces open.
- **Streaming:** IF0 and IF1 at alt 1, one 1 ms packet per transfer, playback started
  first. The UA-25's playback endpoint is adaptive, so packets follow **Roland's nominal
  pattern** (44 ×9 + 45 per 10 ms at 44.1 k). Implicit feedback (mirroring capture sizes)
  can be forced with `ua25tool --implicit` for comparison.
- **Timing:** each capture packet gives a (sample position, host time) pair. The host
  time comes from the controller's frame counter on every packet, so it can't drift
  against the USB clock. A phase-locked estimator turns those pairs into CoreAudio zero
  timestamps (period 16384 frames). In tests the phase error stays under about 130 µs
  with 1 ms of reading jitter and the two clocks 80 ppm apart.
- **Latency reporting:** Roland's calibrated converter delays (`m_usecHd`) plus the
  driver's own queue depth. Recording Margin and Timing act as they did in Roland's
  driver, and `ua25tool loopback` measures the real figure.
- **MIDI:** IF2 alt 1, bulk OUT and interrupt IN, standard USB-MIDI 1.0 4-byte event packets.

## Layout

```
common/ua25_core.h     platform-independent: descriptors, S24, scheduler, clock, USB-MIDI
common/UA25USB.*       IOUSBHost: discovery, configuration, isochronous engine, MIDI port
hal/                   CoreAudio AudioServerPlugIn (UA25.driver)
midi/                  CoreMIDI driver (UA25MIDI.plugin)
tool/ua25tool.mm       bench/diagnostic tool
ctl/ua25ctl.cpp        driver settings CLI
app/                   UA-25 Driver Settings app (replacement for Roland's prefpane)
app/icon/              app icon: photo of the author's UA-25 + UA25-title.svg lettering
                       (scripts/make_photo_icon.py, scripts/make_title_art.py); AppIcon.svg = drawn alternative
pkg/                   installer packages (make pkg) and the GitHub release workflow
tests/core_tests.cpp   unit tests (run anywhere)
docs/PROTOCOL.md       reverse-engineering notes
```

## Known limits / to do

- Sleep/wake: tested on 0.1.22. Audio and MIDI resume by themselves after sleeping
  mid-stream, and unplugging while playing leaves no CPU load behind.
- **One UA-25 at a time.** The first unit connected is used; a second one in ADVANCE mode is
  ignored until the first is unplugged and it is replugged. Until multi-unit support lands,
  switch the second unit's ADVANCE off (macOS's built-in class-compliant driver: 16-bit,
  44.1 kHz only, no MIDI) and combine the two in an Aggregate Device in Audio MIDI Setup with
  Drift Correction on. The ADVANCE unit must then also run at 44.1 kHz.
- At 96 kHz Roland's code also handles a play-only or record-only descriptor set
  ("96kHz PLAY / REC"). This driver does too (it publishes only the streams that exist),
  but that path is untested.

## Planned: multiple UA-25s — beta testers wanted

Support for several UA-25s at once is planned: one audio device and one MIDI port per unit,
each with a stable name so your DAW remembers which is which, and a unit picker in
UA-25 Driver Settings. It won't be released until it has been tested on real hardware.

**If you have two or more UA-25s and would like to help test, please
[open an issue](https://github.com/Sumilator/Edirol-UA25-macOS/issues/new?title=Beta%20tester%3A%20multiple%20UA-25s)**
saying how many units you have, your Mac model and macOS version, and whether they have
the same firmware (System Information → USB → UA-25 → **Version**).

Reports are also welcome from anyone running the driver on an **Intel Mac**, or at
**44.1 kHz or 96 kHz** — those haven't been tested yet.

## Credits

Protocol facts were cross-checked against the Linux `snd-usb-audio` UA-25 quirk
(Clemens Ladisch et al.). Roland's driver binaries are not included here and no Roland
code is reproduced.
