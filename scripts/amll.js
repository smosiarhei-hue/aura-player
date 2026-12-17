// @applemusic-like-lyrics/core 0.7.2 & @applemusic-like-lyrics/lyric 1.1.0, AGPL-3.0-only. See AMLL-LICENSE.txt.
import {
  BackgroundRender,
  LyricPlayer,
  MeshGradientRenderer,
} from '@applemusic-like-lyrics/core';
import { parseTTML } from '@applemusic-like-lyrics/lyric';
import '@applemusic-like-lyrics/core/style.css';

const post = value => {
  try {
    window.webkit?.messageHandlers?.sonivoLyrics?.postMessage(value);
  } catch {
    // Bridge detached during teardown.
  }
};

const bgHost = document.getElementById('amll-bg');
const scrimEl = document.getElementById('amll-scrim');
const stageEl = document.getElementById('amll-stage') || document.body;

let player;
try {
  player = new LyricPlayer();
  stageEl.appendChild(player.getElement());
  player.setAlignAnchor('top');
  player.setAlignPosition(0.32);
  player.setEnableBlur(true);
  player.setEnableScale(true);
  player.setEnableSpring(true);
  player.setWordFadeWidth(0.5);
  player.setEnableAutoSeekDetection(true);
} catch {
  post({ type: 'error', reason: 'lyric-player-init' });
}

let bg = null;
let bgHasAlbum = false;
let bgVisible = false;
let lastAlbumKey = '';
let lastFps = 30;
try {
  if (bgHost) {
    bg = BackgroundRender.new(MeshGradientRenderer);
    bg.setFPS(30);
    bg.setRenderScale(0.55);
    bg.setFlowSpeed(2.2);
    bg.setHasLyric(true);
    bg.pause();
    bgHost.appendChild(bg.getElement());
  }
} catch {
  bg = null;
}

function updateBackgroundVisibility(showBg, active) {
  bgVisible = Boolean(showBg && bg && bgHasAlbum);
  if (bgHost) bgHost.style.opacity = bgVisible ? '1' : '0';
  if (scrimEl) scrimEl.style.opacity = bgVisible ? '1' : '0';
  if (!bg) return;
  try {
    if (bgVisible && active) {
      bg.resume();
    } else if (bgVisible) {
      bg.setFlowSpeed(0.45);
      bg.resume();
    } else {
      bg.pause();
    }
    if (bgVisible && active) {
      bg.setFlowSpeed(2.2);
    }
  } catch {
    // Non-fatal WebGL state failure must never interrupt LyricPlayer.
  }
}

function applyAlbumArtwork(albumDataUrl, showBg, active) {
  if (!bg) return;
  if (!albumDataUrl) {
    bgHasAlbum = false;
    lastAlbumKey = '';
    updateBackgroundVisibility(false, active);
    return;
  }
  if (albumDataUrl === lastAlbumKey) {
    updateBackgroundVisibility(showBg, active);
    return;
  }
  lastAlbumKey = albumDataUrl;
  const img = new Image();
  img.onload = () => {
    if (lastAlbumKey !== albumDataUrl || !bg) return;
    try {
      bg.setAlbum(img)
        .then(() => {
          if (lastAlbumKey !== albumDataUrl) return;
          bgHasAlbum = true;
          updateBackgroundVisibility(showBg, active);
        })
        .catch(() => {
          bgHasAlbum = false;
          updateBackgroundVisibility(false, active);
        });
    } catch {
      bgHasAlbum = false;
      updateBackgroundVisibility(false, active);
    }
  };
  img.onerror = () => {
    bgHasAlbum = false;
    updateBackgroundVisibility(false, active);
  };
  img.src = albumDataUrl;
}

let lastLineClickAt = 0;
if (player) {
  player.addEventListener('line-click', event => {
    lastLineClickAt = performance.now();
    if (typeof event.stopPropagation === 'function') {
      event.stopPropagation();
    }
    const lineObj = event.line?.getLine?.();
    const startMs = lineObj?.startTime;
    if (typeof startMs === 'number' && Number.isFinite(startMs)) {
      post({ type: 'seek', sec: Math.max(0, startMs / 1000) });
    } else if (typeof event.lineIndex === 'number' && event.lineIndex >= 0) {
      post(event.lineIndex);
    }
  });
}

let touchStartX = 0;
let touchStartY = 0;
let touchMoved = false;
let lastScrollNotice = 0;

function notifyScroll() {
  const now = performance.now();
  if (now - lastScrollNotice >= 400) {
    lastScrollNotice = now;
    post({ type: 'scroll' });
  }
}

