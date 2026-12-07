// L'interfaccia a fianco del canvas: la scheda che si apre cliccando, gli avvisi, l'elenco in testo e la lista delle consegne.
// Ogni testo che arriva dai dati (titoli, nomi) entra nella pagina SOLO come testo (textContent): mai come markup.
(function (U) {
  'use strict';
  var TITOLI = { responsabile: 'Responsabile', dev: 'Dev', reviewer: 'Reviewer', collaudatore: 'Collaudatore', mentore: 'Mentore', supervisore: 'Supervisore' };
  // Chi e' ciascun ruolo, in una riga (dai brief dei ruoli): serve a chi guarda e non sa chi sia, per esempio il mentore.
  var DESCRIZIONI = {
    responsabile: 'Prende la richiesta, decide quello che il repo sa decidere e la segue fino alla PR e al deploy in Test.',
    dev: 'Implementa la card in un worktree, con i test.',
    reviewer: 'Rivede le modifiche prima della PR: correttezza e regole di sviluppo.',
    collaudatore: 'Prova la card nell\'ambiente di Test.',
    mentore: 'Parte quando un superiore corregge un ruolo: ricava la lezione e la scrive nella memoria di quel ruolo. Non tocca il codice delle card.'
  };
  U.descrizioneRuolo = function (r) { return DESCRIZIONI[r] || ''; };
  U.titoloRuolo = function (r) { return TITOLI[r] || (String(r).charAt(0).toUpperCase() + String(r).slice(1)); };

  function el(tag, testo, classe) {
    var e = document.createElement(tag);
    if (testo !== undefined && testo !== null) e.textContent = String(testo);
    if (classe) e.className = classe;
    return e;
  }
  // Un collegamento solo se l'indirizzo e' http o https: un indirizzo dei dati non puo' essere uno script.
  function collegamento(testo, url) {
    if (typeof url === 'string' && /^https?:\/\//i.test(url)) {
      var a = el('a', testo); a.href = url; a.target = '_blank'; a.rel = 'noopener noreferrer'; return a;
    }
    return el('span', testo);
  }
  function titolo(t) { return t ? String(t) : '(senza titolo)'; }
  function riga(lista, etichetta, valore) {
    var li = el('li'); li.appendChild(el('strong', etichetta + ': ')); li.appendChild(typeof valore === 'object' && valore ? valore : document.createTextNode(String(valore))); lista.appendChild(li);
  }
  function cardLink(c) { return collegamento('#' + c.id + ' ' + titolo(c.title), c.urlCard); }
  function ora(s) { var d = new Date(s); return isNaN(d) ? '?' : d.toLocaleString('it-IT'); }
  function percento(v) { return (v === null || v === undefined) ? '?' : Math.round(v * 100) + '%'; }

  // La voce di "Da fare tu" per una card: dice perche' Titolare e' aspettato (verbo e testo vengono dal dato).
  function voceDi(m, id) { return (m.forYouToDo || []).filter(function (v) { return v.id === id; })[0] || null; }
  function cosaServe(v) { return v ? (v.verb || '') + (v.text ? ': ' + v.text : '') : ''; }

  U.testoQuota = function (q) {
    if (!q) return '';
    if (q.state === 'riserva') return 'Riserva settimanale raggiunta: uso ' + percento(q.usage) + ', soglia ' + percento(q.threshold) + '. Lo smistatore e\' in pausa e non lancia sessioni nuove fino al ' + ora(q.fino) + '.';
    if (q.state === 'limite') {
      var quale = q.window === 'cinqueOre' ? 'delle 5 ore' : (q.window === 'settimana' ? 'settimanale' : 'di token');
      var usato = (q.windowUsage !== null && q.windowUsage !== undefined) ? ' (usato ' + percento(q.windowUsage) + ')' : '';
      return 'Pausa per il limite ' + quale + usato + ': lo smistatore non lancia sessioni nuove fino al ' + ora(q.fino) + '. Non e la riserva settimanale.';
    }
    // la soglia che conta e quella effettiva della vista: alzata a mano fino al reset, o la riserva ignorata
    if (q.state === 'libera') return 'Quota: uso ' + percento(q.usage) + ', soglia ' + percento(q.threshold) + (q.raised ? ' (alzata dalla vista fino al reset)' : '') + (q.ignored ? '; riserva ignorata fino al reset' : '') + '.';
    return 'Quota: non si sa (nessuna lettura).';
  };

  // La frase vera su un personaggio: la stessa informazione del disegno, in testo. Nessun movimento di scena.
  U.frasePersonaggio = function (p, fila, m) {
    var parti = [];
    if (p.session) parti.push('al lavoro sulla card #' + p.session.id + ' ' + titolo(p.session.title));
    else parti.push('nessuna sessione in corso');
    if (fila) { var v = m ? voceDi(m, fila.id) : null; parti.push('aspetta Titolare sulla card #' + fila.id + (v ? ' ' + titolo(v.title) + ' (' + cosaServe(v) + ')' : '')); }
    parti.push(p.totalQueue + ' card in coda');
    return parti.join(' \u00b7 ');
  };
  // la riga dell'elenco con i collegamenti alle card (sessione e card che aspetta Titolare)
  U.rigaPersonaggio = function (p, fila, m) {
    var f = document.createDocumentFragment();
    function sep() { f.appendChild(document.createTextNode(' \u00b7 ')); }
    if (p.session) { f.appendChild(document.createTextNode('al lavoro sulla card ')); f.appendChild(cardLink(p.session)); }
    else f.appendChild(document.createTextNode('nessuna sessione in corso'));
    if (fila) {
      var v = voceDi(m, fila.id); sep();
      f.appendChild(document.createTextNode('aspetta Titolare sulla card '));
      f.appendChild(cardLink(v || { id: fila.id, title: null, urlCard: null }));
      if (v) f.appendChild(document.createTextNode(' \u2014 ' + cosaServe(v)));
    }
    var altre = m ? (m.otherSessions || []).filter(function (x) { return x.role === p.role; }) : [];
    if (altre.length) {
      sep(); f.appendChild(document.createTextNode((altre.length === 1 ? 'un\'altra sessione su ' : altre.length + ' altre sessioni su ')));
      altre.forEach(function (x, i) { if (i) f.appendChild(document.createTextNode(', ')); f.appendChild(cardLink(x)); });
    }
    sep(); f.appendChild(document.createTextNode(p.totalQueue + ' card in coda'));
    return f;
  };

  U.scheda = function (G, hit) {
    var m = G.modello, f = document.createDocumentFragment();
    if (!m) return f;
    if (hit.tipo === 'persona') {
      var p = m.characters.filter(function (x) { return x.role === hit.rif; })[0];
      if (!p) return f;
      var fila = (m.lineup || []).filter(function (x) { return x.role === p.role; })[0];
      f.appendChild(el('h2', U.titoloRuolo(p.role)));
      if (U.descrizioneRuolo(p.role)) f.appendChild(el('p', U.descrizioneRuolo(p.role), 'nota'));
      var ul = el('ul');
      if (p.session) {
        var s = p.session;
        riga(ul, 'Sta lavorando su', cardLink(s));
        if (s.task) riga(ul, 'Task', 'n. ' + s.task + (s.taskTitle ? ': ' + s.taskTitle : ''));
        if (s.minutes !== null && s.minutes !== undefined) riga(ul, 'Sessione aperta da', s.minutes + ' minuti');
        riga(ul, 'Token usati', s.tokenText ? s.tokenText : 'non ancora letti');
        var altre = (m.otherSessions || []).filter(function (x) { return x.role === p.role; });
        if (altre.length) {
          var la = el('span');
          altre.forEach(function (x, i) { if (i) la.appendChild(document.createTextNode(', ')); la.appendChild(cardLink(x)); });
          riga(ul, 'Altre sessioni dello stesso ruolo (al tavolo dei portatili)', la);
        }
      } else {
        riga(ul, 'Sessione', 'nessuna in corso');
      }
      if (fila) {
        var vf = voceDi(m, fila.id);
        riga(ul, 'Aspetta Titolare sulla card', vf ? cardLink(vf) : '#' + fila.id);
        if (vf) riga(ul, 'Cosa serve', cosaServe(vf));
      }
      riga(ul, 'Card in coda per questo ruolo', p.totalQueue);
      f.appendChild(ul);
      f.appendChild(el('p', 'La scheda dice cosa fa davvero lo smistatore. Quando non ha una sessione, quello che fa nell\'ufficio e\' solo scena.', 'nota'));
    } else if (hit.tipo === 'collega') {
      var k = (m.otherSessions || []).filter(function (x) { return x.role + '#' + x.id === hit.rif; })[0];
      if (!k) return f;
      f.appendChild(el('h2', U.titoloRuolo(k.role) + ' \u2014 un\'altra sessione'));
      f.appendChild(el('p', 'Una persona per sessione: questa e una sessione in piu dello stesso ruolo. Lavora al tavolo dei portatili o, se il tavolo e pieno, nell\'open space.', 'nota'));
      var ulk = el('ul');
      riga(ulk, 'Sta lavorando su', cardLink(k));
      if (k.task) riga(ulk, 'Task', 'n. ' + k.task + (k.taskTitle ? ': ' + k.taskTitle : ''));
      if (k.minutes !== null && k.minutes !== undefined) riga(ulk, 'Sessione aperta da', k.minutes + ' minuti');
      riga(ulk, 'Token usati', k.tokenText ? k.tokenText : 'non ancora letti');
      f.appendChild(ulk);
    } else if (hit.tipo === 'coda') {
      var q = m.characters.filter(function (x) { return x.role === hit.rif; })[0];
      if (!q) return f;
      f.appendChild(el('h2', 'Coda del ' + U.titoloRuolo(q.role).toLowerCase() + ': ' + q.totalQueue));
      var ul2 = el('ul');
      q.coda.forEach(function (c) { var li = el('li'); li.appendChild(cardLink(c)); ul2.appendChild(li); });
      if (!q.coda.length) ul2.appendChild(el('li', 'Nessuna card in coda.'));
      f.appendChild(ul2);
    } else if (hit.tipo === 'porta') {
      f.appendChild(el('h2', 'Da fare tu: ' + m.forYouToDo.length));
      if (m.adoError) f.appendChild(el('p', 'Azure DevOps non risponde: le voci non si conoscono.', 'nota'));
      var ul3 = el('ul');
      m.forYouToDo.forEach(function (v) {
        var li = el('li'); li.appendChild(cardLink(v));
        li.appendChild(document.createTextNode(' — ' + (v.verb || '') + (v.text ? ': ' + v.text : '') + (v.stops ? ' (tiene ferma la card)' : '')));
        ul3.appendChild(li);
      });
      if (!m.forYouToDo.length && !m.adoError) ul3.appendChild(el('li', 'Niente da fare per te.'));
      f.appendChild(ul3);
    } else if (hit.tipo === 'robot') {
      f.appendChild(el('h2', 'Smistatore'));
      var ul4 = el('ul'), g = m.dispatcher;
      riga(ul4, 'Adesso', g.inCycle === true ? 'sta facendo il giro' : (g.inCycle === false ? 'non sta girando' : 'non si sa se sta girando'));
      if (g.lastCycle) riga(ul4, 'Ultimo giro', g.lastCycle);
      if (g.nextCycle) riga(ul4, 'Prossimo giro', g.nextCycle);
      riga(ul4, 'Quota', U.testoQuota(m.quota));
      f.appendChild(ul4);
    } else if (hit.tipo === 'bacheca') {
      f.appendChild(el('h2', 'La board'));
      if (!m.board) f.appendChild(el('p', 'Azure DevOps non risponde: i numeri non si conoscono.', 'nota'));
      else {
        var ul5 = el('ul');
        m.board.forEach(function (c) { riga(ul5, c.title, c.count); });
        f.appendChild(ul5);
        f.appendChild(el('p', 'Le card che lo smistatore vede, per fase.', 'nota'));
      }
    }
    return f;
  };

  // I testi sempre visibili sotto la scena: chi fa cosa (vero) e le consegne in corso.
  U.riempiElenco = function (ul, G, apri) {
    while (ul.firstChild) ul.removeChild(ul.firstChild);
    var m = G.modello; if (!m) return;
    m.characters.forEach(function (p) {
      var li = el('li'), b = el('button', U.titoloRuolo(p.role)); b.type = 'button'; b.className = 'tasto';
      b.addEventListener('click', function () { apri({ tipo: 'persona', rif: p.role }); });
      li.appendChild(b);
      li.appendChild(document.createTextNode(' ')); li.appendChild(U.rigaPersonaggio(p, (m.lineup || []).filter(function (x) { return x.role === p.role; })[0], m));
      ul.appendChild(li);
    });
    function voce(testo, hit, frase) {
      var li = el('li'), b = el('button', testo); b.type = 'button'; b.className = 'tasto';
      b.addEventListener('click', function () { apri(hit); }); li.appendChild(b); li.appendChild(document.createTextNode(' ' + frase)); ul.appendChild(li);
    }
    voce('Da fare tu', { tipo: 'porta' }, m.adoError ? 'non si sa (Azure DevOps non risponde)' : m.forYouToDo.length + (m.forYouToDo.length === 1 ? ' voce' : ' voci'));
    var g = m.dispatcher;
    voce('Smistatore', { tipo: 'robot' }, g.inCycle === true ? 'sta facendo il giro' : (g.inCycle === false ? 'non sta girando' : 'non si sa se sta girando'));
    voce('Board', { tipo: 'bacheca' }, m.board ? m.board.reduce(function (n, c) { return n + c.count; }, 0) + ' card' : 'non si sa');
  };
  U.riempiConsegne = function (ul, G) {
    while (ul.firstChild) ul.removeChild(ul.firstChild);
    var m = G.modello; if (!m) return;
    m.deliveries.forEach(function (c) {
      var verso = c.direction === 'indietro' ? 'RIMANDO INDIETRO' : (c.direction === 'avanti' ? 'Consegna' : 'Passaggio');
      var li = el('li', verso + ': ', c.direction === 'indietro' ? 'indietro' : 'avanti'); li.appendChild(cardLink(c));
      li.appendChild(document.createTextNode(' — ' + U.titoloRuolo(c.from) + ' → ' + U.titoloRuolo(c.to)));
      ul.appendChild(li);
    });
    if (!m.deliveries.length) ul.appendChild(el('li', 'Nessuna consegna recente.'));
  };

  // Gli avvisi in testo sopra la scena. tipo: 'allarme' (rosso), 'pausa' (arancio), 'nota'.
  U.riempiAvvisi = function (box, voci) {
    while (box.firstChild) box.removeChild(box.firstChild);
    voci.forEach(function (v) {
      var p = el('p', v.testo + (v.azione ? ' ' : ''), 'avviso ' + v.tipo);
      if (v.azione) { var b = el('button', v.azione.testo); b.type = 'button'; b.addEventListener('click', v.azione.f); p.appendChild(b); }
      box.appendChild(p);
    });
  };
  U.el = el;
})(U);
