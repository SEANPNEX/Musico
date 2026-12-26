import {
  BASE,
  finishBoot,
  initChrome,
  initPageTransitions,
  initSlidingPills
} from './core.js';
import { applyTheme, initTheme } from './theme.js';
import { getLang, initI18n, setLanguage, t } from './i18n.js';

const links = {
  'err-brand': BASE,
  'err-nav-home': BASE,
  'err-nav-guide': `${BASE}guide/`,
  'err-nav-dev': `${BASE}developers/`,
  'err-mob-home': BASE,
  'err-mob-guide': `${BASE}guide/`,
  'err-mob-dev': `${BASE}developers/`,
  'err-home': BASE,
  'err-guide': `${BASE}guide/`,
  'err-dev': `${BASE}developers/`
};

Object.entries(links).forEach(([id, href]) => {
  const el = document.getElementById(id);
  if (el) el.href = href;
});

initTheme(t);
initChrome();
initSlidingPills();
initI18n();
initPageTransitions({ applyTheme, getLang, setLanguage });
finishBoot();
