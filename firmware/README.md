# Pendant firmware: tap to mute

A small change to the Omi CV1 pendant firmware, and a way to build and install it.

**Not tested on a pendant yet.** It compiles, and upstream's simulator runs it (see "Tested"). Read "Risk" before installing.

## What it changes

- One short tap on the button mutes the pendant. One more tap unmutes it. This works with no phone connected.
- The light shows it. Blue means recording. Red means muted.
- The pendant buzzes on each tap. A long buzz (0.3 s) means muted. A short buzz (0.1 s) means recording.
- Mute is saved on the pendant. It stays muted after a restart, a power-off or a flat battery.

Muted means the pendant sends no audio and stores no audio. The microphone chip stays powered, as in upstream's own mute.

Everything else is upstream's firmware:

- Hold the button for 3 seconds to power off.
- A double tap does nothing on the pendant. It is reported to the phone, as before.
- The phone still gets the same button messages. Mute is the same setting a phone can already read and write (`19B10015`).
- Brightness, blink timing and the green charging light are unchanged.

### The light

| Pendant state | Upstream | This firmware |
| --- | --- | --- |
| In use, off the charger | Blue if a phone is connected, red if not | Blue if recording, red if muted |
| Charging | Green, alternating with blue or red (phone connected or not) | Green, alternating with blue (recording) or red (muted) |
| Charged | Steady green | Steady green if recording. Green alternating with red if muted |
| Clock not set (no phone has connected since the settings were erased) | Blinking red | Blinking blue (recording) or blinking red (muted) |

Red is lit only while muted. Blue only tells you the pendant is not muted. It does not tell you that storage is healthy.

Battery: upstream already keeps one light on all the time, at the brightness set from the phone (default 50 %). This firmware lights the same lights for the same time, so the cost is the same.

## Base version

The patch is applied to upstream commit `1b1cfbf8254e683629575f50a6538696dade0bf0` of [BasedHardware/omi](https://github.com/BasedHardware/omi).

That is release 3.0.24 plus upstream's fix for a battery problem in 3.0.24: with a phone connected, 3.0.24 wrote to its storage card about four times a second. Upstream measured one pendant draining about 2.5 times faster than before. The fix changes three storage files and nothing else in the firmware.

The firmware still reports version `3.0.24`, so apps treat it as 3.0.24. The official Omi app will not offer to replace it until upstream releases something newer.

To build from a different upstream commit (for example the exact release, `2fd0a9d94f238b6c338d6c67aec1e77f783159d9`), run the workflow by hand and fill in `upstream_commit`. The same patch applies to both.

## Files

- `patches/0001-tap-to-mute.patch`: the firmware change. Three files.
- `patches/0002-sim-tap-to-mute.patch`: changes to upstream's simulator tests only. Not part of the firmware.
- `build.sh`: fetches the pinned upstream commit, applies the patches, builds, packages.
- `../.github/workflows/firmware.yml`: runs `build.sh` on GitHub.

## Build

On GitHub: push a change under `firmware/`, or run the workflow "Firmware (Omi CV1 tap-to-mute)" by hand. The run uploads `omi-cv1-tapmute-3.0.24.zip`. That file is what you install.

On a computer with git and Docker: `firmware/build.sh`. The file appears in `firmware/.build/out/`. The first build downloads about 1.5 GB.

## Install

There is no cable. The charger carries power only. The firmware goes over Bluetooth, with Nordic's free phone app.

Before you start:

- Copy your recordings off the pendant.
- Charge the pendant to at least half.
- Quit every other app that talks to the pendant, on the phone and on the Mac.

Steps:

1. Put `omi-cv1-tapmute-3.0.24.zip` on the phone, in the Files app. Do not unzip it.
2. Install **nRF Connect Device Manager** (by Nordic Semiconductor) from the App Store or Google Play.
3. Open it. Pick the pendant from the list. It is called "Omi" unless you renamed it.
4. Open the **Image** tab. Under Firmware Upgrade, tap **Select File** and pick the zip.
5. Tap **Start**. If it asks how, pick **Confirm only**. If it shows a switch called "Erase application settings", turn it off.
6. Wait for the upload to finish. It takes a few minutes. Keep the phone next to the pendant.
7. The pendant restarts by itself. Give it one minute.
8. Tap the button once. A long buzz and a red light mean the new firmware is running. Tap again for blue.

If the tap does nothing after the restart, the pendant kept its old firmware. See the next section.

## If the update does not take

Some pendants cannot be updated over Bluetooth at all, with this file or with upstream's own. They left the factory with a bootloader that misreads the uploaded file and deletes it. Upstream describes this in `omi/firmware/docs/cv1-manufacturing-and-field-recovery.md` and in issues #24100 and #26635. Pendants made with firmware 3.0.20 or 3.0.21 are the ones at risk.

On such a pendant the upload finishes, the pendant restarts, and it is still on the old firmware. Nothing is damaged. Do not keep retrying. The only fixes are a wired reflash of the bootloader (the pendant must be opened, and it needs an SWD programmer) or a replacement from Omi.

You cannot tell which bootloader a pendant has before trying.

## Go back to the official firmware

1. Download `Omi_CV1_OTA_v3.0.24.zip` from <https://github.com/BasedHardware/omi/releases/tag/Omi_CV1_v3.0.24>.
2. Install it the same way as above.

The bootloader refuses anything older than what is installed. This firmware is signed as 3.0.24, so official 3.0.24 or newer can replace it. Official 3.0.21 and older cannot, because those files are signed as version 0.0.0. That is the same one-way step as taking upstream's 3.0.24 update.

## Risk

- The bootloader does not keep the old firmware. If a new firmware installs but does not start, nothing switches back by itself.
- 3.0.24 has a safe mode for that case. After three failed starts in a row it starts in a small mode that only accepts a new firmware over Bluetooth. The light pulses red once a second. You can also force it: with the pendant on the charger, hold the button for 10 seconds while it powers on. Then install the official file as above.
- Safe mode cannot help if the firmware fails before it gets that far, or if the Bluetooth chip's own firmware is damaged. Then only a wired reflash helps. This patch changes button and light code that runs after startup, and the update does not touch the Bluetooth chip or the bootloader. A failure of that kind would have to come from the upstream code, not the patch. It is unlikely, not impossible.
- Do not let the battery run out or walk away during the upload. An interrupted upload is harmless (the old firmware keeps running). A power cut during the short copy at restart is retried at the next start.
- Anyone in Bluetooth range can upload firmware to a CV1. Upstream ships it that way: the update service needs no pairing, and the signing key is a public sample key. This firmware does not change that.

## Tested

Checked by building and by reading the code:

- The patch applies cleanly to the pinned commit, to release 3.0.24 and to upstream main at `905d9cd`.
- The firmware builds with upstream's build image and SDK version.
- The built file is signed with the key that CV1 bootloaders accept. The build fails if it is not.

Checked in upstream's simulator (it runs the real button, settings and mute code on a PC; the radio, light and motor are stand-ins):

- See `patches/0002-sim-tap-to-mute.patch` for the cases, and the workflow run for the result.

Not tested, because it needs a pendant:

- Installing it over Bluetooth.
- The real light, the real motor, and how the button feels.
- Battery life.
- Use together with the official Omi app. That app starts a voice question on a single tap, so a tap would do both. Turn its button actions off if you use it.
