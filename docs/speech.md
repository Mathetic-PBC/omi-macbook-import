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

On top of that, macOS itself holds memory for the Neural Engine while a run
is under way: system-wide wired memory rose by 0.4 to 0.6 GB and fell back
afterwards (four clean readings of eight; other programs swamped the rest).
No per-process number shows it. So a run costs the Mac somewhere under
0.9 GB for as long as it lasts, and nothing between runs: the app never
loads the models itself. It starts a helper (`OmiImport --transcribe`) that
exits when its queue is empty.

The first run after the models are downloaded takes 13 to 30 s longer,
while macOS compiles them.

What sets the peak, from the same hour of audio:

- Both models on the Neural Engine: 243 MB. With the GPU allowed for either
  one: 650 to 720 MB, at about the same speed. FluidAudio's own default for
  the diarizer allows the GPU; this code doesn't.
- The diarizer taking 32 windows at a time instead of 8: 620 MB.
- A long recording is transcribed in pieces cut in silences, so only one
  piece of audio is in memory. Piece lengths from 30 s to an hour gave
  16.4% to 16.9% of words wrong: no difference.
- Finding the speakers of a whole recording at once grows with its length:
  243 MB for one hour, 565 MB for two, 857 MB for three. So anything over an
  hour is done an hour at a time and the speakers joined up by voice: three
  hours then took 231 MB, with 8.6% of words given to the wrong speaker
  instead of 7.4%.
- The two models are loaded one after the other, never together.

The models are 490 MB on disk (Parakeet 469 MB, diarizer 21 MB), fetched once
from Hugging Face into `~/Library/Application Support/FluidAudio/Models`.
FluidAudio is Apache-2.0; both models are CC BY 4.0.

## Accuracy

Against AMI's own transcripts and speaker times:

| Audio | Words wrong | Words given to the wrong speaker | Speakers found |
|---|---|---|---|
| Nine whole meetings, 14 to 39 minutes | 12% to 33%, median 24% | 4.5% to 18%, median 9% | right in 8 of 9 |
| 60 minutes, two meetings | 16.7% | 5.6% | 4 of 4 |
| 3 hours, eight people | 18.3% | 7.4% | 8 of 8 |
| 10 minutes, with noise 10 dB below the speech | 43% | 40% | 2 of 4 |
| 10 minutes, with another meeting 10 dB down in the background | over 100% | 66% | 4 of 4 |

- The codec costs little: the same hour that never went through Opus got
  16.1% of words wrong.
- Wrong speakers are mostly overlap and interjections: 2% of words where one
  person is talking, 31% where two are; under 1% in turns over ten seconds,
  41% in turns under two.
- A quiet recording is the cheap one to fix. Twenty decibels too quiet got
  47.6% of words wrong; bringing the level up first made that 27.8% and left
  a normal recording alone. The code does this.
- Noise or a television hurts the speaker labels before it hurts the words,
  and background talk is transcribed and given speakers like any other. A
  pendant in a café is the bad rows, not the good ones.

Compared on the same hour: Apple's SpeechTranscriber got 22.4% of words
wrong and gives no speakers. The other Parakeet variants FluidAudio offers
got between 16.2% and 22.1%. whosaid, which was the other candidate for
naming voices, is a Python program around Whisper large, whose weights alone
are 1.5 GB, and it names voices by the same comparison used here.

## Telling who it is across recordings

Each speaker in a recording gets one voiceprint. Two are compared by cosine
distance: 0 the same, 1 unrelated.

| Voices compared | Same person, different recordings | Different people |
|---|---|---|
| AMI whole meetings, 14 people | 36 pairs: median 0.08, at most 0.23 | 476 pairs: at least 0.47, median 0.88 |
| LibriSpeech, 60 s each, 29 people | 68 pairs: median 0.12, at most 0.34 | 2,782 pairs: at least 0.43 |
| LibriSpeech, 15 s each | 68 pairs: median 0.19, at most 0.49 | at least 0.40 |

The rule, in `Core/Sources/OmiImportCore/Transcript.swift`:

- 0.40 or closer to a known person: a match. At 0.50 a few different people
  got through (1 of 476, 4 of 2,782); at 0.40 none did and nobody with a
  minute of speech was missed.
- The nearest person has to be nearer than the next by 0.10, or the voice is
  left Unknown. No name is better than a likely one.
- A voice that spoke for under 10 seconds is matched only at 0.30 or closer,
  and under 3 seconds not at all. With 5 to 10 seconds of speech the same
  person was typically 0.24 away; with under 5, 0.52. So most short voices
  stay Unknown until someone names them by hand.
- Only a voice that spoke for 30 seconds or more enrolls someone new or
  changes what a person's voice is remembered as, and then only at 0.30 or
  closer. People enrolled from less were missed a quarter of the time later,
  against 3%.
- Two voices in one recording nearest the same person: the nearer takes the
  name; the other shares it only at 0.30 or closer, which is one person the
  model split in two.
- A person's print is the average of the voices counted as theirs, weighted
  by how long each spoke, up to ten minutes' worth. Averaging halved the
  distance to the same person later (0.20 to 0.10).

Checked end to end in the app on two different AMI meetings of the same four
people: all four were matched across the two, and naming one in the first
named them in the second.

## What wasn't measured

- Any pendant audio.
- The wearer's own voice, which on a pendant is much louder than everyone
  else's.
- The same person on different days or in different rooms through a distant
  microphone. Every AMI same-person pair is from one day in one room.
- Languages other than English.
