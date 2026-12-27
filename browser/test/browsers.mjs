// Starts a browser with an empty profile and the extension, and drives it.
import { spawn } from 'node:child_process'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const sleep = ms => new Promise(done => setTimeout(done, ms))

const calls = send => {
  const waiting = new Map()
  let last = 0
  return {
    call: (method, params = {}, more = {}) => new Promise((resolve, reject) => {
      waiting.set(++last, { resolve, reject, method })
      send(JSON.stringify({ id: last, method, params, ...more }))
    }),
    take: text => {
      const message = JSON.parse(text)
      const one = waiting.get(message.id)
      if (!one) return
      waiting.delete(message.id)
      if (message.error) one.reject(new Error(`${one.method}: ${message.error.message ?? message.message ?? message.error}`))
      else one.resolve(message.result)
    },
  }
}

const quit = async (child, profile) => {
  const gone = new Promise(done => child.once('exit', done))
  child.kill('SIGTERM')
  await Promise.race([gone, sleep(5000)])
  child.kill('SIGKILL')
  await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 })
}

export const chrome = async (extension, app = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome') => {
  const profile = await mkdtemp(join(tmpdir(), 'quill-chrome-'))
  const child = spawn(app, [
    '--headless=new', '--remote-debugging-pipe', '--enable-unsafe-extension-debugging', `--user-data-dir=${profile}`, '--no-first-run',
    '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream', '--mute-audio', '--autoplay-policy=no-user-gesture-required', 'about:blank',
  ], { stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'] })
  const { call, take } = calls(text => child.stdio[3].write(`${text}\0`))
  let rest = ''
  child.stdio[4].on('data', data => {
    const parts = (rest + data).split('\0')
    rest = parts.pop()
    parts.forEach(take)
  })
  const { id } = await call('Extensions.loadUnpacked', { path: extension })
  const open = async url => {
    const { targetId } = await call('Target.createTarget', { url })
    const { sessionId } = await call('Target.attachToTarget', { targetId, flatten: true })
    await sleep(700)
    return {
      run: async expression => {
        const { result, exceptionDetails } = await call('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true, userGesture: true }, { sessionId })
        if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text)
        return result.value
      },
      close: () => call('Target.closeTarget', { targetId }),
    }
  }
  return { name: 'Chrome', open, home: `chrome-extension://${id}/`, quit: () => quit(child, profile) }
}

export const firefox = async (extension, app = '/Applications/Firefox.app/Contents/MacOS/firefox') => {
  const profile = await mkdtemp(join(tmpdir(), 'quill-firefox-'))
  const uuid = crypto.randomUUID()
  const prefs = {
    'extensions.webextensions.uuids': JSON.stringify({ 'calls@quill.local': uuid }),
    'media.navigator.streams.fake': true, 'media.navigator.permission.disabled': true, 'media.autoplay.default': 0,
    'media.peerconnection.ice.loopback': true, 'media.peerconnection.ice.obfuscate_host_addresses': false,
    'datareporting.policy.dataSubmissionEnabled': false, 'app.update.enabled': false, 'browser.shell.checkDefaultBrowser': false,
  }
  await writeFile(join(profile, 'user.js'), Object.entries(prefs).map(([key, value]) => `user_pref(${JSON.stringify(key)}, ${JSON.stringify(value)});`).join('\n'))
  const child = spawn(app, ['--headless', '--no-remote', '--profile', profile, '--remote-debugging-port', '0', '--remote-allow-system-access'], {
    stdio: ['ignore', 'ignore', 'pipe'], env: { ...process.env, MOZ_REMOTE_ALLOW_SYSTEM_ACCESS: '1' },
  })
  const address = await new Promise((resolve, reject) => {
    let said = ''
    child.stderr.on('data', data => {
      said += data
      const match = said.match(/WebDriver BiDi listening on (ws:\S+)/)
      if (match) resolve(match[1])
    })
    child.once('exit', () => reject(new Error(`Firefox quit: ${said.slice(-300)}`)))
    setTimeout(() => reject(new Error('Firefox gave no address')), 25_000).unref()
  })
  const socket = new WebSocket(`${address}/session`)
  await new Promise((done, fail) => { socket.onopen = done; socket.onerror = fail })
  const { call, take } = calls(text => socket.send(text))
  socket.onmessage = event => take(event.data)
  await call('session.new', { capabilities: {} })
  await call('webExtension.install', { extensionData: { type: 'path', path: extension } })
  const open = async url => {
    let context
    if (url.startsWith('moz-extension:')) {
      // Only the browser's own window may open an extension's page.
      const { contexts: [chrome] } = await call('browsingContext.getTree', { 'moz:scope': 'chrome' })
      const opened = await call('script.evaluate', {
        target: { context: chrome.context }, awaitPromise: false,
        expression: `void window.gBrowser.addTab(${JSON.stringify(url)}, { triggeringPrincipal: Services.scriptSecurityManager.getSystemPrincipal() })`,
      })
      if (opened.type === 'exception') throw new Error(opened.exceptionDetails.text)
      for (let i = 0; i < 50 && !context; i++) {
        await sleep(100)
        context = (await call('browsingContext.getTree')).contexts.find(one => one.url === url)?.context
      }
      if (!context) throw new Error(`${url} did not open`)
    } else {
      context = (await call('browsingContext.create', { type: 'tab' })).context
      await call('browsingContext.navigate', { context, url, wait: 'complete' })
    }
    await sleep(700)
    return {
      run: async expression => {
        const answer = await call('script.evaluate', { expression, awaitPromise: true, target: { context }, userActivation: true })
        if (answer.type === 'exception') throw new Error(answer.exceptionDetails.text)
        return answer.result.value
      },
      close: () => call('browsingContext.close', { context }),
    }
  }
  return { name: 'Firefox', open, home: `moz-extension://${uuid}/`, quit: () => quit(child, profile) }
}
