/* ============================================================================
   Musico Homepage Runtime — Cinema Film, Spatial Showcase & OS-Aware Downloads
   Loaded strictly on / (index.html)
   ============================================================================ */

import {
  clamp,
  detectVisitorOs,
  isReducedMotion,
  mod,
  onLangChange,
  onThemeChange,
  pad2,
  syncAllPills,
  wrapSigned
} from './core.js';
import { getTheme } from './theme.js';
import { t } from './i18n.js';

function readItemMeta(el) {
  const img = el.querySelector ? el.querySelector('img') : null;
  return {
    src: el.getAttribute('data-lightbox-src') || (img ? img.getAttribute('src') : ''),
    titleKey: el.getAttribute('data-title-key') || '',
    descKey: el.getAttribute('data-desc-key') || '',
    titleFallback: el.getAttribute('data-title') || (img ? img.getAttribute('alt') : '') || 'Musico',
    descFallback: el.getAttribute('data-desc') || ''
  };
}

function wireRovingTabs(tabs, onSelect) {
  tabs.forEach((tab, idx) => {
    tab.addEventListener('click', () => onSelect(idx));
    tab.addEventListener('keydown', (e) => {
      let next = -1;
      if (e.key === 'ArrowRight') next = (idx + 1) % tabs.length;
      else if (e.key === 'ArrowLeft') next = (idx - 1 + tabs.length) % tabs.length;
      else if (e.key === 'Home') next = 0;
      else if (e.key === 'End') next = tabs.length - 1;
      if (next !== -1) {
        e.preventDefault();
        tabs[next].focus();
        onSelect(next);
      }
    });
  });
}

/* ── 1. Hero Cinema Film Controller ──────────────────────────────────────── */
function initHeroFilm() {
  const video = document.getElementById('hero-showcase-video');
  const toggleBtn = document.getElementById('hero-play-toggle');
  if (!video) return;

  const iconPause = document.getElementById('hero-icon-pause');
  const iconPlay = document.getElementById('hero-icon-play');
  let userPaused = false;

  const syncButton = () => {
    const paused = video.paused;
    if (iconPause) iconPause.hidden = paused;
    if (iconPlay) iconPlay.hidden = !paused;
    if (toggleBtn) {
      toggleBtn.setAttribute('aria-pressed', String(paused));
      toggleBtn.setAttribute(
        'aria-label',
        paused ? t('home.hero.playAria', 'Play showcase film') : t('home.hero.pauseAria', 'Pause showcase film')
      );
    }
  };

  if (isReducedMotion()) {
    userPaused = true;
    video.removeAttribute('autoplay');
    try { video.pause(); } catch {}
  }

  video.addEventListener('play', syncButton);
  video.addEventListener('pause', syncButton);
  onLangChange(syncButton);

  if (toggleBtn) {
    toggleBtn.addEventListener('click', () => {
      if (video.paused) {
        userPaused = false;
        const p = video.play();
        if (p && typeof p.catch === 'function') p.catch(() => {});
      } else {
        userPaused = true;
        video.pause();
      }
      syncButton();
    });
  }

  if (typeof IntersectionObserver === 'function') {
    const io = new IntersectionObserver(
      (entries) => {
        const visible = Boolean(entries[0] && entries[0].isIntersecting);
        if (!visible) {
          if (!video.paused) video.pause();
        } else if (!userPaused && !isReducedMotion()) {
          const p = video.play();
          if (p && typeof p.catch === 'function') p.catch(() => {});
        }
      },
      { threshold: 0.15 }
    );
    io.observe(video);
  }

  syncButton();
}

