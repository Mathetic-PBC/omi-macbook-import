# Pendant firmware: tap to mute

A small change to the Omi CV1 pendant firmware, and a way to build and install it.

**Not tested on a pendant.** It compiles, and it passes upstream's simulator (see "Tested"). Read "Risk" before installing.

## What it changes

- One short tap on the button mutes the pendant. One more tap unmutes it. This works with no phone connected.
- A mute set from the phone (or the Mac) is held for the phone: a tap does not unmute it. The tap gets a long buzz and the light stays red. Only an unmute from the phone clears it. (A tap's own mute can also be cleared from the phone.)
- The light shows it. Blue means not muted. Red means muted. Green means charging.
- The pendant buzzes on each tap. A long buzz (0.3 s) means muted. A short buzz (0.1 s) means recording.
- Mute is saved on the pendant, with who set it. It stays muted after a restart, a power-off or a flat battery, and a phone's mute is still the phone's after a restart.
- Range: the link is tuned to reach farther and to survive a body blocking the signal for a few seconds. See "Range".

Muted means the pendant sends no audio and stores no audio. The microphone chip stays powered, as in upstream's own mute.

A tap is a press shorter than 0.3 seconds. The pendant reacts about 0.3 seconds after the press starts.

Everything else is upstream's firmware:

- Hold the button for 3 seconds to power off.
- A double tap does nothing on the pendant. It is reported to the phone, as before.
- The phone gets the same button messages as before. Mute is the same setting a phone can already read and write (`19B10015`).
- Brightness, blink timing and the green charging light are unchanged.

### The light

| Pendant state | Upstream | This firmware |
| --- | --- | --- |
| In use, off the charger | Blue if a phone is connected, red if not | Blue if recording, red if muted |
| Charging | Green, alternating with blue or red (phone connected or not) | Green, alternating with blue (recording) or red (muted) |
| Charged | Steady green | Steady green if recording. Green alternating with red if muted |
| Clock not set (no phone has set the time since the settings were last erased) | Blinking red | Blinking blue (recording) or blinking red (muted) |

In normal use, red is lit only while muted. Upstream's other uses of red are unchanged: error blinks at start-up, and one short pulse a second in safe mode.

Blue only tells you the pendant is not muted. It does not tell you that storage is healthy.

Battery: upstream already keeps one light on all the time, at the brightness set from the phone (default 50 %). This firmware lights the same lights for the same time, so the cost is the same. Brightness 0 turns the light off; then only the buzz tells you the state.

## Range

Before this change the phone lost the pendant at about a metre when it was worn. The phone's log showed the link dropping at a signal of -80 to -97 dBm, and each drop cost about 12 seconds to reconnect in the background. Two changes do the work, both in the main chip's firmware:

| | Upstream | This firmware | Why |
|---|---|---|---|
| Connection timing asked of the phone | 7.5 to 15 ms, link given up after 4 s of silence | 15 ms, given up after 6 s | iPhones refuse an interval below 15 ms (Apple's accessory rules), and then keep their own, much shorter, give-up time. 6 s is the longest they accept. A body blocking the signal for a moment no longer drops the link. |
| Radio mode | 2M | 1M | 1M hears about 3 dB weaker signals. iPhones have no long-range mode. |
| Transmit power | +3 dBm | +3 dBm (checked at start-up) | Already the chip's maximum: the board's Bluetooth-chip settings have asked for it since May 2025. This firmware asks again and logs what the chip reports, so the log shows the real power. |
| Phone asks for 2M | Accepted | Answered with 1M | The pendant's default is set to 1M at start-up. |

The Bluetooth chip's own firmware (the network core) is not part of the update file, so the radio mode is set at run time with a Bluetooth command, not in its configuration.

What it costs: the radio wakes every 15 ms while connected, so some battery. Copying a backlog runs on the slower radio mode, so it may take longer. Live audio needs a small part of what 1M carries.

What it cannot do: a body between pendant and phone costs far more than the 3 dB the radio mode gains. These changes widen the margin and ride out short blocks. They do not make the signal pass through you. Whether the link now holds at 3 m is not known until it is worn: compare the phone log's drops per day and the signal at each drop with Dec 4 (107 background reconnects).

## Base version

The patch is applied to upstream commit `1b1cfbf8254e683629575f50a6538696dade0bf0` of [BasedHardware/omi](https://github.com/BasedHardware/omi).

That is release 3.0.24 plus upstream's fix for a battery problem in 3.0.24. With a phone connected, 3.0.24 wrote to its storage card about four times a second. Upstream saw one pendant drain about 2.5 times faster than on 3.0.21. The fix changes three storage files and nothing else in the firmware. Upstream has not released it yet.

The firmware still reports version `3.0.24`, so apps treat it as 3.0.24. The official Omi app will not offer to replace it until upstream releases something newer.

To build from a different upstream commit (for example the exact release, `2fd0a9d94f238b6c338d6c67aec1e77f783159d9`), run the workflow by hand and fill in `upstream_commit`. The same patch applies to both.

## Files

- `patches/0001-tap-to-mute.patch`: the firmware change. Three files.
- `patches/0002-sim-tap-to-mute.patch`: changes to upstream's simulator and its test cases only. Not part of the firmware.
- `patches/0003-range-and-held-phone-mute.patch`: a phone's mute is held until the phone clears it, and the range changes. Six files.
- `patches/0004-sim-held-phone-mute.patch`: the simulator's mute model and cases for 0003. Not part of the firmware.
- `build.sh`: fetches the pinned upstream commit, applies the patches, builds, packages.
- `../.github/workflows/firmware.yml`: runs `build.sh` on GitHub.

## Build

On GitHub: push a change under `firmware/`, or run the workflow "Firmware (Omi CV1 tap-to-mute)" by hand. Open the finished run in a browser and download `omi-cv1-tapmute-3.0.24.zip` under Artifacts. That file is what you install. You must be signed in to GitHub to download it. Use the browser: `gh run download` unpacks the zip.

On a computer with git and Docker: `firmware/build.sh`. The file appears in `firmware/.build/out/`. The first build downloads about 1.5 GB.

To run the simulator cases: `firmware/build.sh prepare`, then `firmware/build.sh sim`.

## Install

There is no cable. The charger carries power only. The firmware goes over Bluetooth, with Nordic's free phone app.

Before you start:

- Copy your recordings off the pendant.
- Charge the pendant to at least half.
- Quit every other app that talks to the pendant, on the phone and on the Mac. The pendant accepts one connection at a time.

Steps:

1. Put `omi-cv1-tapmute-3.0.24.zip` on the phone, in the Files app. Do not unzip it.
2. Install **nRF Connect Device Manager** (by Nordic Semiconductor) from the App Store or Google Play.
3. Open it. Pick the pendant from the list. It is called "Omi" unless you renamed it.
4. Open the **Image** tab. Under Firmware Upgrade, tap **Select File** and pick the zip.
5. Tap **Start**. If it asks how, pick **Confirm only**. If it shows a switch called "Erase application settings", turn it off.
6. Wait for the upload to finish. It takes a few minutes. Keep the phone next to the pendant.
7. The pendant restarts by itself. Give it one minute.
8. Tap the button once. A long buzz and a red light mean the new firmware is running. Tap again for blue. (If the phone has the pendant muted, unmute it there first: a phone's mute does not answer taps.)

If the tap does nothing after the restart, the pendant kept its old firmware. See the next section.

## If the update does not take

Some pendants cannot be updated over Bluetooth at all, with this file or with upstream's own. They left the factory with a bootloader that misreads the uploaded file and deletes it. Upstream describes this in `omi/firmware/docs/cv1-manufacturing-and-field-recovery.md` and in issues #24100 and #26635. By upstream's account, pendants that left the factory with firmware 3.0.20 or 3.0.21 are the ones at risk. A pendant that has already taken a firmware update from the Omi app is very likely fine.

On an affected pendant the upload finishes, the pendant restarts, and it is still on the old firmware. Nothing is damaged. Do not keep retrying. The only fixes are a wired reflash of the bootloader (the pendant must be opened, and it needs an SWD programmer) or a replacement from Omi.

You cannot tell which bootloader a pendant has before trying.

The same thing happens on any pendant that already runs an official version newer than 3.0.24: the bootloader refuses an older file. Then rebuild this patch on the newer version.

## Go back to the official firmware

1. Download `Omi_CV1_OTA_v3.0.24.zip` from <https://github.com/BasedHardware/omi/releases/tag/Omi_CV1_v3.0.24>.
2. Install it the same way as above.

The bootloader refuses anything older than what is installed. This firmware is signed as 3.0.24, so official 3.0.24 or newer can replace it. Official 3.0.21 and older cannot, because those files are signed as version 0.0.0. That is the same one-way step as taking upstream's own 3.0.24 update.

To get an older upstream version back anyway, build it here under a newer signed version: run the workflow by hand with `upstream_commit` set to that version's commit, `sign_version` set to `3.0.24`, and `patches` unticked.

## Risk

- The bootloader does not keep the old firmware. If a new firmware installs but does not start, nothing switches back by itself.
- 3.0.24 has a safe mode for that case. After three failed starts in a row it starts in a small mode that only accepts a new firmware over Bluetooth. The light pulses red once a second. You can also force it: turn the pendant off, put it on the charger, then press the button and keep it held for 10 seconds. Then install the official file as above.
- Safe mode cannot help if the firmware fails before it gets that far, or if the Bluetooth chip's own firmware is damaged. Then only a wired reflash helps. This patch changes button and light code that runs after start-up, and the update does not touch the Bluetooth chip or the bootloader. A failure of that kind would have to come from upstream's code, not the patch. It is unlikely, not impossible.
- Do not let the battery run out or walk away during the upload. An interrupted upload is harmless: the old firmware keeps running. A power cut during the short copy at restart is retried at the next start.
- Anyone in Bluetooth range can upload firmware to a CV1. Upstream ships it that way: the update service needs no pairing, and the signing key is a public sample key. This firmware does not change that.

## Tested

Checked by building and by reading the code:

- The patches apply cleanly to the pinned commit, to release 3.0.24 and to upstream main at `905d9cd`.
- The firmware builds with upstream's build image and SDK revision.
- The build is the same as upstream's. Run on upstream's unchanged 3.0.24 source (workflow run by hand, `patches` unticked), it produced upstream's released 3.0.24 image byte for byte, apart from the signature, which is random each time.
- The built file is signed with the key that CV1 bootloaders accept, and it has the same layout as upstream's 3.0.24 file. The build fails if the signature does not check.

Checked in upstream's simulator. It runs the real button, settings, mute and main-loop code on a PC. The radio, light, motor and storage card are stand-ins, so the range changes are checked only by building: the built main image asks for 15 ms, 6 s and the 1M PHY.

- All 68 cases pass (GitHub Actions, 2026-12-08): upstream's 50 and 18 of this repo's. Of upstream's, two were edited: the single-tap case now expects the mute, and one case with taps in it now checks the mute against taps as well as app writes.
- The cases from 0002: tap mutes, second tap unmutes, the long and short buzz, mute survives a cold start and a power-off, the press that wakes the pendant does not unmute it, a failed save stays muted, a press between 0.3 and 3 seconds does nothing, and every row of the light table.
- The cases from 0004: a tap does not unmute the app's mute (long buzz, the app's unmute then clears it); the app's mute still holds against taps after a cold start; a tap's mute rewritten by the app becomes the app's; a tap's mute survives a cold start and the next tap clears it.
- 40 runs of random button presses, charger changes, power cuts, resets and crashes pass. After every start the saved mute matched the taps and app writes so far, with a tap unable to clear the app's mute. Runs with an injected settings fault skip that one check. No run was reset by the watchdog.

Not tested, because it needs a pendant:

- Installing it over Bluetooth.
- The real light, the real motor, and how the button feels.
- Battery life.
- Use together with the official Omi app. That app starts a voice question on a single tap, so a tap would do both. Turn its button actions off if you use it.
