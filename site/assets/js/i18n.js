/* ============================================================================
   Musico i18n Engine — 4-Language Loader, GPU Locale Capsule & Blur-Morph
   ============================================================================ */

import { ASSET_V, emitLangChange, isReducedMotion, showToast, syncAllPills } from './core.js';

window.MUSICO_I18N = window.MUSICO_I18N || {};

let currentLang = 'en';
let origTitle = '';

function htmlLangAttr(lang) {
  if (lang === 'zh') return 'zh-Hans';
  if (lang === 'ja') return 'ja';
  if (lang === 'fr') return 'fr';
  return 'en';
}

export function getLang() {
  return currentLang;
}

export function t(key, fallback) {
  const pack = window.MUSICO_I18N && window.MUSICO_I18N[currentLang];
  if (pack && Object.prototype.hasOwnProperty.call(pack, key) && pack[key] != null) {
    return pack[key];
  }
  const enPack = window.MUSICO_I18N && window.MUSICO_I18N.en;
  if (enPack && Object.prototype.hasOwnProperty.call(enPack, key) && enPack[key] != null) {
    return enPack[key];
  }
  return fallback !== undefined ? fallback : key;
}

/* ── Overlapping Per-Character Blur-Morph (rapid-switch safe) ────────────── */
function clearMorphHost(el) {
  if (el._morphTimer) {
    clearTimeout(el._morphTimer);
    el._morphTimer = 0;
  }
  if (Array.isArray(el._morphAnims)) {
    el._morphAnims.forEach((a) => {
      try { a.cancel(); } catch {}
    });
    el._morphAnims = null;
  }
  el.classList.remove('morph-host');
}

function makeCharTrack(text, cls, ariaHidden) {
  const track = document.createElement('span');
  track.className = `morph-track ${cls}`;
  if (ariaHidden) track.setAttribute('aria-hidden', 'true');
  const spans = [];
  for (const ch of Array.from(text)) {
    const s = document.createElement('span');
    s.className = 'morph-ch';
    s.textContent = ch === ' ' ? '\u00A0' : ch;
    track.appendChild(s);
    spans.push(s);
  }
  return { track, spans };
}

function isInViewport(el) {
  const r = el.getBoundingClientRect();
  return r.width > 0 && r.height > 0 && r.bottom > 0 && r.top < window.innerHeight;
}

function morphTextElement(el, nextText, animate) {
  const prevText = el.dataset.currentText || el.textContent || '';
  el._morphGen = (el._morphGen || 0) + 1;
  const gen = el._morphGen;
  clearMorphHost(el);

  const charsIn = Array.from(nextText);
  const charsOut = Array.from(prevText);
  const shouldMorph =
    animate &&
    !isReducedMotion() &&
    prevText !== nextText &&
    charsIn.length <= 90 &&
    charsOut.length <= 90 &&
    typeof el.animate === 'function' &&
    isInViewport(el);

  if (!shouldMorph) {
    el.textContent = nextText;
    el.dataset.currentText = nextText;
    return;
  }

  el.dataset.currentText = nextText;
  el.textContent = '';
  el.classList.add('morph-host');

  const outTrack = makeCharTrack(prevText, 'morph-track--out', true);
  const inTrack = makeCharTrack(nextText, 'morph-track--in', false);
  el.append(outTrack.track, inTrack.track);

  const anims = [];
  let maxEnd = 0;
  const ease = 'cubic-bezier(0.22, 1, 0.36, 1)';
  const outStep = Math.min(14, Math.max(4, Math.floor(180 / Math.max(1, outTrack.spans.length))));
  const inStep = Math.min(16, Math.max(5, Math.floor(200 / Math.max(1, inTrack.spans.length))));

  outTrack.spans.forEach((span, i) => {
    const delay = i * outStep;
    maxEnd = Math.max(maxEnd, delay + 210);
    anims.push(
      span.animate(
        [
          { opacity: 1, filter: 'blur(0px)', transform: 'translate3d(0,0,0)' },
          { opacity: 0, filter: 'blur(4px)', transform: 'translate3d(0,-2px,0)' }
        ],
        { duration: 210, delay, easing: ease, fill: 'forwards' }
      )
    );
  });

  inTrack.spans.forEach((span, i) => {
    const delay = 26 + i * inStep;
    maxEnd = Math.max(maxEnd, delay + 250);
    anims.push(
      span.animate(
        [
          { opacity: 0, filter: 'blur(4.5px)', transform: 'translate3d(0,2px,0)' },
          { opacity: 1, filter: 'blur(0px)', transform: 'translate3d(0,0,0)' }
        ],
        { duration: 250, delay, easing: ease, fill: 'forwards' }
      )
    );
  });

  el._morphAnims = anims;
  el._morphTimer = window.setTimeout(() => {
    if (el._morphGen !== gen) return;
    clearMorphHost(el);
    el.textContent = nextText;
  }, maxEnd + 36);
}

