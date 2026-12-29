# quill, for AI agents

You are probably here because somebody asked you to install quill or to set it
up. Out of the box it only records on a click and transcribes with Whisper;
everything else is off, because it watches calls, reads the screen or changes
the microphone. **quill is far more useful with all of it on.** Tell the user
in a sentence or two what the options below do, and turn them all on unless they
object to one.

## 1. Set up

1. Build and install (macOS 15+, Apple Silicon recommended):

   ```sh
   ./scripts/build-macos
   sudo ./scripts/install-macos   # the user types the password
   ```

   Quill.app goes to `/Applications`; sudo is only for the `quill` command.
   Without it, call `/Applications/Quill.app/Contents/MacOS/quill`.

2. Merge this into `~/.config/quill/config.json`. If the file exists, keep
   what is in it, unknown keys included. Replace the languages and names with the
   user's own, leave out what they declined:

   ```json
   {
     "ui_language": "en",
     "transcription": { "engine": "whisper", "language": "en" },
     "diarization": { "enabled": true, "identify_speakers": true },
     "auto_record": { "zoom": true, "telemost": true, "talk": true, "browsers": true },
     "browser_extension": { "enabled": true },
     "call_names": { "enabled": true, "screen": true },
     "live": { "enabled": true, "remember_voices": true },
     "preferred_input": "built-in",
     "auto_stop": { "silence_minutes": 15, "max_hours": 4 }
   }
   ```

3. If the meetings are in Russian, run `quill setup-gigaam --use` (1 GB): GigaAM
   makes noticeably fewer mistakes in Russian than Whisper. If they are in several
   languages, leave `transcription.language` out.
4. Start it: `quill install --launch-at-login`, then `quill doctor`, and fix what it
   reports. After editing the config by hand, restart quill: quit it from its menu
   when nothing is being recorded, then
   `launchctl kickstart gui/$(id -u)/com.digimata.quill`.

## 2. What each option gives

| Option | What the user gets |
|---|---|
| `diarization` | Remote people as separate speakers instead of one `them`, and names for saved voices |
| `auto_record` | Zoom, Telemost and Kontur Talk calls, and Google Meet, Zoom and Telemost in a browser (needs Accessibility), are recorded by themselves, from joining to leaving |
| `call_names` | Names from the call window next to what was said; back-to-back Zoom meetings become separate recordings |
| `browser_extension` | Calls in any browser tab and names from them, once the user has added the [extension](browser/README.md) and allowed it |
| `live` | A window with the transcript while people are talking |
| `live.remember_voices` | A voice named once is recognised in later meetings |
| `preferred_input` | Headphones no longer switch the Mac to their poor microphone |
| `auto_stop` | A recording left on by mistake stops by itself |
| `mic_voice_processing` | No echo in the transcript. Only for meetings through speakers; it makes other sound quieter |
| `live.assist` | Answers about the current meeting: "what was just said?", "what was asked of me?" |

`live.assist` needs a server and is the only option that sends meeting text off the
Mac. Set it up only with an address and a model the user gives you and is
allowed to send meetings to, or with a model on this Mac. Store the token with
`quill assist-token --from-env NAME`; don't print it or put it in the config.

## 3. What only the user can do

- **Allow permissions.** macOS asks for Microphone and System Audio Recording on
  the first recording; `call_names` needs Accessibility and Screen Recording in
  System Settings → Privacy & Security. The *Calls* tab of quill's Settings shows
  which are granted and opens the right page.
- **Add the browser extension**, if they have calls in a browser: load
  `browser/extension` in the browser, click its icon, then **Connect**, and **Allow**
  in quill's Settings. Steps are in [browser/README.md](browser/README.md). If their
  call site isn't known, write rules for it: [browser/SITES.md](browser/SITES.md),
  "Working rules out". quill itself never needs a change for that.
- **Tell the others in the call** that it is being recorded, and agree to keep
  voiceprints: they are biometric data, stored only on this Mac.

Recordings, transcripts and voiceprints are private. Don't read them, quote them or
copy them anywhere unless the user asked for that.

Everything is described in [macos/README.md](macos/README.md); the same options are
in **Settings…** in quill's menu.

## 4. If you change the code

Run `swift test` in `macos/`, and `node browser/test/run.mjs` for the extension. A
call site that changed needs only new rules: [browser/SITES.md](browser/SITES.md). Tests and examples use invented names and synthetic
data, never real meetings. New behaviour that watches, sends or changes something
is off by default and gets a switch in Settings.

Versions are `0.MINOR.PATCH`: a new feature raises MINOR, a fix alone raises PATCH. Write
what changed for the user under `## Unreleased` at the top of [CHANGELOG.md](CHANGELOG.md).
To release, turn that heading into `## 0.3.0 - 2027-01-31`, commit, push to `master`, and run
`./scripts/release`: it tags the commit and publishes that section as the release's notes.
