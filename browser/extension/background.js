// Keeps the list of sites, watches the pages the user allowed, and passes what
// they see to quill on this Mac (../PROTOCOL.md). Only quill and the list's
// address are ever contacted.
if (typeof importScripts === 'function') importScripts('catalog.js')

const api = globalThis.browser ?? globalThis.chrome
const catalog = globalThis.quillCatalog
const quill = 'http://127.0.0.1:47391/v1'
const updateEvery = 6 * 3600 * 1000

const browserName = () => {
  const agent = navigator.userAgent
  const known = [[/Firefox\//, 'Firefox'], [/YaBrowser\//, 'Yandex Browser'], [/Edg\//, 'Edge'], [/OPR\//, 'Opera'], [/Vivaldi\//, 'Vivaldi']]
  return known.find(([pattern]) => pattern.test(agent))?.[1] ?? navigator.userAgentData?.brands.map(one => one.brand).find(one => !/not|chromium/i.test(one)) ?? 'Chromium'
}

const stored = keys => api.storage.local.get(keys)

let making
const key = () => (making ??= (async () => {
  const { key } = await stored('key')
  if (key) return key
  const made = [...crypto.getRandomValues(new Uint8Array(32))].map(one => one.toString(16).padStart(2, '0')).join('')
  await api.storage.local.set({ key: made })
  return made
})())

// state: 'ready', 'stranger' (not allowed yet) or 'away' (quill isn't there).
const ask = async (path, body) => {
  try {
    const response = await fetch(quill + path, {
      method: body ? 'POST' : 'GET',
      headers: { Authorization: `Bearer ${await key()}`, ...(body && { 'Content-Type': 'application/json' }) },
      body: body && JSON.stringify(body),
      signal: AbortSignal.timeout(3000),
    })
    const answer = await response.json().catch(() => ({}))
    return { state: response.ok ? 'ready' : response.status === 401 ? 'stranger' : 'error', ...answer }
  } catch {
    return { state: 'away' }
  }
}

const show = recording => {
  api.action.setBadgeBackgroundColor({ color: '#d33' })
  api.action.setBadgeText({ text: recording ? '●' : '' })
}

// MARK: Sites

const sites = async () => {
  const [bundled, saved] = await Promise.all([
    fetch(api.runtime.getURL('sites.json')).then(response => response.json()),
    stored(['own', 'fetched', 'added']),
  ])
  return catalog.merge({ ...saved, bundled })
}

const update = async force => {
  const { checkedAt = 0, source } = await stored(['checkedAt', 'source'])
  if (!force && Date.now() - checkedAt < updateEvery) return
  await api.storage.local.set({ checkedAt: Date.now() })
  try {
    const response = await fetch(source || catalog.source, { cache: 'no-cache', credentials: 'omit' })
    if (!response.ok) throw new Error(`HTTP ${response.status}`)
    const list = await response.json()
    if (!Number.isInteger(list.revision) || !Array.isArray(list.sites)) throw new Error('not a list of sites')
    await api.storage.local.set({ fetched: list, updateProblem: '' })
    await watch()
  } catch (error) {
    await api.storage.local.set({ updateProblem: `${error.message}` })
  }
}

const allowed = async () => {
  const { off = [] } = await stored('off')
  const patterns = [...new Set((await sites()).filter(site => !off.includes(site.id)).flatMap(site => site.hosts.map(catalog.pattern)))]
  const granted = await Promise.all(patterns.map(origin => api.permissions.contains({ origins: [origin] }).catch(() => false)))
  return patterns.filter((_, i) => granted[i])
}

const scripts = matches => [
  { id: 'page', js: ['page.js'], world: 'MAIN', runAt: 'document_start', allFrames: true, matches },
  { id: 'content', js: ['engine.js', 'content.js'], runAt: 'document_idle', allFrames: true, matches },
]

// Have the scripts run on the allowed sites, one change at a time.
let watching = Promise.resolve()
const watch = () => (watching = watching.then(watchNow).catch(error => console.warn('quill:', error)))
const watchNow = async () => {
  const matches = await allowed()
  const before = await api.scripting.getRegisteredContentScripts()
  const known = before[0]?.matches ?? []
  if (before.length && JSON.stringify([...known].sort()) === JSON.stringify([...matches].sort())) return
  if (before.length) await api.scripting.unregisterContentScripts()
  if (!matches.length) return
  await api.scripting.registerContentScripts(scripts(matches))
  // Pages already open.
  for (const tab of await api.tabs.query({ url: matches })) await inject(tab.id)
}

const inject = async tabId => {
  for (const { js, world } of scripts([])) {
    await api.scripting.executeScript({ target: { tabId, allFrames: true }, files: js, ...(world && { world }) }).catch(() => {})
  }
}

// MARK: Messages

// In order: a call's end must not overtake its last report.
let telling = Promise.resolve()
const tellCall = report => (telling = telling.then(() => ask('/call', report)))

api.runtime.onConnect.addListener(line => {
  line.onDisconnect.addListener(async () => {
    const answer = await tellCall({ ...JSON.parse(line.name), in_call: false })
    show(answer.recording)
  })
})

const handlers = {
  async rules({ host }) {
    update()
    const [list, { off = [] }, status] = await Promise.all([sites(), stored('off'), ask('/status')])
    const site = catalog.siteFor(list, host)
    return { site: off.includes(site?.id) ? undefined : site, names: status.names === true }
  },
  async call({ report }) {
    const answer = await tellCall(report)
    show(answer.recording)
    return { names: answer.names === true }
  },
  pair: () => ask('/pair', { name: `Quill · ${browserName()}` }),
  async status() {
    const answer = await ask('/status')
    show(answer.recording)
    return answer
  },
  async changed() {
    await watch()
    for (const tab of await api.tabs.query({ url: await allowed() })) api.tabs.sendMessage(tab.id, { type: 'reload' }).catch(() => {})
    return {}
  },
  async update() {
    await update(true)
    return stored(['updateProblem', 'fetched'])
  },
}

api.runtime.onMessage.addListener((message, sender, reply) => {
  const handler = sender.id === api.runtime.id && handlers[message.type]
  if (!handler) return false
  handler(message).then(reply, error => reply({ state: 'error', error: `${error}` }))
  return true
})
api.permissions.onAdded.addListener(watch)
api.permissions.onRemoved.addListener(watch)
api.runtime.onInstalled.addListener(watch)
api.runtime.onStartup.addListener(() => { watch(); update() })
