// Looks at a meeting page once a second (oftener for who is speaking) and
// tells background.js what it sees.
(() => {
  if (globalThis.quillContent) return
  globalThis.quillContent = true
  const api = globalThis.browser ?? globalThis.chrome
  const engine = globalThis.quillEngine
  const heartbeat = 4000

  let site
  let wantsNames = false
  let rtc = { connected: false, ever: false, mic: false }
  let on = false
  let call
  let sent = ''
  let sentAt = 0
  let line
  let timer

  document.addEventListener('quill-rtc', event => { rtc = JSON.parse(event.detail) })
  document.dispatchEvent(new CustomEvent('quill-ask'))

  const ask = message => {
    // After the extension is updated or removed, this copy is an orphan.
    if (!api.runtime?.id) return stop()
    return api.runtime.sendMessage(message).catch(() => {})
  }

  const loadRules = async () => {
    const answer = await ask({ type: 'rules', host: location.hostname })
    if (!answer) return
    site = answer.site
    wantsNames = answer.names
  }

  const paths = () => {
    const own = location.pathname
    // Zoom keeps the call in a frame of its own.
    try {
      return [own, window.top.location.pathname]
    } catch {
      return [own]
    }
  }

  const report = async more => {
    const service = site.name ?? location.hostname
    // The call ends when this line does, however the page goes away.
    if (!line) {
      line = api.runtime.connect({ name: JSON.stringify({ call, service }) })
      line.onDisconnect.addListener(() => { line = undefined })
    }
    const answer = await ask({ type: 'call', report: { call, service, in_call: true, ...more } })
    if (answer) wantsNames = answer.names
  }
  const hangUp = () => {
    line?.disconnect()
    line = undefined
  }

  const tick = () => {
    const code = site && engine.meeting(site, paths())
    const now = code !== undefined && !!site && engine.inCall(site, document, rtc, on)
    if (now && (!on || (code && code !== call))) {
      hangUp()
      call = code || `${location.hostname}#${Date.now()}`
      sent = ''
    }
    on = now
    if (!on) return hangUp()
    const more = wantsNames ? engine.people(site, document) : {}
    const text = JSON.stringify(more)
    if (text === sent && Date.now() - sentAt < heartbeat) return
    sent = text
    sentAt = Date.now()
    report(more)
  }

  const loop = () => {
    if (!api.runtime?.id) return stop()
    try {
      tick()
    } catch (error) {
      console.warn('quill:', error)
    }
    timer = setTimeout(loop, on && wantsNames && site?.people ? 300 : 1000)
  }
  const stop = () => {
    clearTimeout(timer)
    clearInterval(renew)
  }

  // Edited or updated rules reach an open page too.
  const renew = setInterval(loadRules, 60_000)
  // Before the page goes: Firefox may keep it, and the line, for the Back button.
  addEventListener('pagehide', () => {
    hangUp()
    on = false
  })
  // From options.html: rules were saved.
  api.runtime.onMessage.addListener(message => { if (message.type === 'reload') loadRules() })
  loadRules().then(loop)
})()
