# Roland/EDIROL UA-25 — "Advanced" mode USB protocol

Recovered from Roland's last macOS driver, **UA-25 Driver 1.0.1 for OS X 10.9**
(`ua25_mx9d_v101`, `UA25_USBDriver109.pkg`, built Nov 2013, Xcode 5.0.1, 10.9 SDK),
by disassembly of the shipped binaries. They were not stripped, so the C++ class and
method names survive. The results were cross-checked against the Linux `snd-usb-audio`
quirk for 0582:0074 (`sound/usb/quirks-table.h`, `quirks.c:create_uaxx_quirk`,
`implicit.c`).

No Roland code is reproduced in this project. This document describes behaviour only.

## 1. What Roland shipped

| Component | Installed to | Binary | Role |
|---|---|---|---|
| `RDUSB0074Dev.kext` | /System/Library/Extensions | x86_64 kext, IOAudioFamily + IOUSBFamily | Audio engine (isoc streaming), USB MIDI bulk pipes, user client for MIDI & control panel |
| `RDUSB0074Midi.plugin` | /Library/Audio/MIDI Drivers | i386/x86_64 CoreMIDI driver (CFPlugIn) | Converts CoreMIDI packets ⇄ USB-MIDI 4-byte events, talks to kext user client |
| `RDUSB0074Pref.prefPane` | /Library/PreferencePanes | i386/x86_64 prefpane | "Driver Settings": Audio Buffer Size, Recording Margin, Recording Timing |
| `RDUSB0074Startup` / `RDUSB0074Setupd` | /Library/StartupItems | x86_64 daemon | Pushes the saved settings (CFPreferences, any user/current host) into the kext at boot/hotplug |

Why none of it runs on modern macOS:

- It's an **IOAudioFamily kext**. IOAudioFamily kexts are deprecated, and Apple Silicon
  can't load x86_64 kexts at all.
- It uses the **old IOUSBFamily** API (`IOUSBLowLatencyIsocFrame`, IOUSBInterface
  vtables), which was replaced by IOUSBHostFamily in 10.11.
- StartupItems and prefpanes no longer exist.

The kext matches `IOUSBDevice` with `idVendor=1410 (0x0582)` and `idProduct=116 (0x0074)`.

## 2. Device identity and modes

| Front-panel ADVANCE switch | USB ID | Behaviour |
|---|---|---|
| OFF | 0582:**0073** | Standard USB Audio Class 1 — 16-bit, 44.1 kHz, no MIDI. macOS drives this natively. |
| ON | 0582:**0074** | Vendor-specific interfaces (class 0xFF): 24-bit, 44.1/48/96 kHz, plus MIDI. **Needs a driver**; this project. |

