/* ============================================================================
   Musico Studio Engines — Pure Studio Editorial Interactive Runtime
   - Pattern 07: Living Particle Feature Cards (Canvas2D soft-body physics)
   - Pattern 12: Spatial Micro-Surfaces (3D Fanned Deck + Viewport-Portal Phone)
   - Pattern 10: Architectural Side Navigation Drawer + GPU-Gliding Rail Pill
   Strict 0fps idle sleep, DPR <= 2, pointer gating, and reduced-motion parity.
   ============================================================================ */
(function () {
  'use strict';

  var reducedMotionMQ = window.matchMedia
    ? window.matchMedia('(prefers-reduced-motion: reduce)')
    : { matches: false };
  var finePointerMQ = window.matchMedia
    ? window.matchMedia('(hover: hover) and (pointer: fine)')
    : { matches: false };

  function isReducedMotion() {
    return Boolean(reducedMotionMQ && reducedMotionMQ.matches);
  }

  function isFinePointer() {
    return Boolean(finePointerMQ && finePointerMQ.matches);
  }

  function getTheme() {
    return document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
  }

  function t(key, fallback) {
    if (window.MusicoApp && typeof window.MusicoApp.t === 'function') {
      return window.MusicoApp.t(key, fallback);
    }
    return fallback !== undefined ? fallback : key;
  }

  function onThemeChange(fn) {
    if (window.MusicoApp && typeof window.MusicoApp.onThemeChange === 'function') {
      window.MusicoApp.onThemeChange(fn);
      return;
    }
    if (typeof MutationObserver === 'function') {
      var last = getTheme();
      var mo = new MutationObserver(function () {
        var next = getTheme();
        if (next !== last) {
          last = next;
          fn(next);
        }
      });
      mo.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
    }
  }

  function onLangChange(fn) {
    if (window.MusicoApp && typeof window.MusicoApp.onLangChange === 'function') {
      window.MusicoApp.onLangChange(fn);
    }
  }

  function clamp(v, lo, hi) {
    return Math.max(lo, Math.min(hi, v));
  }

  function mod(n, m) {
    return ((n % m) + m) % m;
  }

  function wrapSigned(diff, n) {
    var half = n / 2;
    var r = ((diff + half) % n + n) % n - half;
    return r;
  }

  function pad2(n) {
    return n < 10 ? '0' + n : String(n);
  }

  function mulberry32(seed) {
    var a = seed >>> 0;
    return function () {
      a |= 0;
      a = (a + 0x6d2b79f5) | 0;
      var k = Math.imul(a ^ (a >>> 15), 1 | a);
      k = (k + Math.imul(k ^ (k >>> 7), 61 | k)) ^ k;
      return ((k ^ (k >>> 14)) >>> 0) / 4294967296;
    };
  }

  /* ==========================================================================
     2. PATTERN 07 — LIVING PARTICLE FEATURE CARDS
     ========================================================================== */
  function initParticleCards() {
    var grid = document.querySelector('.particle-grid');
    if (!grid) return;
    var cardEls = Array.prototype.slice.call(grid.querySelectorAll('.pcard'));
    if (!cardEls.length) return;

    var CURATED_RADII = [
      9.2, 8.0, 7.4, 6.7, 6.2, 5.7, 5.3, 5.0,
      4.6, 4.4, 4.1, 3.9, 3.7, 3.5, 3.3, 3.2,
      3.0, 2.9, 2.8, 2.7, 2.65, 2.6, 2.55, 2.5
    ];

    function buildGlyphRestPoints(emblem) {
      var padX = 28;
      var padY = 28;
      var pts = [];
      var r, c;

      if (emblem === 'folders' || emblem === 'cluster') {
        // 5x5 chamfered diamond / structured folder dot-matrix (21 particles)
        var pitch = 6.5;
        for (r = 0; r < 5; r++) {
          for (c = 0; c < 5; c++) {
            if ((r === 0 || r === 4) && (c === 0 || c === 4)) continue;
            var manhattan = Math.abs(r - 2) + Math.abs(c - 2);
            pts.push({
              x: padX + c * pitch,
              y: padY + r * pitch,
              r: manhattan <= 1 ? 2.45 : manhattan === 2 ? 2.2 : 1.95
            });
          }
        }
      } else if (emblem === 'queues' || emblem === 'cascade') {
        // 3 stepped diagonal queue blocks (24 particles)
        var pitchX = 6.1;
        var pitchY = 5.6;
        var tierGap = 2.6;
        for (var tier = 0; tier < 3; tier++) {
          for (var row = 0; row < 2; row++) {
            for (var col = 0; col < 4; col++) {
              pts.push({
                x: padX + (col + tier) * pitchX,
                y: padY + tier * (pitchY * 2 + tierGap) + row * pitchY,
                r: row === 0 && (col === 0 || col === 3) ? 2.05 : 2.15
              });
            }
          }
        }
      } else {
        // Symmetric 4-arm modular cross for multi-device harmony (20 particles)
        var cPitch = 6.2;
        for (r = 0; r < 6; r++) {
          for (c = 0; c < 6; c++) {
            var inV = c === 2 || c === 3;
            var inH = r === 2 || r === 3;
            if (!inV && !inH) continue;
            pts.push({
              x: padX + c * cPitch,
              y: padY + r * cPitch,
              r: inV && inH ? 2.45 : 2.05
            });
          }
        }
      }
      return pts;
    }

    function buildParticles(emblem, seed, restAlpha) {
      var rand = mulberry32(seed);
      var restPts = buildGlyphRestPoints(emblem);
      var count = restPts.length;
      var goldenAngle = 2.399963229728653;
      var order = [];
      var i;
      for (i = 0; i < count; i++) order.push(i);
      for (i = count - 1; i > 0; i--) {
        var j = Math.floor(rand() * (i + 1));
        var tmp = order[i];
        order[i] = order[j];
        order[j] = tmp;
      }

      var list = [];
      for (i = 0; i < count; i++) {
        var slot = order[i];
        var ratio = (slot + 0.5) / count;
        var radialNorm = Math.sqrt(ratio);
        var angle = slot * goldenAngle + (rand() - 0.5) * 0.34;
        var activeR = CURATED_RADII[slot % CURATED_RADII.length];
        var isRing = slot % 5 === 1 || slot % 5 === 3;
        var activeAlpha = isRing
          ? 0.70 + rand() * 0.24
          : slot < 5
            ? 0.92 + rand() * 0.08
            : 0.74 + rand() * 0.24;

        list.push({
          restX: restPts[i].x,
          restY: restPts[i].y,
          restR: restPts[i].r,
          normX: Math.cos(angle) * radialNorm * (0.94 + rand() * 0.16),
          normY: Math.sin(angle) * radialNorm * (0.86 + rand() * 0.16),
          activeR: activeR,
          isRing: isRing,
          activeAlpha: activeAlpha,
          x: restPts[i].x,
          y: restPts[i].y,
          vx: 0,
          vy: 0,
          r: restPts[i].r,
          alpha: restAlpha,
          ringMix: 0,
          stiffness: 118 + rand() * 48,
          driftAmp: 2.6 + rand() * 3.4,
          phaseA: rand() * Math.PI * 2,
          phaseB: rand() * Math.PI * 2,
          phaseC: rand() * Math.PI * 2,
          swirlDir: rand() > 0.5 ? 1 : -1
        });
      }
      return list;
    }

    var state = {
      damping: 0.85,
      cursorRadius: 85,
      hoveredIndex: -1,
      focusedIndex: -1,
      pinnedIndex: -1,
      visible: true,
      rafId: null,
      lastFrameMs: 0,
      simTime: 0
    };

    var cards = cardEls.map(function (el, index) {
      var canvas = el.querySelector('canvas.pcard-canvas') || el.querySelector('canvas');
      if (!canvas) {
        canvas = document.createElement('canvas');
        canvas.className = 'pcard-canvas';
        canvas.setAttribute('aria-hidden', 'true');
        el.insertBefore(canvas, el.firstChild);
      }
      if (!el.hasAttribute('tabindex')) el.setAttribute('tabindex', '0');
      if (!el.hasAttribute('role')) el.setAttribute('role', 'button');
      if (!el.hasAttribute('aria-pressed')) el.setAttribute('aria-pressed', 'false');

      var emblem = el.getAttribute('data-emblem') || (index === 0 ? 'folders' : index === 1 ? 'queues' : 'devices');
      var isPorcelain = el.classList.contains('pcard--porcelain');
      var theme = isPorcelain
        ? { colorRgb: [229, 80, 18], restAlpha: 0.92, dimAlpha: 0.28 }
        : { colorRgb: [255, 255, 255], restAlpha: 0.94, dimAlpha: 0.28 };

      return {
        index: index,
        el: el,
        canvas: canvas,
        ctx: canvas.getContext('2d'),
        emblem: emblem,
        theme: theme,
        particles: buildParticles(emblem, 104729 + index * 7919, theme.restAlpha),
        width: 300,
        height: 368,
        dpr: 1,
        mode: 'rest',
        pointer: { active: false, x: 0, y: 0, vx: 0, vy: 0 }
      };
    });

    function activeCardIndex() {
      if (state.hoveredIndex !== -1) return state.hoveredIndex;
      if (state.pinnedIndex !== -1) return state.pinnedIndex;
      if (state.focusedIndex !== -1) return state.focusedIndex;
      return -1;
    }

    function syncCardCanvas(card) {
      var rect = card.el.getBoundingClientRect();
      var w = Math.max(1, Math.round(rect.width));
      var h = Math.max(1, Math.round(rect.height));
      var dpr = Math.min(2, window.devicePixelRatio || 1);
      if (
        card.width === w &&
        card.height === h &&
        card.dpr === dpr &&
        card.canvas.width === Math.round(w * dpr) &&
        card.canvas.height === Math.round(h * dpr)
      ) {
        return false;
      }
      card.width = w;
      card.height = h;
      card.dpr = dpr;
      card.canvas.width = Math.round(w * dpr);
      card.canvas.height = Math.round(h * dpr);
      return true;
    }

    function activeClusterAnchor(card) {
      return {
        cx: card.width * 0.5,
        cy: card.height * 0.36,
        rx: Math.min(card.width * 0.30, 94),
        ry: Math.min(card.height * 0.21, 78)
      };
    }

    function triggerRadialRipple(card) {
      if (isReducedMotion()) return;
      var anchor = activeClusterAnchor(card);
      for (var i = 0; i < card.particles.length; i++) {
        var p = card.particles[i];
        var dx = p.x - anchor.cx;
        var dy = p.y - anchor.cy;
        var dist = Math.hypot(dx, dy) || 1;
        var nx = dx / dist;
        var ny = dy / dist;
        var boost = 140 + p.activeR * 12;
        p.vx += nx * boost + -ny * 35 * p.swirlDir;
        p.vy += ny * boost + nx * 35 * p.swirlDir;
      }
    }

    function snapCardToStaticState(card) {
      var anchor = activeClusterAnchor(card);
      var isActive = card.mode === 'active';
      var isDimmed = card.mode === 'dimmed';
      for (var i = 0; i < card.particles.length; i++) {
        var p = card.particles[i];
        if (isActive) {
          p.x = anchor.cx + p.normX * anchor.rx;
          p.y = anchor.cy + p.normY * anchor.ry;
          p.r = p.activeR;
          p.alpha = p.activeAlpha;
          p.ringMix = p.isRing ? 1 : 0;
        } else {
          p.x = p.restX;
          p.y = p.restY;
          p.r = p.restR;
          p.alpha = isDimmed ? card.theme.dimAlpha : card.theme.restAlpha;
          p.ringMix = 0;
        }
        p.vx = 0;
        p.vy = 0;
      }
    }

    function drawCard(card) {
      var ctx = card.ctx;
      if (!ctx) return;
      var rgb = card.theme.colorRgb;
      ctx.setTransform(card.dpr, 0, 0, card.dpr, 0, 0);
      ctx.clearRect(0, 0, card.width, card.height);

      for (var i = 0; i < card.particles.length; i++) {
        var p = card.particles[i];
        if (p.alpha <= 0.004) continue;

        if (p.ringMix > 0.02) {
          var fillAlpha = p.alpha * (1 - p.ringMix);
          if (fillAlpha > 0.008) {
            ctx.beginPath();
            ctx.arc(p.x, p.y, p.r, 0, Math.PI * 2);
            ctx.fillStyle = 'rgba(' + rgb[0] + ',' + rgb[1] + ',' + rgb[2] + ',' + fillAlpha.toFixed(3) + ')';
            ctx.fill();
          }
          var strokeAlpha = p.alpha * p.ringMix;
          if (strokeAlpha > 0.008) {
            ctx.beginPath();
            ctx.arc(p.x, p.y, Math.max(1.2, p.r - 0.625), 0, Math.PI * 2);
            ctx.lineWidth = 1.25;
            ctx.strokeStyle = 'rgba(' + rgb[0] + ',' + rgb[1] + ',' + rgb[2] + ',' + strokeAlpha.toFixed(3) + ')';
            ctx.stroke();
          }
        } else {
          ctx.beginPath();
          ctx.arc(p.x, p.y, p.r, 0, Math.PI * 2);
          ctx.fillStyle = 'rgba(' + rgb[0] + ',' + rgb[1] + ',' + rgb[2] + ',' + p.alpha.toFixed(3) + ')';
          ctx.fill();
        }
      }
    }

    function stepCardPhysics(card, dt, simTime) {
      var isActive = card.mode === 'active';
      var isDimmed = card.mode === 'dimmed';
      var anchor = activeClusterAnchor(card);
      var particles = card.particles;
      var count = particles.length;
      var zeta = state.damping;
      var cRadius = state.cursorRadius;

      var substeps = dt > 0.018 ? 2 : 1;
      var subDt = dt / substeps;
      var lerpAlphaRate = 1 - Math.exp(-10.5 * dt);
      var lerpRadiusRate = 1 - Math.exp(-11.0 * dt);
      var lerpRingRate = 1 - Math.exp(-9.5 * dt);
      var i, j, p;

      for (var step = 0; step < substeps; step++) {
        for (i = 0; i < count; i++) {
          p = particles[i];
          var tx = p.restX;
          var ty = p.restY;
          if (isActive) {
            var driftX = (Math.sin(simTime * 0.61 + p.phaseA) * 0.56 + Math.cos(simTime * 1.13 + p.phaseB) * 0.44) * p.driftAmp;
            var driftY = (Math.cos(simTime * 0.83 + p.phaseB) * 0.56 + Math.sin(simTime * 0.61 + p.phaseC) * 0.44) * p.driftAmp;
            tx = anchor.cx + p.normX * anchor.rx + driftX;
            ty = anchor.cy + p.normY * anchor.ry + driftY;
          }

          var k = isActive ? p.stiffness : p.stiffness * 1.08;
          var c = 2 * zeta * Math.sqrt(k);
          var ax = (tx - p.x) * k - p.vx * c;
          var ay = (ty - p.y) * k - p.vy * c;

          if (isActive && card.pointer.active) {
            var dx = p.x - card.pointer.x;
            var dy = p.y - card.pointer.y;
            var dist = Math.hypot(dx, dy);
            if (dist < cRadius && dist > 0.001) {
              var norm = 1 - dist / cRadius;
              var falloff = norm * norm;
              var nx = dx / dist;
              var ny = dy / dist;
              ax += (nx * 1650 + -ny * (340 * p.swirlDir)) * falloff + card.pointer.vx * 0.32 * falloff;
              ay += (ny * 1650 + nx * (340 * p.swirlDir)) * falloff + card.pointer.vy * 0.32 * falloff;
            }
          }

          p.vx += ax * subDt;
          p.vy += ay * subDt;
          p.x += p.vx * subDt;
          p.y += p.vy * subDt;
        }

        if (isActive) {
          for (i = 0; i < count; i++) {
            var a = particles[i];
            for (j = i + 1; j < count; j++) {
              var b = particles[j];
              var pdx = b.x - a.x;
              var pdy = b.y - a.y;
              var minDist = a.r + b.r + 4.5;
              var distSq = pdx * pdx + pdy * pdy;
              if (distSq < minDist * minDist) {
                var pdist = Math.sqrt(distSq) || 0.001;
                var overlap = (minDist - pdist) * 0.42;
                var pnx = pdx / pdist;
                var pny = pdy / pdist;
                a.x -= pnx * overlap;
                a.y -= pny * overlap;
                b.x += pnx * overlap;
                b.y += pny * overlap;
              }
            }
          }

          var minX = 18;
          var maxX = card.width - 18;
          var minY = 18;
          var maxY = card.height * 0.62;
          for (i = 0; i < count; i++) {
            p = particles[i];
            if (p.x - p.r < minX) { p.x = minX + p.r; if (p.vx < 0) p.vx *= -0.35; }
            else if (p.x + p.r > maxX) { p.x = maxX - p.r; if (p.vx > 0) p.vx *= -0.35; }
            if (p.y - p.r < minY) { p.y = minY + p.r; if (p.vy < 0) p.vy *= -0.35; }
            else if (p.y + p.r > maxY) { p.y = maxY - p.r; if (p.vy > 0) p.vy *= -0.35; }
          }
        }
      }

      card.pointer.vx *= Math.exp(-14 * dt);
      card.pointer.vy *= Math.exp(-14 * dt);

      var maxPosErr = 0;
      var maxVel = 0;
      var maxAlphaErr = 0;
      var maxRadiusErr = 0;

      for (i = 0; i < count; i++) {
        p = particles[i];
        var targetR = isActive ? p.activeR : p.restR;
        var targetAlpha = isActive ? p.activeAlpha : isDimmed ? card.theme.dimAlpha : card.theme.restAlpha;
        var targetRing = isActive && p.isRing ? 1 : 0;

        p.r += (targetR - p.r) * lerpRadiusRate;
        p.alpha += (targetAlpha - p.alpha) * lerpAlphaRate;
        p.ringMix += (targetRing - p.ringMix) * lerpRingRate;

        if (!isActive) {
          var posErr = Math.hypot(p.x - p.restX, p.y - p.restY);
          var vel = Math.hypot(p.vx, p.vy);
          var alphaErr = Math.abs(p.alpha - targetAlpha);
          var radiusErr = Math.abs(p.r - targetR);
          if (posErr > maxPosErr) maxPosErr = posErr;
          if (vel > maxVel) maxVel = vel;
          if (alphaErr > maxAlphaErr) maxAlphaErr = alphaErr;
          if (radiusErr > maxRadiusErr) maxRadiusErr = radiusErr;
        }
      }

      return !isActive && maxPosErr < 0.08 && maxVel < 0.05 && maxAlphaErr < 0.01 && maxRadiusErr < 0.05;
    }

    function stopLoop() {
      if (state.rafId !== null) {
        cancelAnimationFrame(state.rafId);
        state.rafId = null;
      }
    }

    function wakeLoop() {
      if (isReducedMotion() || document.hidden || !state.visible) return;
      if (state.rafId !== null) return;
      state.lastFrameMs = performance.now();
      state.rafId = requestAnimationFrame(tick);
    }

    function tick(now) {
      if (document.hidden || !state.visible || isReducedMotion()) {
        state.rafId = null;
        return;
      }
      var dt = Math.min(0.032, Math.max(0.001, (now - state.lastFrameMs) / 1000));
      state.lastFrameMs = now;
      state.simTime += dt;

      var allSettled = activeCardIndex() === -1;
      for (var i = 0; i < cards.length; i++) {
        if (!stepCardPhysics(cards[i], dt, state.simTime)) allSettled = false;
        drawCard(cards[i]);
      }

      if (allSettled) {
        for (var j = 0; j < cards.length; j++) {
          snapCardToStaticState(cards[j]);
          drawCard(cards[j]);
        }
        state.rafId = null; // Strict 0fps idle sleep
        return;
      }
      state.rafId = requestAnimationFrame(tick);
    }

    function syncModesAndWake(impulseIndex) {
      var activeIdx = activeCardIndex();
      var changed = false;

      for (var i = 0; i < cards.length; i++) {
        var card = cards[i];
        var nextMode = activeIdx === -1 ? 'rest' : card.index === activeIdx ? 'active' : 'dimmed';
        if (card.mode !== nextMode) {
          card.mode = nextMode;
          changed = true;
        }
        card.el.classList.toggle('is-active', nextMode === 'active');
        card.el.classList.toggle('is-dimmed', nextMode === 'dimmed');
        card.el.setAttribute('aria-pressed', state.pinnedIndex === card.index ? 'true' : 'false');
      }

      if (isReducedMotion()) {
        stopLoop();
        cards.forEach(function (card) {
          if (changed) card.canvas.style.opacity = '0.25';
          snapCardToStaticState(card);
          drawCard(card);
          if (changed) {
            requestAnimationFrame(function () { card.canvas.style.opacity = '1'; });
          }
        });
        return;
      }

      if (typeof impulseIndex === 'number' && impulseIndex >= 0 && cards[impulseIndex]) {
        triggerRadialRipple(cards[impulseIndex]);
      }
      if (changed || activeIdx !== -1) wakeLoop();
    }

    cards.forEach(function (card) {
      var el = card.el;

      el.addEventListener('pointerenter', function (e) {
        if (e.pointerType === 'touch' || !isFinePointer()) return;
        var rect = el.getBoundingClientRect();
        card.pointer.active = true;
        card.pointer.x = e.clientX - rect.left;
        card.pointer.y = e.clientY - rect.top;
        card.pointer.vx = 0;
        card.pointer.vy = 0;
        state.hoveredIndex = card.index;
        syncModesAndWake(-1);
      });

      el.addEventListener('pointermove', function (e) {
        if (e.pointerType === 'touch' || !isFinePointer()) return;
        var rect = el.getBoundingClientRect();
        var nx = e.clientX - rect.left;
        var ny = e.clientY - rect.top;
        card.pointer.vx = clamp((nx - card.pointer.x) * 40, -1400, 1400);
        card.pointer.vy = clamp((ny - card.pointer.y) * 40, -1400, 1400);
        card.pointer.x = nx;
        card.pointer.y = ny;
        card.pointer.active = true;
        if (state.hoveredIndex !== card.index) {
          state.hoveredIndex = card.index;
          syncModesAndWake(-1);
        }
      });

      el.addEventListener('pointerleave', function (e) {
        if (e.pointerType === 'touch') return;
        card.pointer.active = false;
        card.pointer.vx = 0;
        card.pointer.vy = 0;
        if (state.hoveredIndex === card.index) {
          state.hoveredIndex = -1;
          syncModesAndWake(-1);
        }
      });

      el.addEventListener('click', function () {
        if (state.pinnedIndex === card.index) {
          state.pinnedIndex = -1;
          syncModesAndWake(-1);
        } else {
          state.pinnedIndex = card.index;
          syncModesAndWake(card.index);
        }
      });

      el.addEventListener('focus', function () {
        state.focusedIndex = card.index;
        syncModesAndWake(-1);
      });

      el.addEventListener('blur', function () {
        if (state.focusedIndex === card.index) {
          state.focusedIndex = -1;
          syncModesAndWake(-1);
        }
      });

      el.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' || e.key === ' ') {
          e.preventDefault();
          if (state.pinnedIndex === card.index) {
            state.pinnedIndex = -1;
            syncModesAndWake(-1);
          } else {
            state.pinnedIndex = card.index;
            syncModesAndWake(card.index);
          }
        }
      });
    });

    document.addEventListener('keydown', function (e) {
      if (e.key === 'Escape' && (state.pinnedIndex !== -1 || state.focusedIndex !== -1 || state.hoveredIndex !== -1)) {
        state.pinnedIndex = -1;
        state.focusedIndex = -1;
        state.hoveredIndex = -1;
        cards.forEach(function (c) { c.pointer.active = false; });
        syncModesAndWake(-1);
      }
    });

    if (typeof ResizeObserver === 'function') {
      var ro = new ResizeObserver(function () {
        cards.forEach(function (c) {
          if (syncCardCanvas(c)) {
            if (state.rafId === null) snapCardToStaticState(c);
            drawCard(c);
          }
        });
      });
      cards.forEach(function (c) { ro.observe(c.el); });
    }

    if (typeof IntersectionObserver === 'function') {
      var io = new IntersectionObserver(function (entries) {
        state.visible = Boolean(entries[0] && entries[0].isIntersecting);
        if (!state.visible) stopLoop();
        else if (activeCardIndex() !== -1) wakeLoop();
      }, { threshold: 0.05 });
      io.observe(grid);
    }

    document.addEventListener('visibilitychange', function () {
      if (document.hidden) stopLoop();
      else if (activeCardIndex() !== -1 && state.visible) wakeLoop();
    });

    // Initial crisp static paint (0 fps)
    cards.forEach(function (c) {
      syncCardCanvas(c);
      snapCardToStaticState(c);
      drawCard(c);
    });
  }

  /* ==========================================================================
     3. PATTERN 12 — SPATIAL MICRO-SURFACES & NATIVE STUDIO LIGHTBOX
     ========================================================================== */
  function readItemMeta(el) {
    var img = el.tagName === 'IMG' ? el : el.querySelector('img');
    var src = el.getAttribute('data-lightbox-src') || (img ? img.getAttribute('src') : '') || '';
    var titleKey = el.getAttribute('data-title-key') || el.getAttribute('data-lightbox-title-key') || '';
    var descKey = el.getAttribute('data-desc-key') || el.getAttribute('data-lightbox-caption-key') || '';
    var titleFallback = el.getAttribute('data-title') || (img ? img.getAttribute('alt') : '') || 'Musico';
    var descFallback = el.getAttribute('data-desc') || el.getAttribute('data-caption') || '';
    return {
      src: src,
      titleKey: titleKey,
      descKey: descKey,
      titleFallback: titleFallback,
      descFallback: descFallback
    };
  }

  function createLightboxController() {
    var dialog = document.getElementById('screen-lightbox');
    if (!dialog) {
      return { registerItems: function () {}, openBySrc: function () {} };
    }

    var imgEl = dialog.querySelector('[data-lightbox-img]') || dialog.querySelector('img');
    var titleEl = dialog.querySelector('[data-lightbox-title]');
    var descEl = dialog.querySelector('[data-lightbox-desc]') || dialog.querySelector('[data-lightbox-caption]');
    var counterEl = dialog.querySelector('[data-lightbox-counter]');
    var prevBtn = dialog.querySelector('[data-lightbox-prev]');
    var nextBtn = dialog.querySelector('[data-lightbox-next]');
    var closeBtn = dialog.querySelector('[data-lightbox-close]');

    var items = [];
    var currentIdx = 0;
    var lastTrigger = null;

    function registerItems(list) {
      list.forEach(function (item) {
        if (!item || !item.src) return;
        var exists = items.some(function (x) { return x.src === item.src; });
        if (!exists) items.push(item);
      });
    }

    function renderCurrent() {
      var item = items[currentIdx];
      if (!item) return;
      var titleText = item.titleKey ? t(item.titleKey, item.titleFallback) : item.titleFallback;
      var descText = item.descKey ? t(item.descKey, item.descFallback) : item.descFallback;
      if (imgEl) {
        imgEl.src = item.src;
        imgEl.alt = titleText;
      }
      if (titleEl) titleEl.textContent = titleText;
      if (descEl) descEl.textContent = descText;
      if (counterEl) counterEl.textContent = pad2(currentIdx + 1) + ' / ' + pad2(items.length);
      var single = items.length <= 1;
      if (prevBtn) prevBtn.hidden = single;
      if (nextBtn) nextBtn.hidden = single;
    }

    function openBySrc(src, fallbackMeta, triggerEl) {
      if (!src) return;
      var idx = -1;
      for (var i = 0; i < items.length; i++) {
        if (items[i].src === src) { idx = i; break; }
      }
      if (idx === -1) {
        items.push(fallbackMeta || { src: src, titleKey: '', descKey: '', titleFallback: 'Musico', descFallback: '' });
        idx = items.length - 1;
      }
      currentIdx = idx;
      lastTrigger = (triggerEl && typeof triggerEl.focus === 'function')
        ? triggerEl
        : (document.activeElement && typeof document.activeElement.focus === 'function' ? document.activeElement : null);
      renderCurrent();
      if (!dialog.open && typeof dialog.showModal === 'function') {
        dialog.showModal();
      }
      if (closeBtn && typeof closeBtn.focus === 'function') {
        closeBtn.focus();
      }
    }

    function step(delta) {
      if (items.length <= 1) return;
      currentIdx = mod(currentIdx + delta, items.length);
      renderCurrent();
    }

    if (prevBtn) prevBtn.addEventListener('click', function () { step(-1); });
    if (nextBtn) nextBtn.addEventListener('click', function () { step(1); });
    if (closeBtn) closeBtn.addEventListener('click', function () { dialog.close(); });

    dialog.addEventListener('click', function (e) {
      if (e.target === dialog) dialog.close();
    });

    dialog.addEventListener('keydown', function (e) {
      if (!dialog.open) return;
      if (e.key === 'ArrowLeft') { e.preventDefault(); step(-1); }
      else if (e.key === 'ArrowRight') { e.preventDefault(); step(1); }
    });

    dialog.addEventListener('close', function () {
      var target = lastTrigger;
      lastTrigger = null;
      if (target && typeof target.focus === 'function') {
        target.focus();
      }
    });

    // Wire standalone [data-lightbox-src] triggers (e.g., Hero screenshot)
    document.querySelectorAll('[data-lightbox-src]').forEach(function (btn) {
      var meta = readItemMeta(btn);
      registerItems([meta]);
      btn.addEventListener('click', function () {
        openBySrc(meta.src, meta, btn);
      });
    });

    onLangChange(function () {
      if (dialog.open) renderCurrent();
    });

    return {
      registerItems: registerItems,
      openBySrc: openBySrc
    };
  }

  function wireRovingTabs(tabs, onSelect) {
    tabs.forEach(function (tab, idx) {
      tab.addEventListener('click', function () { onSelect(idx); });
      tab.addEventListener('keydown', function (e) {
        var next = -1;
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

  function initDesktopDeck(lightbox) {
    var root = document.getElementById('desktop-deck');
    if (!root) return;
    var stage = root.querySelector('.deck-stage') || root;
    var cards = Array.prototype.slice.call(root.querySelectorAll('[data-deck-card]'));
    if (!cards.length) return;

    var prevBtn = root.querySelector('[data-deck-prev]');
    var nextBtn = root.querySelector('[data-deck-next]');
    var tabs = Array.prototype.slice.call(root.querySelectorAll('[data-deck-tab]'));
    var titleEl = root.querySelector('[data-deck-title]');
    var descEl = root.querySelector('[data-deck-desc]');
    var zoomBtn = root.querySelector('[data-deck-zoom]');
    var counterEl = root.querySelector('[data-deck-counter]');

    var N = cards.length;
    var metas = cards.map(readItemMeta);
    lightbox.registerItems(metas);

    var deckPos = 0;
    var targetPos = 0;
    var velocity = 0;
    var rafId = null;
    var lastTime = 0;

    var isDragging = false;
    var didDrag = false;
    var dragStartX = 0;
    var dragStartPos = 0;
    var lastDragX = 0;
    var lastDragTime = 0;
    var dragVelocity = 0;

    function getFanSpacing() {
      var w = stage.clientWidth || 640;
      if (window.innerWidth <= 820) return Math.min(82, w * 0.22);
      return Math.min(148, Math.max(96, w * 0.165));
    }

    function updateCaptionAndTabs(activeIdx) {
      var meta = metas[activeIdx] || metas[0];
      if (titleEl) titleEl.textContent = meta.titleKey ? t(meta.titleKey, meta.titleFallback) : meta.titleFallback;
      if (descEl) descEl.textContent = meta.descKey ? t(meta.descKey, meta.descFallback) : meta.descFallback;
      if (counterEl) counterEl.textContent = pad2(activeIdx + 1) + ' / ' + pad2(N);
      tabs.forEach(function (tab, i) {
        var sel = i === activeIdx;
        tab.setAttribute('aria-selected', String(sel));
        tab.setAttribute('tabindex', sel ? '0' : '-1');
      });
    }

    function renderDeck() {
      var spacing = getFanSpacing();
      var nearestIdx = mod(Math.round(deckPos), N);
      var dark = getTheme() === 'dark';
      var dimStep = dark ? 0.12 : 0.06;

      updateCaptionAndTabs(nearestIdx);

      for (var i = 0; i < N; i++) {
        var d = wrapSigned(i - deckPos, N);
        var absD = Math.abs(d);
        var tx = d * spacing;
        var ty = absD * absD * 9.5;
        var tz = -absD * 72;
        var rz = d * 4.6;
        var ry = -d * 6.5;
        var scale = Math.max(0.76, 1 - absD * 0.085);
        // 100% opaque cards across visible fan to guarantee zero bleed-through
        var opacity = absD > 1.75 ? clamp(1 - (absD - 1.75) * 2.5, 0, 1) : 1;
        var brightness = clamp(1 - absD * dimStep, 0.72, 1);
        var zIndex = Math.round(50 - absD * 12);

        var card = cards[i];
        card.style.transform =
          'translate3d(' + tx.toFixed(2) + 'px, ' + ty.toFixed(2) + 'px, ' + tz.toFixed(2) + 'px) ' +
          'rotateZ(' + rz.toFixed(2) + 'deg) rotateY(' + ry.toFixed(2) + 'deg) scale(' + scale.toFixed(3) + ')';
        card.style.opacity = opacity.toFixed(3);
        card.style.filter = absD < 0.05 ? 'none' : 'brightness(' + brightness.toFixed(3) + ')';
        card.style.zIndex = String(zIndex);
        card.classList.toggle('is-active', absD < 0.35);
        card.setAttribute('aria-current', absD < 0.35 ? 'true' : 'false');
      }
    }

    function wake() {
      if (rafId !== null) return;
      lastTime = performance.now();
      rafId = requestAnimationFrame(tick);
    }

    function tick(now) {
      var dt = Math.min(0.032, Math.max(0.001, (now - lastTime) / 1000));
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

      renderDeck();

      if (isDragging || Math.abs(targetPos - deckPos) > 0.0008 || Math.abs(velocity) > 0.002) {
        rafId = requestAnimationFrame(tick);
      } else {
        deckPos = targetPos;
        velocity = 0;
        renderDeck();
        rafId = null; // Strict 0fps idle sleep
      }
    }

    function goToIndex(idx) {
      var curIdx = Math.round(targetPos);
      var diff = wrapSigned(idx - mod(curIdx, N), N);
      targetPos = curIdx + diff;
      wake();
    }

    function step(delta) {
      targetPos = Math.round(targetPos) + delta;
      wake();
    }

    cards.forEach(function (card, idx) {
      card.addEventListener('click', function () {
        if (didDrag) return;
        var activeIdx = mod(Math.round(targetPos), N);
        if (activeIdx === idx) {
          lightbox.openBySrc(metas[idx].src, metas[idx], card);
        } else {
          goToIndex(idx);
        }
      });
    });

    if (prevBtn) prevBtn.addEventListener('click', function () { step(-1); });
    if (nextBtn) nextBtn.addEventListener('click', function () { step(1); });
    if (zoomBtn) {
      zoomBtn.addEventListener('click', function () {
        var idx = mod(Math.round(targetPos), N);
        lightbox.openBySrc(metas[idx].src, metas[idx], zoomBtn);
      });
    }
    if (tabs.length) wireRovingTabs(tabs, goToIndex);

    stage.addEventListener('pointerdown', function (e) {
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
      try { stage.setPointerCapture(e.pointerId); } catch (_err) {}
      wake();
    });

    stage.addEventListener('pointermove', function (e) {
      if (!isDragging) return;
      var dx = e.clientX - dragStartX;
      if (Math.abs(dx) > 6) didDrag = true;
      var spacing = Math.max(90, getFanSpacing() * 1.45);
      deckPos = dragStartPos - dx / spacing;
      targetPos = deckPos;
      var now = performance.now();
      var dt = Math.max(1, now - lastDragTime) / 1000;
      dragVelocity = -((e.clientX - lastDragX) / spacing) / dt;
      lastDragX = e.clientX;
      lastDragTime = now;
    });

    function endDrag(e) {
      if (!isDragging) return;
      isDragging = false;
      stage.classList.remove('is-dragging');
      try { stage.releasePointerCapture(e.pointerId); } catch (_err) {}
      var projected = deckPos + clamp(dragVelocity * 0.16, -1.2, 1.2);
      targetPos = Math.round(projected);
      velocity = clamp(dragVelocity * 0.35, -4, 4);
      wake();
      setTimeout(function () { didDrag = false; }, 40);
    }

    stage.addEventListener('pointerup', endDrag);
    stage.addEventListener('pointercancel', endDrag);

    stage.addEventListener('keydown', function (e) {
      if (e.key === 'ArrowLeft') { e.preventDefault(); step(-1); }
      else if (e.key === 'ArrowRight') { e.preventDefault(); step(1); }
    });

    window.addEventListener('resize', renderDeck, { passive: true });
    onThemeChange(renderDeck);
    onLangChange(renderDeck);
    renderDeck();
  }

  function initMobilePortal(lightbox) {
    var root = document.getElementById('mobile-portal');
    if (!root) return;
    var track = root.querySelector('[data-portal-track]');
    if (!track) return;
    var slides = Array.prototype.slice.call(track.querySelectorAll('[data-portal-slide]'));
    if (!slides.length) return;

    var prevBtn = root.querySelector('[data-portal-prev]');
    var nextBtn = root.querySelector('[data-portal-next]');
    var tabs = Array.prototype.slice.call(root.querySelectorAll('[data-portal-tab]'));
    var titleEl = root.querySelector('[data-portal-title]');
    var descEl = root.querySelector('[data-portal-desc]');
    var zoomBtn = root.querySelector('[data-portal-zoom]');
    var counterEl = root.querySelector('[data-portal-counter]');

    // Ensure Pattern 12 stationary phone frame + isolated outer flanking ribbon
    var stage = root.querySelector('.portal-stage') || track.parentElement;
    var phoneFrame = root.querySelector('.phone-frame');
    var phoneScreen = root.querySelector('.phone-screen');

    if (!phoneFrame) {
      phoneFrame = document.createElement('div');
      phoneFrame.className = 'phone-frame';
      phoneScreen = document.createElement('div');
      phoneScreen.className = 'phone-screen';
      var sheen = document.createElement('div');
      sheen.className = 'phone-sheen';
      sheen.setAttribute('aria-hidden', 'true');
      track.parentNode.insertBefore(phoneFrame, track);
      phoneScreen.appendChild(track);
      phoneScreen.appendChild(sheen);
      phoneFrame.appendChild(phoneScreen);
    } else if (!phoneScreen) {
      phoneScreen = track.parentElement;
    }

    var outerLayer = stage.querySelector('.portal-outer-layer');
    if (!outerLayer) {
      outerLayer = document.createElement('div');
      outerLayer.className = 'portal-outer-layer';
      outerLayer.setAttribute('aria-hidden', 'true');
      stage.insertBefore(outerLayer, phoneFrame);
    }

    var M = slides.length;
    var metas = slides.map(readItemMeta);
    lightbox.registerItems(metas);

    // Build synchronized outer flanking plates matching inner slide images
    var outerEls = [];
    outerLayer.innerHTML = '';
    metas.forEach(function (meta, idx) {
      var outer = document.createElement('button');
      outer.type = 'button';
      outer.className = 'portal-outer-plate';
      outer.setAttribute('tabindex', '-1');
      outer.setAttribute('aria-hidden', 'true');
      var oImg = document.createElement('img');
      oImg.src = meta.src;
      oImg.alt = '';
      outer.appendChild(oImg);
      outer.addEventListener('click', function () {
        if (didDrag) return;
        goToIndex(idx);
      });
      outerLayer.appendChild(outer);
      outerEls.push(outer);
    });

    var portalPos = 0;
    var targetPos = 0;
    var velocity = 0;
    var rafId = null;
    var lastTime = 0;

    var isDragging = false;
    var didDrag = false;
    var dragStartX = 0;
    var dragStartPos = 0;
    var lastDragX = 0;
    var lastDragTime = 0;
    var dragVelocity = 0;

    // Exact phase-locked stride === inner phone screen width (0.00px drift across bezel)
    function getPortalStride() {
      var sw = phoneScreen ? phoneScreen.clientWidth : 0;
      if (sw > 80) return sw;
      return window.innerWidth <= 820 ? 168 : 200;
    }

    function updateCaptionAndTabs(activeIdx) {
      var meta = metas[activeIdx] || metas[0];
      if (titleEl) titleEl.textContent = meta.titleKey ? t(meta.titleKey, meta.titleFallback) : meta.titleFallback;
      if (descEl) descEl.textContent = meta.descKey ? t(meta.descKey, meta.descFallback) : meta.descFallback;
      if (counterEl) counterEl.textContent = pad2(activeIdx + 1) + ' / ' + pad2(M);
      tabs.forEach(function (tab, i) {
        var sel = i === activeIdx;
        tab.setAttribute('aria-selected', String(sel));
        tab.setAttribute('tabindex', sel ? '0' : '-1');
      });
    }

    function renderPortal() {
      var stride = getPortalStride();
      var nearestIdx = mod(Math.round(portalPos), M);
      updateCaptionAndTabs(nearestIdx);

      for (var i = 0; i < M; i++) {
        var d = wrapSigned(i - portalPos, M);
        var absD = Math.abs(d);
        var x = d * stride;

        // Inner clipped viewport slide: 100% phase-locked, full vivid clarity
        var slide = slides[i];
        var isCurrent = i === nearestIdx;
        slide.style.transform = 'translate3d(' + x.toFixed(2) + 'px, 0, 0)';
        slide.style.visibility = absD < 1.35 ? 'visible' : 'hidden';
        slide.setAttribute('aria-hidden', isCurrent ? 'false' : 'true');
        if ('inert' in slide) slide.inert = !isCurrent;

        // Outer flanking plate: exact same center X = d * stride, subtly receded outside bezel
        var outer = outerEls[i];
        var scale = absD < 0.5 ? 0.92 : Math.max(0.84, 0.92 - (absD - 0.5) * 0.04);
        var edgeFade = absD > 1.75 ? clamp(1 - (absD - 1.75) * 2.4, 0, 1) : 1;
        var opacity = (absD < 0.45 ? 0.84 : Math.max(0.56, 0.80 - (absD - 0.5) * 0.12)) * edgeFade;

        outer.style.transform = 'translate3d(' + x.toFixed(2) + 'px, 0, 0) scale(' + scale.toFixed(3) + ')';
        outer.style.opacity = opacity.toFixed(3);
        outer.style.zIndex = String(Math.round(16 - absD * 3));
        outer.style.pointerEvents = absD > 0.45 && absD < 1.85 ? 'auto' : 'none';
      }
    }

    function wake() {
      if (rafId !== null) return;
      lastTime = performance.now();
      rafId = requestAnimationFrame(tick);
    }

    function tick(now) {
      var dt = Math.min(0.032, Math.max(0.001, (now - lastTime) / 1000));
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

      renderPortal();

      if (isDragging || Math.abs(targetPos - portalPos) > 0.0008 || Math.abs(velocity) > 0.002) {
        rafId = requestAnimationFrame(tick);
      } else {
        portalPos = targetPos;
        velocity = 0;
        renderPortal();
        rafId = null; // Strict 0fps idle sleep
      }
    }

    function goToIndex(idx) {
      var curIdx = Math.round(targetPos);
      var diff = wrapSigned(idx - mod(curIdx, M), M);
      targetPos = curIdx + diff;
      wake();
    }

    function step(delta) {
      targetPos = Math.round(targetPos) + delta;
      wake();
    }

    if (prevBtn) prevBtn.addEventListener('click', function () { step(-1); });
    if (nextBtn) nextBtn.addEventListener('click', function () { step(1); });
    if (zoomBtn) {
      zoomBtn.addEventListener('click', function () {
        var idx = mod(Math.round(targetPos), M);
        lightbox.openBySrc(metas[idx].src, metas[idx], zoomBtn);
      });
    }
    phoneFrame.addEventListener('click', function () {
      if (didDrag) return;
      var idx = mod(Math.round(targetPos), M);
      lightbox.openBySrc(metas[idx].src, metas[idx], zoomBtn || phoneFrame);
    });
    if (tabs.length) wireRovingTabs(tabs, goToIndex);

    stage.addEventListener('pointerdown', function (e) {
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
      try { stage.setPointerCapture(e.pointerId); } catch (_err) {}
      wake();
    });

    stage.addEventListener('pointermove', function (e) {
      if (!isDragging) return;
      var dx = e.clientX - dragStartX;
      if (Math.abs(dx) > 6) didDrag = true;
      var stride = getPortalStride();
      portalPos = dragStartPos - dx / stride;
      targetPos = portalPos;
      var now = performance.now();
      var dt = Math.max(1, now - lastDragTime) / 1000;
      dragVelocity = -((e.clientX - lastDragX) / stride) / dt;
      lastDragX = e.clientX;
      lastDragTime = now;
    });

    function endDrag(e) {
      if (!isDragging) return;
      isDragging = false;
      stage.classList.remove('is-dragging');
      try { stage.releasePointerCapture(e.pointerId); } catch (_err) {}
      var projected = portalPos + clamp(dragVelocity * 0.18, -1.4, 1.4);
      targetPos = Math.round(projected);
      velocity = clamp(dragVelocity * 0.40, -5, 5);
      wake();
      setTimeout(function () { didDrag = false; }, 40);
    }

    stage.addEventListener('pointerup', endDrag);
    stage.addEventListener('pointercancel', endDrag);

    stage.addEventListener('keydown', function (e) {
      if (e.key === 'ArrowLeft') { e.preventDefault(); step(-1); }
      else if (e.key === 'ArrowRight') { e.preventDefault(); step(1); }
    });

    window.addEventListener('resize', renderPortal, { passive: true });
    onLangChange(renderPortal);
    renderPortal();
  }

  /* ==========================================================================
     4. PATTERN 10 — ARCHITECTURAL DOCS SIDE NAVIGATION DRAWER & RAIL PILL
     ========================================================================== */
  function initDocsDrawer() {
    var sidebar = document.getElementById('docs-sidebar');
    if (!sidebar) return;
    var layout = sidebar.closest('.docs-layout') || sidebar.closest('.docs-shell') || sidebar.parentElement;
    var toggles = Array.prototype.slice.call(document.querySelectorAll('[data-sidebar-toggle]'));
    var treeWrap = sidebar.querySelector('.sidebar-tree-wrap') || sidebar;
    var railPill = sidebar.querySelector('.rail-pill');
    var links = Array.prototype.slice.call(sidebar.querySelectorAll('a[href^="#"]'));

    if (!railPill && links.length && treeWrap) {
      railPill = document.createElement('span');
      railPill.className = 'rail-pill';
      railPill.setAttribute('aria-hidden', 'true');
      treeWrap.insertBefore(railPill, treeWrap.firstChild);
    }

    // Ensure scrim exists for <= 820px mobile slide-over
    var scrim = document.querySelector('.docs-scrim');
    if (!scrim) {
      scrim = document.createElement('div');
      scrim.className = 'docs-scrim';
      scrim.setAttribute('aria-hidden', 'true');
      document.body.appendChild(scrim);
    }

    var isMobileMQ = window.matchMedia ? window.matchMedia('(max-width: 820px)') : { matches: false };
    var lastTrigger = null;

    function isMobile() {
      return Boolean(isMobileMQ && isMobileMQ.matches);
    }

    function syncToggleAria(expanded) {
      toggles.forEach(function (btn) {
        btn.setAttribute('aria-expanded', String(expanded));
      });
    }

    function openMobileDrawer(triggerEl) {
      lastTrigger = (triggerEl && typeof triggerEl.focus === 'function') ? triggerEl : null;
      sidebar.classList.add('is-open');
      scrim.classList.add('is-visible');
      syncToggleAria(true);
      positionRailPill(true);
    }

    function closeMobileDrawer(restoreFocus) {
      sidebar.classList.remove('is-open');
      scrim.classList.remove('is-visible');
      syncToggleAria(false);
      if (restoreFocus && lastTrigger && typeof lastTrigger.focus === 'function') {
        lastTrigger.focus();
      }
      lastTrigger = null;
    }

    function toggleSidebar(triggerEl) {
      if (isMobile()) {
        if (sidebar.classList.contains('is-open')) closeMobileDrawer(true);
        else openMobileDrawer(triggerEl);
      } else if (layout) {
        var collapsed = layout.classList.toggle('is-sidebar-collapsed');
        syncToggleAria(!collapsed);
        if (!collapsed) requestAnimationFrame(function () { positionRailPill(true); });
      }
    }

    toggles.forEach(function (btn) {
      btn.addEventListener('click', function () { toggleSidebar(btn); });
    });

    scrim.addEventListener('click', function () { closeMobileDrawer(true); });

    document.addEventListener('keydown', function (e) {
      if (e.key === 'Escape' && isMobile() && sidebar.classList.contains('is-open')) {
        closeMobileDrawer(true);
        return;
      }
      if (e.key === '[' && !e.metaKey && !e.ctrlKey && !e.altKey) {
        var tag = e.target && e.target.tagName ? e.target.tagName.toUpperCase() : '';
        if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || (e.target && e.target.isContentEditable)) return;
        e.preventDefault();
        toggleSidebar(toggles[0] || null);
      }
    });

    if (typeof isMobileMQ.addEventListener === 'function') {
      isMobileMQ.addEventListener('change', function (e) {
        if (e.matches) {
          closeMobileDrawer(false);
        } else {
          scrim.classList.remove('is-visible');
          sidebar.classList.remove('is-open');
          syncToggleAria(!(layout && layout.classList.contains('is-sidebar-collapsed')));
          requestAnimationFrame(function () { positionRailPill(true); });
        }
      });
    }

    // GPU-Gliding Active Rail Pill (width-delta ResizeObserver guarded)
    function positionRailPill(instant) {
      if (!railPill || !treeWrap) return;
      var activeLink = sidebar.querySelector('a.active') || links[0];
      if (!activeLink) {
        railPill.classList.add('is-hidden');
        return;
      }
      var wrapRect = treeWrap.getBoundingClientRect();
      var linkRect = activeLink.getBoundingClientRect();
      if (linkRect.height === 0) return;

      var y = linkRect.top - wrapRect.top + treeWrap.scrollTop;
      railPill.classList.remove('is-hidden');
      if (instant || isReducedMotion()) {
        railPill.classList.add('no-transition');
        railPill.style.height = Math.round(linkRect.height) + 'px';
        railPill.style.transform = 'translate3d(0, ' + Math.round(y) + 'px, 0)';
        void railPill.offsetHeight;
        railPill.classList.remove('no-transition');
      } else {
        railPill.style.height = Math.round(linkRect.height) + 'px';
        railPill.style.transform = 'translate3d(0, ' + Math.round(y) + 'px, 0)';
      }
    }

    function setActiveLink(targetLink, instant) {
      links.forEach(function (a) {
        var isMatch = a === targetLink;
        a.classList.toggle('active', isMatch);
        if (isMatch) a.setAttribute('aria-current', 'location');
        else a.removeAttribute('aria-current');
      });
      positionRailPill(instant);
    }

    links.forEach(function (a) {
      a.addEventListener('click', function () {
        setActiveLink(a, false);
        if (isMobile()) closeMobileDrawer(false);
      });
    });

    // Scroll spy driving the GPU-gliding rail pill
    if (links.length && 'IntersectionObserver' in window) {
      var sectionToLink = new Map();
      links.forEach(function (a) {
        var href = a.getAttribute('href');
        if (!href || href.charAt(0) !== '#') return;
        var sec = document.querySelector(href);
        if (sec) sectionToLink.set(sec, a);
      });

      var io = new IntersectionObserver(function (entries) {
        entries.forEach(function (entry) {
          if (entry.isIntersecting) {
            var active = sectionToLink.get(entry.target);
            if (active) setActiveLink(active, false);
          }
        });
      }, { rootMargin: '-18% 0px -65% 0px' });

      sectionToLink.forEach(function (_, sec) { io.observe(sec); });
    }

    if (typeof ResizeObserver === 'function' && treeWrap) {
      var lastW = -1;
      var ro = new ResizeObserver(function (entries) {
        var w = entries[0] && entries[0].contentRect ? Math.round(entries[0].contentRect.width) : 0;
        if (lastW !== -1 && Math.abs(w - lastW) < 2) return;
        lastW = w;
        positionRailPill(true);
      });
      ro.observe(treeWrap);
    }

    onLangChange(function () {
      requestAnimationFrame(function () { positionRailPill(true); });
    });

    if (document.fonts && document.fonts.ready) {
      document.fonts.ready.then(function () { positionRailPill(true); });
    }

    syncToggleAria(!isMobile());
    requestAnimationFrame(function () { positionRailPill(true); });
  }

  /* ==========================================================================
     6. PATTERN 09 — TACTILE PLAYBACK TRIPTYCH (UNIFIED VERMILION / AMBER)
        - Bay 1 (Obsidian): Optical Curve Sound-Shaper (plain-language moods)
        - Bay 2 (Ceramic / Smoked Slate): Liquid Glass Seek Scrubber (track time)
        - Bay 3 (Obsidian): Radial Glass Sleep Timer Dial (Off / 5-60m / End)
        Strict 0fps idle sleep, DPR <= 2, keyboard + pointer capture, silent.
     ========================================================================== */
  function initTactileInstruments() {
    var root = document.getElementById('tactile-strip');
    if (!root) return;

    var curveCanvas = document.getElementById('inst-curve-canvas');
    var curveReadoutEl = document.getElementById('inst-curve-readout');
    var sliderCanvas = document.getElementById('inst-slider-canvas');
    var sliderReadoutEl = document.getElementById('inst-slider-readout');
    var dialCanvas = document.getElementById('inst-dial-canvas');
    var dialReadoutEl = document.getElementById('inst-dial-readout');
    if (!curveCanvas || !sliderCanvas || !dialCanvas) return;

    var ACCENT = {
      lightHex: '#FBBF24',
      midHex: '#F06218',
      deepHex: '#B93707',
      coreHex: '#FEF3C7',
      lightRgb: [251, 191, 36],
      midRgb: [240, 98, 24],
      deepRgb: [185, 55, 7],
      coreRgb: [254, 243, 199],
      warmRgb: [240, 98, 24]
    };

    function rgba(rgb, a) {
      return 'rgba(' + rgb[0] + ',' + rgb[1] + ',' + rgb[2] + ',' + a + ')';
    }

    function roundedRectPath(ctx, x, y, w, h, r) {
      var rad = Math.min(r, w * 0.5, h * 0.5);
      ctx.beginPath();
      ctx.moveTo(x + rad, y);
      ctx.lineTo(x + w - rad, y);
      ctx.quadraticCurveTo(x + w, y, x + w, y + rad);
      ctx.lineTo(x + w, y + h - rad);
      ctx.quadraticCurveTo(x + w, y + h, x + w - rad, y + h);
      ctx.lineTo(x + rad, y + h);
      ctx.quadraticCurveTo(x, y + h, x, y + h - rad);
      ctx.lineTo(x, y + rad);
      ctx.quadraticCurveTo(x, y, x + rad, y);
      ctx.closePath();
    }

    function formatTrackTime(pct) {
      var totalSec = 225; // 3:45
      var sec = Math.round(clamp(pct, 0, 100) / 100 * totalSec);
      var m = Math.floor(sec / 60);
      var s = sec % 60;
      return m + ':' + pad2(s);
    }

    function getMoodLabel(u) {
      if (u < 0.28) return t('home.tactile.moodWarm', 'Warm');
      if (u < 0.54) return t('home.tactile.moodBalanced', 'Balanced');
      if (u < 0.78) return t('home.tactile.moodVocal', 'Vocal');
      return t('home.tactile.moodBright', 'Bright');
    }

    var isVisible = true;
    var isDocHidden = document.hidden;
    var rafId = 0;
    var lastTs = 0;

    function setupCanvas(canvas) {
      var ctx = canvas.getContext('2d');
      var state = { w: 300, h: 214, dpr: 1 };
      function measure() {
        var rect = canvas.getBoundingClientRect();
        var w = Math.max(160, Math.round(rect.width));
        var h = Math.max(160, Math.round(rect.height));
        var dpr = Math.min(window.devicePixelRatio || 1, 2);
        var pw = Math.round(w * dpr);
        var ph = Math.round(h * dpr);
        if (canvas.width !== pw || canvas.height !== ph) {
          canvas.width = pw;
          canvas.height = ph;
        }
        state.w = w;
        state.h = h;
        state.dpr = dpr;
        ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      }
      measure();
      if (typeof ResizeObserver === 'function') {
        var ro = new ResizeObserver(function () {
          measure();
          renderAll();
        });
        ro.observe(canvas);
      }
      return { ctx: ctx, state: state, measure: measure };
    }

    var curveSurf = setupCanvas(curveCanvas);
    var sliderSurf = setupCanvas(sliderCanvas);
    var dialSurf = setupCanvas(dialCanvas);

    // ── Bay 1: Optical Curve Sound-Shaper ─────────────────────────────────
    var curve = { u: 0.58, targetU: 0.58, vel: 0, scrubbing: false, lastText: '' };

    function evalCurveNorm(u) {
      var v = 0.50
        + 0.22 * Math.sin(u * Math.PI * 1.9 - 0.42)
        + 0.14 * Math.cos(u * Math.PI * 3.35 - 1.92)
        + 0.05 * Math.sin(u * Math.PI * 5.1 + 0.65);
      return clamp(v, 0.14, 0.90);
    }

    function syncCurveReadout(u, force) {
      var label = getMoodLabel(u);
      var pct = Math.round(u * 100);
      if (force || label !== curve.lastText) {
        curve.lastText = label;
        if (curveReadoutEl) curveReadoutEl.textContent = label;
        curveCanvas.setAttribute('aria-valuetext', label);
      }
      curveCanvas.setAttribute('aria-valuenow', String(pct));
    }

    function setCurveFromX(clientX) {
      var rect = curveCanvas.getBoundingClientRect();
      var padX = 18;
      var norm = clamp((clientX - rect.left - padX) / Math.max(60, rect.width - padX * 2), 0.03, 0.97);
      curve.targetU = norm;
      if (isReducedMotion()) {
        curve.u = norm;
        curve.vel = 0;
      }
      syncCurveReadout(norm, false);
      requestTick();
    }

    curveCanvas.addEventListener('pointerdown', function (e) {
      curve.scrubbing = true;
      try { curveCanvas.setPointerCapture(e.pointerId); } catch (err) {}
      setCurveFromX(e.clientX);
    });
    curveCanvas.addEventListener('pointermove', function (e) {
      if (!curve.scrubbing) return;
      setCurveFromX(e.clientX);
    });
    curveCanvas.addEventListener('pointerup', function (e) {
      if (!curve.scrubbing) return;
      curve.scrubbing = false;
      try { if (curveCanvas.hasPointerCapture(e.pointerId)) curveCanvas.releasePointerCapture(e.pointerId); } catch (err) {}
    });
    curveCanvas.addEventListener('pointercancel', function () { curve.scrubbing = false; });
    curveCanvas.addEventListener('keydown', function (e) {
      var step = e.shiftKey ? 0.10 : 0.04;
      var next = null;
      if (e.key === 'ArrowRight' || e.key === 'ArrowUp') next = curve.targetU + step;
      else if (e.key === 'ArrowLeft' || e.key === 'ArrowDown') next = curve.targetU - step;
      else if (e.key === 'Home') next = 0.04;
      else if (e.key === 'End') next = 0.96;
      if (next !== null) {
        e.preventDefault();
        curve.targetU = clamp(next, 0.03, 0.97);
        if (isReducedMotion()) { curve.u = curve.targetU; curve.vel = 0; }
        syncCurveReadout(curve.targetU, false);
        requestTick();
      }
    });

    function stepCurve(dt) {
      if (isReducedMotion()) {
        curve.u = curve.targetU;
        curve.vel = 0;
        syncCurveReadout(curve.u, false);
        return false;
      }
      var k = curve.scrubbing ? 280 : 140;
      var d = curve.scrubbing ? 26 : 20;
      curve.vel += ((curve.targetU - curve.u) * k - curve.vel * d) * dt;
      curve.u = clamp(curve.u + curve.vel * dt, 0.03, 0.97);
      syncCurveReadout(curve.u, false);
      var settled = Math.abs(curve.targetU - curve.u) < 0.0006 && Math.abs(curve.vel) < 0.001;
      if (settled) { curve.u = curve.targetU; curve.vel = 0; }
      return !settled;
    }

    function renderCurve() {
      var ctx = curveSurf.ctx;
      var w = curveSurf.state.w;
      var h = curveSurf.state.h;
      ctx.clearRect(0, 0, w, h);

      var padL = 18, padR = 18, padT = 34, padB = 20;
      var plotW = Math.max(80, w - padL - padR);
      var plotH = Math.max(80, h - padT - padB);
      var baseY = padT + plotH;

      // Subtle 6x4 technical grid + interior micro-crosshairs
      ctx.strokeStyle = 'rgba(148, 163, 184, 0.08)';
      ctx.lineWidth = 1;
      var cols = 6, rows = 4;
      for (var c = 0; c <= cols; c++) {
        var gx = Math.round(padL + (c / cols) * plotW) + 0.5;
        ctx.beginPath(); ctx.moveTo(gx, padT - 6); ctx.lineTo(gx, baseY); ctx.stroke();
      }
      for (var r = 0; r <= rows; r++) {
        var gy = Math.round(padT + (r / rows) * plotH) + 0.5;
        ctx.beginPath(); ctx.moveTo(padL, gy); ctx.lineTo(padL + plotW, gy); ctx.stroke();
      }
      ctx.strokeStyle = 'rgba(148, 163, 184, 0.16)';
      for (var ci = 1; ci < cols; ci++) {
        for (var ri = 1; ri < rows; ri++) {
          var cx = Math.round(padL + (ci / cols) * plotW) + 0.5;
          var cy = Math.round(padT + (ri / rows) * plotH) + 0.5;
          ctx.beginPath();
          ctx.moveTo(cx - 2.5, cy); ctx.lineTo(cx + 2.5, cy);
          ctx.moveTo(cx, cy - 2.5); ctx.lineTo(cx, cy + 2.5);
          ctx.stroke();
        }
      }

      var N = 100, pts = [], ghost = [];
      for (var i = 0; i <= N; i++) {
        var u = i / N;
        var px = padL + u * plotW;
        pts.push({ x: px, y: baseY - evalCurveNorm(u) * plotH });
        ghost.push({ x: px, y: baseY - clamp(evalCurveNorm(clamp(u + 0.14, 0, 1)) * 0.78 + 0.08, 0.1, 0.86) * plotH });
      }
      var rx = padL + curve.u * plotW;
      var rNorm = evalCurveNorm(curve.u);
      var ry = baseY - rNorm * plotH;

      // Vertical under-fill + radial illumination pool clipped beneath curve
      ctx.beginPath();
      ctx.moveTo(pts[0].x, baseY);
      for (var p = 0; p < pts.length; p++) ctx.lineTo(pts[p].x, pts[p].y);
      ctx.lineTo(pts[pts.length - 1].x, baseY);
      ctx.closePath();

      var underGrad = ctx.createLinearGradient(0, padT, 0, baseY);
      underGrad.addColorStop(0, rgba(ACCENT.lightRgb, 0.22));
      underGrad.addColorStop(0.6, rgba(ACCENT.deepRgb, 0.07));
      underGrad.addColorStop(1, 'rgba(5, 6, 8, 0)');
      ctx.fillStyle = underGrad;
      ctx.fill();

      ctx.save();
      ctx.clip();
      var poolGrad = ctx.createRadialGradient(rx, ry, 4, rx, ry + 24, 92);
      poolGrad.addColorStop(0, rgba(ACCENT.lightRgb, 0.30));
      poolGrad.addColorStop(0.55, rgba(ACCENT.warmRgb, 0.10));
      poolGrad.addColorStop(1, 'rgba(5, 6, 8, 0)');
      ctx.fillStyle = poolGrad;
      ctx.fillRect(padL, padT, plotW, plotH);
      ctx.restore();

      // Secondary faint reference harmonic trace
      ctx.beginPath();
      for (var gIdx = 0; gIdx < ghost.length; gIdx++) {
        if (gIdx === 0) ctx.moveTo(ghost[gIdx].x, ghost[gIdx].y);
        else ctx.lineTo(ghost[gIdx].x, ghost[gIdx].y);
      }
      ctx.strokeStyle = 'rgba(148, 163, 184, 0.15)';
      ctx.lineWidth = 1;
      ctx.stroke();

      function tracePrimary() {
        ctx.beginPath();
        for (var j = 0; j < pts.length; j++) {
          if (j === 0) ctx.moveTo(pts[j].x, pts[j].y);
          else ctx.lineTo(pts[j].x, pts[j].y);
        }
      }

      ctx.lineJoin = 'round';
      ctx.lineCap = 'round';

      tracePrimary();
      ctx.strokeStyle = rgba(ACCENT.lightRgb, 0.15);
      ctx.lineWidth = 8.5;
      ctx.stroke();

      tracePrimary();
      ctx.strokeStyle = rgba(ACCENT.lightRgb, 0.42);
      ctx.lineWidth = 3.2;
      ctx.stroke();

      tracePrimary();
      var coreGrad = ctx.createLinearGradient(padL, 0, padL + plotW, 0);
      var ru = clamp(curve.u, 0.06, 0.94);
      coreGrad.addColorStop(0, ACCENT.deepHex);
      coreGrad.addColorStop(Math.max(0.02, ru - 0.18), ACCENT.lightHex);
      coreGrad.addColorStop(ru, ACCENT.coreHex);
      coreGrad.addColorStop(Math.min(0.98, ru + 0.18), ACCENT.lightHex);
      coreGrad.addColorStop(1, ACCENT.deepHex);
      ctx.strokeStyle = coreGrad;
      ctx.lineWidth = 1.85;
      ctx.stroke();

      // Vertical optical light-sheet reticle
      var sheetGrad = ctx.createLinearGradient(rx - 14, 0, rx + 14, 0);
      sheetGrad.addColorStop(0, rgba(ACCENT.lightRgb, 0));
      sheetGrad.addColorStop(0.5, rgba(ACCENT.lightRgb, 0.11));
      sheetGrad.addColorStop(1, rgba(ACCENT.lightRgb, 0));
      ctx.fillStyle = sheetGrad;
      ctx.fillRect(rx - 14, padT - 4, 28, plotH + 4);

      var beamGrad = ctx.createLinearGradient(0, padT - 6, 0, baseY);
      var ryFrac = clamp((ry - (padT - 6)) / (plotH + 6), 0.05, 0.95);
      beamGrad.addColorStop(0, rgba(ACCENT.lightRgb, 0.08));
      beamGrad.addColorStop(ryFrac, rgba(ACCENT.coreRgb, 0.88));
      beamGrad.addColorStop(1, rgba(ACCENT.lightRgb, 0.22));
      ctx.beginPath();
      ctx.moveTo(rx, padT - 6);
      ctx.lineTo(rx, baseY);
      ctx.strokeStyle = beamGrad;
      ctx.lineWidth = 1.1;
      ctx.stroke();

      // Intersection pinpoint glow
      var halo = ctx.createRadialGradient(rx, ry, 1, rx, ry, 22);
      halo.addColorStop(0, rgba(ACCENT.coreRgb, 0.92));
      halo.addColorStop(0.3, rgba(ACCENT.lightRgb, 0.44));
      halo.addColorStop(1, rgba(ACCENT.deepRgb, 0));
      ctx.fillStyle = halo;
      ctx.beginPath(); ctx.arc(rx, ry, 22, 0, Math.PI * 2); ctx.fill();

      ctx.beginPath(); ctx.arc(rx, ry, 4.8, 0, Math.PI * 2);
      ctx.strokeStyle = rgba(ACCENT.lightRgb, 0.9); ctx.lineWidth = 1.25; ctx.stroke();

      ctx.beginPath(); ctx.arc(rx, ry, 2.4, 0, Math.PI * 2);
      ctx.fillStyle = '#FFFFFF'; ctx.fill();

      // Auto-flipping plain-language mood pill
      var moodStr = getMoodLabel(curve.u);
      ctx.font = '500 12px "DM Sans", -apple-system, BlinkMacSystemFont, sans-serif';
      var tw = ctx.measureText(moodStr).width;
      var pillW = Math.ceil(tw + 28);
      var pillH = 26;
      var pillX = clamp(rx - pillW * 0.5, padL + 2, w - padR - pillW - 2);
      var pillY = (ry - pillH - 12 < 6) ? (ry + 12) : (ry - pillH - 12);

      roundedRectPath(ctx, pillX, pillY, pillW, pillH, 13);
      ctx.fillStyle = 'rgba(11, 13, 18, 0.92)';
      ctx.fill();
      ctx.strokeStyle = rgba(ACCENT.lightRgb, 0.44);
      ctx.lineWidth = 1;
      ctx.stroke();

      ctx.beginPath();
      ctx.arc(pillX + 11, pillY + pillH * 0.5, 3, 0, Math.PI * 2);
      ctx.fillStyle = ACCENT.lightHex;
      ctx.fill();

      ctx.fillStyle = '#F5F4F1';
      ctx.textAlign = 'left';
      ctx.textBaseline = 'middle';
      ctx.fillText(moodStr, pillX + 19, pillY + pillH * 0.5 + 0.5);
    }

    // ── Bay 2: Liquid Glass Seek Scrubber ─────────────────────────────────
    var slider = { value: 64, target: 64, vel: 0, dragging: false, lastText: '' };

    function getSliderGeom() {
      var w = sliderSurf.state.w;
      var h = sliderSurf.state.h;
      var padX = Math.max(24, Math.min(40, w * 0.095));
      var trackL = padX;
      var trackR = w - padX;
      return {
        w: w,
        h: h,
        trackL: trackL,
        trackR: trackR,
        trackW: Math.max(100, trackR - trackL),
        trackY: Math.round(h * 0.44),
        railH: 26
      };
    }

    function syncSliderReadout(pct, force) {
      var clamped = clamp(Math.round(pct), 0, 100);
      var txt = formatTrackTime(clamped) + ' / 3:45';
      if (force || txt !== slider.lastText) {
        slider.lastText = txt;
        if (sliderReadoutEl) sliderReadoutEl.textContent = txt;
        sliderCanvas.setAttribute('aria-valuenow', String(clamped));
        sliderCanvas.setAttribute('aria-valuetext', txt);
      }
    }

    function setSliderFromX(clientX) {
      var rect = sliderCanvas.getBoundingClientRect();
      var g = getSliderGeom();
      var norm = clamp((clientX - rect.left - g.trackL) / g.trackW, 0, 1);
      slider.target = norm * 100;
      if (isReducedMotion()) { slider.value = slider.target; slider.vel = 0; }
      syncSliderReadout(slider.target, false);
      requestTick();
    }

    sliderCanvas.addEventListener('pointerdown', function (e) {
      slider.dragging = true;
      try { sliderCanvas.setPointerCapture(e.pointerId); } catch (err) {}
      setSliderFromX(e.clientX);
    });
    sliderCanvas.addEventListener('pointermove', function (e) {
      if (!slider.dragging) return;
      setSliderFromX(e.clientX);
    });
    sliderCanvas.addEventListener('pointerup', function (e) {
      if (!slider.dragging) return;
      slider.dragging = false;
      try { if (sliderCanvas.hasPointerCapture(e.pointerId)) sliderCanvas.releasePointerCapture(e.pointerId); } catch (err) {}
    });
    sliderCanvas.addEventListener('pointercancel', function () { slider.dragging = false; });
    sliderCanvas.addEventListener('keydown', function (e) {
      var step = e.shiftKey ? 10 : 3;
      var next = null;
      if (e.key === 'ArrowRight' || e.key === 'ArrowUp') next = slider.target + step;
      else if (e.key === 'ArrowLeft' || e.key === 'ArrowDown') next = slider.target - step;
      else if (e.key === 'Home') next = 0;
      else if (e.key === 'End') next = 100;
      if (next !== null) {
        e.preventDefault();
        slider.target = clamp(next, 0, 100);
        if (isReducedMotion()) { slider.value = slider.target; slider.vel = 0; }
        syncSliderReadout(slider.target, false);
        requestTick();
      }
    });

    function stepSlider(dt) {
      if (isReducedMotion()) {
        slider.value = slider.target;
        slider.vel = 0;
        syncSliderReadout(slider.value, false);
        return false;
      }
      var k = slider.dragging ? 260 : 140;
      var d = slider.dragging ? 24 : 18;
      slider.vel += ((slider.target - slider.value) * k - slider.vel * d) * dt;
      slider.value = clamp(slider.value + slider.vel * dt, 0, 100);
      syncSliderReadout(slider.value, false);
      var settled = Math.abs(slider.target - slider.value) < 0.04 && Math.abs(slider.vel) < 0.05;
      if (settled) { slider.value = slider.target; slider.vel = 0; }
      return !settled;
    }

    function drawSliderRail(ctx, g, fillEndX, isMagnified, isDark) {
      var trackL = g.trackL, trackW = g.trackW, trackY = g.trackY, railH = g.railH;
      var railTop = trackY - railH * 0.5;
      var rad = railH * 0.5;

      roundedRectPath(ctx, trackL, railTop, trackW, railH, rad);
      var railGrad = ctx.createLinearGradient(0, railTop, 0, railTop + railH);
      if (isDark) {
        railGrad.addColorStop(0, '#10131A');
        railGrad.addColorStop(0.55, '#191E28');
        railGrad.addColorStop(1, '#202633');
      } else {
        railGrad.addColorStop(0, '#E8E6E0');
        railGrad.addColorStop(0.55, '#F2F0EB');
        railGrad.addColorStop(1, '#FAF9F6');
      }
      ctx.fillStyle = railGrad;
      ctx.fill();

      ctx.save();
      roundedRectPath(ctx, trackL, railTop, trackW, railH, rad);
      ctx.clip();

      ctx.strokeStyle = isDark
        ? (isMagnified ? 'rgba(226, 232, 240, 0.24)' : 'rgba(148, 163, 184, 0.16)')
        : (isMagnified ? 'rgba(87, 91, 102, 0.28)' : 'rgba(130, 134, 146, 0.20)');
      ctx.lineWidth = isMagnified ? 1.2 : 1;
      for (var i = 1; i < 40; i++) {
        var mx = trackL + (i / 40) * trackW;
        var mh = i % 5 === 0 ? 7 : 4;
        ctx.beginPath(); ctx.moveTo(mx, trackY - mh * 0.5); ctx.lineTo(mx, trackY + mh * 0.5); ctx.stroke();
      }

      var fillW = Math.max(0, fillEndX - trackL);
      if (fillW > 1) {
        var inset = 2;
        var fh = railH - inset * 2;
        roundedRectPath(ctx, trackL + inset, railTop + inset, Math.max(fh, fillW - inset), fh, fh * 0.5);
        var fillGrad = ctx.createLinearGradient(trackL, 0, trackL + Math.max(60, fillW), 0);
        fillGrad.addColorStop(0, ACCENT.deepHex);
        fillGrad.addColorStop(0.68, ACCENT.midHex);
        fillGrad.addColorStop(1, ACCENT.lightHex);
        ctx.fillStyle = fillGrad;
        ctx.fill();

        roundedRectPath(ctx, trackL + inset + 3, railTop + inset + 1.5, Math.max(8, fillW - inset - 6), fh * 0.36, fh * 0.2);
        var sheen = ctx.createLinearGradient(0, railTop + inset, 0, railTop + inset + fh * 0.45);
        sheen.addColorStop(0, 'rgba(255, 255, 255, 0.42)');
        sheen.addColorStop(1, 'rgba(255, 255, 255, 0)');
        ctx.fillStyle = sheen;
        ctx.fill();
      }
      ctx.restore();

      roundedRectPath(ctx, trackL, railTop, trackW, railH, rad);
      ctx.strokeStyle = isDark ? 'rgba(255, 255, 255, 0.14)' : 'rgba(17, 18, 22, 0.14)';
      ctx.lineWidth = 1;
      ctx.stroke();
    }

    function renderSlider() {
      var ctx = sliderSurf.ctx;
      var g = getSliderGeom();
      var w = g.w, h = g.h, trackL = g.trackL, trackW = g.trackW, trackY = g.trackY;
      var isDark = getTheme() === 'dark';

      ctx.clearRect(0, 0, w, h);

      var thumbX = trackL + (slider.value / 100) * trackW;

      // Ambient optical floor bounce
      var floorGlow = ctx.createRadialGradient(thumbX, trackY + 18, 4, thumbX, trackY + 24, 88);
      floorGlow.addColorStop(0, rgba(ACCENT.lightRgb, isDark ? 0.22 : 0.18));
      floorGlow.addColorStop(0.55, rgba(ACCENT.deepRgb, 0.08));
      floorGlow.addColorStop(1, rgba(ACCENT.deepRgb, 0));
      ctx.fillStyle = floorGlow;
      ctx.fillRect(trackL - 26, trackY - 12, trackW + 52, 72);

      // Clean musical timestamp ruler (0:00, 1:15, 2:30, 3:45)
      var tickY = trackY + 26;
      var majorLabels = ['0:00', '1:15', '2:30', '3:45'];
      for (var i = 0; i <= 15; i++) {
        var u = i / 15;
        var tx = trackL + u * trackW;
        var isMajor = i % 5 === 0;
        var nearThumb = Math.abs(tx - thumbX) < 32;
        ctx.beginPath();
        ctx.moveTo(tx, tickY);
        ctx.lineTo(tx, tickY + (isMajor ? 8 : 4.5));
        ctx.lineWidth = isMajor ? 1.25 : 1;
        ctx.strokeStyle = nearThumb
          ? rgba(ACCENT.lightRgb, isMajor ? 0.92 : 0.56)
          : isDark
            ? (isMajor ? 'rgba(245, 244, 241, 0.34)' : 'rgba(245, 244, 241, 0.14)')
            : (isMajor ? 'rgba(17, 18, 22, 0.34)' : 'rgba(17, 18, 22, 0.16)');
        ctx.stroke();

        if (isMajor) {
          var label = majorLabels[i / 5];
          ctx.font = '500 12px "JetBrains Mono", ui-monospace, monospace';
          ctx.textAlign = 'center';
          ctx.textBaseline = 'top';
          ctx.fillStyle = nearThumb
            ? (isDark ? '#F5F4F1' : '#111216')
            : (isDark ? '#9CA3AF' : '#575B66');
          ctx.fillText(label, tx, tickY + 14);
        }
      }

      drawSliderRail(ctx, g, thumbX, false, isDark);

      // Convex Liquid-Glass Lens Capsule Thumb
      var stretch = clamp(Math.abs(slider.vel) * 0.0018, 0, 0.13);
      var capW = 62 * (1 + stretch);
      var capH = 42 * (1 - stretch * 0.28);
      var capX = thumbX - capW * 0.5;
      var capY = trackY - capH * 0.5;
      var capR = capH * 0.5;

      // Grounded shadow + lens caustic
      ctx.save();
      ctx.fillStyle = isDark ? 'rgba(0, 0, 0, 0.38)' : 'rgba(17, 18, 22, 0.09)';
      ctx.beginPath(); ctx.ellipse(thumbX, trackY + capH * 0.5 + 5, capW * 0.42, 5, 0, 0, Math.PI * 2); ctx.fill();
      var caustic = ctx.createRadialGradient(thumbX, trackY + capH * 0.46, 2, thumbX, trackY + capH * 0.5 + 3, capW * 0.56);
      caustic.addColorStop(0, rgba(ACCENT.lightRgb, 0.34));
      caustic.addColorStop(0.55, rgba(ACCENT.deepRgb, 0.12));
      caustic.addColorStop(1, rgba(ACCENT.deepRgb, 0));
      ctx.fillStyle = caustic;
      ctx.beginPath(); ctx.ellipse(thumbX, trackY + capH * 0.5 + 3, capW * 0.56, 8.5, 0, 0, Math.PI * 2); ctx.fill();
      ctx.restore();

      // Clipped refracting lens interior
      ctx.save();
      roundedRectPath(ctx, capX, capY, capW, capH, capR);
      ctx.clip();

      ctx.fillStyle = isDark ? '#1A1F2B' : '#FFFFFF';
      ctx.fillRect(capX, capY, capW, capH);

      ctx.save();
      var refractShift = clamp(slider.vel * 0.04, -4, 4);
      ctx.translate(thumbX + refractShift, trackY);
      ctx.scale(1.24, 1.14);
      ctx.translate(-thumbX, -trackY);
      drawSliderRail(ctx, g, thumbX + 4, true, isDark);
      ctx.restore();

      var meniscus = ctx.createRadialGradient(thumbX - 5, trackY, 2, thumbX, trackY, capW * 0.52);
      meniscus.addColorStop(0, rgba(ACCENT.lightRgb, 0.24));
      meniscus.addColorStop(0.55, isDark ? 'rgba(255, 255, 255, 0.08)' : 'rgba(255, 255, 255, 0.14)');
      meniscus.addColorStop(1, isDark ? 'rgba(255, 255, 255, 0.18)' : 'rgba(255, 255, 255, 0.54)');
      ctx.fillStyle = meniscus;
      ctx.fillRect(capX, capY, capW, capH);

      var fresnel = ctx.createLinearGradient(0, capY, 0, capY + capH);
      fresnel.addColorStop(0, isDark ? 'rgba(255, 255, 255, 0.36)' : 'rgba(255, 255, 255, 0.84)');
      fresnel.addColorStop(0.24, 'rgba(255, 255, 255, 0.08)');
      fresnel.addColorStop(0.76, 'rgba(255, 255, 255, 0.04)');
      fresnel.addColorStop(1, isDark ? 'rgba(255, 255, 255, 0.18)' : 'rgba(241, 240, 236, 0.68)');
      ctx.fillStyle = fresnel;
      ctx.fillRect(capX, capY, capW, capH);

      // Specular top arc
      var specW = capW * 0.66;
      var specGrad = ctx.createLinearGradient(0, capY + 3, 0, capY + 12);
      specGrad.addColorStop(0, isDark ? 'rgba(255, 255, 255, 0.52)' : 'rgba(255, 255, 255, 0.96)');
      specGrad.addColorStop(1, 'rgba(255, 255, 255, 0)');
      roundedRectPath(ctx, thumbX - specW * 0.5, capY + 3, specW, 8.5, 4);
      ctx.fillStyle = specGrad;
      ctx.fill();

      // Delicate center reticle
      ctx.beginPath();
      ctx.moveTo(thumbX, trackY - 6.5);
      ctx.lineTo(thumbX, trackY + 6.5);
      ctx.strokeStyle = isDark ? 'rgba(255, 255, 255, 0.42)' : 'rgba(17, 18, 22, 0.24)';
      ctx.lineWidth = 1.2;
      ctx.stroke();

      ctx.restore();

      roundedRectPath(ctx, capX + 0.5, capY + 0.5, capW - 1, capH - 1, capR - 0.5);
      var rimGrad = ctx.createLinearGradient(0, capY, 0, capY + capH);
      rimGrad.addColorStop(0, isDark ? 'rgba(255, 255, 255, 0.52)' : 'rgba(255, 255, 255, 0.96)');
      rimGrad.addColorStop(0.5, isDark ? 'rgba(255, 255, 255, 0.18)' : 'rgba(17, 18, 22, 0.16)');
      rimGrad.addColorStop(1, isDark ? rgba(ACCENT.lightRgb, 0.36) : 'rgba(17, 18, 22, 0.22)');
      ctx.strokeStyle = rimGrad;
      ctx.lineWidth = 1.2;
      ctx.stroke();
    }

    // ── Bay 3: Radial Glass Sleep Timer Dial (Pattern 09 Bay 05) ──────────
    var dial = { angle: 168, target: 168, vel: 0, dragging: false, lastText: '' };

    function normDeg(deg) {
      return ((deg % 360) + 360) % 360;
    }

    function shortestAngleDelta(fromDeg, toDeg) {
      var diff = normDeg(toDeg) - normDeg(fromDeg);
      if (diff > 180) diff -= 360;
      if (diff < -180) diff += 360;
      return diff;
    }

    function describeSleepTimer(deg) {
      var d = normDeg(deg);
      if (d < 12) {
        return { text: t('home.tactile.timerOff', 'Off'), mins: 0 };
      }
      if (d >= 336) {
        return { text: t('home.tactile.timerEnd', 'End of track'), mins: 60 };
      }
      var mins = clamp(Math.round((d / 336) * 60), 5, 60);
      var tpl = t('home.tactile.timerMin', '{n} min');
      return { text: tpl.replace('{n}', String(mins)), mins: mins };
    }

    function syncDialReadout(deg, force) {
      var info = describeSleepTimer(deg);
      if (force || info.text !== dial.lastText) {
        dial.lastText = info.text;
        if (dialReadoutEl) dialReadoutEl.textContent = info.text;
        dialCanvas.setAttribute('aria-valuetext', info.text);
      }
      dialCanvas.setAttribute('aria-valuenow', String(info.mins));
    }

    function setDialFromPointer(clientX, clientY) {
      var rect = dialCanvas.getBoundingClientRect();
      var dx = clientX - rect.left - rect.width * 0.5;
      var dy = clientY - rect.top - rect.height * 0.5;
      var deg = normDeg((Math.atan2(dy, dx) * 180) / Math.PI + 90);
      dial.target = deg;
      if (isReducedMotion()) { dial.angle = deg; dial.vel = 0; }
      syncDialReadout(deg, false);
      requestTick();
    }

    dialCanvas.addEventListener('pointerdown', function (e) {
      dial.dragging = true;
      try { dialCanvas.setPointerCapture(e.pointerId); } catch (err) {}
      setDialFromPointer(e.clientX, e.clientY);
    });
    dialCanvas.addEventListener('pointermove', function (e) {
      if (!dial.dragging) return;
      setDialFromPointer(e.clientX, e.clientY);
    });
    dialCanvas.addEventListener('pointerup', function (e) {
      if (!dial.dragging) return;
      dial.dragging = false;
      try { if (dialCanvas.hasPointerCapture(e.pointerId)) dialCanvas.releasePointerCapture(e.pointerId); } catch (err) {}
    });
    dialCanvas.addEventListener('pointercancel', function () { dial.dragging = false; });
    dialCanvas.addEventListener('wheel', function (e) {
      e.preventDefault();
      var delta = e.deltaY > 0 ? 6 : -6;
      dial.target = normDeg(dial.target + delta);
      if (isReducedMotion()) { dial.angle = dial.target; dial.vel = 0; }
      syncDialReadout(dial.target, false);
      requestTick();
    }, { passive: false });
    dialCanvas.addEventListener('keydown', function (e) {
      var step = e.shiftKey ? 18 : 6;
      var next = null;
      if (e.key === 'ArrowRight' || e.key === 'ArrowUp') next = normDeg(dial.target + step);
      else if (e.key === 'ArrowLeft' || e.key === 'ArrowDown') next = normDeg(dial.target - step);
      else if (e.key === 'Home') next = 0;
      else if (e.key === 'End') next = 342;
      if (next !== null) {
        e.preventDefault();
        dial.target = next;
        if (isReducedMotion()) { dial.angle = dial.target; dial.vel = 0; }
        syncDialReadout(dial.target, false);
        requestTick();
      }
    });

    function stepDial(dt) {
      if (isReducedMotion()) {
        dial.angle = normDeg(dial.target);
        dial.vel = 0;
        syncDialReadout(dial.angle, false);
        return false;
      }
      var diff = shortestAngleDelta(dial.angle, dial.target);
      var k = dial.dragging ? 240 : 120;
      var d = dial.dragging ? 24 : 17;
      dial.vel += (diff * k - dial.vel * d) * dt;
      dial.angle = normDeg(dial.angle + dial.vel * dt);
      syncDialReadout(dial.angle, false);
      var settled = Math.abs(diff) < 0.08 && Math.abs(dial.vel) < 0.1;
      if (settled) { dial.angle = normDeg(dial.target); dial.vel = 0; }
      return !settled;
    }

    function renderDial() {
      var ctx = dialSurf.ctx;
      var w = dialSurf.state.w;
      var h = dialSurf.state.h;
      ctx.clearRect(0, 0, w, h);

      var cx = w * 0.5;
      var cy = h * 0.5;
      var rOuter = Math.min(w, h) * 0.35;
      var rKnob = rOuter * 0.64;
      var angleRad = ((dial.angle - 90) * Math.PI) / 180;

      // 1. Warm Amber/Vermilion directional ambient fan beneath the knob
      var fanHalf = 0.60;
      ctx.save();
      ctx.beginPath();
      ctx.moveTo(cx, cy);
      ctx.arc(cx, cy, rOuter - 4, angleRad - fanHalf, angleRad + fanHalf);
      ctx.closePath();
      var fanGrad = ctx.createRadialGradient(cx, cy, rKnob * 0.35, cx, cy, rOuter - 2);
      fanGrad.addColorStop(0, rgba(ACCENT.midRgb, 0.36));
      fanGrad.addColorStop(0.55, rgba(ACCENT.lightRgb, 0.18));
      fanGrad.addColorStop(1, rgba(ACCENT.lightRgb, 0));
      ctx.fillStyle = fanGrad;
      ctx.fill();
      ctx.restore();

      // Swept luminous timer progress arc
      if (dial.angle > 2) {
        ctx.beginPath();
        ctx.arc(cx, cy, rOuter - 11, -Math.PI * 0.5, angleRad);
        ctx.strokeStyle = rgba(ACCENT.lightRgb, 0.62);
        ctx.lineWidth = 2.2;
        ctx.lineCap = 'round';
        ctx.stroke();
      }

      // 2. 60 fine radial vernier ticks
      for (var i = 0; i < 60; i++) {
        var tickDeg = i * 6;
        var rad = ((tickDeg - 90) * Math.PI) / 180;
        var isMajor = i % 5 === 0;
        var tLen = isMajor ? 9 : 5;
        var isSwept = tickDeg <= dial.angle;
        var isHot = Math.abs(shortestAngleDelta(tickDeg, dial.angle)) < 7;

        ctx.beginPath();
        ctx.moveTo(cx + Math.cos(rad) * (rOuter - tLen), cy + Math.sin(rad) * (rOuter - tLen));
        ctx.lineTo(cx + Math.cos(rad) * rOuter, cy + Math.sin(rad) * rOuter);
        ctx.lineWidth = isHot ? 2 : isMajor ? 1.3 : 1;
        ctx.strokeStyle = isHot
          ? ACCENT.coreHex
          : isSwept
            ? rgba(ACCENT.midRgb, isMajor ? 0.85 : 0.48)
            : isMajor
              ? 'rgba(156, 163, 175, 0.42)'
              : 'rgba(156, 163, 175, 0.18)';
        ctx.stroke();
      }

      // 3. Cardinal timer labels (Off, 15m, 30m, 45m)
      ctx.font = '500 12px "JetBrains Mono", ui-monospace, monospace';
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      var cardinals = [
        { label: t('home.tactile.timerOff', 'Off'), deg: 0, dx: 0, dy: -16 },
        { label: '15m', deg: 84, dx: 22, dy: 0 },
        { label: '30m', deg: 168, dx: 0, dy: 16 },
        { label: '45m', deg: 252, dx: -22, dy: 0 }
      ];
      for (var cIdx = 0; cIdx < cardinals.length; cIdx++) {
        var card = cardinals[cIdx];
        var cRad = ((card.deg - 90) * Math.PI) / 180;
        var lx = cx + Math.cos(cRad) * rOuter + card.dx;
        var ly = cy + Math.sin(cRad) * rOuter + card.dy;
        var near = Math.abs(shortestAngleDelta(card.deg, dial.angle)) < 20;
        ctx.fillStyle = near ? '#FEF3C7' : 'rgba(156, 163, 175, 0.68)';
        ctx.fillText(card.label, lx, ly);
      }

      // 4. Smoked Obsidian Frosted Glass Rotor Knob
      ctx.save();
      ctx.beginPath();
      ctx.arc(cx, cy + 4, rKnob, 0, Math.PI * 2);
      ctx.fillStyle = 'rgba(0, 0, 0, 0.44)';
      ctx.fill();

      var causticX = cx + Math.cos(angleRad) * (rKnob * 0.48);
      var causticY = cy + Math.sin(angleRad) * (rKnob * 0.48) + 2;
      var knobCaustic = ctx.createRadialGradient(causticX, causticY, 2, causticX, causticY, rKnob * 0.9);
      knobCaustic.addColorStop(0, rgba(ACCENT.lightRgb, 0.34));
      knobCaustic.addColorStop(1, rgba(ACCENT.deepRgb, 0));
      ctx.fillStyle = knobCaustic;
      ctx.beginPath();
      ctx.arc(causticX, causticY, rKnob * 0.9, 0, Math.PI * 2);
      ctx.fill();
      ctx.restore();

      // Clipped smoked-glass body
      ctx.save();
      ctx.beginPath();
      ctx.arc(cx, cy, rKnob, 0, Math.PI * 2);
      ctx.clip();

      var bodyGrad = ctx.createLinearGradient(cx - rKnob, cy - rKnob, cx + rKnob, cy + rKnob);
      bodyGrad.addColorStop(0, '#222630');
      bodyGrad.addColorStop(0.55, '#151820');
      bodyGrad.addColorStop(1, '#0C0E14');
      ctx.fillStyle = bodyGrad;
      ctx.fillRect(cx - rKnob, cy - rKnob, rKnob * 2, rKnob * 2);

      // Refracted amber/vermilion light bleeding into the beveled edge
      var refX = cx + Math.cos(angleRad) * (rKnob * 0.72);
      var refY = cy + Math.sin(angleRad) * (rKnob * 0.72);
      var refGrad = ctx.createRadialGradient(refX, refY, 2, refX, refY, rKnob * 0.92);
      refGrad.addColorStop(0, rgba(ACCENT.lightRgb, 0.42));
      refGrad.addColorStop(0.5, rgba(ACCENT.midRgb, 0.16));
      refGrad.addColorStop(1, 'rgba(0, 0, 0, 0)');
      ctx.fillStyle = refGrad;
      ctx.fillRect(cx - rKnob, cy - rKnob, rKnob * 2, rKnob * 2);

      // Upper specular glass crescent
      var specGrad = ctx.createLinearGradient(cx, cy - rKnob, cx, cy - rKnob * 0.1);
      specGrad.addColorStop(0, 'rgba(255, 255, 255, 0.24)');
      specGrad.addColorStop(1, 'rgba(255, 255, 255, 0)');
      ctx.fillStyle = specGrad;
      ctx.beginPath();
      ctx.ellipse(cx, cy - rKnob * 0.44, rKnob * 0.72, rKnob * 0.40, 0, 0, Math.PI * 2);
      ctx.fill();

      // Recessed inner chamfer ring
      ctx.beginPath();
      ctx.arc(cx, cy, rKnob * 0.70, 0, Math.PI * 2);
      var innerRim = ctx.createLinearGradient(cx - rKnob, cy - rKnob, cx + rKnob, cy + rKnob);
      innerRim.addColorStop(0, 'rgba(255, 255, 255, 0.16)');
      innerRim.addColorStop(1, 'rgba(255, 255, 255, 0.04)');
      ctx.strokeStyle = innerRim;
      ctx.lineWidth = 1.1;
      ctx.stroke();
      ctx.restore();

      // Outer glass bezel ring
      ctx.beginPath();
      ctx.arc(cx, cy, rKnob, 0, Math.PI * 2);
      var outerRim = ctx.createLinearGradient(cx - rKnob, cy - rKnob, cx + rKnob, cy + rKnob);
      outerRim.addColorStop(0, 'rgba(255, 255, 255, 0.34)');
      outerRim.addColorStop(0.55, 'rgba(255, 255, 255, 0.12)');
      outerRim.addColorStop(1, rgba(ACCENT.midRgb, 0.38));
      ctx.strokeStyle = outerRim;
      ctx.lineWidth = 1.3;
      ctx.stroke();

      // Directional machined vermilion notch + luminous optical pip
      var n1 = rKnob * 0.42;
      var n2 = rKnob * 0.80;
      ctx.beginPath();
      ctx.moveTo(cx + Math.cos(angleRad) * n1, cy + Math.sin(angleRad) * n1);
      ctx.lineTo(cx + Math.cos(angleRad) * n2, cy + Math.sin(angleRad) * n2);
      ctx.strokeStyle = ACCENT.midHex;
      ctx.lineWidth = 2.5;
      ctx.lineCap = 'round';
      ctx.stroke();

      var pipX = cx + Math.cos(angleRad) * n2;
      var pipY = cy + Math.sin(angleRad) * n2;
      ctx.beginPath();
      ctx.arc(pipX, pipY, 3.4, 0, Math.PI * 2);
      ctx.fillStyle = ACCENT.lightHex;
      ctx.fill();
      ctx.beginPath();
      ctx.arc(pipX, pipY, 1.4, 0, Math.PI * 2);
      ctx.fillStyle = '#FFFFFF';
      ctx.fill();
    }

    function renderAll() {
      renderCurve();
      renderSlider();
      renderDial();
    }

    function tick(now) {
      rafId = 0;
      if (!isVisible || isDocHidden) { lastTs = 0; return; }
      var dt = lastTs ? Math.min(0.05, Math.max(0.001, (now - lastTs) / 1000)) : 0.016;
      lastTs = now;

      var busyA = stepCurve(dt);
      var busyB = stepSlider(dt);
      var busyC = stepDial(dt);
      renderAll();

      if (busyA || busyB || busyC) {
        rafId = requestAnimationFrame(tick);
      } else {
        lastTs = 0; // Strict 0fps idle sleep
      }
    }

    function requestTick() {
      if (!isVisible || isDocHidden) return;
      if (!rafId) rafId = requestAnimationFrame(tick);
    }

    if ('IntersectionObserver' in window) {
      var io = new IntersectionObserver(function (entries) {
        isVisible = Boolean(entries[0] && entries[0].isIntersecting);
        if (!isVisible && rafId) {
          cancelAnimationFrame(rafId);
          rafId = 0;
          lastTs = 0;
        } else if (isVisible) {
          renderAll();
        }
      }, { threshold: 0.01 });
      io.observe(root);
    }

    document.addEventListener('visibilitychange', function () {
      isDocHidden = document.hidden;
      if (isDocHidden && rafId) {
        cancelAnimationFrame(rafId);
        rafId = 0;
        lastTs = 0;
      } else if (!isDocHidden && isVisible) {
        renderAll();
      }
    });

    onThemeChange(function () { renderAll(); });
    onLangChange(function () {
      syncCurveReadout(curve.u, true);
      syncSliderReadout(slider.value, true);
      syncDialReadout(dial.angle, true);
      renderAll();
    });

    syncCurveReadout(curve.u, true);
    syncSliderReadout(slider.value, true);
    syncDialReadout(dial.angle, true);
    renderAll();
  }

  /* ==========================================================================
     7. HERO MACRO SHOWCASE FILM (WCAG 2.2.2 PAUSE/PLAY + OFFSCREEN PAUSE)
     ========================================================================== */
  function initHeroFilm() {
    var video = document.getElementById('hero-showcase-video');
    var toggleBtn = document.getElementById('hero-play-toggle');
    var iconPause = document.getElementById('hero-icon-pause');
    var iconPlay = document.getElementById('hero-icon-play');
    if (!video || !toggleBtn || !iconPause || !iconPlay) return;

    var userPaused = isReducedMotion();

    function syncUI() {
      var paused = video.paused;
      iconPause.toggleAttribute('hidden', paused);
      iconPlay.toggleAttribute('hidden', !paused);
      toggleBtn.setAttribute('aria-pressed', String(paused));
      toggleBtn.setAttribute(
        'aria-label',
        paused
          ? t('home.hero.playAria', 'Play showcase film')
          : t('home.hero.pauseAria', 'Pause showcase film')
      );
    }

    if (isReducedMotion()) {
      video.removeAttribute('autoplay');
      video.pause();
    }

    toggleBtn.addEventListener('click', function () {
      if (video.paused) {
        userPaused = false;
        video.play().catch(function () {});
      } else {
        userPaused = true;
        video.pause();
      }
      syncUI();
    });

    video.addEventListener('play', syncUI);
    video.addEventListener('pause', syncUI);
    onLangChange(syncUI);
    syncUI();

    if ('IntersectionObserver' in window) {
      var io = new IntersectionObserver(function (entries) {
        var entry = entries[0];
        if (!entry) return;
        if (!entry.isIntersecting) {
          video.pause();
        } else if (!userPaused) {
          video.play().catch(function () {});
        }
      }, { threshold: 0.1 });
      io.observe(video);
    }
  }

  /* ==========================================================================
     PUBLIC ENTRYPOINT
     ========================================================================== */
  var initialized = false;
  function initStudioEngines() {
    if (initialized) return;
    initialized = true;

    initHeroFilm();
    initParticleCards();
    initTactileInstruments();
    var lightbox = createLightboxController();
    initDesktopDeck(lightbox);
    initMobilePortal(lightbox);
    initDocsDrawer();
  }

  window.MusicoStudio = {
    init: initStudioEngines
  };

  if (document.readyState !== 'loading') {
    // Allow app.js to wire window.MusicoApp first if loaded right after
    Promise.resolve().then(initStudioEngines);
  } else {
    document.addEventListener('DOMContentLoaded', function () {
      Promise.resolve().then(initStudioEngines);
    });
  }
})();
