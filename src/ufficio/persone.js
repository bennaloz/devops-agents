// I personaggi: un disegno per ruolo (colori e dettagli diversi, riconoscibili a colpo d'occhio), il robot dello smistatore e il gatto.
// Tutto con rettangoli: nessuna immagine. Le posizioni sono i piedi al centro (x, y).
(function (U) {
  'use strict';
  function R(c, x, y, w, h, tint) { c.fillStyle = tint; c.fillRect(Math.round(x), Math.round(y), w, h); }

  var BASE = { skin: '#f2c6a0', hair: '#3b2a1a', top: '#777777', detail: '#bbbbbb', trousers: '#33384a', shoes: '#1d1b2b', acc: '' };
  U.styles = {
    responsabile: { skin: '#f2c6a0', hair: '#4a2f1b', top: '#7a4fd1', detail: '#c9b6f7', acc: 'cravatta', abbreviation: 'RESP' },
    dev: { skin: '#e0a97f', hair: '#1d1d1d', top: '#2a9d8f', detail: '#8fe0d4', acc: 'cuffie', abbreviation: 'DEV' },
    reviewer: { skin: '#f6d3b3', hair: '#e9c46a', top: '#e76f51', detail: '#ffd0c2', acc: 'occhiali', abbreviation: 'REV' },
    collaudatore: { skin: '#c68642', hair: '#2b2b2b', top: '#f4f1ea', detail: '#2a9d4e', acc: 'camice', abbreviation: 'COLL' },
    mentore: { skin: '#f0c9a6', hair: '#c9ccd1', top: '#8a5a2b', detail: '#d9b27c', acc: 'barba', abbreviation: 'MENT' },
    titolare: { skin: '#f0c9a6', hair: '#5a3a22', top: '#3a6ea5', detail: '#a9c8e8', acc: '', abbreviation: 'RIC' }
  };
  U.style = function (role) {
    var s = U.styles[role];
    if (s) return Object.assign({}, BASE, s);
    // un ruolo nuovo, senza disegno suo: colore dal nome, sigla dalle prime lettere
    var h = 0; for (var i = 0; i < role.length; i++) h = (h * 31 + role.charCodeAt(i)) % 360;
    return Object.assign({}, BASE, { top: 'hsl(' + h + ',55%,50%)', detail: 'hsl(' + h + ',55%,75%)', hair: '#2b2b2b', abbreviation: role.slice(0, 4).toUpperCase() });
  };

  // o: { x, y, dir ('d','u','l','r'), passo (0-3), cammina, posa, t (secondi), stile }
  // pose: 'in piedi', 'scrivania' (digita; con seduto: true sta seduto di schiena), 'stira', 'bevi', 'gioca', 'divano', 'dorme', 'parla'
  U.person = function (c, o) {
    var s = o.style, x = Math.round(o.x), y = Math.round(o.y), dir = o.dir, pose = o.pose || 'in piedi';
    var cam = !!o.walk, step = o.step | 0;
    var sitting = !!o.sitting, divano = pose === 'divano' || pose === 'dorme';
    R(c, x - 5, y - 1, 10, 2, 'rgba(0,0,0,0.22)');
    var lift = cam && (step % 2 === 1) ? 1 : 0;      // il corpo sale un pixel a ogni mezzo passo
    var by = y - lift;
    var dy = sitting ? 3 : (divano ? 2 : 0);          // da seduti si sta piu in basso
    // gambe
    if (!sitting) {
      var sLong = 3, dLong = 3;
      if (cam) { if (step === 0) dLong = 2; else if (step === 2) sLong = 2; }
      if (divano) { R(c, x - 3, y - 3, 3, 2, s.trousers); R(c, x + 1, y - 3, 3, 2, s.trousers); R(c, x - 3, y - 1, 3, 1, s.shoes); R(c, x + 1, y - 1, 3, 1, s.shoes); }
      else {
        R(c, x - 3, y - sLong, 3, sLong, s.trousers); R(c, x + 1, y - dLong, 3, dLong, s.trousers);
        R(c, x - 3, y - 1, 3, 1, s.shoes); R(c, x + 1, y - 1, 3, 1, s.shoes);
      }
    }
    // busto e braccia
    var ty = by - 9 + dy;
    R(c, x - 4, ty, 8, 6, s.top);
    if (s.acc === 'camice') { R(c, x - 4, ty, 8, 1, s.detail); if (dir === 'd') R(c, x + 1, ty + 2, 2, 2, s.detail); }
    if (s.acc === 'cravatta' && dir === 'd') { R(c, x - 1, ty, 2, 4, '#d1495b'); R(c, x - 4, ty, 3, 1, s.detail); R(c, x + 1, ty, 3, 1, s.detail); }
    if (s.acc === 'cuffie' && dir === 'd') R(c, x - 4, ty + 5, 8, 1, s.detail);
    var bS = 0, bD = 0, t = o.t || 0;
    if (cam) { bS = step === 0 ? 1 : (step === 2 ? -1 : 0); bD = -bS; }
    var armOn = false, tazza = false;
    if (pose === 'stira') armOn = true;
    if (pose === 'bevi') tazza = true;
    if (pose === 'parla') { bD = (Math.floor(t * 3) % 2) ? -3 : 0; }
    if (pose === 'scrivania') { bS = (Math.floor(t * 9) % 2); bD = 1 - bS; }
    if (pose === 'gioca') { bS = (Math.floor(t * 8) % 2) * -1; bD = (Math.floor(t * 6) % 2) * -1; }
    if (armOn) {
      R(c, x - 6, ty - 8, 2, 9, s.top); R(c, x + 4, ty - 8, 2, 9, s.top); R(c, x - 6, ty - 10, 2, 2, s.skin); R(c, x + 4, ty - 10, 2, 2, s.skin);
    } else if (tazza) {
      R(c, x - 6, ty + 1, 2, 5, s.top); R(c, x + 4, ty - 3, 2, 6, s.top);
      R(c, x + 3, ty - 6, 4, 4, '#f5f5f5'); R(c, x + 4, ty - 5, 2, 2, '#6b4226');
    } else {
      R(c, x - 6, ty + 1 + bS, 2, 5, s.top); R(c, x + 4, ty + 1 + bD, 2, 5, s.top);
      R(c, x - 6, ty + 5 + bS, 2, 1, s.skin); R(c, x + 4, ty + 5 + bD, 2, 1, s.skin);
    }
    // testa
    var hy = by - 16 + dy + (o.pose === 'dorme' ? 1 : 0);
    R(c, x - 4, hy, 8, 7, s.skin);
    if (dir === 'u') {
      R(c, x - 4, hy, 8, 7, s.hair);
      if (s.acc === 'camice') R(c, x - 4, hy, 8, 3, s.detail);
    } else {
      R(c, x - 4, hy, 8, 3, s.hair);
      if (dir === 'd') { R(c, x - 4, hy + 3, 1, 2, s.hair); R(c, x + 3, hy + 3, 1, 2, s.hair); }
      if (dir === 'l') R(c, x + 1, hy + 3, 3, 3, s.hair);
      if (dir === 'r') R(c, x - 4, hy + 3, 3, 3, s.hair);
      if (s.acc === 'camice') { R(c, x - 4, hy, 8, 3, s.detail); R(c, x - 4, hy + 3, 8, 1, '#f2d34f'); }
      // occhi
      var closed = o.pose === 'dorme' || (o.blink);
      if (dir === 'd') {
        if (closed) { R(c, x - 3, hy + 4, 2, 1, '#1d1b2b'); R(c, x + 1, hy + 4, 2, 1, '#1d1b2b'); }
        else { R(c, x - 2, hy + 3, 1, 2, '#1d1b2b'); R(c, x + 1, hy + 3, 1, 2, '#1d1b2b'); }
      } else {
        var ex = dir === 'l' ? x - 3 : x + 2;
        if (closed) R(c, ex - (dir === 'l' ? 0 : 1), hy + 4, 2, 1, '#1d1b2b'); else R(c, ex, hy + 3, 1, 2, '#1d1b2b');
      }
      if (s.acc === 'occhiali') {
        if (dir === 'd') { R(c, x - 3, hy + 2, 3, 1, '#b3282d'); R(c, x + 1, hy + 2, 3, 1, '#b3282d'); R(c, x - 3, hy + 5, 3, 1, '#b3282d'); R(c, x + 1, hy + 5, 3, 1, '#b3282d'); }
        else R(c, dir === 'l' ? x - 4 : x + 1, hy + 2, 3, 1, '#b3282d');
      }
      if (s.acc === 'barba') {
        if (dir === 'd') { R(c, x - 3, hy + 5, 6, 2, '#e3e5e8'); }
        else R(c, dir === 'l' ? x - 4 : x + 1, hy + 5, 3, 2, '#e3e5e8');
      }
    }
    if (s.acc === 'cuffie') {
      R(c, x - 4, hy - 1, 8, 1, '#555a66');
      if (dir === 'd' || dir === 'u') { R(c, x - 5, hy + 2, 1, 4, '#555a66'); R(c, x + 4, hy + 2, 1, 4, '#555a66'); }
      else R(c, x - 1, hy + 2, 2, 4, '#555a66');
    }
    if (s.acc === 'barba' && dir === 'u') R(c, x - 4, hy + 3, 8, 3, s.hair);
    if (o.folder) U.folder(c, x, by - 6 + dy, o.folder.direction);
  };

  // La cartellina che si porta in mano: verde se si va avanti nel flusso, rossa con un segno se e un rimando indietro, azzurra
  // se il passaggio non e ne l'uno ne l'altro (il mentore). L'id lo scrive l'etichetta sopra la testa.
  U.folder = function (c, x, y, direction) {
    var tint = direction === 'indietro' ? '#d1495b' : (direction === 'avanti' ? '#3fae5a' : '#4a90d9');
    R(c, x - 5, y, 10, 7, '#1d1b2b'); R(c, x - 4, y + 1, 8, 5, tint); R(c, x - 4, y - 1, 4, 2, tint);
    R(c, x - 3, y + 2, 6, 1, 'rgba(255,255,255,0.7)');
    if (direction === 'indietro') R(c, x - 1, y + 3, 2, 2, '#ffffff');
  };

  // Lo smistatore: un robot a ruote. stato: 'riposo' (occhio blu), 'giro' (occhio verde, vassoio), 'dorme' (occhio spento).
  U.robot = function (c, o) {
    var x = Math.round(o.x), y = Math.round(o.y), t = o.t || 0;
    R(c, x - 6, y - 1, 12, 2, 'rgba(0,0,0,0.22)');
    var lift = o.walk && (Math.floor(t * 8) % 2) ? 1 : 0;
    R(c, x - 6, y - 3, 4, 3, '#2b2d3a'); R(c, x + 2, y - 3, 4, 3, '#2b2d3a');
    R(c, x - 5, y - 11 - lift, 10, 8, '#aab4c4'); R(c, x - 5, y - 4 - lift, 10, 1, '#7d8799');
    R(c, x - 4, y - 17 - lift, 8, 6, '#c7cfdc'); R(c, x - 4, y - 12 - lift, 8, 1, '#7d8799');
    var eye = o.state === 'giro' ? '#5fe08a' : (o.state === 'dorme' ? '#3a3f55' : '#57a8ff');
    R(c, x - 3, y - 15 - lift, 6, 2, '#1d1b2b'); R(c, x - 2, y - 15 - lift, 4, 2, eye);
    R(c, x, y - 21 - lift, 1, 4, '#7d8799');
    var led = o.state === 'dorme' ? '#5b2a2a' : (Math.floor(t * 2) % 2 ? '#ff6b6b' : '#8a2f2f');
    R(c, x - 1, y - 23 - lift, 3, 2, led);
    if (o.state === 'giro') { R(c, x - 6, y - 8 - lift, 3, 4, '#f4f1ea'); R(c, x - 6, y - 9 - lift, 3, 1, '#d9d4c7'); }
    R(c, x + 5, y - 8 - lift, 2, 2, '#aab4c4');
  };

  // Un gatto di casa. stato: 'cammina', 'siede', 'dorme'. dir: 'l' o 'r'. col e scuro: il mantello e le orecchie (il gatto rosso, se mancano).
  U.cat = function (c, o) {
    var x = Math.round(o.x), y = Math.round(o.y), t = o.t || 0, f = o.dir === 'l' ? -1 : 1, tint = o.tint || '#d98a3d', darken = o.darken || '#a8651f';
    R(c, x - 4, y - 1, 9, 2, 'rgba(0,0,0,0.2)');
    if (o.state === 'dorme') {
      R(c, x - 4, y - 4, 9, 4, tint); R(c, x - 5, y - 4, 2, 3, tint); R(c, x - 4, y - 5, 1, 1, darken); R(c, x - 2, y - 5, 1, 1, darken);
      R(c, x + 2, y - 3, 3, 1, darken);
      if (Math.floor(t * 1.2) % 2) R(c, x + 5, y - 7, 1, 1, '#ffffff');
      return;
    }
    var sw = Math.floor(t * 3) % 2;
    var step = o.state === 'cammina' ? Math.floor(t * 8) % 2 : 0;
    R(c, x - 3 * f - (f > 0 ? 0 : 3), y - 5, 6, 3, tint);
    R(c, x + 2 * f - (f > 0 ? 0 : 2), y - 7, 3, 3, tint);
    R(c, x + 2 * f - (f > 0 ? 0 : 2), y - 8, 1, 1, darken); R(c, x + 4 * f - (f > 0 ? 0 : 1), y - 8, 1, 1, darken);
    R(c, x - 3 * f - (f > 0 ? 0 : 3), y - 3, 1, 3 - step, tint); R(c, x + 1 * f - (f > 0 ? 0 : 1), y - 3, 1, 2 + step, tint);
    R(c, x - 4 * f - (f > 0 ? 0 : 1), y - 7 + sw, 1, 4, tint);
  };
})(U);
