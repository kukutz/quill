# quill for macOS

A minimal, fully local macOS meeting recorder + transcriber. One menu-bar
click records your mic and all system audio as two separate tracks; when you
stop, quill transcribes both on-device and writes a speaker-tagged transcript.
Nothing leaves the machine, unless you turn on the optional assistant and give
it a server to ask.

The macOS implementation is a single Swift binary with a menu-bar tray, wrapped
in Quill.app; the `quill` command is the same binary.

## Install

```sh
cd quill
./scripts/build-macos
./scripts/install-macos   # with sudo, also puts the quill command on the PATH
```

`install-macos` quits a running Quill, puts the new one into `/Applications`
(`QUILL_APP_DIR`) and, with sudo, links `/usr/local/bin/quill`
(`QUILL_INSTALL_DIR`) to it. Without the link the command is
`/Applications/Quill.app/Contents/MacOS/quill`.

Coming from the version without an app: quit quill if it runs in a terminal,
then install as above. An existing LaunchAgent is moved to the app. macOS asks
for the permissions again, once: they belonged to the old file or to the
terminal. Remove the old `quill` entries in System Settings.

`build-macos` signs the app with a code-signing certificate named
`quill local signing` (override with `QUILL_SIGN_IDENTITY`) when the keychain
has one; otherwise it stays ad-hoc signed. macOS ties privacy grants such as
Accessibility to the signature, and an ad-hoc one changes with every build,
so without the certificate the grant has to be given again after each
install. A self-signed certificate is enough; it needn't be trusted.

For direct development inside this platform package:

```sh
cd macos
swift build -c release
```

**Requires:** macOS 15+ (Core Audio process taps for system audio — no
virtual device, no kernel extension). Apple Silicon recommended for
transcription speed.

## How to use

1. **Open Quill** from Applications, Spotlight or Launchpad. It has no Dock icon:
   opening it shows Settings, and the feather stays in the menu bar. Opening it
   again brings Settings back; a second copy never starts. **Settings → General →
   Open at login** starts it with the Mac, and again if it crashes. `quill` in a
   terminal works too, for as long as the terminal is open.
2. **Click the feather in the menu bar → Start recording.** First use prompts
   for microphone and System Audio Recording permissions. While recording, the
   icon turns red with a running elapsed counter, and macOS shows the purple
   recording indicator.
3. **Click → Stop recording** when the meeting ends. Transcription starts
   automatically (the menu shows progress); a notification fires when the
   transcript is ready.

For hands-free recording, enable `auto_record.zoom`, `auto_record.telemost`,
`auto_record.talk` and/or `auto_record.browsers` in the config below. quill watches the enabled apps'
Core Audio activity: opening an app alone does nothing; joining computer audio
starts a recording, and leaving the call stops it. When Zoom replaces its
meeting-host process while moving from one call to another, quill closes the
first session and starts a new one after the normal start debounce, even if
the calls are closer together than the stop delay.

Quill records the default input that was selected when capture started. It
does not choose an input device, and it snapshots/restores the macOS default
around Core Audio startup and shutdown in case an aggregate or voice-processing
device tries to change the user's selection.

Each session lands in `~/Recordings/<yyyy.MM.dd-HHmm>/`:

| File | Contents |
|---|---|
| `mic.caf` | your side (default input device, AAC) |
| `system.caf` | everything the Mac played — the other side of the call (AAC) |
| `mic-002.caf`, `system-002.caf`, … | additional segments, present only if capture had to restart mid-session (see below) |
| `meta.json` | start/end timestamps, duration, per-track segments/offsets, and capture status (`complete`/`recovered`/`incomplete`) |
| `call-tiles.json` | who Zoom, Telemost or Kontur Talk showed as speaking, over time (names of accounts and rooms); absent without such a call or the permissions |
| `transcript.json` | canonical transcript — engine provenance + timed, speaker-tagged segments |
| `transcript.md` | the same transcript rendered for reading |
| `recording.json` | only while recording: what is needed to finish the session after a crash |
| `live-voices.json` | names you gave or rejected in the live window, for the final transcript |
| `transcribe.log` | transcription progress/errors for this session |

Two tracks on purpose: speech models do better on clean single-source audio,
and mic-vs-system gives a reliable first split — `me` vs the remote side.
Optional speaker diarization can then split the system track into
`participant_1`, `participant_2`, and so on.

