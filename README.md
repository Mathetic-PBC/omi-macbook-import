# omi-macbook-import

Two apps that put what an [Omi](https://github.com/BasedHardware/omi) pendant
records on a Mac you own, as audio, a transcript and who said what, without
Omi's app or Omi's cloud.

- **Engelbart**, on the iPhone (the `OmiRelay` target), takes the audio off
  the pendant over Bluetooth, controls the pendant, updates its firmware, and
  leaves each finished recording, encrypted, in a mailbox.
- **Omi Import**, on the Mac, collects from the mailbox, keeps the recordings
  in a folder you choose, transcribes them on the Mac, tells voices apart,
  and lets you name them. The folder is in
  [Engelbart](https://github.com/Mathetic-PBC/engelbart-canvas)'s library by
  reference.
- **The mailbox** is a small server you run: a Supabase project with one
  function, two tables and a private bucket (`supabase/`). It holds a
  recording only until the Mac has it, and can't read it.

```
pendant ──Bluetooth──▶ iPhone ──encrypted──▶ mailbox ──▶ Mac ──▶ folder ──▶ Engelbart
                        Engelbart            Supabase     Omi Import
```

What ends up in the folder, for each recording:

    Omi/
      2026-11-23/
        2026-11-23 14-05-12.opus    the audio, as the pendant encoded it
        2026-11-23 14-05-12.md      when, how long, who spoke, and what was said
      .omi-import/                  the list of what is held, transcripts, voices

The note is what Engelbart reads. Every line of its transcript has the
speaker's name and the time of day, and it is written again whenever a voice
is given a name.

## Install

Needs macOS 14 or later, Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen)
(`brew install xcodegen`) and the [Supabase CLI](https://supabase.com/docs/guides/cli)
(`brew install supabase/tap/supabase`). The phone app needs iOS 17 and an
Apple developer team.

**The mailbox.** Make a Supabase project, then from this folder:

    supabase link --project-ref <your project>
    make mailbox

**The Mac app**

    make install

builds it, copies it to `/Applications/OmiImport.app` and opens it.

**The phone app**

    make phone-install DEVICE="<your iPhone>"     # straight onto the phone
    make testflight                               # or through TestFlight

`xcrun devicectl list devices` gives the name for `DEVICE`. `make testflight`
archives the app and uploads it; the app has to exist in App Store Connect
first, with the bundle identifier `com.mathetic.OmiRelay`. The first signed
build registers that identifier with the team.

## Set up

On the Mac, in Setup:

1. **Folder.** Choose one or make one, called `Omi` unless you rename it.
   When Engelbart is installed the app asks whether to add the folder to its
   library.
2. **Phone.** Type the mailbox's address (the project's
   `https://….supabase.co`). A QR code appears.

On the phone:

1. Remove the official Omi app, or sign out of it. Left running, it takes
   recordings off the pendant too, and those never reach the Mac.
2. Open Engelbart on the phone with the pendant on and nearby, and allow
   Bluetooth.
3. Scan the Mac's code. (Or **Copy Link** on the Mac and **Paste the Link**
   on the phone.)

That is all. Recordings arrive in the Mac app's Recordings by themselves,
and their transcripts follow.

## Using it

**Naming voices.** A recording's voices show as chips above its transcript.
One the app hasn't met is "Voice 3" and is tinted. Click it and type a name:
that voice is that person in every recording, past and future. People lists
everyone, with samples to listen to, and lets you fold two into one. A line
given to the wrong voice: right-click it.

**The pendant.** On the phone: recording or muted (kept, and applied again
on every connection), battery, how much audio the pendant holds uncopied,
what is waiting for the Mac, and what was copied today. Its Device screen
has the rest: the light, the microphone, auto sync, clearing the pendant,
firmware (the newest official release Omi's own app would offer, or a file
from Files or sent from the Mac), permissions, and a log. One tap on the
pendant mutes, one more
unmutes; it buzzes long for muted and short for recording. The Mac's Pendant
page shows the same and can change the same; a change made there reaches the
pendant the next time the phone looks in the mailbox, within about a minute.

**Cloud copies.** A recording is deleted from the mailbox once it is on the
Mac. Setup has a switch to leave them there instead, and a button to delete
the ones left.

## How it works

**Taking audio off the pendant.** The phone stays connected. On connecting
it copies what the pendant stored while the phone was away, a window at a
time, each window on the phone's disk before the pendant is told it may free
it, and asks again every five minutes. Firmware before 3.0.24 stores nothing
while connected, so it is listened to live; from 3.0.24 everything comes
from storage. A recording ends where the audio stops for more than a minute.
[docs/protocol.md](docs/protocol.md) has the pendant's protocol, the
mailbox's, and where each part was read from.

**In the background.** iOS runs a backgrounded app only when Bluetooth has
something for it. The pendant reports its battery every five seconds while
connected, which keeps the phone app finishing recordings; the uploads
themselves are handed to iOS, which carries on with them while the app is
suspended. Swiping the app away stops all of it until it is opened again;
the pendant keeps recording to its own storage meanwhile, about a day and a
half.

