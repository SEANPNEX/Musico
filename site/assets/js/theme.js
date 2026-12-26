/* ============================================================================
   Musico Theme Engine — Fluent Eclipse Liquid-Glass Toggle + Solar Corona Wave
   - HiDPI Canvas2D Eclipse Toggle (0 = Night, 0.5 = Totality, 1 = Day)
   - Zero-pause monotonic cubic-bezier(0.40, 0, 0.20, 1) glide + 1:1 drag scrub
   - Top-layer Solar Corona Wavefront View Transition (expand Dark / retract Light)
   - Strict 0 fps idle sleep, IntersectionObserver & visibilitychange pause
   ============================================================================ */

import { clamp, emitThemeChange, isReducedMotion, showToast } from './core.js';

const CSS_W = 58;
const CSS_H = 28;
const GLIDE_MS = 720;
const EPS = 0.0005;

export function getTheme() {
  return document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
}

export function applyTheme(theme, persist = true) {
  const next = theme === 'dark' ? 'dark' : 'light';
  document.documentElement.dataset.theme = next;
  document.documentElement.style.colorScheme = next;
  if (persist !== false) {
    try { localStorage.setItem('musico-theme', next); } catch {}
  }
  const btn = document.getElementById('theme-toggle');
  if (btn) btn.setAttribute('aria-checked', String(next === 'dark'));
  emitThemeChange(next);
}

function lerp(a, b, t) {
  return a + (b - a) * t;
}

function smoothstep(e0, e1, x) {
  const u = clamp((x - e0) / (e1 - e0), 0, 1);
  return u * u * (3 - 2 * u);
}

function mixRgb(a, b, t, alpha = 1) {
  const r = Math.round(lerp(a[0], b[0], t));
  const g = Math.round(lerp(a[1], b[1], t));
  const bl = Math.round(lerp(a[2], b[2], t));
  return alpha < 1 ? `rgba(${r},${g},${bl},${alpha.toFixed(3)})` : `rgb(${r},${g},${bl})`;
}

// Monotonic cubic-bezier(0.40, 0, 0.20, 1) zero-pause glide
function cubicBezierGlide(x) {
  const u = clamp(x, 0, 1);
  if (u <= 0) return 0;
  if (u >= 1) return 1;
  const x1 = 0.4;
  const x2 = 0.2;
  const sampleX = (t) => 3 * (1 - t) * (1 - t) * t * x1 + 3 * (1 - t) * t * t * x2 + t * t * t;
  const sampleY = (t) => 3 * (1 - t) * t * t + t * t * t;
  let lo = 0;
  let hi = 1;
  let mid = u;
  for (let i = 0; i < 12; i++) {
    mid = (lo + hi) * 0.5;
    if (sampleX(mid) < u) lo = mid;
    else hi = mid;
  }
  return sampleY(mid);
}

function drawRoundedPill(ctx, x, y, w, h, r) {
  const rad = Math.min(r, w * 0.5, h * 0.5);
  ctx.beginPath();
  if (typeof ctx.roundRect === 'function') {
    ctx.roundRect(x, y, w, h, rad);
  } else {
    ctx.moveTo(x + rad, y);
    ctx.lineTo(x + w - rad, y);
    ctx.arcTo(x + w, y, x + w, y + rad, rad);
    ctx.lineTo(x + w, y + h - rad);
    ctx.arcTo(x + w, y + h, x + w - rad, y + h, rad);
    ctx.lineTo(x + rad, y + h);
    ctx.arcTo(x, y + h, x, y + h - rad, rad);
    ctx.lineTo(x, y + rad);
    ctx.arcTo(x, y, x + rad, y, rad);
    ctx.closePath();
  }
}