The **sample rate is selected by the hardware switch**, not by the host. Roland's driver
never sends a rate request. It reads the rate out of the descriptors and names the device
after it, e.g. `UA-25 44.1kHz` (strings `32kHz … 192kHz`, `96kHz PLAY`, `96kHz REC`; the
higher rates and the PLAY/REC variants come from Roland's shared codebase). When the rate
switch changes, the device re-enumerates.

## 3. Interfaces (configuration 1)

Each interface has alt 0 (zero bandwidth) and alt 1 (active). Roland's
`CPropsMidi::mAltsetComb` table is all `1`, so the driver always selects **alt 1**.

| IF | Class | Alt 1 endpoints | Use |
|---|---|---|---|
| 0 | 0xFF | 1 × isochronous OUT | Playback |
| 1 | 0xFF | 1 × isochronous IN | Capture |
| 2 | 0xFF | bulk OUT 0x03 + **interrupt** IN 0x84 (32 B, 1 ms) | MIDI (1 cable each way). Alt 0 has bulk OUT + bulk IN; alt 1 changes IN to interrupt. |

Roland's `CkDscLeastInfo::GetIFInfo(conf, ifNum, alt=1, …)` parses each audio interface
like this:

1. Find the interface descriptor (type 0x04) with the given `bInterfaceNumber` and
   `bAlternateSetting == 1`.
2. Inside it, find a **class-specific descriptor `0x24`, subtype `0x02`, bLength `0x0B`**.
   This is a UAC1 FORMAT_TYPE_I descriptor with a single discrete rate, even though the
   interface is vendor class. Read the **sample rate from bytes 8–10** (`tSamFreq[0]`,
   24-bit little-endian).
3. Find the endpoint (0x05). Direction is bit 7 of `bEndpointAddress`, and it must be
   isochronous (`bmAttributes & 3 == 1`). Read `wMaxPacketSize`.

Linux guesses the rate from `wMaxPacketSize` instead: 0x120 → 44.1k, 0x138/0x140 → 48k,
0x258/0x260 → 96k. This project uses the descriptor, with the packet-size table as a
fallback.

### Measured on real hardware (fw 1.07, rate switch at 48 kHz, 2026-11-21)

- `bDeviceClass = 0xFF`, one configuration. **macOS leaves the device unconfigured**: no
  `kUSBCurrentConfiguration`, and System Information shows no "Current Required"
  until SET_CONFIGURATION(1). bMaxPower is 0xF0 (480 mA).
- Playback EP 0x01: `bmAttributes 0x09` = isochronous, **adaptive**, wMaxPacketSize 320.
- Capture EP 0x82: `bmAttributes 0x05` = isochronous, **async**, wMaxPacketSize 320.
- Both alt 1 interfaces carry `24 01` (AS_GENERAL), `24 02` FORMAT_TYPE with
  `tSamFreq = 0x00BB80` (48000), 2 ch / 3-byte / 24-bit, and a `25 01` CS endpoint
  descriptor.

## 4. Audio stream format

- **Stereo, 24-bit signed, packed little-endian (S24_3LE), 6 bytes per frame**, both
  directions. Confirmed from `ConvertIn` / `ClipOut`, which also contain a 32-bit path
  used by other models.
- Full-speed USB, 1 packet per 1 ms frame.
- Output clipping in `ClipOut`: float × 2³¹, clamp, then `>> 8` to 24 bits.

### Packet sizing (Roland's scheduler)

`CkWaveIo::AltRunSub` runs a **nominal-rate scheduler**. Each 1 ms frame gets
`base = rate / 1000` frames, plus an accumulator that adds `rate % 1000` each frame; when
it passes 999, that frame gets one extra frame and the accumulator drops by 1000. So
44.1 kHz gives `44 ×9, 45 ×1` per 10 ms, 48 kHz gives 48 every frame, and 96 kHz gives 96.

`CkWaveIo::SendNext(n)` then queues **one capture request and one playback request
covering the same n frames**. `CkWoRing::SendWo(n)` spreads `n` evenly over the packets
of the transfer: `size[i] = (floor((i+1)·n/P) − floor(i·n/P)) × 6`.

The real descriptors show the **playback endpoint is adaptive**: the UA-25 recovers its
clock from the host's data rate. So nominal sizing is the correct scheme, as Roland does.
Linux's Roland implicit-feedback rule (`implicit.c`) only applies when playback is async,
so it doesn't trigger for the UA-25 either. This project uses **nominal sizing** by
default (`Sizing::Auto`), with implicit feedback available as an option
(`ua25tool --implicit`) for comparison. Roland always runs both directions together, as does Linux ("always
full-duplex").

## 5. Vendor control request: input pass-through (hardware monitoring)

Roland's IOAudio control handler `CcHandler` issues **one vendor request**:

```
bmRequestType = 0x40   (vendor, host→device, recipient device)
bRequest      = 0x02
wValue        = selector | (enable ? 0x8000 : 0)
wIndex        = 0
wLength       = 0
```

| Control ID | Created as | Selector | Effect |
|---|---|---|---|
| 1 | IOAudioLevelControl, output, 'vlme', 0…65535 | — | **software** output volume (applied in ClipOut) |
| 2 | IOAudioToggleControl, output, 'mute' | — | **software** output mute |
| 3 | (handled, not created for UA-25) | 0 | both channels? |
| 4 | IOAudioToggleControl 'mute', usage **'pass'**, channel 1 "Left" | 1 | Left input pass-through |
| 5 | IOAudioToggleControl 'mute', usage **'pass'**, channel 2 "Right" | 2 | Right input pass-through |

For IDs 4 and 5 the control value is a *mute* (1 = muted). The driver sends `0x8000|sel`
when the value is 0 (pass-through enabled) and `sel` when it is 1. Both are created muted,
i.e. pass-through **off**.

**Verified on hardware (2026-11-22, fw 1.07):** with the front-panel monitor switch *off*
direct, `0x8001`/`0x8002` route the inputs to the outputs and headphones (hardware direct
monitoring under host control), and `0x0001`/`0x0002` turn that off.

## 6. MIDI

- Interface 2 alt 1: bulk OUT 0x03 and **interrupt IN 0x84** (bInterval 1).
- Measured: the first message sent immediately after SET_INTERFACE(IF2, alt 1) is
  dropped; everything after it is reliable (OUT→IN loopback, 9/10 then 4/5, with only the
  first missing). The driver waits 50 ms after opening the port.
- Payload is **standard USB-MIDI 1.0 event packets**: 4 bytes,
  `header = (cable << 4) | CIN`. Roland's `CCvMidiOut::Voice3` writes `status>>4 | cable`,
  `Com2` writes CIN 0x2, and SysEx uses CIN 0x4/0x5/0x6/0x7. This matches Linux's
  `QUIRK_MIDI_FIXED_ENDPOINT` with 1 in / 1 out cable.
- The prefpane has a "MIDI IN LIGHT" checkbox, but its handler
  (`MIDIInLightCheckBox::Change`) is an **empty stub** in this build. The UA-25 doesn't
  use it.

## 7. Driver settings (prefpane) and latency model

Settings structure (`CUserProps`), as used by `CkWaveIo::SetUserProps` /
`SetEngineValues`:

| UI | Range | Default | Meaning |
|---|---|---|---|
| Audio Buffer Size | slider, 9 steps → `m_usecEngineOfs` = 1, 1.5, 2, 3, 4, 5.5, 7, 10, 15 ms | step 4 (4 ms) | IOAudio *sample offset* (= HAL safety offset), `rate × ofs / 1e6` |
| Recording Margin | 0 … 64 (stepper) | 2 | extra ms of capture buffering |
| Recording Timing | −999 … +999 samples | 0 | trims the reported input latency |

Hardware delay table `CHardDelayWave::m_usecHd` (rate, a, b):
`44100: 4313, −1000 · 48000: 4209, −1000 · 96000: 3552, −1000`.

Roland reports:

- output latency = `rate × (1100 + b) / 1e6` (≈ 100 µs)
- input latency = `(1 ms + RecMargin) × rate/1000 + rate × (a − 1100)/1e6 − RecTiming`

So Roland put almost the whole converter round-trip delay (≈ 4.3 ms at 44.1 k) on the
input side. `m_numPrePackets = 96` and `m_msecPacket = 1` set Roland's internal
pre-queue.

## 8. Things Roland did that we don't need

- Power management states, sleep/wake recovery (the readme says to replug after sleep).
- `/tmp/jp_co_roland_*_SF` FIFO between prefpane, daemon and kext.
- PPC work-arounds (`g_f__ppc__WorkAround_NoSetIF_at_Recover`).
