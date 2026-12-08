// L'open space: la seconda stanza, oltre la porta in basso a sinistra dell'ufficio. Ci lavorano le sessioni che non trovano posto al
// tavolo dei portatili (G.openSpace, deciso dal cervello sul dato vero): una persona per sessione, al suo banco, con l'id della card.
// Chi arriva entra dalla porta e cammina fino al banco; a sessione finita (o se si libera un posto al tavolo dell'ufficio) si alza ed
// esce. I percorsi sono a tratti dritti lungo i corridoi, che passano sempre fuori dai banchi.
(function (U) {
  'use strict';
  var M = U.M;
  function R(c, x, y, w, h, tint) { c.fillStyle = tint; c.fillRect(Math.round(x), Math.round(y), w, h); }
  var VEL = 30;
  var OS = {};

  // tre file di banchi; si siede sul lato sotto il banco, guardando il banco (di schiena). Sotto ogni fila corre il suo corridoio, e a
  // sinistra un corridoio verticale li unisce tutti alla porta.
  var FILE = [{ y: 58 }, { y: 104 }, { y: 150 }];
  var PER_ROW = 11, X0 = 44, SEAT_SPACING = 24, BENCH_HEIGHT = 9;
  OS.SEATS = FILE.length * PER_ROW;
  OS.door = { x: 0, y: 128, w: 8, h: 18 };
  OS.entrance = { x: 14, y: 137 };
  OS.seat = function (i) {
    var f = Math.floor(i / PER_ROW), k = i % PER_ROW, b = FILE[f];
    return { x: X0 + k * SEAT_SPACING, y: b.y + BENCH_HEIGHT + 17, corridor: b.y + BENCH_HEIGHT + 27, lineup: f };
  };
  function path(da, a) {
    // dalla porta: su per il corridoio di sinistra fino al corridoio della fila, lungo il corridoio, poi su al banco
    var p = OS.seat(a);
    return [{ x: OS.entrance.x, y: p.corridor }, { x: p.x, y: p.corridor }, { x: p.x, y: p.y }];
  }
  function exitPath(e) {
    var p = OS.seat(e.seat);
    return [{ x: p.x, y: p.corridor }, { x: OS.entrance.x, y: p.corridor }, { x: OS.entrance.x, y: OS.entrance.y }];
  }

  // ---- il dato: chi lavora nell'open space ------------------------------------------------------------------------------------------
  OS.update = function (G, sessions, first) {
    G.osPeople = G.osPeople || [];
    var wanted = {}; (sessions || []).forEach(function (s) { wanted[s.role + '#' + s.id] = s; });
    G.osPeople.forEach(function (e) {
      if (wanted[e.key]) { e.session = wanted[e.key]; return; }
      if (e.state === 'esce') return;
      e.state = 'esce'; e.sitting = false; e.hold = 0; e.path = exitPath(e);
    });
    var busy = {}, present = {};
    G.osPeople.forEach(function (e) { if (e.state !== 'esce') { busy[e.seat] = true; present[e.key] = true; } });
    var enter = 0;
    (sessions || []).forEach(function (s) {
      var key = s.role + '#' + s.id;
      if (present[key]) return;
      var sv = G.saved && G.saved.osPeople ? G.saved.osPeople.filter(function (x) { return x.key === key; })[0] : null;
      var seat = sv && !busy[sv.seat] ? sv.seat : -1;
      for (var i = 0; seat < 0 && i < OS.SEATS; i++) if (!busy[i]) seat = i;
      if (seat < 0) return;   // oltre i posti dell'open space: si contano, non si disegnano
      busy[seat] = true;
      var p = OS.seat(seat), immediately = G.reduced || first || !!sv;
      var e = { key: key, role: s.role, session: s, style: U.style(s.role), seat: seat, t: G.rnd() * 10, stepT: 0, step: 0, dir: 'u' };
      if (immediately) { e.x = p.x; e.y = p.y; e.state = 'siede'; e.sitting = true; e.path = []; e.hold = 0; }
      else { e.x = OS.entrance.x; e.y = OS.entrance.y; e.state = 'entra'; e.sitting = false; e.path = path(null, seat); e.hold = 1.2 + 1.8 * enter++; }
      G.osPeople.push(e);
    });
    G.osOverflow = Math.max(0, (sessions || []).length - G.osPeople.filter(function (e) { return e.state !== 'esce'; }).length);
  };

  OS.step = function (G, dt) {
    (G.osPeople || []).forEach(function (e) {
      e.t += dt;
      if (e.hold > 0) { e.hold -= dt; return; }
      var tgt = e.path[0];
      if (!tgt) {
        e.walk = false;
        if (e.state === 'entra') { e.state = 'siede'; e.sitting = true; e.dir = 'u'; }
        else if (e.state === 'esce') e.via = true;
        return;
      }
      var dx = tgt.x - e.x, dy = tgt.y - e.y, d = Math.sqrt(dx * dx + dy * dy), s = VEL * dt;
      if (d <= s) { e.x = tgt.x; e.y = tgt.y; e.path.shift(); } else { e.x += dx / d * s; e.y += dy / d * s; }
      if (d > 0.01) e.dir = Math.abs(dx) > Math.abs(dy) ? (dx > 0 ? 'r' : 'l') : (dy > 0 ? 'd' : 'u');
      e.walk = true; e.stepT += dt; e.step = Math.floor(e.stepT * 7) % 4;
    });
    if (G.osPeople) G.osPeople = G.osPeople.filter(function (e) { return !e.via; });
  };

  OS.save = function (G) {
    return (G.osPeople || []).filter(function (e) { return e.state !== 'esce'; }).map(function (e) { return { key: e.key, seat: e.seat }; });
  };

  // ---- il disegno ---------------------------------------------------------------------------------------------------------------------
  // lo stesso paesaggio dell'ufficio, visto da tre finestre: le montagne proseguono (scosta) e gli alberi non si ripetono
  var WINDOWS = [{ x: 40, y: 8, w: 56, h: 30, shift: 0.15, trees: ['abete'] }, { x: 132, y: 8, w: 56, h: 30, shift: 0.45, trees: [] },
    { x: 224, y: 8, w: 56, h: 30, shift: 0.75, trees: ['betulla'] }];
  var background = null;
  function createBackground() {
    var cv = document.createElement('canvas'); cv.width = M.W; cv.height = M.H;
    var c = cv.getContext('2d');
    // moquette a quadrotte
    for (var y = 48; y < M.H; y += 16) for (var x = 0; x < M.W; x += 16) R(c, x, y, 16, 16, ((x + y) / 16) % 2 ? '#7c8aa0' : '#76849a');
    for (var y2 = 48; y2 < M.H; y2 += 16) R(c, 0, y2, M.W, 1, '#6c7a90');
    // muro in alto con le finestre, a sinistra, in basso
    R(c, 0, 0, M.W, 46, '#e4e8ee'); R(c, 0, 46, M.W, 4, '#9aa6b8'); R(c, 0, 50, M.W, 1, '#7a869a');
    WINDOWS.forEach(function (f) {
      R(c, f.x - 2, f.y - 2, f.w + 4, f.h + 4, '#5a6478'); c.clearRect(f.x, f.y, f.w, f.h);
      R(c, f.x + f.w / 2 - 1, f.y, 2, f.h, '#5a6478'); R(c, f.x, f.y + 13, f.w, 2, '#5a6478'); R(c, f.x - 3, f.y + f.h + 2, f.w + 6, 2, '#9aa6b8');
    });
    R(c, 0, 48, 8, M.H - 48, '#cfd5de'); R(c, 7, 48, 1, M.H - 48, '#9aa6b8');
    R(c, 0, 208, M.W, 16, '#e4e8ee'); R(c, 0, 208, M.W, 3, '#9aa6b8');
    // la porta verso l'ufficio, con lo zerbino
    var P = OS.door;
    R(c, P.x, P.y - 2, P.w, P.h + 4, '#6b4b2b'); R(c, P.x + 1, P.y, P.w - 2, P.h, '#3a2a1a'); R(c, P.x + 2, P.y + 1, 3, P.h - 2, '#8a6a46'); R(c, P.x + 4, P.y + 9, 1, 1, '#f2d34f');
    R(c, P.x + 8, P.y + 3, 9, 12, '#5a5048');
    // i banchi bianchi lunghi, con le sedie
    FILE.forEach(function (b) {
      var x0 = X0 - 14, w = PER_ROW * SEAT_SPACING + 4;
      R(c, x0, b.y, w, BENCH_HEIGHT, '#f1f2f4'); R(c, x0, b.y, w, 1, '#ffffff'); R(c, x0, b.y + BENCH_HEIGHT, w, 3, '#b8bfca');
      R(c, x0 + 2, b.y + BENCH_HEIGHT + 3, 2, 3, '#8a93a3'); R(c, x0 + w - 4, b.y + BENCH_HEIGHT + 3, 2, 3, '#8a93a3');
      for (var k = 0; k < PER_ROW; k++) { var sx = X0 + k * SEAT_SPACING; R(c, sx - 5, b.y + BENCH_HEIGHT + 10, 10, 5, '#3f4a63'); R(c, sx - 5, b.y + BENCH_HEIGHT + 15, 10, 4, '#4c5877'); }
    });
    return cv;
  }
  function floorplan(c, x, y, t) {
    R(c, x, y + 8, 10, 8, '#a8651f'); R(c, x - 1, y + 8, 12, 2, '#c47a2c');
    var s = Math.round(Math.sin(t * 1.3 + x));
    R(c, x + 1 + s, y + 1, 3, 8, '#2d9a5a'); R(c, x + 6 - s, y, 3, 9, '#3dba70'); R(c, x + 3, y - 3 + s, 3, 9, '#2d9a5a');
  }

  OS.draw = function (c, G) {
    var data = G.time, time = data.getHours() + data.getMinutes() / 60, t = G.t;
    if (!background) background = createBackground();
    c.clearRect(0, 0, M.W, M.H);
    WINDOWS.forEach(function (f) { U.sky(c, time, t + f.x, f, G.model ? G.model.calendar : null); });
    c.drawImage(background, 0, 0);
    U.text(c, 'OPEN SPACE', 160 - Math.round(U.textWidth('OPEN SPACE') / 2), 41, '#5a6478');
    floorplan(c, 296, 182, t); floorplan(c, 296, 56, t); floorplan(c, 14, 182, t);
    // i portatili sui banchi: accesi dove qualcuno siede
    var seated = {};
    (G.osPeople || []).forEach(function (e) { if (e.sitting) seated[e.seat] = true; });
    for (var i = 0; i < OS.SEATS; i++) {
      var p = OS.seat(i), by = FILE[p.lineup].y;
      R(c, p.x - 5, by + 2, 10, 2, '#9aa0ab'); R(c, p.x - 4, by - 4, 8, 6, '#2f3140');
      R(c, p.x - 3, by - 3, 6, 4, seated[i] ? (Math.floor(t * 3 + i) % 4 ? '#4df0a0' : '#35c98a') : '#10131f');
    }
    // le persone, per profondita
    var l = (G.osPeople || []).filter(function (e) { return !(e.state === 'entra' && e.hold > 0); }).slice().sort(function (a, b) { return a.y - b.y; });
    l.forEach(function (e) {
      U.person(c, { x: e.x, y: e.y, dir: e.dir, step: e.step, walk: e.walk, pose: e.sitting ? 'scrivania' : 'in piedi', t: e.t, style: e.style, sitting: !!e.sitting });
    });
    l.forEach(function (e) {
      var bottom = /^#/.test(e.style.top) && parseInt(e.style.top.substr(1, 2), 16) * 0.3 + parseInt(e.style.top.substr(3, 2), 16) * 0.59 + parseInt(e.style.top.substr(5, 2), 16) * 0.11 > 170 ? e.style.detail : e.style.top;
      U.label(c, '#' + e.session.id, Math.round(e.x), Math.round(e.y) - (e.sitting ? 18 : 22), '#ffffff', bottom);
    });
    U.label(c, 'UFFICIO', 30, OS.door.y - 9, '#ffffff', '#6b4b2b');
    if (G.osOverflow > 0) U.label(c, 'E ALTRI ' + G.osOverflow, 160, 200, '#ffffff', '#6b4b2b');
  };

  OS.find = function (G, x, y) {
    var l = (G.osPeople || []).filter(function (e) { return !(e.state === 'entra' && e.hold > 0); });
    for (var i = 0; i < l.length; i++) {
      var e = l[i];
      if (x >= e.x - 8 && x < e.x + 8 && y >= e.y - 22 && y < e.y + 2) return { type: 'collega', ref: e.key, role: e.role };
    }
    if (x < 24 && y >= OS.door.y - 14 && y < OS.door.y + OS.door.h + 4) return { type: 'ufficio' };
    return null;
  };

  U.OS = OS;
})(U);
