// Le entita sulla scena: i personaggi, lo smistatore, il gatto e Titolare, ordinati per profondita', con le loro etichette e i fumetti;
// poi gli avvisi a tutta scena (la pausa dello smistatore, i dati fermi). Disegna e basta: le decisioni stanno nel cervello.
(function (U) {
  'use strict';
  var M = U.M;
  function R(c, x, y, w, h, tint) { c.fillStyle = tint; c.fillRect(Math.round(x), Math.round(y), w, h); }
  function bright(hex) { var r = parseInt(hex.substr(1, 2), 16), g = parseInt(hex.substr(3, 2), 16), b = parseInt(hex.substr(5, 2), 16); return (r * 299 + g * 587 + b * 114) / 1000 > 170; }
  function labelBackground(s) { return /^#/.test(s.top) && bright(s.top) ? s.detail : s.top; }

  function agent(c, G, a) {
    var o = { x: a.x, y: a.y, dir: a.dir, step: a.step, walk: a.walk, pose: a.pose, t: a.t, style: a.style, sitting: a.sitting, blink: a.eyes > 0 };
    if (a.bringing) o.folder = { direction: a.bringing.direction };
    U.person(c, o);
  }
  function above(c, G, a) {
    var x = Math.round(a.x), y = Math.round(a.y), top = a.sitting ? y - 18 : (a.pose === 'divano' || a.pose === 'dorme' ? y - 20 : y - 22);
    var bottom = labelBackground(a.style);
    U.label(c, a.style.abbreviation, x, top, '#ffffff', bottom);
    var high = top - 2;
    if (a.bringing) {
      var direction = a.bringing.direction, tint = direction === 'indietro' ? '#d1495b' : (direction === 'avanti' ? '#2a9d4e' : '#2a6fb0');
      var name = direction === 'indietro' ? 'INDIETRO' : (direction === 'avanti' ? 'AVANTI' : 'LATER');
      U.label(c, name, x, high - 7, '#ffffff', tint);
      U.label(c, '#' + a.bringing.id, x, high - 15, '#ffffff', tint);
      high -= 17;
    }
    if (a.mode === 'fila' && G.model && G.model.lineup && G.model.lineup[a.slot]) {
      U.label(c, '#' + G.model.lineup[a.slot].id, x, high - 7, '#ffffff', '#8a6a46');
      high -= 9;
    }
    var ic = a.bubble ? a.bubble.icon : null, icWith = a.bubble ? a.bubble.color : '#1d1b2b';
    if (!ic && a.mode === 'fila') { ic = (Math.floor(G.t * 1.1) % 3 === 0) ? 'esclama' : 'puntini'; icWith = '#8a6a46'; }
    if (ic) U.balloon(c, ic, x, high, icWith);
    if (a.pose === 'dorme') {
      for (var k = 0; k < 3; k++) {
        var f = ((G.t * 0.7 + k / 3) % 1);
        U.text(c, 'Z', x + 6 + k * 2, y - 24 - Math.round(f * 12), 'rgba(255,255,255,' + (1 - f).toFixed(2) + ')', k === 2 ? 2 : 1);
      }
    }
  }

  function robot(c, G, r) {
    U.robot(c, { x: r.x, y: r.y, state: r.state, walk: r.walk, t: r.t });
    var x = Math.round(r.x), y = Math.round(r.y);
    if (r.plan.length && r.plan[0].k === 'fai' && r.plan[0].pose === 'scan') {
      for (var k = 0; k < 6; k++) R(c, x, y - 28 - k * 5 + (Math.floor(G.t * 8) % 2) * 2, 1, 3, '#7fe3ff');
    }
    if (r.state === 'dorme') {
      for (var z = 0; z < 3; z++) {
        var f = ((G.t * 0.6 + z / 3) % 1);
        U.text(c, 'Z', x + 6 + z * 3, y - 28 - Math.round(f * 16), 'rgba(255,255,255,' + (1 - f).toFixed(2) + ')', 2);
      }
    }
  }

  function titolare(c, G) {
    var t = G.t, st = U.style('titolare');
    var pos = Math.floor(t / 7) % 3 === 2 ? 'stira' : 'scrivania';
    U.person(c, { x: 288, y: 102, dir: 'u', step: 0, walk: false, pose: pos, t: t, style: st, sitting: true });
  }

  U.drawEntity = function (c, G) {
    var list = [];
    G.agents.forEach(function (a) { list.push({ y: a.y, f: function () { agent(c, G, a); } }); });
    (G.colleagues || []).forEach(function (k) { if (!k.hidden) list.push({ y: k.y, f: function () { agent(c, G, k); } }); });
    list.push({ y: G.robot.y, f: function () { robot(c, G, G.robot); } });
    list.push({ y: G.cat.y, f: function () { U.cat(c, { x: G.cat.x, y: G.cat.y, state: G.cat.state, dir: G.cat.dir, t: G.cat.t }); } });
    list.push({ y: G.cat2.y, f: function () { U.cat(c, { x: G.cat2.x, y: G.cat2.y, state: G.cat2.state, dir: G.cat2.dir, t: G.cat2.t, tint: '#8f949e', darken: '#4a4f5a' }); } });
    list.push({ y: 102, f: function () { titolare(c, G); } });
    list.sort(function (a, b) { return a.y - b.y; });
    list.forEach(function (e) { e.f(); });
    G.agents.forEach(function (a) { above(c, G, a); });
    // i colleghi: la sigla del ruolo e l'id della card della loro sessione (dato vero)
    (G.colleagues || []).forEach(function (k) {
      if (k.hidden) return;
      var x = Math.round(k.x), text = k.style.abbreviation + ' #' + k.session.id;
      // al tavolo le persone sono una sopra l'altra: l'etichetta sta a destra, accanto alla testa, non sopra
      if (k.sitting) U.label(c, text, x + 8 + Math.ceil((U.textWidth(text) + 3) / 2), Math.round(k.y) - 13, '#ffffff', labelBackground(k.style));
      else U.label(c, text, x, Math.round(k.y) - 22, '#ffffff', labelBackground(k.style));
      if (k.bubble) U.balloon(c, k.bubble.icon, x, Math.round(k.y) - (k.sitting ? 18 : 24), k.bubble.color);
    });
    // la porta dell'open space dice quanti ci lavorano (sessioni senza posto al tavolo)
    var n = (G.openSpace || []).length;
    if (n > 0) U.label(c, 'OPEN SPACE +' + n, 40, M.openSpaceDoor.y + 7, '#ffffff', '#6b4b2b');
    U.label(c, 'RIC', 288, 83, '#ffffff', '#3a6ea5');
    if (G.robot.state === 'dorme') U.label(c, 'PAUSA', Math.round(G.robot.x), Math.round(G.robot.y) - 33, '#ffffff', '#b3282d');
    else if (G.robot.state === 'giro') U.label(c, 'SMIST', Math.round(G.robot.x), Math.round(G.robot.y) - 29, '#ffffff', '#4a4f63');
  };

  // Cosa si puo cliccare, dal piu in alto al piu in basso. rif: l'oggetto di cui aprire la scheda.
  U.targets = function (G) {
    var b = [];
    b.push({ type: 'robot', x: G.robot.x - 8, y: G.robot.y - 26, w: 16, h: 28 });
    G.agents.forEach(function (a) { b.push({ type: 'persona', ref: a.role, x: a.x - 8, y: a.y - 22, w: 16, h: 24 }); });
    (G.colleagues || []).forEach(function (k) { if (!k.hidden) b.push({ type: 'collega', ref: k.key, role: k.role, x: k.x - 8, y: k.y - 22, w: 16, h: 24 }); });
    b.push({ type: 'openspace', x: 0, y: M.openSpaceDoor.y - 4, w: 22, h: M.openSpaceDoor.h + 8 });
    if (G.model) {
      G.model.characters.slice(0, M.MAX_DESKS).forEach(function (p, i) {
        var d = M.desk(i);
        if (p.totalQueue > 0) b.push({ type: 'coda', ref: p.role, x: d.stack.x - 3, y: d.stack.y - 20, w: 12, h: 24 });
        b.push({ type: 'persona', ref: p.role, x: d.monitor.x, y: d.monitor.y, w: d.monitor.w, h: d.monitor.h });
      });
    }
    b.push({ type: 'porta', x: M.room.x - 8, y: 0, w: M.room.w + 8, h: 128 });
    b.push({ type: 'bacheca', x: M.noticeBoard.x, y: M.noticeBoard.y, w: M.noticeBoard.w, h: M.noticeBoard.h });
    return b;
  };
  U.find = function (G, x, y) {
    var l = U.targets(G);
    for (var i = 0; i < l.length; i++) { var r = l[i]; if (x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h) return r; }
    return null;
  };

  // ---- gli avvisi a tutta scena ------------------------------------------------------------------------------------------------------
  function panel(c, x, y, w, h) { R(c, x - 2, y - 2, w + 4, h + 4, '#1d1b2b'); R(c, x, y, w, h, 'rgba(22,20,40,0.86)'); }
  function center(c, s, y, tint, scale) { U.text(c, s, Math.round(M.W / 2 - U.textWidth(s, scale) / 2), y, tint, scale); }

  // Lo smistatore e in pausa (riserva settimanale oltre soglia, o limite di token): lo dice tutta la scena, non un'etichetta.
  U.drawPause = function (c, G) {
    var q = G.model && G.model.quota;
    if (!q || (q.state !== 'riserva' && q.state !== 'limite')) return;
    c.fillStyle = 'rgba(14,20,58,0.42)'; c.fillRect(0, 0, M.W, M.H);
    var p = (Math.sin(G.t * 3) + 1) / 2, tint = 'rgba(255,' + Math.round(120 + 80 * p) + ',60,1)';
    for (var i = 0; i < 3; i++) { c.strokeStyle = i === 0 ? tint : 'rgba(255,170,60,0.35)'; c.strokeRect(1 + i, 1 + i, M.W - 2 - i * 2, M.H - 2 - i * 2); }
    // La pausa per il limite NON e la riserva settimanale: e il limite di una finestra (5 ore o settimana) arrivato al 100%. Si dice
    // quale, quanto e usata e quando riparte; la soglia settimanale qui non c'entra e non si disegna.
    if (q.state === 'limite') {
      var y1 = 84, withUse = q.windowUsage !== null && q.windowUsage !== undefined;
      panel(c, 56, y1, 208, withUse ? 74 : 56);
      center(c, 'PAUSA', y1 + 5, '#ffb347', 4);
      center(c, q.window === 'cinqueOre' ? 'LIMITE DELLE 5 ORE' : (q.window === 'settimana' ? 'LIMITE SETTIMANALE' : 'LIMITE DI TOKEN'), y1 + 29, '#ffffff', 2);
      var ry = y1 + 44;
      if (withUse) {
        var bx1 = 76, bw1 = 168, u1 = Math.max(0, Math.min(1, q.windowUsage));
        R(c, bx1 - 1, ry - 1, bw1 + 2, 10, '#ffffff'); R(c, bx1, ry, bw1, 8, '#3a3f55'); R(c, bx1, ry, Math.round(bw1 * u1), 8, u1 >= 1 ? '#ff5c5c' : '#ffb347');
        center(c, 'USATO ' + Math.round(q.windowUsage * 100) + '%', ry + 12, '#ffffff', 1);
        ry += 20;
      }
      var fino = new Date(q.fino);
      if (!isNaN(fino)) {
        var today = new Date(), digitsTwo = function (n) { return (n < 10 ? '0' : '') + n; };
        var day = fino.toDateString() === today.toDateString() ? '' : digitsTwo(fino.getDate()) + '/' + digitsTwo(fino.getMonth() + 1) + ' ';
        center(c, 'RIPARTE ' + day + 'ALLE ' + digitsTwo(fino.getHours()) + ':' + digitsTwo(fino.getMinutes()), ry, '#ffd166', 1);
      }
      return;
    }
    var hasBar = q.usage !== null && q.usage !== undefined;
    var h = hasBar ? 62 : 44, y0 = 84;
    panel(c, 56, y0, 208, h);
    center(c, 'PAUSA', y0 + 5, '#ffb347', 4);
    center(c, 'RISERVA SETTIMANALE', y0 + 29, '#ffffff', 2);
    if (hasBar) {
      var bx = 76, bw = 168, by = y0 + 44, usage = Math.max(0, Math.min(1, q.usage));
      R(c, bx - 1, by - 1, bw + 2, 10, '#ffffff'); R(c, bx, by, bw, 8, '#3a3f55');
      R(c, bx, by, Math.round(bw * usage), 8, usage >= (q.threshold || 2) ? '#ff5c5c' : '#4cc38a');
      if (q.threshold) { R(c, bx + Math.round(bw * Math.min(1, q.threshold)), by - 3, 2, 14, '#ffd166'); }
      var tt = Math.round(q.usage * 100) + '%' + (q.threshold ? ' / SOGLIA ' + Math.round(q.threshold * 100) + '%' : '');
      center(c, tt, by + 12, '#ffffff', 1);
    }
  };

  // I dati sono fermi: l'ufficio non finge. Si grida a tutta scena, con l'ora dell'ultimo dato buono.
  U.drawStopped = function (c, last) {
    c.fillStyle = 'rgba(20,20,26,0.45)'; c.fillRect(0, 0, M.W, M.H);
    panel(c, 40, 88, 240, 46);
    center(c, 'DATI FERMI', 93, '#ff9aa8', 3);
    center(c, 'ULTIMO DATO ' + last, 117, '#ffffff', 1);
  };
})(U);
