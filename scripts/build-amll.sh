#!/bin/bash
# Run from repository root before xcodegen generate. No CDN at runtime.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp scripts/amll.js "$work/entry.js"
(
  cd "$work"
  printf '{"private":true}\n' > package.json
  npm install --ignore-scripts --no-audit --no-fund --save-exact @applemusic-like-lyrics/core@0.7.2 @applemusic-like-lyrics/lyric@1.1.0 esbuild@0.25.12
  ./node_modules/.bin/esbuild entry.js --bundle --platform=browser --format=iife --target=safari18 --define:import.meta.env.DEV=false --external:@pixi/* --legal-comments=inline --outfile=player.js
)
python3 - "$work" <<'PY'
from pathlib import Path
import sys
folder = Path(sys.argv[1])
js = (folder / 'player.js').read_text(encoding='utf-8').replace('</script', '<\\/script')
css = (folder / 'player.css').read_text(encoding='utf-8')
assert js and css
out_path = Path('Sonivo/Resources/SonivoAMLL.html')
out_path.parent.mkdir(parents=True, exist_ok=True)
out_path.write_text('''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:">
<style>''' + css + '''
html,body {
  margin: 0;
  padding: 0;
  width: 100%;
  height: 100%;
  overflow: hidden;
  background: transparent;
  color: #ffffff;
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Rounded", sans-serif;
  user-select: none;
  -webkit-user-select: none;
  -webkit-touch-callout: none;
  -webkit-tap-highlight-color: transparent;
  touch-action: none;
}
#amll-bg {
  position: fixed;
  inset: 0;
  width: 100%;
  height: 100%;
  z-index: 0;
  pointer-events: none;
  opacity: 0;
  transition: opacity 0.45s ease;
}
#amll-bg canvas {
  width: 100%;
  height: 100%;
  display: block;
}
#amll-scrim {
  position: fixed;
  inset: 0;
  z-index: 0;
  pointer-events: none;
  opacity: 0;
  background: radial-gradient(ellipse at 50% 35%, rgba(0,0,0,0.16) 0%, rgba(0,0,0,0.52) 100%);
  transition: opacity 0.45s ease;
}
#amll-stage {
  position: relative;
  z-index: 1;
  width: 100%;
  height: 100%;
  overflow: hidden;
  -webkit-mask-image: linear-gradient(to bottom, transparent 0%, rgba(0,0,0,0.85) 6%, #000 12%, #000 84%, rgba(0,0,0,0.65) 93%, transparent 100%);
  mask-image: linear-gradient(to bottom, transparent 0%, rgba(0,0,0,0.85) 6%, #000 12%, #000 84%, rgba(0,0,0,0.65) 93%, transparent 100%);
}
#amll-stage > .amll-lyric-player {
  height: 100%;
  width: 100%;
  box-sizing: border-box;
  font-size: var(--size, 36px);
  font-weight: 800;
  line-height: 1.24;
  letter-spacing: -0.015em;
  background: transparent;
  --amll-lp-color: #ffffff;
  --amll-lp-hover-bg-color: rgba(255,255,255,0.08);
  padding-bottom: var(--bottom-pad, 96px);
}
.amll-bottom-source {
  font-size: 13px;
  font-weight: 500;
  letter-spacing: 0.01em;
  color: rgba(255,255,255,0.48);
  padding: 20px 24px 64px;
}
</style></head><body><div id="amll-bg"></div><div id="amll-scrim"></div><div id="amll-stage"></div><script>''' + js + '</script></body></html>', encoding='utf-8')
PY
