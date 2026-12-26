/* ============================================================================
   Musico Extension Starter Generator — Loaded strictly on /developers/
   ============================================================================ */

import { escHtml, onLangChange, showToast } from './core.js';
import { t } from './i18n.js';

function highlightJs(raw) {
  return escHtml(raw)
    .replace(/(\/\/[^\n]*)/g, '<span class="tok-cm">$1</span>')
    .replace(/\b(var|function|async|await|return|if|throw|new|true|false|null)\b/g, '<span class="tok-kw">$1</span>')
    .replace(/('(?:\\.|[^'\\])*')/g, '<span class="tok-str">$1</span>');
}

export function initStarterGenerator() {
  const box = document.getElementById('starter-generator');
  if (!box) return;

  const STORAGE_KEY = 'musico-gen-state-v1';
  const idInput = document.getElementById('gen-id');
  const nameInput = document.getElementById('gen-name');
  const badgeInput = document.getElementById('gen-badge');
  const hostsInput = document.getElementById('gen-hosts');
  const statusEl = document.getElementById('gen-status');
  const resetBtn = document.getElementById('gen-reset');
  const outCode = document.getElementById('gen-code');
  const outCmd = document.getElementById('gen-cmd');
  const dlBtn = document.getElementById('gen-download');
  const capInputs = box.querySelectorAll('input[name="gen-cap"]');

  if (!idInput || !nameInput || !badgeInput || !hostsInput || !outCode || !outCmd || !dlBtn) return;

  try {
    const saved = JSON.parse(sessionStorage.getItem(STORAGE_KEY) || 'null');
    if (saved) {
      if (saved.id) idInput.value = saved.id;
      if (saved.name) nameInput.value = saved.name;
      if (saved.badge) badgeInput.value = saved.badge;
      if (saved.hosts) hostsInput.value = saved.hosts;
      if (Array.isArray(saved.caps)) {
        capInputs.forEach((cb) => { cb.checked = saved.caps.includes(cb.value); });
      }
    }
  } catch {}

  const selectedCaps = () => Array.from(capInputs).filter((cb) => cb.checked).map((cb) => cb.value);

  const buildCode = () => {
    const warnings = [];
    const rawId = (idInput.value || '').trim();
    if (!/^[a-z0-9._-]{3,64}$/.test(rawId)) {
      warnings.push(t('gen.warn.id', 'Extension ID must match ^[a-z0-9._-]{3,64}$ (lowercase, dots, hyphens).'));
    }
    const id = rawId || 'com.example.musico.starter';
    const name = (nameInput.value || 'My Music Source').trim();
    const badge = (badgeInput.value || 'MusicExt').trim().slice(0, 16);

    let hosts = (hostsInput.value || '')
      .split(',')
      .map((s) => {
        const clean = s.trim().replace(/^https?:\/\//i, '').replace(/\/.*$/, '');
        if (s.trim() && clean !== s.trim()) {
          warnings.push(t('gen.warn.host', 'Stripped scheme/path from permissions.hosts entry; use bare domains only.'));
        }
        return clean;
      })
      .filter(Boolean);
    if (!hosts.length) hosts = ['api.music.example.com'];

    let caps = selectedCaps();
    if (!caps.length) {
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
      sessionStorage.setItem(
        STORAGE_KEY,
        JSON.stringify({
          id: idInput.value,
          name: nameInput.value,
          badge: badgeInput.value,
          hosts: hostsInput.value,
          caps: selectedCaps()
        })
      );
    } catch {}

    const has = (c) => caps.includes(c);
    const primaryHost = hosts[0].replace(/^\*\./, '');

    const lines = [
      `// ${t('gen.code.header', 'Musico Extension API v1 Starter ({name})').replace('{name}', name)}`,
      "'use strict';",
      '',
      'var manifest = {',
      '  apiVersion: 1,',
      `  id: ${JSON.stringify(id).replace(/"/g, "'")},`,
      `  name: ${JSON.stringify(name).replace(/"/g, "'")},`,
      "  version: '1.0.0',",
      `  badgeLabel: ${JSON.stringify(badge).replace(/"/g, "'")},`,
      `  capabilities: ${JSON.stringify(caps)},`,
      has('playlist') || has('tree')
        ? `  urlPatterns: ['^https?://(www\\\\.)?${primaryHost.replace(/\./g, '\\\\.')}/(playlist|folder)/[a-zA-Z0-9_-]+'],`
        : '  urlPatterns: [],'
    ];

    if (has('search')) lines.push("  searchKinds: ['track', 'playlist', 'album'],");
    if (has('web_login')) {
      lines.push(
        '  webLogin: {',
        `    loginUrl: 'https://${primaryHost}/login',`,
        `    cookieDomains: ['.${primaryHost}'],`,
        "    requiredCookies: ['SESSION_ID']",
        '  },'
      );
    }
    lines.push(
      '  permissions: {',
      `    hosts: ${JSON.stringify(hosts)}`,
      '  }',
      '};',
      '',
      `// ${t('gen.code.errHelper', 'Standard error helper with err.code for localized host UX')}`,
      'function extError(code, message) {',
      '  var err = new Error(message);',
      '  err.code = code;',
      '  return err;',
      '}'
    );

    const exportsList = ['manifest: manifest'];
    const authNeeded = has('cookie') || has('qr_login') || has('web_login');

    if (has('playlist') || has('tree')) {
      lines.push(
        '',
        `// ${t('gen.code.collectionHooks', 'URL matching & cloud collection fetcher')}`,
        'function canHandle(input) {',
        "  var raw = String((input && (input.extractedUrl || input.rawText)) || '');",
        "  var m = raw.match(/\\/(playlist|folder)\\/([a-zA-Z0-9_-]+)/i);",
        '  if (!m) return { matched: false };',
        "  return { matched: true, remoteId: m[2], kind: m[1] === 'folder' ? 'folder' : 'playlist' };",
        '}',
        '',
        'async function fetchCollection(ctx, req) {',
        '  var match = canHandle({ rawText: req.url, extractedUrl: req.url });',
        "  if (!match.matched) throw extError('INVALID_URL', 'Unsupported URL.');",
        "  var headers = { Accept: 'application/json' };"
      );
      if (authNeeded) lines.push('  if (req.cookie) headers.Cookie = req.cookie;');
      lines.push(
        `  var res = await ctx.http.request({ method: 'GET', url: 'https://${primaryHost}/v1/collections/' + encodeURIComponent(match.remoteId), headers: headers });`,
        "  if (res.status === 401 || res.status === 403) throw extError('AUTH_REQUIRED', 'Cookie required or expired.');",
        "  if (res.status >= 400) throw extError('NETWORK_ERROR', 'HTTP ' + String(res.status));",
        "  var data = JSON.parse(res.text || '{}');",
        '  return {',
        '    remoteId: match.remoteId,',
        '    title: String(data.title || match.remoteId),',
        '    tracks: (data.tracks || []).map(function (t, i) {',
        '      return {',
        '        remoteTrackId: String(t.id),',
        "        relativePath: String(i + 1).padStart(2, '0') + ' - ' + String(t.title || 'Untitled') + '.mp3',",
        "        title: String(t.title || 'Untitled'),",
        "        artist: t.artist || 'Unknown Artist',",
        '        durationSec: typeof t.durationSec === "number" ? t.durationSec : 0',
        '      };',
        '    }),'
      );
      if (has('tree')) {
        lines.push(
          '    subfolders: (data.folders || []).map(function (d) {',
          '      return { id: String(d.id), name: String(d.name), pathSegments: [String(d.name)] };',
          '    }),'
        );
      }
      lines.push('    nextCursor: data.nextCursor || null', '  };', '}');
      exportsList.push('canHandle: canHandle', 'fetchCollection: fetchCollection');
    }

    if (has('tree')) {
      lines.push(
        '',
        `// ${t('gen.code.treeHook', 'Nested subfolder tree fetcher')}`,
        'async function fetchFolder(ctx, req) {',
        "  var headers = { Accept: 'application/json' };"
      );
      if (authNeeded) lines.push('  if (req.cookie) headers.Cookie = req.cookie;');
      lines.push(
        `  var res = await ctx.http.request({ method: 'GET', url: 'https://${primaryHost}/v1/folders/' + encodeURIComponent(req.folderId), headers: headers });`,
        "  var data = JSON.parse(res.text || '{}');",
        "  var prefix = (req.pathSegments || []).join('/');",
        '  return {',
        '    folderId: req.folderId,',
        '    tracks: (data.files || []).map(function (f, i) {',
        "      return { remoteTrackId: String(f.id), relativePath: (prefix ? prefix + '/' : '') + String(f.name), title: String(f.title || f.name), trackNumber: i + 1 };",
        '    }),',
        '    subfolders: (data.folders || []).map(function (d) {',
        '      return { id: String(d.id), name: String(d.name), pathSegments: (req.pathSegments || []).concat([String(d.name)]) };',
        '    }),',
        '    nextCursor: data.nextCursor || null',
        '  };',
        '}'
      );
      exportsList.push('fetchFolder: fetchFolder');
    }

    if (has('stream')) {
      lines.push(
        '',
        `// ${t('gen.code.streamHook', 'Audio stream URL resolver')}`,
        'async function resolveStream(ctx, req) {',
        "  var headers = { Accept: 'application/json' };"
      );
      if (authNeeded) lines.push('  if (req.cookie) headers.Cookie = req.cookie;');
      lines.push(
        `  var res = await ctx.http.request({ method: 'GET', url: 'https://${primaryHost}/v1/tracks/' + encodeURIComponent(req.remoteTrackId) + '/stream', headers: headers });`,
        "  if (res.status >= 400) throw extError('NO_PLAYABLE_STREAM', 'Upstream HTTP ' + String(res.status));",
        "  var stream = JSON.parse(res.text || '{}');",
        "  return { url: String(stream.url), fileExtension: stream.ext || 'mp3', mimeType: stream.mime || 'audio/mpeg' };",
        '}'
      );
      exportsList.push('resolveStream: resolveStream');
    }

    if (has('search')) {
      lines.push(
        '',
        `// ${t('gen.code.searchHook', 'Opt-in cloud search hook')}`,
        'async function search(ctx, req) {',
        "  var headers = { Accept: 'application/json' };"
      );
      if (authNeeded) lines.push('  if (req.cookie) headers.Cookie = req.cookie;');
      lines.push(
        `  var url = 'https://${primaryHost}/v1/search?q=' + encodeURIComponent(req.query) + '&kind=' + encodeURIComponent(req.kind || 'all') + '&limit=' + encodeURIComponent(String(req.limit || 20));`,
        "  var res = await ctx.http.request({ method: 'GET', url: url, headers: headers });",
        "  var data = JSON.parse(res.text || '{}');",
        '  return {',
        '    items: (data.items || []).map(function (it) {',
        "      return { kind: 'track', remoteTrackId: String(it.id), title: String(it.title || 'Untitled'), artist: it.artist || 'Unknown Artist', durationSec: it.durationSec || 0 };",
        '    }),',
        '    nextCursor: data.nextCursor || null',
        '  };',
        '}'
      );
      exportsList.push('search: search');
    }

    if (has('lyrics')) {
      lines.push(
        '',
        `// ${t('gen.code.lyricsHook', 'On-demand cloud lyrics search hook')}`,
        'async function searchLyrics(ctx, req) {',
        "  var q = encodeURIComponent((req.title || '') + ' ' + (req.artist || ''));",
        `  var res = await ctx.http.request({ method: 'GET', url: 'https://${primaryHost}/v1/lyrics?q=' + q });`,
        "  var rows = JSON.parse(res.text || '[]');",
        '  return rows.map(function (row) {',
        '    return { externalId: row.id ? String(row.id) : null, title: row.title || req.title, artist: row.artist || req.artist, syncedLyrics: row.lrc || null, plainLyrics: row.plain || null };',
        '  });',
        '}'
      );
      exportsList.push('searchLyrics: searchLyrics');
    }

    if (has('qr_login')) {
      lines.push(
        '',
        `// ${t('gen.code.qrHooks', 'QR code login session start & polling hooks')}`,
        'async function startQrLogin(ctx) {',
        `  var res = await ctx.http.request({ method: 'POST', url: 'https://${primaryHost}/v1/auth/qr/start' });`,
        "  var d = JSON.parse(res.text || '{}');",
        '  return { sessionId: String(d.sessionId), qrContent: String(d.qrUrl), pollIntervalMs: 2000 };',
        '}',
        '',
        'async function pollQrLogin(ctx, req) {',
        `  var res = await ctx.http.request({ method: 'GET', url: 'https://${primaryHost}/v1/auth/qr/poll?id=' + encodeURIComponent(req.sessionId) });`,
        "  var d = JSON.parse(res.text || '{}');",
        '  return { status: d.status, cookie: d.cookie || null, accountName: d.accountName || null };',
        '}'
      );
      exportsList.push('startQrLogin: startQrLogin', 'pollQrLogin: pollQrLogin');
    }

    lines.push('', 'module.exports = {', `  ${exportsList.join(',\n  ')}`, '};');

    const slug = id.split('.').pop().replace(/[^a-z0-9_-]/gi, '') || 'custom-ext';
    const file = `${slug}.musico.js`;
    outCode.innerHTML = highlightJs(lines.join('\n'));

    let cmd = `node docs/extensions/tools/mock-runner.mjs ${file} `;
    if (has('search')) cmd += 'search "Yoasobi" --kind track --limit 10';
    else if (has('lyrics')) cmd += 'search-lyrics "Idol" --artist "YOASOBI"';
    else if (has('playlist') || has('tree')) cmd += `can-handle "https://${primaryHost}/playlist/demo_1"`;
    else cmd += 'resolve-stream "track_1"';
    outCmd.innerHTML = `<span class="tok-cm"># ${escHtml(t('gen.cli.header', 'Run locally with mock-runner.mjs (Node 18+)'))}</span>\n${escHtml(cmd)}`;
    dlBtn.dataset.filename = file;
  };

  if (resetBtn) {
    resetBtn.addEventListener('click', () => {
      idInput.value = 'com.example.musico.starter';
      nameInput.value = 'My Music Source';
      badgeInput.value = 'MusicExt';
      hostsInput.value = 'api.music.example.com, *.cdn.music.example.com';
      const defaults = ['playlist', 'stream', 'search', 'cookie'];
      capInputs.forEach((cb) => { cb.checked = defaults.includes(cb.value); });
      try { sessionStorage.removeItem(STORAGE_KEY); } catch {}
      buildCode();
    });
  }

  [idInput, nameInput, badgeInput, hostsInput].forEach((inp) => inp.addEventListener('input', buildCode));
  capInputs.forEach((cb) => cb.addEventListener('change', buildCode));

  dlBtn.addEventListener('click', () => {
    const blob = new Blob([outCode.textContent], { type: 'application/javascript;charset=utf-8' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    const fname = dlBtn.dataset.filename || 'extension.musico.js';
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
