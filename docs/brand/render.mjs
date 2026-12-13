// Regenerate the checked-in icons with node docs/brand/render.mjs and librsvg.
// The source paths live in riptide-icon.svg. No design tools run during app builds.
import { execFileSync } from 'node:child_process'
import { readFileSync, writeFileSync } from 'node:fs'

const file = path => new URL(path, import.meta.url)
const icon = readFileSync(file('riptide-icon.svg'), 'utf8')
const paths = ['crest', 'wake'].map(id => {
  const d = icon.match(new RegExp('<path id="' + id + '" d="([^"]+)"'))?.[1]
  if (!d) throw Error('Missing Riptide path ' + id)
  return '  <path d="' + d + '"/>'
}).join('\n')

function mark(path, color) {
  writeFileSync(file(path), '<svg xmlns="http://www.w3.org/2000/svg" viewBox="88 132 840 728" fill="' +
    color + '">\n' + paths + '\n</svg>\n')
}
mark('riptide-mark-white.svg', '#FFFFFF')
mark('riptide-mark-emerald.svg', '#28DCC4')
mark('../../Shared/Brand.xcassets/RiptideMark.imageset/RiptideMark.svg', '#000000')

function render(name, input) {
  const png = execFileSync('rsvg-convert', ['--width', '1024', '--height', '1024'], { input, maxBuffer: 8 << 20 })
  writeFileSync(file('../../App/Assets.xcassets/AppIconWave.appiconset/' + name + '.png'), png)
}

render('Riptide', icon)
render('RiptideDark', icon
  .replace('<g id="background">', '<rect width="1000" height="1000" fill="#020610"/><g id="background" opacity=".42">')
  .replace('<g id="mark"', '<g opacity=".90" id="mark"'))
render('RiptideTinted', `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 1000">
  <defs>
    <linearGradient id="silver" x1=".3" x2=".6" y1="0" y2="1">
      <stop stop-color="#c3c3c3"/><stop offset=".48" stop-color="#fff"/><stop offset="1" stop-color="#aaa"/>
    </linearGradient>
  </defs>
  <rect width="1000" height="1000" fill="#101010"/>
  <g transform="translate(24 26) scale(.95)" fill="url(#silver)">
${paths}
  </g>
</svg>`)
