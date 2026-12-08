// L'interfaccia a fianco del canvas: la scheda che si apre cliccando, gli avvisi, l'elenco in testo e la lista delle consegne.
// Ogni testo che arriva dai dati (titoli, nomi) entra nella pagina SOLO come testo (textContent): mai come markup.
(function (U) {
  'use strict';
  var TITLES = { responsabile: 'Responsabile', dev: 'Dev', reviewer: 'Reviewer', collaudatore: 'Collaudatore', mentore: 'Mentore', supervisore: 'Supervisore' };
  // Chi e' ciascun ruolo, in una riga (dai brief dei ruoli): serve a chi guarda e non sa chi sia, per esempio il mentore.
  var DESCRIPTIONS = {
    responsabile: 'Prende la richiesta, decide quello che il repo sa decidere e la segue fino alla PR e al deploy in Test.',
    dev: 'Implementa la card in un worktree, con i test.',
    reviewer: 'Rivede le modifiche prima della PR: correttezza e regole di sviluppo.',
    collaudatore: 'Prova la card nell\'ambiente di Test.',
    mentore: 'Parte quando un superiore corregge un ruolo: ricava la lezione e la scrive nella memoria di quel ruolo. Non tocca il codice delle card.'
  };
  U.roleDescription = function (r) { return DESCRIPTIONS[r] || ''; };
  U.roleTitle = function (r) { return TITLES[r] || (String(r).charAt(0).toUpperCase() + String(r).slice(1)); };

  function el(tag, text, cssClass) {
    var e = document.createElement(tag);
    if (text !== undefined && text !== null) e.textContent = String(text);
    if (cssClass) e.className = cssClass;
    return e;
  }
  // Un collegamento solo se l'indirizzo e' http o https: un indirizzo dei dati non puo' essere uno script.
  function link(text, url) {
    if (typeof url === 'string' && /^https?:\/\//i.test(url)) {
      var a = el('a', text); a.href = url; a.target = '_blank'; a.rel = 'noopener noreferrer'; return a;
    }
    return el('span', text);
  }
  function cardTitle(t) { return t ? String(t) : '(senza titolo)'; }
  function line(list, label, value) {
    var li = el('li'); li.appendChild(el('strong', label + ': ')); li.appendChild(typeof value === 'object' && value ? value : document.createTextNode(String(value))); list.appendChild(li);
  }
  function cardLink(c) { return link('#' + c.id + ' ' + cardTitle(c.title), c.urlCard); }
  function time(s) { var d = new Date(s); return isNaN(d) ? '?' : d.toLocaleString('it-IT'); }
  function percent(v) { return (v === null || v === undefined) ? '?' : Math.round(v * 100) + '%'; }

  // La voce di "Da fare tu" per una card: dice perche' Titolare e' aspettato (verbo e testo vengono dal dato).
  function entryOf(m, id) { return (m.forYouToDo || []).filter(function (v) { return v.id === id; })[0] || null; }
  function servesWhat(v) { return v ? (v.verb || '') + (v.text ? ': ' + v.text : '') : ''; }

  U.quotaText = function (q) {
    if (!q) return '';
    if (q.state === 'riserva') return 'Riserva settimanale raggiunta: uso ' + percent(q.usage) + ', soglia ' + percent(q.threshold) + '. Lo smistatore e\' in pausa e non lancia sessioni nuove fino al ' + time(q.fino) + '.';
    if (q.state === 'limite') {
      var which = q.window === 'cinqueOre' ? 'delle 5 ore' : (q.window === 'settimana' ? 'settimanale' : 'di token');
      var used = (q.windowUsage !== null && q.windowUsage !== undefined) ? ' (usato ' + percent(q.windowUsage) + ')' : '';
      return 'Pausa per il limite ' + which + used + ': lo smistatore non lancia sessioni nuove fino al ' + time(q.fino) + '. Non e la riserva settimanale.';
    }
    // la soglia che conta e quella effettiva della vista: alzata a mano fino al reset, o la riserva ignorata
    if (q.state === 'libera') return 'Quota: uso ' + percent(q.usage) + ', soglia ' + percent(q.threshold) + (q.raised ? ' (alzata dalla vista fino al reset)' : '') + (q.ignored ? '; riserva ignorata fino al reset' : '') + '.';
    return 'Quota: non si sa (nessuna lettura).';
  };

  // La frase vera su un personaggio: la stessa informazione del disegno, in testo. Nessun movimento di scena.
  U.characterSentence = function (p, lineup, m) {
    var parts = [];
    if (p.session) parts.push('al lavoro sulla card #' + p.session.id + ' ' + cardTitle(p.session.title));
    else parts.push('nessuna sessione in corso');
    if (lineup) { var v = m ? entryOf(m, lineup.id) : null; parts.push('aspetta Titolare sulla card #' + lineup.id + (v ? ' ' + cardTitle(v.title) + ' (' + servesWhat(v) + ')' : '')); }
    parts.push(p.totalQueue + ' card in coda');
    return parts.join(' \u00b7 ');
  };
  // la riga dell'elenco con i collegamenti alle card (sessione e card che aspetta Titolare)
  U.characterLine = function (p, lineup, m) {
    var f = document.createDocumentFragment();
    function sep() { f.appendChild(document.createTextNode(' \u00b7 ')); }
    if (p.session) { f.appendChild(document.createTextNode('al lavoro sulla card ')); f.appendChild(cardLink(p.session)); }
    else f.appendChild(document.createTextNode('nessuna sessione in corso'));
    if (lineup) {
      var v = entryOf(m, lineup.id); sep();
      f.appendChild(document.createTextNode('aspetta Titolare sulla card '));
      f.appendChild(cardLink(v || { id: lineup.id, title: null, urlCard: null }));
      if (v) f.appendChild(document.createTextNode(' \u2014 ' + servesWhat(v)));
    }
    var others = m ? (m.otherSessions || []).filter(function (x) { return x.role === p.role; }) : [];
    if (others.length) {
      sep(); f.appendChild(document.createTextNode((others.length === 1 ? 'un\'altra sessione su ' : others.length + ' altre sessioni su ')));
      others.forEach(function (x, i) { if (i) f.appendChild(document.createTextNode(', ')); f.appendChild(cardLink(x)); });
    }
    sep(); f.appendChild(document.createTextNode(p.totalQueue + ' card in coda'));
    return f;
  };

  U.tab = function (G, hit) {
    var m = G.model, f = document.createDocumentFragment();
    if (!m) return f;
    if (hit.type === 'persona') {
      var p = m.characters.filter(function (x) { return x.role === hit.ref; })[0];
      if (!p) return f;
      var lineup = (m.lineup || []).filter(function (x) { return x.role === p.role; })[0];
      f.appendChild(el('h2', U.roleTitle(p.role)));
      if (U.roleDescription(p.role)) f.appendChild(el('p', U.roleDescription(p.role), 'nota'));
      var ul = el('ul');
      if (p.session) {
        var s = p.session;
        line(ul, 'Sta lavorando su', cardLink(s));
        if (s.task) line(ul, 'Task', 'n. ' + s.task + (s.taskTitle ? ': ' + s.taskTitle : ''));
        if (s.minutes !== null && s.minutes !== undefined) line(ul, 'Sessione aperta da', s.minutes + ' minuti');
        line(ul, 'Token usati', s.tokenText ? s.tokenText : 'non ancora letti');
        var others = (m.otherSessions || []).filter(function (x) { return x.role === p.role; });
        if (others.length) {
          var links = el('span');
          others.forEach(function (x, i) { if (i) links.appendChild(document.createTextNode(', ')); links.appendChild(cardLink(x)); });
          line(ul, 'Altre sessioni dello stesso ruolo (al tavolo dei portatili)', links);
        }
      } else {
        line(ul, 'Sessione', 'nessuna in corso');
      }
      if (lineup) {
        var vf = entryOf(m, lineup.id);
        line(ul, 'Aspetta Titolare sulla card', vf ? cardLink(vf) : '#' + lineup.id);
        if (vf) line(ul, 'Cosa serve', servesWhat(vf));
      }
      line(ul, 'Card in coda per questo ruolo', p.totalQueue);
      f.appendChild(ul);
      f.appendChild(el('p', 'La scheda dice cosa fa davvero lo smistatore. Quando non ha una sessione, quello che fa nell\'ufficio e\' solo scena.', 'nota'));
    } else if (hit.type === 'collega') {
      var k = (m.otherSessions || []).filter(function (x) { return x.role + '#' + x.id === hit.ref; })[0];
      if (!k) return f;
      f.appendChild(el('h2', U.roleTitle(k.role) + ' \u2014 un\'altra sessione'));
      f.appendChild(el('p', 'Una persona per sessione: questa e una sessione in piu dello stesso ruolo. Lavora al tavolo dei portatili o, se il tavolo e pieno, nell\'open space.', 'nota'));
      var ulk = el('ul');
      line(ulk, 'Sta lavorando su', cardLink(k));
      if (k.task) line(ulk, 'Task', 'n. ' + k.task + (k.taskTitle ? ': ' + k.taskTitle : ''));
      if (k.minutes !== null && k.minutes !== undefined) line(ulk, 'Sessione aperta da', k.minutes + ' minuti');
      line(ulk, 'Token usati', k.tokenText ? k.tokenText : 'non ancora letti');
      f.appendChild(ulk);
    } else if (hit.type === 'coda') {
      var q = m.characters.filter(function (x) { return x.role === hit.ref; })[0];
      if (!q) return f;
      f.appendChild(el('h2', 'Coda del ' + U.roleTitle(q.role).toLowerCase() + ': ' + q.totalQueue));
      var ul2 = el('ul');
      q.queue.forEach(function (c) { var li = el('li'); li.appendChild(cardLink(c)); ul2.appendChild(li); });
      if (!q.queue.length) ul2.appendChild(el('li', 'Nessuna card in coda.'));
      f.appendChild(ul2);
    } else if (hit.type === 'porta') {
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
    } else if (hit.type === 'robot') {
      f.appendChild(el('h2', 'Smistatore'));
      var ul4 = el('ul'), g = m.dispatcher;
      line(ul4, 'Adesso', g.inCycle === true ? 'sta facendo il giro' : (g.inCycle === false ? 'non sta girando' : 'non si sa se sta girando'));
      if (g.lastCycle) line(ul4, 'Ultimo giro', g.lastCycle);
      if (g.nextCycle) line(ul4, 'Prossimo giro', g.nextCycle);
      line(ul4, 'Quota', U.quotaText(m.quota));
      f.appendChild(ul4);
    } else if (hit.type === 'bacheca') {
      f.appendChild(el('h2', 'La board'));
      if (!m.board) f.appendChild(el('p', 'Azure DevOps non risponde: i numeri non si conoscono.', 'nota'));
      else {
        var ul5 = el('ul');
        m.board.forEach(function (c) { line(ul5, c.title, c.count); });
        f.appendChild(ul5);
        f.appendChild(el('p', 'Le card che lo smistatore vede, per fase.', 'nota'));
      }
    }
    return f;
  };

  // I testi sempre visibili sotto la scena: chi fa cosa (vero) e le consegne in corso.
  U.fillList = function (ul, G, open) {
    while (ul.firstChild) ul.removeChild(ul.firstChild);
    var m = G.model; if (!m) return;
    m.characters.forEach(function (p) {
      var li = el('li'), b = el('button', U.roleTitle(p.role)); b.type = 'button'; b.className = 'tasto';
      b.addEventListener('click', function () { open({ type: 'persona', ref: p.role }); });
      li.appendChild(b);
      li.appendChild(document.createTextNode(' ')); li.appendChild(U.characterLine(p, (m.lineup || []).filter(function (x) { return x.role === p.role; })[0], m));
      ul.appendChild(li);
    });
    function areaEntry(text, hit, sentence) {
      var li = el('li'), b = el('button', text); b.type = 'button'; b.className = 'tasto';
      b.addEventListener('click', function () { open(hit); }); li.appendChild(b); li.appendChild(document.createTextNode(' ' + sentence)); ul.appendChild(li);
    }
    areaEntry('Da fare tu', { type: 'porta' }, m.adoError ? 'non si sa (Azure DevOps non risponde)' : m.forYouToDo.length + (m.forYouToDo.length === 1 ? ' voce' : ' voci'));
    var g = m.dispatcher;
    areaEntry('Smistatore', { type: 'robot' }, g.inCycle === true ? 'sta facendo il giro' : (g.inCycle === false ? 'non sta girando' : 'non si sa se sta girando'));
    areaEntry('Board', { type: 'bacheca' }, m.board ? m.board.reduce(function (n, c) { return n + c.count; }, 0) + ' card' : 'non si sa');
  };
  U.fillDeliveries = function (ul, G) {
    while (ul.firstChild) ul.removeChild(ul.firstChild);
    var m = G.model; if (!m) return;
    m.deliveries.forEach(function (c) {
      var direction = c.direction === 'indietro' ? 'RIMANDO INDIETRO' : (c.direction === 'avanti' ? 'Consegna' : 'Passaggio');
      var li = el('li', direction + ': ', c.direction === 'indietro' ? 'indietro' : 'avanti'); li.appendChild(cardLink(c));
      li.appendChild(document.createTextNode(' — ' + U.roleTitle(c.from) + ' → ' + U.roleTitle(c.to)));
      ul.appendChild(li);
    });
    if (!m.deliveries.length) ul.appendChild(el('li', 'Nessuna consegna recente.'));
  };

  // Gli avvisi in testo sopra la scena. tipo: 'allarme' (rosso), 'pausa' (arancio), 'nota'.
  U.fillNotices = function (box, entries) {
    while (box.firstChild) box.removeChild(box.firstChild);
    entries.forEach(function (v) {
      var p = el('p', v.text + (v.action ? ' ' : ''), 'avviso ' + v.type);
      if (v.action) { var b = el('button', v.action.text); b.type = 'button'; b.addEventListener('click', v.action.f); p.appendChild(b); }
      box.appendChild(p);
    });
  };
  U.el = el;
})(U);
