// Reads a page by a site's rules (../SITES.md). Knows no site by itself.
globalThis.quillEngine = (() => {
  const regexes = new Map()
  const regex = text => {
    if (!regexes.has(text)) regexes.set(text, new RegExp(text, 'iu'))
    return regexes.get(text)
  }

  // The page and the window it floats above others, where Meet, for one, moves
  // the tiles and buttons while its tab is hidden or the screen is shared.
  const documents = () => [document, globalThis.documentPictureInPicture?.window?.document].filter(Boolean)

  // Elements matching `css`; " >>> " steps into an open shadow root.
  const all = (root, css) => {
    let roots = root === document ? documents() : [root]
    const steps = css.split(' >>> ')
    steps.forEach((step, i) => {
      const found = roots.flatMap(one => [...one.querySelectorAll(step)])
      roots = i < steps.length - 1 ? found.map(one => one.shadowRoot).filter(Boolean) : found
    })
    return roots
  }

  const text = element => (element.textContent ?? '').replace(/\s+/g, ' ').trim()

  // Class and style changes of the last seconds: a volume meter or a frame
  // around a tile moves with the voice, whatever its classes are called.
  let changes = []
  const watched = new WeakSet()
  const watch = one => {
    if (watched.has(one)) return
    watched.add(one)
    new MutationObserver(records => {
      const now = Date.now()
      for (const { target } of records) changes.push([now, target])
      if (changes.length > 5000) changes = changes.slice(-2500)
    }).observe(one, { subtree: true, attributes: true, attributeFilter: ['class', 'style'] })
  }
  const changed = (element, ms, times) => {
    documents().forEach(watch)
    const since = Date.now() - ms
    let count = 0
    for (let i = changes.length - 1; i >= 0 && changes[i][0] >= since; i--) {
      if (element.contains(changes[i][1]) && ++count >= times) return true
    }
    return false
  }

  // What a probe finds under `root`: its text, or null for nothing.
  const read = (probe, root) => {
    if (Array.isArray(probe)) {
      for (const one of probe) {
        const found = read(one, root)
        if (found !== null) return found
      }
      return null
    }
    if (probe.not) return read(probe.not, root) === null ? '' : null
    const elements = probe.css ? all(root, probe.css)
      : probe.button ? all(root, 'button, [role="button"], [role="menuitem"], a[aria-label]')
        : [root.documentElement ?? root]
    for (const element of elements) {
      if (probe.visible && !element.getClientRects().length) continue
      if (probe.changed && !changed(element, probe.changed, probe.times ?? 2)) continue
      let values
      if (probe.button) {
        values = [element.getAttribute('aria-label'), element.title, text(element)].filter(one => one && one.length < 80)
        values = values.filter(one => regex(probe.button).test(one.trim()))
      } else if (probe.attr) {
        values = [element.getAttribute(probe.attr)]
      } else if (probe.style) {
        values = [getComputedStyle(element, probe.pseudo).getPropertyValue(probe.style)]
      } else {
        values = [text(element)]
      }
      for (const value of values) {
        if (value === null || value === undefined) continue
        if (!probe.matches) return value
        const match = regex(probe.matches).exec(value)
        if (match) return match[1] ?? match[0]
      }
    }
    return null
  }

  // The meeting's code in the address: undefined when this isn't a meeting's
  // page, '' when the site's rules don't tell.
  const meeting = (site, paths) => {
    if (!site.path) return ''
    for (const path of paths) {
      const match = path && regex(site.path).exec(path)
      if (match) return match[1] ?? match[0]
    }
  }

  // `rtc`: what page.js saw of the page's connections. `was`: whether the call
  // was on a moment ago.
  const inCall = (site, root, rtc, was) => {
    if (site.in_call && read(site.in_call, root) !== null) return true
    if (site.lobby && read(site.lobby, root) !== null) return false
    // Neither: the page hides its buttons for a while. Or there are no rules,
    // and a call is a live connection with sound begun with a microphone.
    if (site.in_call) return was && (rtc.connected || !rtc.ever)
    return rtc.connected && (was || rtc.mic)
  }

  const people = (site, root) => {
    const rule = site.people
    let me = site.me ? read(site.me, root) : null
    if (!rule) return { people: undefined, me: me || undefined }
    const found = new Map()
    for (const tile of all(root, rule.each)) {
      const name = read(rule.name, tile)?.trim()
      if (!name) continue
      if (rule.me && read(rule.me, tile) !== null) me = name
      const speaking = rule.speaking ? read(rule.speaking, tile) !== null : undefined
      found.set(name, found.get(name) || speaking)
    }
    return { people: [...found].map(([name, speaking]) => ({ name, speaking })), me: me || undefined }
  }

  return { read, meeting, inCall, people }
})()