While recording, the audio is written as a plain AAC stream (`mic.aac`,
`system.aac`) that stays playable if quill crashes, is killed or the Mac
loses power; on stop it is moved into the `.caf` without re-encoding. After such
an interruption the next launch finishes the recording from what is on disk
(at most the last moments are missing), marks it `incomplete`, notifies you
and transcribes it.

## Settings

**Settings…** in the menu covers the options below and writes them to
`~/.config/quill/config.json` as you change them; editing the file by hand
works too, and keys quill doesn't know are kept. Changes made in the window
apply at once; after editing the file, restart quill. Those that rebuild the live window, the hotkey, the call monitor or the
microphone guard wait for the current recording or call to end. The *Voices*
tab also lists the saved voices, to rename or delete.

Out of the box quill records when you click and transcribes with Whisper.
Everything that watches calls, reads the screen, takes names, changes the
microphone, stops a recording by itself or sends text to a server is off until you
turn it on. An AI agent setting quill up for you will find what to turn on in
[AGENTS.md](../AGENTS.md).

## Capture recovery

macOS audio routes are not stable for the length of a meeting — connecting or
disconnecting AirPods, or changing the default device, can silently stop a
capture stream. Quill watches both tracks (a one-second watchdog over callback
progress, plus route-change notifications) and, if a track stalls, restarts it
on the current route into a new numbered segment (`mic-002.caf`, …). The
already-recorded segment is never modified.

What you see while recording:

- feather red, `● recording · 28:11` — both tracks healthy;
- feather orange, `◐ recovering microphone · 28:11` — a track stalled and is
  being restarted (up to three attempts);
- feather orange, `⚠ microphone capture lost · 28:14` — recovery failed; you
  get one notification, and the session will be marked incomplete;
- `△ system audio silent` — secondary diagnostic: the system track is running
  but delivering exact digital silence (may be legitimate — nothing playing).

At stop you get a notification if the session was anything other than
`complete`, and the transcript header carries the same status. Transcription
still runs — every segment that has audio is transcribed and merged on the
session clock, with the gap left visible in the timestamps.

After an incident, inspect `meta.json` in the session folder: each track lists
its `segments` (with session-clock start/end offsets and frame counts) and
`interruptions` (when the stall was detected, when capture resumed, how many
attempts it took). `status` tells you whether the track is `complete`,
`recovered` (usable, with a bounded gap), or `incomplete` (audio missing at
the tail or an unrecovered stall).


## Transcription

Built in, on-device, automatic. Pick the model in Settings → Transcription, or
set `transcription.engine` and `transcription.model`:

| Engine | Languages | Speed | Setup |
|---|---|---|---|
| `"whisper"` (default) | about 100 | about 6 minutes per hour of audio | downloads 1.6 GB on first use |
| `"parakeet"` | 25 European ones | about 20 seconds per hour | downloads 500 MB on first use |
| `"gigaam"` | Russian only | about 1.5 minutes per hour | one button or command, 1 GB |

`quill doctor` tells you whether the chosen engine's model is already there, so
you're never downloading after an important meeting.

Each track is transcribed separately, shifted by its start offset so both
share one clock, and merged by timestamp. Jobs run in a serial queue — you can
start a new recording while the last one transcribes. Unfinished jobs resume
on next launch (the filesystem is the queue: a session with `meta.json` but no
`transcript.json` is pending). Failures append to the session's
`transcribe.log` and never block later jobs.

### Whisper

