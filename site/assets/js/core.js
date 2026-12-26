/* ============================================================================
   Musico Core Utilities — State Bus, Chrome, Sliding Pills, Releases & MPA VT
   ============================================================================ */

export const ASSET_V = '20261227a';
export const BASE = location.pathname.indexOf('/musico') === 0 ? '/musico/' : '/';

const reducedMotionMQ = window.matchMedia
  ? window.matchMedia('(prefers-reduced-motion: reduce)')
  : { matches: false };

const finePointerMQ = window.matchMedia
  ? window.matchMedia('(hover: hover) and (pointer: fine)')
  : { matches: false };

export function isReducedMotion() {
  return Boolean(reducedMotionMQ && reducedMotionMQ.matches);
}

export function isFinePointer() {
  return Boolean(finePointerMQ && finePointerMQ.matches);
}

export function escHtml(s) {
  return String(s)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

export function clamp(v, lo, hi) {
  return Math.max(lo, Math.min(hi, v));
}

export function mod(n, m) {
  return ((n % m) + m) % m;
}

export function wrapSigned(diff, n) {
  const half = n / 2;
  return (((diff + half) % n) + n) % n - half;
}

export function pad2(n) {
  return n < 10 ? '0' + n : String(n);
}

export function detectVisitorOs() {
  const ua = (navigator.userAgent || '').toLowerCase();
  const plat = ((navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || '').toLowerCase();
  if (/iphone|ipad|ipod/.test(ua)) return 'ios';
  if (/android/.test(ua)) return 'and';
  if (/mac/.test(plat) || /mac os/.test(ua)) return 'mac';
  if (/win/.test(plat) || /windows/.test(ua)) return 'win';
  return 'mac';
}

/* ── Event Bus ───────────────────────────────────────────────────────────── */
const themeListeners = new Set();
const langListeners = new Set();

export function onThemeChange(fn) {
  if (typeof fn === 'function') themeListeners.add(fn);
  return () => themeListeners.delete(fn);
}

export function emitThemeChange(theme) {
  themeListeners.forEach((fn) => {
    try { fn(theme); } catch {}
  });
}

export function onLangChange(fn) {
  if (typeof fn === 'function') langListeners.add(fn);
  return () => langListeners.delete(fn);
}

export function emitLangChange(lang) {
  langListeners.forEach((fn) => {
    try { fn(lang); } catch {}
  });
}

/* ── Toast Helper ────────────────────────────────────────────────────────── */
let toastTimer = null;

export function showToast(msg) {
  const el = document.getElementById('musico-toast');
  if (!el || !msg) return;
  el.textContent = msg;
  el.classList.add('show');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    el.classList.remove('show');
  }, 2400);
}

/* ── Copy Buttons ────────────────────────────────────────────────────────── */
function fallbackCopy(text, cb, failMsg) {
  let ok = false;
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.style.position = 'fixed';
  ta.style.opacity = '0';
  document.body.appendChild(ta);
  ta.select();
  try { ok = document.execCommand('copy'); } catch { ok = false; }
  ta.remove();
  if (ok) cb();
  else showToast(failMsg);
}

export function initCopyButtons(t) {
  document.addEventListener('click', (e) => {
    const btn = e.target && e.target.closest ? e.target.closest('[data-copy-target],[data-copy-text]') : null;
    if (!btn) return;
    let text = btn.getAttribute('data-copy-text');
    if (!text) {
      const target = document.querySelector(btn.getAttribute('data-copy-target'));
      if (target) text = target.textContent;
    }
    if (!text) return;

    const done = () => {
      showToast(t('toast.copied', 'Copied to clipboard'));
      const prev = btn.textContent;
      const key = btn.getAttribute('data-i18n');
      btn.textContent = t('btn.copied', 'Copied');
      setTimeout(() => {
        btn.textContent = key ? t(key, prev) : prev;
      }, 1600);
    };
    const failMsg = t('toast.copyFail', 'Copy blocked by browser; select text manually.');
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(done).catch(() => fallbackCopy(text, done, failMsg));
    } else {
      fallbackCopy(text, done, failMsg);
    }
  });
}

