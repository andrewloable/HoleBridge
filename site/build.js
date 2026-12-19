// Assembles the deployable site into site/dist (run: node site/build.js). Node only, no dependencies.
//
// What goes into site/dist/:
//   index.html, k/index.html, h/index.html  the key-link page, copied from site/ (the /k and /h links)
//   .well-known/                            copied only when site/.well-known/ exists (HoleBridge-hb5.10.7)
//   _headers                                copied from site/_headers (Content-Security-Policy, Referrer-Policy)
//   install.sh                              copied from packaging/install.sh
//   errors/index.html                       rendered from spec/errors.json: one section per code, id = lowercase code
//
// The errors page reuses the one inline <style> block of site/index.html, so the sha256 hash that
// _headers already lists covers it. The page has no script. The domain is a placeholder until the
// owner decides Q8 (docs/decisions.md), so nothing here writes a domain. Each build deletes the
// output directory first. Publishing site/dist is not done by this script.
'use strict'

const fs = require('node:fs')
const path = require('node:path')

const SITE = __dirname
const REPO = path.resolve(__dirname, '..')
const CODE = /^HB-[A-Z0-9-]+$/
const ESCAPES = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }

function escapeHtml(text) {
  return String(text).replace(/[&<>"']/g, (c) => ESCAPES[c])
}

// Reads spec/errors.json and checks that every code is well formed and appears once. Throws otherwise.
function readCatalog(file) {
  const catalog = JSON.parse(fs.readFileSync(file, 'utf8'))
  if (!Array.isArray(catalog.codes)) throw new Error(`${file}: codes must be an array`)
  const seen = new Set()
  for (const entry of catalog.codes) {
    if (typeof entry.code !== 'string' || !CODE.test(entry.code)) {
      throw new Error(`${file}: bad code ${JSON.stringify(entry.code)}`)
    }
    if (seen.has(entry.code)) throw new Error(`${file}: ${entry.code} appears twice`)
    seen.add(entry.code)
  }
  return catalog
}

// The body of the home page's one <style> block, which the errors page reuses.
function homeStyle(html) {
  const blocks = [...html.matchAll(/<style(?:\s[^>]*)?>([\s\S]*?)<\/style>/gi)]
  if (blocks.length !== 1) {
    throw new Error(`site/index.html must have exactly one <style> block for the errors page; found ${blocks.length}`)
  }
  return blocks[0][1]
}

// One section for a code. Fields that are empty in the catalog are left out.
function errorsSection(entry) {
  const id = entry.code.toLowerCase()
  const title = entry.title ? `\n<p class="title">${escapeHtml(entry.title)}</p>` : ''
  const rows = [['Problem', entry.problem], ['Cause', entry.cause], ['Fix', entry.fix]]
    .filter(([, text]) => text)
    .map(([label, text]) => `<dt>${label}</dt>\n<dd>${escapeHtml(text)}</dd>`)
  return `<section id="${id}">\n<h2><a href="#${id}">${escapeHtml(entry.code)}</a></h2>${title}\n<dl>\n${rows.join('\n')}\n</dl>\n</section>`
}

function errorsPage(catalog, style) {
  const sections = catalog.codes.map(errorsSection).join('\n')
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>HoleBridge errors</title>
<style>${style}</style>
</head>
<body>
<main>
<h1>HoleBridge errors</h1>
<p>Each HoleBridge error message ends with a link to its code on this page. Each entry gives the problem, its cause and the fix.</p>
<p><a href="/">Open HoleBridge</a></p>
${sections}
</main>
</body>
</html>
`
}

// Builds the site. The options exist for the tests; the defaults are the repository's files.
function build({
  site = SITE,
  out = path.join(SITE, 'dist'),
  installScript = path.join(REPO, 'packaging', 'install.sh'),
  errors = path.join(REPO, 'spec', 'errors.json'),
} = {}) {
  const catalog = readCatalog(errors)
  const style = homeStyle(fs.readFileSync(path.join(site, 'index.html'), 'utf8'))

  fs.rmSync(out, { recursive: true, force: true })
  fs.mkdirSync(out, { recursive: true })
  fs.copyFileSync(path.join(site, 'index.html'), path.join(out, 'index.html'))
  for (const dir of ['k', 'h']) fs.cpSync(path.join(site, dir), path.join(out, dir), { recursive: true })
  fs.copyFileSync(path.join(site, '_headers'), path.join(out, '_headers'))
  if (fs.existsSync(path.join(site, '.well-known'))) {
    fs.cpSync(path.join(site, '.well-known'), path.join(out, '.well-known'), { recursive: true })
  }
  fs.copyFileSync(installScript, path.join(out, 'install.sh'))
  fs.mkdirSync(path.join(out, 'errors'))
  fs.writeFileSync(path.join(out, 'errors', 'index.html'), errorsPage(catalog, style))
  return out
}

module.exports = { build, errorsPage, escapeHtml, readCatalog }

if (require.main === module) {
  const out = build()
  console.log(`site built in ${path.relative(process.cwd(), out) || out}`)
}
