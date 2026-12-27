# quill's browser extension

Tells quill when a call in a browser tab starts and ends, whichever tab is in
front, and who is speaking. One folder for Chrome and everything on Chromium
(Edge, Brave, Yandex Browser, Comet, …) 121+ and for Firefox 128+. Without it
quill still notices Google Meet, Zoom and Telemost through Accessibility, but
only in the front tab of a window and without names.

It is made so that it hardly ever needs a new version:

| What changes | What to update |
|---|---|
| A site changed its page | [`sites.json`](extension/sites.json): every extension fetches it by itself within 6 hours |
| A new site | the same, or a click on the extension's icon there: a call is told by its connection and microphone, without rules |
| Something only you need | your own rules in the extension: [SITES.md](SITES.md) |
| It can't do what you want | write your own extension, or have an AI write it: [PROTOCOL.md](PROTOCOL.md) |

quill itself knows no sites at all here, only the protocol.

## Install

1. In quill: **Settings… → Calls → Listen to the browser extension**. For
   recording by itself, **Calls in a browser** must be on too; for names,
   **Take names from the call window**.
2. In a Chromium browser: `chrome://extensions` → **Developer mode** → **Load
   unpacked** → the folder `browser/extension`. Keep the folder: the browser
   reads it from there.
   In Firefox: `about:debugging` → **This Firefox** → **Load Temporary Add-on** →
   `browser/extension/manifest.json`. Firefox forgets it when it quits; one that
   stays has to be signed by Mozilla first.
3. Click the extension's icon → **Connect**, allow the call sites, then click
   **Allow** in quill's Settings.

A site that comes with newer rules needs one more click on **Allow** in the
extension: a browser gives access to a new site only when the user agrees.

## Your site or browser isn't supported

**The site.** Try them in this order, stop when it is enough:

1. In the call, click the extension's icon and turn on **Notice calls on …**.
   Recording then starts and stops by itself, without names. The microphone has to
   be on at least once.
2. For names, or if that misses calls, the site needs rules: a few lines of JSON,
   put into the extension on its *Site rules* page. They work at once. Write them
   by [SITES.md](SITES.md), or give the request below to an AI agent.
3. To give them to everybody, open a pull request to `kukutz/quill`, branch `master`,
   that adds them to [`sites.json`](extension/sites.json). GitHub offers the repository
   this one was forked from first: change that. Nobody has to update anything
   afterwards, only allow the new site once.
4. No agent and no wish to write rules:
   [report the site](https://github.com/kukutz/quill/issues/new?template=site.yml).

**The browser.**

- On Chromium, 121 or later: this extension should work as it is.
- Firefox, 128 or later: it works, but until it is signed Firefox forgets it on quitting.
- Safari: there is no extension. quill notices Google Meet, Zoom and Telemost there
  by itself, in the front tab and without names. For more, someone has to
  write an extension that speaks the [protocol](PROTOCOL.md).
- Any other: the same protocol. quill needs no change for it.

**A request for your agent.** Fill in the site and copy:

> quill records calls on my Mac, and its browser extension doesn't know the names on
> SITE. Read `browser/SITES.md` in https://github.com/kukutz/quill and follow
> "Working rules out" there. Ask me to join a test call and to do what you need seen. Give me
> the finished JSON to paste into the extension's *Site rules* page, and tell me what you
> could not check. When I confirm that it works, ask me whether to share it. If I agree, add it to
> `browser/extension/sites.json`, raise `revision` and open a pull request to
> `kukutz/quill`, branch `master`, not to its parent repository. Say there what was checked
> and what wasn't, and leave out people's names and meeting links.

For a browser:

> quill records calls on my Mac, and has no extension for BROWSER. Read
> `browser/PROTOCOL.md` in https://github.com/kukutz/quill and write one that reports
> my calls to it. Reuse `browser/extension` where the browser allows. Don't change quill. Check it with
> `quill listen`, then with a real call.

## What it sees and sends

It runs only on the sites you allowed. What it sees there goes to quill on this
Mac (`127.0.0.1`) and nowhere else, and names only when quill is set to take
them. The one request to the internet is for `sites.json`; it says nothing about
you. You can point it at a list of your own on the *Site rules* page. Rules are data,
never code: the worst a bad one can do is to report a wrong call or name.

## Known limits

- Without rules a call is noticed once the microphone is on: joining muted and
  staying so isn't. Rules have no such limit.
- Names have rules for Google Meet, Zoom, Telemost and Jitsi Meet; other sites
  only start and stop the recording until someone writes theirs.
  Zoom doesn't mark the user's own tile; quill knows that voice by the microphone.
- While a meeting's tab is out of sight, the site may stop drawing who speaks.
  quill then goes by the voices it has already heard under a name.

## Development

`node browser/test/run.mjs` runs the extension in Chrome and Firefox (headless, with empty
profiles) against a made-up call page and `quill listen`. Quit Quill first
if its browser extension setting is on: they use one port.