/* ── 2. Full-Size Lightbox Dialog ────────────────────────────────────────── */
function createLightboxController() {
  const dialog = document.getElementById('screen-lightbox');
  if (!dialog) {
    return { registerItems() {}, openBySrc() {} };
  }

  const imgEl = dialog.querySelector('[data-lightbox-img]') || dialog.querySelector('img');
  const titleEl = dialog.querySelector('[data-lightbox-title]');
  const descEl = dialog.querySelector('[data-lightbox-desc]');
  const counterEl = dialog.querySelector('[data-lightbox-counter]');
  const prevBtn = dialog.querySelector('[data-lightbox-prev]');
  const nextBtn = dialog.querySelector('[data-lightbox-next]');
  const closeBtn = dialog.querySelector('[data-lightbox-close]');

  const items = [];
  let currentIdx = 0;
  let lastTrigger = null;

  const registerItems = (list) => {
    list.forEach((item) => {
      if (!item || !item.src) return;
      if (!items.some((x) => x.src === item.src)) items.push(item);
    });
  };

  const renderCurrent = () => {
    const item = items[currentIdx];
    if (!item) return;
    const titleText = item.titleKey ? t(item.titleKey, item.titleFallback) : item.titleFallback;
    const descText = item.descKey ? t(item.descKey, item.descFallback) : item.descFallback;
    if (imgEl) {
      imgEl.src = item.src;
      imgEl.alt = titleText;
    }
    if (titleEl) titleEl.textContent = titleText;
    if (descEl) descEl.textContent = descText;
    if (counterEl) counterEl.textContent = `${pad2(currentIdx + 1)} / ${pad2(items.length)}`;
    const single = items.length <= 1;
    if (prevBtn) prevBtn.hidden = single;
    if (nextBtn) nextBtn.hidden = single;
  };

  const openBySrc = (src, fallbackMeta, triggerEl) => {
    if (!src) return;
    let idx = items.findIndex((x) => x.src === src);
    if (idx === -1) {
      items.push(fallbackMeta || { src, titleKey: '', descKey: '', titleFallback: 'Musico', descFallback: '' });
      idx = items.length - 1;
    }
    currentIdx = idx;
    lastTrigger =
      triggerEl && typeof triggerEl.focus === 'function'
        ? triggerEl
        : document.activeElement && typeof document.activeElement.focus === 'function'
          ? document.activeElement
          : null;
    renderCurrent();
    if (!dialog.open && typeof dialog.showModal === 'function') dialog.showModal();
    if (closeBtn && typeof closeBtn.focus === 'function') closeBtn.focus();
  };

  const step = (delta) => {
    if (items.length <= 1) return;
    currentIdx = mod(currentIdx + delta, items.length);
    renderCurrent();
  };

  if (prevBtn) prevBtn.addEventListener('click', () => step(-1));
  if (nextBtn) nextBtn.addEventListener('click', () => step(1));
  if (closeBtn) closeBtn.addEventListener('click', () => dialog.close());
  dialog.addEventListener('click', (e) => { if (e.target === dialog) dialog.close(); });
  dialog.addEventListener('keydown', (e) => {
    if (!dialog.open) return;
    if (e.key === 'ArrowLeft') { e.preventDefault(); step(-1); }
    else if (e.key === 'ArrowRight') { e.preventDefault(); step(1); }
  });
  dialog.addEventListener('close', () => {
    const target = lastTrigger;
    lastTrigger = null;
    if (target && typeof target.focus === 'function') target.focus();
  });

  onLangChange(() => { if (dialog.open) renderCurrent(); });
  return { registerItems, openBySrc };
}

