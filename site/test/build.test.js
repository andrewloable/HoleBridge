// Tests for site/build.js. Run: node --test 'site/test/*.test.js'
// The tests build into temp directories, never into site/dist, so they cannot race with check.js.
'use strict'

const { test } = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const { build, escapeHtml } = require('../build.js')

const SITE = path.resolve(__dirname, '..')
const REPO = path.resolve(SITE, '..')
const CATALOG = JSON.parse(fs.readFileSync(path.join(REPO, 'spec', 'errors.json'), 'utf8'))
const INSTALL = path.join(REPO, 'packaging', 'install.sh')

// A temp directory, removed when the test ends.
function tempDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'site-build-'))
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }))
  return dir
}

// A copy of the site sources in dir (never dist or test), with an optional .well-known directory.
function fixtureSite(dir, { wellKnown = false } = {}) {
  const site = path.join(dir, 'site')
  for (const name of ['index.html', '_headers', 'k', 'h']) {
    fs.cpSync(path.join(SITE, name), path.join(site, name), { recursive: true })
  }
  if (wellKnown) {
    fs.mkdirSync(path.join(site, '.well-known'))
    fs.writeFileSync(path.join(site, '.well-known', 'assetlinks.json'), '[]\n')
  }
  return site
}

// Writes a catalog with the given codes into dir and returns its path.
function fixtureCatalog(dir, codes) {
  const file = path.join(dir, 'errors.json')
  fs.writeFileSync(file, JSON.stringify({ codes }))
  return file
}

// The section of the errors page for one code, from its opening tag to its closing tag.
function sectionOf(html, id) {
  const match = html.match(new RegExp(`<section id="${id}">([\\s\\S]*?)</section>`))
  assert.ok(match, `the errors page has no section with id="${id}"`)
  return match[1]
}

test('a default build writes install.sh, the link pages, _headers and the errors page', (t) => {
  const out = build({ out: path.join(tempDir(t), 'dist') })
  for (const file of ['index.html', 'k/index.html', 'h/index.html', '_headers', 'install.sh', 'errors/index.html']) {
    assert.ok(fs.existsSync(path.join(out, file)), `${file} is missing from the build`)
  }
  assert.deepEqual(fs.readFileSync(path.join(out, 'install.sh')), fs.readFileSync(INSTALL))
  for (const page of ['k', 'h']) {
    assert.deepEqual(fs.readFileSync(path.join(out, page, 'index.html')), fs.readFileSync(path.join(SITE, 'index.html')))
  }
})

// Regression: fails if the renderer skips a code, or uses a different id than the lowercase code.
test('the errors page has exactly one element id for every code in spec/errors.json', (t) => {
  const out = build({ out: path.join(tempDir(t), 'dist') })
  const html = fs.readFileSync(path.join(out, 'errors', 'index.html'), 'utf8')
  assert.ok(CATALOG.codes.length > 0)
  for (const { code } of CATALOG.codes) {
    const id = code.toLowerCase()
    const count = html.split(`id="${id}"`).length - 1
    assert.equal(count, 1, `${code}: expected one element with id="${id}", found ${count}`)
  }
})

test('each code section shows its problem, cause and fix from the catalog', (t) => {
  const out = build({ out: path.join(tempDir(t), 'dist') })
  const html = fs.readFileSync(path.join(out, 'errors', 'index.html'), 'utf8')
  for (const entry of CATALOG.codes) {
    const section = sectionOf(html, entry.code.toLowerCase())
    for (const field of ['problem', 'cause', 'fix']) {
      if (entry[field]) assert.ok(section.includes(escapeHtml(entry[field])), `${entry.code}: ${field} is missing`)
    }
  }
})

test('the errors page has no script and no inline event handler', (t) => {
  const out = build({ out: path.join(tempDir(t), 'dist') })
  const html = fs.readFileSync(path.join(out, 'errors', 'index.html'), 'utf8')
  assert.doesNotMatch(html, /<script\b/i)
  assert.doesNotMatch(html, /\son[a-z]+\s*=/i)
})

// Regression: fails if catalog text is written into the page without escaping.
test('catalog text is escaped in the errors page', (t) => {
  const dir = tempDir(t)
  const errors = fixtureCatalog(dir, [
    { code: 'HB-USAGE', title: 'A & B', problem: 'p', cause: 'c', fix: '<img src=x onerror=alert(1)> "Tom" it\'s' },
  ])
  const out = build({ site: fixtureSite(dir), out: path.join(dir, 'dist'), errors })
  const html = fs.readFileSync(path.join(out, 'errors', 'index.html'), 'utf8')
  assert.ok(html.includes('&lt;img src=x onerror=alert(1)&gt; &quot;Tom&quot; it&#39;s'))
  assert.ok(html.includes('A &amp; B'))
  assert.doesNotMatch(html, /<img\b/)
})

test('a build copies site/.well-known when the site has one', (t) => {
  const dir = tempDir(t)
  const out = build({ site: fixtureSite(dir, { wellKnown: true }), out: path.join(dir, 'dist'), errors: fixtureCatalog(dir, []) })
  assert.equal(fs.readFileSync(path.join(out, '.well-known', 'assetlinks.json'), 'utf8'), '[]\n')
})

test('a build succeeds without site/.well-known', (t) => {
  const dir = tempDir(t)
  const out = build({ site: fixtureSite(dir), out: path.join(dir, 'dist'), errors: fixtureCatalog(dir, []) })
  assert.ok(fs.existsSync(path.join(out, 'errors', 'index.html')))
  assert.ok(!fs.existsSync(path.join(out, '.well-known')))
})

test('a build removes files that an earlier build left in dist', (t) => {
  const dir = tempDir(t)
  const out = path.join(dir, 'dist')
  fs.mkdirSync(out)
  fs.writeFileSync(path.join(out, 'stale.html'), 'old')
  build({ site: fixtureSite(dir), out, errors: fixtureCatalog(dir, []) })
  assert.ok(!fs.existsSync(path.join(out, 'stale.html')))
})

test('a catalog with a code twice is refused before dist is touched', (t) => {
  const dir = tempDir(t)
  const out = path.join(dir, 'dist')
  const errors = fixtureCatalog(dir, [{ code: 'HB-USAGE' }, { code: 'HB-USAGE' }])
  assert.throws(() => build({ site: fixtureSite(dir), out, errors }), /HB-USAGE appears twice/)
  assert.ok(!fs.existsSync(out))
})

test('a catalog code that is not HB-prefixed is refused', (t) => {
  const dir = tempDir(t)
  const errors = fixtureCatalog(dir, [{ code: 'usage' }])
  assert.throws(() => build({ site: fixtureSite(dir), out: path.join(dir, 'dist'), errors }), /bad code "usage"/)
})
