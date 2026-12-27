// End to end: the real extension in a real browser, a made-up call page, and
// `quill listen` at the other end. Quill itself must not be running with the
// browser extension on, both use one port.
//   node browser/test/run.mjs [chrome|firefox|/path/to/a/chromium] [--quill path]
import { spawn } from 'node:child_process'
import { createServer } from 'node:http'
import { readFile } from 'node:fs/promises'
import { fileURLToPath } from 'node:url'
import * as browsers from './browsers.mjs'

const here = path => fileURLToPath(new URL(path, import.meta.url))
const args = process.argv.slice(2)
const at = args.indexOf('--quill')
const quill = at >= 0 ? args.splice(at, 2)[1] : here('../../macos/.build/debug/quill')
const which = args.length ? args : ['chrome', 'firefox']

// What the shared list has become since the extension was made.
const newer = { revision: 1000, sites: [{ id: 'new', name: 'New Call', hosts: ['http://127.0.0.1/*'], in_call: [{ css: '.tile' }] }, { id: 'odd', hosts: ['a.b'], in_call: [{ future: 1 }] }] }

const lines = []
const listen = spawn(quill, ['listen'], { stdio: ['ignore', 'pipe', 'inherit'] })
listen.stdout.on('data', data => lines.push(...`${data}`.split('\n').filter(Boolean)))
listen.once('exit', code => { if (code) process.exit(1) })

const page = await readFile(here('page.html'))
const server = createServer((request, response) => {
  const isList = request.url === '/sites.json'
  response.writeHead(200, { 'Content-Type': isList ? 'application/json' : 'text/html' }).end(isList ? JSON.stringify(newer) : page)
}).listen(0, '127.0.0.1')
await new Promise(done => server.once('listening', done))
const site = `http://127.0.0.1:${server.address().port}`

let failed = 0
let from = 0
const mark = () => { from = lines.length }
const expect = async (what, test, seconds = 6) => {
  for (let i = 0; i < seconds * 10; i++) {
    if (lines.slice(from).some(line => test.test(line))) return console.log(`  ok   ${what}`)
    await new Promise(done => setTimeout(done, 100))
  }
  failed++
  console.log(`  FAIL ${what}\n       got: ${lines.slice(from).slice(-4).join('\n            ') || 'nothing'}`)
}
const quiet = async (what, test, seconds) => {
  await new Promise(done => setTimeout(done, seconds * 1000))
  const wrong = lines.slice(from).find(line => test.test(line))
  if (wrong) failed++
  console.log(wrong ? `  FAIL ${what}\n       got: ${wrong}` : `  ok   ${what}`)
}

const rules = {
  id: 'test', name: 'Test Call', hosts: ['http://127.0.0.1/*'], path: '^/m/(\\w+)',
  in_call: [{ button: '^leave call' }], lobby: [{ button: '^join' }],
  people: { each: '.tile', name: { css: '.who' }, me: { attr: 'data-self' }, speaking: { css: 'i', changed: 900 } },
}
const bare = { id: 'bare', name: 'Bare Call', hosts: ['http://127.0.0.1/*'] }

const check = async browser => {
  console.log(browser.name)
  const options = await browser.open(`${browser.home}options.html`)
  const save = async own => {
    await options.run(`document.getElementById('own').value = ${JSON.stringify(JSON.stringify(own))}; document.getElementById('save').click()`)
    await new Promise(done => setTimeout(done, 1200))
    return options.run(`document.getElementById('result').textContent`)
  }
  mark()
  await options.run(`tell('pair').then(() => 'done')`)
  await expect('connects and is let in', /^connected: Quill · [\w ]+ \w+-extension:/)
  console.log('  rules saved:', await save(rules))

  const call = await browser.open(`${site}/m/one`)
  mark()
  await quiet('the way in is not a call', /in call/, 2)
  await call.run('join()')
  await expect('a call by rules, with names', /in call · Test Call · me: .* · Ann Example, Boris Sample, Clara Test$/)
  mark()
  await call.run('talk(1)')
  await expect('who speaks, by a moving meter', /Ann Example, \*Boris Sample, Clara Test$/)
  mark()
  await call.run('talk(2)')
  await expect('then another', /Ann Example, Boris Sample, \*Clara Test$/)
  if (await call.run(`'documentPictureInPicture' in window`)) {
    mark()
    await call.run('float()')
    await call.run('talk(1)')
    await expect('who speaks, in a floating window', /Ann Example, \*Boris Sample, Clara Test$/)
    mark()
    await call.run('documentPictureInPicture.window.close()')
    await call.run('talk(2)')
    await expect('and back in the page', /Ann Example, Boris Sample, \*Clara Test$/)
  }
  await call.run('talk(9)')
  mark()
  await call.run('hideButtons()')
  await quiet('hidden buttons do not end it', /left/, 2)
  mark()
  await call.run(`history.pushState({}, '', '/m/two'); join()`)
  await expect('another meeting ends the first', /left · Test Call/)
  mark()
  await call.run('lobby()')
  await expect('leaving ends it', /left · Test Call/)
  mark()
  await call.run('join()')
  await expect('coming back starts it', /in call · Test Call/)
  mark()
  await call.close()
  await expect('closing the tab ends it', /left · Test Call/)

  const plain = await browser.open(`${site}/room`)
  await save(bare)
  mark()
  await plain.run('connect(false)')
  await quiet('sound without a microphone is not a call', /in call/, 2.5)
  await plain.run('hangUp()')
  await plain.run('connect(true)')
  await expect('a call without rules, on a page open before', /in call · Bare Call/)
  mark()
  await plain.run('hangUp()')
  await expect('hanging up ends it', /left · Bare Call/)
  await save([])
  const fetched = await browser.open(`${site}/m/three`)
  await fetched.run('join()')
  mark()
  await options.run(`document.getElementById('source').value = '${site}/sites.json'; document.getElementById('update').click()`)
  await expect('new shared rules reach an open page', /in call · New Call/)
  console.log('  wrong rules say:', await save({ id: 'x', hosts: ['a.b'], in_call: [{ buton: 'x' }] }))
}

for (const name of which) {
  let browser
  try {
    browser = await (browsers[name]?.(here('../extension')) ?? browsers.chrome(here('../extension'), name))
    if (!browsers[name]) browser.name = name
    await check(browser)
  } catch (error) {
    failed++
    console.log(`  FAIL ${name}: ${error.message}`)
  }
  await browser?.quit()
}
listen.kill()
server.close()
console.log(failed ? `${failed} failed` : 'all passed')
process.exit(failed ? 1 : 0)