/* ── Header Scroll State, Mobile Drawer & Scroll Hairline ────────────────── */
export function initChrome() {
  const header = document.querySelector('.site-header');
  if (header && !header.classList.contains('site-header--solid')) {
    const onScroll = () => header.classList.toggle('scrolled', window.scrollY > 18);
    onScroll();
    window.addEventListener('scroll', onScroll, { passive: true });
  }

  const menuBtn = document.getElementById('mobile-menu-btn');
  const drawer = document.getElementById('mobile-drawer');
  if (menuBtn && drawer) {
    const closeDrawer = (restoreFocus) => {
      drawer.classList.remove('open');
      menuBtn.setAttribute('aria-expanded', 'false');
      document.body.style.overflow = '';
      if (restoreFocus && typeof menuBtn.focus === 'function') menuBtn.focus();
    };
    menuBtn.addEventListener('click', () => {
      const open = !drawer.classList.contains('open');
      drawer.classList.toggle('open', open);
      menuBtn.setAttribute('aria-expanded', String(open));
      document.body.style.overflow = open ? 'hidden' : '';
      if (open) requestAnimationFrame(() => syncAllPills(true));
    });
    drawer.querySelectorAll('a').forEach((a) => {
      a.addEventListener('click', () => closeDrawer(false));
    });
    drawer.addEventListener('click', (e) => {
      if (e.target === drawer) closeDrawer(true);
    });
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && drawer.classList.contains('open')) closeDrawer(true);
    });
  }

  const barEl = document.querySelector('.scroll-progress-bar');
  if (barEl) {
    let progressRaf = 0;
    const updateBar = () => {
      progressRaf = 0;
      const docH = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
      const ratio = clamp(window.scrollY / docH, 0, 1);
      barEl.style.transform = `scaleX(${ratio.toFixed(4)})`;
    };
    window.addEventListener('scroll', () => {
      if (!progressRaf) progressRaf = requestAnimationFrame(updateBar);
    }, { passive: true });
    window.addEventListener('resize', updateBar, { passive: true });
    updateBar();
  }
}

/* ── Shared GPU Sliding Segmented Pills (Width-Delta RO Guarded) ─────────── */
const pillEntries = [];

function syncPillEntry(entry, instant) {
  const active = entry.group.querySelector(
    'button[aria-selected="true"], button[aria-pressed="true"], button[aria-checked="true"]'
  );
  if (!active || active.offsetWidth === 0) return;
  if (instant || isReducedMotion()) entry.group.classList.add('segmented--instant');
  entry.pill.style.width = `${active.offsetWidth}px`;
  entry.pill.style.height = `${active.offsetHeight}px`;
  entry.pill.style.top = `${active.offsetTop}px`;
  entry.pill.style.transform = `translate3d(${active.offsetLeft}px, 0, 0)`;
  if (instant || isReducedMotion()) {
    void entry.pill.offsetWidth;
    entry.group.classList.remove('segmented--instant');
  }
}

export function syncAllPills(instant = false) {
  pillEntries.forEach((entry) => syncPillEntry(entry, instant));
}

export function initSlidingPills() {
  const groups = document.querySelectorAll('.segmented');
  if (!groups.length) return;

  groups.forEach((group) => {
    if (pillEntries.some((e) => e.group === group)) return;
    let pill = group.querySelector('.segmented-pill');
    if (!pill) {
      pill = document.createElement('span');
      pill.className = 'segmented-pill';
      pill.setAttribute('aria-hidden', 'true');
      group.insertBefore(pill, group.firstChild);
    }
    group.classList.add('has-pill');
    pillEntries.push({ group, pill, lastW: -1 });

    const buttons = Array.from(group.querySelectorAll('button[role="tab"], button[role="radio"]'));
    if (buttons.length) {
      buttons.forEach((btn, idx) => {
        btn.addEventListener('keydown', (e) => {
          let nextIdx = -1;
          if (e.key === 'ArrowRight') nextIdx = (idx + 1) % buttons.length;
          else if (e.key === 'ArrowLeft') nextIdx = (idx - 1 + buttons.length) % buttons.length;
          else if (e.key === 'Home') nextIdx = 0;
          else if (e.key === 'End') nextIdx = buttons.length - 1;
          if (nextIdx !== -1) {
            e.preventDefault();
            buttons[nextIdx].focus();
            buttons[nextIdx].click();
          }
        });
      });
    }
  });

  if (typeof ResizeObserver === 'function') {
    const ro = new ResizeObserver((entries) => {
      entries.forEach((roEntry) => {
        const w = Math.round(roEntry.contentRect.width);
        const match = pillEntries.find((p) => p.group === roEntry.target);
        if (!match) return;
        if (match.lastW !== -1 && Math.abs(w - match.lastW) < 2) return;
        match.lastW = w;
        syncPillEntry(match, true);
      });
    });
    pillEntries.forEach((entry) => ro.observe(entry.group));
  } else {
    window.addEventListener('resize', () => syncAllPills(true), { passive: true });
  }

  onLangChange(() => requestAnimationFrame(() => syncAllPills(true)));
  if (document.fonts && document.fonts.ready) {
    document.fonts.ready.then(() => syncAllPills(true));
  }
  requestAnimationFrame(() => syncAllPills(true));
}

