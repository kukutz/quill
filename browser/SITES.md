# Site rules

How quill's extension tells a call on a site and finds the people in it. Rules
are JSON: shared ones are in [`extension/sites.json`](extension/sites.json), your
own go on the extension's *Site rules* page and win over shared ones with the same
`id`. Saved rules work at once, on open pages too.

```json
{
  "id": "example",
  "name": "Example Meet",
  "hosts": ["meet.example.com", "*.example.org"],
  "path": "^/room/([a-z0-9-]+)",
  "in_call": [{ "button": "^leave|^end call" }],
  "lobby": [{ "button": "^join" }],
  "people": {
    "each": "[data-participant]",
    "name": { "css": ".name" },
    "me": { "css": ".you-badge" },
    "speaking": { "css": ".volume", "changed": 900 }
  }
}
```

| Field | |
|---|---|
| `id`, `hosts` | Required. `*.example.org` covers `example.org` too |
| `name` | For quill's log |
| `path` | Pattern of a meeting's address. Its first group is the meeting's code. Other pages of the site are left alone |
| `in_call` | Something the page has only during a call. The button that leaves is best |
| `lobby` | Something it has only before or after. Checked when `in_call` isn't found; with neither in sight the call goes on |
| `people.each` | CSS selector of one person's tile |
| `people.name`, `.speaking`, `.me` | Looked for inside the tile: the name; whether they speak; whether it is the user |
| `me` | The user's own name, if it is somewhere else on the page |

Without `in_call` a call is told by the page's WebRTC connection and microphone,
so `id` and `hosts` alone can be enough.

## Probes

Everything in `{…}` is a probe. It is true when it finds something, and gives
that thing's text. In a list, the first that finds something counts. Patterns
are JavaScript regular expressions, ignoring case.

| Key | |
|---|---|
| `css` | Elements to look at; without it, the tile itself. The selector may name what is around the tile too: `.active .name`. ` >>> ` steps into a shadow root. The page's floating window (picture-in-picture) is searched too |
| `button` | Instead of `css`: buttons whose label or text fits the pattern |
| `attr` | Take this attribute, not the text |
| `style`, `pseudo` | Take this computed style (`"border-top-color"`), of `"::before"` or `"::after"` if named |
| `matches` | The text must fit the pattern; its first group, if any, is the result |
| `changed`, `times` | The element or something in it changed its class or style at least `times` (2) times in the last `changed` milliseconds. Volume meters do that, whatever their classes are called |
| `visible` | `true`: only elements that take up space |
| `not` | True when the probe inside finds nothing |

## Working rules out

For a person or an AI agent. It takes a call with somebody else in it who talks:
a second device or a friend. An agent that can't see the user's browser asks the
user to paste the snippet into the page's console and send back the result.

1. **Look at three moments:** before joining, in the call, after leaving. Take a
   button found only in the call for `in_call` and one found only outside for `lobby`.
2. **Find the tiles.** This notes what moves for 10 seconds, then prints the page's
   buttons, and each moving element with the ones around it:

   ```js
   (async () => {
     const moved = new Map()
     const watch = new MutationObserver(all => all.forEach(({ target }) => moved.set(target, (moved.get(target) ?? 0) + 1)))
     watch.observe(document, { subtree: true, attributes: true, attributeFilter: ['class', 'style'] })
     await new Promise(done => setTimeout(done, 10_000))
     watch.disconnect()
     const around = one => { const up = []; for (; one && up.length < 8; one = one.parentElement) up.push(one.cloneNode().outerHTML.slice(0, 200)); return up.join('\n  in ') }
     const buttons = [...document.querySelectorAll('button, [role="button"]')].map(one => one.ariaLabel || one.title || one.textContent.trim().slice(0, 60))
     console.log(['BUTTONS', ...new Set(buttons), 'MOVING', ...[...moved].sort((a, b) => b[1] - a[1]).slice(0, 12).map(([one, times]) => `${times}x ${around(one)}`)].join('\n'))
   })()
   ```

   Run it while the other person talks, and again while everybody is silent. What moves
   only in the first is the mark of speech. The element around it that is there once per person
   is `each`. It finds nothing on pages built of shadow roots: look inside those by hand.
3. **Write the rules** and save them on the *Site rules* page, which says what is wrong
   with them.
4. **Watch them work:** quit Quill, run `quill listen`, click **Connect** in the extension.
   If the shell doesn't know `quill`, it is `/Applications/Quill.app/Contents/MacOS/quill`.
   Go through all of these:
   - before joining: nothing; joined: `in call`; left, and the tab closed: `left`
   - the other person talks: `*` at their name; silence: at nobody's
   - three people, two of them talking in turn
   - each layout the site has, and a shared screen, yours and somebody else's: nobody new appears
     in the list, nobody is lost
   - the user's own name is after `me:`
5. **Say what you didn't check.** `speaking` left out is better than a wrong one: quill
   then tells voices apart by itself.

What the snippet prints can hold people's names. Keep them out of rules, issues and pull
requests.

## Making them last

Prefer what a site can't change lightly: button labels, `aria-` and `data-`
attributes, ids. Names like `css-1tj1k60` change with every release; use
`changed` rather than a class to see who speaks. Give labels in every language
the site may show.

To share rules, add them to `extension/sites.json`, raise its `revision` and open a
pull request to `kukutz/quill`, branch `master`: extensions take a list only if it is newer than the one they have.
