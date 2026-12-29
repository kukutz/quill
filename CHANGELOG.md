# Changelog

## 0.2.0 - 2026-12-29

The first numbered version of this fork: everything since upstream's 0.1.3.

- **Changed default:** recordings are transcribed with Whisper instead of
  Parakeet. Set `transcription.engine` to `"parakeet"` to keep the old one.
- Added Quill.app: open it from Applications, without a terminal. "Open at login"
  is in Settings, and a second copy never starts. Installing it over the bare
  binary makes macOS ask for the permissions once more.
- Added a Settings window for the main options in `config.json`, in English or
  Russian.
- Added GigaAM v4 as an engine for Russian, with a checked one-step download
  (Settings or `quill setup-gigaam`).
- Added more Whisper and Parakeet models to choose from, and Whisper models of
  your own from a folder or Hugging Face.
- Added a list of saved voices to Settings, to rename or delete them.
- Added a live transcript window with voice labels (opt-in).
- Added a text size for the live window and the assistant's answers: A− and A+ in the
  title bar, ⌘+ and ⌘−, or Settings.
- Added an assistant that answers questions about the meeting through a server
  you configure (opt-in, no default server).
- Added speaker names from the Zoom, Telemost and Kontur Talk windows, in the live window and
  the final transcript, and splitting of back-to-back Zoom meetings (opt-in).
- Added automatic recording of calls in the Kontur Talk desktop app, and of Google
  Meet, Zoom and Telemost calls in a browser (opt-in).
- Added a browser extension for Chromium browsers and Firefox: calls in a
  background tab, names of the speakers, and new sites without a new version of
  it or of quill. Any other extension can use the same open
  [protocol](browser/PROTOCOL.md) (opt-in).
- Recordings survive a crash, a kill or a power loss: the next launch finishes
  and transcribes them. Before, such a recording was lost.
- Names given in the live window now reach the final transcript, and a wrong one
  can be taken off with "Someone else".
- With the lid closed, another microphone is used instead of the built-in one,
  which is silent then (with a preferred microphone set).
- Fixed the microphone track staying empty while another app has the built-in
  microphone in voice processing (Safari or Firefox in a call).
- Added limits for forgotten manual recordings (opt-in), and a clean stop
  before the disk runs out.
- Added [AGENTS.md](AGENTS.md): what an AI agent should turn on when it sets quill
  up for you.
- With a preferred microphone set, a Bluetooth headset mic is never recorded from.
- Added the version to Settings and `quill --version`.

## 0.1.3 - 2026-08-04

- Fixed macOS route changes silently truncating capture: both tracks now have
  callback-progress health monitoring, route-change observation, and automated
  recovery that restarts a stalled track on the current audio route into a new
  numbered segment without touching audio already written.
- Introduced session metadata schema v2 (`tracks[].segments[]` with monotonic
  session-clock offsets, interruption records, and a
  complete/recovered/incomplete status); v1 sessions remain transcribable.
- Made the menu bar and notifications surface recovering, degraded, and
  incomplete capture instead of always showing a healthy recording, and
  carried the capture status into the readable transcript header.
- Added a deterministic macOS test suite covering the health state machine,
  recovery orchestration, stop races, schema compatibility, and
  offset-preserving transcript merges.
- Organized Quill as a multiplatform repository with native macOS, Windows,
  and Linux platform roots, stable macOS build scripts, and an explicit shared
  architecture boundary.

## 0.1.2 - 2026-08-02

- Made Windows WAV checkpoints durably order PCM and header updates so an
  interrupted recording remains decodable without declaring unwritten audio.
- Added subprocess crash tests that abort at every checkpoint boundary and
  verify the resulting files with an independent WAV decoder.

## 0.1.1 - 2026-08-02

- Fixed Windows capture startup so recording is reported only after the WAV
  file and WASAPI stream are ready.
- Resolved audio renderer processes to their user-facing application roots
  without broadening capture into shell, terminal, or service processes.
- Made process-loopback recording stop with a diagnostic when its target exits
  instead of silently continuing against an obsolete PID.