/* ── 3. Desktop & Tablet 3D Fanned Deck (Drag-and-Move, 0fps Idle) ───────── */
function initDesktopDeck(lightbox) {
  const root = document.getElementById('desktop-deck');
  if (!root) return;
  const stage = root.querySelector('.deck-stage') || root;
  const cards = Array.from(root.querySelectorAll('[data-deck-card]'));
  if (!cards.length) return;

  const prevBtn = root.querySelector('[data-deck-prev]');
  const nextBtn = root.querySelector('[data-deck-next]');
  const tabs = Array.from(root.querySelectorAll('[data-deck-tab]'));
  const titleEl = root.querySelector('[data-deck-title]');
  const descEl = root.querySelector('[data-deck-desc]');
  const zoomBtn = root.querySelector('[data-deck-zoom]');
  const counterEl = root.querySelector('[data-deck-counter]');

  const N = cards.length;
  const metas = cards.map(readItemMeta);
  lightbox.registerItems(metas);

  let deckPos = 0;
  let targetPos = 0;
  let velocity = 0;
  let rafId = null;
  let lastTime = 0;
  let lastActiveIdx = -1;

  let isDragging = false;
  let didDrag = false;
  let dragStartX = 0;
  let dragStartPos = 0;
  let lastDragX = 0;
  let lastDragTime = 0;
  let dragVelocity = 0;

  const getFanSpacing = () => {
    const w = stage.clientWidth || 640;
    return window.innerWidth <= 820 ? Math.min(82, w * 0.22) : Math.min(148, Math.max(96, w * 0.165));
  };

  const updateCaptionAndTabs = (activeIdx, force) => {
    if (!force && activeIdx === lastActiveIdx) return;
    lastActiveIdx = activeIdx;
    const meta = metas[activeIdx] || metas[0];
    if (titleEl) titleEl.textContent = meta.titleKey ? t(meta.titleKey, meta.titleFallback) : meta.titleFallback;
    if (descEl) descEl.textContent = meta.descKey ? t(meta.descKey, meta.descFallback) : meta.descFallback;
    if (counterEl) counterEl.textContent = `${pad2(activeIdx + 1)} / ${pad2(N)}`;
    tabs.forEach((tab, i) => {
      const sel = i === activeIdx;
      tab.setAttribute('aria-selected', String(sel));
      tab.setAttribute('tabindex', sel ? '0' : '-1');
    });
    syncAllPills(false);
  };

  const renderDeck = (forceMeta = false) => {
    const spacing = getFanSpacing();
    const nearestIdx = mod(Math.round(deckPos), N);
    const dimStep = getTheme() === 'dark' ? 0.12 : 0.06;

    updateCaptionAndTabs(nearestIdx, forceMeta);

    for (let i = 0; i < N; i++) {
      const d = wrapSigned(i - deckPos, N);
      const absD = Math.abs(d);
      const tx = d * spacing;
      const ty = absD * absD * 9.5;
      const tz = -absD * 72;
      const rz = d * 4.6;
      const ry = -d * 6.5;
      const scale = Math.max(0.76, 1 - absD * 0.085);
      const opacity = absD > 1.75 ? clamp(1 - (absD - 1.75) * 2.5, 0, 1) : 1;
      const brightness = clamp(1 - absD * dimStep, 0.72, 1);
      const zIndex = Math.round(50 - absD * 12);

      const card = cards[i];
      card.style.transform = `translate3d(${tx.toFixed(2)}px, ${ty.toFixed(2)}px, ${tz.toFixed(2)}px) rotateZ(${rz.toFixed(2)}deg) rotateY(${ry.toFixed(2)}deg) scale(${scale.toFixed(3)})`;
      card.style.opacity = opacity.toFixed(3);
      card.style.filter = absD < 0.05 ? 'none' : `brightness(${brightness.toFixed(3)})`;
      card.style.zIndex = String(zIndex);
      card.classList.toggle('is-active', absD < 0.35);
      card.setAttribute('aria-current', absD < 0.35 ? 'true' : 'false');
    }
  };

  const tick = (now) => {
    const dt = clamp((now - lastTime) / 1000, 0.001, 0.032);
    lastTime = now;

    if (!isDragging) {
      if (isReducedMotion()) {
        deckPos = targetPos;
        velocity = 0;
      } else {
        velocity += (targetPos - deckPos) * 195 * dt;
        velocity *= Math.exp(-23 * dt);
        deckPos += velocity * dt;
      }
    }

    renderDeck(false);

    if (isDragging || Math.abs(targetPos - deckPos) > 0.0008 || Math.abs(velocity) > 0.002) {
      rafId = requestAnimationFrame(tick);
    } else {
      deckPos = targetPos;
      velocity = 0;
      renderDeck(false);
      rafId = null;
    }
  };

  const wake = () => {
    if (rafId !== null) return;
    lastTime = performance.now();
    rafId = requestAnimationFrame(tick);
  };

  const goToIndex = (idx) => {
    const curIdx = Math.round(targetPos);
    const diff = wrapSigned(idx - mod(curIdx, N), N);
    targetPos = curIdx + diff;
    wake();
  };

  const step = (delta) => {
    targetPos = Math.round(targetPos) + delta;
    wake();
  };

  cards.forEach((card, idx) => {
    card.addEventListener('click', () => {
      if (didDrag) return;
      const activeIdx = mod(Math.round(targetPos), N);
      if (activeIdx === idx) lightbox.openBySrc(metas[idx].src, metas[idx], card);
      else goToIndex(idx);
    });
  });

  if (prevBtn) prevBtn.addEventListener('click', () => step(-1));
  if (nextBtn) nextBtn.addEventListener('click', () => step(1));
  if (zoomBtn) {
    zoomBtn.addEventListener('click', () => {
      const idx = mod(Math.round(targetPos), N);
      lightbox.openBySrc(metas[idx].src, metas[idx], zoomBtn);
    });
  }
  if (tabs.length) wireRovingTabs(tabs, goToIndex);

  stage.addEventListener('pointerdown', (e) => {
    if (e.button !== 0 && e.pointerType === 'mouse') return;
    isDragging = true;
    didDrag = false;
    dragStartX = e.clientX;
    lastDragX = e.clientX;
    lastDragTime = performance.now();
    dragStartPos = deckPos;
    dragVelocity = 0;
    velocity = 0;
    stage.classList.add('is-dragging');
    try { stage.setPointerCapture(e.pointerId); } catch {}
    wake();
  });

  stage.addEventListener('pointermove', (e) => {
    if (!isDragging) return;
    const dx = e.clientX - dragStartX;
    if (Math.abs(dx) > 6) didDrag = true;
    const spacing = Math.max(90, getFanSpacing() * 1.45);
    deckPos = dragStartPos - dx / spacing;
    targetPos = deckPos;
    const now = performance.now();
    const dt = Math.max(1, now - lastDragTime) / 1000;
    dragVelocity = -((e.clientX - lastDragX) / spacing) / dt;
    lastDragX = e.clientX;
    lastDragTime = now;
  });

  const endDrag = (e) => {
    if (!isDragging) return;
    isDragging = false;
    stage.classList.remove('is-dragging');
    try { stage.releasePointerCapture(e.pointerId); } catch {}
    const projected = deckPos + clamp(dragVelocity * 0.16, -1.2, 1.2);
    targetPos = Math.round(projected);
    velocity = clamp(dragVelocity * 0.35, -4, 4);
    wake();
    setTimeout(() => { didDrag = false; }, 40);
  };

  stage.addEventListener('pointerup', endDrag);
  stage.addEventListener('pointercancel', endDrag);
  stage.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowLeft') { e.preventDefault(); step(-1); }
    else if (e.key === 'ArrowRight') { e.preventDefault(); step(1); }
  });

  window.addEventListener('resize', () => renderDeck(false), { passive: true });
  onThemeChange(() => renderDeck(false));
  onLangChange(() => renderDeck(true));
  renderDeck(true);
}

