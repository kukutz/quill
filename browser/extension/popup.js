let missing = []
let tab

const drawState = async asked => {
  const { state, recording } = asked ?? await tell('status')
  $('state').textContent = say(recording ? 'stateRecording' : `state_${state}`)
  $('connect').hidden = state !== 'stranger'
}

const drawSites = async () => {
  const { sites, off } = await loadSites()
  // Sites whose rules came without the user having allowed them.
  missing = []
  for (const site of sites.filter(site => !off.includes(site.id))) {
    const origins = site.hosts.map(catalog.pattern)
    if (!await isGranted(origins)) missing.push({ site, origins })
  }
  $('more').hidden = !missing.length
  $('missing').textContent = say('missing', missing.map(one => one.site.name).join(', '))

  const url = tab?.url && new URL(tab.url)
  $('site').hidden = url?.protocol !== 'https:'
  if ($('site').hidden) return
  const site = catalog.siteFor(sites, url.hostname)
  $('host').textContent = say('here', url.hostname)
  $('here').checked = !!site && !off.includes(site.id) && await isGranted([catalog.pattern(url.hostname)])
  $('hint').textContent = say(site && !site.added ? 'hintKnown' : 'hintAny')
}

$('connect').textContent = say('connect')
$('allow').textContent = say('allow')
$('rules').textContent = say('rulesTitle')

$('connect').onclick = () => {
  // Asking for sites must come right after the click, and may close the popup.
  tell('pair').then(() => {})
  if (missing.length) api.permissions.request({ origins: missing.flatMap(one => one.origins) }).then(drawSites, () => {})
  $('connect').hidden = true
  $('state').textContent = say('stateWaiting')
  waiting = true
}
$('allow').onclick = () => api.permissions.request({ origins: missing.flatMap(one => one.origins) }).then(drawSites, () => {})
$('here').onchange = async () => {
  const host = new URL(tab.url).hostname
  const on = $('here').checked
  const asking = on && api.permissions.request({ origins: [catalog.pattern(host)] })
  const { sites, off, added } = await loadSites()
  const site = catalog.siteFor(sites, host)
  const change = on
    ? { off: off.filter(id => id !== site?.id), added: site ? added : [...added, host] }
    : { off: site?.added ? off : [...off, site.id], added: added.filter(one => one !== host) }
  await api.storage.local.set(change)
  await asking
  await tell('changed')
  await drawSites()
}
$('rules').onclick = event => {
  event.preventDefault()
  api.runtime.openOptionsPage()
  close()
}

let waiting = false
api.tabs.query({ active: true, currentWindow: true }).then(([one]) => {
  tab = one
  return drawSites()
})
drawState()
setInterval(async () => {
  const answer = await tell('status')
  if (waiting && answer.state === 'stranger') return
  waiting = false
  drawState(answer)
}, 1000)