function renderEclipseCanvas(canvas, p) {
  if (!canvas) return;
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const bw = Math.round(CSS_W * dpr);
  const bh = Math.round(CSS_H * dpr);
  if (canvas.width !== bw || canvas.height !== bh) {
    canvas.width = bw;
    canvas.height = bh;
  }
  const ctx = canvas.getContext('2d');
  if (!ctx) return;

  const W = CSS_W;
  const H = CSS_H;
  const cy = H * 0.5;
  const lightMix = smoothstep(0.18, 0.86, p);
  const totality = smoothstep(0.18, 0.48, p) * (1 - smoothstep(0.52, 0.82, p));

  ctx.save();
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, W, H);

  // 1. Track: Smoked Obsidian Bronze <-> Warm Mineral Champagne Pearl
  const pad = 0.75;
  const trackW = W - pad * 2;
  const trackH = H - pad * 2;
  const trackR = trackH * 0.5;

  const trackGrad = ctx.createLinearGradient(0, 0, W, H);
  trackGrad.addColorStop(0, mixRgb([20, 19, 22], [234, 230, 224], lightMix));
  trackGrad.addColorStop(0.55, mixRgb([36, 31, 28], [244, 241, 236], lightMix));
  trackGrad.addColorStop(1, mixRgb([56, 42, 34], [251, 249, 246], lightMix));

  drawRoundedPill(ctx, pad, pad, trackW, trackH, trackR);
  ctx.fillStyle = trackGrad;
  ctx.fill();

  // Translucent top specular rim
  ctx.save();
  ctx.clip();
  const sheen = ctx.createLinearGradient(0, 0, 0, H * 0.56);
  sheen.addColorStop(0, mixRgb([244, 212, 148], [255, 255, 255], lightMix, lerp(0.16, 0.62, lightMix)));
  sheen.addColorStop(1, 'rgba(255,255,255,0)');
  ctx.fillStyle = sheen;
  ctx.fillRect(0, 0, W, H * 0.56);
  ctx.restore();

  drawRoundedPill(ctx, pad, pad, trackW, trackH, trackR);
  ctx.lineWidth = 1;
  ctx.strokeStyle = mixRgb([224, 192, 152], [17, 18, 22], lightMix, lerp(0.30, 0.16, lightMix));
  ctx.stroke();

  // 2. Subtle opposing end markers (left: sun outline, right: crescent outline)
  const leftMarkX = 14;
  const rightMarkX = W - 14;
  const leftVis = 1 - smoothstep(0.55, 0.92, p);
  const rightVis = smoothstep(0.08, 0.45, p);

  if (leftVis > 0.02) {
    ctx.save();
    ctx.globalAlpha = leftVis * 0.48;
    ctx.strokeStyle = mixRgb([244, 222, 188], [75, 79, 90], lightMix);
    ctx.lineWidth = 1.05;
    ctx.lineCap = 'round';
    ctx.beginPath();
    ctx.arc(leftMarkX, cy, 2.5, 0, Math.PI * 2);
    ctx.stroke();
    for (let i = 0; i < 8; i++) {
      const a = (i * Math.PI) / 4;
      ctx.beginPath();
      ctx.moveTo(leftMarkX + Math.cos(a) * 4.2, cy + Math.sin(a) * 4.2);
      ctx.lineTo(leftMarkX + Math.cos(a) * 5.4, cy + Math.sin(a) * 5.4);
      ctx.stroke();
    }
    ctx.restore();
  }

  if (rightVis > 0.02) {
    ctx.save();
    ctx.globalAlpha = rightVis * 0.46;
    ctx.strokeStyle = mixRgb([244, 222, 188], [75, 79, 90], lightMix);
    ctx.lineWidth = 1.1;
    ctx.beginPath();
    ctx.arc(rightMarkX, cy, 4.1, 0.35 * Math.PI, 1.65 * Math.PI, false);
    ctx.quadraticCurveTo(
      rightMarkX - 0.6,
      cy,
      rightMarkX + Math.cos(0.35 * Math.PI) * 4.1,
      cy + Math.sin(0.35 * Math.PI) * 4.1
    );
    ctx.stroke();
    ctx.restore();
  }

  // 3. Convex Liquid-Glass Thumb with mid-flight elastic stretch
  const thumbH = 22;
  const stretch = 1 + Math.sin(p * Math.PI) * 0.14;
  const thumbW = 24 * stretch;
  const travelMinX = 15;
  const travelMaxX = W - 15;
  // p = 0 (Night) -> right, p = 1 (Day) -> left
  const thumbCx = lerp(travelMaxX, travelMinX, p);
  const tx = thumbCx - thumbW * 0.5;
  const ty = cy - thumbH * 0.5;

  // In-flight golden + vermilion eclipse aura
  if (totality > 0.02) {
    const halo = ctx.createRadialGradient(thumbCx, cy, 3.5, thumbCx, cy, 18);
    halo.addColorStop(0, `rgba(244, 212, 148, ${(totality * 0.62).toFixed(3)})`);
    halo.addColorStop(0.55, `rgba(240, 98, 24, ${(totality * 0.34).toFixed(3)})`);
    halo.addColorStop(1, 'rgba(240, 98, 24, 0)');
    ctx.fillStyle = halo;
    ctx.beginPath();
    ctx.arc(thumbCx, cy, 18, 0, Math.PI * 2);
    ctx.fill();
  }

  const thumbGrad = ctx.createLinearGradient(tx, ty, tx, ty + thumbH);
  thumbGrad.addColorStop(0, mixRgb([56, 50, 46], [255, 254, 252], lightMix));
  thumbGrad.addColorStop(1, mixRgb([26, 24, 25], [238, 234, 228], lightMix));

  ctx.save();
  ctx.shadowColor = lightMix > 0.5 ? 'rgba(17, 18, 22, 0.16)' : 'rgba(0, 0, 0, 0.44)';
  ctx.shadowBlur = 4;
  ctx.shadowOffsetY = 1;
  drawRoundedPill(ctx, tx, ty, thumbW, thumbH, thumbH * 0.5);
  ctx.fillStyle = thumbGrad;
  ctx.fill();
  ctx.restore();

  // Convex specular bevel rim (caustic gold bounce during totality)
  drawRoundedPill(ctx, tx + 0.5, ty + 0.5, thumbW - 1, thumbH - 1, (thumbH - 1) * 0.5);
  ctx.lineWidth = 1;
  ctx.strokeStyle =
    totality > 0.18
      ? `rgba(244, 212, 148, ${(0.38 + totality * 0.58).toFixed(3)})`
      : mixRgb([255, 244, 224], [255, 255, 255], lightMix, lerp(0.32, 0.94, lightMix));
  ctx.stroke();

  // 4. Celestial icon morph: Ivory Crescent -> Total Solar Eclipse -> 8-Ray Charcoal Sun
  const rIcon = 4.6;

  // Stage A: Ivory Crescent (p = 0..0.42)
  const cresVis = 1 - smoothstep(0.18, 0.42, p);
  if (cresVis > 0.01) {
    ctx.save();
    ctx.globalAlpha = cresVis;
    ctx.fillStyle = '#F7F4ED';
    ctx.beginPath();
    ctx.arc(thumbCx, cy, rIcon, 0, Math.PI * 2);
    ctx.fill();

    const cutShift = lerp(2.6, 0.25, smoothstep(0.0, 0.36, p));
    ctx.fillStyle = mixRgb([38, 34, 32], [17, 16, 16], smoothstep(0.0, 0.36, p));
    ctx.beginPath();
    ctx.arc(thumbCx + cutShift, cy - cutShift * 0.65, rIcon * 0.86, 0, Math.PI * 2);
    ctx.fill();
    ctx.restore();
  }

  // Stage B: Total Solar Eclipse Corona + Diamond-Ring Glint (peaking p = 0.50)
  if (totality > 0.01) {
    ctx.save();
    ctx.globalAlpha = totality;
    const rCore = rIcon * 0.94;

    const glow = ctx.createRadialGradient(thumbCx, cy, rCore * 0.7, thumbCx, cy, rCore * 2.2);
    glow.addColorStop(0, 'rgba(244, 212, 148, 0.88)');
    glow.addColorStop(0.5, 'rgba(240, 98, 24, 0.36)');
    glow.addColorStop(1, 'rgba(240, 98, 24, 0)');
    ctx.fillStyle = glow;
    ctx.beginPath();
    ctx.arc(thumbCx, cy, rCore * 2.2, 0, Math.PI * 2);
    ctx.fill();

    ctx.fillStyle = '#111216';
    ctx.beginPath();
    ctx.arc(thumbCx, cy, rCore, 0, Math.PI * 2);
    ctx.fill();

    ctx.strokeStyle = '#F4D494';
    ctx.lineWidth = 1.45;
    ctx.beginPath();
    ctx.arc(thumbCx, cy, rCore, 0, Math.PI * 2);
    ctx.stroke();

    const glintPeak = smoothstep(0.30, 0.49, p) * (1 - smoothstep(0.51, 0.70, p));
    if (glintPeak > 0.02) {
      const gx = thumbCx + Math.cos(-0.62) * rCore;
      const gy = cy + Math.sin(-0.62) * rCore;
      const dg = ctx.createRadialGradient(gx, gy, 0.2, gx, gy, 4.0);
      dg.addColorStop(0, `rgba(255, 253, 246, ${(glintPeak * 0.98).toFixed(3)})`);
      dg.addColorStop(0.5, `rgba(244, 212, 148, ${(glintPeak * 0.68).toFixed(3)})`);
      dg.addColorStop(1, 'rgba(244, 212, 148, 0)');
      ctx.fillStyle = dg;
      ctx.beginPath();
      ctx.arc(gx, gy, 4.0, 0, Math.PI * 2);
      ctx.fill();
    }
    ctx.restore();
  }

  // Stage C: 8 Budding Sun Rays -> Solid Charcoal Sun (#111216)
  const rayBud = smoothstep(0.52, 0.72, p);
  const charcoalMix = smoothstep(0.66, 0.88, p);
  if (rayBud > 0.01) {
    ctx.save();
    const rSun = lerp(rIcon * 0.9, rIcon * 0.62, smoothstep(0.58, 0.88, p));
    const rayIn = rSun + lerp(0.8, 1.5, charcoalMix);
    const rayOut = rayIn + lerp(0.8, 1.95, rayBud);
    const sunCol = mixRgb([244, 212, 148], [17, 18, 22], charcoalMix);
    const coreCol = mixRgb([17, 18, 22], [17, 18, 22], charcoalMix);

    ctx.globalAlpha = smoothstep(0.56, 0.72, p);
    ctx.fillStyle = coreCol;
    ctx.beginPath();
    ctx.arc(thumbCx, cy, rSun, 0, Math.PI * 2);
    ctx.fill();

    ctx.globalAlpha = rayBud;
    ctx.strokeStyle = sunCol;
    ctx.lineWidth = lerp(1.0, 1.35, charcoalMix);
    ctx.lineCap = 'round';
    for (let i = 0; i < 8; i++) {
      const a = (i * Math.PI) / 4;
      ctx.beginPath();
      ctx.moveTo(thumbCx + Math.cos(a) * rayIn, cy + Math.sin(a) * rayIn);
      ctx.lineTo(thumbCx + Math.cos(a) * rayOut, cy + Math.sin(a) * rayOut);
      ctx.stroke();
    }
    ctx.restore();
  }

  ctx.restore();
}