/* ── Same-Origin Latest Release Direct Downloads ─────────────────────────── */
export function initLatestDownloads() {
  const nodes = document.querySelectorAll('[data-dl-asset],[data-release-tag]');
  if (!nodes.length) return;

  const fmtMb = (bytes) => (bytes && typeof bytes === 'number' ? `${(bytes / (1024 * 1024)).toFixed(1)} MB` : '');

  const applyRelease = (data) => {
    if (!data || !data.tag_name) return;
    document.querySelectorAll('[data-release-tag]').forEach((el) => {
      el.textContent = data.tag_name;
    });
    const assets = data.assets || [];
    document.querySelectorAll('[data-dl-asset]').forEach((link) => {
      const suffix = link.getAttribute('data-dl-asset');
      const found = assets.find((a) => a.name === suffix || (a.name && a.name.endsWith(suffix)));
      if (found && found.browser_download_url) {
        link.setAttribute('href', found.browser_download_url);
        const sizeEl = link.querySelector('[data-dl-size]');
        if (sizeEl && found.size) sizeEl.textContent = fmtMb(found.size);
      }
    });
  };

  const CACHE_KEY = 'musico-latest-release-v2';
  const synced = window.__MUSICO_LATEST_RELEASE__;
  if (synced && synced.tag_name) {
    applyRelease(synced);
    try { localStorage.setItem(CACHE_KEY, JSON.stringify({ ts: Date.now(), data: synced })); } catch {}
    return;
  }

  let shouldFetch = true;
  try {
    const cached = JSON.parse(localStorage.getItem(CACHE_KEY) || 'null');
    if (cached && cached.data && cached.data.tag_name) {
      applyRelease(cached.data);
      if (cached.ts && Date.now() - cached.ts < 15 * 60 * 1000) shouldFetch = false;
    }
  } catch {}

  if (!shouldFetch || typeof fetch !== 'function') return;
  fetch('https://api.github.com/repos/SEANPNEX/Musico/releases/latest', {
    headers: { Accept: 'application/vnd.github+json' }
  })
    .then((r) => (r.ok ? r.json() : null))
    .then((data) => {
      if (!data || !data.tag_name) return;
      applyRelease(data);
      try { localStorage.setItem(CACHE_KEY, JSON.stringify({ ts: Date.now(), data })); } catch {}
    })
    .catch(() => {});
}

/* ── Directional MPA View Transitions + bfcache Restore ──────────────────── */
function pageOrderFromPath(pathname) {
  if (!pathname) return 0;
  if (pathname.includes('/guide')) return 1;
  if (pathname.includes('/developers')) return 2;
  if (pathname.includes('/404')) return 3;
  return 0;
}

function applyDirectionType(vt, fromPath, toPath) {
  if (!vt || !vt.types || typeof vt.types.add !== 'function') return;
  vt.types.add(pageOrderFromPath(toPath) < pageOrderFromPath(fromPath) ? 'nav-back' : 'nav-forward');
}

export function initPageTransitions({ applyTheme, getLang, setLanguage }) {
  const root = document.documentElement;
  const hasNativeMpaVT = 'onpagereveal' in window;

  if (hasNativeMpaVT && !isReducedMotion()) {
    window.addEventListener('pageswap', (e) => {
      if (!e.viewTransition) return;
      const fromUrl = e.activation && e.activation.from ? e.activation.from.url : location.href;
      const toUrl = e.activation && e.activation.entry ? e.activation.entry.url : '';
      try {
        applyDirectionType(e.viewTransition, new URL(fromUrl).pathname, toUrl ? new URL(toUrl).pathname : location.pathname);
      } catch {}
    });
    window.addEventListener('pagereveal', (e) => {
      if (!e.viewTransition) return;
      const fromUrl = e.activation && e.activation.from ? e.activation.from.url : '';
      try {
        const fromPath = fromUrl ? new URL(fromUrl).pathname : '';
        if (fromPath) applyDirectionType(e.viewTransition, fromPath, location.pathname);
        else if (e.viewTransition.types && typeof e.viewTransition.types.add === 'function') e.viewTransition.types.add('nav-forward');
      } catch {}
    });
  } else if (!isReducedMotion()) {
    try {
      if (sessionStorage.getItem('musico-nav-enter') === '1') {
        sessionStorage.removeItem('musico-nav-enter');
        root.classList.add('page-entering');
        setTimeout(() => root.classList.remove('page-entering'), 240);
      }
    } catch {}

    document.addEventListener('click', (e) => {
      if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
      const a = e.target && e.target.closest ? e.target.closest('a[data-internal-link]') : null;
      if (!a || a.target === '_blank' || a.hasAttribute('download')) return;
      let dest;
      try { dest = new URL(a.href, location.href); } catch { return; }
      if (dest.origin !== location.origin || dest.pathname === location.pathname) return;
      e.preventDefault();
      root.classList.add('page-leaving');
      try { sessionStorage.setItem('musico-nav-enter', '1'); } catch {}
      setTimeout(() => { location.href = dest.href; }, 120);
    });
  }

  window.addEventListener('pageshow', (e) => {
    root.classList.remove('page-leaving', 'is-booting');
    if (e.persisted) {
      let savedTheme = null;
      try { savedTheme = localStorage.getItem('musico-theme'); } catch {}
      const sysDark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
      applyTheme(savedTheme || (sysDark ? 'dark' : 'light'), false);

      const params = new URLSearchParams(location.search);
      let qLang = params.get('lang');
      if (qLang === 'jp') qLang = 'ja';
      let savedLang = null;
      try { savedLang = localStorage.getItem('musico-lang'); } catch {}
      const desiredLang = qLang || savedLang || 'en';
      if (desiredLang !== getLang()) setLanguage(desiredLang, { animate: false });
    }
  });
}

export function finishBoot() {
  if (typeof requestAnimationFrame === 'function') {
    requestAnimationFrame(() => document.documentElement.classList.remove('is-booting'));
  } else {
    document.documentElement.classList.remove('is-booting');
  }
}
