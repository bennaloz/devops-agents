// La scena: lo sfondo fisso (pre-disegnato una volta), il cielo che segue l'ora vera, la bacheca, le scrivanie e l'ambiente che si muove sempre.
// Qui si disegna soltanto: nessuna decisione. Gli id di card che compaiono (schermi, pile, cartelline) arrivano dal modello dei dati.
(function (U) {
  'use strict';
  var M = U.M;
  function R(c, x, y, w, h, tint) { c.fillStyle = tint; c.fillRect(Math.round(x), Math.round(y), w, h); }
  function lerp(a, b, k) { return a + (b - a) * k; }
  function hex(h) { return [parseInt(h.substr(1, 2), 16), parseInt(h.substr(3, 2), 16), parseInt(h.substr(5, 2), 16)]; }
  function mix(a, b, k) { var x = hex(a), y = hex(b); return 'rgb(' + Math.round(lerp(x[0], y[0], k)) + ',' + Math.round(lerp(x[1], y[1], k)) + ',' + Math.round(lerp(x[2], y[2], k)) + ')'; }
  // un generatore deterministico per le cose che devono restare uguali a ogni disegno (le assi del pavimento, le stelle)
  function seed(n) { var s = n; return function () { s = (s * 1664525 + 1013904223) % 4294967296; return s / 4294967296; }; }

  // ---- il cielo dalla finestra, secondo l'ora vera del giorno ---------------------------------------------------------------
  var SKY_COLORS = [[0, '#0a1030', '#18204a'], [5, '#141c46', '#3a3f7a'], [6.5, '#f08a5d', '#f9c784'], [8, '#6cb4ee', '#bfe4f7'], [12, '#4aa3e8', '#a9dcf5'],
    [17, '#5aa8e6', '#f7d9a0'], [19, '#e76f51', '#f4a261'], [20.5, '#2a2a5e', '#50407a'], [22, '#0a1030', '#18204a'], [24, '#0a1030', '#18204a']];
  function skyColors(time) {
    for (var i = 1; i < SKY_COLORS.length; i++) {
      if (time <= SKY_COLORS[i][0]) {
        var a = SKY_COLORS[i - 1], b = SKY_COLORS[i], k = (time - a[0]) / (b[0] - a[0]);
        return [mix(a[1], b[1], k), mix(a[2], b[2], k)];
      }
    }
    return [SKY_COLORS[0][1], SKY_COLORS[0][2]];
  }
  var FIN = { x: 10, y: 8, w: 64, h: 34 };
  var rs = seed(7), STARS = [];
  for (var starIndex = 0; starIndex < 14; starIndex++) STARS.push({ x: 2 + Math.floor(rs() * (FIN.w - 4)), y: 2 + Math.floor(rs() * (FIN.h - 12)), f: rs() * 6 });

  // ---- il meteo: inventato, ma secondo la stagione ----------------------------------------------------------------------------
  // Non e un dato (il tempo vero fuori non lo sappiamo): si sceglie a caso, con le probabilita della stagione, e resta uguale per
  // quattro ore, cosi non cambia a ogni ricarico della pagina e le finestre dell'ufficio e dell'open space mostrano lo stesso tempo.
  var WEATHER_ODDS = {
    inverno: [['sereno', 0.35], ['nuvoloso', 0.3], ['neve', 0.35]],
    primavera: [['sereno', 0.4], ['nuvoloso', 0.3], ['pioggia', 0.3]],
    estate: [['sereno', 0.65], ['nuvoloso', 0.2], ['temporale', 0.15]],
    autunno: [['sereno', 0.3], ['nuvoloso', 0.3], ['pioggia', 0.25], ['nebbia', 0.15]]
  };
  function weather(cal, time) {
    if (cal && cal.weather) return cal.weather;
    var tab = WEATHER_ODDS[cal && cal.season] || WEATHER_ODDS.estate;
    var day = Math.floor((Date.now() - new Date().getTimezoneOffset() * 60000) / 86400000);
    var r = seed(day * 7 + Math.floor(time / 4) + 1); r(); r();
    var x = r(), acc = 0;
    for (var i = 0; i < tab.length; i++) { acc += tab[i][1]; if (x < acc) return tab[i][0]; }
    return tab[0][0];
  }
  var COVERAGE = { sereno: 0, nuvoloso: 0.25, nebbia: 0.35, neve: 0.45, pioggia: 0.5, temporale: 0.65 };
  var CLOUD_COUNT = { sereno: 2, nuvoloso: 5, nebbia: 3, neve: 6, pioggia: 6, temporale: 7 };

  // Le nuvole: ognuna passa a una sua velocita; a ogni passaggio cambia quota, grandezza e forma, cosi non sembrano mai le stesse.
  // Niente stato da tenere: la forma di un passaggio dipende solo dal numero della nuvola e del passaggio.
  function clouds(c, F, t, timing, day) {
    var n = CLOUD_COUNT[timing] || 2, period = F.w + 40;
    var clear = timing === 'sereno' || timing === 'nuvoloso' ? (day ? '#ffffff' : '#7d86b8') : (day ? '#c3c8d2' : '#5a6080');
    var shadow = timing === 'temporale' ? (day ? '#8a909e' : '#3e4460') : (day ? '#dde3ec' : '#6a7298');
    for (var i = 0; i < n; i++) {
      var base = seed(i * 31 + 5); var v = 1 + base() * 2.5, off = base() * period;
      var pos = t * v + off, pass = Math.floor(pos / period), r = seed(i * 977 + pass * 131 + 3);
      var x = F.x + (pos % period) - 20, y = F.y + 1 + Math.floor(r() * F.h * 0.45), s = 0.7 + r() * 0.9, shape = Math.floor(r() * 3);
      var w = Math.round(14 * s);
      R(c, x, y + 3, w, 3, shadow); R(c, x + 1, y + 2, w - 2, 2, clear);
      R(c, x + 3, y, Math.round(7 * s), 3, clear);
      if (shape > 0) R(c, x + Math.round(8 * s), y + 1, Math.round(5 * s), 2, clear);
      if (shape > 1) R(c, x - 2, y + 3, 4, 2, clear);
    }
  }

  // F: il rettangolo della finestra (quella dell'ufficio se manca); cal: il calendario del modello, per il paesaggio e il meteo
  function sky(c, time, t, F, cal) {
    F = F || FIN;
    var timing = weather(cal, time), covered = COVERAGE[timing] || 0;
    var tint = skyColors(time);
    if (covered > 0) tint = [mixRgb(tint[0], 'rgb(120,128,140)', covered), mixRgb(tint[1], 'rgb(150,156,166)', covered)];
    var band = F.h / 6;
    for (var i = 0; i < 6; i++) R(c, F.x, F.y + i * band, F.w, Math.ceil(band), mixRgb(tint[0], tint[1], i / 5));
    var day = time >= 6.5 && time <= 19.5, night = time < 5.5 || time > 20.5, seesSelf = covered < 0.4;
    if (night && seesSelf) STARS.forEach(function (s) { if (Math.floor(t * 1.5 + s.f) % 3) R(c, F.x + s.x, F.y + s.y, 1, 1, '#ffffff'); });
    var arc = function (da, a) { var k = ((time - da + 24) % 24) / a; return { x: F.x + 6 + k * (F.w - 12), y: F.y + F.h - 6 - Math.sin(k * Math.PI) * (F.h - 14) }; };
    if (seesSelf) {
      if (day) { var p = arc(6.5, 13); R(c, p.x - 3, p.y - 3, 7, 7, '#ffe27a'); R(c, p.x - 4, p.y - 1, 9, 3, '#ffe27a'); R(c, p.x - 1, p.y - 4, 3, 9, '#ffe27a'); }
      else if (time > 19.5 || time < 6.5) { var q = arc(19.5, 11); R(c, q.x - 3, q.y - 3, 6, 6, '#f1f1e6'); R(c, q.x - 1, q.y - 3, 4, 6, mixRgb(tint[0], tint[1], 0.3)); }
    }
    c.save(); c.beginPath(); c.rect(F.x, F.y, F.w, F.h); c.clip();
    clouds(c, F, t, timing, day);
    c.restore();
    landscape(c, F, cal, time, t, timing);
  }
  function mixRgb(a, b, k) {
    var pa = a.match(/\d+/g).map(Number), pb = b.match(/\d+/g).map(Number);
    return 'rgb(' + Math.round(lerp(pa[0], pb[0], k)) + ',' + Math.round(lerp(pa[1], pb[1], k)) + ',' + Math.round(lerp(pa[2], pb[2], k)) + ')';
  }
  // quanto buio e dentro: 0 di giorno, fino a 0.34 di notte
  function dark(time) {
    if (time >= 8 && time <= 17.5) return 0;
    if (time > 17.5 && time < 20.5) return (time - 17.5) / 3 * 0.34;
    if (time >= 20.5 || time <= 5) return 0.34;
    if (time > 5 && time < 8) return (8 - time) / 3 * 0.34;
    return 0;
  }

  // ---- il paesaggio fuori dalle finestre: montagne in lontananza, un abete e una betulla, che cambiano con la stagione ----------
  // cal: il calendario del modello (stagione, festa); senza, la stagione resta l'estate (niente neve e niente foglie che cadono).
  // neve: la quota, in frazione del picco piu alto della catena, sopra cui c'e neve (oltre 1: niente neve)
  var SEASONS = {
    inverno: { neve: 0.3, lawn: '#eef3f7', lawn2: '#d8e2ea', leaves: null, density: 0 },
    primavera: { neve: 0.68, lawn: '#7cc46a', lawn2: '#68b058', leaves: ['#a6e07a', '#c4ef94'], density: 0.45 },
    estate: { neve: 2, lawn: '#5aa84a', lawn2: '#4a9440', leaves: ['#4f9e3a', '#6cbf4c'], density: 0.95 },
    autunno: { neve: 0.86, lawn: '#a8a050', lawn2: '#94883e', leaves: ['#e8b02a', '#d9822b', '#c0582a'], density: 0.8 }
  };
  // due catene: quella lontana, piu chiara, e quella vicina; x in frazione della finestra, a altezza in pixel, p pendenza
  var CHAINS = [
    { tint: '#a3b0ca', peaks: [{ x: 0.12, a: 15, p: 0.9 }, { x: 0.5, a: 18, p: 0.8 }, { x: 0.86, a: 14, p: 0.9 }] },
    { tint: '#76869f', peaks: [{ x: 0.3, a: 12, p: 1.1 }, { x: 0.7, a: 10, p: 1.2 }, { x: 1.02, a: 11, p: 1 }] }
  ];
  function landscape(c, F, cal, time, t, timing) {
    var st = SEASONS[cal && cal.season] || SEASONS.estate, inverno = st === SEASONS.inverno;
    var night = Math.min(1, dark(time) / 0.34) * 0.6, darken = function (h) { return night > 0 ? mix(h, '#141a36', night) : h; };
    var base = F.y + F.h - 3;
    c.save(); c.beginPath(); c.rect(F.x, F.y, F.w, F.h); c.clip();
    CHAINS.forEach(function (ca) {
      for (var x = 0; x < F.w; x++) {
        var h = 0;
        ca.peaks.forEach(function (p) { h = Math.max(h, p.a - Math.abs(((x / F.w + (F.shift || 0)) % 1) * F.w - p.x * F.w) * p.p); });
        if (h <= 0) continue;
        h = Math.round(h);
        var peak = Math.max(0, h - Math.round(ca.peaks.reduce(function (m, p) { return Math.max(m, p.a); }, 0) * st.neve));
        R(c, F.x + x, base - h, 1, h, darken(ca.tint));
        if (st.neve < 1 && peak > 0) R(c, F.x + x, base - h, 1, Math.min(h, peak + ((x * 7) % 3 === 0 ? 1 : 0)), darken(x % 5 ? '#f4f7fb' : '#dfe7f1'));
      }
    });
    R(c, F.x, base, F.w, 3, darken(st.lawn)); R(c, F.x, base, F.w, 1, darken(st.lawn2));
    // F.alberi: quali alberi si vedono da questa finestra (tutti e due se manca), cosi piu finestre affiancate non si ripetono
    if (!F.trees || F.trees.indexOf('betulla') >= 0) birch(c, F.x + Math.round(F.w * 0.27), base, st, inverno, t, darken);
    if (!F.trees || F.trees.indexOf('abete') >= 0) fir(c, F.x + Math.round(F.w * 0.72), base, inverno, darken);
    // quello che cade: la neve o la pioggia secondo il meteo, qualche foglia d'autunno; la nebbia velata sopra, i lampi nel temporale
    var r = seed(17);
    if (timing === 'neve') for (var i = 0; i < 14; i++) {
      var fx = r() * F.w, fy = (r() * F.h + t * (5 + r() * 3)) % F.h;
      R(c, F.x + Math.round(fx + Math.sin(t + i) * 1.5), F.y + Math.round(fy), 1, 1, '#ffffff');
    }
    if (timing === 'pioggia' || timing === 'temporale') for (var g = 0; g < (timing === 'temporale' ? 22 : 14); g++) {
      var gx = r() * (F.w + 8), gy = (r() * F.h + t * (38 + r() * 10)) % (F.h + 4);
      R(c, F.x + Math.round(gx - gy * 0.15), F.y + Math.round(gy) - 3, 1, 3, darken('#a9c4e8'));
    }
    if (st === SEASONS.autunno) for (var j = 0; j < 3; j++) {
      var lx = F.w * 0.27 - 6 + r() * 14 + Math.sin(t * 1.3 + j) * 3 + ((t * 2 + j * 5) % 12), ly = (F.h - 22 + (t * 4 + j * 7) % 22);
      R(c, F.x + Math.round(lx), F.y + Math.round(ly), 2, 1, st.leaves[j % st.leaves.length]);
    }
    if (timing === 'nebbia') { c.fillStyle = 'rgba(225,228,232,0.55)'; c.fillRect(F.x, F.y + Math.round(F.h * 0.35), F.w, F.h); c.fillStyle = 'rgba(225,228,232,0.3)'; c.fillRect(F.x, F.y, F.w, Math.round(F.h * 0.35)); }
    if (timing === 'temporale') {
      var phase = (t * 0.7) % 9;
      if (phase < 0.12 || (phase > 0.25 && phase < 0.32)) {
        c.fillStyle = 'rgba(255,255,255,0.55)'; c.fillRect(F.x, F.y, F.w, F.h);
        var lx0 = F.x + Math.round(F.w * (0.2 + (Math.floor(t * 0.7 / 9) * 0.37) % 0.6)), ly0 = F.y + 3;
        for (var z = 0; z < 5; z++) R(c, lx0 + (z % 2 ? 1 : -1) * (z > 2 ? 2 : 1), ly0 + z * 3, 1, 3, '#fff6a8');
      }
    }
    c.restore();
  }
  // la betulla: tronco bianco a macchie nere; la chioma va e viene con la stagione, d'inverno i rami spogli con un filo di neve
  function birch(c, x, base, st, inverno, t, darken) {
    var high = 19, cy = base - high + 6;
    R(c, x, base - high + 3, 2, high - 3, darken('#ecebe2'));
    for (var k = 0; k < 5; k++) R(c, x + (k % 2), base - 3 - k * 3, 1, 1, darken('#2a2a2a'));
    if (!st.leaves) {
      [[-1, -4, -3], [1, -6, 4], [-1, -9, -4], [1, -11, 3], [-1, -13, -2]].forEach(function (b) {
        for (var i = 1; i <= Math.abs(b[2]); i++) R(c, x + (b[0] < 0 ? -i : 1 + i), base + b[1] - Math.floor(i / 2) - 4, 1, 1, darken('#7a6a5a'));
        if (inverno) R(c, x + (b[0] < 0 ? -Math.abs(b[2]) : 1), base + b[1] - Math.floor(Math.abs(b[2]) / 2) - 5, Math.abs(b[2]), 1, darken('#ffffff'));
      });
      return;
    }
    var r = seed(29), dx = Math.round(Math.sin(t * 0.8) * 0.6);
    for (var yy = -6; yy <= 6; yy++) for (var xx = -6; xx <= 7; xx++) {
      var v = r(), sc = r();
      if ((xx - 0.5) * (xx - 0.5) / 42 + yy * yy / 40 > 1) continue;
      if (v > st.density) continue;
      R(c, x + xx + (yy < 0 ? dx : 0), cy + yy, 1, 1, darken(st.leaves[Math.floor(sc * st.leaves.length)]));
    }
  }
  // l'abete: verde tutto l'anno, a tre palchi; d'inverno la neve sopra ogni palco
  function fir(c, x, base, inverno, darken) {
    R(c, x, base - 3, 2, 3, darken('#5a3a22'));
    for (var i = 0; i < 3; i++) {
      var top = base - 21 + i * 5;
      for (var j = 0; j < 7; j++) {
        var half = Math.floor(j * 0.6) + i;
        R(c, x + 1 - half, top + j, half + 1, 1, darken('#2f6b3a')); R(c, x + 1, top + j, half + 1, 1, darken('#25552e'));
        if (inverno && (j === 0 || (j === 6 && i < 2))) { R(c, x + 1 - half, top + j, 2 * half + 1 - (j === 6 ? half : 0), 1, darken('#f4f7fb')); }
      }
    }
  }

  // Un uovo di Pasqua grande: la carta lucida (col, con il riflesso chiaro), raccolta in cima nel ciuffo con il fiocco (nastro).
  // x: centro, y: il fondo. Il riflesso brilla ogni tanto.
  function bigEgg(c, x, y, tint, bright, tape, t) {
    var high = 15;
    R(c, x - 5, y - 1, 11, 2, 'rgba(0,0,0,0.2)');
    for (var j = 0; j < high; j++) {
      var k = (j - high * 0.58) / (j < high * 0.58 ? high * 0.62 : high * 0.42);
      var half = Math.round(5.2 * Math.sqrt(Math.max(0, 1 - k * k)));
      if (half <= 0) continue;
      R(c, x - half, y - high + j, 2 * half + 1, 1, tint);
      if (j > 2 && j < high - 3) R(c, x - half + 1, y - high + j, 1, 1, bright);
    }
    R(c, x - 1, y - high + 3, 1, 3, '#ffffff');
    if (Math.floor(t * 0.8) % 4 === 0) R(c, x - 2, y - high + 4, 1, 1, '#ffffff');
    // il ciuffo di carta in cima e il fiocco
    R(c, x - 1, y - high - 2, 3, 2, bright); R(c, x - 2, y - high - 3, 1, 1, bright); R(c, x + 2, y - high - 3, 1, 1, bright); R(c, x, y - high - 4, 1, 2, bright);
    R(c, x - 3, y - high, 3, 2, tape); R(c, x + 1, y - high, 3, 2, tape); R(c, x, y - high, 1, 2, tape);
    R(c, x - 1, y - high + 2, 1, 2, tape); R(c, x + 1, y - high + 2, 1, 2, tape);
  }

  // ---- le decorazioni delle feste e dell'estate, dentro l'ufficio -------------------------------------------------------------------
  // Natale: il festone e le lucine, la ghirlanda, l'alberello con i regali al posto della pianta in basso; Pasqua: le bandierine, le uova e la colomba sul
  // davanzale e due uova grandi incartate; estate: il ventilatore sulla scrivania di Titolare. Restituisce true se l'alberello prende il posto della pianta.
  function decorations(c, cal, t) {
    var holiday = cal && cal.holiday, season = cal && cal.season;
    var LIGHTS = ['#ff4d4d', '#ffd166', '#4dc3ff', '#7cff8a'];
    if (holiday === 'natale') {
      for (var x = 4; x <= 80; x++) {
        var y = 2 + Math.round(Math.sin((x - 4) / 76 * Math.PI * 3) * 1.5 + 1.5);
        R(c, x, y, 1, 2, '#2e7d32');
        if (x % 6 === 0) R(c, x, y + 2, 1, 1, Math.floor(t * 2 + x / 6) % 3 ? LIGHTS[(x / 6) % LIGHTS.length] : '#3a3f55');
      }
      // le lucine lungo il bordo alto della bacheca
      for (var lx = 100; lx <= 232; lx += 5) R(c, lx, 1, 1, 1, Math.floor(t * 2.5 + lx / 5) % 4 ? LIGHTS[(lx / 5) % LIGHTS.length] : '#3a3f55');
      // la ghirlanda sul muro fra la bacheca e la stanza di Titolare, con il fiocco rosso
      var gx = 242, gy = 16;
      [[-2, -4], [-1, -4], [0, -4], [1, -4], [2, -4], [-3, -3], [3, -3], [-4, -2], [4, -2], [-4, -1], [4, -1], [-4, 0], [4, 0], [-4, 1], [4, 1], [-3, 2], [3, 2], [-2, 3], [2, 3],
        [-3, -2], [3, -2], [-3, -1], [3, -1], [-3, 0], [3, 0], [-3, 1], [3, 1], [-2, 2], [2, 2], [-2, -3], [2, -3]].forEach(function (p, k) {
        R(c, gx + p[0], gy + p[1], 1, 1, k % 7 === 3 ? '#d1495b' : (k % 2 ? '#2e7d32' : '#3c9440'));
      });
      R(c, gx - 2, gy + 3, 2, 2, '#d1495b'); R(c, gx + 1, gy + 3, 2, 2, '#d1495b'); R(c, gx, gy + 4, 1, 3, '#b3282d');
      // l'alberello: vaso, tre palchi, puntale e lucine
      var ax = 237, ab = 208;
      R(c, ax - 4, ab - 6, 9, 6, '#a8651f'); R(c, ax - 5, ab - 6, 11, 1, '#c47a2c');
      for (var i = 0; i < 3; i++) for (var j = 0; j < 7; j++) {
        var m = Math.floor(j * 0.8) + i, yy = ab - 30 + i * 6 + j;
        R(c, ax - m, yy, 2 * m + 1, 1, j % 3 ? '#2e7d32' : '#276b2b');
      }
      R(c, ax - 1, ab - 32, 3, 3, '#ffd166'); R(c, ax, ab - 33, 1, 5, '#ffd166');
      [[-2, -24], [2, -21], [-4, -16], [3, -13], [-5, -10], [5, -9], [0, -18], [-1, -11]].forEach(function (p, k) {
        R(c, ax + p[0], ab + p[1], 1, 1, Math.floor(t * 1.5 + k) % 3 ? LIGHTS[k % LIGHTS.length] : '#ffffff');
      });
      // i regali sotto l'albero, con il nastro
      [[ax - 13, 7, 6, '#d1495b', '#ffd166'], [ax + 6, 6, 5, '#2a7de1', '#ffffff'], [ax + 12, 4, 4, '#2a9d4e', '#ff8fab']].forEach(function (g) {
        var gx0 = g[0], side = g[1], high = g[2];
        R(c, gx0, ab - high, side, high, g[3]); R(c, gx0 + Math.floor(side / 2), ab - high, 1, high, g[4]); R(c, gx0, ab - high + Math.floor(high / 2), side, 1, g[4]);
        R(c, gx0 + Math.floor(side / 2) - 1, ab - high - 1, 1, 1, g[4]); R(c, gx0 + Math.floor(side / 2) + 1, ab - high - 1, 1, 1, g[4]);
      });
      return true;
    }
    if (holiday === 'pasqua') {
      // le bandierine color pastello sopra la finestra
      var PASTELS = ['#ff8fab', '#80deea', '#fff176', '#a5d6a7', '#ce93d8'];
      for (var bx = 4; bx <= 80; bx++) {
        var by = 2 + Math.round(Math.sin((bx - 4) / 76 * Math.PI * 3) * 1.5 + 1.5);
        R(c, bx, by, 1, 1, '#9a8a7a');
        if (bx % 6 === 1) { var pc = PASTELS[Math.floor(bx / 6) % PASTELS.length]; R(c, bx, by + 1, 4, 1, pc); R(c, bx + 1, by + 2, 2, 1, pc); R(c, bx + 1, by + 3, 1, 1, pc); }
      }
      // sul davanzale (y 43): la colomba e tre ovetti colorati
      var d = 44;
      R(c, 14, d - 4, 10, 4, '#c98a3c'); R(c, 15, d - 5, 8, 1, '#e0a85a'); R(c, 13, d - 3, 2, 2, '#c98a3c'); R(c, 23, d - 6, 3, 3, '#c98a3c');
      R(c, 16, d - 5, 1, 1, '#ffffff'); R(c, 19, d - 5, 1, 1, '#ffffff'); R(c, 21, d - 4, 1, 1, '#ffffff');
      [['#ff8fab', '#ffffff', 28], ['#80deea', '#ffd166', 33], ['#a5d6a7', '#ff8fab', 38]].forEach(function (u) {
        R(c, u[2], d - 4, 3, 4, u[0]); R(c, u[2] + 1, d - 5, 1, 1, u[0]); R(c, u[2], d - 2, 3, 1, u[1]);
      });
      // le due uova di Pasqua grandi, incartate nella carta lucida con il fiocco, ai lati della pianta in basso
      bigEgg(c, 222, 207, '#8e44ad', '#b07cc6', '#ffd166', t);
      bigEgg(c, 253, 207, '#e0457b', '#f07aa0', '#7fd6f0', t + 1.3);
    }
    if (season === 'estate') {
      // il ventilatore sulla scrivania di Titolare, a destra: le pale girano
      var vx = 301, vy = 65, phase = Math.floor(t * 8) % 2;
      R(c, vx, vy + 3, 1, 6, '#5a5f73'); R(c, vx - 2, vy + 8, 5, 1, '#5a5f73');
      R(c, vx - 3, vy - 3, 7, 7, '#8c929c'); R(c, vx - 2, vy - 2, 5, 5, '#e8ebf0');
      if (phase) { R(c, vx - 2, vy, 5, 1, '#7a8094'); R(c, vx, vy - 2, 1, 5, '#7a8094'); }
      else { for (var q = -1; q <= 1; q++) { R(c, vx + q, vy + q, 1, 1, '#7a8094'); R(c, vx + q, vy - q, 1, 1, '#7a8094'); } }
      R(c, vx, vy, 1, 1, '#d1495b');
    }
    return false;
  }
  U.decorations = decorations;

  // ---- lo sfondo fisso ---------------------------------------------------------------------------------------------------
  U.createBackground = function () {
    var cv = document.createElement('canvas'); cv.width = M.W; cv.height = M.H;
    var c = cv.getContext('2d');
    // pavimento a doghe
    var r = seed(3);
    for (var y = 56; y < M.H; y += 8) {
      var off = (Math.floor(y / 8) % 2) * 16;
      for (var x = 0; x < M.W; x += 32) R(c, x, y, 32, 8, ((x + y) / 8) % 2 ? '#c99d63' : '#c19659');
      for (var s = -off; s < M.W; s += 32) R(c, s, y, 1, 8, '#a97e48');
      R(c, 0, y + 7, M.W, 1, '#b48850');
      if (r() > 0.7) R(c, Math.floor(r() * M.W), y + 2, 2, 1, '#b08350');
    }
    // il muro in alto, a sinistra e in basso
    R(c, 0, 0, M.W, 50, '#e9dfc9'); R(c, 0, 50, M.W, 6, '#a07a4f'); R(c, 0, 50, M.W, 1, '#c29c6b'); R(c, 0, 55, M.W, 1, '#7b5b37');
    for (var wx = 0; wx < M.W; wx += 16) R(c, wx, 0, 1, 50, '#e1d6bd');
    R(c, 0, 56, 8, M.H - 56, '#d6c8a8'); R(c, 7, 56, 1, M.H - 56, '#a07a4f');
    R(c, 0, 208, M.W, 16, '#e9dfc9'); R(c, 0, 208, M.W, 3, '#a07a4f'); R(c, 0, 211, M.W, 1, '#7b5b37');
    for (var bx = 0; bx < M.W; bx += 16) R(c, bx, 212, 1, 12, '#e1d6bd');
    // la finestra: il buco da cui si vede il cielo, il telaio, le tende
    R(c, FIN.x - 2, FIN.y - 2, FIN.w + 4, FIN.h + 4, '#8a6a46');
    c.clearRect(FIN.x, FIN.y, FIN.w, FIN.h);
    R(c, FIN.x + FIN.w / 2 - 1, FIN.y, 2, FIN.h, '#8a6a46'); R(c, FIN.x, FIN.y + 16, FIN.w, 2, '#8a6a46');
    R(c, FIN.x - 4, FIN.y + FIN.h + 1, FIN.w + 8, 3, '#b08457');
    R(c, FIN.x, FIN.y, 7, FIN.h, '#c0576a'); R(c, FIN.x + FIN.w - 7, FIN.y, 7, FIN.h, '#c0576a');
    for (var tk = 0; tk < FIN.h; tk += 4) { R(c, FIN.x + 2, FIN.y + tk, 1, 3, '#a8445a'); R(c, FIN.x + FIN.w - 5, FIN.y + tk, 1, 3, '#a8445a'); }
    // l'orologio a muro
    R(c, 81, 8, 14, 14, '#6b4b2b'); R(c, 82, 7, 12, 16, '#6b4b2b'); R(c, 82, 9, 12, 12, '#f6f1e4'); R(c, 83, 8, 10, 14, '#f6f1e4');
    // la bacheca
    var B = M.noticeBoard;
    R(c, B.x - 2, B.y - 2, B.w + 4, B.h + 4, '#6b4b2b'); R(c, B.x, B.y, B.w, B.h, '#c79a5d');
    for (var gx = 0; gx < 5; gx++) for (var gy = 0; gy < 2; gy++) { var cx = boardCell(gx, gy); R(c, cx.x - 1, cx.y - 1, cx.w + 1, cx.h + 1, '#b08648'); R(c, cx.x, cx.y, cx.w, cx.h, '#d2a868'); }
    // la stanza di Titolare (vista in sezione): muro con la porta, pavimento, scaffale, tappeto
    var S = M.room;
    R(c, S.x + 4, 0, S.w - 4, 52, '#d3dcea'); R(c, S.x + 4, 52, S.w - 4, 4, '#7b8aa6');
    R(c, S.x + 4, 56, S.w - 4, 72, '#a9b7cf');
    for (var ry = 56; ry < 128; ry += 8) R(c, S.x + 4, ry, S.w - 4, 1, '#98a8c2');
    R(c, S.x - 4, 0, 8, M.door.y, '#a07a4f'); R(c, S.x - 4, M.door.y + M.door.h, 8, 128 - M.door.y - M.door.h, '#a07a4f');
    R(c, S.x + 4, 0, 2, 128, '#8a6a46'); R(c, S.x - 4, 126, S.w + 4, 2, '#7b5b37');
    R(c, S.x - 4, M.door.y - 3, 8, 3, '#6b4b2b'); R(c, S.x - 4, M.door.y + M.door.h, 8, 2, '#6b4b2b');
    R(c, S.x + 8, 94, 56, 30, '#5b7aa8'); R(c, S.x + 9, 95, 54, 28, '#6a8bbd');
    R(c, S.x + 8, 8, 24, 38, '#7a5530');
    for (var sh = 0; sh < 4; sh++) {
      R(c, S.x + 9, 10 + sh * 9, 22, 1, '#a07a4f');
      var rb = seed(40 + sh), bk = ['#c0392b', '#2e86c1', '#27ae60', '#f1c40f', '#8e44ad', '#e67e22'];
      for (var b = 0; b < 7; b++) R(c, S.x + 9 + b * 3, 3 + sh * 9 + 4 - Math.floor(rb() * 3), 2, 5 + Math.floor(rb() * 3), bk[Math.floor(rb() * bk.length)]);
    }
    // le scrivanie e le sedie
    for (var i = 0; i < M.MAX_DESKS; i++) {
      var d = M.desk(i);
      R(c, d.sitting.x - 6, d.sitting.y - 11, 12, 6, '#454a60'); R(c, d.sitting.x - 6, d.sitting.y - 6, 12, 7, '#555b75'); R(c, d.sitting.x - 5, d.sitting.y + 1, 10, 1, '#2b2e3c');
      R(c, d.x, d.y, d.w, d.h, '#b78552'); R(c, d.x, d.y, d.w, 1, '#d09b66'); R(c, d.x, d.y + d.h, d.w, 3, '#8c6540');
      R(c, d.x + 2, d.y + d.h + 3, 2, 3, '#6b4b2b'); R(c, d.x + d.w - 4, d.y + d.h + 3, 2, 3, '#6b4b2b');
      R(c, d.x + 7, d.y + 6, 14, 4, '#2f3140'); R(c, d.x + 8, d.y + 7, 12, 1, '#454a60');
    }
    R(c, 270, 74, 36, 12, '#a87848'); R(c, 270, 74, 36, 1, '#c79a5d'); R(c, 270, 86, 36, 3, '#7b5b37');
    R(c, 285, 98, 12, 6, '#3a4660'); R(c, 285, 104, 12, 7, '#46557a');
    // il divano e il tappeto
    R(c, 8, 168, 64, 40, '#8aa88a'); R(c, 8, 168, 64, 1, '#759475'); R(c, 8, 207, 64, 1, '#759475');
    R(c, 14, 174, 48, 10, '#7a4f6d'); R(c, 14, 184, 48, 14, '#9a6a8a'); R(c, 14, 184, 48, 1, '#7a4f6d');
    R(c, 14, 176, 5, 22, '#6a4160'); R(c, 57, 176, 5, 22, '#6a4160'); R(c, 38, 185, 1, 12, '#7a4f6d');
    // l'angolo del caffe: un bancone di legno con sopra una macchina da espresso (corpo cromato, frontale rosso, manometro, braccio
    // del filtro, tazzina sotto l'erogatore, tazzine che scaldano sul tetto) e un'insegna CAFFE, cosi si riconosce a colpo d'occhio
    R(c, 290, 134, 24, 9, '#3b2a1a'); R(c, 291, 135, 22, 7, '#f6f1e4'); U.text(c, 'CAFFE', 293, 136, '#8a4b1f');
    R(c, 301, 143, 2, 3, '#3b2a1a');
    R(c, 289, 161, 24, 15, '#7b5232'); R(c, 289, 160, 24, 2, '#b07a4a'); R(c, 289, 175, 24, 1, '#4e321d');
    R(c, 291, 164, 9, 9, '#6b4529'); R(c, 302, 164, 9, 9, '#6b4529'); R(c, 297, 168, 2, 1, '#c9a26b'); R(c, 303, 168, 2, 1, '#c9a26b');
    R(c, 292, 147, 18, 13, '#8c929c'); R(c, 293, 147, 16, 12, '#d6dbe2'); R(c, 293, 147, 16, 1, '#f4f6f9');
    R(c, 294, 150, 14, 4, '#c0392b'); R(c, 294, 150, 14, 1, '#e05a4b');
    R(c, 295, 151, 3, 2, '#f4f6f9'); R(c, 296, 151, 1, 1, '#1d1b2b'); R(c, 305, 151, 2, 2, '#5fe08a');
    R(c, 299, 154, 4, 2, '#4a4f63'); R(c, 302, 155, 6, 1, '#2b2d3a'); R(c, 307, 154, 2, 2, '#2b2d3a');
    R(c, 298, 157, 6, 3, '#4a4f63'); R(c, 299, 156, 4, 1, '#f4f6f9');
    R(c, 299, 158, 4, 2, '#ffffff'); R(c, 303, 158, 1, 1, '#ffffff');
    R(c, 294, 145, 3, 2, '#ffffff'); R(c, 298, 145, 3, 2, '#ffffff'); R(c, 302, 145, 3, 2, '#ffffff'); R(c, 292, 146, 18, 1, '#8c929c');
    R(c, 310, 157, 3, 3, '#ffffff'); R(c, 310, 158, 1, 1, '#6b4226');
    // la macchina da gioco
    R(c, 262, 148, 20, 28, '#3a4aa8'); R(c, 262, 148, 20, 6, '#e63946'); R(c, 265, 156, 14, 11, '#0f1428'); R(c, 264, 168, 16, 7, '#2c3a8a');
    R(c, 267, 170, 2, 2, '#ffd166'); R(c, 272, 170, 2, 2, '#ef476f'); R(c, 276, 170, 2, 2, '#06d6a0');
    // l'acquario
    R(c, 96, 188, 36, 14, '#bfe4f7'); R(c, 97, 189, 34, 12, '#5fb7d9'); R(c, 97, 198, 34, 3, '#e8d8a0'); R(c, 96, 202, 36, 6, '#6b4b2b'); R(c, 98, 208, 3, 0, '#6b4b2b');
    R(c, 100, 193, 2, 5, '#2d9a5a'); R(c, 118, 191, 2, 7, '#2d9a5a'); R(c, 122, 194, 2, 4, '#3dba70');
    // il refrigeratore dell'acqua
    R(c, 146, 130, 12, 22, '#dfe6ee'); R(c, 148, 124, 8, 8, '#8fd0f0'); R(c, 148, 124, 8, 1, '#bfe4f7'); R(c, 148, 142, 3, 2, '#d1495b'); R(c, 153, 142, 3, 2, '#4a90d9');
    // il tavolo dei portatili contro il muro a sinistra, con gli sgabelli
    var T = M.table;
    R(c, T.x, T.y, T.w, T.h, '#a87848'); R(c, T.x, T.y, T.w, 1, '#c79a5d'); R(c, T.x + T.w - 1, T.y, 1, T.h, '#8c6540'); R(c, T.x, T.y + T.h, T.w, 3, '#7b5b37');
    R(c, T.x + 2, T.y + T.h + 3, 2, 2, '#6b4b2b'); R(c, T.x + T.w - 4, T.y + T.h + 3, 2, 2, '#6b4b2b');
    for (var ps = 0; ps < M.TABLE_SEATS; ps++) { var pt = M.tableSlot(ps); R(c, pt.x - 3, pt.y - 5, 7, 4, '#555b75'); R(c, pt.x - 2, pt.y - 1, 1, 2, '#2b2e3c'); R(c, pt.x + 2, pt.y - 1, 1, 2, '#2b2e3c'); }
    // la porta verso l'open space, nel muro a sinistra, con lo zerbino
    var PO = M.openSpaceDoor;
    R(c, PO.x, PO.y - 2, PO.w, PO.h + 4, '#6b4b2b'); R(c, PO.x + 1, PO.y, PO.w - 2, PO.h, '#3a2a1a'); R(c, PO.x + 2, PO.y + 1, 3, PO.h - 2, '#8a6a46');
    R(c, PO.x + 4, PO.y + 8, 1, 1, '#f2d34f'); R(c, PO.x + 8, PO.y + 3, 9, 10, '#7a6a5a'); R(c, PO.x + 9, PO.y + 4, 7, 8, '#8f7f6f');
    // la stazione di ricarica dello smistatore
    R(c, 8, 134, 20, 20, '#8a8fa3'); R(c, 10, 136, 16, 16, '#6c7186'); R(c, 12, 140, 12, 8, '#4a4f63'); R(c, 8, 154, 20, 1, '#555a6e');
    return cv;
  };

  function boardCell(gx, gy) {
    var B = M.noticeBoard, w = 26, h = 18;
    return { x: B.x + 2 + gx * (w + 1), y: B.y + 2 + gy * (h + 2), w: w, h: h };
  }

  // ---- le parti che cambiano ---------------------------------------------------------------------------------------------------
  var NOTE_COLORS = ['#fff176', '#ff8fab', '#80deea', '#a5d6a7', '#ffcc80'];
  function noticeBoard(c, board) {
    var B = M.noticeBoard;
    for (var k = 0; k < 10; k++) {
      var cel = boardCell(k % 5, Math.floor(k / 5));
      var tint = board ? board[k] : null;
      if (!tint) { if (board) continue; U.text(c, '?', cel.x + 1, cel.y + 1, '#6b4b2b'); continue; }
      U.text(c, tint.abbreviation, cel.x + 1, cel.y + 1, '#3b2a1a');
      var n = String(tint.count);
      U.text(c, n, cel.x + cel.w - U.textWidth(n) - 1, cel.y + 1, tint.count > 0 ? '#b3282d' : '#8a6a46');
      var visible = Math.min(tint.count, 18);
      for (var f = 0; f < visible; f++) {
        var fx = cel.x + 1 + (f % 6) * 4, fy = cel.y + 8 + Math.floor(f / 6) * 3;
        R(c, fx, fy, 3, 2, NOTE_COLORS[(k + f) % NOTE_COLORS.length]);
      }
    }
  }

  function clock(c, data) {
    var h = data.getHours() % 12 + data.getMinutes() / 60, m = data.getMinutes() + data.getSeconds() / 60, s = data.getSeconds();
    var cx = 88, cy = 15;
    R(c, cx, cy - 5, 1, 1, '#6b4b2b'); R(c, cx, cy + 5, 1, 1, '#6b4b2b'); R(c, cx - 5, cy, 1, 1, '#6b4b2b'); R(c, cx + 5, cy, 1, 1, '#6b4b2b');
    function hand(ang, len, tint) { for (var i = 0; i <= len; i++) R(c, cx + Math.round(Math.sin(ang) * i), cy - Math.round(Math.cos(ang) * i), 1, 1, tint); }
    hand(h / 12 * Math.PI * 2, 3, '#1d1b2b'); hand(m / 60 * Math.PI * 2, 4, '#1d1b2b'); hand(s / 60 * Math.PI * 2, 5, '#d1495b');
  }

  function aquarium(c, t) {
    for (var i = 0; i < 3; i++) {
      var v = 6 + i * 3, dir = i % 2 ? -1 : 1, span = 30, x = ((t * v * dir) % span + span) % span;
      var fx = 98 + x, fy = 192 + i * 2 + Math.round(Math.sin(t * 1.5 + i) * 1);
      R(c, fx, fy, 3, 2, ['#ff8a5c', '#ffd166', '#ef476f'][i]); R(c, fx - dir, fy, 1, 2, ['#ff8a5c', '#ffd166', '#ef476f'][i]);
    }
    if (Math.floor(t * 2) % 3 === 0) R(c, 126, 195 - Math.floor((t * 6) % 6), 1, 1, '#ffffff');
  }

  // il vapore sale sempre dalla tazzina sotto l'erogatore; quando qualcuno prende il caffe scende il filo di caffe e la spia lampeggia
  function coffeeSteam(c, t, active) {
    for (var i = 0; i < 3; i++) {
      var k = (t * 0.8 + i / 3) % 1;
      R(c, 300 + i + Math.round(Math.sin(t * 3 + i) * 1), 156 - Math.round(k * 10), 1, 2, 'rgba(255,255,255,' + (0.7 * (1 - k)).toFixed(2) + ')');
    }
    if (active) {
      if (Math.floor(t * 6) % 2) R(c, 301, 157, 1, 1, '#6b4226');
      R(c, 300, 158, 2, 1, '#6b4226');
      R(c, 305, 151, 2, 2, Math.floor(t * 3) % 2 ? '#ffd166' : '#5fe08a');
    }
  }

  function gameMachine(c, t, active) {
    var tint = active ? ['#ffd166', '#06d6a0', '#ef476f', '#4cc9f0'][Math.floor(t * 6) % 4] : '#1f3a6a';
    R(c, 267, 158 + Math.floor(t * 3) % 6, 3, 2, tint); R(c, 272 + Math.floor(t * 4) % 5, 160, 3, 3, active ? '#ffffff' : '#35507a');
    if (!active && Math.floor(t * 1.5) % 2) U.text(c, 'PLAY', 266, 162, '#3d5f9a');
  }

  function plants(c, t, withoutFloorplan) {
    function floorplan(x, y) {
      R(c, x, y + 8, 10, 8, '#a8651f'); R(c, x - 1, y + 8, 12, 2, '#c47a2c');
      var s = Math.round(Math.sin(t * 1.4 + x));
      R(c, x + 1 + s, y + 1, 3, 8, '#2d9a5a'); R(c, x + 6 - s, y, 3, 9, '#3dba70'); R(c, x + 3, y - 3 + s, 3, 9, '#2d9a5a'); R(c, x - 1, y + 3, 3, 5, '#3dba70'); R(c, x + 8, y + 3, 3, 5, '#2d9a5a');
    }
    floorplan(66, 50); if (!withoutFloorplan) floorplan(232, 194);
    R(c, 306, 54, 10, 8, '#a8651f'); R(c, 307 + Math.round(Math.sin(t * 1.2)), 46, 3, 9, '#3dba70'); R(c, 311, 44, 3, 11, '#2d9a5a');
  }

  function screen(c, i, p, t) {
    var d = M.desk(i), m = d.monitor;
    R(c, m.x, m.y, m.w, m.h, '#2f3140'); R(c, m.x + 9, m.y + m.h, 4, 2, '#2f3140'); R(c, m.x + 6, m.y + m.h + 1, 10, 1, '#454a60');
    var sx = m.x + 1, sy = m.y + 1, sw = m.w - 2, sh = m.h - 2;
    if (p && p.session) {
      R(c, sx, sy, sw, sh, '#0c2a22');
      var id = '#' + p.session.id;
      U.text(c, id, sx + 1, sy + 1, '#eafff6');
      var r = Math.floor(t * 2.5);
      for (var l = 0; l < 2; l++) {
        var len = 5 + ((r + l * 7 + i * 3) * 7) % 12;
        R(c, sx + 1, sy + 8 + l * 2, len, 1, l ? '#35c98a' : '#4df0a0');
      }
      if (Math.floor(t * 2) % 2) R(c, sx + 1 + ((r * 7) % 12) + 6, sy + 8, 1, 1, '#ffffff');
      // la tastiera lampeggia
      R(c, d.x + 7 + ((r * 5) % 12), d.y + 6, 2, 1, '#7ee8b0');
    } else {
      R(c, sx, sy, sw, sh, '#10131f');
      // salvaschermo: un quadratino che rimbalza piano
      var px = Math.abs(((t * 4 + i * 5) % (2 * (sw - 3))) - (sw - 3)), py = Math.abs(((t * 2.5 + i * 3) % (2 * (sh - 3))) - (sh - 3));
      R(c, sx + px, sy + py, 3, 3, ['#4a90d9', '#7a4fd1', '#2a9d8f', '#e76f51', '#e9c46a'][i % 5]);
    }
  }

  function stack(c, x, y, n, color) {
    var vis = Math.min(n, 10);
    for (var k = 0; k < vis; k++) R(c, x + (k % 2), y - k, 6, 1, k % 2 ? '#e4dcc4' : '#fffdf5');
    if (vis > 0) R(c, x + 4, y - vis + 1, 2, 1, color || '#d1495b');
    if (n > 0) {
      var s = String(n);
      U.label(c, s, x + 3, y - vis - 7, n > 10 ? '#ffd166' : '#ffffff');
    }
  }

  U.piles = { stack: stack };

  // I portatili sul tavolo: acceso con l'id della sessione sullo schermo (in piccolo, una riga) se qualcuno ci lavora, spento se no.
  function portable(c, G, t) {
    var busy = {};
    (G.colleagues || []).forEach(function (k) { if (k.seat >= 0 && k.sitting) busy[k.seat] = k; });
    for (var i = 0; i < M.TABLE_SEATS; i++) {
      var p = M.tableSlot(i), x = M.table.x + 3, y = p.y - 13;
      var k = busy[i];
      R(c, x, y + 6, 9, 3, '#9aa0ab'); R(c, x + 1, y + 7, 7, 1, '#6c7280');
      R(c, x, y, 2, 8, '#2f3140');
      R(c, x + 1, y + 1, 1, 6, k ? (Math.floor(t * 3 + i) % 4 ? '#4df0a0' : '#35c98a') : '#10131f');
      if (k) R(c, x + 3 + Math.floor(t * 7 + i) % 5, y + 7, 1, 1, '#7ee8b0');
    }
  }
  U.portable = portable;

  // Tutto cio che sta sotto i personaggi. G: modello, t (secondi di gioco), ora (Date), drops (cartelline appena posate).
  U.drawBottom = function (c, background, G) {
    var data = G.time, time = data.getHours() + data.getMinutes() / 60, t = G.t, cal = G.model ? G.model.calendar : null;
    c.clearRect(0, 0, M.W, M.H);
    sky(c, time, t, null, cal);
    c.drawImage(background, 0, 0);
    noticeBoard(c, G.model ? G.model.board : null);
    clock(c, data);
    aquarium(c, t);
    plants(c, t, decorations(c, cal, t));
    coffeeSteam(c, t, G.coffeeUse);
    gameMachine(c, t, G.gameUse);
    // il refrigeratore: ogni tanto una bolla
    if (Math.floor(t * 1.1) % 4 === 0) R(c, 151, 128 + Math.floor((t * 5) % 5), 1, 1, '#ffffff');
    var P = G.model ? G.model.characters : [];
    for (var i = 0; i < M.MAX_DESKS; i++) {
      var p = P[i];
      screen(c, i, p, t);
      var d = M.desk(i);
      if (p && p.totalQueue > 0) stack(c, d.stack.x, d.stack.y, p.totalQueue, null);
    }
    portable(c, G, t);
    // le cartelline posate da poco sulle scrivanie
    (G.drops || []).forEach(function (dr) {
      var d = M.desk(dr.desk);
      U.folder(c, d.support.x + 5, d.support.y - 1, dr.direction);
      if (Math.floor(G.t * 2) % 2 || dr.direction !== 'indietro') U.label(c, '#' + dr.id, d.x + 14, d.y - 22, dr.direction === 'indietro' ? '#ff9aa8' : '#9affc0');
    });
    // la stazione dello smistatore
    U.label(c, 'SMIST', 18, 157, '#ffffff');
    // la stanza di Titolare: le voci "da fare tu" sono fogli sulla sua scrivania, tanti quanti sono
    var n = G.model ? G.model.forYouToDo.length : 0, S = M.room;
    var vis = Math.min(n, 16);
    for (var k = 0; k < vis; k++) R(c, M.titolareStack.x - 10 + (k % 2), M.titolareStack.y - 4 - k, 12, 1, k % 2 ? '#e4dcc4' : '#fffdf5');
    if (vis > 0) R(c, M.titolareStack.x - 1, M.titolareStack.y - 3 - vis, 3, 1, '#d1495b');
    R(c, S.x + 8, 56, 34, 14, '#2f3140'); R(c, S.x + 9, 57, 32, 12, '#10131f');
    if (G.model && G.model.adoError) U.text(c, 'ADO?', S.x + 11, 60, '#ff9aa8');
    else U.text(c, 'LEGGE ' + (Math.floor(t) % 2 ? '.' : ' '), S.x + 11, 60, '#9ad1ff');
    // la targa sopra: DA FARE TU e il numero grande
    R(c, S.x + 36, 6, 28, 22, '#3a3f55'); R(c, S.x + 37, 7, 26, 20, '#f6f1e4');
    U.text(c, 'DA FARE', S.x + 39, 9, '#1d1b2b'); U.text(c, 'TU', S.x + 39, 16, '#1d1b2b');
    var ns = String(n);
    U.text(c, ns, S.x + 62 - U.textWidth(ns, 2) - 1, 14, n > 0 ? '#d1495b' : '#2a9d4e', 2);
  };

  // Sopra tutto: il buio della sera, che segue l'ora vera.
  U.drawVeil = function (c, G) {
    var data = G.time, time = data.getHours() + data.getMinutes() / 60, b = dark(time);
    if (b > 0) { c.fillStyle = 'rgba(16,24,70,' + b.toFixed(3) + ')'; c.fillRect(0, 0, M.W, M.H); }
  };

  U.skyColors = skyColors;
  U.sky = sky;
  U.dark = dark;
  U.boardCell = boardCell;
})(U);
