// Il mondo: le misure dell'ufficio, la griglia dei posti dove si cammina e il percorso che evita mobili e muri.
// Niente DOM e niente disegno: ci si ragiona anche fuori dal browser.
(function (U) {
  'use strict';
  var W = 320, H = 224, T = 8, GW = W / T, GH = H / T;
  var M = { W: W, H: H, T: T, GW: GW, GH: GH };

  // Le scrivanie sono in fila contro il muro in alto, una per ruolo, nell'ordine in cui arrivano i personaggi.
  M.MAX_DESKS = 5;
  var DESK_X0 = 84, DESK_STEP = 34, DESK_W = 28;
  M.desk = function (i) {
    var x = DESK_X0 + i * DESK_STEP;
    return {
      x: x, y: 56, w: DESK_W, h: 12,
      monitor: { x: x + 3, y: 42, w: 22, h: 13 },
      sitting: { x: x + 14, y: 84 },
      visit: { x: x + 22, y: 92 },        // dove sta in piedi chi viene a portare qualcosa
      stack: { x: x + 22, y: 66 },
      support: { x: x + 2, y: 58 }        // dove si posa la cartellina consegnata
    };
  };

  // La stanza di Titolare, a destra: ci si entra solo con gli occhi, si fa la fila davanti alla porta.
  M.room = { x: 252, y: 0, w: 68, h: 128 };
  M.door = { x: 248, y: 96, w: 8, h: 24 };
  M.doorQueue = function (i) { return { x: 242 - i * 14, y: 116 }; };
  M.titolareDesk = { x: 270, y: 74, w: 36, h: 12 };
  M.titolareStack = { x: 274, y: 84 };
  M.noticeBoard = { x: 98, y: 2, w: 136, h: 40 };

  // Dove si fa cosa quando si e in pausa. Ogni posto ha un punto di arrivo (ax, ay: sempre in una cella libera) e, se serve, un punto
  // finale (x, y) in cui ci si infila (il divano). dir e dove si guarda.
  M.slots = {
    caffe: [{ ax: 302, ay: 182, x: 302, y: 182, dir: 'u' }],
    gioco: [{ ax: 272, ay: 182, x: 272, y: 182, dir: 'u' }],
    finestra: [{ ax: 24, ay: 62, x: 24, y: 62, dir: 'u' }, { ax: 42, ay: 62, x: 42, y: 62, dir: 'u' }, { ax: 60, ay: 62, x: 60, y: 62, dir: 'u' }],
    divano: [{ ax: 28, ay: 206, x: 28, y: 193, dir: 'd' }, { ax: 48, ay: 206, x: 48, y: 193, dir: 'd' }],
    chiacchiere: [
      [{ ax: 112, ay: 134, x: 112, y: 134, dir: 'r' }, { ax: 130, ay: 134, x: 130, y: 134, dir: 'l' }],
      [{ ax: 190, ay: 166, x: 190, y: 166, dir: 'r' }, { ax: 208, ay: 166, x: 208, y: 166, dir: 'l' }]
    ]
  };
  // Il tavolo dei portatili, contro il muro a sinistra: una persona per ogni sessione oltre la prima di un ruolo (la prima siede alla
  // scrivania del ruolo). Chi non trova posto e nell'open space, oltre la porta in basso a sinistra: da li si entra e si esce.
  M.TABLE_SEATS = 4;
  M.table = { x: 8, y: 68, w: 15, h: 57 };
  M.tableSlot = function (i) { var y = 80 + i * 14; return { ax: 28, ay: y, x: 28, y: y, dir: 'l' }; };
  M.openSpaceDoor = { x: 0, y: 158, w: 8, h: 16 };
  M.openSpaceEntrance = { ax: 14, ay: 167, x: 14, y: 167, dir: 'r' };
  M.station = { ax: 18, ay: 151, x: 18, y: 151, dir: 'd' };   // dove riposa lo smistatore
  M.cat = { x: 170, y: 190 };
  M.cat2 = { x: 112, y: 160 };   // il secondo gatto, grigio tigrato

  // La griglia: true dove non si passa.
  var block = new Array(GW * GH);
  function cell(x, y) { return { cx: Math.max(0, Math.min(GW - 1, Math.floor(x / T))), cy: Math.max(0, Math.min(GH - 1, Math.floor(y / T))) }; }
  M.cell = cell;
  function blockRett(x, y, w, h) {
    var a = cell(x, y), b = cell(x + w - 1, y + h - 1);
    for (var cy = a.cy; cy <= b.cy; cy++) for (var cx = a.cx; cx <= b.cx; cx++) block[cy * GW + cx] = true;
  }
  for (var i = 0; i < block.length; i++) block[i] = false;
  blockRett(0, 0, W, 56);                       // il muro in alto, con i monitor e la bacheca
  blockRett(0, 0, T, H);                        // il muro a sinistra
  blockRett(0, 208, W, 16);                     // il muro in basso
  blockRett(W - T, 0, T, H);                    // il muro a destra
  blockRett(M.room.x - 4, 0, M.room.w + 4, M.door.y);   // la stanza di Titolare, sopra la porta
  blockRett(M.room.x - 4, M.door.y + M.door.h, M.room.w + 4, 128 - M.door.y - M.door.h);   // e sotto
  blockRett(M.room.x + 4, M.door.y, M.room.w, M.door.h);   // dentro la stanza non si entra
  for (var s = 0; s < M.MAX_DESKS; s++) { var d = M.desk(s); blockRett(d.x, d.y, d.w, d.h + 3); }
  blockRett(14, 176, 48, 23);                   // il divano
  blockRett(289, 134, 24, 42);                  // l'angolo del caffe: bancone, macchina da espresso e insegna
  blockRett(262, 148, 20, 28);                  // la macchina da gioco
  blockRett(96, 188, 36, 20);                   // l'acquario
  blockRett(146, 130, 12, 22);                  // il refrigeratore
  blockRett(66, 48, 10, 18);                    // il cactus davanti alla finestra
  blockRett(M.table.x, M.table.y, M.table.w, M.table.h);   // il tavolo dei portatili
  blockRett(232, 194, 12, 14);                  // la pianta in basso
  blockRett(8, 130, 20, 8);                     // la stazione di ricarica dello smistatore (il retro)
  M.blocked = function (cx, cy) { return cx < 0 || cy < 0 || cx >= GW || cy >= GH || block[cy * GW + cx]; };

  // Il percorso piu breve fra due punti, in celle, con le diagonali solo se non tagliano un angolo. Restituisce i punti da toccare
  // (centri delle celle, senza quella di partenza) oppure null se non si arriva.
  var DIR = [[1, 0, 1], [-1, 0, 1], [0, 1, 1], [0, -1, 1], [1, 1, 1.41], [1, -1, 1.41], [-1, 1, 1.41], [-1, -1, 1.41]];
  M.path = function (x0, y0, x1, y1) {
    var a = cell(x0, y0), b = cell(x1, y1);
    var da = a.cy * GW + a.cx, end = b.cy * GW + b.cx;
    if (da === end) return [];
    var cost = new Array(GW * GH), previous = new Array(GW * GH), closed = new Array(GW * GH);
    for (var i = 0; i < cost.length; i++) { cost[i] = Infinity; previous[i] = -1; closed[i] = false; }
    cost[da] = 0;
    for (;;) {
      var cur = -1, mn = Infinity;
      for (var k = 0; k < cost.length; k++) if (!closed[k] && cost[k] < mn) { mn = cost[k]; cur = k; }
      if (cur < 0) return null;
      if (cur === end) break;
      closed[cur] = true;
      var cx = cur % GW, cy = Math.floor(cur / GW);
      for (var j = 0; j < DIR.length; j++) {
        var nx = cx + DIR[j][0], ny = cy + DIR[j][1];
        if (M.blocked(nx, ny)) continue;
        if (DIR[j][2] > 1 && (M.blocked(cx + DIR[j][0], cy) || M.blocked(cx, cy + DIR[j][1]))) continue;
        var n = ny * GW + nx, c = cost[cur] + DIR[j][2];
        if (c < cost[n]) { cost[n] = c; previous[n] = cur; }
      }
    }
    var cells = [];
    for (var p = end; p !== da; p = previous[p]) cells.push(p);
    cells.reverse();
    // si tengono solo i punti dove la direzione cambia: in linea retta si va dritti
    var points = [], lastDir = null;
    for (var q = 0; q < cells.length; q++) {
      var prevCell = q === 0 ? da : cells[q - 1];
      var dd = (cells[q] % GW - prevCell % GW) + ',' + (Math.floor(cells[q] / GW) - Math.floor(prevCell / GW));
      if (q > 0 && dd === lastDir) points[points.length - 1] = cellPoint(cells[q]);
      else points.push(cellPoint(cells[q]));
      lastDir = dd;
    }
    return points;
  };
  function cellPoint(n) { return { x: (n % GW) * T + T / 2, y: Math.floor(n / GW) * T + T - 1 }; }

  // Una cella libera a caso nel corridoio (per chi passeggia e per il gatto). rnd: numero casuale in [0,1).
  M.freeCell = function (rnd, minY) {
    for (var t = 0; t < 200; t++) {
      var cx = 2 + Math.floor(rnd() * (GW - 12)), cy = Math.floor((minY || 88) / T) + Math.floor(rnd() * 14);
      if (!M.blocked(cx, cy) && cy < GH - 3) return cellPoint(cy * GW + cx);
    }
    return { x: 160, y: 140 };
  };

  U.M = M;
})(U);
