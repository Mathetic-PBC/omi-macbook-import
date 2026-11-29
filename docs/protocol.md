# The pendant's storage protocol, as Omi Relay uses it

Read from source on 2026-11-23, not from documentation:

- [BasedHardware/omi](https://github.com/BasedHardware/omi) `main` at `a75daeba`,
  and the tags `Omi_CV1_v3.0.24` and `Omi_CV1_v3.0.21`. Firmware paths below
  are under `omi/firmware/omi/src/`.
- The official app's `app/lib/services/wals/ring_storage_sync.dart`,
  `ring_protocol.dart` and `PENDANT_RING_CUSTODY.md`.
- [j2h4u/omi-collector](https://github.com/j2h4u/omi-collector) v1.1.16, a
  Linux service that does the same job for firmware 3.0.21.

None of it has been run against a pendant yet. The tests drive the code with
a simulated pendant written from the same source (`Core/Tests/…/FakePendant.swift`).

The phone app (Omi Relay) is the only thing that talks to the pendant. The
Mac app did at first; it now only collects what the phone leaves in a
mailbox, which is the last section here.

## Two firmwares

Which one a pendant runs decides most of what follows.

| | 3.0.20 – 3.0.23 | 3.0.24 and later |
|---|---|---|
| Released | 3.0.21 on 2026-08-05, to everyone | 2026-11-09; at the time of writing its rollout was 0%, one account |
| INFO reply | 31 bytes | 41 bytes, with capabilities and a ring id |
| A record is freed | by the pendant, as it sends it | only when the app says so (`ADVANCE_ID`) |
| Connected, nobody listening to live audio | audio is **thrown away** | audio is stored |
| Connected, live audio subscribed | sent live, not stored | sent live, not stored |
| Clock never set | nothing is stored at all | stored, stamped with seconds since start-up |

The app tells them apart by the INFO reply, not the version string: a build
from `main` also calls itself 3.0.24.

## Services

Every `19B1…` UUID ends `-E8F2-537E-4F6C-D104768A1214`.

| Service | Characteristic | Use |
|---|---|---|
| Audio `19B10000` | `19B10001` notify | live audio: `[index u16 LE][fragment u8][Opus bytes]` |
| Storage `30295780-4301-EABD-2904-2849ADFEAE43` | `30295781-…` write with response, notify | commands in, every reply out |
| Time `19B10030` | `19B10031` write | u32 LE seconds since 1970, exactly 4 bytes |
| | `19B10032` read | the same; 0 when never set |
| Device information `180A` | `2A26` read | firmware version |
| Battery `180F` | `2A19` read, notify | one byte, a percentage; sent every 5 s while connected (`transport.c`, `BATTERY_REFRESH_INTERVAL_CONNECTED`) |

The pendant advertises the audio service's UUID, which is what the app scans
for. It accepts one connection at a time (`CONFIG_BT_MAX_CONN=1`), and
nothing needs pairing.

## The ring

One ring of 444-byte records on the SD card, numbered from 0. `read_seq` is
the oldest record not yet freed, `write_seq` the next to be written. When
the ring is full the oldest records are overwritten and `dropped` counts
them.

A record is `[time u32 BE][440 bytes]`. The 440 bytes are `[length u8][Opus
frame]` entries, zero-padded. A zero length byte is padding. A length that
would run to the end of the 440 bytes is 3.0.21's leftover (the frame went
into the next record) and what follows it is stale, so reading stops there
(`PendantRecord.frames`, the same rule as the app's `parseAudioPayload`).

The audio is Opus, 16 kHz mono, 20 ms frames, about 32 kbit/s, CELT only
(`config.h`: `CODEC_ID 21`). About five frames fit a record.

The time is when the record was written, so about the end of its audio, in
whole seconds. From 3.0.24, a value with the top bit set counts seconds since
the pendant started, because its clock wasn't set.

There are no files and no markers between recordings. The microphone sleeps
through silence, so a pause shows up as a jump in the times. Like the
official app, this one starts a new recording where the times jump forward
by more than a minute or go backwards.

## Commands

Written to `30295781`. Multi-byte fields are big-endian.

| | Bytes | Reply |
|---|---|---|
| INFO | `10` | INFO |
| READ | `11` start u64, count u32 | READ_BEGIN, DATA…, DONE |
| ADVANCE | `12` seq u64 | ACK |
| ADVANCE_ID (3.0.24+) | `15` ring u64, seq u64 | ACK |
| STOP | `03` | ACK |

Replies, as notifications on the same characteristic (which must be
subscribed first, or the pendant discards them):

| | Bytes |
|---|---|
| ACK | `01` status |
| INFO | `02` read u64, write u64, capacity u32, dropped u64, record size u16, then on 3.0.24+ capabilities u8, version u8, ring id u64 |
| DATA | `03` then record bytes; notifications don't line up with records |
| DONE | `04` status, next seq u64 |
| READ_BEGIN | `05` start u64, count u32 |

Status: 0 fine, 6 unknown command, 9 not ready or busy, 10 sequence out of
range, 11 wrong ring.

## One connection

The phone stays connected for as long as the pendant is in range.

1. Connect. Subscribe to live audio at once (see below), to the battery
   level, and to the storage characteristic. Read the pendant's clock.
2. INFO. On 3.0.24+, stop listening to live audio: it stores while connected.
3. If the pendant's clock is 2 s or more from the phone's, or unset, write
   the phone's time. If it was more than 5 s off, note the difference and the
   ring's `write_seq`: records before that number carry the old clock.
4. On 3.0.24+, if records were saved by an earlier run that the pendant was
   never told about, send ADVANCE_ID for them first.
5. READ up to 2700 records from `read_seq` (the official app's window, about
   1.2 MB). Cut the DATA bytes into records.
6. Append the records to a journal on the phone and sync it to disk. Only
   then send ADVANCE_ID (or ADVANCE on older firmware).
7. INFO again; repeat from 4 until `read_seq == write_seq`.
8. Write the recordings that are over (below). Stay connected, and start
   again from INFO in five minutes.

If DONE's count disagrees with what arrived, a notification was lost. On
3.0.24+ the window is read again, since the pendant still has it. On older
firmware the pendant has already freed it, so what arrived whole is kept.

Timeouts are the official app's: 5 s for a reply, 15 s between DATA
notifications.

## Staying connected

A phone is carried with the pendant, and iOS runs a backgrounded app only
when Bluetooth has something for it, so the phone holds the connection and
lets the pendant's notifications wake it. The battery level, sent every
five seconds, is the steady one: it is what lets the app finish a recording
a minute after the talking stops and send it, with no audio arriving.

What the connection costs depends on the firmware. From 3.0.24 nothing: the
pendant stores while connected and frees only what was confirmed. Before
that, the pendant stores nothing while connected, so everything said while
the phone is in range comes over live notifications, which the firmware
gives up on after three tries. The app counts the gaps in the live packets'
index and logs them when the connection ends, so the loss can be measured
rather than guessed.

Live frames are packed into records of the same shape as stored ones,
stamped with the phone's clock, in a journal of their own. When recordings
are written, the records of every journal are put in one line by time, so a
conversation that was going on when the phone connected comes out as one
recording: stored, then live.

If iOS closes the app it starts it again for the pendant (Core Bluetooth
state restoration) and hands back the connection. If the pendant goes out of
range, the request to connect again is made at once and iOS holds it until
the pendant is back.

## What can still be lost

- **Firmware before 3.0.24, connection dropped mid-copy.** The pendant frees
  records as it sends them; those in the air when the connection drops are
  gone. Its own issue tracker measured about 21 records, some 2.5 s.
- **Firmware before 3.0.24, the second or two between connecting and the
  live audio subscription taking effect.** Audio in that gap is neither
  stored nor sent.
- **Firmware before 3.0.24, live audio the radio drops.** Counted in the
  log, not recoverable.
- **The official app.** The pendant keeps one position for everyone. What
  the Omi app copies and frees never reaches Omi Relay.
- **The phone app swiped away.** iOS doesn't start it again until it is
  opened. The pendant stores meanwhile, up to what its ring holds.
- **A full ring.** The pendant overwrites its oldest records; INFO's
  `dropped` says how many, and the app logs it.

## The clock

The pendant has no clock of its own (`rtc.c`). It counts up from the last
time it was told the time, and keeps that moment in flash. After a restart it
counts up from the same moment again, so until it is next told the time,
everything is stamped early by however long it was off. Since Omi Relay
replaces the official app, this phone is the only thing telling it the time.

So on connecting, the app measures the difference before setting the clock,
and when recordings are written it puts the times right
(`ClockCorrection.apply`): within the records that carry the old clock, a
step backwards in the times is where the pendant restarted. Records after
the last restart are off by exactly the measured difference and are
corrected. Records before the first were stamped by a clock the phone had
set, and are left. Records between two restarts are off by an amount nobody
measured; they are written with a note saying so.

One case goes wrong: the pendant restarts and its first new record lands
later on its restarted clock than its last old one did, so there is no step
back to see. That takes a recording made within minutes of a copy, a
restart, and another recording made sooner after the restart than the first
was after the copy. Then the old recording is corrected too, and ends up
late by the time the pendant was off. The note beside it says a correction
was made.

## Not known yet

- Which firmware the pendant this was written for runs.
- The speed of a copy. The official app's notes say about 68 records a
  second on a phone, some eight times faster than audio is recorded.
- How much live audio the radio drops on firmware before 3.0.24 with the
  phone in a pocket. The log's count after a day of wear answers it.
- Whether iOS gives the app enough time in the background, between the
  pendant's notifications, for the short requests around each upload.
- Which of the settings above the pendant this was written for has.
- Why some pendants' clocks run minutes fast, as omi-collector reports.
- How many records a retail pendant's ring holds. INFO says; the app logs it.

## Settings and the button

Read from `main` at `905d9cd` on 2026-11-28 (`transport.c`, `button.c`,
`haptic.c`, `capture_mute.c`). Not every released firmware has all of these;
the phone app looks for each characteristic and shows only what is there.

| Service | Characteristic | Use |
|---|---|---|
| Settings `19B10010` | `19B10011` read, write | the light, one byte, 0 to 100 |
| | `19B10012` read, write | microphone gain, one byte, 0 to 8 |
| | `19B10013` read, notify | one byte, 1 while charging |
| | `19B10015` read, write | mute, one byte: 1 stops storing and sending. Kept across restarts and disconnections |
| | `19B10016` read, write | power: 0 active, 1 off, 2 paused. Not used by the app |
| Button `23BA7924-0000-1000-7450-346EAC492E92` | `23BA7925-…` notify | two 32-bit numbers; the first is 1 tap, 2 double tap, 3 long press, 4 pressed, 5 released |
| Haptic `CAB1AB95-2EA5-4F4D-BB56-874B72CFC984` | `CAB1AB96-…` write | 1, 2 or 3 for a buzz of 100, 300 or 500 ms |

**One tap mutes.** Stock firmware tells the phone about a tap and does
nothing else with it. The phone flips the mute and answers with a buzz: long
for muted, short for recording again. This works only while the phone is
connected. The firmware in `firmware/` does it on the pendant instead, with
the light as the sign, and flips the mute before it reports the tap. So on
every tap the phone reads the mute first: changed means the pendant did it,
unchanged means it is the phone's to do. Nothing depends on the version
string, which the patched firmware leaves as it was.

**Firmware with no mute.** Before 3.0.24 a connected pendant stores nothing
and sends everything live, so the phone can mute by letting go of what it
hears. That mute ends when the connection does: the pendant never knew, and
stores again by itself. The app says so when it is that kind of mute.

Mute has no notification. The phone reads it every 30 seconds and after
every tap, since the pendant's own button may have changed it.

## Phone to Mac: the mailbox

Not the pendant's protocol, but the other half of the path. Code:
`Core/Sources/OmiImportCore/Mailbox.swift`, `Sealed.swift`, and the server in
`supabase/functions/mailbox`.

The phone and the Mac are rarely awake on one network at the same time, so
they never talk to each other. The phone leaves each recording in a mailbox,
a small server (a Supabase function, two tables and a private bucket), and
the Mac collects.

**The code.** The Mac makes a pairing code: 20 characters from a
32-character alphabet, 100 bits. It shows the phone a QR code holding the
mailbox's address and the code. From the code both derive, with HKDF-SHA256
and the salt `omi-import mailbox v1`, two values that don't give each other
away:

- a token (`info` = `token`), sent as `x-mailbox-token` with every request.
  The server keeps only its SHA-256.
- a content key (`info` = `content`), which never leaves the devices.

A project holds one mailbox. The first `open` makes it; after that a
different token is let in only by a caller who also shows the old one, which
is how a new code replaces an old.

**A recording, sealed.** `"OMIB"`, a version byte, a 16-byte random salt,
then frames of `[length u32 BE][ChaCha20-Poly1305 ciphertext and tag]`. The
key is HKDF of the content key with that salt. The first frame is the offer
as JSON (`start`, `seconds`, `bytes`, `sha256`, `device`, `firmware`,
`clockNote`); the rest are the audio, a megabyte each. A frame's nonce is
its number and its kind (offer, audio, last audio), so a frame dropped,
moved, or cut off the end makes the next one fail. The whole run is cut into
parts of at most 32 MB, stored as `<mailbox>/<item>/<n>`. The server sees
sizes and times, nothing else: not when the recording was made, not how
long it is.

**Requests.** One POST of JSON with a `do` field.

| `do` | From | |
|---|---|---|
| `open` | either | makes or finds the mailbox; with `replaces`, moves it to a new code |
| `put` | phone | `id`, `bytes`, `parts` → a link to upload each part to, or `have: true` |
| `sent` | phone | the server adds up what arrived; only if it matches is the item `ready` |
| `sync` | either | what is ready, how much is there, and the notes |
| `get` | Mac | links to download an item's parts from |
| `took` | Mac | deletes the item, or with `keep` leaves it and stops offering it |
| `clear` | Mac | deletes everything kept that way |
| `note` | either | leaves a small encrypted note under a name |
| `close` | either | deletes the mailbox and everything in it |

The item's `id` is made from the audio's hash, so offering a recording
twice is offering one thing.

**Who lets go when.** The phone deletes its copy when `sent` succeeds. From
then until the Mac collects, the mailbox's copy is the only one. The Mac
downloads, opens, checks the size and hash against the offer, files the
audio with its note and ledger line, and only then says `took`. A recording
it can't open (another code, or damage) is left in the mailbox.

**Notes.** Three, each a sealed JSON value: `pendant` (phone to Mac: is it
connected, battery, muted, settings, what is waiting on the phone), `wishes`
(Mac to phone: settings to change on the pendant; the phone carries them out
once, when the pendant is there, and says so in its next `pendant` note),
`mac` (when the Mac last looked).

**What the code doesn't protect.** There is no forward secrecy: someone who
copies the mailbox's contents and later learns the code can read them. The
server's operator, or anyone with the project's keys, can delete what is
waiting or refuse service, but can't read or forge a recording.
