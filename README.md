<p align="center"><img src="docs/icon.png" width="96" alt="quill"></p>

# quill

A fully local meeting recorder and transcriber. Quill records your mic and the call's audio as separate tracks, transcribes them on-device, and writes a timestamped `me` / `them` transcript. Nothing leaves the machine, unless you turn on the optional assistant and give it a server to ask.

## What's new in this fork

Compared with the [original quill](https://github.com/digimata/quill):

- **An app like any other**: open Quill from Applications, no terminal window; it can open at login.
- **Calls record themselves**: Zoom, Yandex Telemost and Kontur Talk apps, and Google Meet, Zoom and Telemost in a browser, from joining to leaving.
- **A browser extension** for Chromium and Firefox: notices calls in any tab and names who speaks where a site's rules tell. Sites are added without updating it or quill, and your own extension can [talk to quill too](browser/PROTOCOL.md).
- **Who said what**: remote voices are told apart and named, from the call window or from voices you saved.
- **Live transcript** in a window during the meeting, and an optional assistant that answers "what was just said?" through a server you choose.
- **Your choice of speech model**: Whisper by default, GigaAM for Russian, Parakeet for speed, or a Whisper model of your own.
- **Headphones no longer take over the microphone**, and a forgotten recording stops by itself.
- **A Settings window** for the main options, in English and Russian.

Whatever watches calls, changes the microphone, stops a recording by itself or sends text to a server is off until you turn it on. The full list is in the [changelog](CHANGELOG.md).

## 1. Install

```sh
./scripts/build-macos
./scripts/install-macos   # with sudo, also adds the quill command
```

This puts **Quill** into Applications. Open it like any other app: it lives in the menu bar, as a feather, and needs no terminal. To have it always there, turn on **Settings… → General → Open at login**.

Requires macOS 15+. Apple Silicon is recommended for transcription speed.

## 2. Usage

1. Click the feather in the menu bar and choose **Start recording**. First use asks for microphone and system audio permissions.
2. Choose **Stop recording** when the meeting ends. Transcription starts automatically.
3. The transcript lands in `~/Recordings/<yyyy.MM.dd-HHmm>/transcript.md`, next to the audio.

For calls in a browser, add the [browser extension](browser/README.md).
If a site doesn't work there, see [what to do](browser/README.md#your-site-or-browser-isnt-supported).

To update, run `git pull` and the two scripts above. What is new is on the [releases](https://github.com/kukutz/quill/releases) page; **Watch → Custom → Releases** there tells you of new ones.

See the [macOS documentation](macos/README.md) for configuration, the CLI, and troubleshooting.

Turn on what you need in **Settings…** in the same menu.

**Setting it up with an AI agent?** Point it at [AGENTS.md](AGENTS.md): what to turn on to get the most out of quill, with a ready config.

## 3. Platforms

| Platform | Status | Documentation |
|---|---|---|
| macOS 15+ | Working | [macOS](macos/README.md) |
| Windows 11 | Capture probe planned | [Windows](windows/README.md) |
| Linux | Capture probe proposed | [Linux](linux/README.md) |

Each platform is a native, independent implementation. They share the session layout, transcript format, and test fixtures, not source code. See [docs/architecture.md](docs/architecture.md).

## 4. License

[MIT](LICENSE). Sibling of [parrot](https://github.com/humanitas-labs/parrot).
