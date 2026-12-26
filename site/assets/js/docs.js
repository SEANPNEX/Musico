/* ============================================================================
   Musico Docs Runtime — Pattern 10 Side Drawer, Rail Pill, Palette & Tabs
   Loaded strictly on /guide/ and /developers/
   ============================================================================ */

import { escHtml, isReducedMotion, onLangChange, syncAllPills } from './core.js';
import { t } from './i18n.js';

function initDocsDrawer() {
  const sidebar = document.getElementById('docs-sidebar');
  if (!sidebar) return;

  const layout = sidebar.closest('.docs-layout') || sidebar.closest('.docs-shell') || sidebar.parentElement;
  const toggles = Array.from(document.querySelectorAll('[data-sidebar-toggle]'));
  const treeWrap = sidebar.querySelector('.sidebar-tree-wrap') || sidebar;
  let railPill = sidebar.querySelector('.rail-pill');
  const links = Array.from(sidebar.querySelectorAll('a[href^="#"]'));

  if (!railPill && links.length && treeWrap) {
    railPill = document.createElement('span');
    railPill.className = 'rail-pill';
    railPill.setAttribute('aria-hidden', 'true');
    treeWrap.insertBefore(railPill, treeWrap.firstChild);
  }

  let scrim = document.querySelector('.docs-scrim');
  if (!scrim) {
    scrim = document.createElement('div');
    scrim.className = 'docs-scrim';
    scrim.setAttribute('aria-hidden', 'true');
    document.body.appendChild(scrim);
  }

  const isMobileMQ = window.matchMedia ? window.matchMedia('(max-width: 820px)') : { matches: false };
  let lastTrigger = null;

  const isMobile = () => Boolean(isMobileMQ && isMobileMQ.matches);
  const syncToggleAria = (expanded) => {
    toggles.forEach((btn) => btn.setAttribute('aria-expanded', String(expanded)));
  };

  const positionRailPill = (instant) => {
    if (!railPill || !treeWrap) return;
    const activeLink = sidebar.querySelector('a.active') || links[0];
    if (!activeLink) {
      railPill.classList.add('is-hidden');
      return;
    }
    const wrapRect = treeWrap.getBoundingClientRect();
    const linkRect = activeLink.getBoundingClientRect();
    if (linkRect.height === 0) return;

    const y = linkRect.top - wrapRect.top + treeWrap.scrollTop;
    railPill.classList.remove('is-hidden');
    if (instant || isReducedMotion()) {
      railPill.classList.add('no-transition');
      railPill.style.height = `${Math.round(linkRect.height)}px`;
      railPill.style.transform = `translate3d(0, ${Math.round(y)}px, 0)`;
      void railPill.offsetHeight;
      railPill.classList.remove('no-transition');
    } else {
      railPill.style.height = `${Math.round(linkRect.height)}px`;
      railPill.style.transform = `translate3d(0, ${Math.round(y)}px, 0)`;
    }
  };

  const openMobileDrawer = (triggerEl) => {
    lastTrigger = triggerEl && typeof triggerEl.focus === 'function' ? triggerEl : null;
    sidebar.classList.add('is-open');
    scrim.classList.add('is-visible');
    syncToggleAria(true);
    positionRailPill(true);
  };

  const closeMobileDrawer = (restoreFocus) => {
    sidebar.classList.remove('is-open');
    scrim.classList.remove('is-visible');
    syncToggleAria(false);
    if (restoreFocus && lastTrigger && typeof lastTrigger.focus === 'function') lastTrigger.focus();
    lastTrigger = null;
  };

  const toggleSidebar = (triggerEl) => {
    if (isMobile()) {
      if (sidebar.classList.contains('is-open')) closeMobileDrawer(true);
      else openMobileDrawer(triggerEl);
    } else if (layout) {
      const collapsed = layout.classList.toggle('is-sidebar-collapsed');
      syncToggleAria(!collapsed);
      if (!collapsed) requestAnimationFrame(() => positionRailPill(true));
    }
  };

  toggles.forEach((btn) => btn.addEventListener('click', () => toggleSidebar(btn)));
  scrim.addEventListener('click', () => closeMobileDrawer(true));

  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && isMobile() && sidebar.classList.contains('is-open')) {
      closeMobileDrawer(true);
      return;
    }
    if (e.key === '[' && !e.metaKey && !e.ctrlKey && !e.altKey) {
      const tag = e.target && e.target.tagName ? e.target.tagName.toUpperCase() : '';
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || (e.target && e.target.isContentEditable)) return;
      e.preventDefault();
      toggleSidebar(toggles[0] || null);
    }
  });

  if (typeof isMobileMQ.addEventListener === 'function') {
    isMobileMQ.addEventListener('change', (e) => {
      if (e.matches) {
        closeMobileDrawer(false);
      } else {
        scrim.classList.remove('is-visible');
        sidebar.classList.remove('is-open');
        syncToggleAria(!(layout && layout.classList.contains('is-sidebar-collapsed')));
        requestAnimationFrame(() => positionRailPill(true));
      }
    });
  }

  const setActiveLink = (targetLink, instant) => {
    links.forEach((a) => {
      const isMatch = a === targetLink;
      a.classList.toggle('active', isMatch);
      if (isMatch) a.setAttribute('aria-current', 'location');
      else a.removeAttribute('aria-current');
    });
    positionRailPill(instant);
  };

  links.forEach((a) => {
    a.addEventListener('click', () => {
      setActiveLink(a, false);
      if (isMobile()) closeMobileDrawer(false);
    });
  });

  if (links.length && 'IntersectionObserver' in window) {
    const sectionToLink = new Map();
    links.forEach((a) => {
      const href = a.getAttribute('href');
      if (!href || href[0] !== '#') return;
      const sec = document.querySelector(href);
      if (sec) sectionToLink.set(sec, a);
    });

    const io = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            const active = sectionToLink.get(entry.target);
            if (active) setActiveLink(active, false);
          }
        });
      },
      { rootMargin: '-18% 0px -65% 0px' }
    );
    sectionToLink.forEach((_, sec) => io.observe(sec));
  }

  if (typeof ResizeObserver === 'function' && treeWrap) {
    let lastW = -1;
    const ro = new ResizeObserver((entries) => {
      const w = entries[0] && entries[0].contentRect ? Math.round(entries[0].contentRect.width) : 0;
      if (lastW !== -1 && Math.abs(w - lastW) < 2) return;
      lastW = w;
      positionRailPill(true);
    });
    ro.observe(treeWrap);
  }

  onLangChange(() => requestAnimationFrame(() => positionRailPill(true)));
  if (document.fonts && document.fonts.ready) {
    document.fonts.ready.then(() => positionRailPill(true));
  }

  syncToggleAria(!isMobile());
  requestAnimationFrame(() => positionRailPill(true));
}

