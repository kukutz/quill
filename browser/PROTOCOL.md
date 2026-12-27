# Telling quill about calls

Any program on the Mac can tell quill that a call is going on, who is in it and
who is speaking. quill's own extension is one such program; you can write
another without changing quill. Version 1, plain HTTP and JSON.

Turn on **Settings… → Calls → Listen to the browser extension**. quill then
listens on `http://127.0.0.1:47391`, on this Mac only.

## 1. Connect, once

Make up a random key of 32 characters or more, keep it, and send it with every
request:

```
Authorization: Bearer <key>
```

Ask to be let in:

```
POST /v1/pair
{"name": "My extension"}
```

quill opens its Settings, where the user clicks **Allow**. The answer is
`202 {"state": "waiting"}` until then, `200 {"state": "allowed"}` afterwards and
`403 {"state": "refused"}` after a refusal. A question lapses after 10 minutes.

## 2. Report a call

Send a snapshot when something changes, and at least every 5 seconds:

```
POST /v1/call
{
  "call": "abc-defg-hij",
  "service": "Google Meet",
  "in_call": true,
  "me": "Ann Example",
  "people": [
    {"name": "Ann Example", "speaking": false},
    {"name": "Boris Sample", "speaking": true}
  ]
}
```

| Field | |
|---|---|
| `call` | Required. Any text that stays the same during one call and differs in another; best the meeting's code from the address, by which quill also knows a call it noticed by itself |
| `service` | Required. The name for quill's log |
| `in_call` | Required. `true` while the user is in the call, not before joining. Send `false` once when it ends |
| `me` | The user's own name in the call, so that it isn't given to somebody else |
| `people` | Everybody you can see. Leave `speaking` out if you can't tell; with only two people quill works it out |

Each report replaces the one before, so a lost one does no harm. A call not
heard of for 15 seconds is over. Names are cut at 100 characters, `service` at 60, and
people after the 500th are left out. Fields quill doesn't know are ignored, and
later versions will only add optional ones.

The answer is `200 {"recording": true, "names": true}`: whether quill is
recording, and whether the user wants names. When `names` is `false`, leave
`people` and `me` out; quill drops them anyway. `GET /v1/status` answers the same
without a report.

Errors are `400` (the report is wrong; `error` says what), `401` (not allowed,
connect first) and `403` (a web page asked).

## What to know in an extension

- Ask from the background script, with `"host_permissions": ["http://127.0.0.1/*"]`
  in the manifest. Requests from web pages are refused, a content script's too.
- For Firefox, set `content_security_policy.extension_pages` to
  `script-src 'self'; object-src 'self'`: its default turns `http` into `https`.
- A message sent while a tab is closing can get lost. Keep a
  `runtime.connect()` port open during the call and report the end when it
  disconnects.

A whole background script, if a content script sends it `{call, service, people}`
every few seconds:

```js
const key = async () => {
  const saved = await chrome.storage.local.get('key')
  const key = saved.key ?? crypto.randomUUID() + crypto.randomUUID()
  await chrome.storage.local.set({ key })
  return key
}
const quill = async (path, body) => fetch(`http://127.0.0.1:47391/v1${path}`, {
  method: 'POST', headers: { Authorization: `Bearer ${await key()}` }, body: JSON.stringify(body),
})
chrome.action.onClicked.addListener(() => quill('/pair', { name: 'My extension' }))
chrome.runtime.onMessage.addListener(report => { quill('/call', { in_call: true, ...report }) })
```

- In Safari none of this has been tried.

## Trying it out

Quit Quill and run `quill listen`: it lets everybody in and prints each
report. If the shell doesn't know `quill`, it is
`/Applications/Quill.app/Contents/MacOS/quill`. Then, in another terminal:

```sh
KEY=0123456789abcdef0123456789abcdef
curl -H "Authorization: Bearer $KEY" -d '{"name":"curl"}' http://127.0.0.1:47391/v1/pair
curl -H "Authorization: Bearer $KEY" -d '{"call":"1","service":"Test","in_call":true,"people":[{"name":"Ann","speaking":true}]}' http://127.0.0.1:47391/v1/call
```
