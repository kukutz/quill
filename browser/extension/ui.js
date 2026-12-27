const api = globalThis.browser ?? globalThis.chrome
const catalog = globalThis.quillCatalog
const $ = id => document.getElementById(id)
const say = (name, ...values) => api.i18n.getMessage(name, values)
const tell = (type, more) => api.runtime.sendMessage({ type, ...more })
for (const element of document.querySelectorAll('[data-text]')) element.textContent = say(element.dataset.text)

const loadSites = async () => {
  const bundled = await fetch('sites.json').then(response => response.json())
  const saved = await api.storage.local.get(['own', 'fetched', 'added', 'off', 'source'])
  return { ...saved, off: saved.off ?? [], added: saved.added ?? [], sites: catalog.merge({ ...saved, bundled }) }
}
const isGranted = origins => api.permissions.contains({ origins }).catch(() => false)
