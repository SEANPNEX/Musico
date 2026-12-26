import {
  finishBoot,
  initChrome,
  initCopyButtons,
  initPageTransitions,
  initSlidingPills
} from './core.js';
import { applyTheme, initTheme } from './theme.js';
import { getLang, initI18n, setLanguage, t } from './i18n.js';
import { initDocs } from './docs.js';
import { initStarterGenerator } from './generator.js';

initTheme(t);
initChrome();
initCopyButtons(t);
initSlidingPills();
initI18n();
initDocs();
initStarterGenerator();
initPageTransitions({ applyTheme, getLang, setLanguage });
finishBoot();
