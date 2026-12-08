// Il cervello del gioco: cosa fa ogni personaggio, un passo alla volta. Niente DOM, niente disegno.
//
// Due strati, tenuti separati di proposito:
//  - il dato vero (G.modello, dalla vista) decide SOLO: chi siede alla scrivania, chi fa la fila alla porta, chi fa una consegna e di che
//    verso, quanti fogli ci sono. Da li' vengono tutti gli id di card che la pagina mostra;
//  - la vita (la pausa, le chiacchiere, il gatto, il meteo) e' movimento di contorno: non porta id di card e non finge lavoro.
// Un personaggio non cambia mai posto di colpo: ha un piano (andare, fare, fare) e cammina lungo un percorso che evita mobili e muri.
(function (U) {
  'use strict';
  var M = U.M;
  var VEL = 34;                    // pixel al secondo
  var WEIGHTS = { caffe: 3, gioco: 2, finestra: 2, divano: 2.5, chiacchiere: 2, vaga: 1.5 };
  var CHAT_ICONS = ['cuore', 'nota', 'domanda', 'esclama', 'stella', 'sorriso', 'puntini'];

  function game(option) {
    option = option || {};
    this.rnd = option.rnd || Math.random;
    this.t = 0; this.reduced = !!option.reduced; this.model = null;
    this.saved = null;
    this.colleagues = []; this.openSpace = [];
    this.agents = []; this.onHold = []; this.drops = []; this.done = option.done || {}; this.occ = {}; this.chat = [];
    this.coffeeUse = false; this.gameUse = false;
    this.robot = newRobot(this); this.cat = newCat(this, M.cat); this.cat2 = newCat(this, M.cat2);
  }
  U.game = game;

  // ---- movimento ------------------------------------------------------------------------------------------------------------------
  function move(e, dt, vel) {
    var tgt = e.path.length ? e.path[0] : (e.slide || null);
    if (!tgt) { e.walk = false; return true; }
    var dx = tgt.x - e.x, dy = tgt.y - e.y, d = Math.sqrt(dx * dx + dy * dy), step = (vel || VEL) * dt;
    if (d <= step) {
      e.x = tgt.x; e.y = tgt.y;
      if (e.path.length) e.path.shift(); else e.slide = null;
    } else { e.x += dx / d * step; e.y += dy / d * step; }
    if (d > 0.01) e.dir = Math.abs(dx) > Math.abs(dy) ? (dx > 0 ? 'r' : 'l') : (dy > 0 ? 'd' : 'u');
    e.walk = true; e.stepT += dt; e.step = Math.floor(e.stepT * 7) % 4;
    return !e.path.length && !e.slide;
  }
  function startWalking(e, spot) {
    var p = M.path(e.x, e.y, spot.ax, spot.ay) || [];
    p.push({ x: spot.ax, y: spot.ay });   // l'ultimo tratto va al punto esatto, non al centro della cella
    e.path = p;
    e.slide = (spot.x !== spot.ax || spot.y !== spot.ay) ? { x: spot.x, y: spot.y } : null;
  }

  // ---- il piano di un personaggio ---------------------------------------------------------------------------------------------
  // Passi: { k:'vai', spot }, { k:'fai', posa, dir, dur | fino(a), inizio(a), fine(a), tick(a,dt) }, { k:'fn', f }
  function run(G, e, dt, emptyWhen) {
    var s = e.plan[0];
    if (!s) { emptyWhen(e); return; }
    if (s.k === 'vai') {
      if (!s.started) { s.started = true; e.sitting = false; e.pose = 'in piedi'; startWalking(e, s.spot); }
      if (move(e, dt)) { e.dir = s.spot.dir || e.dir; e.plan.shift(); }
    } else if (s.k === 'fai') {
      e.walk = false;
      if (!s.t0 && s.t0 !== 0) { s.t0 = 0; e.pose = s.pose || 'in piedi'; if (s.dir) e.dir = s.dir; if (s.start) s.start(e); }
      s.t0 += dt;
      if (s.tick) s.tick(e, dt, s.t0);
      if (s.fino ? s.fino(e) : s.t0 >= s.dur) { if (s.end) s.end(e); e.pose = 'in piedi'; e.plan.shift(); }
    } else { s.f(e); e.plan.shift(); }
  }
  function libera(G, e) { (e.book || []).forEach(function (k) { if (G.occ[k] === e) delete G.occ[k]; }); e.book = []; }
  function take(G, e, k) { G.occ[k] = e; e.book.push(k); }
  function interrupt(G, e) {
    libera(G, e);
    if (e.chat) { e.chat.done = true; e.chat = null; }
    e.plan = []; e.path = []; e.slide = null; e.walk = false; e.sitting = false; e.pose = 'in piedi'; e.bubble = null; e.bringing = null; e.currentDelivery = null;
  }
  function duration(G, e, lo, hi) { return (lo + G.rnd() * (hi - lo)) * e.car.timing; }
  function balloon(G, e, icon, color, seconds) { e.bubble = { icon: icon, color: color || '#1d1b2b', fino: G.t + seconds }; }

  // ---- gli agenti -----------------------------------------------------------------------------------------------------------------
  function newAgent(G, role, index) {
    var weights = {}; Object.keys(WEIGHTS).forEach(function (k) { weights[k] = 0.35 + G.rnd() * 1.7; });
    return {
      role: role, index: index, style: U.style(role), x: 0, y: 0, dir: 'd', step: 0, stepT: 0, walk: false, pose: 'in piedi', sitting: false, t: G.rnd() * 10,
      mode: 'pausa', plan: [], path: [], slide: null, wants: { works: false, lineup: -1 }, slot: -1, bringing: null, bubble: null, book: [], chat: null,
      last: '', activity: '', car: { weights: weights, timing: 0.8 + G.rnd() * 0.6 }, micro: null, microT: 4 + G.rnd() * 8, eyes: 0
    };
  }
  function deskSpot(a) { var d = M.desk(a.index); return { ax: d.sitting.x, ay: d.sitting.y, x: d.sitting.x, y: d.sitting.y, dir: 'u' }; }
  function visitSpot(i) { var d = M.desk(i); return { ax: d.visit.x, ay: d.visit.y, x: d.visit.x, y: d.visit.y, dir: 'u' }; }

  // Seduti al lavoro, alla scrivania o al tavolo dei portatili: si digita, ogni tanto ci si stiracchia o si beve, ma non si lascia il posto
  function doSeated(G, dir, fino) {
    return {
      k: 'fai', pose: 'scrivania', dir: dir, fino: fino,
      start: function (e) { e.sitting = true; e.microT = 5 + G.rnd() * 8; },
      tick: function (e, dt) {
        if (e.micro) { e.micro.t += dt; if (e.micro.t >= e.micro.dur) { e.micro = null; e.pose = 'scrivania'; e.microT = 6 + G.rnd() * 12; } return; }
        e.microT -= dt;
        if (e.microT <= 0) {
          e.micro = G.rnd() < 0.5 ? { pose: 'stira', dur: 1.3, t: 0 } : { pose: 'bevi', dur: 2.2, t: 0 };
          e.pose = e.micro.pose;
        }
      },
      end: function (e) { e.sitting = false; e.micro = null; }
    };
  }
  function workPlan(G, a) {
    a.mode = 'lavoro'; a.activity = 'lavora';
    a.plan = [
      { k: 'vai', spot: deskSpot(a) },
      doSeated(G, 'u', function (e) { return !e.wants.works; })
    ];
  }
  function lineupPlan(G, a, slot) {
    a.mode = 'fila'; a.slot = slot; a.activity = 'in fila';
    var s = M.doorQueue(slot);
    a.plan = [{ k: 'vai', spot: { ax: s.x, ay: s.y, x: s.x, y: s.y, dir: 'r' } },
      { k: 'fai', pose: 'in piedi', dir: 'r', fino: function (e) { return e.wants.lineup !== slot; } }];
  }

  // La pausa: sceglie da solo cosa fare, con pesi e durate diversi per ognuno, cosi due fermi non fanno la stessa cosa insieme.
  function anyFree(G, base, n) {
    var l = [];
    for (var i = 0; i < n; i++) if (!G.occ[base + i]) l.push(i);
    return l.length ? l[Math.floor(G.rnd() * l.length)] : -1;
  }
  function freePair(G) {
    var l = [];
    for (var i = 0; i < M.slots.chiacchiere.length; i++) if (!G.occ['chat' + i]) l.push(i);
    return l.length ? l[Math.floor(G.rnd() * l.length)] : -1;
  }
  function possiblePartner(G, a) {
    var l = G.agents.filter(function (b) { return b !== a && b.mode === 'pausa' && !b.chat && b.activity !== 'consegna'; });
    return l.length ? l[Math.floor(G.rnd() * l.length)] : null;
  }
  function choosePause(G, a) {
    var o = [];
    function update(name, ok) { if (!ok) return; var p = WEIGHTS[name] * a.car.weights[name]; if (name === a.last) p *= 0.12;
      // se altri stanno gia facendo la stessa cosa si preferisce altro: due fermi non fanno la stessa cosa insieme
      G.agents.forEach(function (b) { if (b !== a && b.mode === 'pausa' && b.activity === name) p *= 0.4; });
      o.push([name, p]);
    }
    update('caffe', !G.occ.caffe0); update('gioco', !G.occ.gioco0); update('finestra', anyFree(G, 'finestra', 3) >= 0);
    update('divano', anyFree(G, 'divano', 2) >= 0); update('chiacchiere', freePair(G) >= 0 && possiblePartner(G, a) !== null); update('vaga', true);
    var total = 0; o.forEach(function (x) { total += x[1]; });
    var r = G.rnd() * total;
    for (var i = 0; i < o.length; i++) { r -= o[i][1]; if (r <= 0) return o[i][0]; }
    return 'vaga';
  }
  function pausePlan(G, a) {
    a.mode = 'pausa';
    var name = choosePause(G, a); a.last = name; a.activity = name; a.book = [];
    function activityEnd(e) { libera(G, e); }
    if (name === 'caffe') {
      take(G, a, 'caffe0'); var sp = M.slots.caffe[0];
      a.plan = [{ k: 'vai', spot: sp }, { k: 'fai', pose: 'bevi', dir: 'u', dur: duration(G, a, 4, 9), end: activityEnd },
        { k: 'fn', f: function (e) { balloon(G, e, G.rnd() < 0.5 ? 'sorriso' : 'tazza', '#6b4226', 2.5); } }, { k: 'fai', pose: 'in piedi', dir: 'd', dur: duration(G, a, 0.8, 2) }];
    } else if (name === 'gioco') {
      take(G, a, 'gioco0'); var sg = M.slots.gioco[0];
      a.plan = [{ k: 'vai', spot: sg }, { k: 'fai', pose: 'gioca', dir: 'u', dur: duration(G, a, 8, 18), end: activityEnd },
        { k: 'fn', f: function (e) { balloon(G, e, G.rnd() < 0.5 ? 'stella' : 'esclama', '#e0a800', 2.2); } }, { k: 'fai', pose: 'in piedi', dir: 'd', dur: 1 }];
    } else if (name === 'finestra') {
      var i = anyFree(G, 'finestra', 3); take(G, a, 'finestra' + i);
      a.plan = [{ k: 'vai', spot: M.slots.finestra[i] }, {
        k: 'fai', pose: 'in piedi', dir: 'u', dur: duration(G, a, 6, 15), end: activityEnd,
        start: function (e) { e.microT = 2 + G.rnd() * 4; },
        tick: function (e, dt) { e.microT -= dt; if (e.microT <= 0) { balloon(G, e, G.rnd() < 0.5 ? 'nota' : 'puntini', '#4a5a8a', 2); e.microT = 4 + G.rnd() * 6; } }
      }];
    } else if (name === 'divano') {
      var j = anyFree(G, 'divano', 2); take(G, a, 'divano' + j);
      var sleeps = G.rnd() < 0.3;
      a.plan = [{ k: 'vai', spot: M.slots.divano[j] }, { k: 'fai', pose: sleeps ? 'dorme' : 'divano', dir: 'd', dur: duration(G, a, 10, 26), end: activityEnd }];
    } else if (name === 'chiacchiere') {
      var k = freePair(G), b = possiblePartner(G, a);
      if (k < 0 || !b) { a.last = ''; return pausePlan(G, a); }
      interrupt(G, b); b.mode = 'pausa'; b.activity = 'chiacchiere'; b.last = 'chiacchiere';
      var ch = { done: false, readyCount: 0, t: 0, dur: duration(G, a, 9, 20), talks: 0, change: 0, a: a, b: b };
      a.chat = ch; b.chat = ch; G.chat.push(ch);
      G.occ['chat' + k] = a; a.book = ['chat' + k];
      var pair = M.slots.chiacchiere[k];
      var markReady = function () { ch.readyCount++; };
      a.plan = [{ k: 'vai', spot: pair[0] }, { k: 'fn', f: markReady }, { k: 'fai', pose: 'parla', dir: pair[0].dir, fino: function () { return ch.done; }, end: function (e) { e.chat = null; libera(G, e); } }];
      b.plan = [{ k: 'vai', spot: pair[1] }, { k: 'fn', f: markReady }, { k: 'fai', pose: 'parla', dir: pair[1].dir, fino: function () { return ch.done; }, end: function (e) { e.chat = null; } }];
    } else {
      var n = 1 + Math.floor(G.rnd() * 3), p = [];
      for (var q = 0; q < n; q++) {
        var c = M.freeCell(G.rnd);
        p.push({ k: 'vai', spot: { ax: c.x, ay: c.y, x: c.x, y: c.y, dir: ['d', 'l', 'r', 'u'][Math.floor(G.rnd() * 4)] } });
        p.push({ k: 'fai', pose: 'in piedi', dur: duration(G, a, 1.2, 4.5) });
      }
      a.plan = p;
    }
  }

  // Cosa fare quando il piano e finito: dipende da cosa dice il dato.
  function emptyWhen(G, a) {
    if (a.mode === 'consegna') a.mode = 'pausa';
    reevaluate(G, a, true);
  }
  function reevaluate(G, a, finished) {
    if (a.mode === 'consegna') return;
    if (a.wants.works) { if (a.mode !== 'lavoro') { interrupt(G, a); workPlan(G, a); } else if (finished) workPlan(G, a); return; }
    if (a.wants.lineup >= 0) { if (a.mode !== 'fila' || a.slot !== a.wants.lineup) { interrupt(G, a); lineupPlan(G, a, a.wants.lineup); } else if (finished) lineupPlan(G, a, a.wants.lineup); return; }
    if (a.mode === 'lavoro' || a.mode === 'fila') { interrupt(G, a); a.mode = 'pausa'; pausePlan(G, a); return; }
    if (finished || !a.plan.length) pausePlan(G, a);
  }

  // ---- le consegne ----------------------------------------------------------------------------------------------------------------
  // Chi consegna si alza, prende la cartellina col suo id, attraversa l'ufficio, la posa sulla scrivania dell'altro e torna al suo posto.
  function startDelivery(G, a, dest, c) {
    var seatedWas = a.sitting;
    interrupt(G, a); a.mode = 'consegna'; a.activity = 'consegna'; a.currentDelivery = c;
    var bring = { id: c.id, direction: c.direction, da: c.from, a: c.to };
    a.plan = [];
    if (seatedWas) a.plan.push({ k: 'fai', pose: 'in piedi', dir: 'u', dur: 0.6 });   // prima si alza dalla sedia
    a.plan.push({ k: 'vai', spot: visitSpot(a.index) });
    a.plan.push({ k: 'fai', pose: 'in piedi', dir: 'u', dur: 0.7, start: function (e) { e.bringing = bring; balloon(G, e, c.direction === 'indietro' ? 'esclama' : 'freccia', c.direction === 'indietro' ? '#d1495b' : '#2a9d4e', 2.5); } });
    a.plan.push({ k: 'vai', spot: visitSpot(dest.index) });
    a.plan.push({
      k: 'fai', pose: 'in piedi', dir: 'u', dur: 1.3,
      end: function (e) {
        e.bringing = null;
        G.drops = G.drops.filter(function (d) { return d.desk !== dest.index; });
        G.drops.push({ desk: dest.index, id: c.id, direction: c.direction, fino: G.t + 25 });
        balloon(G, dest, c.direction === 'indietro' ? 'domanda' : 'sorriso', '#1d1b2b', 3);
      }
    });
    a.plan.push({ k: 'vai', spot: deskSpot(a) });
    a.plan.push({ k: 'fai', pose: 'in piedi', dir: 'u', dur: 1.5, end: function (e) { e.currentDelivery = null; } });
  }

  // Una consegna alla volta: due cartelline che si incrociano nello stesso corridoio si coprirebbero le etichette.
  function nextDelivery(G) {
    if (G.agents.some(function (a) { return a.mode === 'consegna'; })) return;
    while (G.onHold.length) {
      var x = G.onHold.shift();
      var da = G.agents.filter(function (a) { return a.role === x.da; })[0], a = G.agents.filter(function (b) { return b.role === x.a; })[0];
      if (da && a) { startDelivery(G, da, a, x.c); return; }
    }
  }

  // ---- il dato nuovo ---------------------------------------------------------------------------------------------------------------
  game.prototype.apply = function (model) {
    var G = this;
    G.model = model;
    if (G.saved && !G.agents.length) restoreGeneral(G);
    var roles = model.characters.slice(0, M.MAX_DESKS).map(function (p) { return p.role; });
    // personaggi nuovi: compaiono dove stanno gia (un ruolo con una sessione e gia seduto), senza camminare da fuori
    roles.forEach(function (r, i) {
      var a = G.agents.filter(function (x) { return x.role === r; })[0];
      if (!a) { a = newAgent(G, r, i); G.agents.push(a); a.fresh = true; }
      a.index = i;
    });
    G.agents = G.agents.filter(function (a) { return roles.indexOf(a.role) >= 0; });
    G.agents.forEach(function (a) {
      var p = model.characters.filter(function (x) { return x.role === a.role; })[0];
      var lineup = (model.lineup || []).map(function (f) { return f.role; }).indexOf(a.role);
      a.wants = { works: !!(p && p.session), lineup: lineup };
      a.session = p ? p.session : null;
      if (a.fresh) { a.fresh = false; square(G, a); }
    });
    // le consegne nuove: si recitano una volta sola (e non quando si riduce il movimento)
    (model.deliveries || []).forEach(function (c) {
      var key = c.id + '|' + c.from + '|' + c.to;
      if (G.done[key]) return;
      G.done[key] = true;
      var da = G.agents.filter(function (x) { return x.role === c.from; })[0], a = G.agents.filter(function (x) { return x.role === c.to; })[0];
      if (G.reduced || !da || !a) return;
      G.onHold.push({ da: c.from, a: c.to, c: c });
    });
    nextDelivery(G);
    G.agents.forEach(function (a) { if (a.plan.length === 0 || a.mode !== 'consegna') reevaluate(G, a, false); });
    updateColleagues(G, model);
    if (G.reduced) G.put();
    G.saved = null;
  };

  // ---- i colleghi al tavolo dei portatili -----------------------------------------------------------------------------------------
  // Una persona per ogni sessione oltre la prima di un ruolo (modello.otherSessions). Entra dalla porta dell'open space, siede a un posto
  // libero del tavolo e lavora finche la sessione e aperta; poi si alza ed esce dalla stessa porta. Senza posto resta nell'open space
  // (non si vede: la porta dice quanti sono). Al primo dato (o dopo un ricarico) chi lavora e gia seduto: non entra da fuori.
  function sessionKey(s) { return s.role + '#' + s.id; }
  function updateColleagues(G, model) {
    var wanted = model.otherSessions || [], byKey = {};
    wanted.forEach(function (s) { byKey[sessionKey(s)] = s; });
    var first = !G.seenColleagues; G.seenColleagues = true;
    G.colleagues.forEach(function (k) {
      var s = byKey[k.key];
      if (s) { k.session = s; return; }
      if (k.mode === 'esce') return;
      // sessione finita: si alza ed esce dall'open space
      interrupt(G, k); k.mode = 'esce'; k.seat = -1;
      k.plan = [{ k: 'vai', spot: M.openSpaceEntrance }, { k: 'fn', f: function (e) { e.via = true; } }];
    });
    var busy = {};
    G.colleagues.forEach(function (k) { if (k.seat >= 0) busy[k.seat] = true; });
    var present = {};
    G.colleagues.forEach(function (k) { if (k.mode !== 'esce') present[k.key] = true; });
    G.openSpace = [];
    var enter = 0;   // chi entra insieme entra uno alla volta, non tutti sulla soglia
    wanted.forEach(function (s) {
      var key = sessionKey(s);
      if (present[key]) return;
      // dopo un ricarico ognuno torna al suo posto (non a uno qualsiasi: sarebbe un salto)
      var sv0 = linkSaved(G, key), seat = -1;
      if (sv0 && sv0.seat >= 0 && !busy[sv0.seat]) seat = sv0.seat;
      for (var i = 0; seat < 0 && i < M.TABLE_SEATS; i++) if (!busy[i]) seat = i;
      if (seat < 0) { G.openSpace.push(s); return; }
      busy[seat] = true;
      var k = newAgent(G, s.role, -1);
      k.key = key; k.session = s; k.seat = seat; k.mode = 'lavoro'; k.activity = 'lavora';
      var spot = M.tableSlot(seat), sv = linkSaved(G, key);
      var immediatelySit = G.reduced || first || (sv && sv.sitting);
      if (sv && !sv.sitting) { k.x = sv.x; k.y = sv.y; k.dir = sv.dir || 'r'; }
      else if (immediatelySit) { k.x = spot.x; k.y = spot.y; k.dir = 'l'; }
      else { k.x = M.openSpaceEntrance.x; k.y = M.openSpaceEntrance.y; k.dir = 'r'; }
      var stays = function (e) { return e.mode === 'esce'; };
      if (immediatelySit && !(sv && !sv.sitting)) { var f = doSeated(G, 'l', stays); k.plan = [f]; k.sitting = true; k.pose = 'scrivania'; f.t0 = 0; f.start(k); }
      // chi entra dall'open space aspetta un attimo sulla porta: il posto si libera da chi esce
      else {
        var hold = 1.5 + 2 * enter; enter++;
        k.plan = [{ k: 'fai', pose: 'in piedi', dir: 'r', dur: 0.1 }, { k: 'fai', pose: 'in piedi', dir: 'r', dur: hold, start: function (e) { e.hidden = true; }, end: function (e) { e.hidden = false; } },
          { k: 'vai', spot: spot }, doSeated(G, 'l', stays)];
      }
      G.colleagues.push(k);
    });
    // chi non trova posto al tavolo lavora nell'open space, la stanza oltre la porta (openspace.js)
    if (U.OS) U.OS.update(G, G.openSpace, first);
  }
  function linkSaved(G, key) {
    var l = G.saved && G.saved.colleagues ? G.saved.colleagues.filter(function (x) { return x.key === key; }) : [];
    return l.length ? l[0] : null;
  }

  // Lo stato che sopravvive a un ricarico della pagina: dove stanno tutti, le cartelline posate da poco, il tempo del gioco.
  // Si salva a intervalli e quando la pagina si nasconde o si chiude (sessionStorage, nel gioco che lo chiama).
  game.prototype.save = function () {
    var G = this;
    return {
      when: Date.now(), t: G.t,
      agents: G.agents.map(function (a) { return { role: a.role, x: a.x, y: a.y, dir: a.dir, mode: a.mode, slot: a.slot, sitting: !!a.sitting, delivery: a.currentDelivery || null }; }),
      colleagues: G.colleagues.filter(function (k) { return k.mode !== 'esce'; }).map(function (k) { return { key: k.key, seat: k.seat, x: k.x, y: k.y, dir: k.dir, sitting: !!k.sitting }; }),
      osPeople: U.OS ? U.OS.save(G) : [],
      robot: { x: G.robot.x, y: G.robot.y }, cat: { x: G.cat.x, y: G.cat.y, state: G.cat.state, dir: G.cat.dir },
      cat2: { x: G.cat2.x, y: G.cat2.y, state: G.cat2.state, dir: G.cat2.dir },
      drops: G.drops.map(function (d) { return { desk: d.desk, id: d.id, direction: d.direction, rest: d.fino - G.t }; })
    };
  };
  function restoreGeneral(G) {
    var s = G.saved;
    G.t = s.t + Math.max(0, (Date.now() - s.when) / 1000);
    G.robot.x = s.robot.x; G.robot.y = s.robot.y;
    [[G.cat, s.cat], [G.cat2, s.cat2]].forEach(function (p) {
      var g = p[0], v = p[1]; if (!v) return;   // un salvataggio di prima ha un gatto solo
      g.x = v.x; g.y = v.y; g.dir = v.dir || 'l'; g.state = v.state === 'cammina' ? 'siede' : v.state;
    });
    G.drops = s.drops.filter(function (d) { return d.rest > 0; }).map(function (d) { return { desk: d.desk, id: d.id, direction: d.direction, fino: G.t + d.rest }; });
  }
  function saved(G, role) {
    var l = G.saved ? G.saved.agents.filter(function (x) { return x.role === role; }) : [];
    return l.length ? l[0] : null;
  }
  function immediatelySit(G, a) { workPlan(G, a); a.plan.shift(); a.sitting = true; a.pose = 'scrivania'; a.plan[0].t0 = 0; if (a.plan[0].start) a.plan[0].start(a); }
  function square(G, a) {
    var sv = G.reduced ? null : saved(G, a.role);
    if (sv) {
      // la pagina si e ricaricata (la vista lo fa da sola): si riparte da dove stava, senza salti
      a.x = sv.x; a.y = sv.y; a.dir = sv.dir || 'd';
      if (a.wants.works) { if (sv.sitting) immediatelySit(G, a); else workPlan(G, a); }
      else if (a.wants.lineup >= 0) { if (sv.mode === 'fila' && sv.slot === a.wants.lineup) { lineupPlan(G, a, a.wants.lineup); a.plan.shift(); } else lineupPlan(G, a, a.wants.lineup); }
      else { a.mode = 'pausa'; a.plan = [{ k: 'fai', pose: 'in piedi', dur: G.rnd() * 3 }]; }
      // una consegna interrotta dal ricarico riparte: chi la portava ricomincia da dov'e
      if (sv.delivery && a.mode !== 'consegna') G.onHold.unshift({ da: sv.delivery.from, a: sv.delivery.to, c: sv.delivery });
      return;
    }
    if (a.wants.works) { var s = M.desk(a.index); a.x = s.sitting.x; a.y = s.sitting.y; a.dir = 'u'; workPlan(G, a); a.plan.shift(); a.sitting = true; a.pose = 'scrivania'; a.plan[0].t0 = 0; a.plan[0].start && a.plan[0].start(a); }
    else if (a.wants.lineup >= 0) { var q = M.doorQueue(a.wants.lineup); a.x = q.x; a.y = q.y; a.dir = 'r'; lineupPlan(G, a, a.wants.lineup); a.plan.shift(); }
    else if (G.reduced) { a.x = 96 + a.index * 26; a.y = 126; a.dir = 'd'; a.plan = [{ k: 'fai', pose: 'in piedi', dur: 1e9 }]; a.mode = 'pausa'; }
    else { var c = M.freeCell(G.rnd); a.x = c.x; a.y = c.y; a.dir = 'd'; a.mode = 'pausa'; a.plan = [{ k: 'fai', pose: 'in piedi', dur: G.rnd() * 5 }]; }
  }
  // Con il movimento ridotto i personaggi stanno al loro posto: si riposizionano direttamente, senza camminare.
  game.prototype.put = function () {
    var G = this;
    G.agents.forEach(function (a) {
      interrupt(G, a); a.walk = false;
      if (a.wants.works) { var s = M.desk(a.index); a.x = s.sitting.x; a.y = s.sitting.y; a.dir = 'u'; a.mode = 'lavoro'; a.sitting = true; a.pose = 'scrivania'; a.plan = [{ k: 'fai', pose: 'scrivania', dur: 1e9 }]; }
      else if (a.wants.lineup >= 0) { var q = M.doorQueue(a.wants.lineup); a.x = q.x; a.y = q.y; a.dir = 'r'; a.mode = 'fila'; a.plan = [{ k: 'fai', pose: 'in piedi', dur: 1e9 }]; }
      else { a.x = 96 + a.index * 26; a.y = 126; a.dir = 'd'; a.mode = 'pausa'; a.plan = [{ k: 'fai', pose: 'in piedi', dur: 1e9 }]; }
    });
  };

  // ---- lo smistatore --------------------------------------------------------------------------------------------------------------
  function newRobot(G) {
    return { x: M.station.x, y: M.station.y, dir: 'd', state: 'riposo', walk: false, stepT: 0, step: 0, path: [], slide: null, plan: [], t: 0, round: false, hold: 0 };
  }
  function cyclePlan(G, r) {
    var p = [];
    for (var i = 0; i < Math.min(M.MAX_DESKS, G.agents.length); i++) {
      var d = M.desk(i);
      p.push({ k: 'vai', spot: { ax: d.x + 8, ay: 104, x: d.x + 8, y: 104, dir: 'u' } });
      p.push({ k: 'fai', pose: 'scan', dir: 'u', dur: 1.1 });
    }
    p.push({ k: 'vai', spot: M.station });
    p.push({ k: 'fai', pose: 'riposo', dir: 'd', dur: 1.2 });
    r.plan = p; r.round = true;
  }
  function robotStep(G, r, dt) {
    var m = G.model, inCycle = !!(m && m.dispatcher && m.dispatcher.inCycle === true);
    var pause = !!(m && m.quota && (m.quota.state === 'riserva' || m.quota.state === 'limite'));
    r.t += dt;
    if (r.plan.length) {
      run(G, r, dt, function () { });
      if (!r.plan.length) { r.round = false; r.hold = 2; }
      return;
    }
    r.walk = false;
    if (inCycle) {
      r.state = 'giro'; r.hold -= dt;
      if (r.hold <= 0) cyclePlan(G, r);
    } else {
      r.state = pause ? 'dorme' : 'riposo';
      // un giro interrotto lo lascia fuori posto: torna alla stazione
      if (Math.abs(r.x - M.station.x) > 1 || Math.abs(r.y - M.station.y) > 1) r.plan = [{ k: 'vai', spot: M.station }];
    }
  }

  // ---- il gatto -------------------------------------------------------------------------------------------------------------------
  // I gatti di casa sono due, ognuno per conto suo: girano, si siedono, dormono.
  function newCat(G, da) { return { x: da.x, y: da.y, dir: 'l', state: 'siede', walk: false, stepT: 0, step: 0, path: [], slide: null, t: 0, timer: 2 + G.rnd() * 4 }; }
  function catStep(G, g, dt) {
    g.t += dt;
    if (g.state === 'cammina') {
      if (move(g, dt, 20)) { g.state = 'siede'; g.timer = 3 + G.rnd() * 9; }
      if (g.path.length === 0 && !g.slide) g.walk = false;
      g.dir = (g.dir === 'r' || g.dir === 'l') ? g.dir : 'l';
      return;
    }
    g.walk = false; g.timer -= dt;
    if (g.timer <= 0) {
      var r = G.rnd();
      if (r < 0.55) {
        var c = M.freeCell(G.rnd, 100), p = M.path(g.x, g.y, c.x, c.y);
        if (p) { g.path = p; g.slide = null; g.state = 'cammina'; }
        else g.timer = 2;
      } else if (r < 0.8) { g.state = 'dorme'; g.timer = 10 + G.rnd() * 20; }
      else { g.state = 'siede'; g.timer = 3 + G.rnd() * 6; }
    }
  }

  // ---- un passo di gioco -----------------------------------------------------------------------------------------------------------
  game.prototype.step = function (dt) {
    var G = this;
    G.t += dt;
    if (G.reduced) return;
    G.drops = G.drops.filter(function (d) { return d.fino > G.t; });
    G.chat = G.chat.filter(function (c) { return !c.done || c.a.chat === c || c.b.chat === c; });
    G.chat.forEach(function (c) {
      if (c.a.mode !== 'pausa' || c.b.mode !== 'pausa') { c.done = true; return; }
      if (c.readyCount >= 2 && !c.done) {
        c.t += dt; c.change -= dt;
        if (c.change <= 0) {
          c.talks = 1 - c.talks; c.change = 1.4 + G.rnd() * 1.4;
          var who = c.talks ? c.a : c.b;
          balloon(G, who, CHAT_ICONS[Math.floor(G.rnd() * CHAT_ICONS.length)], ['#d1495b', '#2a7de1', '#2a9d4e', '#c97a00'][Math.floor(G.rnd() * 4)], c.change - 0.1);
        }
        if (c.t >= c.dur) c.done = true;
      }
    });
    G.agents.forEach(function (a) {
      a.t += dt;
      if (a.bubble && a.bubble.fino <= G.t) a.bubble = null;
      a.eyes -= dt; if (a.eyes < -3.2 - (a.index % 3)) a.eyes = 0.14;
      run(G, a, dt, function (e) { emptyWhen(G, e); });
    });
    G.coffeeUse = G.agents.some(function (a) { return a.pose === 'bevi' && a.mode === 'pausa'; });
    G.gameUse = G.agents.some(function (a) { return a.pose === 'gioca'; });
    nextDelivery(G);
    G.colleagues.forEach(function (k) {
      k.t += dt;
      if (k.bubble && k.bubble.fino <= G.t) k.bubble = null;
      run(G, k, dt, function () { });
    });
    G.colleagues = G.colleagues.filter(function (k) { return !k.via; });
    if (U.OS) U.OS.step(G, dt);
    robotStep(G, G.robot, dt);
    catStep(G, G.cat, dt);
    catStep(G, G.cat2, dt);
  };

  // Chi aveva chiesto meno movimento sceglie di vederlo: i personaggi ripartono da dove stanno.
  game.prototype.dissolve = function () {
    var G = this; G.reduced = false;
    G.agents.forEach(function (a) { interrupt(G, a); a.mode = 'pausa'; reevaluate(G, a, true); });
  };

  // Per i test e per guardare: cosa fa ognuno adesso.
  game.prototype.diag = function () {
    return this.agents.map(function (a) { return { role: a.role, mode: a.mode, activity: a.activity, pose: a.pose, x: Math.round(a.x), y: Math.round(a.y), walk: a.walk }; });
  };
})(U);
