// @applemusic-like-lyrics/core 0.7.2, AGPL-3.0-only. See AMLL-LICENSE.txt.
import { LyricPlayer } from '@applemusic-like-lyrics/core';
import '@applemusic-like-lyrics/core/style.css';
const player = new LyricPlayer();
document.body.appendChild(player.getElement());
player.setAlignPosition(0.36);
player.setEnableBlur(true);
player.setEnableScale(true);
const post = value => window.webkit.messageHandlers.sonivoLyrics.postMessage(value);
player.addEventListener('line-click', event => post(event.lineIndex));
let last = 0, sample = 0, position = 0, playing, running = false;
function frame(now) {
  try {
    const elapsed = playing ? Math.max(0, Math.min(200, now - sample)) : 0;
    player.setCurrentTime(position + elapsed);
    player.update(Math.min(64, Math.max(0, now - last)));
    last = now;
    requestAnimationFrame(frame);
  } catch { post('error'); }
}
window.sonivoSync = (lines, ms, active, size) => {
  const now = performance.now();
  if (lines) {
    document.documentElement.style.setProperty('--size', `${size}px`);
    player.setLyricLines(lines, ms);
  }
  if (active !== playing) active ? player.resume() : player.pause();
  playing = active;
  position = ms;
  sample = now;
  if (!running) { running = true; last = now; requestAnimationFrame(frame); }
};
