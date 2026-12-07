// Il ciclo di gioco e il collegamento con i dati. Passo fisso, risoluzione interna bassa scalata a multipli interi, si ferma quando la scheda
// non si vede; con prefers-reduced-motion i personaggi stanno al loro posto. I dati: incorporati nella pagina (primo disegno) e riletti da
// ufficio.json; se sono fermi o il server non risponde la pagina lo scrive in chiaro, con l'ora dell'ultimo dato buono, e si ferma.
(function (U) {
  'use strict';
  var M = U.M, STEP = 1 / 30;
  var cv = document.getElementById('schermo'), c = cv.getContext('2d');
  c.imageSmoothingEnabled = false;
  var scene = document.getElementById('scena'), panel = document.getElementById('riquadro'), tab = document.getElementById('scheda'), tabBody = document.getElementById('corpo-scheda');
  var list = document.getElementById('elenco'), deliveries = document.getElementById('consegne'), notices = document.getElementById('avvisi'), below = document.getElementById('sotto');
  var background = U.createBackground();
  var data = JSON.parse(document.getElementById('dati').textContent);
  var isExample = !!data.example, scenarios = data.scenarios || null;
  // la versione compatta sta dentro il pannello della vista (iframe ufficio.html?compatto=1): e la stessa pagina, senza il contorno
  var compact = /[?&]compatto=1(&|$)/.test(location.search);
  if (compact) document.body.classList.add('compatto');
  var parentOrigin = function () { return location.origin === 'null' ? '*' : location.origin; };
  var mq = window.averageMatch ? window.averageMatch('(prefers-reduced-motion: reduce)') : { matches: false };
  // chi chiede meno movimento lo ottiene; puo chiedere di vedere comunque l'ufficio muoversi (vale per questa scheda del browser)
  // Il movimento e' attivo sempre: la pagina e' un gioco che si apre per vederlo muovere. La preferenza di sistema (su certi PC e' sempre
  // attiva, per esempio con le animazioni di Windows spente) non decide da sola: fa solo comparire una nota con il comando per fermare.
  // Chi vuole fermarlo lo fa con il tasto in cima, e la scelta si ricorda fra un'apertura e l'altra (localStorage).
  var choice = null;   // se la memoria del browser non c'e', la scelta vale finche la pagina resta aperta
  function stoppedMovement() {
    try { return localStorage.getItem('ufficio-movimento') === 'fermo'; } catch (e) { return choice === 'fermo'; }
  }
  function rememberMovement(stopped) {
    choice = stopped ? 'fermo' : 'attivo';
    try { if (stopped) localStorage.setItem('ufficio-movimento', 'fermo'); else localStorage.removeItem('ufficio-movimento'); } catch (e) { /* vale solo per questa apertura */ }
  }
  var reduced = stoppedMovement();
  var stopped = false, simulatedStopped = 0, lastGood = null, networkErrors = 0, forcedTimeOfDay = null, wholeScale = 1, openTab = null;

  function readDone() { try { return JSON.parse(sessionStorage.getItem('ufficio-consegne') || '{}') || {}; } catch (e) { return {}; } }
  function doneSave() { if (isExample) return; try { sessionStorage.setItem('ufficio-consegne', JSON.stringify(G.done)); } catch (e) { /* senza memoria di sessione si rivedono le consegne al ricarico */ } }
  var G = new U.game({ reduced: reduced, done: isExample ? {} : readDone() });
  U.G = G;
  // lo stato del gioco: la vista si ricarica da sola ogni pochi secondi, e il gioco deve riprendere da dove stava
  var MAX_AGE = 120000;
  function stateSave() { if (isExample || !G.agents.length) return; try { sessionStorage.setItem('ufficio-stato', JSON.stringify(G.save())); } catch (e) { /* senza memoria di sessione si riparte da capo */ } }
  function readState() {
    try {
      var s = JSON.parse(sessionStorage.getItem('ufficio-stato') || 'null');
      if (s && typeof s.when === 'number' && Date.now() - s.when < MAX_AGE && Array.isArray(s.agents) && s.robot && s.cat && Array.isArray(s.drops) && typeof s.t === 'number') return s;
    } catch (e) { /* stato illeggibile: si riparte da capo */ }
    return null;
  }
  if (!isExample) G.saved = readState();
  window.addEventListener('pagehide', stateSave);
  document.addEventListener('visibilitychange', function () { if (document.hidden) stateSave(); });
  setInterval(function () { if (!document.hidden) stateSave(); }, 2000);

  // ---- i dati ---------------------------------------------------------------------------------------------------------------------
  function valid(m) { return m && typeof m.generated === 'string' && Array.isArray(m.characters) && Array.isArray(m.deliveries) && m.dispatcher && m.quota; }
  // ?stagione=inverno|primavera|estate|autunno, ?festa=natale|pasqua|nessuna e ?meteo=sereno|nuvoloso|pioggia|temporale|neve|nebbia:
  // per vedere subito il paesaggio, le decorazioni e il tempo di un'altra stagione o festa, senza aspettare il calendario. Valgono solo per il disegno: il dato vero resta quello del modello.
  var forceSeason = (location.search.match(/[?&]stagione=(inverno|primavera|estate|autunno)(&|$)/) || [])[1] || null;
  var forceParty = (location.search.match(/[?&]festa=(natale|pasqua|nessuna)(&|$)/) || [])[1] || null;
  var forceWeather = (location.search.match(/[?&]meteo=(sereno|nuvoloso|pioggia|temporale|neve|nebbia)(&|$)/) || [])[1] || null;
  function withForcedCalendar(m) {
    if (!forceSeason && !forceParty && !forceWeather) return m;
    var cal = m.calendar || {};
    return Object.assign({}, m, { calendar: { season: forceSeason || cal.season, holiday: forceParty ? (forceParty === 'nessuna' ? null : forceParty) : cal.holiday, weather: forceWeather } });
  }
  function apply(m) {
    if (isExample) m = Object.assign({}, m, { generated: new Date().toISOString(), example: true });
    m = withForcedCalendar(m);
    lastGood = new Date(m.generated);
    // nell'esempio una scena puo simulare i dati fermi: l'ora dell'ultimo dato buono e' di qualche minuto fa
    if (isExample) { stopped = simulatedStopped > 0; if (stopped) lastGood = new Date(Date.now() - simulatedStopped * 60000); }
    G.apply(m); doneSave();
    updateTexts();
  }
  function movementActive() {
    rememberMovement(false);
    reduced = false; loopStops(); G.dissolve(); G.done = {}; G.apply(G.model); updateTexts(); startLoop();
  }
  function movementStops() {
    rememberMovement(true);
    reduced = true; loopStops(); G.reduced = true; G.put(); updateTexts(); startLoop();
  }
  function updateTexts() {
    var m = G.model; if (!m) return;
    var entries = [];
    if (stopped) entries.push({ type: 'allarme', text: 'I dati sono fermi dalle ' + lastGood.timeStringLocalTo('it-IT') + ': ' + (networkErrors > 0 ? 'il server non risponde' : 'la vista non scrive piu\' nuovi dati') + '. Quello che si vede puo\' non essere vero: l\'ufficio e\' fermo.' });
    if (isExample) entries.push({ type: 'pausa', text: 'PAGINA D\'ESEMPIO: i dati sono inventati e non rispecchiano gli agenti veri. I dati veri stanno nella vista (pulsante Ufficio) o in ufficio.html servita dalla vista.' });
    if (m.adoError) entries.push({ type: 'allarme', text: 'Azure DevOps non risponde (' + m.adoError + '): le card in coda, le voci per Titolare e la board non si conoscono. Si vedono solo le sessioni in corso.' });
    if (m.quota.state === 'riserva' || m.quota.state === 'limite') entries.push({ type: 'pausa', text: U.quotaText(m.quota) });
    if (!reduced && mq.matches) entries.push({ type: 'nota', text: "Il sistema chiede meno movimento (su Windows: animazioni spente), ma qui l'ufficio si muove perche' e' un gioco.", action: { text: 'Ferma il movimento', f: movementStops } });
    var button = document.getElementById('tasto-movimento');
    button.textContent = reduced ? "Fai muovere l'ufficio" : 'Ferma il movimento';
    button.onclick = reduced ? movementActive : movementStops;
    U.fillNotices(notices, entries);
    U.fillList(list, G, open);
    U.fillDeliveries(deliveries, G);
    below.textContent = isExample ? 'Pagina d\'esempio: i dati sono inventati, servono a vedere tutti i comportamenti.' :
      'Dati delle ' + lastGood.timeStringLocalTo('it-IT') + ', riletti ogni ' + (m.seconds || 10) + ' secondi.';
    scene.classList.toggle('fermo', stopped);
    if (openTab) open(openTab, true);
    resize();   // un avviso in piu o in meno cambia lo spazio per l'ufficio
    updateRoomButton();
  }
  function checkStopped() {
    if (isExample || !lastGood) return;
    var m = G.model, threshold = Math.max(30, 4 * ((m && m.seconds) || 10)) * 1000;
    var f = (Date.now() - lastGood.getTime() > threshold) || networkErrors >= 3;
    if (f !== stopped) { stopped = f; updateTexts(); draw(); if (!f) startLoop(); }
  }
  function read() {
    if (isExample || document.hidden || location.protocol === 'file:') return;
    fetch('ufficio.json?t=' + Date.now(), { cache: 'no-store' }).then(function (r) { if (!r.ok) throw new Error('http ' + r.status); return r.json(); })
      .then(function (m) { if (!valid(m)) throw new Error('forma inattesa'); networkErrors = 0; apply(m); checkStopped(); })
      .catch(function () { networkErrors++; checkStopped(); });
  }

  function showTab(shown) { tab.hidden = !shown; document.getElementById('layout').classList.toggle('con-scheda', shown); resize(); }
  // ---- le schede ------------------------------------------------------------------------------------------------------------------
  function open(hit, updateOnly) {
    openTab = hit;
    while (tabBody.firstChild) tabBody.removeChild(tabBody.firstChild);
    tabBody.appendChild(U.tab(G, hit));
    showTab(true);
    if (!updateOnly) { var x = tab.querySelector('button'); if (x) x.focus(); }
  }
  document.getElementById('chiudi-scheda').addEventListener('click', function () { openTab = null; showTab(false); });
  document.addEventListener('keydown', function (e) { if (e.key === 'Escape' && openTab) { openTab = null; showTab(false); } });
  function pointFrom(e) {
    var r = cv.getBoundingClientRect();
    return { x: (e.clientX - r.left) / r.width * M.W, y: (e.clientY - r.top) / r.height * M.H };
  }
  cv.addEventListener('click', function (e) {
    if (ignoreClick) { ignoreClick = false; return; }
    var p = pointFrom(e), h = hereFind(p.x, p.y);
    if (!h) { openTab = null; showTab(false); return; }
    // le porte portano all'altra stanza
    if (h.type === 'openspace') { goRoom('openspace'); return; }
    if (h.type === 'ufficio') { goRoom('ufficio'); return; }
    // dentro il pannello della vista un personaggio porta la vista alla sua colonna (se la vista non ce l'ha, risponde e si apre la scheda)
    if (compact && (h.type === 'persona' || h.type === 'collega') && window.parent !== window) { window.parent.postMessage({ type: 'ufficio-persona', role: h.type === 'collega' ? h.role : h.ref }, parentOrigin()); return; }
    open(h);
  });
  window.addEventListener('message', function (e) {
    if (e.source !== window.parent || e.origin !== location.origin) return;
    var d = e.data;
    if (d && d.type === 'ufficio-risposta' && typeof d.role === 'string' && d.found === false) open({ type: 'persona', ref: d.role });
  });
  cv.addEventListener('mousemove', function (e) { var p = pointFrom(e); cv.style.cursor = hereFind(p.x, p.y) ? 'pointer' : (scrolling() ? 'grab' : 'default'); });

  // ---- il disegno e il ciclo ------------------------------------------------------------------------------------------------------
  // Lo zoom e' a multipli interi (i pixel restano nitidi): 'adatta' sceglie il piu grande che sta nello spazio, i tasti fissano una misura
  // (ricordata). Se l'ufficio e' piu grande dello spazio, si sposta la vista trascinando.
  var ZOOM_MAX = 8, zoom = null;
  (function () { try { var z = localStorage.getItem('ufficio-zoom'); if (z && z !== 'auto' && +z >= 1 && +z <= ZOOM_MAX) zoom = Math.round(+z); } catch (e) { /* senza memoria si parte da adatta */ } })();
  function rememberZoom() { try { localStorage.setItem('ufficio-zoom', zoom === null ? 'auto' : String(zoom)); } catch (e) { /* vale solo per questa apertura */ } }
  var suitableK = 1;
  // la stanza che si guarda: l'ufficio o l'open space oltre la porta. Si ricorda fra un ricarico e l'altro della vista.
  var room = 'ufficio';
  try { if (sessionStorage.getItem('ufficio-stanza') === 'openspace') room = 'openspace'; } catch (e) { /* si parte dall'ufficio */ }
  function goRoom(s) {
    room = s;
    try { sessionStorage.setItem('ufficio-stanza', s); } catch (e) { /* vale per questa apertura */ }
    openTab = null; showTab(false); updateRoomButton(); if (!rafId) draw();
  }
  function updateRoomButton() {
    var b = document.getElementById('cambia-stanza'); if (!b) return;
    var n = (G.openSpace || []).length;
    b.textContent = room === 'ufficio' ? 'Open space' + (n ? ' (' + n + ')' : '') : 'Ufficio';
  }
  function hereFind(x, y) { return room === 'openspace' ? U.OS.find(G, x, y) : U.find(G, x, y); }
  function resize() {
    var lAvailable = panel.clientWidth || scene.clientWidth, aAvailable;
    if (compact) { aAvailable = Math.max(M.H, window.innerHeight - notices.offsetHeight); panel.style.height = aAvailable + 'px'; }
    else aAvailable = Math.max(1, window.innerHeight - 90);
    suitableK = Math.max(1, Math.floor(Math.min(lAvailable / M.W, aAvailable / M.H)));
    var k = zoom === null ? suitableK : zoom;
    wholeScale = k; cv.style.width = (M.W * k) + 'px'; cv.style.height = (M.H * k) + 'px';
    var l = document.getElementById('zoom-livello'); if (l) l.textContent = '\u00d7' + k + (zoom === null ? ' (adatta)' : '');
  }
  function dashboardCenter() { return { x: (panel.scrollLeft + panel.clientWidth / 2) / (cv.offsetWidth || 1), y: (panel.scrollTop + panel.clientHeight / 2) / (cv.offsetHeight || 1) }; }
  function putCenter(c) { panel.scrollLeft = c.x * cv.offsetWidth - panel.clientWidth / 2; panel.scrollTop = c.y * cv.offsetHeight - panel.clientHeight / 2; }
  // si ingrandisce o rimpicciolisce attorno a quello che si sta guardando, non verso l'angolo
  function zoomChange(fresh) {
    var c = dashboardCenter();
    zoom = fresh === null ? null : Math.max(1, Math.min(ZOOM_MAX, fresh));
    rememberZoom(); resize(); putCenter(c); dashboardSave();
  }
  document.getElementById('zoom-piu').addEventListener('click', function () { zoomChange((zoom === null ? suitableK : zoom) + 1); });
  document.getElementById('zoom-meno').addEventListener('click', function () { zoomChange((zoom === null ? suitableK : zoom) - 1); });
  document.getElementById('zoom-adatta').addEventListener('click', function () { zoomChange(null); });
  document.getElementById('cambia-stanza').addEventListener('click', function () { goRoom(room === 'ufficio' ? 'openspace' : 'ufficio'); });

  // dove si sta guardando dentro l'ufficio sopravvive al ricarico della vista (come lo stato del gioco)
  var dashboardTimer = null;
  function dashboardSave() { try { sessionStorage.setItem('ufficio-vista', JSON.stringify(dashboardCenter())); } catch (e) { /* si riparte dal centro */ } }
  function restoreDashboard() {
    try { var v = JSON.parse(sessionStorage.getItem('ufficio-vista') || 'null'); if (v && finishedIs(v.x) && finishedIs(v.y)) putCenter(v); } catch (e) { /* dal centro */ }
  }
  panel.addEventListener('scroll', function () { if (dashboardTimer === null) dashboardTimer = setTimeout(function () { dashboardTimer = null; dashboardSave(); }, 250); });
  window.addEventListener('pagehide', dashboardSave);

  // si sposta la vista trascinando; un trascinamento non e' un clic
  var drag = null, ignoreClick = false;
  function scrolling() { return panel.scrollWidth > panel.clientWidth + 1 || panel.scrollHeight > panel.clientHeight + 1; }
  cv.addEventListener('pointerdown', function (e) {
    if ((e.pointerType === 'mouse' && e.button !== 0) || !scrolling()) return;
    drag = { x: e.clientX, y: e.clientY, sx: panel.scrollLeft, sy: panel.scrollTop, moved: false };
    cv.setPointerCapture(e.pointerId);
  });
  cv.addEventListener('pointermove', function (e) {
    if (!drag) return;
    var dx = e.clientX - drag.x, dy = e.clientY - drag.y;
    if (!drag.moved && Math.sqrt(dx * dx + dy * dy) > 4) { drag.moved = true; cv.classList.add('trascinato'); }
    if (drag.moved) { panel.scrollLeft = drag.sx - dx; panel.scrollTop = drag.sy - dy; }
  });
  function dragEnd(e) {
    if (!drag) return;
    if (drag.moved) { ignoreClick = true; setTimeout(function () { ignoreClick = false; }, 0); }
    drag = null; cv.classList.remove('trascinato');
    try { cv.releasePointerCapture(e.pointerId); } catch (x) { /* gia rilasciato */ }
  }
  cv.addEventListener('pointerup', dragEnd);
  cv.addEventListener('pointercancel', dragEnd);
  function draw() {
    var d = new Date();
    if (forcedTimeOfDay !== null) d.setHours(Math.floor(forcedTimeOfDay), Math.round((forcedTimeOfDay % 1) * 60), 0, 0);
    G.time = d; G.drops = G.drops || [];
    if (room === 'openspace') U.OS.draw(c, G);
    else { U.drawBottom(c, background, G); U.drawEntity(c, G); }
    U.drawVeil(c, G);
    // con i dati fermi parla solo l'avviso dei dati fermi: la pausa dello smistatore potrebbe non essere piu vera
    if (stopped && lastGood) U.drawStopped(c, lastGood.timeStringLocalTo('it-IT'));
    else U.drawPause(c, G);
  }
  var rafId = null, previousT = 0, acc = 0, reducedTimer = null;
  function frame(ts) {
    rafId = requestAnimationFrame(frame);
    var dt = (ts - previousT) / 1000; previousT = ts;
    if (dt > 0.25) dt = 0.25;
    if (!stopped) { acc += dt; var n = 0; while (acc >= STEP && n < 6) { G.step(STEP); acc -= STEP; n++; } if (n === 6) acc = 0; }
    draw();
  }
  function startLoop() {
    if (document.hidden) return;
    if (reduced) { if (reducedTimer === null) { reducedTimer = setInterval(function () { if (!stopped) G.step(1); draw(); }, 1000); } draw(); return; }
    if (rafId === null) { previousT = performance.now(); acc = 0; rafId = requestAnimationFrame(frame); }
  }
  function loopStops() {
    if (rafId !== null) { cancelAnimationFrame(rafId); rafId = null; }
    if (reducedTimer !== null) { clearInterval(reducedTimer); reducedTimer = null; }
  }
  document.addEventListener('visibilitychange', function () { if (document.hidden) loopStops(); else { startLoop(); read(); checkStopped(); } });
  if (mq.addEventListener) mq.addEventListener('change', function () { updateTexts(); });
  window.addEventListener('resize', function () { resize(); if (!rafId) draw(); });
  if (window.ResizeObserver) new ResizeObserver(function () { resize(); }).observe(scene);

  // ---- l'esempio: scene, ora del giorno, consegne da rivedere ---------------------------------------------------------------------
  function prepareExample() {
    var box = document.getElementById('comandi-esempio'); box.hidden = false;
    var sel = document.getElementById('scelta-scena');
    scenarios.forEach(function (s, i) { var o = document.createElement('option'); o.value = String(i); o.textContent = s.name; sel.appendChild(o); });
    function show() { var sc = scenarios[+sel.value]; G.done = {}; G.onHold = []; G.drops = []; simulatedStopped = sc.stoppedForMinutes || 0; apply(sc.model); }
    sel.addEventListener('change', show);
    var hours = document.getElementById('scelta-ora');
    hours.addEventListener('change', function () { forcedTimeOfDay = hours.value === '' ? null : parseFloat(hours.value); if (!rafId) draw(); });
    document.getElementById('ripeti-consegne').addEventListener('click', show);
    setInterval(function () { if (!document.hidden && !reduced && !simulatedStopped) show(); }, 70000);
  }

  // ---- si parte -------------------------------------------------------------------------------------------------------------------
  resize(); restoreDashboard();
  if (isExample && scenarios) { prepareExample(); simulatedStopped = scenarios[0].stoppedForMinutes || 0; apply(scenarios[0].model); }
  else if (valid(data)) apply(data);
  else below.textContent = 'Dati non validi.';
  checkStopped();
  updateTexts();
  startLoop();
  if (!isExample) {
    var readingStep = ((G.model && G.model.seconds) || 10) * 1000;
    setInterval(read, readingStep);
    setInterval(checkStopped, 1000);
    // aperta da disco (file://) non puo' rileggere ufficio.json: si ricarica, e il dato incorporato e' quello che la vista ha scritto per ultimo
    if (location.protocol === 'file:') setTimeout(function () { location.reload(); }, readingStep);
  }
})(U);
