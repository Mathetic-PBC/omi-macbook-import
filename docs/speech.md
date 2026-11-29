# Transcribing on the Mac: what was measured

Measured on 2026-11-28 and 29 on an Apple Silicon Mac, with
[FluidAudio](https://github.com/FluidInference/FluidAudio) 0.18.5: Parakeet
TDT 0.6B v3 for the words, and its offline diarizer (pyannote community-1
segmentation and embeddings, converted to Core ML) for who spoke when and a
256-number voiceprint per speaker. Code: `Speech/`.

**None of it was measured on a pendant.** The audio is the
[AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/) (CC BY 4.0),
four people round a table, taken from one distant table microphone
(`Array1-01`) and put through the pendant's codec: Opus, 16 kHz mono, 20 ms
frames, 32 kbit/s. That is the nearest public thing to a pendant on a chest,
and it is not the same: a pendant is nearer its wearer than anyone else,
moves, and rubs on clothes.

## Memory and speed

The budget was 1 GB. Peak memory here is the process's peak footprint, what
Activity Monitor calls Memory; the resident set size is in brackets.

| Audio | Time | Peak memory |
|---|---|---|
| 1 minute | 1 s | 88 MB (125 MB) |
| 10 minutes | 8 s | 165 MB (236 MB) |
| 60 minutes | 39 s | 243 MB (438 MB) |

The first run after the models are downloaded takes 13 to 30 s longer,
while macOS compiles them for the Neural Engine. The app itself never loads
them: it starts a helper (`OmiImport --transcribe`) that exits when its
queue is empty. Inside the app's helper, ten minutes of audio peaked at
172 MB.

What sets the peak, from the same hour of audio:

- Both models on the Neural Engine: 243 MB. With the GPU allowed for either
  one: 650 to 720 MB, at about the same speed.
- The diarizer taking 32 windows at a time instead of 8: 620 MB.
- A long recording is transcribed in pieces cut in silences, so only one
  piece of audio is in memory. Cutting made no measurable difference to the
  words.
- The two models are loaded one after the other, never together.

The models are 489 MB on disk, fetched once from Hugging Face into
`~/Library/Application Support/FluidAudio/Models`.

## Accuracy

Against AMI's own transcripts and speaker times:

| Audio | Words wrong | Words given to the wrong speaker | Speakers found |
|---|---|---|---|
| 60 minutes, two meetings | 16.7% | 5.6% | 4 of 4 |
| 10 minutes | 29.6% | 9.7% | 4 of 4 |
| 10 minutes, with noise 10 dB below the speech | 43% | 40% | 2 of 4 |
| 10 minutes, with other talk in the background | over 100% | 66% | 4 of 4 |

So: with enough audio it tells four people apart and gets five words in six;
a short recording gives it too little to separate voices by; and noise or a
television hurts the speaker labels before it hurts the words. A pendant in
a café is the bad rows, not the good one.

The other Parakeet variants FluidAudio offers got between 16.2% and 22.1%
of the words wrong on the same hour. v3, at 16.7%, was kept: it is
FluidAudio's default and covers 25 languages.

## Telling who it is across recordings

Each speaker in a recording gets one voiceprint. Two voiceprints are compared
by cosine distance (0 the same, 1 unrelated). The rule, in
`Core/Sources/OmiImportCore/Transcript.swift`:

- 0.50 or closer to a known person, and that person: a match.
- The nearest person has to be nearer than the next by 0.10, or the voice is
  left Unknown. No name is better than a likely one.
- Only a match at 0.35 or closer changes what the person's voice is
  remembered as, so one wrong guess doesn't drag the print away.
- A voice that spoke for under 10 seconds is matched only at 0.35 or closer,
  never enrolls a new person, and under 3 seconds isn't matched at all.
- Two voices in one recording nearest the same person: the nearer takes the
  name; the other shares it only at 0.35 or closer, which is one person the
  model split in two.
- A person's print is the average of the voices counted as theirs, weighted
  by how long each spoke, up to ten minutes' worth.

Checked end to end in the app on two different AMI meetings of the same four
people: all four were matched across the two, and naming one in the first
named them in the second.

## What wasn't measured

- Any pendant audio.
- The wearer's own voice, which on a pendant is much louder than everyone
  else's. That should make "which voice is mine" easy and may make quiet
  speakers harder.
- Whether voiceprints from one place (a kitchen) match the same person in
  another (a car). The prints carry some of the room.