**The mailbox.** The Mac makes a pairing code. The phone and the Mac each
derive two things from it: a token that lets them into the mailbox, and a
key that encrypts what goes in. The server sees the token's hash and
encrypted files. The phone deletes its copy when the mailbox confirms it has
the whole recording; the Mac checks the recording against its hash, files
it, and only then tells the mailbox to delete it. The Mac looks once a
minute while it is awake.

**Transcribing.** On the Mac, with [FluidAudio](https://github.com/FluidInference/FluidAudio):
Parakeet for the words, its diarizer for who spoke when, and one voiceprint
per speaker. Nothing is sent anywhere. The models never load into the app
itself: it starts a helper (`OmiImport --transcribe`), hands it recordings
one at a time, and the helper exits when there are no more. An hour of audio
takes about 40 seconds and under 0.9 GB while it runs, counting what macOS
holds for the Neural Engine. [docs/speech.md](docs/speech.md) has what was
measured.

**Voices.** A voice in a new recording is compared with everyone known. Close
enough, it is that person. Otherwise, if it spoke for half a minute or more,
it is someone new; with less it is marked Unknown and nobody is enrolled, so
a neighbour's hello doesn't become a person. Naming a voice, or correcting a
guess, teaches the person's voiceprint.

**Omi's cloud.** What the official app took earlier is in Omi's cloud. With
a developer key (Setup, Omi's cloud) each of those conversations is copied
into the same folder as a note with its transcript. The API gives no audio.

**Engelbart.** The app adds one row to Engelbart's library, of type
`folder`, pointing at the import folder, while Engelbart is closed. Engelbart
lists what is in it live.

## Firmware

`firmware/` holds a patch for the pendant's own firmware: one tap mutes on
the pendant itself, with no phone, and the light is blue for recording and
red for muted. [firmware/README.md](firmware/README.md) has what it changes,
how it is built and installed, and how to go back.

## Limits

- Neither app has met a real pendant or a real iPhone. The pendant side was
  written from the firmware's source and tested against a simulated pendant.
  The mailbox was tested for real: the phone app in the iOS simulator
  uploading, the Mac app collecting. The simulator has no Bluetooth.
- Transcription was measured on meeting audio put through the pendant's
  codec, not on a pendant worn on a chest. Expect it to be worse there.
- The pairing code is the only key. Someone who copies the mailbox and later
  learns the code can read what was in it; **New Code…** on the Mac replaces
  it.
- A note you edit by hand is left alone from then on, so later name changes
  don't reach it.
- Firmware 3.0.20 or later for stored audio. Mute, the light and the
  microphone setting need firmware that has them; the app shows only what
  the pendant offers.

## Develop

    make test      # the Core package's tests
    make debug     # a debug build of the Mac app, with its own bundle identifier
    make phone     # compiles the phone app for a device, unsigned
    make mailbox   # applies supabase/migrations and deploys the function

`Core/` is a Swift package both apps use: the pendant's protocol, the
journal, recordings, the mailbox and its encryption, transcripts and people.
`Speech/` is the Mac-only package that decodes Opus and runs the models.

A debug build of the Mac app refuses to run without `OMI_IMPORT_HOME`, a
folder of its own for settings, so it never touches the installed app's.
`OMI_IMPORT_HEADLESS=1` keeps it off the screen;
`OMI_IMPORT_SNAPSHOT=/path/to.png` draws the window into a PNG and quits
(`OMI_IMPORT_PANE=recordings|people|pendant|setup`). `OMI_IMPORT_PAIRING` is
its pairing code, `OMI_IMPORT_SPEECH=fake` swaps the models for canned text.

`OMI_MAILBOX_URL` and `OMI_MAILBOX_CODE` make the `testAgainstTheRealMailbox`
test run against a real mailbox; with `OMI_MAILBOX_ONLY=send` it plays the
phone and stops, for a running Mac app to collect.

A debug build of the phone app started with `OMI_RELAY_SAMPLE=recording`
(or `muted`, `copying`, `away`, …) shows filled-in screens and touches
nothing; `scripts/phone-shots.sh` takes screenshots of every screen in both
appearances from a simulator that is never shown. `OMI_RELAY_PAIR=<link>` pairs it and
`OMI_RELAY_FIXTURE=1` plants a recording, to watch one go to the mailbox
from the simulator. Build for the simulator signed (`CODE_SIGN_IDENTITY=-`):
iOS refuses background uploads from an unsigned app.

## License

MIT. One test file, `Speech/Tests/OpusAudioTests/Fixtures/pendant-6s.opus`,
is six seconds of the [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/)
(CC BY 4.0), re-encoded the way the pendant encodes. The speech models are
not in this repository: the Mac app downloads them on first use (FluidAudio,
Apache-2.0; Parakeet v3 and the diarizer models, CC BY 4.0).
