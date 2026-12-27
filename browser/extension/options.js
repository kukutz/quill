const draw = async () => {
  const { own = [], source, sites, off } = await loadSites()
  if (document.activeElement !== $('own')) $('own').value = own.length ? JSON.stringify({ sites: own }, null, 2) : ''
  $('source').value = source || catalog.source
  $('list').replaceChildren(...sites.map(site => {
    const row = document.createElement('li')
    const where = own.some(one => one.id === site.id) ? say('fromOwn') : site.added ? say('fromClick') : say('fromShared')
    row.textContent = `${site.name ?? site.id} (${site.hosts.join(', ')}): ${where}${off.includes(site.id) ? `, ${say('off')}` : ''}`
    return row
  }))
}

const result = (element, text, bad) => {
  element.textContent = text
  element.className = bad ? 'bad' : ''
}

$('save').onclick = async () => {
  let own
  try {
    own = catalog.parse($('own').value)
  } catch (error) {
    return result($('result'), error.message, true)
  }
  const origins = own.flatMap(site => site.hosts.map(catalog.pattern))
  const asking = origins.length ? api.permissions.request({ origins }).catch(() => false) : true
  await api.storage.local.set({ own })
  await asking
  const granted = !origins.length || await isGranted(origins)
  await tell('changed')
  result($('result'), say(granted ? 'saved' : 'savedNoAccess'), !granted)
  draw()
}

$('update').onclick = async () => {
  const source = $('source').value.trim()
  await api.storage.local.set({ source: source === catalog.source ? '' : source })
  const { updateProblem, fetched } = await tell('update')
  result($('updated'), updateProblem || say('revision', `${fetched.revision}`), !!updateProblem)
  draw()
}

draw()
