/* ============================================================================
   Musico App Shell — Theme, 4-Language i18n, Releases, Docs Tools & Generator
   ============================================================================ */
(function () {
  'use strict';

  var BASE = location.pathname.indexOf('/musico') === 0 ? '/musico/' : '/';
  var ASSET_V = '20261209c';

  window.MUSICO_I18N = window.MUSICO_I18N || {};

  function isReducedMotion() {
    return Boolean(window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
  }

  function escHtml(s) {
    return String(s)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  /* ── Toast Helper ────────────────────────────────────────────────────── */
  var toastTimer = null;
  function showToast(msg) {
    var el = document.getElementById('musico-toast');
    if (!el || !msg) return;
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () {
      el.classList.remove('show');
    }, 2400);
  }

  /* ── Theme Toggle (Zero-Flash + View Transitions) ────────────────────── */
  var themeChangeCallbacks = [];
  function onThemeChange(fn) {
    if (typeof fn === 'function') themeChangeCallbacks.push(fn);
  }

  function applyTheme(theme, persist) {
    var next = theme === 'dark' ? 'dark' : 'light';
    document.documentElement.dataset.theme = next;
    document.documentElement.style.colorScheme = next;
    if (persist !== false) {
      try { localStorage.setItem('musico-theme', next); } catch (e) {}
    }
    var btn = document.getElementById('theme-toggle');
    if (btn) btn.setAttribute('aria-pressed', String(next === 'dark'));
    themeChangeCallbacks.forEach(function (fn) {
      try { fn(next); } catch (e) {}
    });
  }

  function initTheme() {
    var saved = null;
    try { saved = localStorage.getItem('musico-theme'); } catch (e) {}
    var sysDark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
    applyTheme(saved || (sysDark ? 'dark' : 'light'), false);

    var btn = document.getElementById('theme-toggle');
    if (!btn) return;

    btn.addEventListener('click', function () {
      var next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
      var notify = function () {
        showToast(
          next === 'dark'
            ? t('toast.darkOn', 'Dark mode')
            : t('toast.lightOn', 'Light mode')
        );
      };

      if (typeof document.startViewTransition !== 'function' || isReducedMotion()) {
        applyTheme(next, true);
        notify();
        return;
      }

      var rect = btn.getBoundingClientRect();
      var x = rect.left + rect.width / 2;
      var y = rect.top + rect.height / 2;
      var endRadius = Math.hypot(
        Math.max(x, window.innerWidth - x),
        Math.max(y, window.innerHeight - y)
      );

      document.documentElement.classList.add('theme-transitioning');
      var transition = document.startViewTransition(function () {
        applyTheme(next, true);
      });
      transition.ready.then(function () {
        document.documentElement.animate(
          {
            clipPath: [
              'circle(0px at ' + x + 'px ' + y + 'px)',
              'circle(' + endRadius + 'px at ' + x + 'px ' + y + 'px)'
            ]
          },
          {
            duration: 360,
            easing: 'cubic-bezier(0.23, 1, 0.32, 1)',
            pseudoElement: '::view-transition-new(root)'
          }
        );
      }).catch(function () {});

      transition.finished.finally(function () {
        document.documentElement.classList.remove('theme-transitioning');
        notify();
      });
    });
  }

  /* ── 4-Language i18n Loader (en, zh -> zh-Hans, ja, fr) ──────────────── */
  var currentLang = 'en';
  var origTitle = '';
  var langChangeCallbacks = [];

  function htmlLangAttr(lang) {
    if (lang === 'zh') return 'zh-Hans';
    if (lang === 'ja') return 'ja';
    if (lang === 'fr') return 'fr';
    return 'en';
  }

  function t(key, fallback) {
    var pack = window.MUSICO_I18N && window.MUSICO_I18N[currentLang];
    if (pack && Object.prototype.hasOwnProperty.call(pack, key) && pack[key] != null) {
      return pack[key];
    }
    var enPack = window.MUSICO_I18N && window.MUSICO_I18N.en;
    if (enPack && Object.prototype.hasOwnProperty.call(enPack, key) && enPack[key] != null) {
      return enPack[key];
    }
    return fallback !== undefined ? fallback : key;
  }

  function onLangChange(fn) {
    if (typeof fn === 'function') langChangeCallbacks.push(fn);
  }

  function saveOriginals() {
    if (!origTitle) origTitle = document.title;
    document.querySelectorAll('[data-i18n]').forEach(function (el) {
      if (!el.hasAttribute('data-i18n-en')) el.setAttribute('data-i18n-en', el.textContent);
    });
    document.querySelectorAll('[data-i18n-html]').forEach(function (el) {
      if (!el.hasAttribute('data-i18n-html-en')) el.setAttribute('data-i18n-html-en', el.innerHTML);
    });
    document.querySelectorAll('[data-i18n-placeholder]').forEach(function (el) {
      if (!el.hasAttribute('data-i18n-ph-en')) el.setAttribute('data-i18n-ph-en', el.getAttribute('placeholder') || '');
    });
    document.querySelectorAll('[data-i18n-aria]').forEach(function (el) {
      if (!el.hasAttribute('data-i18n-aria-en')) el.setAttribute('data-i18n-aria-en', el.getAttribute('aria-label') || '');
    });
    document.querySelectorAll('[data-i18n-title-attr]').forEach(function (el) {
      if (!el.hasAttribute('data-i18n-title-en')) el.setAttribute('data-i18n-title-en', el.getAttribute('title') || '');
    });
  }

  function applyPack(lang, dict) {
    document.documentElement.lang = htmlLangAttr(lang);

    var titleMeta = document.querySelector('meta[name="i18n-title"]');
    if (titleMeta) {
      var tKey = titleMeta.getAttribute('content');
      document.title = (dict && dict[tKey]) || (window.MUSICO_I18N.en && window.MUSICO_I18N.en[tKey]) || origTitle;
    }

    document.querySelectorAll('[data-i18n]').forEach(function (el) {
      var key = el.getAttribute('data-i18n');
      var fallback = el.getAttribute('data-i18n-en') || el.textContent;
      el.textContent = (dict && dict[key]) || fallback;
    });

    document.querySelectorAll('[data-i18n-html]').forEach(function (el) {
      var key = el.getAttribute('data-i18n-html');
      var fallback = el.getAttribute('data-i18n-html-en') || el.innerHTML;
      el.innerHTML = (dict && dict[key]) || fallback;
    });

    document.querySelectorAll('[data-i18n-placeholder]').forEach(function (el) {
      var key = el.getAttribute('data-i18n-placeholder');
      var fallback = el.getAttribute('data-i18n-ph-en') || '';
      el.setAttribute('placeholder', (dict && dict[key]) || fallback);
    });

    document.querySelectorAll('[data-i18n-aria]').forEach(function (el) {
      var key = el.getAttribute('data-i18n-aria');
      var fallback = el.getAttribute('data-i18n-aria-en') || '';
      el.setAttribute('aria-label', (dict && dict[key]) || fallback);
    });

    document.querySelectorAll('[data-i18n-title-attr]').forEach(function (el) {
      var key = el.getAttribute('data-i18n-title-attr');
      var fallback = el.getAttribute('data-i18n-title-en') || '';
      el.setAttribute('title', (dict && dict[key]) || fallback);
    });

    document.querySelectorAll('a[data-internal-link]').forEach(function (a) {
      var raw = a.getAttribute('data-href-base') || a.getAttribute('href');
      a.setAttribute('data-href-base', raw);
      var parts = raw.split('#');
      var path = parts[0];
      var hash = parts[1] ? '#' + parts[1] : '';
      a.setAttribute('href', lang === 'en' ? path + hash : path + '?lang=' + lang + hash);
    });

    langChangeCallbacks.forEach(function (fn) {
      try { fn(lang); } catch (e) {}
    });
  }

  function setLanguage(lang) {
    if (['en', 'zh', 'ja', 'fr'].indexOf(lang) === -1) lang = 'en';
    currentLang = lang;
    try { localStorage.setItem('musico-lang', lang); } catch (e) {}

    var LABELS = { en: 'EN', zh: '简体中文', ja: '日本語', fr: 'Français' };
    var langLabel = document.getElementById('lang-label');
    if (langLabel) langLabel.textContent = LABELS[lang] || 'EN';

    document.querySelectorAll('#lang-menu [data-lang-val]').forEach(function (opt) {
      opt.setAttribute('aria-selected', String(opt.getAttribute('data-lang-val') === lang));
    });

    if (lang === 'en') {
      applyPack('en', window.MUSICO_I18N.en || null);
      return;
    }

    if (window.MUSICO_I18N[lang]) {
      applyPack(lang, window.MUSICO_I18N[lang]);
      return;
    }

    var cacheKey = 'musico-i18n:' + ASSET_V + ':' + lang;
    try {
      var cachedRaw = sessionStorage.getItem(cacheKey);
      if (cachedRaw) {
        window.MUSICO_I18N[lang] = JSON.parse(cachedRaw);
        applyPack(lang, window.MUSICO_I18N[lang]);
        return;
      }
    } catch (e) {}

    var script = document.createElement('script');
    script.src = BASE + 'assets/i18n/' + lang + '.js?v=' + ASSET_V;
    script.onload = function () {
      try {
        if (window.MUSICO_I18N[lang]) {
          sessionStorage.setItem(cacheKey, JSON.stringify(window.MUSICO_I18N[lang]));
        }
      } catch (e) {}
      if (currentLang === lang) {
        applyPack(lang, window.MUSICO_I18N[lang] || {});
      }
    };
    script.onerror = function () {
      showToast('Language pack unavailable; showing English.');
      currentLang = 'en';
      if (langLabel) langLabel.textContent = 'EN';
      applyPack('en', window.MUSICO_I18N.en || null);
    };
    document.head.appendChild(script);
  }

  function initI18n() {
    saveOriginals();
    var params = new URLSearchParams(location.search);
    var qLang = params.get('lang');
    if (qLang === 'jp') qLang = 'ja';
    var saved = null;
    try { saved = localStorage.getItem('musico-lang'); } catch (e) {}
    var initial = qLang || saved || 'en';

    var langBtn = document.getElementById('lang-btn');
    var langMenu = document.getElementById('lang-menu');
    if (langBtn && langMenu) {
      var closeMenu = function (restoreFocus) {
        langMenu.hidden = true;
        langBtn.setAttribute('aria-expanded', 'false');
        if (restoreFocus && typeof langBtn.focus === 'function') langBtn.focus();
      };

      langBtn.addEventListener('click', function (e) {
        e.stopPropagation();
        var nextOpen = langMenu.hidden;
        langMenu.hidden = !nextOpen;
        langBtn.setAttribute('aria-expanded', String(nextOpen));
      });

      langMenu.querySelectorAll('[data-lang-val]').forEach(function (opt) {
        opt.addEventListener('click', function () {
          var nextLang = opt.getAttribute('data-lang-val');
          closeMenu(false);
          setLanguage(nextLang);
          try {
            var u = new URL(location.href);
            if (nextLang === 'en') u.searchParams.delete('lang');
            else u.searchParams.set('lang', nextLang);
            history.replaceState(null, '', u.toString());
          } catch (err) {}
        });
      });

      document.addEventListener('click', function (e) {
        if (!langMenu.hidden && !langMenu.contains(e.target) && !langBtn.contains(e.target)) {
          closeMenu(false);
        }
      });

      document.addEventListener('keydown', function (e) {
        if (e.key === 'Escape' && !langMenu.hidden) closeMenu(true);
      });
    }

    setLanguage(initial);
  }

  /* ── Copy Buttons ────────────────────────────────────────────────────── */
  function copyText(text, btn) {
    if (!text) return;
    var done = function () {
      showToast(t('toast.copied', 'Copied to clipboard'));
      if (btn) {
        var prev = btn.textContent;
        var key = btn.getAttribute('data-i18n');
        btn.textContent = t('btn.copied', 'Copied');
        setTimeout(function () {
          btn.textContent = key ? t(key, prev) : prev;
        }, 1600);
      }
    };
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(done).catch(function () { fallbackCopy(text, done); });
    } else {
      fallbackCopy(text, done);
    }
  }

  function fallbackCopy(text, cb) {
    var ok = false;
    var ta = document.createElement('textarea');
    ta.value = text;
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    try { ok = document.execCommand('copy'); } catch (e) { ok = false; }
    ta.remove();
    if (ok) cb();
    else showToast(t('toast.copyFail', 'Copy blocked by browser — select text manually.'));
  }

  function initCopyButtons() {
    document.addEventListener('click', function (e) {
      var btn = e.target && e.target.closest ? e.target.closest('[data-copy-target],[data-copy-text]') : null;
      if (!btn) return;
      var text = btn.getAttribute('data-copy-text');
      if (!text) {
        var target = document.querySelector(btn.getAttribute('data-copy-target'));
        if (target) text = target.textContent;
      }
      copyText(text, btn);
    });
  }

  /* ── OS-Aware Downloads & Plain First-Open Notes ─────────────────────── */
  function detectVisitorOs() {
    var ua = (navigator.userAgent || '').toLowerCase();
    var plat = ((navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || '').toLowerCase();
    if (/iphone|ipad|ipod/.test(ua)) return 'ios';
    if (/android/.test(ua)) return 'and';
    if (/mac/.test(plat) || /mac os/.test(ua)) return 'mac';
    if (/win/.test(plat) || /windows/.test(ua)) return 'win';
    return 'mac';
  }

  function initDownloadsAndLiner() {
    var cards = document.querySelectorAll('.dl-card[data-dl-os], .dl-tile[data-dl-os]');
    var linerBox = document.querySelector('[data-liner-notes]');
    if (!cards.length && !linerBox) return;

    var detected = detectVisitorOs();
    cards.forEach(function (card) {
      var osAttr = card.getAttribute('data-dl-os') || '';
      var matches = osAttr.split(/\s+/).indexOf(detected) !== -1;
      card.classList.toggle('dl-card--recommended', matches);
      card.classList.toggle('dl-tile--recommended', matches);
    });

    if (!linerBox) return;
    var tabs = Array.prototype.slice.call(linerBox.querySelectorAll('[data-liner-tab]'));
    var bodyEl = linerBox.querySelector('[data-liner-body]');

    function selectLiner(os) {
      tabs.forEach(function (btn) {
        var active = btn.getAttribute('data-liner-tab') === os;
        if (btn.getAttribute('role') === 'tab') {
          btn.setAttribute('aria-selected', String(active));
          btn.setAttribute('tabindex', active ? '0' : '-1');
        } else {
          btn.setAttribute('aria-pressed', String(active));
        }
      });

      var notes = {
        mac: t('liner.mac', 'Open the disk image and drag Musico into Applications. If macOS pauses the first open, go to System Settings -> Privacy & Security and click Open Anyway.'),
        win: t('liner.win', 'Run the installer to set up Musico, or unzip the portable archive anywhere. If Windows asks before opening an independent app, click More info and then Run anyway.'),
        and: t('liner.and', 'Open the downloaded package on your phone and allow installs from your browser once. Future updates install directly inside the app.'),
        ios: t('liner.ios', 'Install the iPhone and iPad package onto your device using your own Apple account with your preferred signing tool. Step-by-step instructions live in the User Guide.')
      };
      if (bodyEl) bodyEl.textContent = notes[os] || notes.mac;
    }

    tabs.forEach(function (btn, idx) {
      btn.addEventListener('click', function () {
        selectLiner(btn.getAttribute('data-liner-tab'));
      });
      btn.addEventListener('keydown', function (e) {
        if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') {
          e.preventDefault();
          var next = e.key === 'ArrowRight'
            ? tabs[(idx + 1) % tabs.length]
            : tabs[(idx - 1 + tabs.length) % tabs.length];
          next.focus();
          selectLiner(next.getAttribute('data-liner-tab'));
        }
      });
    });

    document.querySelectorAll('[data-liner-os]').forEach(function (link) {
      link.addEventListener('click', function () {
        selectLiner(link.getAttribute('data-liner-os'));
      });
    });

    selectLiner(detected);
    onLangChange(function () {
      var active = linerBox.querySelector('[data-liner-tab][aria-pressed="true"], [data-liner-tab][aria-selected="true"]');
      selectLiner(active ? active.getAttribute('data-liner-tab') : detected);
    });
  }

  /* ── Same-Origin Latest Release Direct Downloads ─────────────────────── */
  function initLatestDownloads() {
    var nodes = document.querySelectorAll('[data-dl-asset],[data-release-tag]');
    if (!nodes.length) return;

    function fmtMb(bytes) {
      if (!bytes || typeof bytes !== 'number') return '';
      return (bytes / (1024 * 1024)).toFixed(1) + ' MB';
    }

    function applyRelease(data) {
      if (!data || !data.tag_name) return;
      document.querySelectorAll('[data-release-tag]').forEach(function (el) {
        el.textContent = data.tag_name;
      });
      var assets = data.assets || [];
      document.querySelectorAll('[data-dl-asset]').forEach(function (link) {
        var suffix = link.getAttribute('data-dl-asset');
        var found = assets.find(function (a) {
          return a.name === suffix || (a.name && a.name.slice(-suffix.length) === suffix);
        });
        if (found && found.browser_download_url) {
          link.setAttribute('href', found.browser_download_url);
          var sizeEl = link.querySelector('[data-dl-size]');
          if (sizeEl && found.size) sizeEl.textContent = fmtMb(found.size);
        }
      });
    }

    var CACHE_KEY = 'musico-latest-release-v2';
    var synced = window.__MUSICO_LATEST_RELEASE__;
    if (synced && synced.tag_name) {
      applyRelease(synced);
      try {
        localStorage.setItem(CACHE_KEY, JSON.stringify({ ts: Date.now(), data: synced }));
      } catch (e) {}
      return;
    }

    var shouldFetch = true;
    try {
      var cached = JSON.parse(localStorage.getItem(CACHE_KEY) || 'null');
      if (cached && cached.data && cached.data.tag_name) {
        applyRelease(cached.data);
        if (cached.ts && Date.now() - cached.ts < 15 * 60 * 1000) {
          shouldFetch = false;
        }
      }
    } catch (e) {}

    if (!shouldFetch || typeof fetch !== 'function') return;
    fetch('https://api.github.com/repos/SEANPNEX/Musico/releases/latest', {
      headers: { Accept: 'application/vnd.github+json' }
    })
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (data) {
        if (!data || !data.tag_name) return;
        applyRelease(data);
        try {
          localStorage.setItem(CACHE_KEY, JSON.stringify({ ts: Date.now(), data: data }));
        } catch (e) {}
      })
      .catch(function () {});
  }

  /* ── Install Platform Tabs (/guide/) ─────────────────────────────────── */
  function initInstallTabs() {
    var box = document.getElementById('install-switcher');
    if (!box) return;
    var tabs = Array.prototype.slice.call(box.querySelectorAll('[data-install-tab]'));
    var panels = Array.prototype.slice.call(box.querySelectorAll('[data-install-panel]'));
    if (!tabs.length) return;

    function select(key) {
      tabs.forEach(function (tab) {
        var active = tab.getAttribute('data-install-tab') === key;
        tab.setAttribute('aria-selected', String(active));
        tab.setAttribute('tabindex', active ? '0' : '-1');
      });
      panels.forEach(function (p) {
        p.hidden = p.getAttribute('data-install-panel') !== key;
      });
      if (window.__syncPills) window.__syncPills();
    }

    tabs.forEach(function (tab) {
      tab.addEventListener('click', function () {
        select(tab.getAttribute('data-install-tab'));
      });
    });

    select(tabs[0].getAttribute('data-install-tab') || 'apple');
  }

  /* ── Interactive .musico.js Starter Generator (/developers/) ─────────── */
  function highlightJs(raw) {
    return escHtml(raw)
      .replace(/(\/\/[^\n]*)/g, '<span class="tok-cm">$1</span>')
      .replace(/\b(var|function|async|await|return|if|throw|new|true|false|null)\b/g, '<span class="tok-kw">$1</span>')
      .replace(/('(?:\\.|[^'\\])*')/g, '<span class="tok-str">$1</span>');
  }

  function initStarterGenerator() {
    var box = document.getElementById('starter-generator');
    if (!box) return;

    var STORAGE_KEY = 'musico-gen-state-v1';
    var idInput = document.getElementById('gen-id');
    var nameInput = document.getElementById('gen-name');
    var badgeInput = document.getElementById('gen-badge');
    var hostsInput = document.getElementById('gen-hosts');
    var statusEl = document.getElementById('gen-status');
    var resetBtn = document.getElementById('gen-reset');
    var outCode = document.getElementById('gen-code');
    var outCmd = document.getElementById('gen-cmd');
    var dlBtn = document.getElementById('gen-download');
    var capInputs = box.querySelectorAll('input[name="gen-cap"]');

    if (!idInput || !nameInput || !badgeInput || !hostsInput || !outCode || !outCmd || !dlBtn) return;

    try {
      var saved = JSON.parse(sessionStorage.getItem(STORAGE_KEY) || 'null');
      if (saved) {
        if (saved.id) idInput.value = saved.id;
        if (saved.name) nameInput.value = saved.name;
        if (saved.badge) badgeInput.value = saved.badge;
        if (saved.hosts) hostsInput.value = saved.hosts;
        if (Array.isArray(saved.caps)) {
          capInputs.forEach(function (cb) { cb.checked = saved.caps.indexOf(cb.value) !== -1; });
        }
      }
    } catch (e) {}

    function selectedCaps() {
      var list = [];
      capInputs.forEach(function (cb) { if (cb.checked) list.push(cb.value); });
      return list;
    }

    function buildCode() {
      var warnings = [];
      var rawId = (idInput.value || '').trim();
      if (!/^[a-z0-9._-]{3,64}$/.test(rawId)) {
        warnings.push(t('gen.warn.id', 'Extension ID must match ^[a-z0-9._-]{3,64}$ (lowercase, dots, hyphens).'));
      }
      var id = rawId || 'com.example.musico.starter';
      var name = (nameInput.value || 'My Music Source').trim();
      var badge = (badgeInput.value || 'MusicExt').trim().slice(0, 16);

      var hosts = (hostsInput.value || '')
        .split(',')
        .map(function (s) {
          var clean = s.trim().replace(/^https?:\/\//i, '').replace(/\/.*$/, '');
          if (s.trim() && clean !== s.trim()) {
            warnings.push(t('gen.warn.host', 'Stripped scheme/path from permissions.hosts entry; use bare domains only.'));
          }
          return clean;
        })
        .filter(Boolean);
      if (hosts.length === 0) hosts = ['api.music.example.com'];

      var caps = selectedCaps();
      if (caps.length === 0) {
        caps = ['stream'];
        warnings.push(t('gen.warn.caps', 'No capability selected — defaulting to ["stream"] so manifest remains valid.'));
      }

      if (statusEl) {
        if (warnings.length) {
          statusEl.textContent = warnings[0];
          statusEl.hidden = false;
        } else {
          statusEl.hidden = true;
        }
      }

      try {
        sessionStorage.setItem(STORAGE_KEY, JSON.stringify({
          id: idInput.value,
          name: nameInput.value,
          badge: badgeInput.value,
          hosts: hostsInput.value,
          caps: selectedCaps()
        }));
      } catch (e) {}

      var has = function (c) { return caps.indexOf(c) !== -1; };
      var primaryHost = hosts[0].replace(/^\*\./, '');

      var lines = [];
      lines.push('// ' + t('gen.code.header', 'Musico Extension API v1 Starter ({name})').replace('{name}', name));
      lines.push("'use strict';");
      lines.push('');
      lines.push('var manifest = {');
      lines.push('  apiVersion: 1,');
      lines.push('  id: ' + JSON.stringify(id).replace(/"/g, "'") + ',');
      lines.push('  name: ' + JSON.stringify(name).replace(/"/g, "'") + ',');
      lines.push("  version: '1.0.0',");
      lines.push('  badgeLabel: ' + JSON.stringify(badge).replace(/"/g, "'") + ',');
      lines.push('  capabilities: ' + JSON.stringify(caps) + ',');
      if (has('playlist') || has('tree')) {
        lines.push("  urlPatterns: ['^https?://(www\\\\.)?" + primaryHost.replace(/\./g, '\\\\.') + "/(playlist|folder)/[a-zA-Z0-9_-]+'],");
      } else {
        lines.push('  urlPatterns: [],');
      }
      if (has('search')) {
        lines.push("  searchKinds: ['track', 'playlist', 'album'],");
      }
      if (has('web_login')) {
        lines.push('  webLogin: {');
        lines.push("    loginUrl: 'https://" + primaryHost + "/login',");
        lines.push("    cookieDomains: ['." + primaryHost + "'],");
        lines.push("    requiredCookies: ['SESSION_ID']");
        lines.push('  },');
      }
      lines.push('  permissions: {');
      lines.push('    hosts: ' + JSON.stringify(hosts));
      lines.push('  }');
      lines.push('};');
      lines.push('');
      lines.push('// ' + t('gen.code.errHelper', 'Standard error helper with err.code for localized host UX'));
      lines.push('function extError(code, message) {');
      lines.push('  var err = new Error(message);');
      lines.push('  err.code = code;');
      lines.push('  return err;');
      lines.push('}');

      var exportsList = ['manifest: manifest'];

      if (has('playlist') || has('tree')) {
        lines.push('');
        lines.push('// ' + t('gen.code.collectionHooks', 'URL matching & cloud collection fetcher'));
        lines.push('function canHandle(input) {');
        lines.push("  var raw = String((input && (input.extractedUrl || input.rawText)) || '');");
        lines.push("  var m = raw.match(/\\/(playlist|folder)\\/([a-zA-Z0-9_-]+)/i);");
        lines.push('  if (!m) return { matched: false };');
        lines.push("  return { matched: true, remoteId: m[2], kind: m[1] === 'folder' ? 'folder' : 'playlist' };");
        lines.push('}');
        lines.push('');
        lines.push('async function fetchCollection(ctx, req) {');
        lines.push('  var match = canHandle({ rawText: req.url, extractedUrl: req.url });');
        lines.push("  if (!match.matched) throw extError('INVALID_URL', 'Unsupported URL.');");
        lines.push("  var headers = { Accept: 'application/json' };");
        if (has('cookie') || has('qr_login') || has('web_login')) {
          lines.push('  if (req.cookie) headers.Cookie = req.cookie;');
        }
        lines.push("  var res = await ctx.http.request({ method: 'GET', url: 'https://" + primaryHost + "/v1/collections/' + encodeURIComponent(match.remoteId), headers: headers });");
        lines.push("  if (res.status === 401 || res.status === 403) throw extError('AUTH_REQUIRED', 'Cookie required or expired.');");
        lines.push("  if (res.status >= 400) throw extError('NETWORK_ERROR', 'HTTP ' + String(res.status));");
        lines.push("  var data = JSON.parse(res.text || '{}');");
        lines.push('  return {');
        lines.push('    remoteId: match.remoteId,');
        lines.push("    title: String(data.title || match.remoteId),");
        lines.push('    tracks: (data.tracks || []).map(function (t, i) {');
        lines.push('      return {');
        lines.push('        remoteTrackId: String(t.id),');
        lines.push("        relativePath: String(i + 1).padStart(2, '0') + ' - ' + String(t.title || 'Untitled') + '.mp3',");
        lines.push("        title: String(t.title || 'Untitled'),");
        lines.push("        artist: t.artist || 'Unknown Artist',");
        lines.push('        durationSec: typeof t.durationSec === "number" ? t.durationSec : 0');
        lines.push('      };');
        lines.push('    }),');
        if (has('tree')) {
          lines.push('    subfolders: (data.folders || []).map(function (d) {');
          lines.push('      return { id: String(d.id), name: String(d.name), pathSegments: [String(d.name)] };');
          lines.push('    }),');
        }
        lines.push('    nextCursor: data.nextCursor || null');
        lines.push('  };');
        lines.push('}');
        exportsList.push('canHandle: canHandle', 'fetchCollection: fetchCollection');
      }

      if (has('tree')) {
        lines.push('');
        lines.push('// ' + t('gen.code.treeHook', 'Nested subfolder tree fetcher'));
        lines.push('async function fetchFolder(ctx, req) {');
        lines.push("  var headers = { Accept: 'application/json' };");
        if (has('cookie') || has('qr_login') || has('web_login')) {
          lines.push('  if (req.cookie) headers.Cookie = req.cookie;');
        }
        lines.push("  var res = await ctx.http.request({ method: 'GET', url: 'https://" + primaryHost + "/v1/folders/' + encodeURIComponent(req.folderId), headers: headers });");
        lines.push("  var data = JSON.parse(res.text || '{}');");
        lines.push("  var prefix = (req.pathSegments || []).join('/');");
        lines.push('  return {');
        lines.push('    folderId: req.folderId,');
        lines.push('    tracks: (data.files || []).map(function (f, i) {');
        lines.push("      return { remoteTrackId: String(f.id), relativePath: (prefix ? prefix + '/' : '') + String(f.name), title: String(f.title || f.name), trackNumber: i + 1 };");
        lines.push('    }),');
        lines.push('    subfolders: (data.folders || []).map(function (d) {');
        lines.push('      return { id: String(d.id), name: String(d.name), pathSegments: (req.pathSegments || []).concat([String(d.name)]) };');
        lines.push('    }),');
        lines.push('    nextCursor: data.nextCursor || null');
        lines.push('  };');
        lines.push('}');
        exportsList.push('fetchFolder: fetchFolder');
      }

      if (has('stream')) {
        lines.push('');
        lines.push('// ' + t('gen.code.streamHook', 'Audio stream URL resolver'));
        lines.push('async function resolveStream(ctx, req) {');
        lines.push("  var headers = { Accept: 'application/json' };");
        if (has('cookie') || has('qr_login') || has('web_login')) {
          lines.push('  if (req.cookie) headers.Cookie = req.cookie;');
        }
        lines.push("  var res = await ctx.http.request({ method: 'GET', url: 'https://" + primaryHost + "/v1/tracks/' + encodeURIComponent(req.remoteTrackId) + '/stream', headers: headers });");
        lines.push("  if (res.status >= 400) throw extError('NO_PLAYABLE_STREAM', 'Upstream HTTP ' + String(res.status));");
        lines.push("  var stream = JSON.parse(res.text || '{}');");
        lines.push("  return { url: String(stream.url), fileExtension: stream.ext || 'mp3', mimeType: stream.mime || 'audio/mpeg' };");
        lines.push('}');
        exportsList.push('resolveStream: resolveStream');
      }

      if (has('search')) {
        lines.push('');
        lines.push('// ' + t('gen.code.searchHook', 'Opt-in cloud search hook'));
        lines.push('async function search(ctx, req) {');
        lines.push("  var headers = { Accept: 'application/json' };");
        if (has('cookie') || has('qr_login') || has('web_login')) {
          lines.push('  if (req.cookie) headers.Cookie = req.cookie;');
        }
        lines.push("  var url = 'https://" + primaryHost + "/v1/search?q=' + encodeURIComponent(req.query) + '&kind=' + encodeURIComponent(req.kind || 'all') + '&limit=' + encodeURIComponent(String(req.limit || 20));");
        lines.push("  var res = await ctx.http.request({ method: 'GET', url: url, headers: headers });");
        lines.push("  var data = JSON.parse(res.text || '{}');");
        lines.push('  return {');
        lines.push('    items: (data.items || []).map(function (it) {');
        lines.push("      return { kind: 'track', remoteTrackId: String(it.id), title: String(it.title || 'Untitled'), artist: it.artist || 'Unknown Artist', durationSec: it.durationSec || 0 };");
        lines.push('    }),');
        lines.push('    nextCursor: data.nextCursor || null');
        lines.push('  };');
        lines.push('}');
        exportsList.push('search: search');
      }

      if (has('lyrics')) {
        lines.push('');
        lines.push('// ' + t('gen.code.lyricsHook', 'On-demand cloud lyrics search hook'));
        lines.push('async function searchLyrics(ctx, req) {');
        lines.push("  var q = encodeURIComponent((req.title || '') + ' ' + (req.artist || ''));");
        lines.push("  var res = await ctx.http.request({ method: 'GET', url: 'https://" + primaryHost + "/v1/lyrics?q=' + q });");
        lines.push("  var rows = JSON.parse(res.text || '[]');");
        lines.push('  return rows.map(function (row) {');
        lines.push('    return { externalId: row.id ? String(row.id) : null, title: row.title || req.title, artist: row.artist || req.artist, syncedLyrics: row.lrc || null, plainLyrics: row.plain || null };');
        lines.push('  });');
        lines.push('}');
        exportsList.push('searchLyrics: searchLyrics');
      }

      if (has('qr_login')) {
        lines.push('');
        lines.push('// ' + t('gen.code.qrHooks', 'QR code login session start & polling hooks'));
        lines.push('async function startQrLogin(ctx) {');
        lines.push("  var res = await ctx.http.request({ method: 'POST', url: 'https://" + primaryHost + "/v1/auth/qr/start' });");
        lines.push("  var d = JSON.parse(res.text || '{}');");
        lines.push('  return { sessionId: String(d.sessionId), qrContent: String(d.qrUrl), pollIntervalMs: 2000 };');
        lines.push('}');
        lines.push('');
        lines.push('async function pollQrLogin(ctx, req) {');
        lines.push("  var res = await ctx.http.request({ method: 'GET', url: 'https://" + primaryHost + "/v1/auth/qr/poll?id=' + encodeURIComponent(req.sessionId) });");
        lines.push("  var d = JSON.parse(res.text || '{}');");
        lines.push('  return { status: d.status, cookie: d.cookie || null, accountName: d.accountName || null };');
        lines.push('}');
        exportsList.push('startQrLogin: startQrLogin', 'pollQrLogin: pollQrLogin');
      }

      lines.push('');
      lines.push('module.exports = {');
      lines.push('  ' + exportsList.join(',\n  '));
      lines.push('};');

      var slug = id.split('.').pop().replace(/[^a-z0-9_-]/gi, '') || 'custom-ext';
      var file = slug + '.musico.js';
      outCode.innerHTML = highlightJs(lines.join('\n'));

      var cmd = 'node docs/extensions/tools/mock-runner.mjs ' + file + ' ';
      if (has('search')) cmd += 'search "Yoasobi" --kind track --limit 10';
      else if (has('lyrics')) cmd += 'search-lyrics "Idol" --artist "YOASOBI"';
      else if (has('playlist') || has('tree')) cmd += 'can-handle "https://' + primaryHost + '/playlist/demo_1"';
      else cmd += 'resolve-stream "track_1"';
      outCmd.innerHTML = '<span class="tok-cm"># ' + escHtml(t('gen.cli.header', 'Run locally with mock-runner.mjs (Node 18+)')) + '</span>\n' + escHtml(cmd);
      dlBtn.dataset.filename = file;
    }

    if (resetBtn) {
      resetBtn.addEventListener('click', function () {
        idInput.value = 'com.example.musico.starter';
        nameInput.value = 'My Music Source';
        badgeInput.value = 'MusicExt';
        hostsInput.value = 'api.music.example.com, *.cdn.music.example.com';
        var defaults = ['playlist', 'stream', 'search', 'cookie'];
        capInputs.forEach(function (cb) { cb.checked = defaults.indexOf(cb.value) !== -1; });
        try { sessionStorage.removeItem(STORAGE_KEY); } catch (e) {}
        buildCode();
      });
    }

    [idInput, nameInput, badgeInput, hostsInput].forEach(function (inp) {
      inp.addEventListener('input', buildCode);
    });
    capInputs.forEach(function (cb) {
      cb.addEventListener('change', buildCode);
    });

    dlBtn.addEventListener('click', function () {
      var blob = new Blob([outCode.textContent], { type: 'application/javascript;charset=utf-8' });
      var url = URL.createObjectURL(blob);
      var a = document.createElement('a');
      a.href = url;
      var fname = dlBtn.dataset.filename || 'extension.musico.js';
      a.download = fname;
      document.body.appendChild(a);
      a.click();
      a.remove();
      URL.revokeObjectURL(url);
      showToast(t('toast.downloaded', 'Downloaded {file}').replace('{file}', fname));
    });

    buildCode();
    onLangChange(buildCode);
  }

  /* ── Docs Command Palette (Cmd/Ctrl+K, Native <dialog>) ──────────────── */
  function initDocsPalette() {
    var palette = document.getElementById('docs-palette');
    if (!palette) return;
    var input = palette.querySelector('[data-palette-input]');
    var listEl = palette.querySelector('[data-palette-list]');
    var closeBtn = palette.querySelector('[data-palette-close]');
    if (!input || !listEl) return;

    var activeIndex = 0;
    var lastTrigger = null;

    function collectItems() {
      var items = [];
      document.querySelectorAll('.docs-main section[id] h2, .docs-main section[id] h3').forEach(function (h) {
        var sec = h.closest('section[id]');
        if (!sec) return;
        items.push({
          title: h.textContent.trim(),
          id: sec.id,
          kind: h.tagName === 'H2' ? '#' + sec.id : 'sub'
        });
      });
      return items;
    }

    function renderPalette(q) {
      var query = (q || '').toLowerCase().trim();
      var items = collectItems().filter(function (it) {
        return !query || it.title.toLowerCase().indexOf(query) !== -1 || it.id.indexOf(query) !== -1;
      }).slice(0, 14);

      if (!items.length) {
        listEl.innerHTML = '<div class="palette-empty">' + escHtml(t('docs.paletteEmpty', 'No matching section')) + '</div>';
        return;
      }
      activeIndex = Math.min(activeIndex, items.length - 1);
      listEl.innerHTML = items.map(function (it, idx) {
        return '<button type="button" class="palette-item' + (idx === activeIndex ? ' active' : '') + '" data-jump-id="' + escHtml(it.id) + '">' +
          '<span>' + escHtml(it.title) + '</span><small>' + escHtml(it.kind) + '</small></button>';
      }).join('');

      listEl.querySelectorAll('[data-jump-id]').forEach(function (btn) {
        btn.addEventListener('click', function () {
          var target = document.getElementById(btn.getAttribute('data-jump-id'));
          lastTrigger = null;
          palette.close();
          if (target) target.scrollIntoView({ behavior: isReducedMotion() ? 'auto' : 'smooth' });
        });
      });
    }

    function openPalette(triggerEl) {
      lastTrigger = (triggerEl && typeof triggerEl.focus === 'function')
        ? triggerEl
        : (document.activeElement && typeof document.activeElement.focus === 'function' ? document.activeElement : null);
      activeIndex = 0;
      input.value = '';
      renderPalette('');
      if (typeof palette.showModal === 'function') palette.showModal();
      input.focus();
    }

    document.querySelectorAll('[data-palette-open]').forEach(function (btn) {
      btn.addEventListener('click', function () { openPalette(btn); });
    });

    if (closeBtn) closeBtn.addEventListener('click', function () { palette.close(); });

    palette.addEventListener('click', function (e) {
      if (e.target === palette) palette.close();
    });

    palette.addEventListener('close', function () {
      var target = lastTrigger;
      lastTrigger = null;
      if (target && typeof target.focus === 'function') target.focus();
    });

    input.addEventListener('input', function () {
      activeIndex = 0;
      renderPalette(input.value);
    });

    input.addEventListener('keydown', function (e) {
      var btns = listEl.querySelectorAll('[data-jump-id]');
      if (!btns.length) return;
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        activeIndex = (activeIndex + 1) % btns.length;
        renderPalette(input.value);
      } else if (e.key === 'ArrowUp') {
        e.preventDefault();
        activeIndex = (activeIndex - 1 + btns.length) % btns.length;
        renderPalette(input.value);
      } else if (e.key === 'Enter') {
        e.preventDefault();
        btns[activeIndex].click();
      }
    });

    document.addEventListener('keydown', function (e) {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        if (palette.open) palette.close();
        else openPalette(null);
      }
    });
  }

  /* ── Header Scroll State, Mobile Nav Drawer & Scroll Hairline ────────── */
  function initChrome() {
    var header = document.querySelector('.site-header');
    if (header && !header.classList.contains('site-header--solid')) {
      var onScroll = function () {
        header.classList.toggle('scrolled', window.scrollY > 18);
      };
      onScroll();
      window.addEventListener('scroll', onScroll, { passive: true });
    }

    var menuBtn = document.getElementById('mobile-menu-btn');
    var drawer = document.getElementById('mobile-drawer');
    if (menuBtn && drawer) {
      var closeDrawer = function (restoreFocus) {
        drawer.classList.remove('open');
        menuBtn.setAttribute('aria-expanded', 'false');
        document.body.style.overflow = '';
        if (restoreFocus && typeof menuBtn.focus === 'function') menuBtn.focus();
      };
      menuBtn.addEventListener('click', function () {
        var open = !drawer.classList.contains('open');
        drawer.classList.toggle('open', open);
        menuBtn.setAttribute('aria-expanded', String(open));
        document.body.style.overflow = open ? 'hidden' : '';
      });
      drawer.querySelectorAll('a').forEach(function (a) {
        a.addEventListener('click', function () { closeDrawer(false); });
      });
      drawer.addEventListener('click', function (e) {
        if (e.target === drawer) closeDrawer(true);
      });
      document.addEventListener('keydown', function (e) {
        if (e.key === 'Escape' && drawer.classList.contains('open')) closeDrawer(true);
      });
    }

    var barEl = document.querySelector('.scroll-progress-bar');
    if (barEl) {
      var progressRaf = 0;
      var updateBar = function () {
        progressRaf = 0;
        var docH = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
        var ratio = Math.max(0, Math.min(1, window.scrollY / docH));
        barEl.style.transform = 'scaleX(' + ratio.toFixed(4) + ')';
      };
      window.addEventListener('scroll', function () {
        if (!progressRaf) progressRaf = requestAnimationFrame(updateBar);
      }, { passive: true });
      window.addEventListener('resize', updateBar, { passive: true });
      updateBar();
    }
  }

  /* ── Shared GPU Sliding Segmented Pills (Width-Delta RO Guarded) ─────── */
  function initSlidingPills() {
    var groups = document.querySelectorAll('.segmented');
    if (!groups.length) return;

    var pills = [];
    groups.forEach(function (group) {
      var pill = group.querySelector('.segmented-pill');
      if (!pill) {
        pill = document.createElement('span');
        pill.className = 'segmented-pill';
        pill.setAttribute('aria-hidden', 'true');
        group.insertBefore(pill, group.firstChild);
      }
      pills.push({ group: group, pill: pill, lastW: -1 });

      var tabs = Array.prototype.slice.call(group.querySelectorAll('button[role="tab"]'));
      if (tabs.length) {
        tabs.forEach(function (tab, idx) {
          tab.addEventListener('keydown', function (e) {
            if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') {
              e.preventDefault();
              var next = e.key === 'ArrowRight'
                ? tabs[(idx + 1) % tabs.length]
                : tabs[(idx - 1 + tabs.length) % tabs.length];
              next.focus();
              next.click();
            }
          });
        });
      }
    });

    function syncOne(entry, instant) {
      var active = entry.group.querySelector('button[aria-selected="true"], button[aria-pressed="true"]');
      if (!active) return;
      if (instant || isReducedMotion()) entry.group.classList.add('segmented--instant');
      entry.pill.style.width = active.offsetWidth + 'px';
      entry.pill.style.height = active.offsetHeight + 'px';
      entry.pill.style.top = active.offsetTop + 'px';
      entry.pill.style.transform = 'translate3d(' + active.offsetLeft + 'px, 0, 0)';
      if (instant || isReducedMotion()) {
        void entry.pill.offsetWidth;
        entry.group.classList.remove('segmented--instant');
      }
    }

    function syncAll(instant) {
      pills.forEach(function (entry) { syncOne(entry, instant); });
    }

    window.__syncPills = function () { syncAll(false); };
    if (typeof ResizeObserver === 'function') {
      var ro = new ResizeObserver(function (entries) {
        entries.forEach(function (roEntry) {
          var w = Math.round(roEntry.contentRect.width);
          for (var i = 0; i < pills.length; i++) {
            if (pills[i].group === roEntry.target) {
              if (pills[i].lastW !== -1 && Math.abs(w - pills[i].lastW) < 2) return;
              pills[i].lastW = w;
              syncOne(pills[i], true);
              break;
            }
          }
        });
      });
      pills.forEach(function (entry) { ro.observe(entry.group); });
    } else {
      window.addEventListener('resize', function () { syncAll(true); }, { passive: true });
    }

    onLangChange(function () { requestAnimationFrame(function () { syncAll(true); }); });
    if (document.fonts && document.fonts.ready) {
      document.fonts.ready.then(function () { syncAll(true); });
    }
    requestAnimationFrame(function () { syncAll(true); });
  }

  /* ── Directional MPA View Transitions + bfcache Restore ──────────────── */
  function pageOrderFromPath(pathname) {
    if (!pathname) return 0;
    if (pathname.indexOf('/guide') !== -1) return 1;
    if (pathname.indexOf('/developers') !== -1) return 2;
    if (pathname.indexOf('/404') !== -1) return 3;
    return 0;
  }

  function applyDirectionType(vt, fromPath, toPath) {
    if (!vt || !vt.types || typeof vt.types.add !== 'function') return;
    vt.types.add(pageOrderFromPath(toPath) < pageOrderFromPath(fromPath) ? 'nav-back' : 'nav-forward');
  }

  function initPageTransitions() {
    var root = document.documentElement;
    var hasNativeMpaVT = 'onpagereveal' in window;

    if (hasNativeMpaVT && !isReducedMotion()) {
      window.addEventListener('pageswap', function (e) {
        if (!e.viewTransition) return;
        var fromUrl = e.activation && e.activation.from ? e.activation.from.url : location.href;
        var toUrl = e.activation && e.activation.entry ? e.activation.entry.url : '';
        try {
          applyDirectionType(e.viewTransition, new URL(fromUrl).pathname, toUrl ? new URL(toUrl).pathname : location.pathname);
        } catch (err) {}
      });
      window.addEventListener('pagereveal', function (e) {
        if (!e.viewTransition) return;
        var fromUrl = e.activation && e.activation.from ? e.activation.from.url : '';
        try {
          var fromPath = fromUrl ? new URL(fromUrl).pathname : '';
          if (fromPath) applyDirectionType(e.viewTransition, fromPath, location.pathname);
          else if (e.viewTransition.types && typeof e.viewTransition.types.add === 'function') e.viewTransition.types.add('nav-forward');
        } catch (err) {}
      });
    }

    if (!hasNativeMpaVT && !isReducedMotion()) {
      try {
        if (sessionStorage.getItem('musico-nav-enter') === '1') {
          sessionStorage.removeItem('musico-nav-enter');
          root.classList.add('page-entering');
          setTimeout(function () { root.classList.remove('page-entering'); }, 240);
        }
      } catch (e) {}

      document.addEventListener('click', function (e) {
        if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        var a = e.target && e.target.closest ? e.target.closest('a[data-internal-link]') : null;
        if (!a || a.target === '_blank' || a.hasAttribute('download')) return;
        var dest;
        try { dest = new URL(a.href, location.href); } catch (err) { return; }
        if (dest.origin !== location.origin || dest.pathname === location.pathname) return;
        e.preventDefault();
        root.classList.add('page-leaving');
        try { sessionStorage.setItem('musico-nav-enter', '1'); } catch (err) {}
        setTimeout(function () { location.href = dest.href; }, 120);
      });
    }

    window.addEventListener('pageshow', function (e) {
      root.classList.remove('page-leaving');
      root.classList.remove('is-booting');
      if (e.persisted) {
        var savedTheme = null;
        try { savedTheme = localStorage.getItem('musico-theme'); } catch (err) {}
        var sysDark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
        applyTheme(savedTheme || (sysDark ? 'dark' : 'light'), false);
        var params = new URLSearchParams(location.search);
        var qLang = params.get('lang');
        if (qLang === 'jp') qLang = 'ja';
        var desiredLang = qLang || localStorage.getItem('musico-lang') || 'en';
        if (desiredLang !== currentLang) setLanguage(desiredLang);
      }
    });
  }

  /* ── Shared Public Bridge for studio-engines.js ──────────────────────── */
  window.MusicoApp = {
    t: t,
    getLang: function () { return currentLang; },
    onThemeChange: onThemeChange,
    onLangChange: onLangChange,
    showToast: showToast
  };

  /* ── Boot Sequence ───────────────────────────────────────────────────── */
  var booted = false;
  function boot() {
    if (booted) return;
    booted = true;
    initTheme();
    initChrome();
    initCopyButtons();
    initDownloadsAndLiner();
    initLatestDownloads();
    initInstallTabs();
    initStarterGenerator();
    initDocsPalette();
    initSlidingPills();
    initI18n();
    initPageTransitions();
    if (window.MusicoStudio && typeof window.MusicoStudio.init === 'function') {
      window.MusicoStudio.init();
    }
    if (typeof requestAnimationFrame === 'function') {
      requestAnimationFrame(function () {
        document.documentElement.classList.remove('is-booting');
      });
    } else {
      document.documentElement.classList.remove('is-booting');
    }
  }

  if (document.readyState !== 'loading') boot();
  else document.addEventListener('DOMContentLoaded', boot);
})();