function ensureWaveRing() {
  let ring = document.getElementById('theme-wave-ring');
  if (!ring) {
    ring = document.createElement('div');
    ring.id = 'theme-wave-ring';
    ring.setAttribute('aria-hidden', 'true');
    document.body.appendChild(ring);
  }
  return ring;
}

export function initTheme(t) {
  let saved = null;
  try { saved = localStorage.getItem('musico-theme'); } catch {}
  const sysDark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
  applyTheme(saved || (sysDark ? 'dark' : 'light'), false);

  const btn = document.getElementById('theme-toggle');
  if (!btn) return;
  const canvas = btn.querySelector('.eclipse-switch__canvas');

  // progress: 0 = Dark / Night, 1 = Light / Day
  let progress = getTheme() === 'dark' ? 0 : 1;
  let animFrom = progress;
  let animTo = progress;
  let animStart = 0;
  let rafId = 0;
  let isVisible = true;
  let isDragging = false;
  let didDrag = false;
  let dragStartX = 0;
  let dragStartP = progress;
  let lastDragX = 0;
  let lastDragTime = 0;
  let dragVel = 0;

  const stopLoop = () => {
    if (rafId) {
      cancelAnimationFrame(rafId);
      rafId = 0;
    }
  };

  const draw = () => renderEclipseCanvas(canvas, progress);

  const tick = (now) => {
    rafId = 0;
    if (!isVisible || isDragging) return;
    const u = clamp((now - animStart) / GLIDE_MS, 0, 1);
    progress = lerp(animFrom, animTo, cubicBezierGlide(u));
    draw();
    if (u < 1 && Math.abs(progress - animTo) > EPS) {
      rafId = requestAnimationFrame(tick);
    } else {
      progress = animTo;
      draw();
    }
  };

  const animateToggleTo = (target) => {
    animTo = target;
    if (isReducedMotion() || !isVisible) {
      stopLoop();
      progress = target;
      draw();
      return;
    }
    if (Math.abs(progress - target) < EPS) {
      progress = target;
      draw();
      return;
    }
    animFrom = progress;
    animStart = performance.now();
    if (!rafId) rafId = requestAnimationFrame(tick);
  };

  const runSolarWaveTransition = (next) => {
    const notify = () => {
      showToast(next === 'dark' ? t('toast.darkOn', 'Dark mode') : t('toast.lightOn', 'Light mode'));
    };

    const targetProgress = next === 'dark' ? 0 : 1;
    animateToggleTo(targetProgress);

    if (!isReducedMotion() && typeof btn.animate === 'function') {
      btn.animate(
        [
          { transform: 'scale(1)' },
          { transform: 'scale(0.90)', offset: 0.35 },
          { transform: 'scale(1.05)', offset: 0.72 },
          { transform: 'scale(1)' }
        ],
        { duration: 180, easing: 'cubic-bezier(0.22, 1, 0.36, 1)' }
      );
    }

    if (typeof document.startViewTransition !== 'function' || isReducedMotion()) {
      applyTheme(next, true);
      notify();
      return;
    }

    const rect = btn.getBoundingClientRect();
    const x = rect.left + rect.width * 0.5;
    const y = rect.top + rect.height * 0.5;
    const endRadius = Math.hypot(
      Math.max(x, window.innerWidth - x),
      Math.max(y, window.innerHeight - y)
    );
    const toLight = next === 'light';
    const dur = toLight ? 580 : 640;
    const ease = 'cubic-bezier(0.32, 0.72, 0, 1)';
    const ring = ensureWaveRing();
    ring.style.left = `${x}px`;
    ring.style.top = `${y}px`;
    const maxScale = Math.max(1, (endRadius * 2) / 200);

    const root = document.documentElement;
    root.classList.add('theme-transitioning');
    if (toLight) root.classList.add('theme-transitioning--to-light');
    else root.classList.remove('theme-transitioning--to-light');

    let transition;
    try {
      transition = document.startViewTransition(() => {
        applyTheme(next, true);
        ring.classList.add('is-active');
      });
    } catch {
      root.classList.remove('theme-transitioning', 'theme-transitioning--to-light');
      ring.classList.remove('is-active');
      applyTheme(next, true);
      notify();
      return;
    }

    transition.ready
      .then(() => {
        if (toLight) {
          // Dark -> Light: obsidian sheet retracts inward back into the Eclipse switch
          root.animate(
            {
              clipPath: [
                `circle(${endRadius}px at ${x}px ${y}px)`,
                `circle(0px at ${x}px ${y}px)`
              ]
            },
            { duration: dur, easing: ease, pseudoElement: '::view-transition-old(root)' }
          );
          root.animate(
            [
              { transform: `scale(${maxScale.toFixed(3)})`, opacity: 0.78 },
              { transform: `scale(${(maxScale * 0.45).toFixed(3)})`, opacity: 0.92, offset: 0.45 },
              { transform: 'scale(0.08)', opacity: 0 }
            ],
            { duration: dur, easing: ease, pseudoElement: '::view-transition-new(theme-wave-ring)' }
          );
        } else {
          // Light -> Dark: obsidian sheet sweeps outward behind luminous solar corona rim
          root.animate(
            {
              clipPath: [
                `circle(0px at ${x}px ${y}px)`,
                `circle(${endRadius}px at ${x}px ${y}px)`
              ]
            },
            { duration: dur, easing: ease, pseudoElement: '::view-transition-new(root)' }
          );
          root.animate(
            [
              { transform: 'scale(0.08)', opacity: 0.95 },
              { transform: `scale(${(maxScale * 0.55).toFixed(3)})`, opacity: 0.88, offset: 0.55 },
              { transform: `scale(${maxScale.toFixed(3)})`, opacity: 0 }
            ],
            { duration: dur, easing: ease, pseudoElement: '::view-transition-new(theme-wave-ring)' }
          );
        }
      })
      .catch(() => {});

    transition.finished.finally(() => {
      root.classList.remove('theme-transitioning', 'theme-transitioning--to-light');
      ring.classList.remove('is-active');
      notify();
    });
  };

  // Click / Keyboard toggle
  btn.addEventListener('click', () => {
    if (didDrag) return;
    const next = getTheme() === 'dark' ? 'light' : 'dark';
    runSolarWaveTransition(next);
  });

  // 1:1 horizontal pointer scrubbing on drag (inspect solar totality mid-flight)
  btn.addEventListener('pointerdown', (e) => {
    if (e.button !== 0 && e.pointerType === 'mouse') return;
    isDragging = true;
    didDrag = false;
    stopLoop();
    dragStartX = e.clientX;
    lastDragX = e.clientX;
    lastDragTime = performance.now();
    dragStartP = progress;
    dragVel = 0;
    try { btn.setPointerCapture(e.pointerId); } catch {}
  });

  btn.addEventListener('pointermove', (e) => {
    if (!isDragging) return;
    const dx = e.clientX - dragStartX;
    if (Math.abs(dx) > 5) didDrag = true;
    if (!didDrag) return;
    // Left = Day (1), Right = Night (0)
    const span = CSS_W - 30;
    progress = clamp(dragStartP - dx / span, 0, 1);
    const now = performance.now();
    const dt = Math.max(1, now - lastDragTime) / 1000;
    dragVel = -(e.clientX - lastDragX) / span / dt;
    lastDragX = e.clientX;
    lastDragTime = now;
    draw();
  });

  const endDrag = (e) => {
    if (!isDragging) return;
    isDragging = false;
    try { btn.releasePointerCapture(e.pointerId); } catch {}
    if (!didDrag) return;
    const projected = progress + clamp(dragVel * 0.12, -0.35, 0.35);
    const wantDark = projected < 0.5;
    const nextTheme = wantDark ? 'dark' : 'light';
    if (nextTheme !== getTheme()) {
      runSolarWaveTransition(nextTheme);
    } else {
      animateToggleTo(wantDark ? 0 : 1);
    }
    setTimeout(() => { didDrag = false; }, 40);
  };

  btn.addEventListener('pointerup', endDrag);
  btn.addEventListener('pointercancel', endDrag);

  if (typeof IntersectionObserver === 'function') {
    const io = new IntersectionObserver(
      (entries) => {
        isVisible = Boolean(entries[0] && entries[0].isIntersecting);
        if (!isVisible) {
          stopLoop();
          progress = animTo;
        } else {
          draw();
        }
      },
      { threshold: 0.01 }
    );
    io.observe(btn);
  }

  document.addEventListener('visibilitychange', () => {
    if (document.hidden) {
      stopLoop();
      progress = animTo;
    } else {
      draw();
    }
  });

  draw();
}
