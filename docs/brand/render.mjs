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

function appIconSvg(background, foreground) {
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 1000" width="1024" height="1024">
  <rect width="1000" height="1000" fill="${background}"/>
  <g transform="translate(24 26) scale(.95)" fill="${foreground}">
${paths}
  </g>
</svg>`
}

function render(name, input, background) {
  const png = execFileSync(
    'rsvg-convert',
    ['--width', '1024', '--height', '1024', '--background-color', background],
    { input, maxBuffer: 8 << 20 }
  )
  writeFileSync(file('../../App/Assets.xcassets/AppIconMono.appiconset/' + name + '.png'), png)
}

render('Riptide', icon, '#FFFFFF')
render('RiptideDark', appIconSvg('#000000', '#FFFFFF'), '#000000')
render('RiptideTinted', appIconSvg('#000000', '#FFFFFF'), '#000000')