The default, via [WhisperKit](https://github.com/argmaxinc/WhisperKit).
`transcription.model` selects the checkpoint:

| Value | Download | |
|---|---:|---|
| `"large-v3-turbo"` | 1.6 GB | default; best speed/accuracy balance |
| `"large-v3-turbo-626mb"` | 0.6 GB | the same, compressed |
| `"large-v3"` | 3.1 GB | full model; when accuracy matters most |
| `"large-v3-947mb"` | 0.9 GB | the same, compressed |
| `"large-v2"` | 3.1 GB | full previous generation |
| `"medium"`, `"small"`, `"base"`, `"tiny"` | 1.5, 0.5, 0.15, 0.08 GB | smaller and faster, more mistakes |
| `"distil-large-v3"` | 1.5 GB | English only |

Any other Whisper model converted to Core ML for WhisperKit (for example with
[whisperkittools](https://github.com/argmaxinc/whisperkittools)) works by its
address, in Settings under "My own Whisper model…" or as the value itself:

- `"openai_whisper-small.en"` — a folder of
  [argmaxinc/whisperkit-coreml](https://huggingface.co/argmaxinc/whisperkit-coreml);
- `"owner/repository/folder"` — a folder of another Hugging Face repository;
- `"~/models/my-whisper"` — a folder on this Mac with `MelSpectrogram`,
  `AudioEncoder` and `TextDecoder`.

Take models only from people you trust. If such a model can't be loaded, the
transcription fails with a notification and the recording stays; choose another
model and run `quill reprocess <session>`.

The default large-v3-turbo is roughly 20x slower than parakeet (about six
minutes for a one-hour meeting, against twenty seconds) and meaningfully
better on non-English speech and technical vocabulary. Full large-v3 and
large-v2 use more memory and take longer. Each selected model downloads once
into `~/Library/Application Support/quill/models`; switching models keeps the
existing cache and downloads the newly selected weights on first use.

Whisper needs a language, unlike parakeet v3. Set `transcription.language`
(`"pt"`, `"en"`, `"es"`, …) and quill forces it. Leave it unset and Whisper
detects — but detection reads only the **first window**, so a meeting that
opens with a minute of English small talk before switching to Portuguese can
end up labelled English throughout, and the whole transcript degrades. If you
know the language, set it.

Whisper can emit confident stock phrases on silence even when its own
no-speech score says speech is present. quill independently checks waveform
energy before decoding, skips fully silent tracks, and requires credible voice
activity inside every decoded segment. It also strips Whisper control and
timestamp tokens before writing the transcript. The energy threshold is
configurable with `transcription.silence_threshold_db`; `quill doctor` checks
that the model for the currently selected engine is already cached.

### Parakeet

Set `transcription.engine` to `"parakeet"` for Parakeet TDT 0.6B v3 via
[FluidAudio](https://github.com/FluidInference/FluidAudio)'s Core ML port: much
faster than Whisper and less accurate, above all on non-English speech. v3
detects the spoken language on its own. `transcription.model` selects another
version:

| Value | Model | Languages | Download |
|---|---|---|---:|
| `"v3"` | Parakeet TDT 0.6B v3 (NVIDIA), default | 25 European | 0.5 GB |
| `"ultra"` | Parakeet Ultra (Moondream), more accurate than v3 by [FluidAudio's figures](https://github.com/FluidInference/FluidAudio/blob/main/Documentation/ASR/ParakeetUltra.md) | 25 European | 0.6 GB |
| `"redux"` | Parakeet Redux (Moondream), the smallest | 25 European | 0.2 GB |
| `"v2"` | Parakeet TDT 0.6B v2 (NVIDIA), marginally higher recall on English | English | 0.5 GB |
| `"bark3"` | Underdog Bark 3.0 (Conway Research), verbatim | English | 0.4 GB |

### GigaAM

For meetings in Russian: Sber's
[GigaAM v4](https://github.com/salute-developers/GigaAM) end-to-end RNN-T, run on
the CPU through ONNX Runtime, for the final transcript and for the live re-pass.
In a small local comparison it made about half as many word errors in Russian as
Whisper large-v3-turbo and wrote nothing on silence. It adds punctuation and
case itself. It knows only Russian: use whisper for calls in other languages.

To set it up on an Apple Silicon Mac, choose GigaAM in Settings → Transcription
and press **Download**, or run:

```sh
quill setup-gigaam --use   # without --use it only downloads
```

That fetches about 1 GB into `~/Library/Application Support/quill/models/gigaam-v4`
and checks every file against a known SHA-256 before using it:

| File | Source |
|---|---|
| `v4_rnnt_encoder.onnx`, `v4_rnnt_e2e_decoder.onnx`, `v4_rnnt_e2e_joint.onnx`, `v4_rnnt_e2e_vocab.txt` | [istupakov/gigaam-v4-onnx](https://huggingface.co/istupakov/gigaam-v4-onnx) at `8dc5855a` |
| `silero_vad_v6.onnx` | [faster-whisper 1.2.1](https://github.com/SYSTRAN/faster-whisper/tree/v1.2.1/faster_whisper/assets) |
| `libonnxruntime.1.32.0.dylib` | [ONNX Runtime 1.32.0](https://github.com/microsoft/onnxruntime/releases/tag/v1.32.0) |

If any is missing, quill logs it, `quill doctor` warns, and Whisper does the
work.

Silero VAD cuts pauses out first; phrases up to 1.5 s apart stay in one window
of at most 18 s, because short fragments cost this model accuracy. The loaded
model takes about 1 GB of RAM while a call is live or a recording is being
transcribed. `transcription.model`, `language` and `silence_threshold_db` don't
apply.

## Speaker diarization and voice identification

Opt-in, fully local diarization splits `system.caf` into remote speakers with
FluidAudio's offline Pyannote Community-1 + WeSpeaker + VBx pipeline. Its Core
ML models download on first use. Quill joins the resulting speaker timeline to
ASR word timestamps, so a single long ASR segment can still become separate
`participant_1` and `participant_2` utterances. The mic track remains `me`.

Enable it with `diarization.enabled` in the config below. If model loading or
diarization fails, transcription still completes with the legacy `them` label;
speaker enrichment is never allowed to cost the recording itself.

Quill can also match participant clusters against a user-labelled voiceprint
library:

```sh
# Best: several clean samples from calls using the same audio path.
quill voices enroll "Maria" maria-call-1.wav maria-call-2.wav

# Or name a cluster after inspecting an existing transcript/session.
quill voices label ~/Recordings/2026.08.03-1400 participant_2 "Maria"

quill voices list
quill voices remove "Maria"
```

Enrollment requires at least three seconds of detected speech and rejects a
sample when several substantial voices are present. Multiple samples are
combined into a profile centroid. At transcription time a name is accepted
only when both its cosine-distance threshold and its lead over the second-best
profile pass; otherwise the honest `participant_N` label stays in place.
Predicted matches never update profiles automatically.

When `call-tiles.json` is there, a voice without a voiceprint name takes the
name of the call tile it mostly spoke from; a second voice of the same tile
becomes "Room · 2". An utterance clearly spoken from another tile than its
voice's goes to that tile. A tile is an account or a room, so the name is a hint
about who spoke. `transcript.json` keeps `participant_N` as `speaker_id`, for
`quill voices label`, and the tile as `call_tile`.
On somebody's own account (a name without digits, not a room) the main voice
is taken for its owner: a voiceprint match naming someone else is dropped
unless it is a very close one.

Voiceprints are biometric data. Quill stores only 256-dimensional embeddings,
not copied audio, in
`~/Library/Application Support/quill/voiceprints.json`, written owner-only
(`0600`). They never leave the machine and are deleted with `voices remove` or in Settings → Voices.
Overlapping speech is still mixed audio: diarization says who spoke when, but
does not physically separate two simultaneous voices.

## Config

Optional, at `~/.config/quill/config.json`:

```json
{
  "recordings_dir": "~/Recordings",
  "transcription": {
    "enabled": true, "engine": "whisper", "model": "large-v3-turbo",
    "language": "pt", "silence_threshold_db": -34
  },
  "diarization": {
    "enabled": true, "identify_speakers": true,
    "max_speakers": 8,
    "match_threshold": 0.42, "match_margin": 0.08
  },
  "auto_record": {
    "zoom": true, "telemost": true, "talk": true, "browsers": true,
    "start_delay_seconds": 3, "stop_delay_seconds": 20
  },
  "call_names": { "enabled": true, "screen": true, "my_name": "Ann Lee" },
  "mic_voice_processing": false,
  "preferred_input": "built-in",
  "ui_language": "en",
  "on_stop": "my-hook"
}
```

- `recordings_dir` — where sessions land. Resolution order: `--out` flag >
  config > `~/Recordings`.
- `transcription.enabled` — set `false` to just record.
- `transcription.engine` — `"whisper"` (default), `"parakeet"` (faster, less
  accurate) or `"gigaam"` (Russian only, see above). An unrecognized value
  warns and falls back to whisper.
- `transcription.model` — a value from the [Whisper](#whisper) or
  [Parakeet](#parakeet) table, or the address of a Whisper model of your own. An unrecognized value warns and falls back
  to the selected engine's default (`v3` for parakeet, `large-v3-turbo` for
  whisper). `transcript.json` records the concrete model used.
- `transcription.language` — force the spoken language for whisper (`"pt"`,
  `"en"`, …). Unset means whisper detects from the first window, which
  mislabels a meeting that opens in another language. Parakeet ignores this —
  v3 detects per-utterance on its own.
- `transcription.silence_threshold_db` — waveform RMS threshold used to reject
  Whisper hallucinations on silence (default `-34` dBFS). Use a lower value
  such as `-40` only if real quiet speech is being dropped; a higher value
  suppresses more background noise. Parakeet ignores this setting.
- `diarization.enabled` — split remote system audio into `participant_N`
  speakers (default off). The offline models download on first use.
- `diarization.identify_speakers` — match clusters against the local voiceprint
  library (default on; has no effect until profiles are enrolled).
- `diarization.max_speakers` — expected upper bound for remote speakers,
  clamped to 2–20 (default 8). Set it near the largest call you normally have:
  a needlessly high cap can split one real voice into several clusters on a
  long, noisy recording.
- `diarization.match_threshold` — maximum cosine distance for accepting a
  known voice (default `0.42`; lower is stricter).
- `diarization.match_margin` — minimum lead over the second-best profile
  (default `0.08`; higher is stricter). Tune thresholds against your own
  validation calls rather than making them looser after a single miss.
- `auto_record.zoom` — automatically start and stop recordings from Zoom's
  audio activity (default off). A recording started from the menu during a
  call (or up to a minute before it) follows that call: it stops with it, and
  back-to-back meetings are split. One started outside a call stays manual, and
  a later call neither stops nor splits it. When Zoom's audio runs on from one
  meeting into the next, the change is seen by the meeting window closing and
  coming back with other people or a new `CptHost` helper process (needs
  `call_names`).
- `auto_record.telemost` — the same for the native Yandex Telemost desktop app
  (`ru.yandex.desktop.telemost`, default off).
- `auto_record.talk` — the same for the Kontur Talk desktop app (`kontur.talk`,
  default off). It starts once Talk has both the microphone and the sound open.
- `auto_record.browsers` — the same for Google Meet, Zoom and Telemost in a
  browser tab (default off). Needs the Accessibility permission: any page can use
  the microphone, and so does the screen before joining, so while a browser
  has the microphone open quill looks at its windows' front tabs for a meeting
  address and the button that leaves the call (pages in English or Russian).
  The call then goes on in any tab until the browser lets the microphone go or
  the page is back at joining. Chrome keeps its pages from accessibility until
  asked, so quill turns that on for the call and off a minute after it; the
  start is then noticed a few seconds later. Tried in Yandex Browser, Chrome, Safari,
  Firefox and Comet. Any other browser on Chromium found on the Mac (Edge, Arc,
  Dia, Brave, Opera, Vivaldi and the like) is looked for too. Speakers' names aren't
  read off the page. A call joined without a microphone isn't noticed.
- `auto_record.start_delay_seconds` — continuous meeting-app audio before
  automatic start (default 3 seconds), filtering notification sounds and
  device churn. It is also the confirmation delay before splitting on a new
  Zoom meeting-host process.
- `auto_record.stop_delay_seconds` — inactive meeting-app audio before
  automatic stop (default 20 seconds), allowing short reconnects and device
  switches. A confirmed new Zoom meeting does not wait for this delay: it gets
  a separate session immediately.
- `call_names.enabled` — name voices after the Zoom, Telemost or Kontur Talk tile that is
  speaking, and split back-to-back Zoom meetings (default off; see
  [Names from the call window](#names-from-the-call-window)).
- `call_names.screen` — find the active speaker by the green frame on screen
  (on when `call_names` is; needs Screen Recording).
- `call_names.my_name` — your display name in calls, or a list, to tell your own
  tile from the others'. Default: your macOS full name and login.
- `ui_language` — `"en"` (default) or `"ru"`: quill's menus, windows,
  notifications and assistant answers. Not the language of the meetings.
- `mic_voice_processing` — Apple's echo cancellation on the mic (default off).
  Set `true` when recording meetings through the speakers, so playback doesn't
  bleed into the mic track and get transcribed twice as "me". The trade: while
  the voice unit is live, macOS ducks other playback slightly (`.min` ducking
  is configured, but it can't be zeroed). On headphones there's no echo to
  cancel, so raw capture is the better default.
- `preferred_input` — microphone to keep as the macOS default input:
  `"built-in"` for the Mac's own mic, or a device-name substring such as
  `"Yeti"`. Bluetooth headphones switch the default input to their headset mic
  every time they reconnect, which also drops them into the low-quality
  hands-free profile and cuts a running mic track. With this set, quill
  switches back when the default input changes within five seconds of a device
  connecting or disconnecting. A Bluetooth headset mic is replaced whenever it
  is the default, even if you picked it, so it is never recorded from. Any other
  mic you choose yourself in System Settings is left alone. With the lid closed
  the Mac's own mic delivers only silence, so quill uses another connected one
  (a headset only if there is nothing else) and goes back when you open the lid. Unset (default)
  means quill never changes the default input.
- `on_stop` — shell command spawned with the session directory as its
  argument, **after the transcript is written** (or right after recording if
  transcription is disabled). Wire it to whatever comes next: summarization,
  filing, indexing.

## Forgotten recordings and disk space

A manual recording can stop by itself after some minutes in which neither
track had audible sound and no call was detected, and after some hours in any
case. Both are off by default; set them in Settings or in the config:

```json
"auto_stop": { "silence_minutes": 15, "max_hours": 4 }
```

Recordings that follow a call stop when the call ends. Any recording stops cleanly when free space drops below 500 MB, and a
recording that starts with less than 2 GB free shows a warning. Each stop
sends a notification with the reason.

```json
"disk": { "warn_gb": 2, "stop_mb": 500 }
```

`0` disables a limit. `launchctl bootout`/SIGTERM and ^C close the current
recording cleanly before quill exits.

## Live transcript and "what was just said?"

Optional, off by default. While recording, both tracks also go through a
streaming model (Nemotron 0.6B multilingual via FluidAudio, on the Neural
Engine, ~6× faster than real time). Lines appear in a floating window (`me` in
blue, `them` in orange) and are appended to `live.md` in the session folder.
Each line first appears in grey as the streaming draft; when the speaker
pauses, the utterance's audio is re-transcribed with Whisper, or GigaAM when it
is the chosen engine (about 1 s per line), and the line turns black. The model is
loaded for the duration of a recording (~1.5 GB of RAM for Whisper); set
`"refine": false` under `live` to keep only the draft. The final
`transcript.md` is still made by the offline engine after the meeting.

Remote voices are told apart too. Each finished `them` utterance gets a
WeSpeaker voice embedding (10–20 ms, the same model as the offline
diarization) and joins the nearest voice heard so far in this meeting, or
starts a new one (`speaker 1`, `speaker 2`, …, each in its own colour).
Utterances longer than 4 s are scanned in 2 s windows; where the voice changes
without a pause, the line is split at the re-pass's word timings. A voice is named
from your voiceprint library (see above) once its averaged embedding, or two
of its utterances, match a profile; earlier lines are relabelled, and two
voices that turn out to be one person are merged. At the end of the recording
`live.md` is rewritten with the final labels. Labels can still be wrong at the start of a call and
for similar voices. Click a voice's label in the window to type who it is:
every line of that voice in this meeting takes the name, voiceprints no longer
override it. **Someone else** in the same dialog takes a wrong name off when you
don't know the right one. The final transcript follows both. With **Remember this voice
for future meetings** ticked, the voice is also saved to the
voiceprint library under that name (added to an existing profile of the same
name), so later live windows and offline transcripts recognise it. Only clean
speech counts: the 70% of the voice's utterances nearest its centre and within
cosine distance 0.4; at least 20 s of it is needed, otherwise the title bar
says how much there is and you can click again later. Undo with
`quill voices remove <name>` or in Settings → Voices. `"remember_voices": true`
under `live` ticks that box beforehand; `"speakers": false` turns voice labels
off.

The window keeps following new lines while its scroll bar is at or near the
bottom and stops when you scroll up.

### Names from the call window

Optional, off by default: `call_names.enabled`. It names voices in the live
window and in the final transcript, and saves the names shown in the call to
`call-tiles.json` in the session folder.

In Zoom, quill reads who is speaking. Names and places of the video tiles
come from Zoom's accessibility tree (English Zoom UI; needs the Accessibility
permission for quill). Up to 7.1.9 the tree also marked the active speaker;
7.2.5 does that only while VoiceOver runs, so quill looks for the green frame
around the tile on screen: twice a second it captures Zoom's meeting window
alone, in memory, and drops the picture. That needs the Screen Recording
permission (System Settings → Privacy & Security → Screen & System Audio
Recording); set `"screen": false` under `call_names` to turn it off. While
the window is in another Space its tree can't be read, so the framed tile's
label is read off the picture (Vision, on this Mac) and matched to names
already seen. While you share your screen, the tiles are read off Zoom's small
floating window. Nothing leaves the machine. An utterance only joins voices heard from the same tile,
voices from different tiles never merge, and a voice without a hand-given or
voiceprint name takes its tile's name. On somebody's own account the main voice
takes the account's name even if a voiceprint resembles it. A meeting room is one tile for several
people, so a second voice from it shows as `Room · 2`. Your own tile is
recognised by your macOS full name or login (set `"my_name"`, one name or a list,
under `call_names` if the call shows another), or else by when you speak, and ignored. Zoom marks nobody in a call
of two; there, remote speech is credited to the other tile. Within one tile a wider spread
(0.65) still counts as the same voice, and a voiceprint name stays with one
tile.

The native Telemost app has neither tiles nor names in its accessibility tree,
but outlines every speaking tile in green. quill finds the outlines in the
picture of Telemost's own window, in any layout, windowed or full screen, and
reads each name off its tile (on this Mac, with Vision); this needs only Screen
Recording. Telemost can outline several people at once: your own tile is set
aside, and with two others outlined nobody is credited. While you share your
screen, the tiles are read off Telemost's floating panel. When Telemost stops
redrawing its window (covered by another one or minimized), names pause after
5 seconds until it draws again.

Kontur Talk also outlines speaking tiles, in colours that change with the
season, so quill looks for a line around the tile, whatever its colour, and
reads the name in the tile's corner. Names hidden in Talk's layout menu can't be
read. While you share your screen or switch away, Talk moves the tiles to a small
panel that it keeps out of screen captures, so names come only while the meeting
window itself is drawn.

The same tiles split automatic Zoom recordings when you go straight from one
meeting into the next: Zoom may keep its audio running, so the audio monitor
sees one call. When the meeting window comes back after closing and at least
half of the other participants are new, the recording is cut and a new one
starts; the same people coming back (say, from another Space) keep it going.

### Calls and names from a browser

Optional, off by default: `"browser_extension": {"enabled": true}`. quill then
listens on `127.0.0.1:47391` for the [browser extension](../browser/README.md), or
one of your own ([protocol](../browser/PROTOCOL.md)). Only programs you allowed in
Settings → Calls are heard; web pages are always turned away. Their keys' hashes
are in `~/Library/Application Support/quill/connections.json`.

With `auto_record.browsers` on, a reported call is recorded from joining to
leaving, also in a background tab and without Accessibility. When quill notices the same
call by itself, it stays one recording. With `call_names.enabled` on, the names it
reports are used like those from Zoom's tiles.

### Assistant

Optional, off by default, and the one feature that sends anything off the Mac.
You give it an OpenAI-compatible chat endpoint and a model; there is no default
server. The transcript so far goes there only when you ask, never in the
background.

A global hotkey (default ⌃⌥Space, no Accessibility permission needed) sends
the transcript to an LLM and shows a short answer: what was said in the last
two minutes, what the current phrase refers to from earlier, and what was asked
of you. Type a question in the answer window to ask something else. Two buttons under
the live transcript give one-click summaries: **Last 2 min** and **Asked of me**
(requests, assignments and open questions addressed to you over the whole
meeting, open ones first). Only enable this with an endpoint you are allowed to
send meeting content to. A model served on this Mac works too.

```json
"live": {
  "enabled": true,
  "show_window": true,
  "chunk_ms": 1120,
  "text_size": 13,
  "assist": {
    "enabled": true,
    "hotkey": "ctrl+alt+space",
    "endpoint": "https://api.example.com/v1/chat/completions",
    "model": "model-name",
    "auth_scheme": "Bearer",
    "my_names": ["Ann", "Annie"]
  }
}
```

The token is read from `QUILL_ASSIST_TOKEN`, else from the login keychain
(service `quill-assist`). Store it once in Settings → Assistant or with
`quill assist-token --from-env MY_TOKEN` (or pipe it on stdin); a server on
`localhost` needs none. The first
live session downloads and compiles the model (~4 minutes); later ones start in
under a minute.

### Call probe (developer)

`"call_probe": true` under `live` makes each recording log what changes in
the Zoom / Telemost windows' accessibility tree, once a second, to
`call-probe.log` in the session folder (times are seconds since the start of
the recording, so they line up with `live.md`). It is there to find out
whether the call app marks the active speaker, so live voices could take
account names. It needs the Accessibility permission for the installed `quill`
(System Settings → Privacy & Security → Accessibility); quill asks for it once.
The log contains participant names and any visible chat text and stays local.

`quill call-probe --full --out FILE --seconds 60` logs every attribute of Zoom's
meeting window next to who the green frame shows, for finding a new mark when
Zoom changes. Run the installed `quill` through `launchctl submit` so quill's own
permissions apply (they go by path). launchd restarts a submitted job when it
exits, which overwrites the log: give it more seconds than you need, copy the
log, then `launchctl remove` the job.

## CLI

```sh
quill                        # run the menu-bar daemon (^C to quit)
quill run --out <dir>        # custom recordings root (default ~/Recordings)
quill doctor                 # check permissions, recordings folder, models
quill reprocess <session>    # regenerate an old transcript with current config
quill voices enroll <name> <audio...>
quill voices label <session-dir> <participant_N> <name>
quill voices list
quill voices remove <name-or-id>
quill install --launch-at-login   # the same as "Open at login", and start now
quill install --uninstall         # undo it and quit
quill setup-gigaam [--use]   # download the GigaAM engine
quill listen                 # print what a browser extension reports
quill assist-token --from-env MY_TOKEN   # store the assistant's token
quill live-test <audio>      # streaming-model speed/accuracy on a file
quill live-replay <session> --out <dir> [--ask]  # replay a recording live
```

## Stack

- **Swift** — single SPM executable target
- **Core Audio process tap** (`AudioHardwareCreateProcessTap`, macOS 14.2+) —
  system audio capture via a private aggregate device
- **Core Audio process activity** — Zoom, native Telemost and Kontur Talk call-boundary
  detection without Accessibility permissions or UI scripting
- **AVAudioEngine** — mic capture
- **AVAudioFile** — streaming AAC encode into CAF
- **WhisperKit / Whisper large-v3-turbo** — on-device Core ML transcription
  (default)
- **FluidAudio / Parakeet** — the same, faster and less accurate
- **ONNX Runtime / GigaAM v4** — optional, for Russian
- **FluidAudio / Pyannote Community-1 + WeSpeaker + VBx** — optional offline
  speaker diarization and voice embeddings
- **NSStatusItem**, a few small windows — the whole UI

## Gotchas

- A global tap records *everything* the Mac plays — notification dings,
  music, all of it. Don't play Spotify during meetings (or ask for a
  per-process picker if it bothers you).
- If recordings come out silent, check System Settings → Privacy & Security →
  Screen & System Audio Recording.
- Parakeet v2 (`"model": "v2"`) is English-only — it will happily return
  English-looking nonsense for other languages rather than failing. v3 is the
  default for that reason.
- Whisper's language detection reads only the first 30s window. Set
  `transcription.language` for any meeting that might not open in the language
  it's mostly conducted in.
- Remote-speaker diarization sees the mixed `system.caf` track. It can label
  sequential turns and detect overlaps, but ASR cannot reliably assign words
  when two people speak on top of each other.
- Diarization clusters are estimates, not identities. Long, noisy recordings
  can over-split one person; keep `diarization.max_speakers` close to the
  plausible participant count.
- Voice identification is deliberately conservative. Use several samples from
  different calls and keep `participant_N` when a match is ambiguous.
- Automatic recording starts when Zoom, Telemost or Kontur Talk connects to computer
  audio, not when the meeting window opens. Calls joined without computer audio
  are intentionally ignored.
- The binary embeds its Info.plist (`__TEXT,__info_plist`) so TCC can
  attribute permissions to quill itself when the bare binary runs as a
  LaunchAgent.