/* ── 4. Phone Viewport-Portal Carousel (Phase-Locked, 0fps Idle) ─────────── */
function initMobilePortal(lightbox) {
  const root = document.getElementById('mobile-portal');
  if (!root) return;
  const track = root.querySelector('[data-portal-track]');
  if (!track) return;
  const slides = Array.from(track.querySelectorAll('[data-portal-slide]'));
  if (!slides.length) return;

  const prevBtn = root.querySelector('[data-portal-prev]');
  const nextBtn = root.querySelector('[data-portal-next]');
  const tabs = Array.from(root.querySelectorAll('[data-portal-tab]'));
  const titleEl = root.querySelector('[data-portal-title]');
  const descEl = root.querySelector('[data-portal-desc]');
  const zoomBtn = root.querySelector('[data-portal-zoom]');
  const counterEl = root.querySelector('[data-portal-counter]');

  const stage = root.querySelector('.portal-stage') || track.parentElement;
  const phoneFrame = root.querySelector('.phone-frame');
  const phoneScreen = root.querySelector('.phone-screen') || track.parentElement;

  let outerLayer = stage.querySelector('.portal-outer-layer');
  if (!outerLayer) {
    outerLayer = document.createElement('div');
    outerLayer.className = 'portal-outer-layer';
    outerLayer.setAttribute('aria-hidden', 'true');
    stage.insertBefore(outerLayer, phoneFrame);
  }

  const M = slides.length;
  const metas = slides.map(readItemMeta);
  lightbox.registerItems(metas);

  let portalPos = 0;
  let targetPos = 0;
  let velocity = 0;
  let rafId = null;
  let lastTime = 0;
  let lastActiveIdx = -1;

  let isDragging = false;
  let didDrag = false;
  let dragStartX = 0;
  let dragStartPos = 0;
  let lastDragX = 0;
  let lastDragTime = 0;
  let dragVelocity = 0;

  const outerEls = [];
  outerLayer.innerHTML = '';
  metas.forEach((meta, idx) => {
    const outer = document.createElement('button');
    outer.type = 'button';
    outer.className = 'portal-outer-plate';
    outer.setAttribute('tabindex', '-1');
    outer.setAttribute('aria-hidden', 'true');
    const oImg = document.createElement('img');
    oImg.src = meta.src;
    oImg.alt = '';
    oImg.decoding = 'async';
    oImg.loading = 'lazy';
    outer.appendChild(oImg);
    outer.addEventListener('click', () => {
      if (didDrag) return;
      goToIndex(idx);
    });
    outerLayer.appendChild(outer);
    outerEls.push(outer);
  });

  const getPortalStride = () => {
    const sw = phoneScreen ? phoneScreen.clientWidth : 0;
    if (sw > 80) return sw;
    return window.innerWidth <= 820 ? 168 : 200;
  };

  const updateCaptionAndTabs = (activeIdx, force) => {
    if (!force && activeIdx === lastActiveIdx) return;
    lastActiveIdx = activeIdx;
    const meta = metas[activeIdx] || metas[0];
    if (titleEl) titleEl.textContent = meta.titleKey ? t(meta.titleKey, meta.titleFallback) : meta.titleFallback;
    if (descEl) descEl.textContent = meta.descKey ? t(meta.descKey, meta.descFallback) : meta.descFallback;
    if (counterEl) counterEl.textContent = `${pad2(activeIdx + 1)} / ${pad2(M)}`;
    tabs.forEach((tab, i) => {
      const sel = i === activeIdx;
      tab.setAttribute('aria-selected', String(sel));
      tab.setAttribute('tabindex', sel ? '0' : '-1');
    });
    syncAllPills(false);
  };

  const renderPortal = (forceMeta = false) => {
    const stride = getPortalStride();
    const nearestIdx = mod(Math.round(portalPos), M);
    updateCaptionAndTabs(nearestIdx, forceMeta);

    for (let i = 0; i < M; i++) {
      const d = wrapSigned(i - portalPos, M);
      const absD = Math.abs(d);
      const x = d * stride;

      const slide = slides[i];
      const isCurrent = i === nearestIdx;
      slide.style.transform = `translate3d(${x.toFixed(2)}px, 0, 0)`;
      slide.style.visibility = absD < 1.35 ? 'visible' : 'hidden';
      slide.setAttribute('aria-hidden', isCurrent ? 'false' : 'true');
      if ('inert' in slide) slide.inert = !isCurrent;

      const outer = outerEls[i];
      const scale = absD < 0.5 ? 0.92 : Math.max(0.84, 0.92 - (absD - 0.5) * 0.04);
      const edgeFade = absD > 1.75 ? clamp(1 - (absD - 1.75) * 2.4, 0, 1) : 1;
      const opacity = (absD < 0.45 ? 0.84 : Math.max(0.56, 0.80 - (absD - 0.5) * 0.12)) * edgeFade;

      outer.style.transform = `translate3d(${x.toFixed(2)}px, 0, 0) scale(${scale.toFixed(3)})`;
      outer.style.opacity = opacity.toFixed(3);
      outer.style.zIndex = String(Math.round(16 - absD * 3));
      outer.style.pointerEvents = absD > 0.45 && absD < 1.85 ? 'auto' : 'none';
    }
  };

  const tick = (now) => {
    const dt = clamp((now - lastTime) / 1000, 0.001, 0.032);
    lastTime = now;

    if (!isDragging) {
      if (isReducedMotion()) {
        portalPos = targetPos;
        velocity = 0;
      } else {
        velocity += (targetPos - portalPos) * 175 * dt;
        velocity *= Math.exp(-24 * dt);
        portalPos += velocity * dt;
      }
    }

    renderPortal(false);

    if (isDragging || Math.abs(targetPos - portalPos) > 0.0008 || Math.abs(velocity) > 0.002) {
      rafId = requestAnimationFrame(tick);
    } else {
      portalPos = targetPos;
      velocity = 0;
      renderPortal(false);
      rafId = null;
    }
  };

  const wake = () => {
    if (rafId !== null) return;
    lastTime = performance.now();
    rafId = requestAnimationFrame(tick);
  };

  function goToIndex(idx) {
    const curIdx = Math.round(targetPos);
    const diff = wrapSigned(idx - mod(curIdx, M), M);
    targetPos = curIdx + diff;
    wake();
  }

  const step = (delta) => {
    targetPos = Math.round(targetPos) + delta;
    wake();
  };

  if (prevBtn) prevBtn.addEventListener('click', () => step(-1));
  if (nextBtn) nextBtn.addEventListener('click', () => step(1));
  if (zoomBtn) {
    zoomBtn.addEventListener('click', () => {
      const idx = mod(Math.round(targetPos), M);
      lightbox.openBySrc(metas[idx].src, metas[idx], zoomBtn);
    });
  }
  if (phoneFrame) {
    phoneFrame.addEventListener('click', () => {
      if (didDrag) return;
      const idx = mod(Math.round(targetPos), M);
      lightbox.openBySrc(metas[idx].src, metas[idx], zoomBtn || phoneFrame);
    });
  }
  if (tabs.length) wireRovingTabs(tabs, goToIndex);

  stage.addEventListener('pointerdown', (e) => {
    if (e.button !== 0 && e.pointerType === 'mouse') return;
    isDragging = true;
    didDrag = false;
    dragStartX = e.clientX;
    lastDragX = e.clientX;
    lastDragTime = performance.now();
    dragStartPos = portalPos;
    dragVelocity = 0;
    velocity = 0;
    stage.classList.add('is-dragging');
    try { stage.setPointerCapture(e.pointerId); } catch {}
    wake();
  });

  stage.addEventListener('pointermove', (e) => {
    if (!isDragging) return;
    const dx = e.clientX - dragStartX;
    if (Math.abs(dx) > 6) didDrag = true;
    const stride = getPortalStride();
    portalPos = dragStartPos - dx / stride;
    targetPos = portalPos;
    const now = performance.now();
    const dt = Math.max(1, now - lastDragTime) / 1000;
    dragVelocity = -((e.clientX - lastDragX) / stride) / dt;
    lastDragX = e.clientX;
    lastDragTime = now;
  });

  const endDrag = (e) => {
    if (!isDragging) return;
    isDragging = false;
    stage.classList.remove('is-dragging');
    try { stage.releasePointerCapture(e.pointerId); } catch {}
    const projected = portalPos + clamp(dragVelocity * 0.18, -1.4, 1.4);
    targetPos = Math.round(projected);
    velocity = clamp(dragVelocity * 0.40, -5, 5);
    wake();
    setTimeout(() => { didDrag = false; }, 40);
  };

  stage.addEventListener('pointerup', endDrag);
  stage.addEventListener('pointercancel', endDrag);
  stage.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowLeft') { e.preventDefault(); step(-1); }
    else if (e.key === 'ArrowRight') { e.preventDefault(); step(1); }
  });

  window.addEventListener('resize', () => renderPortal(false), { passive: true });
  onLangChange(() => renderPortal(true));
  renderPortal(true);
}