/* ── Original Snapshot & Pack Hydration ──────────────────────────────────── */
function saveOriginals() {
  if (!origTitle) origTitle = document.title;
  document.querySelectorAll('[data-i18n]').forEach((el) => {
    if (!el.hasAttribute('data-i18n-en')) el.setAttribute('data-i18n-en', el.textContent);
    if (!el.dataset.currentText) el.dataset.currentText = el.textContent;
  });
  document.querySelectorAll('[data-i18n-html]').forEach((el) => {
    if (!el.hasAttribute('data-i18n-html-en')) el.setAttribute('data-i18n-html-en', el.innerHTML);
  });
  document.querySelectorAll('[data-i18n-placeholder]').forEach((el) => {
    if (!el.hasAttribute('data-i18n-ph-en')) el.setAttribute('data-i18n-ph-en', el.getAttribute('placeholder') || '');
  });
  document.querySelectorAll('[data-i18n-aria]').forEach((el) => {
    if (!el.hasAttribute('data-i18n-aria-en')) el.setAttribute('data-i18n-aria-en', el.getAttribute('aria-label') || '');
  });
  document.querySelectorAll('[data-i18n-title-attr]').forEach((el) => {
    if (!el.hasAttribute('data-i18n-title-en')) el.setAttribute('data-i18n-title-en', el.getAttribute('title') || '');
  });
}

function applyPack(lang, dict, animate = false) {
  document.documentElement.lang = htmlLangAttr(lang);

  const titleMeta = document.querySelector('meta[name="i18n-title"]');
  if (titleMeta) {
    const tKey = titleMeta.getAttribute('content');
    document.title = (dict && dict[tKey]) || (window.MUSICO_I18N.en && window.MUSICO_I18N.en[tKey]) || origTitle;
  }

  document.querySelectorAll('[data-i18n]').forEach((el) => {
    const key = el.getAttribute('data-i18n');
    const fallback = el.getAttribute('data-i18n-en') || el.textContent;
    const nextText = (dict && dict[key]) || fallback;
    if (el.hasAttribute('data-i18n-morph')) {
      morphTextElement(el, nextText, animate);
    } else {
      el.textContent = nextText;
      el.dataset.currentText = nextText;
    }
  });

  document.querySelectorAll('[data-i18n-html]').forEach((el) => {
    const key = el.getAttribute('data-i18n-html');
    const fallback = el.getAttribute('data-i18n-html-en') || el.innerHTML;
    el.innerHTML = (dict && dict[key]) || fallback;
  });

  document.querySelectorAll('[data-i18n-placeholder]').forEach((el) => {
    const key = el.getAttribute('data-i18n-placeholder');
    const fallback = el.getAttribute('data-i18n-ph-en') || '';
    el.setAttribute('placeholder', (dict && dict[key]) || fallback);
  });

  document.querySelectorAll('[data-i18n-aria]').forEach((el) => {
    const key = el.getAttribute('data-i18n-aria');
    const fallback = el.getAttribute('data-i18n-aria-en') || '';
    el.setAttribute('aria-label', (dict && dict[key]) || fallback);
  });

  document.querySelectorAll('[data-i18n-title-attr]').forEach((el) => {
    const key = el.getAttribute('data-i18n-title-attr');
    const fallback = el.getAttribute('data-i18n-title-en') || '';
    el.setAttribute('title', (dict && dict[key]) || fallback);
  });

  document.querySelectorAll('a[data-internal-link]').forEach((a) => {
    const raw = a.getAttribute('data-href-base') || a.getAttribute('href');
    a.setAttribute('data-href-base', raw);
    const [path, hashPart] = raw.split('#');
    const hash = hashPart ? `#${hashPart}` : '';
    a.setAttribute('href', lang === 'en' ? `${path}${hash}` : `${path}?lang=${lang}${hash}`);
  });

  emitLangChange(lang);
}

