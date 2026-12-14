#!/bin/bash
# Run from repository root before xcodegen generate. No CDN at runtime.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp scripts/amll.js "$work/entry.js"
(
  cd "$work"
  printf '{"private":true}\n' > package.json
  npm install --ignore-scripts --no-audit --no-fund --save-exact @applemusic-like-lyrics/core@0.7.2 esbuild@0.25.12
  ./node_modules/.bin/esbuild entry.js --bundle --platform=browser --format=iife --target=safari18 --define:import.meta.env.DEV=false --legal-comments=inline --outfile=player.js
)
python3 - "$work" <<'PY'
from pathlib import Path
import sys
folder = Path(sys.argv[1])
js = (folder / 'player.js').read_text().replace('</script', '<\\/script')
css = (folder / 'player.css').read_text()
assert js and css
Path('Sonivo/Resources/SonivoAMLL.html').write_text('''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:">
<style>''' + css + '''
html,body {margin:0;width:100%;height:100%;overflow:hidden;background:transparent;color:white;font-family:-apple-system,sans-serif;user-select:none;-webkit-user-select:none}
body>.amll-lyric-player {height:100%;width:100%;font-size:var(--size,36px);font-weight:700;background:transparent}
</style></head><body><script>''' + js + '</script></body></html>')
PY