/* ── 5. OS-Aware Downloads Shelf & Liner Notes ───────────────────────────── */
function initDownloadsAndLiner() {
  const cols = document.querySelectorAll('.dl-col[data-dl-os]');
  const linerBox = document.querySelector('[data-liner-notes]');
  if (!cols.length && !linerBox) return;

  const detected = detectVisitorOs();
  cols.forEach((col) => {
    const osList = (col.getAttribute('data-dl-os') || '').split(/\s+/);
    col.classList.toggle('dl-col--recommended', osList.includes(detected));
  });

  if (!linerBox) return;
  const tabs = Array.from(linerBox.querySelectorAll('[data-liner-tab]'));
  const bodyEl = linerBox.querySelector('[data-liner-body]');

  const selectLiner = (os) => {
    tabs.forEach((btn) => {
      const active = btn.getAttribute('data-liner-tab') === os;
      btn.setAttribute('aria-selected', String(active));
      btn.setAttribute('tabindex', active ? '0' : '-1');
    });
    const notes = {
      mac: t('liner.mac', 'Open the disk image and drag Musico into Applications. If macOS pauses the first open, go to System Settings -> Privacy & Security and click Open Anyway.'),
      win: t('liner.win', 'Run the installer to set up Musico, or unzip the portable archive anywhere. If Windows asks before opening an independent app, click More info and then Run anyway.'),
      and: t('liner.and', 'Open the downloaded package on your phone and allow installs from your browser once. Future updates install directly inside the app.'),
      ios: t('liner.ios', 'Install the iPhone and iPad package onto your device using your own Apple account with your preferred signing tool. Step-by-step instructions live in the User Guide.')
    };
    if (bodyEl) bodyEl.textContent = notes[os] || notes.mac;
    syncAllPills(false);
  };

  tabs.forEach((btn) => {
    btn.addEventListener('click', () => selectLiner(btn.getAttribute('data-liner-tab')));
  });

  document.querySelectorAll('[data-liner-os]').forEach((link) => {
    link.addEventListener('click', () => selectLiner(link.getAttribute('data-liner-os')));
  });

  selectLiner(detected);
  onLangChange(() => {
    const active = linerBox.querySelector('[data-liner-tab][aria-selected="true"]');
    selectLiner(active ? active.getAttribute('data-liner-tab') : detected);
  });
}

export function initHome() {
  initHeroFilm();
  const lightbox = createLightboxController();
  initDesktopDeck(lightbox);
  initMobilePortal(lightbox);
  initDownloadsAndLiner();
}