function syncLocaleCapsules(lang, instant = false) {
  document.querySelectorAll('[data-lang-val]').forEach((btn) => {
    const active = btn.getAttribute('data-lang-val') === lang;
    btn.setAttribute('aria-checked', String(active));
    btn.setAttribute('tabindex', active ? '0' : '-1');
  });
  syncAllPills(instant);
}

export function setLanguage(lang, { animate = false } = {}) {
  if (!['en', 'zh', 'ja', 'fr'].includes(lang)) lang = 'en';
  currentLang = lang;
  try { localStorage.setItem('musico-lang', lang); } catch {}

  syncLocaleCapsules(lang, !animate);

  if (lang === 'en') {
    applyPack('en', window.MUSICO_I18N.en || null, animate);
    return;
  }

  if (window.MUSICO_I18N[lang]) {
    applyPack(lang, window.MUSICO_I18N[lang], animate);
    return;
  }

  const cacheKey = `musico-i18n:${ASSET_V}:${lang}`;
  try {
    const cachedRaw = sessionStorage.getItem(cacheKey);
    if (cachedRaw) {
      window.MUSICO_I18N[lang] = JSON.parse(cachedRaw);
      applyPack(lang, window.MUSICO_I18N[lang], animate);
      return;
    }
  } catch {}

  const script = document.createElement('script');
  script.src = new URL(`../i18n/${lang}.js?v=${ASSET_V}`, import.meta.url).href;
  script.onload = () => {
    try {
      if (window.MUSICO_I18N[lang]) {
        sessionStorage.setItem(cacheKey, JSON.stringify(window.MUSICO_I18N[lang]));
      }
    } catch {}
    if (currentLang === lang) {
      applyPack(lang, window.MUSICO_I18N[lang] || {}, animate);
    }
  };
  script.onerror = () => {
    showToast('Language pack unavailable; showing English.');
    currentLang = 'en';
    syncLocaleCapsules('en', true);
    applyPack('en', window.MUSICO_I18N.en || null, false);
  };
  document.head.appendChild(script);
}

export function initI18n() {
  saveOriginals();
  const params = new URLSearchParams(location.search);
  let qLang = params.get('lang');
  if (qLang === 'jp') qLang = 'ja';
  let saved = null;
  try { saved = localStorage.getItem('musico-lang'); } catch {}
  const initial = qLang || saved || 'en';

  document.querySelectorAll('[data-lang-val]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const nextLang = btn.getAttribute('data-lang-val');
      if (!nextLang || nextLang === currentLang) return;
      setLanguage(nextLang, { animate: true });
      try {
        const u = new URL(location.href);
        if (nextLang === 'en') u.searchParams.delete('lang');
        else u.searchParams.set('lang', nextLang);
        history.replaceState(null, '', u.toString());
      } catch {}
    });
  });

  setLanguage(initial, { animate: false });
}
