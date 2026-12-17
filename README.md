# SoftVol for Scarlett Solo

A small macOS menu bar app that adds a **software volume control** (slider, mute, and optionally the
keyboard volume keys) to audio played through a **Focusrite Scarlett Solo (3rd Gen)**.

> Not affiliated with, endorsed by, or supported by Focusrite. "Focusrite" and "Scarlett" are
> trademarks of their owners and are used here only to describe compatible hardware.

## Why

The Scarlett Solo 3rd Gen (USB ID `1235:8211`) sets its output level only with its **analog monitor
knob**. Over USB it exposes no volume or mute control to macOS, so:

* the Sound settings and Control Center volume sliders are greyed out, and
* the keyboard volume keys do nothing.

This app lowers the volume **digitally**, before the audio reaches the interface.

## How it works

```
apps ─▶ Scarlett output stream ─ Core Audio process tap (.muted) ─▶ private aggregate device (tap only)
     ─▶ tap IOProc ─▶ lock-free ring buffer ─▶ output-only audio unit on the Scarlett (input disabled)
     ─▶ samples × gain (0…1, never above 1); silence whenever no audio is available
```

* A **process tap** (macOS 14.2+ API) captures only the audio headed for the Scarlett's output
  stream. While the tap exists it **mutes** that direct path. The app's own process is excluded
  from the tap, so its output isn't captured again.
* The tap is read through a **private aggregate device that contains only the tap**. No hardware
  input stream is opened, so **no Microphone permission is needed**.
* The turned-down audio is played through a normal **output-only** audio unit on the Scarlett.
* No driver or system extension is installed. The system default output device is never changed.
* **Gain:** a dB taper (100% = 0 dB, 50% = −25 dB, 0 = silence) in 16 steps, or 64 steps with
  Shift+Option on the volume keys. Gain changes are ramped to avoid clicks. **It can only make the sound
  quieter.** The loudest output equals what the hardware knob produces with the app off.
* **Restarts are make-before-break:** on wake, a sample-rate change or a device switch, a new tap is
  created before the old one is removed, so the full-level direct path isn't exposed. A failed
  restart keeps the old session running.
* **Fail-quiet:** if the tap stalls, the buffer underruns or the format is unexpected, the output
  is silence. It is never unattenuated audio.

## Requirements

* macOS 15 or later on **Apple silicon** (`build.sh` builds arm64 only; Intel is untested)
* Xcode Command Line Tools (`xcode-select --install`). No other dependencies and no package manager.
* A Focusrite Scarlett Solo 3rd Gen. The app only acts on a USB device whose Core Audio UID starts with
  `AppleUSBAudioEngine:Focusrite:` and whose name contains "Scarlett Solo". All other devices are ignored.

## Build

```sh
./build.sh test                        # unit tests (pure logic, no audio hardware touched)
./build.sh app                         # builds build/ScarlettVolume.app, ad-hoc signed
BUILD_DIR=build-next ./build.sh app    # build to another folder (refuses to overwrite a running copy)
./build.sh probe                       # build, then print a read-only hardware report
open build/ScarlettVolume.app
```

The app is **ad-hoc signed**. Each rebuild changes the signature, so macOS may ask for its
permissions again. The app is not notarized. If you copy a build to another Mac, Gatekeeper will block it;
building from source on the target Mac avoids that.

## Use

1. **Turn the Scarlett's knob down first.** Turning control off, quitting, logging out or a crash
   returns audio to full knob level.
2. Launch the app. It appears only as a menu bar icon (a speaker with an exclamation badge while
   control is off). On first launch, **control is off** and nothing changes.
3. Choose **Control Scarlett Volume**. macOS asks for **System Audio Recording**: allow it.
4. Use the slider and **Mute** in the menu.
5. Optional: choose **Use Keyboard Volume Keys** and grant **Accessibility** in System Settings. The
   app only takes over the keys while control is on **and** the Scarlett is the default output.
   Otherwise macOS handles them as usual.
6. **Diagnostics…** shows tap and output callbacks, the input peak, buffering, underruns,
   overflows and resyncs.

Settings (level, mute, control on/off) are saved. If control was on when the app quit, it
**resumes automatically at the saved level** the next time the app launches.

To start it at login, add the app in System Settings › General › Login Items & Extensions.

## Permissions

| Feature | macOS permission | When it's requested |
|---|---|---|
| Volume control | System Audio Recording | The first time you turn on control |
| Volume keys | Accessibility | Only when you turn on the volume keys |
| none | Microphone: not needed. Decline if asked. | — |

Audio is processed in memory only. Nothing is recorded, saved or sent anywhere.

## What has been tested

* **Unit tests (92):** volume curve, volume-key decoding, USB ID mapping, the ring buffer (including a
  two-thread stress test), playout (priming, underrun, overflow, resync, gain clamping, fade-in),
  and the make-before-break session handover.
* **One live test** on Apple silicon, macOS 27.3, Scarlett Solo 3rd Gen (firmware `bcdDevice 0x0645`)
  at 48 kHz, with System Audio Recording allowed and Microphone **declined**:
  playback works through the app, the slider attenuates, and mute/unmute work.

**Not yet tested on hardware:** the volume keys and on-screen display, sample-rate changes,
sleep/wake, unplug/replug, long playback sessions (clock drift), launching at login, macOS versions
other than 27.3, Intel Macs, and other Scarlett models or firmware.

## Known limitations and audio-safety notes

* **Full knob level when not in control.** Turning control off, quitting, logging out, shutting
  down or a crash all remove the tap. Audio then plays at the hardware knob level. The same applies
  at login before the app starts, and for a moment after the Scarlett is plugged back in.
  Keep the knob at a level you'd accept at full volume.
* **Silence as the failure mode.** If System Audio Recording is denied or the tap doesn't deliver
  audio, playback to the Scarlett is **silent** while control is on. Turn control off to recover.
  macOS offers no public API to check this permission ahead of time, so use Diagnostics.
* **Latency:** about 30–45 ms is added (buffer priming plus device buffers). That's fine for music and
  usually fine for video, but not suitable for tracking or monitoring in a DAW.
* **Clock:** the tap-only aggregate device has no explicit clock device. A single live test
  showed no audible problem, but long-term drift is unverified. If Diagnostics shows underruns
  or resyncs climbing steadily, please report it.
* Direct Monitor and input monitoring happen in the interface hardware and aren't affected.
* Apps that take exclusive ("hog mode") access to the Scarlett bypass the tap.
* The system volume sliders remain greyed out; use the menu bar slider.
* **Privacy when reporting issues:** Diagnostics and `--probe` output include your device's USB serial
  number (in the Core Audio UID). Redact it before pasting into a public issue.

## Project layout

```
Sources/Core/   hardware-independent logic, unit-tested:
                VolumeCurve, MediaKeyDecoder, ScarlettModel (USB IDs), AudioRingBuffer,
                PlayoutController/PlayoutPolicy, SessionSwitcher (make-before-break)
Sources/App/    VolumeEngine (tap, aggregate, IOProc, output unit), KeyInterceptor (event tap),
                VolumeHUD, AppDelegate (menu bar), Probe (read-only report), CoreAudioSupport
Tests/main.swift  dependency-free test runner (the Command Line Tools ship without XCTest)
Resources/Info.plist
build.sh
```

USB product IDs follow the Linux kernel's Scarlett mixer driver (`sound/usb/mixer_scarlett2.c`).
Only the factual IDs are used; no code is taken from it.

## License

MIT. See [LICENSE](LICENSE).