function initDocsPalette() {
  const palette = document.getElementById('docs-palette');
  if (!palette) return;
  const input = palette.querySelector('[data-palette-input]');
  const listEl = palette.querySelector('[data-palette-list]');
  const closeBtn = palette.querySelector('[data-palette-close]');
  if (!input || !listEl) return;

  let activeIndex = 0;
  let lastTrigger = null;

  const collectItems = () => {
    const items = [];
    document.querySelectorAll('.docs-main section[id] h2, .docs-main section[id] h3').forEach((h) => {
      const sec = h.closest('section[id]');
      if (!sec) return;
      items.push({
        title: h.textContent.trim(),
        id: sec.id,
        kind: h.tagName === 'H2' ? `#${sec.id}` : 'sub'
      });
    });
    return items;
  };

  const renderPalette = (q) => {
    const query = (q || '').toLowerCase().trim();
    const items = collectItems()
      .filter((it) => !query || it.title.toLowerCase().includes(query) || it.id.includes(query))
      .slice(0, 14);

    if (!items.length) {
      listEl.innerHTML = `<div class="palette-empty">${escHtml(t('docs.paletteEmpty', 'No matching section'))}</div>`;
      return;
    }
    activeIndex = Math.min(activeIndex, items.length - 1);
    listEl.innerHTML = items
      .map(
        (it, idx) =>
          `<button type="button" class="palette-item${idx === activeIndex ? ' active' : ''}" data-jump-id="${escHtml(it.id)}">` +
          `<span>${escHtml(it.title)}</span><small>${escHtml(it.kind)}</small></button>`
      )
      .join('');

    listEl.querySelectorAll('[data-jump-id]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const target = document.getElementById(btn.getAttribute('data-jump-id'));
        lastTrigger = null;
        palette.close();
        if (target) target.scrollIntoView({ behavior: isReducedMotion() ? 'auto' : 'smooth' });
      });
    });
  };

  const openPalette = (triggerEl) => {
    lastTrigger =
      triggerEl && typeof triggerEl.focus === 'function'
        ? triggerEl
        : document.activeElement && typeof document.activeElement.focus === 'function'
          ? document.activeElement
          : null;
    activeIndex = 0;
    input.value = '';
    renderPalette('');
    if (typeof palette.showModal === 'function') palette.showModal();
    input.focus();
  };

  document.querySelectorAll('[data-palette-open]').forEach((btn) => {
    btn.addEventListener('click', () => openPalette(btn));
  });
  if (closeBtn) closeBtn.addEventListener('click', () => palette.close());
  palette.addEventListener('click', (e) => { if (e.target === palette) palette.close(); });
  palette.addEventListener('close', () => {
    const target = lastTrigger;
    lastTrigger = null;
    if (target && typeof target.focus === 'function') target.focus();
  });

  input.addEventListener('input', () => {
    activeIndex = 0;
    renderPalette(input.value);
  });

  input.addEventListener('keydown', (e) => {
    const btns = listEl.querySelectorAll('[data-jump-id]');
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

  document.addEventListener('keydown', (e) => {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      if (palette.open) palette.close();
      else openPalette(null);
    }
  });
}

function initInstallTabs() {
  const box = document.getElementById('install-switcher');
  if (!box) return;
  const tabs = Array.from(box.querySelectorAll('[data-install-tab]'));
  const panels = Array.from(box.querySelectorAll('[data-install-panel]'));
  if (!tabs.length) return;

  const select = (key) => {
    tabs.forEach((tab) => {
      const active = tab.getAttribute('data-install-tab') === key;
      tab.setAttribute('aria-selected', String(active));
      tab.setAttribute('tabindex', active ? '0' : '-1');
    });
    panels.forEach((p) => {
      p.hidden = p.getAttribute('data-install-panel') !== key;
    });
    syncAllPills(false);
  };

  tabs.forEach((tab) => {
    tab.addEventListener('click', () => select(tab.getAttribute('data-install-tab')));
  });

  select(tabs[0].getAttribute('data-install-tab') || 'apple');
}

export function initDocs() {
  initDocsDrawer();
  initDocsPalette();
  initInstallTabs();
}