document.addEventListener(
  'touchstart',
  e => {
    const t = e.touches && e.touches[0];
    if (!t) return;
    touchStartX = t.clientX;
    touchStartY = t.clientY;
    touchMoved = false;
  },
  { passive: true }
);

document.addEventListener(
  'touchmove',
  e => {
    const t = e.touches && e.touches[0];
    if (!t) return;
    const dx = Math.abs(t.clientX - touchStartX);
    const dy = Math.abs(t.clientY - touchStartY);
    if (dx > 10 || dy > 10) {
      touchMoved = true;
      notifyScroll();
    }
  },
  { passive: true }
);

document.addEventListener('wheel', () => notifyScroll(), { passive: true });

document.addEventListener('click', e => {
  if (touchMoved) return;
  if (performance.now() - lastLineClickAt < 180) return;
  const target = e.target;
  if (target instanceof Element && target.closest('[class*="lyricLine"]')) return;
  post({ type: 'tapEmpty' });
});

let lastFrame = 0;
let sampleAt = 0;
let positionMs = 0;
let playing = false;
let running = false;
let currentKey = '';

function currentInterpolatedMs(now) {
  const elapsed = playing ? Math.max(0, Math.min(140, now - sampleAt)) : 0;
  return positionMs + elapsed;
}

function frame(now) {
  if (!player) return;
  try {
    player.setCurrentTime(currentInterpolatedMs(now), false);
    player.update(Math.min(64, Math.max(0, now - lastFrame)));
    lastFrame = now;
    requestAnimationFrame(frame);
  } catch {
    post({ type: 'error', reason: 'frame-loop' });
  }
}

function setSourceFooter(source) {
  if (!player) return;
  const bottomEl = player.getBottomLineElement?.();
  if (!bottomEl) return;
  bottomEl.className = 'amll-bottom-source';
  bottomEl.textContent = source ? `Источник: ${source}` : '';
}

window.sonivoSync = payload => {
  if (!player || !payload || typeof payload !== 'object') return;
  const now = performance.now();
  const ms = typeof payload.ms === 'number' && Number.isFinite(payload.ms) ? Math.max(0, payload.ms) : 0;
  const active = Boolean(payload.active);

  if (typeof payload.size === 'number' && payload.size > 0) {
    document.documentElement.style.setProperty('--size', `${payload.size}px`);
  }
  if (typeof payload.bottomPad === 'number' && payload.bottomPad >= 0) {
    document.documentElement.style.setProperty('--bottom-pad', `${payload.bottomPad}px`);
  }

  let loadedNewLyrics = false;
  if (typeof payload.key === 'string' && payload.key.length > 0 && payload.key !== currentKey) {
    let linesToUse = null;
    if (typeof payload.ttml === 'string' && payload.ttml.length > 0) {
      try {
        const parsed = parseTTML(payload.ttml);
        if (parsed && Array.isArray(parsed.lines) && parsed.lines.length > 0) {
          linesToUse = parsed.lines;
        }
      } catch {
        linesToUse = null;
      }
    }
    if (!linesToUse && Array.isArray(payload.rows) && payload.rows.length > 0) {
      linesToUse = payload.rows;
    }
    if (linesToUse) {
      currentKey = payload.key;
      setSourceFooter(typeof payload.source === 'string' ? payload.source : '');
      player.setLyricLines(linesToUse, ms);
      player.resetScroll();
      player.calcLayout?.();
      loadedNewLyrics = true;
    }
  }

  const prevMs = currentInterpolatedMs(now);
  const jumped = Boolean(payload.seek) || loadedNewLyrics || Math.abs(ms - prevMs) > 450;

  if (active !== playing) {
    if (active) {
      player.resume();
    } else {
      player.pause();
    }
  }
  playing = active;
  positionMs = ms;
  sampleAt = now;

  if (jumped) {
    player.setCurrentTime(ms, true);
  }

  if (bg) {
    if (typeof payload.fps === 'number' && payload.fps > 0 && payload.fps !== lastFps) {
      lastFps = payload.fps;
      try {
        bg.setFPS(lastFps);
      } catch {
        // Ignore non-fatal FPS updates.
      }
    }
    if (typeof payload.album === 'string') {
      applyAlbumArtwork(payload.album, payload.showBg, active);
    } else {
      updateBackgroundVisibility(payload.showBg, active);
    }
    if (typeof payload.bass === 'number' && Number.isFinite(payload.bass)) {
      try {
        bg.setLowFreqVolume(Math.max(0, Math.min(1, payload.bass)));
      } catch {
        // Ignore WebGL uniform error.
      }
    }
  }

  if (!running) {
    running = true;
    lastFrame = now;
    requestAnimationFrame(frame);
  }
};
