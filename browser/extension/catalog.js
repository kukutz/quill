// The list of sites: which there are, which rules win, what is wrong in them.
// Rules are data only; nothing in them is ever run as code.
globalThis.quillCatalog = (() => {
  const source = 'https://raw.githubusercontent.com/kukutz/quill/master/browser/extension/sites.json'

  // "meet.google.com" or "*.zoom.us", as a browser's match pattern. A whole
  // pattern is taken as it is.
  const pattern = host => (host.includes('://') ? host : `https://${host}/*`)

  const covers = (host, name) => {
    if (host.includes('://')) host = host.split('://')[1].split('/')[0]
    return host === name || (host.startsWith('*.') && (name === host.slice(2) || name.endsWith(host.slice(1))))
  }

  const siteFor = (sites, name) => sites.find(site => site.hosts.some(host => covers(host, name)))

  const probeKeys = ['css', 'button', 'attr', 'style', 'pseudo', 'matches', 'changed', 'times', 'visible', 'not']

  const probeProblem = (probe, where) => {
    if (Array.isArray(probe)) return probe.map((one, i) => probeProblem(one, `${where}[${i}]`)).find(Boolean)
    if (typeof probe !== 'object' || probe === null) return `${where}: must be an object`
    const unknown = Object.keys(probe).find(key => !probeKeys.includes(key))
    if (unknown) return `${where}: unknown "${unknown}"`
    if (probe.not) return probeProblem(probe.not, `${where}.not`)
    for (const key of ['button', 'matches']) {
      const problem = probe[key] !== undefined && regexProblem(probe[key])
      if (problem) return `${where}.${key}: ${problem}`
    }
  }

  const regexProblem = text => {
    try {
      new RegExp(text, 'iu')
    } catch (error) {
      return error.message
    }
  }

  // The first thing wrong in one site's rules, in words; undefined if nothing is.
  const problem = site => {
    if (typeof site !== 'object' || site === null) return 'a site must be an object'
    const id = typeof site.id === 'string' && site.id ? site.id : '?'
    if (id === '?') return 'a site needs "id"'
    if (!Array.isArray(site.hosts) || !site.hosts.length || !site.hosts.every(host => /^(https?:\/\/)?(\*\.)?[\w.-]+(:\d+)?(\/.*)?$/.test(host))) {
      return `${id}: "hosts" must list addresses like "meet.example.com" or "*.example.com"`
    }
    if (site.path !== undefined && regexProblem(site.path)) return `${id}.path: ${regexProblem(site.path)}`
    for (const key of ['in_call', 'lobby', 'me']) {
      const found = site[key] !== undefined && probeProblem(site[key], `${id}.${key}`)
      if (found) return found
    }
    if (site.people !== undefined) {
      if (typeof site.people?.each !== 'string') return `${id}.people: needs "each"`
      if (site.people.name === undefined) return `${id}.people: needs "name"`
      for (const key of ['name', 'speaking', 'me']) {
        const found = site.people[key] !== undefined && probeProblem(site.people[key], `${id}.people.${key}`)
        if (found) return found
      }
    }
  }

  // Text of one site, of a list, or of {"sites": […]}.
  const parse = text => {
    if (!text.trim()) return []
    const json = JSON.parse(text)
    const sites = Array.isArray(json) ? json : (json.sites ?? [json])
    const wrong = sites.map(problem).find(Boolean)
    if (wrong) throw new Error(wrong)
    return sites
  }

  // The user's own rules go first, then the newer of the two shared lists,
  // then sites switched on by hand, which have none.
  const merge = ({ own = [], fetched, bundled, added = [] }) => {
    const shared = (fetched?.revision ?? -1) > bundled.revision ? fetched : bundled
    const ids = new Set(own.map(site => site.id))
    // A rule this version can't read is left out, not the whole list.
    const sites = [...own, ...shared.sites.filter(site => !ids.has(site?.id) && !problem(site))]
    for (const host of added) {
      if (!siteFor(sites, host)) sites.push({ id: host, name: host, hosts: [host], added: true })
    }
    return sites
  }

  return { source, pattern, covers, siteFor, problem, parse, merge }
})()
