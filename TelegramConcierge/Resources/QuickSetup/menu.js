/* briglia menu — setup and settings for everyone: pick how Briglia thinks
   (OpenRouter recommended for new users, ChatGPT subscription, OpenCode
   Go or a local model), then Telegram, keys, this computer and tools; start or stop it.
   State lives on the server (GET /api/menu/status); every change is one
   POST /api/menu {action, ...} that checks and saves in one go and answers
   with the fresh status. No inline script/style (CSP), no storage. */
(function () {
  'use strict';

  var ORDER = ['name', 'ai', 'telegram', 'serper', 'jina', 'openai', 'email', 'computer', 'tools'];
  var S = null;                 // last status from the server
  var view = { kind: 'loading', step: null };
  var guided = false;
  var local = {};               // per-step UI state (typed values, notices)
  var gone = false;
  var inflight = 0;
  var langPicked = false;       // first run: the language question comes first
  var lanePicked = false;       // first run: then how Briglia thinks
  var laneChoice = '';          // the highlighted card on that screen (server's recommended lane until touched)
  var laneTouched = false;
  var edit = null;              // the lane being edited from the home page: {lane, id}
  var confirmRemove = null;     // the lane card asking "Remove?"
  var selOpen = false;          // the "Briglia is using" list is open

  function lang() { return S && S.lang === 'it' ? 'it' : 'en'; }
  function T(en, it) { return lang() === 'it' ? it : en; }
  function setLang(l) { langPicked = true; act('lang', { lang: l }); }

  // ---------- tiny DOM helpers ----------
  function $(id) { return document.getElementById(id); }
  function h(tag, attrs, kids) {
    var e = document.createElement(tag);
    if (attrs) for (var k in attrs) {
      if (!Object.prototype.hasOwnProperty.call(attrs, k)) continue;
      var v = attrs[k];
      if (v === null || v === undefined || v === false) continue;
      if (k === 'class') e.className = v;
      else if (k === 'text') e.textContent = String(v);
      else if (k.slice(0, 2) === 'on') e.addEventListener(k.slice(2), v);
      else e.setAttribute(k, v === true ? '' : String(v));
    }
    (kids || []).forEach(function (c) {
      if (c === null || c === undefined || c === false) return;
      e.appendChild(typeof c === 'string' ? document.createTextNode(c) : c);
    });
    return e;
  }
  function svg(path, opts) {
    var ns = 'http://www.w3.org/2000/svg';
    var s = document.createElementNS(ns, 'svg');
    s.setAttribute('viewBox', '0 0 24 24'); s.setAttribute('fill', 'none');
    s.setAttribute('stroke', (opts && opts.stroke) || '#fff'); s.setAttribute('stroke-width', (opts && opts.width) || '2.6');
    s.setAttribute('stroke-linecap', 'round'); s.setAttribute('stroke-linejoin', 'round');
    var p = document.createElementNS(ns, 'path'); p.setAttribute('d', path); s.appendChild(p);
    return s;
  }
  var CHECK = 'M5 12.5l4.5 4.5L19 7.5';
  function link(url, label) { return h('a', { class: 'pill-link', href: url, target: '_blank', rel: 'noopener noreferrer', text: (label || url.replace(/^https?:\/\//, '')) + ' ↗' }); }
  function clear(n) { while (n.firstChild) n.removeChild(n.firstChild); }

  // ---------- server ----------
  function api(method, path, body) {
    // Once the hand-off navigation began, nothing more is sent (review r1).
    if (redirected) return Promise.reject({ gone: true });
    var opts = { method: method, credentials: 'same-origin', headers: {} };
    if (method === 'POST') {
      opts.headers['Content-Type'] = 'application/json';
      opts.headers['X-Briglia-Quick-Setup'] = '1';
      opts.body = JSON.stringify(body || {});
    }
    return fetch(path, opts).then(function (r) {
      if (r.status === 404) { gone = true; render(); throw { gone: true }; }
      return r.text().then(function (t) {
        var j = {}; try { j = t ? JSON.parse(t) : {}; } catch (e) { j = {}; }
        return { status: r.status, json: j };
      });
    });
  }
  // Handover (live menu plan B.10): a Briglia that started while this page
  // was open serves the menu itself; only a local menu link is followed.
  // The link is single-use: navigate exactly once, however many replies
  // carry it (a poll and an action can both complete with it; a second
  // navigation to the used link gets a 404, plan §35.5).
  var redirected = false;
  function followRedirect() {
    if (redirected) return true;
    if (S && typeof S.redirect === 'string' && /^http:\/\/127\.0\.0\.1:\d+\/start\?/.test(S.redirect)) {
      redirected = true;
      // Pending auto-submissions would post to the old page's server.
      for (var k in local) if (Object.prototype.hasOwnProperty.call(local, k) && local[k] && local[k].timer) { clearTimeout(local[k].timer); local[k].timer = null; }
      window.location.replace(S.redirect);
      return true;
    }
    return false;
  }
  function refresh() {
    var before = siwcRevision;
    return api('GET', '/api/menu/status').then(function (r) {
      if (before !== siwcRevision) return;
      if (r.json && r.json.steps) { S = r.json; if (followRedirect()) return; if (view.kind === 'loading') start(); render(); }
    }).catch(function () {});
  }
  // `current` (optional): false once the field this action came from has
  // moved on (edited, or a newer submission) — its reply then updates the
  // page state but shows no message and reports `stale`.
  function act(action, extra, step, current) {
    var body = extra || {}; body.action = action;
    var signIn = action.indexOf('siwc_') === 0;
    var beforeStart = action === 'siwc_continue' && siwcAttempt();
    var revision = signIn ? ++siwcRevision : 0;
    if (signIn) siwcUI.account = null;
    inflight++; render();
    return api('POST', '/api/menu', body).then(function (r) {
      inflight--;
      var j = r.json || {};
      if (action === 'siwc_continue') {
        var now = siwcAttempt();
        // A poll may have already observed cancellation, completion or a
        // different attempt. Never replace that answer with an old link.
        if (revision !== siwcRevision || gone || redirected || S.closing ||
            (now !== beforeStart && now !== 'starting/' && (!j.siwc_started || now !== 'waiting/' + j.siwc_started))) {
          render();
          return { stale: true };
        }
      }
      if (signIn) siwcRevision++;
      if (j.status && j.status.steps) { S = j.status; if (followRedirect()) return j; }
      // Replaced on the server by a newer change to the same setting.
      if (j.superseded || (current && !current())) { j.stale = true; render(); return j; }
      if (step) {
        local[step] = local[step] || {};
        local[step].notice = j.ok ? (j.message ? { kind: 'ok', text: j.message } : null)
                                  : { kind: 'bad', text: j.message || T('Something went wrong. Try again.', 'Qualcosa è andato storto. Riprova.') };
      }
      render();
      // (0.2.80) A pasted sign-in's own outcome, unless the page already
      // says it: the reply's own message, or that very final rendered in the
      // official sign-in panel (another attempt, the legacy panel, or the
      // selector would otherwise hide it).
      var o = j.siwc_outcome;
      if (step && o && o.message && !j.message && !(o.pending && renderedSiwcFinal === o.pending)) {
        local[step].notice = { kind: o.ok ? 'ok' : 'bad', text: o.message };
        render();
      }
      return j;
    }).catch(function (e) { inflight--; if (!e || !e.gone) { if (step) { local[step] = local[step] || {}; local[step].notice = { kind: 'bad', text: hostedApp()
      ? T('Briglia stopped answering. Open the Briglia app to see what happened.', 'Briglia non risponde più. Apri l’app Briglia per vedere cosa è successo.')
      : T('Briglia stopped answering. Check the terminal window.', 'Briglia non risponde più. Controlla la finestra del terminale.') }; } render(); } return { ok: false }; });
  }

  // Briglia runs under the Briglia app (run mode "app"): the way back to
  // this page and to a running Briglia is the app, never a terminal command.
  function hostedApp() { return !!S && S.run_mode === 'app'; }
  // The Briglia app opened this page while Briglia is off: it is turned on there.
  function offInApp() { return !!S && S.from_app === true && !S.running; }

  // ---------- navigation ----------
  function stepInfo(id) { return (S.steps || []).filter(function (s) { return s.id === id; })[0] || { id: id, title: id }; }
  function isDone(id) { return !!stepInfo(id).done; }
  function start() {
    if (S.complete) { view = { kind: 'dashboard' }; return; }
    view = { kind: 'welcome' };
  }
  // Pending auto-checks belong to the screen they were typed on.
  function cancelTimers() {
    for (var k in local) if (Object.prototype.hasOwnProperty.call(local, k) && local[k] && local[k].timer) { clearTimeout(local[k].timer); local[k].timer = null; }
  }
  function openStep(id, asGuided) {
    cancelTimers();
    if (asGuided !== undefined) guided = asGuided;
    view = { kind: 'step', step: id };
    local[id] = local[id] || {};
    local[id].notice = null;
    render();
    window.scrollTo(0, 0);
  }
  // Web search and page reading count as done without a key (free keyless
  // services, KEYLESS_WEB plan A.8), but the guided setup still stops there
  // so the choice is seen: Continue, or add a key. They never make a first
  // run look like a returning one.
  function freeByDefault(id) { return (id === 'serper' || id === 'jina') && !(S && S.keys && S.keys[id]); }
  function next(from) {
    if (!guided) { edit = null; view = { kind: 'dashboard' }; render(); return; }
    var i = ORDER.indexOf(from);
    for (var k = i + 1; k < ORDER.length; k++) { if (!isDone(ORDER[k]) || freeByDefault(ORDER[k])) { openStep(ORDER[k]); return; } }
    var missing = (S.steps || []).filter(function (s) { return s.required && !s.done; });
    if (missing.length === 0) { view = { kind: 'finish' }; }
    else { openStep(missing[0].id); return; }
    render();
  }
  function backToDashboard() { cancelTimers(); guided = false; edit = null; confirmRemove = null; view = { kind: 'dashboard' }; render(); }

  // ---------- chrome ----------
  function renderChrome() {
    var logo = $('logo');
    if (!logo.firstChild) logo.appendChild(svg('M7 5h6a3.5 3.5 0 010 7H7zm0 7h7a3.5 3.5 0 010 7H7z', { width: '2.4' }));
    $('brand-tag').textContent = S && S.complete ? T('Settings', 'Impostazioni') : T('Setup', 'Configurazione');
    var list = $('steps'); clear(list);
    if (!S) return;
    var done = 0, total = 0;
    S.steps.forEach(function (s, idx) {
      if (s.required) { total++; if (s.done) done++; }
      var cls = [s.done ? 'done' : (s.required ? 'todo' : ''), s.required ? '' : 'optional', view.kind === 'step' && view.step === s.id ? 'current' : ''].join(' ');
      var dot = h('span', { class: 'dot' }, [s.done ? svg(CHECK, { width: '3' }) : String(idx + 1)]);
      list.appendChild(h('li', { class: cls }, [h('button', { type: 'button', onclick: function () { if (s.id === 'ai') { edit = null; if (S.complete) { backToDashboard(); return; } } openStep(s.id, false); } },
        [dot, h('span', { text: s.title }), s.required ? null : h('span', { class: 'opt', text: T('optional', 'facoltativo') })])]));
    });
    var pct = total ? Math.round(done * 100 / total) : 0;
    $('m-progress').style.width = pct + '%';
    $('m-left').textContent = total - done > 0 ? T((total - done) + ' left', 'ne mancano ' + (total - done)) : T('All set', 'Tutto pronto');
    $('m-step').textContent = view.kind === 'step' ? stepInfo(view.step).title : (S.complete ? T('Settings', 'Impostazioni') : T('Setup', 'Configurazione'));
    $('side-note').textContent = hostedApp() || offInApp()
      ? T('Everything you enter is saved right away. Close this page any time; open it again from the Briglia app.', 'Tutto quello che inserisci viene salvato subito. Chiudi questa pagina quando vuoi; riaprila dall’app Briglia.')
      : T('Everything you enter is saved right away. Close this page any time and type briglia menu to come back.', 'Tutto quello che inserisci viene salvato subito. Chiudi questa pagina quando vuoi e scrivi briglia menu per tornare.');
    $('footer').textContent = T('This page runs only on this computer. Your keys go straight to each service to be checked, and nowhere else.', 'Questa pagina funziona solo su questo computer. Le tue chiavi vanno direttamente a ciascun servizio per essere controllate, e da nessun’altra parte.');
    document.documentElement.lang = lang();
    renderPower();
    var sw = $('lang-switch'); clear(sw);
    sw.appendChild(h('button', { type: 'button', class: 'langbtn' + (lang() === 'en' ? ' on' : ''), 'aria-label': 'English', title: 'English', onclick: function () { if (lang() !== 'en') setLang('en'); } }, [h('span', { class: 'flag', text: '\ud83c\uddec\ud83c\udde7' }), h('span', { text: 'EN' })]));
    sw.appendChild(h('button', { type: 'button', class: 'langbtn' + (lang() === 'it' ? ' on' : ''), 'aria-label': 'Italiano', title: 'Italiano', onclick: function () { if (lang() !== 'it') setLang('it'); } }, [h('span', { class: 'flag', text: '\ud83c\uddee\ud83c\uddf9' }), h('span', { text: 'IT' })]));
  }

  // Start/Stop in the corner: shown on every screen once the first setup is
  // done (not during the first run, its finish screen, or while closing).
  // Stop asks once, so a stray tap can't turn Briglia off.
  var powerConfirm = false;
  function renderPower() {
    var el = $('power'); clear(el); el.className = 'power';
    if (!S || gone || !S.complete || S.closing || S.startup || S.menu_child || view.kind === 'finish' || view.kind === 'welcome' || view.kind === 'loading') { powerConfirm = false; return; }
    var paused = !S.running && S.service_was_running;
    // Under the Briglia app a Stop that could not be recorded says so on the
    // screen it was pressed on (the 'power' notice, shown above every view).
    var stop = function () { powerConfirm = false; if (hostedApp()) act('finish', { what: 'stop' }, 'power'); else finish('stop'); };
    if (powerConfirm) {
      el.className = 'power confirm';
      el.appendChild(h('span', { class: 'ptext', text: T('Stop Briglia?', 'Fermare Briglia?') }));
      el.appendChild(h('button', { class: 'pbtn stop', type: 'button', id: 'power-yes', disabled: inflight > 0, onclick: stop }, [T('Yes, stop', 'Sì, ferma')]));
      el.appendChild(h('button', { class: 'pbtn plain', type: 'button', onclick: function () { powerConfirm = false; render(); } }, [T('Cancel', 'Annulla')]));
      return;
    }
    el.className = 'power' + (S.running ? ' on' : paused ? ' paused' : '');
    el.appendChild(h('span', { class: 'dot' }));
    el.appendChild(h('span', { class: 'ptext', text: S.running ? T('Running', 'In funzione') : paused ? T('Paused', 'In pausa') : T('Stopped', 'Fermo') }));
    if (S.running || paused) {
      // Linux: Stop also turns off start-at-boot (D9), said on the button.
      // A narrow window shows only the word; the confirmation follows anyway.
      var also = S.platform === 'linux' ? h('span', { class: 'also', text: T(' (also off at startup until you press Start)', ' (spento anche all’avvio finché non premi Avvia)') }) : null;
      el.appendChild(h('button', { class: 'pbtn stop', type: 'button', id: 'power-stop', title: T('Stop Briglia', 'Ferma Briglia'), disabled: inflight > 0,
        onclick: function () { powerConfirm = true; render(); } }, ['■ ' + T('Stop', 'Ferma'), also]));
    }
    if (offInApp()) {
      el.appendChild(h('span', { class: 'also inapp', id: 'power-in-app', text: T('Turn it on in the Briglia app', 'Accendilo dall’app Briglia') }));
    } else if (!S.running) {
      el.appendChild(h('button', { class: 'pbtn go', type: 'button', id: 'power-start', title: T('Start Briglia', 'Avvia Briglia'), disabled: inflight > 0,
        onclick: function () { finish('start'); } }, ['▶ ' + T('Start', 'Avvia')]));
    }
  }

  // ---------- views ----------
  // (0.2.80) The pending id of the sign-in final the last render showed in
  // the official panel (`siwc-flow-message`), or null.
  var renderedSiwcFinal = null;
  function render() {
    renderedSiwcFinal = null;
    // Re-rendering must not steal the caret from a field being typed in.
    var focused = document.activeElement && document.activeElement.id ? document.activeElement.id : null;
    var caret = focused && document.activeElement.selectionStart !== undefined ? document.activeElement.selectionStart : null;
    renderInner();
    if (!$('siwc-account')) siwcUI.account = null;
    if (focused) {
      var again = $(focused);
      if (again && again !== document.activeElement) {
        again.focus();
        if (caret !== null && again.setSelectionRange) { try { again.setSelectionRange(caret, caret); } catch (e) {} }
      }
    }
  }

  function renderInner() {
    var card = $('card'); clear(card);
    if (gone) {
      card.appendChild(h('div', { class: 'gone' }, [h('h1', { text: T('This page has closed', 'Questa pagina è chiusa') }),
        h('p', { class: 'lead', text: hostedApp() || offInApp() ? T('Open it again from the Briglia app.', 'Riaprila dall’app Briglia.')
          : T('Type briglia menu in the terminal to open it again.', 'Scrivi briglia menu nel terminale per riaprirla.') })]));
      return;
    }
    if (!S) { card.appendChild(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('Loading…', 'Caricamento…')])); return; }
    renderChrome();
    if (S.closing === 'handover') {
      card.appendChild(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('Briglia started — opening its menu…', 'Briglia si è avviato: apro il suo menu…')]));
      return;
    }
    if (S.closing) { card.appendChild(closingView()); return; }
    // Settings waiting for Briglia to finish its task, or a recent one that
    // was not applied (live menu plan B.5).
    (S.settings_pending || []).forEach(function (line) { card.appendChild(h('div', { class: 'notice info' }, [line])); });
    var powerNotice = notice('power');
    if (powerNotice) card.appendChild(powerNotice);
    if (S.startup) { startupView().forEach(function (n) { if (n) card.appendChild(n); }); return; }
    var v;
    if (view.kind === 'welcome') v = welcomeView();
    else if (view.kind === 'dashboard') v = dashboardView();
    else if (view.kind === 'finish') v = finishView();
    else if (view.kind === 'addlane') v = addLaneView();
    else if (view.kind === 'addassistant') v = addAssistantView();
    else v = stepView(view.step);
    v.forEach(function (n) { if (n) card.appendChild(n); });
  }

  // Texts shared with the terminal put commands in code marks.
  function plain(text) { return String(text).replace(/`/g, ''); }

  function notice(step) {
    var n = local[step] && local[step].notice;
    if (!n) return null;
    return h('div', { class: 'notice ' + n.kind }, [plain(n.text)]);
  }

  function welcomeView() {
    var fresh = !(S.steps || []).some(function (s) { return s.done && ['computer', 'tools'].indexOf(s.id) < 0 && !freeByDefault(s.id); });
    if (fresh && !langPicked) {
      var pick = function (l) { return function () { if (l === lang()) { langPicked = true; render(); } else setLang(l); }; };
      return [
        h('div', { class: 'eyebrow', text: 'Language · Lingua' }),
        h('h1', { text: 'Choose your language' }),
        h('p', { class: 'lead', text: 'Scegli la lingua' }),
        h('div', { class: 'langpick' }, [
          h('button', { class: 'langcard' + (lang() === 'en' ? ' sel' : ''), type: 'button', onclick: pick('en') }, [h('span', { class: 'bigflag', text: '\ud83c\uddec\ud83c\udde7' }), h('span', { class: 'lname', text: 'English' })]),
          h('button', { class: 'langcard' + (lang() === 'it' ? ' sel' : ''), type: 'button', onclick: pick('it') }, [h('span', { class: 'bigflag', text: '\ud83c\uddee\ud83c\uddf9' }), h('span', { class: 'lname', text: 'Italiano' })]),
        ]),
        h('p', { class: 'small', text: 'You can switch any time with the flags at the top. · Puoi cambiarla quando vuoi con le bandiere in alto.' }),
      ];
    }
    if (fresh && !lanePicked && !(S.ai && (S.ai.ready || S.ai.planned))) return lanePickView();
    var back = (S.steps || []).some(function (s) { return s.done && ['computer', 'tools'].indexOf(s.id) < 0 && !freeByDefault(s.id); });
    var left = S.steps.filter(function (s) { return s.required && !s.done; }).length;
    var ln = S.ai ? S.ai.lane : 'chatgpt';
    return [
      h('div', { class: 'eyebrow', text: back ? T('Welcome back', 'Bentornato') : T('Welcome', 'Benvenuto') }),
      h('h1', { text: back ? T('Let’s finish setting up Briglia', 'Completiamo la configurazione di Briglia') : T('Let’s set up Briglia', 'Configuriamo Briglia') }),
      h('p', { class: 'lead', text: back ? (left === 1 ? T('1 step left. Everything you entered before is saved.', 'Manca 1 passaggio. Tutto quello che hai inserito è salvato.') : T(left + ' steps left. Everything you entered before is saved.', 'Mancano ' + left + ' passaggi. Tutto quello che hai inserito è salvato.'))
        : T('Briglia is your personal assistant. You talk to it on Telegram and it thinks with ' + LANE_THINK()[ln][0] + '. This takes about 10 minutes, and everything is saved as you go.', 'Briglia è il tuo assistente personale. Gli parli su Telegram e ragiona con ' + LANE_THINK()[ln][1] + '. Ci vogliono circa 10 minuti, e tutto viene salvato man mano.') }),
      back ? null : h('p', { class: 'small', text: T('You’ll need:', 'Ti serviranno:') }),
      back ? null : h('ul', { class: 'bullets' }, needList(ln).map(function (t) { return h('li', { text: t }); })),
      back ? null : h('div', { class: 'actions', style: null }, [h('button', { class: 'btn ghost small', type: 'button', onclick: function () { lanePicked = false; act('lane', { lane: '' }); } }, [T('← Choose a different AI', '← Scegli un’altra AI')])]),
      h('div', { class: 'actions' }, [
        h('button', { class: 'btn primary', type: 'button', onclick: function () { guided = true; var first = ORDER.filter(function (id) { return !isDone(id); })[0]; if (first) openStep(first, true); else { view = { kind: 'finish' }; render(); } } }, [back ? T('Continue', 'Continua') : T('Let’s start', 'Iniziamo')]),
        h('button', { class: 'btn ghost', type: 'button', onclick: backToDashboard }, [T('See all settings', 'Vedi tutte le impostazioni')]),
      ]),
    ];
  }

  function dashboardView() {
    var missing = S.steps.filter(function (s) { return s.required && !s.done; });
    var grid = h('div', { class: 'grid' }, S.steps.filter(function (s) { return s.id !== 'ai'; }).map(function (s) {
      var badge = s.done ? h('span', { class: 'badge ok', text: T('✓ Done', '✓ Fatto') })
        : s.required ? h('span', { class: 'badge todo', text: T('Needed', 'Da fare') }) : h('span', { class: 'badge opt', text: T('Optional', 'Facoltativo') });
      return h('button', { class: 'tile', type: 'button', onclick: function () { openStep(s.id, false); } },
        [h('div', { class: 'top' }, [h('span', { class: 'ttl', text: s.title }), badge]), h('div', { class: 'val', text: s.summary || '' })]);
    }));
    if (S.running) return liveDashboard(missing, grid);
    var paused = h('div', { class: 'runstate' }, [h('span', { class: 'pausedot' }),
      h('span', {}, [h('b', { text: S.service_was_running ? T('Briglia is paused', 'Briglia è in pausa') : T('Briglia is stopped', 'Briglia è fermo') }),
        ' · ' + (offInApp() ? T('turn it on in the Briglia app. This page can stay open.', 'accendilo dall’app Briglia. Questa pagina può restare aperta.')
          : T('it can’t run while this page is open.', 'non può funzionare mentre questa pagina è aperta.'))])]);
    return [
      usingBar(),
      h('div', { class: 'eyebrow', text: T('Settings', 'Impostazioni') }),
      h('h1', { text: missing.length ? T('Almost there', 'Ci siamo quasi') : T('Everything’s ready', 'È tutto pronto') }),
      h('p', { class: 'lead', text: missing.length ? (T('Still needed: ', 'Mancano ancora: ') + missing.map(function (s) { return s.title; }).join(', ') + '.') : T('Click anything to change it. Changes are saved right away.', 'Clicca su qualsiasi voce per modificarla. Le modifiche vengono salvate subito.') }),
      notice('dashboard'),
      childNote(),
      missing.length ? null : paused,
      assistantsSection(),
      phoneSection(),
      securityNote(),
      lanesSection(),
      h('h2', { class: 'section', text: T('Other settings', 'Altre impostazioni') }),
      grid,
      h('div', { class: 'actions' }, missing.length ? [
        h('button', { class: 'btn primary', type: 'button', onclick: function () { guided = true; openStep(missing[0].id, true); } }, [T('Continue setup', 'Continua la configurazione')]),
        h('span', { class: 'spacer' }),
        h('button', { class: 'btn ghost', type: 'button', onclick: function () { finish('quit'); } }, [T('Close for now', 'Chiudi per ora')]),
      ] : [
        h('button', { class: 'btn ghost', type: 'button', onclick: function () { finish('quit'); } }, [T('Close this page', 'Chiudi questa pagina')]),
      ]),
      missing.length || offInApp() ? null : h('p', { class: 'small', text: S.platform === 'linux'
        ? T('Start (top right) runs Briglia in the background and at every startup of this computer. Stop keeps it off, also after a restart.', 'Avvia (in alto a destra) fa funzionare Briglia in background e a ogni accensione del computer. Ferma lo tiene spento, anche dopo un riavvio.')
        : T('Start (top right) runs Briglia in the Terminal window you opened this from.', 'Avvia (in alto a destra) fa funzionare Briglia nella finestra del Terminale da cui hai aperto questa pagina.') }),
    ];
  }

  // ---------- Phone app (experimental phone channel, stage S6) ----------
  // Present only when the status has a `phone` block (the experimental
  // switch is on). Pairing starts here, on the computer: the phone scans
  // the code. Everything is done by the running Briglia.
  var phoneConfirm = null;      // { kind: 'pair' | 'remove' | 'erase' | 'reset' | 'off', pairing? }
  function qrPicture(rows) {
    var ns = 'http://www.w3.org/2000/svg', quiet = 4, side = rows.length + 2 * quiet;
    var s = document.createElementNS(ns, 'svg');
    s.setAttribute('viewBox', '0 0 ' + side + ' ' + side); s.setAttribute('width', '264'); s.setAttribute('height', '264');
    s.setAttribute('id', 'phone-qr'); s.setAttribute('role', 'img'); s.setAttribute('shape-rendering', 'crispEdges');
    var back = document.createElementNS(ns, 'rect');
    back.setAttribute('width', String(side)); back.setAttribute('height', String(side)); back.setAttribute('fill', '#ffffff');
    s.appendChild(back);
    var d = '';
    rows.forEach(function (row, y) {
      for (var x = 0; x < row.length; x++) if (row.charAt(x) === '1') d += 'M' + (x + quiet) + ' ' + (y + quiet) + 'h1v1h-1z';
    });
    var dark = document.createElementNS(ns, 'path');
    dark.setAttribute('d', d); dark.setAttribute('fill', '#000000');
    s.appendChild(dark);
    return s;
  }
  function phoneDate(seconds) {
    return new Date(seconds * 1000).toLocaleDateString(lang() === 'it' ? 'it-IT' : 'en-GB', { day: 'numeric', month: 'long', year: 'numeric' });
  }
  // The switch (PHONE_MENU_DEFAULT_ON_PLAN §3.3): the saved choice; the
  // running Briglia's own state decides what is shown below it. A change
  // takes effect at the next start of Briglia.
  function phoneSwitchRow(P) {
    var saved = P.saved || { on: true, source: 'default' };
    var R = P.switch_running || null;
    var forced = R && (R.source === 'environment_on' || R.source === 'environment_off');
    var shown = forced ? !!R.on : !!saved.on;
    var phones = P.phones || [];
    var rows = [h('p', { class: 'small', id: 'phone-switch-row' }, [
      shown ? T('Phone app: on. ', 'App per il telefono: attiva. ') : T('Phone app: off. ', 'App per il telefono: disattivata. '),
      forced ? null : h('button', { class: 'btn ghost small', type: 'button', id: 'phone-switch-toggle', disabled: inflight > 0, onclick: function () {
        if (saved.on && phones.length && !(phoneConfirm && phoneConfirm.kind === 'off')) { phoneConfirm = { kind: 'off' }; render(); return; }
        phoneConfirm = null; act('phone_switch', { on: !saved.on }, 'phone');
      } }, [saved.on ? T('Turn off', 'Disattiva') : T('Turn on', 'Attiva')])]),
      h('p', { class: 'small', text: T('Messages travel encrypted over the internet, through relays. Briglia connects to the relays only while a phone is paired or a pairing code is showing.',
        'I messaggi viaggiano cifrati su internet, attraverso dei relay. Briglia si collega ai relay solo mentre un telefono è abbinato o è mostrato un codice di abbinamento.') })];
    if (phoneConfirm && phoneConfirm.kind === 'off') {
      rows.push(h('div', { class: 'notice warn', id: 'phone-switch-off-confirm' }, [h('div', {}, [
        h('div', { text: phones.length === 1
          ? T('Your paired phone won’t reach Briglia while the phone app is off. It stays paired.', 'Il telefono abbinato non raggiungerà Briglia finché l’app per il telefono è disattivata. Resta abbinato.')
          : phones.length + T(' paired phones won’t reach Briglia while the phone app is off. They stay paired.', ' telefoni abbinati non raggiungeranno Briglia finché l’app per il telefono è disattivata. Restano abbinati.') }),
        h('div', { class: 'acts' }, [
          h('button', { class: 'btn danger small', type: 'button', id: 'phone-switch-off-yes', disabled: inflight > 0, onclick: function () { phoneConfirm = null; act('phone_switch', { on: false }, 'phone'); } }, [T('Turn off', 'Disattiva')]),
          h('button', { class: 'btn ghost small', type: 'button', onclick: function () { phoneConfirm = null; render(); } }, [T('Cancel', 'Annulla')])])])]));
    }
    if (forced) {
      rows.push(h('p', { class: 'small', id: 'phone-switch-forced', text: T('Set by BRIGLIA_EXPERIMENTAL_PHONE in this Briglia’s environment.', 'Impostata da BRIGLIA_EXPERIMENTAL_PHONE nell’ambiente di questo Briglia.') }));
    } else if (!P.running && P.unit_forces_on) {
      rows.push(h('p', { class: 'small', id: 'phone-switch-unit', text: T('The background service still sets BRIGLIA_EXPERIMENTAL_PHONE=1. Run briglia service install so this switch decides.',
        'Il servizio in background imposta ancora BRIGLIA_EXPERIMENTAL_PHONE=1. Esegui briglia service install perché decida questo interruttore.') }));
    }
    if (P.pending) {
      rows.push(h('div', { class: 'notice info', id: 'phone-switch-pending' }, [T('Saved. It takes effect when Briglia restarts: send /restart to Briglia (Telegram or the app), or use Stop and then Start here.',
        'Salvato. Ha effetto quando Briglia si riavvia: invia /restart a Briglia (Telegram o l’app), oppure usa Ferma e poi Avvia qui.')]));
    } else if (!P.running && saved.source === 'stored') {
      rows.push(h('p', { class: 'small', id: 'phone-switch-next-start', text: T('Takes effect when Briglia starts.', 'Ha effetto quando Briglia si avvia.') }));
    }
    return rows;
  }
  function phoneSection() {
    var P = S.phone;
    if (!P) return null;
    var title = h('h2', { class: 'section', text: T('Phone app', 'App per il telefono') });
    if (P.child) {
      return h('div', { class: 'assistants', id: 'phone-section' }, [title,
        h('p', { class: 'small', id: 'phone-child', text: T('A phone connected in your first assistant’s menu shows this assistant too. An earlier version of the app needs a code of its own for each assistant: ',
          'Un telefono collegato nel menu del tuo primo assistente mostra anche questo. Una versione precedente dell’app richiede un codice per ogni assistente: ') + 'briglia --profile ' + P.profile + ' menu' })]);
    }
    var lead = h('p', { class: 'small', text: T('Talk to Briglia from the Briglia app on your phone. You pair a phone here: it scans a code shown on this screen.',
      'Parla con Briglia dall’app Briglia sul telefono. Il telefono si abbina qui: inquadra un codice mostrato su questo schermo.') });
    if (!P.running) {
      return h('div', { class: 'assistants', id: 'phone-section' }, [title, lead, notice('phone')].concat(phoneSwitchRow(P), [
        h('div', { class: 'notice info' }, [offInApp() ? T('Briglia is off. Turn it on in the Briglia app to pair a phone or to see your phones.',
          'Briglia è spento. Accendilo dall’app Briglia per abbinare un telefono o vedere i tuoi telefoni.')
          : T('Briglia is not running. Start it (top right) to pair a phone or to see your phones.',
          'Briglia non è in funzione. Avvialo (in alto a destra) per abbinare un telefono o vedere i tuoi telefoni.')])]));
    }
    if (!(P.switch_running && P.switch_running.on)) {
      return h('div', { class: 'assistants', id: 'phone-section' }, [title, lead, notice('phone')].concat(phoneSwitchRow(P), [
        h('div', { class: 'notice info', id: 'phone-off' }, [T('Off: Briglia does not connect to the relays. Paired phones stay paired but cannot reach Briglia until the phone app is switched back on.',
          'Disattivata: Briglia non si collega ai relay. I telefoni abbinati restano abbinati ma non possono raggiungere Briglia finché l’app per il telefono non viene riattivata.')])]));
    }
    var phones = P.phones || [];
    var held = P.held ? h('div', { class: 'notice warn' }, [P.held === 'updating'
      ? T('Briglia is updating; phones can be changed again in a moment.', 'Briglia si sta aggiornando; tra un momento potrai di nuovo modificare i telefoni.')
      : T('Briglia is replacing its memory right now; phones can be changed again in a moment.', 'Briglia sta sostituendo la sua memoria; tra un momento potrai di nuovo modificare i telefoni.')]) : null;
    var unknown = P.known === false ? h('div', { class: 'notice warn' }, [T('The list of phones cannot be read right now. It is tried again by itself.',
      'L’elenco dei telefoni non si può leggere in questo momento. Briglia riprova da solo.')]) : null;
    var kids = [title, lead, notice('phone'), held, unknown].concat(phoneSwitchRow(P));
    if (P.just_paired) {
      var who = phones.filter(function (p) { return p.id === P.just_paired; })[0];
      local.phone = { notice: { kind: 'ok', text: T('Paired: ', 'Abbinato: ') + (who ? who.name : P.just_paired) + '. ' +
        T('This phone starts a new chat.', 'Questo telefono inizia una chat nuova.') } };
      kids[2] = notice('phone');
    } else if (P.code_ended || P.code_untracked) {
      var codeNews = P.code_ended
        ? T('The code is no longer valid. Make a new one to pair a phone.', 'Il codice non è più valido. Creane uno nuovo per abbinare un telefono.')
        : T('This code is no longer tracked here, so it is not shown any more. Make a new one to pair a phone.', 'Questo codice non è più seguito qui, quindi non viene più mostrato. Creane uno nuovo per abbinare un telefono.');
      // (0.2.80) An action that failed keeps its notice (a reset that did
      // not finish says to run it again); the code's news goes beside it.
      if (local.phone && local.phone.notice && local.phone.notice.kind === 'bad') {
        kids.splice(3, 0, h('div', { class: 'notice info', id: 'phone-code-news' }, [codeNews]));
      } else {
        local.phone = { notice: { kind: 'info', text: codeNews } };
        kids[2] = notice('phone');
      }
    }
    if (P.code) {
      var left = P.code.seconds_left || 0;
      var box = h('textarea', { id: 'phone-code-text', readonly: true, rows: '3', class: 'codebox' }, []);
      box.value = P.code.payload;
      kids.push(h('div', { class: 'acard on', id: 'phone-pairing' }, [
        h('div', { class: 'top' }, [h('span', { class: 'ttl', text: T('Scan this code with the Briglia app', 'Inquadra questo codice con l’app Briglia') })]),
        qrPicture(P.code.qr || []),
        h('div', { class: 'val', text: T('The code works once, for ', 'Il codice vale una volta sola, ancora per ') + Math.floor(left / 60) + ':' + (left % 60 < 10 ? '0' : '') + (left % 60) + T(' more minutes.', ' minuti.') }),
        h('div', { class: 'small', text: T('This phone starts a new chat. Earlier messages stay on the phone they were sent to.',
          'Questo telefono inizia una chat nuova. I messaggi precedenti restano sul telefono a cui erano stati inviati.') }),
        h('div', { class: 'small', text: T('No camera? Copy this text into the app instead:', 'Niente fotocamera? Copia questo testo nell’app:') }),
        box,
        h('div', { class: 'acts' }, [h('button', { class: 'btn ghost small', type: 'button', id: 'phone-pair-cancel', disabled: inflight > 0,
          onclick: function () { act('phone_pair_cancel', {}, 'phone'); } }, [T('Cancel', 'Annulla')])]),
      ]));
    }
    if (phones.length) {
      kids.push(h('div', { class: 'acards', id: 'phone-list' }, phones.map(function (p) {
        var confirming = phoneConfirm && phoneConfirm.pairing === p.pairing;
        var namesake = phones.some(function (q) { return q !== p && q.name === p.name; });
        var body = [h('div', { class: 'top' }, [h('span', { class: 'ttl', text: p.name }), h('span', { class: 'badge ok', text: T('Paired', 'Abbinato') })]),
          h('div', { class: 'val', text: T('Since ', 'Dal ') + phoneDate(p.paired_at) + (namesake ? ' · id ' + p.id : '') })];
        if (confirming) {
          body.push(h('div', { class: 'small', text: phoneConfirm.kind === 'erase'
            ? T('Remove this phone and tell it to erase its messages? For a lost phone: when it is next online, Briglia tells it to do that. Briglia keeps trying for 30 days; resetting the phone link ends that.',
                'Rimuovere questo telefono e dirgli di cancellare i suoi messaggi? Per un telefono smarrito: quando tornerà online, Briglia glielo dirà. Briglia continua a provarci per 30 giorni; azzerare il collegamento con i telefoni interrompe i tentativi.')
            : T('Remove this phone? It stops receiving messages. What it has received stays readable on that phone.',
                'Rimuovere questo telefono? Non riceverà più messaggi. Ciò che ha ricevuto resta leggibile su quel telefono.') }));
          body.push(h('div', { class: 'acts' }, [
            h('button', { class: 'btn danger small', type: 'button', id: 'phone-confirm-' + p.pairing, disabled: inflight > 0, onclick: function () {
              var erase = phoneConfirm.kind === 'erase'; phoneConfirm = null;
              act('phone_remove', { id: p.id, pairing: p.pairing, name: p.name, erase: erase }, 'phone');
            } }, [phoneConfirm.kind === 'erase' ? T('Remove and erase', 'Rimuovi e cancella') : T('Remove', 'Rimuovi')]),
            h('button', { class: 'btn ghost small', type: 'button', onclick: function () { phoneConfirm = null; render(); } }, [T('Cancel', 'Annulla')])]));
        } else {
          body.push(h('div', { class: 'acts' }, [
            h('button', { class: 'btn secondary small', type: 'button', id: 'phone-remove-' + p.pairing, disabled: inflight > 0 || !!P.held,
              onclick: function () { phoneConfirm = { kind: 'remove', pairing: p.pairing }; render(); } }, [T('Remove', 'Rimuovi')]),
            h('button', { class: 'btn ghost small', type: 'button', id: 'phone-erase-' + p.pairing, disabled: inflight > 0 || !!P.held,
              onclick: function () { phoneConfirm = { kind: 'erase', pairing: p.pairing }; render(); } }, [T('Remove and erase', 'Rimuovi e cancella')])]));
        }
        return h('div', { class: 'acard on' }, body);
      })));
    }
    if (P.erase_owed) {
      kids.push(h('p', { class: 'small', id: 'phone-erase-owed', text: P.erase_owed === 1
        ? T('One removed phone will be told to erase its chat when it is next online (Briglia keeps trying for 30 days from the removal).',
            'A un telefono rimosso verrà detto di cancellare la chat quando tornerà online (Briglia continua a provarci per 30 giorni dalla rimozione).')
        : P.erase_owed + T(' removed phones will be told to erase their chat when they are next online (Briglia keeps trying for 30 days from each removal).',
            ' telefoni rimossi riceveranno l’ordine di cancellare la chat quando torneranno online (Briglia continua a provarci per 30 giorni da ciascuna rimozione).') }));
    }
    // Stage S11: the relays in one line, and the user's own relay (advanced).
    var R = P.relays || {};
    var relayHealth = R.health || [];
    if (phones.length || R.custom) {
      var relaysUp = relayHealth.filter(function (r) { return r.up; }).length;
      kids.push(h('p', { class: 'small', id: 'phone-relay-health', text: T('Relays: ', 'Relay: ') + relaysUp + '/' + (relayHealth.length || (R.list || []).length) +
        T(' connected', ' connessi') + (R.custom ? T(' (your own list)', ' (il tuo elenco)') : '') +
        (R.pending ? T('; the phones are being told a new list, and the old relays stay until each phone has it', '; ai telefoni viene comunicato un nuovo elenco, e i relay precedenti restano finché ogni telefono non l’ha ricevuto') : '') }));
    }
    var relayAddress = h('input', { type: 'text', id: 'phone-relay-address', maxlength: '200', autocomplete: 'off', placeholder: 'wss://relay.example.org' });
    var relayActs = [h('button', { class: 'btn secondary small', type: 'button', id: 'phone-relay-add', disabled: inflight > 0 || !!P.held,
      onclick: function () { act('phone_relay_add', { address: relayAddress.value }, 'phone'); } }, [T('Add relay', 'Aggiungi relay')])];
    if (R.custom) {
      relayActs.push(h('button', { class: 'btn ghost small', type: 'button', id: 'phone-relay-reset', disabled: inflight > 0 || !!P.held,
        onclick: function () { act('phone_relay_reset', {}, 'phone'); } }, [T('Use the default relays', 'Usa i relay predefiniti')]));
    }
    kids.push(h('details', { class: 'more', id: 'phone-relay-own' }, [h('summary', { text: T('Use my own relay (advanced)', 'Usa un mio relay (avanzato)') }),
      h('p', { class: 'small', text: T('Your phones and Briglia meet on public relays, which see encrypted messages but not what they say. A relay of your own (or a paid inbox relay) keeps that traffic off the public relays you remove: its operator can still see when encrypted messages pass. Adding a relay keeps the public ones in the list; remove them to stop using them. Paired phones are told the new list first; the old relays stay until each phone has it.',
        'I tuoi telefoni e Briglia si incontrano su relay pubblici, che vedono i messaggi cifrati ma non il loro contenuto. Con un relay tuo (o un relay a pagamento) quel traffico non passa dai relay pubblici che rimuovi: chi gestisce il relay può comunque vedere quando passano messaggi cifrati. Aggiungere un relay lascia nell’elenco quelli pubblici; rimuovili per non usarli più. Ai telefoni abbinati viene comunicato prima il nuovo elenco; i relay precedenti restano finché ogni telefono non l’ha ricevuto.') }),
      (R.list || []).length ? h('div', { class: 'small', id: 'phone-relay-list', text: (R.list || []).join(' · ') }) : null,
      relayAddress, h('div', { class: 'acts' }, relayActs)]));
    var actions = [];
    if (!P.code && P.pair_warning && phoneConfirm && phoneConfirm.kind === 'pair') {
      kids.push(h('div', { class: 'notice warn', id: 'phone-pair-warning' }, [h('div', {}, [
        h('div', { text: P.pair_warning }),
        h('div', { class: 'acts' }, [
          h('button', { class: 'btn primary small', type: 'button', id: 'phone-pair-show', disabled: inflight > 0 || !!P.held,
            onclick: function () { phoneConfirm = null; act('phone_pair', { pair_confirmation: 'show_code' }, 'phone'); } },
            [T('Show pairing code', 'Mostra codice di abbinamento')]),
          h('button', { class: 'btn ghost small', type: 'button', id: 'phone-pair-dismiss',
            onclick: function () { phoneConfirm = null; render(); } }, [T('Cancel', 'Annulla')])])])]));
    } else if (!P.code) {
      actions.push(h('button', { class: 'btn secondary', type: 'button', id: 'phone-pair', disabled: inflight > 0 || !!P.held,
        onclick: function () {
          local.phone = { notice: null };
          if (P.pair_warning) { phoneConfirm = { kind: 'pair' }; render(); return; }
          phoneConfirm = null; act('phone_pair', {}, 'phone');
        } },
        ['+ ' + (phones.length ? T('Pair another phone', 'Abbina un altro telefono') : T('Pair a phone', 'Abbina un telefono'))]));
    }
    if (phoneConfirm && phoneConfirm.kind === 'reset') {
      kids.push(h('div', { class: 'notice warn', id: 'phone-reset-confirm' }, [h('div', {}, [
        // (Only the first assistant's reset is for the whole computer.)
        h('div', { text: (P.pair_warning ? T('Reset the phone link?', 'Azzerare il collegamento con i telefoni?')
          : T('Reset the phone link for all assistants on this computer?', 'Azzerare il collegamento con i telefoni per tutti gli assistenti su questo computer?'))
          + T(' Every phone is removed and has to be paired again, and each starts an empty chat. Use this if you are not sure who can reach your assistant.',
          ' Tutti i telefoni vengono rimossi e vanno abbinati di nuovo, e ciascuno riparte da una chat vuota. Usalo se non sei sicuro di chi può raggiungere il tuo assistente.')
          + (P.erase_owed ? T(' A removed phone that has not been told to erase its chat yet will not be told after the reset.',
            ' Dopo l’azzeramento, a un telefono rimosso che non ha ancora ricevuto l’ordine di cancellare la chat non verrà più detto di farlo.') : '') }),
        h('div', { class: 'acts' }, [
          h('button', { class: 'btn danger small', type: 'button', id: 'phone-reset-confirm-yes', disabled: inflight > 0, onclick: function () { phoneConfirm = null; act('phone_reset', {}, 'phone'); } }, [T('Reset', 'Azzera')]),
          h('button', { class: 'btn ghost small', type: 'button', onclick: function () { phoneConfirm = null; render(); } }, [T('Cancel', 'Annulla')])])])]));
    } else {
      actions.push(h('button', { class: 'btn ghost small', type: 'button', id: 'phone-reset', disabled: inflight > 0 || !!P.held,
        onclick: function () { phoneConfirm = { kind: 'reset' }; render(); } }, [T('Reset phone link…', 'Azzera il collegamento…')]));
    }
    kids.push(h('div', { class: 'actions' }, actions));
    return h('div', { class: 'assistants', id: 'phone-section' }, kids);
  }

  // ---------- Assistants (several assistants, MULTI_ASSISTANT_PLAN §28.3) ----------
  var renaming = null;          // profile whose name and character are being edited
  var renameValue = '';
  var renameCharacter = null;   // the character picked there, null: not touched
  var deleting = null;          // profile whose card asks to confirm deletion
  var addForm = null;

  // A settings page opened for another assistant from the Assistants page.
  function childNote() {
    if (!S.menu_child) return null;
    return h('div', { class: 'notice info' }, [T('These are the settings of the assistant ‘', 'Queste sono le impostazioni dell’assistente ‘') + (S.assistant_name || '') +
      T('’. Turn it on and off in your first assistant’s menu.', '’. Accendilo e spegnilo nel menu del tuo primo assistente.')]);
  }

  function slugify(name) {
    var t = (name || '').normalize ? name.normalize('NFD').replace(/[̀-ͯ]/g, '') : (name || '');
    t = t.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 20).replace(/-+$/, '');
    return t || 'assistant';
  }

  function renameButton(c, A, label) {
    return h('button', { class: 'btn ghost small', type: 'button', id: 'edit-' + c.profile, disabled: inflight > 0 || A.gate,
      onclick: function () { renaming = c.profile; renameValue = c.name; renameCharacter = null; deleting = null; render(); } }, [label || T('Name and character', 'Nome e personaggio')]);
  }

  function renameRow(c, A) {
    var free = A.free_characters || [];
    var choices = c.character && free.length ? Object.keys(characterLabels()).filter(function (id) {
      return id === c.character || free.indexOf(id) !== -1;
    }) : [];
    var input = h('input', { type: 'text', id: 'rename-' + c.profile, value: renameValue, maxlength: '40', autocomplete: 'off', 'aria-label': T('Name', 'Nome') });
    input.addEventListener('input', function () { renameValue = input.value; });
    return h('div', { class: 'edit' }, [
      h('div', { class: 'input-row' }, [input]),
      choices.length ? characterChips(choices, 'rename-character-', renameCharacter || c.character, function (id) { renameCharacter = id; render(); }) : null,
      h('div', { class: 'acts' }, [
        h('button', { class: 'btn primary small', type: 'button', id: 'rename-save', disabled: inflight > 0, onclick: function () {
          var body = { profile: c.profile, name: renameValue };
          if (renameCharacter && renameCharacter !== c.character) body.character = renameCharacter;
          act('assistant_rename', body, 'assistants').then(function (j) { if (j.ok) { renaming = null; render(); } });
        } }, [T('Save', 'Salva')]),
        h('button', { class: 'btn ghost small', type: 'button', onclick: function () { renaming = null; render(); } }, [T('Cancel', 'Annulla')])])]);
  }

  function assistantsSection() {
    var A = S.assistants;
    if (!A) return null;
    var cards = A.cards || [];
    var gate = A.gate ? h('div', { class: 'notice warn' }, [T('Briglia is replacing its memory right now (a wipe or a memory import); the assistants can be changed again in a moment.',
      'Briglia sta sostituendo la sua memoria (cancellazione o importazione); tra un momento potrai di nuovo modificare gli assistenti.')]) : null;
    var addBtn = h('button', { class: 'btn secondary', type: 'button', id: 'assistant-add', disabled: inflight > 0 || A.gate || cards.length >= A.max,
      onclick: function () { addForm = { name: '', profile: '', profileTouched: false, template: '', copy: true, token: '', character: null }; local.assistants = { notice: null }; view = { kind: 'addassistant' }; render(); window.scrollTo(0, 0); } },
      ['+ ' + T('New assistant', 'Nuovo assistente')]);
    if (cards.length < 2) {
      var first = S.assistant || {};
      var only = first.name && !first.is_new ? { profile: 'default', name: first.name, character: first.character } : null;
      return h('div', { class: 'assistants single' }, [h('h2', { class: 'section', text: T('Assistants', 'Assistenti') }), notice('assistants'), gate,
        only && renaming === 'default' ? renameRow(only, A) : null,
        h('div', { class: 'actions' }, [addBtn, only && renaming !== 'default' ? renameButton(only, A, T(only.name + '’s name and character', 'Nome e personaggio di ' + only.name)) : null])]);
    }
    var grid = h('div', { class: 'acards' }, cards.map(function (c) {
      // On its way: neither button until it is on, off or didn't start.
      var moving = c.starting || c.stopping;
      var state = c.state !== 'active' ? (c.state === 'adding' ? T('Being set up', 'In preparazione') : T('Being removed', 'In rimozione'))
        : c.stopping ? T('Turning off…', 'Spegnimento…') : c.running ? T('On', 'Acceso')
        : c.starting ? T('Starting…', 'Avvio…') : c.failed ? T('Didn’t start', 'Non si è avviato') : T('Off', 'Spento');
      var buttons = [];
      if (!c.is_default && c.state === 'active') {
        buttons.push(h('button', { class: 'btn secondary small', type: 'button', disabled: inflight > 0 || A.gate,
          onclick: function () { act('assistant_settings', { profile: c.profile }, 'assistants'); } }, [T('Settings', 'Impostazioni')]));
        if (!moving && !c.running) buttons.push(h('button', { class: 'btn primary small', type: 'button', id: 'start-' + c.profile, disabled: inflight > 0 || A.gate,
          onclick: function () { c.starting = true; act('assistant_start', { profile: c.profile }, 'assistants'); } }, ['▶ ' + T('Turn on', 'Accendi')]));
        if (!moving && c.running) buttons.push(h('button', { class: 'btn danger small', type: 'button', id: 'stop-' + c.profile, disabled: inflight > 0 || A.gate,
          onclick: function () { c.stopping = true; act('assistant_stop', { profile: c.profile }, 'assistants'); } }, ['■ ' + T('Turn off', 'Spegni')]));
      }
      if (c.state === 'active') buttons.push(renameButton(c, A));
      // Also on a card left half-way by a crash: deleting finishes it.
      if (!c.is_default) buttons.push(h('button', { class: 'btn ghost small', type: 'button', id: 'delete-' + c.profile, disabled: inflight > 0 || A.gate,
        onclick: function () { deleting = c.profile; renaming = null; render(); } }, [T('Delete…', 'Elimina…')]));
      var body = [h('div', { class: 'top' }, [h('span', { class: 'ttl', text: c.name }),
        h('span', { class: 'badge ' + (moving ? 'opt' : c.running ? 'ok' : c.failed ? 'todo' : 'opt'), text: state })]),
        h('div', { class: 'val', text: [c.bot || (c.has_bot ? T('bot set', 'bot impostato') : T('no Telegram bot yet', 'nessun bot Telegram')), c.model || ''].filter(Boolean).join(' · ') }),
        c.is_default ? h('div', { class: 'small', text: T('Your first assistant (this menu).', 'Il tuo primo assistente (questo menu).') })
          : c.older && !c.stopping ? h('div', { class: 'small', id: 'older-' + c.profile, text: T('Still runs the previous version of Briglia. Turn it off and on again.',
            'Usa ancora la versione precedente di Briglia. Spegnilo e riaccendilo.') }) : null];
      if (renaming === c.profile) {
        body.push(renameRow(c, A));
      } else if (deleting === c.profile && !c.is_default) {
        body.push(h('div', { class: 'notice warn', id: 'delete-confirm-' + c.profile }, [h('div', {}, [
          h('div', {}, [h('b', { text: T('Delete ', 'Eliminare ') + c.name + '?' })]),
          h('p', { text: T('Deleting this assistant stops its current task and permanently deletes its private memory, reminders, automations and settings from this computer. You can’t undo this.',
            'L’eliminazione interrompe il lavoro in corso e cancella definitivamente da questo computer la memoria privata, i promemoria, le automazioni e le impostazioni dell’assistente. Non puoi annullare questa operazione.') }),
          h('p', { text: T('What it wrote to your other assistants stays, and so do your files, accounts and the chats on your phones.',
            'Quello che ha scritto agli altri assistenti resta, e restano anche i tuoi file, gli account e le chat sui tuoi telefoni.') }),
          h('div', { class: 'acts' }, [
            h('button', { class: 'btn danger small', type: 'button', id: 'delete-yes-' + c.profile, disabled: inflight > 0 || A.gate, onclick: function () {
              deleting = null; act('assistant_delete', { profile: c.profile, name: c.name }, 'assistants');
            } }, [T('Delete ', 'Elimina ') + c.name]),
            h('button', { class: 'btn ghost small', type: 'button', onclick: function () { deleting = null; render(); } }, [T('Cancel', 'Annulla')])])])]));
      } else {
        body.push(h('div', { class: 'acts' }, buttons));
      }
      return h('div', { class: 'acard' + (c.running ? ' on' : '') }, body);
    }));
    return h('div', { class: 'assistants' }, [
      h('h2', { class: 'section', text: T('Assistants', 'Assistenti') }),
      notice('assistants'), gate, grid,
      h('div', { class: 'actions' }, [addBtn, h('span', { class: 'small', text: T('Up to ', 'Fino a ') + A.max + T(' assistants on this computer.', ' assistenti su questo computer.') })]),
    ]);
  }

  function characterLabels() {
    return {
      bree: ['Bree', T('pony', 'pony')], ginger: ['Ginger', T('fox', 'volpe')],
      tofu: ['Tofu', T('rabbit', 'coniglio')], domino: ['Domino', T('panda', 'panda')],
      rigatoni: ['Rigatoni', T('kitten', 'gattino')], hugo: ['Hugo', T('elephant', 'elefante')],
      mango: ['Mango', T('duckling', 'anatroccolo')], verdi: ['Verdi', T('turtle', 'tartaruga')]
    };
  }

  function characterChips(ids, prefix, chosen, pick) {
    var labels = characterLabels();
    return h('div', { class: 'chips', role: 'group', 'aria-label': T('Character', 'Personaggio') }, ids.map(function (id) {
      var on = id === chosen;
      return h('button', { type: 'button', id: prefix + id, class: 'chip' + (on ? ' on' : ''), 'aria-pressed': on ? 'true' : 'false',
        onclick: function () { pick(id); } }, [labels[id][0] + ' (' + labels[id][1] + ')']);
    }));
  }

  function characterPicker(A, f, setName) {
    var labels = characterLabels();
    var free = Object.keys(labels).filter(function (id) {
      return Array.isArray(A.free_characters) && A.free_characters.indexOf(id) !== -1;
    });
    var picked = f.character;
    if (!free.length && !picked) return null;
    // Keep an invalidated selection blocked even if a later poll restores
    // the old list. Only a deliberate pick or reset can release it.
    if (picked && (free.indexOf(picked.id) === -1 || picked.basis !== A.character_basis)) picked.stale = true;
    var stale = picked && picked.stale;
    function option(id, label, active) {
      return h('button', { type: 'button', id: 'assistant-character-' + (id || 'auto'),
        class: 'chip' + (active ? ' on' : ''), 'aria-pressed': active ? 'true' : 'false',
        disabled: inflight > 0 || A.gate, onclick: function () {
          f.character = id ? { id: id, basis: A.character_basis, stale: false } : null;
          if (id) setName(labels[id][0]);
          local.assistants.notice = null;
          render();
        } }, [label]);
    }
    var options = [option('', T('Assign automatically', 'Assegna automaticamente'), !picked)];
    free.forEach(function (id) {
      options.push(option(id, labels[id][0] + ' (' + labels[id][1] + ')', picked && !stale && picked.id === id));
    });
    return h('div', { class: 'input-wrap', role: 'group', 'aria-labelledby': 'assistant-character-label' }, [
      h('div', { class: 'label', id: 'assistant-character-label', text: T('Character (optional)', 'Personaggio (facoltativo)') }),
      stale ? h('div', { class: 'notice warn', role: 'alert', id: 'assistant-character-stale' }, [
        T('The list changed. Choose a character again or select “Assign automatically”.',
          'L’elenco è cambiato. Scegli di nuovo un personaggio o seleziona “Assegna automaticamente”.')]) : null,
      h('div', { class: 'chips' }, options)
    ]);
  }

  function addAssistantView() {
    var A = S.assistants || { templates: [] };
    var f = addForm;
    var nameIn = h('input', { type: 'text', id: 'assistant-name', value: f.name, maxlength: '40', autocomplete: 'off', placeholder: T('e.g. Work', 'es. Lavoro') });
    function setName(name) {
      f.name = name;
      if (!f.profileTouched) { f.profile = slugify(name); idIn.value = f.profile; }
    }
    nameIn.addEventListener('input', function () { setName(nameIn.value); });
    var idIn = h('input', { type: 'text', id: 'assistant-profile', value: f.profile, maxlength: '24', autocomplete: 'off' });
    idIn.addEventListener('input', function () { f.profile = idIn.value; f.profileTouched = true; });
    var tokIn = h('input', { type: 'password', id: 'assistant-token', autocomplete: 'off', placeholder: '123456789:AA…' });
    tokIn.value = f.token;
    tokIn.addEventListener('input', function () { f.token = tokIn.value; });
    var templates = h('div', { class: 'chips' }, (A.templates || []).map(function (t) {
      return h('button', { class: 'chip' + (f.template === t.id ? ' on' : ''), type: 'button', onclick: function () {
        f.template = f.template === t.id ? '' : t.id;
        if (f.template) setName(t.name);
        render();
      } }, [t.name]);
    }));
    var copy = h('input', { type: 'checkbox', id: 'assistant-copy' });
    copy.checked = f.copy;
    copy.addEventListener('change', function () { f.copy = copy.checked; });
    var picker = characterPicker(A, f, setName);
    function blocked() {
      return inflight > 0 || !S.assistants || S.assistants.gate || (f.character && f.character.stale);
    }
    return [
      h('div', { class: 'eyebrow', text: T('Assistants', 'Assistenti') }),
      h('h1', { text: T('New assistant', 'Nuovo assistente') }),
      h('p', { class: 'lead', text: T('Give each assistant its own area, such as work, health or personal matters. Each has its own memory and settings, and they all run at the same time.',
        'Dai a ogni assistente un ambito diverso, come lavoro, salute o questioni personali. Ognuno ha la sua memoria e le sue impostazioni, e funzionano tutti insieme.') }),
      h('p', { class: 'small', text: T('They can write to each other. Each can read all of these messages, and the others’ files on this computer. If two of them work on the same files, one can undo the other’s changes.',
        'Possono scriversi. Ognuno può leggere tutti questi messaggi e i file degli altri su questo computer. Se due lavorano sugli stessi file, uno può annullare le modifiche dell’altro.') }),
      notice('assistants'),
      picker,
      h('div', { class: 'input-wrap' }, [h('label', { text: T('A starting point (optional)', 'Un punto di partenza (facoltativo)') }), templates]),
      h('div', { class: 'input-wrap' }, [h('label', { for: 'assistant-name', text: T('Its name', 'Il suo nome') }), h('div', { class: 'input-row' }, [nameIn])]),
      h('div', { class: 'input-wrap' }, [h('label', { for: 'assistant-profile', text: T('Short name for commands (can’t be changed later)', 'Nome breve per i comandi (non si può cambiare dopo)') }), h('div', { class: 'input-row' }, [idIn])]),
      h('label', { class: 'check', for: 'assistant-copy' }, [copy, ' ' + T('Use the same API keys and AI as your first assistant', 'Usa le stesse chiavi API e la stessa AI del tuo primo assistente')]),
      h('h2', { class: 'section', text: T('Its own Telegram bot', 'Il suo bot Telegram') }),
      h('ol', { class: 'howto' }, [
        h('li', {}, [T('Open ', 'Apri '), link('https://t.me/BotFather', '@BotFather'), T(' and send /newbot.', ' e invia /newbot.')]),
        h('li', {}, [T('Pick a name and a username ending in “bot”.', 'Scegli un nome e un username che finisca con “bot”.')]),
        h('li', {}, [T('Paste the token it gives you here.', 'Incolla qui il token che ti dà.')]),
      ]),
      h('div', { class: 'input-wrap' }, [h('label', { for: 'assistant-token', text: T('Bot token (you can also add it later)', 'Token del bot (puoi anche aggiungerlo dopo)') }), h('div', { class: 'input-row' }, [tokIn])]),
      h('div', { class: 'actions' }, [
        h('button', { class: 'btn primary', type: 'button', id: 'assistant-create', disabled: blocked(), onclick: function () {
          if (blocked()) return;
          var body = { name: f.name, profile: f.profile, template: f.template, copy_keys: f.copy, token: f.token.trim() };
          if (f.character) {
            body.character = f.character.id;
            body.character_basis = f.character.basis;
          }
          act('assistant_add', body, 'assistants').then(function (j) {
            if (!j.ok) return;
            f.token = '';
            // Green only if it is on or starting.
            var off = ((S.assistants || {}).cards || []).some(function (c) { return c.name === body.name.trim() && !c.running && !c.starting; });
            local.assistants = { notice: { kind: off ? 'info' : 'ok', text: j.message } };
            backToDashboard();
          });
        } }, [inflight > 0 ? T('Setting it up…', 'Lo preparo…') : T('Create assistant', 'Crea assistente')]),
        h('button', { class: 'btn ghost', type: 'button', onclick: function () { f.token = ''; backToDashboard(); } }, [T('Cancel', 'Annulla')]),
      ]),
    ];
  }

  // Read-only Security note (security plan Phase 0). Never a green "up to
  // date": it says what the local checks found and where the details are.
  function securityNote() {
    var sec = S.security;
    if (!sec) return null;
    var reasons = (lang() === 'it' ? sec.attention_it : sec.attention) || [];
    var text;
    if (reasons.length) text = T('🛡️ Security needs attention: ', '🛡️ Sicurezza, da controllare: ') + reasons.join('; ') + (hostedApp()
      ? T('. Details: send /status to Briglia.', '. Dettagli: invia /status a Briglia.')
      : T('. Details: type briglia doctor in a terminal.', '. Dettagli: scrivi briglia doctor in un terminale.'));
    else if (sec.checking) text = T('🛡️ Security: checking this computer’s updates…', '🛡️ Sicurezza: controllo degli aggiornamenti di questo computer in corso…');
    else text = hostedApp()
      ? T('🛡️ Security: the local checks found nothing to fix. Details: send /status to Briglia.', '🛡️ Sicurezza: i controlli locali non hanno trovato nulla da sistemare. Dettagli: invia /status a Briglia.')
      : T('🛡️ Security: the local checks found nothing to fix. Details: type briglia doctor in a terminal.', '🛡️ Sicurezza: i controlli locali non hanno trovato nulla da sistemare. Dettagli: scrivi briglia doctor in un terminale.');
    var note = h('p', { class: 'small security' + (reasons.length ? ' attention' : ''), text: text });
    if (typeof sec.update_check !== 'boolean') return note;
    // Update-check switch (security plan v8 §5.6): Briglia checks for a new
    // version every 6 hours and tells you once. Only the Mac app installs without being asked.
    var on = sec.update_check;
    var sw = h('p', { class: 'small' }, [
      on ? T('Update check: on (Briglia tells you once when a new version is out; this check never installs anything). ',
             'Controllo aggiornamenti: attivo (Briglia ti avvisa una volta quando esce una nuova versione; questo controllo non installa nulla). ')
         : T('Update check: off. ', 'Controllo aggiornamenti: disattivato. '),
      h('button', { class: 'btn ghost small', type: 'button', onclick: function () { act('upgradecheck', { on: !on }, 'dashboard'); } },
        [on ? T('Turn off', 'Disattiva') : T('Turn on', 'Attiva')]),
      hostedApp() ? T(' Briglia for Mac can install updates by itself; the switch for that is in the app’s Settings.',
                      ' Briglia per Mac può installare gli aggiornamenti da solo; l’interruttore è nelle Impostazioni dell’app.') : null]);
    return h('div', {}, [note, sw]);
  }

  // The live hub: Briglia keeps running while this page is open.
  function liveDashboard(missing, grid) {
    var service = S.run_mode === 'service';
    return [
      usingBar(),
      h('div', { class: 'eyebrow', text: T('Settings', 'Impostazioni') }),
      h('h1', { text: S.menu_child && S.assistant_name ? S.assistant_name : 'Briglia' }),
      h('div', { class: 'runstate on' }, [h('span', { class: 'pausedot' }), h('span', {}, [h('b', { text: T('Briglia is running', 'Briglia è in funzione') }),
        ' · ' + T('changes apply right away, between messages.', 'le modifiche valgono subito, tra un messaggio e l’altro.')])]),
      missing.length ? h('div', { class: 'notice warn' }, [T('Still needed: ', 'Mancano ancora: ') + missing.map(function (s) { return s.title; }).join(', ') + '.']) : null,
      notice('dashboard'),
      childNote(),
      assistantsSection(),
      phoneSection(),
      securityNote(),
      lanesSection(),
      h('h2', { class: 'section', text: T('Other settings', 'Altre impostazioni') }),
      grid,
      h('div', { class: 'actions' }, [
        h('button', { class: 'btn ghost', type: 'button', onclick: function () { finish('quit'); } }, [T('Close this page', 'Chiudi questa pagina')]),
      ]),
      S.menu_child ? null : h('p', { class: 'small', text: S.run_mode === 'app'
        ? T('Stop (top right) turns Briglia off. To start it again, open the Briglia app and turn it on.', 'Ferma (in alto a destra) spegne Briglia. Per riavviarlo, apri l\u2019app Briglia e accendilo.')
        : service
        ? T('Stop (top right) turns Briglia off, also after a restart of this computer. To start it again, type briglia menu.', 'Ferma (in alto a destra) spegne Briglia, anche dopo un riavvio del computer. Per riavviarlo, scrivi briglia menu.')
        : T('Stop (top right) closes Briglia in its Terminal window. To start it again, type briglia menu.', 'Ferma (in alto a destra) chiude Briglia nella sua finestra del Terminale. Per riavviarlo, scrivi briglia menu.') }),
    ];
  }

  function finishView() {
    var mac = S.platform !== 'linux';
    // Started by the Briglia app: Briglia already runs, there is nothing to
    // start and no Terminal window to keep. Close, or back to the settings.
    if (hostedApp()) {
      return [
        h('div', { class: 'celebrate' }, [svg(CHECK, { width: '3' })]),
        h('h1', { text: T('Everything’s ready!', 'È tutto pronto!') }),
        h('p', { class: 'lead', text: T('Briglia is running, started by the Briglia app. You can close this page.', 'Briglia è in funzione, avviato dall’app Briglia. Puoi chiudere questa pagina.') }),
        h('p', { class: 'small', text: T('To change anything later, open the settings from the Briglia app.', 'Per cambiare qualcosa in futuro, apri le impostazioni dall’app Briglia.') }),
        notice('finish'),
        h('div', { class: 'actions' }, [
          h('button', { class: 'btn primary', type: 'button', onclick: function () { finish('quit'); } }, [T('Close', 'Chiudi')]),
          h('button', { class: 'btn ghost', type: 'button', onclick: backToDashboard }, [T('See all settings', 'Vedi tutte le impostazioni')]),
        ]),
      ];
    }
    // Another assistant: the first one's page turns it on.
    if (S.menu_child) {
      return [
        h('div', { class: 'celebrate' }, [svg(CHECK, { width: '3' })]),
        h('h1', { text: T('Everything’s ready!', 'È tutto pronto!') }),
        h('p', { class: 'lead', text: S.running ? T('This assistant is on. You can close this page.', 'Questo assistente è acceso. Puoi chiudere questa pagina.')
          : T('Now turn it on in your first assistant’s menu: type briglia menu in a terminal and find it under Assistants.', 'Ora accendilo nel menu del tuo primo assistente: scrivi briglia menu in un terminale e cercalo in Assistenti.') }),
        notice('finish'),
        h('div', { class: 'actions' }, [
          h('button', { class: 'btn primary', type: 'button', onclick: function () { finish('quit'); } }, [T('Close', 'Chiudi')]),
          h('button', { class: 'btn ghost', type: 'button', onclick: backToDashboard }, [T('See all settings', 'Vedi tutte le impostazioni')]),
        ]),
      ];
    }
    if (offInApp()) {
      return [
        h('div', { class: 'celebrate' }, [svg(CHECK, { width: '3' })]),
        h('h1', { text: T('Everything’s ready!', 'È tutto pronto!') }),
        h('p', { class: 'lead', text: T('Now turn Briglia on in the Briglia app. You can close this page.', 'Ora accendi Briglia dall’app Briglia. Puoi chiudere questa pagina.') }),
        notice('finish'),
        h('div', { class: 'actions' }, [
          h('button', { class: 'btn primary', type: 'button', onclick: function () { finish('quit'); } }, [T('Close', 'Chiudi')]),
          h('button', { class: 'btn ghost', type: 'button', onclick: backToDashboard }, [T('See all settings', 'Vedi tutte le impostazioni')]),
        ]),
      ];
    }
    return [
      h('div', { class: 'celebrate' }, [svg(CHECK, { width: '3' })]),
      h('h1', { text: T('Everything’s ready!', 'È tutto pronto!') }),
      h('p', { class: 'lead', text: mac
        ? T('Briglia will run in the Terminal window you started this from. Keep that window open (you can minimize it) and talk to Briglia on Telegram.', 'Briglia funzionerà nella finestra del Terminale da cui l’hai avviato. Lasciala aperta (puoi ridurla a icona) e parla con Briglia su Telegram.')
        : T('Briglia will run in the background and start by itself whenever this computer turns on. Talk to it on Telegram.', 'Briglia funzionerà in background e partirà da solo a ogni accensione del computer. Parlagli su Telegram.') }),
      h('p', { class: 'small', text: T('To change anything later, type briglia menu in a terminal.', 'Per cambiare qualcosa in futuro, scrivi briglia menu in un terminale.') }),
      notice('finish'),
      h('div', { class: 'actions' }, [
        h('button', { class: 'btn primary', type: 'button', onclick: function () { finish('start'); } }, [T('Start Briglia', 'Avvia Briglia')]),
        h('button', { class: 'btn ghost', type: 'button', onclick: function () { finish('quit'); } }, [T('Not now', 'Non ora')]),
      ]),
    ];
  }

  function closingView() {
    var stays = S.assistants && S.assistants.stays_on;
    stays = stays ? h('p', { class: 'lead', id: 'stays-on', text: plain(stays) }) : null;
    var start = S.closing === 'start';
    var mac = S.platform !== 'linux';
    if (S.closing === 'stop' && S.running) {
      return h('div', { class: 'gone' }, [
        h('h1', { text: T('Stopping Briglia', 'Fermo Briglia') }),
        h('p', { class: 'lead', text: hostedApp()
          ? T('Briglia is shutting down. Everything is saved; you can close this page. To start it again, open the Briglia app and turn it on.', 'Briglia si sta spegnendo. È tutto salvato; puoi chiudere questa pagina. Per riavviarlo, apri l’app Briglia e accendilo.')
          : T('Briglia is shutting down. Everything is saved; you can close this page. To start it again, type briglia menu.', 'Briglia si sta spegnendo. È tutto salvato; puoi chiudere questa pagina. Per riavviarlo, scrivi briglia menu.') }), stays,
      ]);
    }
    if (S.closing === 'stop') {
      return h('div', { class: 'gone' }, [
        h('h1', { text: T('Briglia is stopped', 'Briglia è fermo') }),
        h('p', { class: 'lead', text: mac ? T('Everything is saved. You can close this page. To start Briglia again, type briglia menu and press Start.', 'È tutto salvato. Puoi chiudere questa pagina. Per riavviare Briglia, scrivi briglia menu e premi Avvia.')
          : T('Everything is saved, and Briglia won’t start by itself when this computer turns on. To start it again, type briglia menu and press Start.', 'È tutto salvato, e Briglia non partirà da solo all’accensione del computer. Per riavviarlo, scrivi briglia menu e premi Avvia.') }), stays,
      ]);
    }
    return h('div', { class: 'gone' }, [
      h('div', { class: 'celebrate' }, [svg(CHECK, { width: '3' })]),
      h('h1', { text: start ? T('Briglia is starting', 'Briglia si sta avviando') : T('All saved', 'Tutto salvato') }),
      h('p', { class: 'lead', text: start ? (mac ? T('Keep the Terminal window open. Now say hello to your bot on Telegram! You can close this page.', 'Lascia aperta la finestra del Terminale. Ora saluta il tuo bot su Telegram! Puoi chiudere questa pagina.') : T('It runs in the background now. Say hello to your bot on Telegram! You can close this page.', 'Ora funziona in background. Saluta il tuo bot su Telegram! Puoi chiudere questa pagina.'))
        : (S.running ? (hostedApp()
            ? T('Briglia keeps running. You can close this page; open it again from the Briglia app any time.', 'Briglia continua a funzionare. Puoi chiudere questa pagina; riaprila dall’app Briglia quando vuoi.')
            : T('Briglia keeps running. You can close this page; type briglia menu any time to come back.', 'Briglia continua a funzionare. Puoi chiudere questa pagina; scrivi briglia menu quando vuoi per tornare qui.'))
          : offInApp() ? T('You can close this page. Open it again from the Briglia app any time.', 'Puoi chiudere questa pagina. Riaprila dall’app Briglia quando vuoi.')
          : T('You can close this page. Type briglia menu any time to come back.', 'Puoi chiudere questa pagina. Scrivi briglia menu quando vuoi per tornare qui.')) }),
    ]);
  }

  // Linux: the service is started and health-checked while this page stays
  // open; "running" appears only after that check passed.
  function startupView() {
    var u = S.startup;
    if (u.state === 'running') {
      return [h('h1', { text: T('Starting Briglia', 'Avvio Briglia') }),
        h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), u.step || T('One moment…', 'Un momento…')]),
        h('p', { class: 'small', text: T('Keep this page open until it’s done.', 'Lascia aperta questa pagina finché non ha finito.') })];
    }
    return [h('h1', { text: T('Briglia didn’t start', 'Briglia non si è avviato') }),
      h('div', { class: 'notice bad' }, [u.message || T('Something went wrong.', 'Qualcosa è andato storto.')]),
      notice('startup'),
      h('p', { class: 'small', text: T('Your settings are saved. You can try again, or close and look at it later.', 'Le impostazioni sono salvate. Puoi riprovare, oppure chiudere e guardarci più tardi.') }),
      h('div', { class: 'actions' }, [
        h('button', { class: 'btn primary', type: 'button', disabled: inflight > 0, onclick: function () { act('finish', { what: 'start' }, 'startup'); } }, [T('Try again', 'Riprova')]),
        h('span', { class: 'spacer' }),
        h('button', { class: 'btn ghost', type: 'button', disabled: inflight > 0, onclick: function () { act('finish', { what: 'quit' }, 'startup'); } }, [T('Close without starting', 'Chiudi senza avviare')])])];
  }

  function finish(what) {
    act('finish', { what: what }, view.kind === 'finish' ? 'finish' : 'dashboard');
  }

  function stepHeader(id, eyebrow, title, lead) {
    if (!eyebrow && id === 'ai' && !guided) eyebrow = T('AI provider', 'Fornitore AI');
    return [h('div', { class: 'eyebrow', text: eyebrow || (stepInfo(id).required ? T('Step ', 'Passo ') + (ORDER.indexOf(id) + 1) : T('Optional', 'Facoltativo')) }),
      h('h1', { text: title }), lead ? h('p', { class: 'lead', text: lead }) : null];
  }

  function navButtons(id, primary) {
    var done = isDone(id);
    var optional = !stepInfo(id).required;
    return h('div', { class: 'actions' }, [
      primary || null,
      (guided && done) ? h('button', { class: 'btn primary', type: 'button', onclick: function () { next(id); } }, [T('Continue →', 'Continua →')]) : null,
      (guided && !done && optional) ? h('button', { class: 'btn secondary', type: 'button', onclick: function () { next(id); } }, [T('Skip for now', 'Salta per ora')]) : null,
      h('span', { class: 'spacer' }),
      h('button', { class: 'btn ghost', type: 'button', onclick: backToDashboard }, [guided ? T('See all settings', 'Vedi tutte le impostazioni') : (id === 'ai' ? T('← Your AI providers', '← I tuoi fornitori AI') : T('← Back', '← Indietro'))]),
    ]);
  }

  // Cancel a key being typed: the value and its scheduled or pasted check go
  // with it, so nothing is saved after the form closes.
  function cancelEdit(st) {
    if (st.timer) { clearTimeout(st.timer); st.timer = null; }
    st.gen = (st.gen || 0) + 1;
    st.value = ''; st.sent = null; st.editing = false;
    render();
  }

  // Secret / text field with automatic checking. Its state (value, timer,
  // submission number) lives in local[step], not in the DOM node, so it
  // survives re-renders. A reply counts only for the submission that is
  // still the newest AND whose value is still in the field; a value edited
  // while its check ran is checked next instead of being dropped.
  function field(step, opts) {
    var st = local[step] = local[step] || {};
    var input = h('input', { type: opts.secret && !st.show ? 'password' : 'text', id: 'f-' + step, autocomplete: 'off', spellcheck: 'false',
      placeholder: opts.placeholder || '', 'aria-label': opts.label || 'value' });
    input.value = st.value || '';
    function typed() { return (st.value || '').trim(); }
    function schedule(delay) {
      if (st.timer) clearTimeout(st.timer);
      st.timer = null;
      if (opts.auto !== false && typed().length >= (opts.minAuto || 12)) st.timer = setTimeout(submit, delay);
    }
    function submit() {
      if (st.timer) { clearTimeout(st.timer); st.timer = null; }
      var v = typed();
      if (!v) return;
      if (st.sent === v && (st.checking || st.lastOk)) return;   // already checking / saved this exact value
      var seq = (st.seq || 0) + 1;
      st.seq = seq; st.sent = v; st.checking = true; st.lastOk = false;
      render();
      function current() { return st.seq === seq && typed() === v; }
      opts.onSubmit(v, current).then(function (j) {
        if (st.seq !== seq) return;              // a newer submission owns the field
        st.checking = false;
        if (typed() !== v) {                     // edited while checking: keep the new value, check it
          st.sent = null; st.editing = true;
          render(); schedule(300);
          return;
        }
        st.lastOk = !!(j && j.ok && !j.stale);
        if (st.lastOk) { st.value = ''; st.sent = null; st.editing = false; }
        render();
        var again = $('f-' + step); if (again && !st.lastOk) again.focus();
      });
    }
    input.addEventListener('input', function () {
      st.value = input.value; st.lastOk = false;
      if (opts.onInput) opts.onInput(st.value);
      schedule(1200);
    });
    input.addEventListener('paste', function () {
      if (opts.auto === false) return;
      var gen = st.gen || 0;
      setTimeout(function () { if ((st.gen || 0) !== gen) return; st.value = input.value; submit(); }, 60);
    });
    input.addEventListener('keydown', function (e) { if (e.key === 'Enter') { e.preventDefault(); st.value = input.value; submit(); } });
    var row = h('div', { class: 'input-row' }, [input,
      opts.secret ? h('button', { class: 'btn secondary small', type: 'button', onclick: function () { st.show = !st.show; render(); } }, [st.show ? T('Hide', 'Nascondi') : T('Show', 'Mostra')]) : null,
      opts.button ? h('button', { class: 'btn primary', type: 'button', onclick: submit, disabled: !!st.checking }, [opts.button]) : null]);
    var status = null;
    if (st.checking) status = h('div', { class: 'status work' }, [h('span', { class: 'spinner small' }), opts.checkingText || T('Checking…', 'Controllo…')]);
    setTimeout(function () { var f = $('f-' + step); if (f && document.activeElement === document.body) f.focus(); }, 0);
    return h('div', { class: 'input-wrap' }, [opts.label ? h('label', { for: 'f-' + step, text: opts.label }) : null, row, status]);
  }

  function savedBox(text, sub) {
    return h('div', { class: 'saved' }, [svg(CHECK, { stroke: 'currentColor', width: '3' }), h('span', {}, [text, sub ? h('span', { class: 'sub', text: ' \u00b7 ' + sub }) : null])]);
  }

  // Voice and images run through OpenRouter (an OpenRouter key saved, no OpenAI key, any lane).
  function viaOR() { return !!(S.ai && S.ai.media_via === 'openrouter'); }
  // The lane being set up or in use is OpenRouter (no OpenAI key needed there).
  function orLane() { return !!(S.ai && S.ai.lane === 'openrouter'); }
  // OpenRouter is the AI Briglia thinks with (or, with nothing in use, the lane being set up): its key then also reads web pages.
  function orMain() { return !!(S.ai && (S.ai.active === 'openrouter' || (!S.ai.active && S.ai.lane === 'openrouter'))); }
  // What the OpenRouter key covers, from the routes the server reports: an OpenAI key, or a Google key with
  // Gemini, keeps its route. Shown only where an OpenRouter route or an OpenRouter lane in use exists.
  function orCovers() {
    var en = [], it = [];
    if (orMain()) { en.push('reads web pages (with GPT-6 Luna)'); it.push('legge le pagine web (con GPT-6 Luna)'); }
    if (viaOR()) { en.push('understands voice messages'); it.push('capisce i messaggi vocali'); }
    if (S.ai.image_via === 'openrouter') { en.push('creates images (with GPT Image 2.5)'); it.push('crea immagini (con GPT Image 2.5)'); }
    if (S.ai.ocr_via === 'openrouter') { en.push('reads text in pictures'); it.push('legge il testo nelle immagini'); }
    function join(xs, and) { return xs.length < 2 ? xs.join('') : xs.slice(0, -1).join(', ') + and + xs[xs.length - 1]; }
    return T(join(en, ' and '), join(it, ' e '));
  }
  function KEYS() { return {
    serper: { title: T('Web search', 'Ricerca web'), lead: T('Briglia can search the web for free with Parallel — no account needed. Searches go to Parallel and may be used to train their models. For more private, better search, add a Serper.dev key.', 'Briglia può cercare sul web gratis con Parallel, senza account. Le ricerche vanno a Parallel e possono essere usate per addestrare i suoi modelli. Per una ricerca più privata e migliore, aggiungi una chiave Serper.dev.'),
      keyless: true, addLabel: T('Add a Serper.dev key (optional)', 'Aggiungi una chiave Serper.dev (facoltativa)'),
      keyHow: T('Serper searches Google. Its free plan includes 2,500 searches.', 'Serper cerca su Google. Il piano gratuito include 2.500 ricerche.'),
      steps: [[T('Open ', 'Apri '), link('https://serper.dev/signup', 'serper.dev'), T(' and sign up (free, no card needed).', ' e registrati (gratis, senza carta).')], [T('In the dashboard, open ', 'Nella dashboard apri '), h('b', { text: 'API Key' }), T(' and copy it.', ' e copiala.')], [T('Paste it below. It’s checked automatically.', 'Incollala qui sotto. Viene controllata in automatico.')]],
      placeholder: T('Paste your Serper key', 'Incolla la chiave Serper') },
    jina: { title: T('Reading web pages', 'Lettura pagine web'), lead: T('Briglia reads web pages for free with Jina. For more reliable, better page reading, add a Jina.ai key.', 'Briglia legge le pagine web gratis con Jina. Per una lettura più affidabile e migliore, aggiungi una chiave Jina.ai.'),
      keyless: true, addLabel: T('Add a Jina.ai key (optional)', 'Aggiungi una chiave Jina.ai (facoltativa)'),
      keyHow: T('Without a key Jina reads up to about 18 pages a minute, and some sites are sometimes blocked for keyless readers.', 'Senza chiave Jina legge fino a circa 18 pagine al minuto, e alcuni siti a volte sono bloccati per chi legge senza chiave.'),
      steps: [[T('Open ', 'Apri '), link('https://jina.ai/reader', 'jina.ai/reader'), '.'], [T('Copy your API key (it starts with ', 'Copia la tua chiave API (inizia con '), h('b', { text: 'jina_' }), T('). Sign in to keep your free credits.', '). Accedi per conservare i crediti gratuiti.')], [T('Paste it below.', 'Incollala qui sotto.')]],
      placeholder: 'jina_…' },
    openai: S.ai && S.ai.openai_required ? { title: T('OpenAI key', 'Chiave OpenAI'),
      lead: T((stepInfo('openai').required ? 'Needed with ' : 'Useful with ') + stepInfo('ai').title + ': Briglia reads web pages with OpenAI (much faster than other models); the research itself runs on your main model. The same key also lets Briglia understand voice messages and create images.', (stepInfo('openai').required ? 'Serve con ' : 'Utile con ') + stepInfo('ai').title + ': Briglia legge le pagine web con OpenAI (molto più veloce degli altri modelli); la ricerca vera e propria usa il tuo modello principale. La stessa chiave permette anche di capire i messaggi vocali e creare immagini.'),
      extra: T('OpenAI bills API use per request, so you add a few dollars of credit. Reading the pages of a search costs cents per question.', 'OpenAI fa pagare l’uso delle API a richiesta, quindi aggiungi qualche dollaro di credito. Leggere le pagine di una ricerca costa pochi centesimi.'),
      steps: null, placeholder: 'sk-…' } : (viaOR() || (S.ai && S.ai.active === 'openrouter')) ? { title: T('Voice messages & images', 'Messaggi vocali e immagini'),
      lead: orMain()
        ? T('Covered by your OpenRouter key: with it Briglia ' + orCovers() + ' — no other key needed.', 'Coperto dalla tua chiave OpenRouter: con quella Briglia ' + orCovers() + ', senza altre chiavi.')
        : T('Covered by your OpenRouter key: with it Briglia ' + orCovers() + ' — no OpenAI key needed. The AI Briglia thinks with doesn’t change.', 'Coperto dalla tua chiave OpenRouter: con quella Briglia ' + orCovers() + ', senza chiave OpenAI. L’AI con cui Briglia ragiona non cambia.'),
      extra: T('Optional: if you add an OpenAI API key, Briglia uses OpenAI for these instead. OpenAI bills API use per request.', 'Facoltativo: se aggiungi una chiave API di OpenAI, Briglia userà OpenAI per queste funzioni. OpenAI fa pagare l’uso delle API a richiesta.'),
      steps: null, placeholder: 'sk-…' } : (S.ai && S.ai.active) ? { title: T('Voice messages & images', 'Messaggi vocali e immagini'), lead: T('Optional. With an OpenRouter key, Briglia understands your voice messages, creates images and reads text in pictures, without changing the AI it thinks with. An OpenAI API key works too. Without either, everything else works.', 'Facoltativo. Con una chiave OpenRouter, Briglia capisce i tuoi messaggi vocali, crea immagini e legge il testo nelle immagini, senza cambiare l’AI con cui ragiona. Va bene anche una chiave API di OpenAI. Senza nessuna delle due, tutto il resto funziona.'),
      extra: T('OpenRouter and OpenAI bill this use per request, so you add a few dollars of credit.', 'OpenRouter e OpenAI fanno pagare questo uso a richiesta, quindi aggiungi qualche dollaro di credito.'), orOffer: true,
      steps: null, placeholder: 'sk-…' } : orLane() ? { title: T('Voice messages & images', 'Messaggi vocali e immagini'),
      lead: T('Covered by your OpenRouter key: Briglia reads web pages (with GPT-6 Luna), understands voice messages and creates images (with Google’s Gemini) with it — no other key needed.', 'Coperto dalla tua chiave OpenRouter: Briglia legge le pagine web (con GPT-6 Luna), capisce i messaggi vocali e crea immagini (con Gemini di Google) con quella, senza altre chiavi.'),
      extra: T('Optional: if you add an OpenAI API key, Briglia uses OpenAI for these instead (GPT Image for pictures). OpenAI bills API use per request.', 'Facoltativo: se aggiungi una chiave API di OpenAI, Briglia userà OpenAI per queste funzioni (GPT Image per le immagini). OpenAI fa pagare l’uso delle API a richiesta.'),
      steps: null, placeholder: 'sk-…' } : { title: T('Voice messages & images', 'Messaggi vocali e immagini'), lead: T('Optional. An OpenAI API key lets Briglia understand your voice messages and create images. Without it, everything else works.', 'Facoltativo. Una chiave API di OpenAI permette a Briglia di capire i tuoi messaggi vocali e di creare immagini. Senza, tutto il resto funziona.'),
      extra: T('This is separate from ChatGPT: OpenAI bills API use per request, so you add a few dollars of credit.', 'È separata da ChatGPT: OpenAI fa pagare l’uso delle API a richiesta, quindi aggiungi qualche dollaro di credito.'),
      steps: [[T('Open ', 'Apri '), link('https://platform.openai.com/api-keys', 'platform.openai.com/api-keys'), T(' and sign in.', ' e accedi.')], [T('Click ', 'Clicca '), h('b', { text: 'Create new secret key' }), T(' and copy it.', ' e copiala.')], [T('Add a little credit under ', 'Aggiungi un po’ di credito in '), h('b', { text: 'Settings → Billing' }), '.'], [T('Paste the key below.', 'Incolla la chiave qui sotto.')]],
      placeholder: 'sk-…' },
    openaiSteps: [[T('Open ', 'Apri '), link('https://platform.openai.com/api-keys', 'platform.openai.com/api-keys'), T(' and sign in.', ' e accedi.')], [T('Click ', 'Clicca '), h('b', { text: 'Create new secret key' }), T(' and copy it.', ' e copiala.')], [T('Add a little credit under ', 'Aggiungi un po’ di credito in '), h('b', { text: 'Settings → Billing' }), '.'], [T('Paste the key below.', 'Incolla la chiave qui sotto.')]],
    email: { title: 'Email', lead: T('Optional. AgentMail gives Briglia its own email address, so it can receive and send email for you, and a calendar.', 'Facoltativo. AgentMail dà a Briglia un suo indirizzo email, così può ricevere e inviare email per te, e un calendario.'),
      steps: [[T('Sign up at ', 'Registrati su '), link('https://agentmail.to', 'agentmail.to'), T(' (there’s a free plan).', ' (c’è un piano gratuito).')], [T('Create an inbox, then an ', 'Crea una casella, poi una '), h('b', { text: 'API key' }), T(', and copy it.', ' e copiala.')], [T('Paste it below.', 'Incollala qui sotto.')]],
      placeholder: T('Paste your AgentMail key', 'Incolla la chiave AgentMail') },
  }; }

  function stepView(id) {
    var st = local[id] = local[id] || {};
    if (id === 'name') return nameView(st);
    if (id === 'telegram') return telegramView(st);
    if (id === 'ai') return aiView(st);
    if (id !== 'openaiSteps' && KEYS()[id]) return keyView(id, st);
    if (id === 'computer') return computerView(st);
    if (id === 'tools') return toolsView(st);
    return [h('p', { text: '?' })];
  }

  // A new installation also chooses its first assistant here. Bree is already picked.
  function firstAssistantPicker(first) {
    var labels = characterLabels();
    var name = h('input', { type: 'text', id: 'first-name', value: first.name, maxlength: '40', autocomplete: 'off' });
    name.addEventListener('input', function () { first.name = name.value; });
    return h('div', {}, [
      characterChips(Object.keys(labels), 'first-', first.character, function (id) { first.character = id; first.name = labels[id][0]; render(); }),
      h('div', { class: 'input-wrap' }, [h('label', { for: 'first-name', text: T('Your assistant’s name', 'Il nome del tuo assistente') }), h('div', { class: 'input-row' }, [name])]),
    ]);
  }

  function nameView(st) {
    var A = S.assistant || { name: 'Bree' };
    // The user's name can already be saved while the assistant is still open: both are then shown together.
    if (A.is_new && !st.first) { st.first = { character: 'bree', name: 'Bree' }; st.value = st.value || S.name || ''; }
    var first = A.is_new ? st.first : null;
    var out = first ? stepHeader('name', null, T('Choose your assistant', 'Scegli il tuo assistente'), T('Pick a character and a name. You can change both later.', 'Scegli un personaggio e un nome. Puoi cambiarli in seguito.'))
      : stepHeader('name', null, T('What should ' + A.name + ' call you?', 'Come deve chiamarti ' + A.name + '?'), T(A.name + ' is the name of your assistant. You can change it later by asking ' + A.name + '.', A.name + ' è il nome del tuo assistente. Puoi cambiarlo in seguito chiedendolo a ' + A.name + '.'));
    out.push(notice('name'));
    if (S.name && !st.editing && !first) {
      out.push(savedBox(S.name));
      out.push(navButtons('name', h('button', { class: 'btn secondary', type: 'button', onclick: function () { st.editing = true; st.value = S.name; render(); } }, [T('Change', 'Cambia')])));
      return out;
    }
    if (first) out.push(firstAssistantPicker(first));
    out.push(field('name', { label: T('Your first name', 'Il tuo nome'), placeholder: T('e.g. Sofia', 'es. Sofia'), auto: false, button: T('Save', 'Salva'), onSubmit: function (v, current) {
      var body = { name: v };
      if (first) { body.character = first.character; body.assistant_name = first.name.trim() || characterLabels()[first.character][0]; }
      return act('name', body, 'name', current).then(function (j) { if (j.ok && !j.stale && guided) next('name'); return j; });
    } }));
    out.push(navButtons('name'));
    return out;
  }

  function keyView(id, st) {
    var all = KEYS();
    var k = all[id];
    if (!k.steps) k.steps = all.openaiSteps;
    var masked = id === 'email' ? (S.email && S.email.on ? S.keys.agentmail : null) : S.keys[id];
    var out = stepHeader(id, null, k.title, k.lead);
    out.push(notice(id));
    if (masked && !st.editing) {
      if (id === 'email') {
        out.push(savedBox(T('Email is on', 'Email attiva'), S.email.inbox ? T('Briglia’s address: ', 'Indirizzo di Briglia: ') + S.email.inbox : ''));
        if (!S.email.tool_installed) out.push(h('div', { class: 'notice warn' }, [T('The email tool isn’t installed yet.', 'Lo strumento email non è ancora installato.')]));
        if (S.busy === 'email_tool') out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('Installing the email tool…', 'Installo lo strumento email…')]));
      } else out.push(savedBox(T('Key saved', 'Chiave salvata'), masked));
      var btns = [h('button', { class: 'btn secondary', type: 'button', onclick: function () { st.editing = true; st.value = ''; local[id].notice = null; render(); } }, [T('Paste a new key', 'Incolla una nuova chiave')])];
      if (id === 'openai' && !(S.ai && S.ai.openai_required)) btns.push(h('button', { class: 'btn danger', type: 'button', onclick: function () { act('key_remove', { kind: 'openai' }, id); } }, [T('Remove', 'Rimuovi')]));
      if (k.keyless) btns.push(h('button', { class: 'btn danger', type: 'button', id: id + '-remove', onclick: function () { act('key_remove', { kind: id }, id); } }, [T('Remove (use the free service)', 'Rimuovi (usa il servizio gratuito)')]));
      if (id === 'email') {
        if (!S.email.tool_installed && S.busy !== 'email_tool') btns.push(h('button', { class: 'btn secondary', type: 'button', onclick: function () { act('email_tool', {}, id); } }, [T('Install the email tool', 'Installa lo strumento email')]));
        btns.push(h('button', { class: 'btn danger', type: 'button', onclick: function () { act('email_off', {}, id); } }, [T('Turn email off', 'Disattiva l’email')]));
      }
      out.push(h('div', { class: 'actions' }, btns));
      out.push(navButtons(id));
      return out;
    }
    if (k.keyless && !masked && !st.editing) {
      var web = S.web || {};
      if (id === 'serper') {
        if (web.free_search) out.push(savedBox(T('Free search is on', 'Ricerca gratuita attiva'), T('Parallel, no account needed', 'Parallel, senza account')));
        else out.push(h('div', { class: 'notice warn' }, [T('Web search is off: free search is switched off and there is no Serper key.', 'La ricerca web è disattivata: la ricerca gratuita è spenta e non c’è una chiave Serper.')]));
        if (!web.free_search_locked) {
          // Free-search switch (KEYLESS_WEB plan A.7): only matters without a Serper key.
          out.push(h('p', { class: 'small' }, [
            web.free_search ? T('Free search: on. ', 'Ricerca gratuita: attiva. ') : T('Free search: off. ', 'Ricerca gratuita: disattivata. '),
            h('button', { class: 'btn ghost small', type: 'button', id: 'freesearch-toggle', disabled: inflight > 0, onclick: function () { act('freesearch', { on: !web.free_search }, id); } },
              [web.free_search ? T('Turn off', 'Disattiva') : T('Turn on', 'Attiva')])]));
        } else {
          out.push(h('p', { class: 'small', text: web.free_search_locked === 'withdrawn'
            ? T('Free search isn’t available in this version of Briglia.', 'La ricerca gratuita non è disponibile in questa versione di Briglia.')
            : T('Free search is forced off by BRIGLIA_KEYLESS_SEARCH=0.', 'La ricerca gratuita è forzata a spenta da BRIGLIA_KEYLESS_SEARCH=0.') }));
        }
      } else {
        out.push(savedBox(T('Free page reading is on', 'Lettura gratuita attiva'), T('Jina, no key needed', 'Jina, senza chiave')));
      }
      if (k.keyHow) out.push(h('p', { class: 'small', text: k.keyHow }));
      out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn secondary', type: 'button', id: id + '-add', onclick: function () { st.editing = true; st.value = ''; render(); } }, [k.addLabel])]));
      out.push(navButtons(id));
      return out;
    }
    // No key yet on a lane that doesn't need the OpenAI key: an OpenRouter key first (it is saved as a second lane, without switching), the OpenAI key on request.
    if (id === 'openai' && !masked && k.orOffer && !st.editing) {
      out.push(h('div', { class: 'actions' }, [
        h('button', { class: 'btn primary', type: 'button', id: 'openai-or-add', disabled: inflight > 0, onclick: function () {
          // As "Add a lane" starts a lane: a fresh form, no editor left from another lane (its key field included).
          edit = { lane: 'openrouter', id: null };
          delete local.srv; delete local['srv-url']; delete local['local-key']; local.ai = {};
          act('lane', { lane: 'openrouter', purpose: 'media' }).then(function (j) { if (j.ok) openStep('ai', false); });
        } }, [T('Add an OpenRouter key (recommended)', 'Aggiungi una chiave OpenRouter (consigliata)')]),
        h('button', { class: 'btn secondary', type: 'button', id: 'openai-add', onclick: function () { st.editing = true; st.value = ''; render(); } }, [T('Use an OpenAI key instead', 'Usa invece una chiave OpenAI')])]));
      if (k.extra) out.push(h('p', { class: 'small', text: k.extra }));
      out.push(navButtons(id));
      return out;
    }
    // Only where the OpenAI key is optional: on OpenCode Go and servers it reads web pages, so the form stays.
    if (id === 'openai' && !masked && viaOR() && !(S.ai && S.ai.openai_required) && !st.editing) {
      out.push(savedBox(T('Working through OpenRouter', 'Funziona tramite OpenRouter'), T('no OpenAI key needed', 'nessuna chiave OpenAI necessaria')));
      if (k.extra) out.push(h('p', { class: 'small', text: k.extra }));
      out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn secondary', type: 'button', id: 'openai-add', onclick: function () { st.editing = true; st.value = ''; render(); } }, [T('Add an OpenAI key (optional)', 'Aggiungi una chiave OpenAI (facoltativa)')])]));
      out.push(navButtons(id));
      return out;
    }
    out.push(h('ol', { class: 'howto' }, k.steps.map(function (parts) { return h('li', {}, parts); })));
    if (k.extra) out.push(h('p', { class: 'small', text: k.extra }));
    if (id === 'email' && S.keys.agentmail && !S.email.on) out.push(h('p', { class: 'small', text: T('Your saved key ' + S.keys.agentmail + ' is kept — paste it again to turn email back on.', 'La chiave salvata ' + S.keys.agentmail + ' resta: incollala di nuovo per riattivare l’email.') }));
    out.push(field(id, { secret: true, placeholder: k.placeholder, label: T('Your key', 'La tua chiave'), checkingText: T('Checking your key…', 'Controllo la chiave…'), onSubmit: function (v, current) {
      return act('key', { kind: id === 'email' ? 'agentmail' : id, key: v }, id, current);
    } }));
    if (st.editing && !st.checking && (masked || k.keyless || (id === 'openai' && !(S.ai && S.ai.openai_required) && (viaOR() || k.orOffer)))) out.push(h('button', { class: 'btn ghost', type: 'button', onclick: function () { cancelEdit(st); } }, [T('Cancel', 'Annulla')]));
    out.push(navButtons(id));
    return out;
  }

  // ---------- AI provider ----------
  function LANE_THINK() { return {
    chatgpt: ['your ChatGPT subscription', 'il tuo abbonamento ChatGPT'],
    opencode: ['OpenCode Go', 'OpenCode Go'],
    openrouter: ['OpenRouter', 'OpenRouter'],
    local: ['your own server', 'il tuo server'],
  }; }
  function LANES() { return [
    { id: 'openrouter', name: 'OpenRouter', badge: T('Recommended', 'Consigliato'),
      text: T('Pay as you go, with one key for everything. ', 'Paghi a consumo, con una sola chiave per tutto. ') + orIntroduction() },
    { id: 'chatgpt', name: 'ChatGPT',
      text: T('Use your ChatGPT Plus or Pro subscription. Nothing extra to pay per message — just sign in.', 'Usa il tuo abbonamento ChatGPT Plus o Pro. Nessun costo extra a messaggio: basta accedere.') },
    { id: 'opencode', name: 'OpenCode Go', text: T('A low-cost monthly plan with many AI models: GLM, Kimi, Qwen, MiMo and more.', 'Un abbonamento mensile economico con tanti modelli AI: GLM, Kimi, Qwen, MiMo e altri.') },
    { id: 'local', name: T('Server (local or online)', 'Server (locale o online)'), text: T('A model on your own computer or network (LM Studio, Ollama, vLLM), or any other OpenAI-compatible provider with its API key. Give each one a name; add as many as you like. For advanced users.', 'Un modello sul tuo computer o nella tua rete (LM Studio, Ollama, vLLM), oppure un altro fornitore compatibile con OpenAI con la sua chiave API. Dai un nome a ciascuno e aggiungine quanti vuoi. Per utenti esperti.') },
  ]; }
  // The OpenRouter setup default, as the server names it.
  function orDefaultLabel() { return (S && S.ai && S.ai.openrouter_default_label) || 'DeepSeek V4.1 Flash 1214'; }
  function orDefaultHost() { return (S && S.ai && S.ai.openrouter_default_host) || 'Fireworks'; }
  function orIntroduction() {
    var stored = S && S.ai && S.ai.openrouter_stored_label;
    if (stored) return T('Briglia will keep using ', 'Briglia continuerà a usare ') + stored + '.';
    return T('Briglia starts with ' + orDefaultLabel() + ', suggested host ' + orDefaultHost() + ' (if available).',
             'Briglia parte con ' + orDefaultLabel() + ', host suggerito ' + orDefaultHost() + ' (se disponibile).');
  }
  function laneName(id) { return (LANES().filter(function (l) { return l.id === id; })[0] || { name: id }).name; }
  function needList(ln) {
    var first = {
      chatgpt: T('a ChatGPT account with Plus or Pro', 'un account ChatGPT Plus o Pro'),
      opencode: T('an OpenCode Go subscription (opencode.ai)', 'un abbonamento OpenCode Go (opencode.ai)'),
      openrouter: T('an OpenRouter account with some credit (openrouter.ai)', 'un account OpenRouter con un po’ di credito (openrouter.ai)'),
      local: T('a model server running (LM Studio, Ollama, vLLM…) with a model loaded, or another provider’s address and API key', 'un server di modelli acceso (LM Studio, Ollama, vLLM…) con un modello caricato, oppure indirizzo e chiave API di un altro fornitore'),
    }[ln];
    var out = [first];
    if (ln === 'opencode' || ln === 'local') out.push(T('an OpenAI API key with a little credit — Briglia reads web pages with it', 'una chiave API di OpenAI con un po’ di credito: Briglia la usa per leggere le pagine web'));
    out.push(T('Telegram on your phone', 'Telegram sul telefono'));
    out.push(T('optional: free keys from serper.dev and jina.ai for more private search and more reliable page reading — without them Briglia uses free services', 'facoltativo: chiavi gratuite di serper.dev e jina.ai per una ricerca più privata e una lettura più affidabile; senza, Briglia usa servizi gratuiti'));
    return out;
  }
  function laneCard(l, opts) {
    var badge = null;
    var p = (opts.status && S.ai.providers[l.id]) || {};
    if (opts.status) {
      if (p.active) badge = h('span', { class: 'badge ok', text: T('In use', 'In uso') });
      else if (p.configured) badge = h('span', { class: 'badge opt', text: T('Set up', 'Configurato') });
    } else if (l.badge) badge = h('span', { class: 'badge ok', text: l.badge });
    return h('button', { class: 'lanecard' + (opts.selected ? ' sel' : ''), type: 'button', 'data-lane': l.id, disabled: inflight > 0, onclick: opts.onclick },
      [h('div', { class: 'top' }, [h('span', { class: 'n', text: l.name }), badge]), h('div', { class: 's', text: l.text }),
       opts.status && p.configured && p.model_label ? h('div', { class: 'm', text: p.model_label }) : null]);
  }
  function lanePickView() {
    if (!laneTouched) laneChoice = (S.ai && (S.ai.planned || S.ai.recommended_lane)) || 'openrouter';
    return [
      h('div', { class: 'eyebrow', text: T('Welcome', 'Benvenuto') }),
      h('h1', { text: T('How should Briglia think?', 'Come deve ragionare Briglia?') }),
      h('p', { class: 'lead', text: T('Briglia needs an AI to think with. We recommend OpenRouter: one key covers thinking, web pages, voice and images. You can change this any time.', 'Briglia ha bisogno di un’AI con cui ragionare. Consigliamo OpenRouter: una sola chiave copre ragionamento, pagine web, vocali e immagini. Puoi cambiarlo quando vuoi.') }),
      h('div', { class: 'lanes' }, LANES().map(function (l) {
        return laneCard(l, { selected: laneChoice === l.id, onclick: function () { laneChoice = l.id; laneTouched = true; render(); } });
      })),
      (laneChoice === 'opencode' || laneChoice === 'local') ? h('p', { class: 'small', text: T('With this choice you’ll also need an OpenAI API key: Briglia reads web pages with OpenAI.', 'Con questa scelta serve anche una chiave API di OpenAI: Briglia legge le pagine web con OpenAI.') })
        : laneChoice === 'openrouter' ? h('p', { class: 'small', text: T('Your OpenRouter key also covers reading web pages, voice messages and images: no OpenAI key needed.', 'La chiave OpenRouter copre anche la lettura delle pagine web, i messaggi vocali e le immagini: non serve una chiave OpenAI.') })
        : laneChoice === 'chatgpt' ? h('p', { class: 'small', text: T('Voice messages and images are optional: an OpenRouter or OpenAI key covers them.', 'Messaggi vocali e immagini sono facoltativi: li copre una chiave OpenRouter o OpenAI.') }) : null,
      h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', id: 'lane-continue', disabled: inflight > 0, onclick: function () {
        act('lane', { lane: laneChoice }).then(function (j) { if (j.ok) { lanePicked = true; render(); } });
      } }, [T('Continue', 'Continua')])]),
    ];
  }
  // ---------- Your AI lanes (the home page) ----------
  // Every lane that's set up, one card each: what it thinks with, and
  // Use / Edit / Remove. The one in use can't be removed.
  function laneList() {
    var a = S.ai || {}, prov = a.providers || {}, out = [];
    var c = S.chatgpt || {};
    if (c.state === 'signed_in' || c.state === 'login_required') {
      var cp = prov.chatgpt || {};
      out.push({ kind: 'chatgpt', key: 'chatgpt', name: 'ChatGPT', active: !!cp.active, model: c.model_label || '', effort: cp.active ? cp.effort : c.effort,
        note: c.state === 'login_required' ? T('Sign-in expired: sign in again.', 'Accesso scaduto: accedi di nuovo.') : null });
    }
    ['opencode', 'openrouter'].forEach(function (id) {
      var p = prov[id] || {};
      if (p.configured) out.push({ kind: id, key: id, name: laneName(id), active: !!p.active, model: p.model_label || p.model, effort: p.effort });
    });
    if (prov.openai) out.push({ kind: 'openai', key: 'openai', name: T('OpenAI API', 'API di OpenAI'), active: !!prov.openai.active, model: prov.openai.model, effort: prov.openai.effort });
    (a.servers || []).forEach(function (sv) {
      out.push({ kind: 'server', key: 'srv:' + sv.id, id: sv.id, name: sv.name, active: !!sv.active, model: sv.model, effort: sv.keyed ? sv.effort : '', sub: sv.endpoint + (sv.key ? ' · ' + T('key ', 'chiave ') + sv.key : '') });
    });
    return out;
  }
  function effortText(e) { var l = EFFORT_LABELS()[e]; return e ? (l ? l + ' (' + e + ')' : e) : ''; }
  function laneHomeCard(l) {
    var kind = l.kind === 'server' ? 'server' : l.kind;
    var confirming = confirmRemove === l.key;
    var editIt = function () {
      if (l.kind === 'openai') { local.dashboard = local.dashboard || {}; local.dashboard.notice = { kind: 'info', text: hostedApp()
        ? T('The OpenAI API was set up outside this page and can’t be changed here. To use something else, add another AI provider and switch to it.', 'L’API di OpenAI è stata configurata fuori da questa pagina e non si può modificare da qui. Per usare altro, aggiungi un altro fornitore AI e passa a quello.')
        : T('The OpenAI API was set up with briglia setup in the terminal: change it there.', 'L’API di OpenAI è stata configurata con briglia setup nel terminale: modificala da lì.') }; render(); return; }
      edit = { lane: l.kind === 'server' ? 'local' : l.kind, id: l.id || null };
      delete local.srv; delete local['srv-url']; delete local['local-key'];
      openStep('ai', false);
    };
    var actions;
    if (confirming) {
      actions = [h('span', { class: 'ask', text: T('Remove ' + l.name + '?', 'Rimuovere ' + l.name + '?') }),
        h('button', { class: 'btn danger small', type: 'button', 'data-confirm-remove': l.key, disabled: inflight > 0, onclick: function () {
          confirmRemove = null; act('lane_remove', { lane: kind, id: l.id || '' }, 'dashboard');
        } }, [T('Yes, remove', 'Sì, rimuovi')]),
        h('button', { class: 'btn ghost small', type: 'button', onclick: function () { confirmRemove = null; render(); } }, [T('Cancel', 'Annulla')])];
    } else {
      actions = [
        h('button', { class: 'btn secondary small', type: 'button', 'data-edit': l.key, onclick: editIt }, [T('Edit', 'Modifica')]),
        l.active ? null : h('button', { class: 'btn ghost small danger-text', type: 'button', 'data-remove': l.key, onclick: function () { confirmRemove = l.key; render(); } }, [T('Remove', 'Rimuovi')]),
      ];
    }
    var line = [l.model, effortText(l.effort)].filter(function (x) { return !!x; }).join(' · ');
    return h('div', { class: 'lanerow' + (l.active ? ' active' : ''), 'data-lane-card': l.key }, [
      h('div', { class: 'top' }, [h('span', { class: 'n', text: l.name }), l.active ? h('span', { class: 'badge ok', text: T('In use', 'In uso') }) : null]),
      line ? h('div', { class: 'm', text: line }) : null,
      l.sub ? h('div', { class: 'sub', text: l.sub }) : null,
      l.note ? h('div', { class: 'warnline', text: l.note }) : null,
      h('div', { class: 'lactions' }, actions),
    ]);
  }
  // "Briglia is using: [lane ▾]" — the primary control once setup is done.
  // Lanes that need the OpenAI key are disabled while none is saved.
  function needsKey(l) { return (l.kind === 'opencode' || l.kind === 'server') && !(S.ai && S.ai.openai_key); }
  function usingBar() {
    var list = laneList();
    if (!list.length) return null;
    var cur = list.filter(function (l) { return l.active; })[0];
    var blocked = list.filter(function (l) { return !l.active && needsKey(l); });
    var btn = h('button', { class: 'usingbtn' + (selOpen ? ' open' : ''), type: 'button', id: 'lane-select', 'aria-haspopup': 'listbox', 'aria-expanded': selOpen ? 'true' : 'false', disabled: inflight > 0,
      onclick: function (e) { e.stopPropagation(); selOpen = !selOpen; render(); } }, [
      h('span', { class: 'ulabel', text: T('Briglia is using', 'Briglia sta usando') }),
      h('span', { class: 'uvalue' }, [h('span', { class: 'uname', text: cur ? cur.name : T('Choose a provider', 'Scegli un fornitore') }),
        cur && cur.model ? h('span', { class: 'umodel', text: cur.model }) : null]),
      h('span', { class: 'caret', text: '▾' })]);
    var panel = null;
    if (selOpen) {
      panel = h('div', { class: 'usinglist', role: 'listbox', id: 'lane-options' }, list.map(function (l) {
        var off = !l.active && (needsKey(l) || !!l.note);
        var sub = off && needsKey(l) ? T('Needs an OpenAI API key', 'Serve una chiave API di OpenAI') : (l.note || [l.model, effortText(l.effort)].filter(function (x) { return !!x; }).join(' · '));
        return h('button', { class: 'usingopt' + (l.active ? ' on' : ''), type: 'button', role: 'option', 'aria-selected': l.active ? 'true' : 'false', 'data-select': l.key, disabled: off || inflight > 0,
          onclick: function (e) { e.stopPropagation(); selOpen = false; if (l.active) { render(); return; }
            act('lane_select', { lane: l.kind === 'server' ? 'server' : l.kind, id: l.id || '' }, 'dashboard'); } },
          [h('span', { class: 'tick', text: l.active ? '✓' : '' }), h('span', { class: 'otext' }, [h('span', { class: 'oname', text: l.name }), sub ? h('span', { class: 'osub', text: sub }) : null])]);
      }));
    }
    var hint = blocked.length ? h('p', { class: 'small usinghint' }, [T('Providers marked “Needs an OpenAI API key” can be chosen once the key is saved. ', 'I fornitori con “Serve una chiave API di OpenAI” si possono scegliere dopo aver salvato la chiave. '),
      h('button', { class: 'btn ghost small', type: 'button', id: 'using-add-key', onclick: function () { selOpen = false; openStep('openai', false); } }, [T('Add the OpenAI key', 'Aggiungi la chiave OpenAI')])]) : null;
    return h('div', { class: 'usingbar', id: 'usingbar' }, [btn, panel, hint]);
  }
  function lanesSection() {
    var list = laneList();
    var a = S.ai || {};
    var full = (a.servers || []).length >= (a.max_servers || 20);
    return h('div', { class: 'lanehome' }, [
      h('h2', { class: 'section', text: T('Your AI providers', 'I tuoi fornitori AI') }),
      h('p', { class: 'small', text: list.length > 1 ? T('Briglia thinks with the one marked In use. Switch with “Briglia is using” at the top; the others stay saved.', 'Briglia ragiona con quello segnato In uso. Cambia con “Briglia sta usando” in alto; gli altri restano salvati.')
        : T('Add more to switch between them any time.', 'Aggiungine altri per passare dall’uno all’altro quando vuoi.') }),
      a.servers_damaged ? h('div', { class: 'notice bad' }, [hostedApp()
        ? T('The saved server list can’t be read (provider_servers in secrets.json is damaged). Fix it or remove it, then add your servers again.', 'L’elenco dei server salvati non si legge (provider_servers in secrets.json è danneggiato). Correggilo o rimuovilo, poi aggiungi di nuovo i tuoi server.')
        : T('The saved server list can’t be read (provider_servers in secrets.json is damaged). Run briglia doctor.', 'L’elenco dei server salvati non si legge (provider_servers in secrets.json è danneggiato). Esegui briglia doctor.')]) : null,
      a.other ? h('div', { class: 'notice info' }, [hostedApp()
        ? T('Right now Briglia uses ' + a.other + ' (set up outside this page).', 'Adesso Briglia usa ' + a.other + ' (configurato fuori da questa pagina).')
        : T('Right now Briglia uses ' + a.other + ' (set up with briglia setup).', 'Adesso Briglia usa ' + a.other + ' (configurato con briglia setup).')]) : null,
      list.length ? h('div', { class: 'lanegrid' }, list.map(laneHomeCard)) : h('p', { class: 'lead', text: T('No AI set up yet.', 'Nessuna AI configurata.') }),
      h('button', { class: 'addlane', type: 'button', id: 'add-lane', disabled: inflight > 0, onclick: function () { cancelTimers(); confirmRemove = null; view = { kind: 'addlane' }; render(); window.scrollTo(0, 0); } },
        ['+ ' + T('Add a provider', 'Aggiungi un fornitore')]),
    ]);
  }
  // "+ Add a lane": the four kinds. ChatGPT, OpenCode Go and OpenRouter are
  // one each (already added = edit it from its card); servers are a list.
  function addLaneView() {
    var a = S.ai || {}, prov = a.providers || {};
    var c = S.chatgpt || {};
    var added = { chatgpt: c.state === 'signed_in', opencode: !!(prov.opencode || {}).configured, openrouter: !!(prov.openrouter || {}).configured };
    var servers = (a.servers || []).length, full = servers >= (a.max_servers || 20);
    return [
      h('div', { class: 'eyebrow', text: T('AI providers', 'Fornitori AI') }),
      h('h1', { text: T('Add a provider', 'Aggiungi un fornitore') }),
      h('p', { class: 'lead', text: T('Pick what Briglia should think with. Everything you add stays saved, so you can switch any time.', 'Scegli con cosa deve ragionare Briglia. Tutto quello che aggiungi resta salvato, così puoi cambiare quando vuoi.') }),
      notice('addlane'),
      h('div', { class: 'lanes' }, LANES().map(function (l) {
        var isServer = l.id === 'local';
        var done = !isServer && added[l.id];
        var badge = done ? h('span', { class: 'badge opt', text: T('Added', 'Aggiunto') })
          : isServer && servers ? h('span', { class: 'badge opt', text: T(servers + ' saved', servers + ' salvati') })
          : (l.badge ? h('span', { class: 'badge ok', text: l.badge }) : null);
        return h('button', { class: 'lanecard', type: 'button', 'data-lane': l.id, disabled: inflight > 0 || done || (isServer && full), onclick: function () {
          edit = { lane: l.id, id: null };
          delete local.srv; delete local['srv-url']; delete local['local-key']; local.ai = {};
          act('lane', { lane: l.id }).then(function (j) { if (j.ok) openStep('ai', false); });
        } }, [h('div', { class: 'top' }, [h('span', { class: 'n', text: l.name }), badge]), h('div', { class: 's', text: done ? T('Already added: edit it from its card.', 'Già aggiunto: modificalo dalla sua scheda.') : l.text })]);
      })),
      h('p', { class: 'small', text: T('OpenCode Go and servers also need an OpenAI API key, for reading web pages. ChatGPT and OpenRouter don’t.', 'OpenCode Go e i server richiedono anche una chiave API di OpenAI, per leggere le pagine web. ChatGPT e OpenRouter no.') }),
      h('div', { class: 'actions' }, [h('span', { class: 'spacer' }), h('button', { class: 'btn ghost', type: 'button', onclick: backToDashboard }, [T('← Your AI providers', '← I tuoi fornitori AI')])]),
    ];
  }
  // In the guided first run, "Choose a different AI" goes back to the picker.
  function switchRow() {
    if (!guided) return null;
    return h('div', { class: 'links switch' }, [h('button', { class: 'btn ghost small', type: 'button', id: 'switch-provider', onclick: function () { cancelTimers(); lanePicked = false; edit = null; act('lane', { lane: '' }).then(function () { view = { kind: 'welcome' }; render(); }); } },
      [T('Choose a different AI', 'Scegli un’altra AI')])]);
  }
  function EFFORT_LABELS() { return { low: T('Light', 'Leggero'), medium: T('Balanced', 'Bilanciato'), high: T('Deep', 'Approfondito'), xhigh: T('Deepest', 'Massimo'), max: T('Maximum', 'Al massimo') }; }
  function effortRow(id) {
    var p = typeof id === 'string' ? (S.ai.providers[id] || {}) : (id || {});
    var list = (p.efforts || []).slice();
    if (!list.length) return null;
    // A level set elsewhere (/effort on Telegram) stays visible as selected.
    if (p.effort && list.indexOf(p.effort) < 0) list.push(p.effort);
    var labels = EFFORT_LABELS();
    return h('div', { class: 'effort' }, [
      h('div', { class: 'label', text: T('Thinking', 'Ragionamento') }),
      h('div', { class: 'seg', role: 'group' }, list.map(function (e) {
        return h('button', { type: 'button', class: e === p.effort ? 'on' : '', disabled: inflight > 0, 'data-effort': e,
          onclick: function () { if (e !== p.effort && (p.efforts || []).indexOf(e) >= 0) act('effort', { effort: e }, 'ai'); } },
          // The friendly name, with the provider's own level name in small text under it.
          labels[e] ? [h('span', { class: 'ename', text: labels[e] }), h('span', { class: 'etech', text: e })] : [e]);
      })),
      h('div', { class: 'small', text: T('Deep (high) is the default. Deeper thinking gives better answers to hard questions, but replies take longer.', 'Approfondito (high) è il valore predefinito. Un ragionamento più profondo dà risposte migliori alle domande difficili, ma ci mette di più.') }),
    ]);
  }
  // Setting up a lane while another provider runs: say what runs now.
  function keepCurrent() {
    if (!S.ai.planned || !(S.ai.active || S.ai.other)) return null;
    var now = S.ai.active === 'local' ? ((S.ai.servers || []).filter(function (x) { return x.active; })[0] || {}).name : (S.ai.active ? laneName(S.ai.active) : S.ai.other);
    return h('div', { class: 'notice info' }, [h('span', {}, [T('Briglia keeps using ' + now + '. Once this is saved, choose it in “Briglia is using” to switch.', 'Briglia continua a usare ' + now + '. Quando questo è salvato, sceglilo in “Briglia sta usando” per passare.')])]);
  }
  function useButton(id, name) {
    var p = S.ai.providers[id] || {};
    if (!p.configured || p.active) return null;
    return h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', disabled: inflight > 0, onclick: function () { act('provider_use', { profile: id }, 'ai'); } }, [T('Use ' + name + ' for Briglia', 'Usa ' + name + ' per Briglia')])]);
  }
  function aiView(st) {
    var ln = edit ? edit.lane : (S.ai ? S.ai.lane : 'chatgpt');
    if (ln === 'opencode') return opencodeView(st);
    if (ln === 'openrouter') return openrouterView(st);
    if (ln === 'local') return serverView(edit ? edit.id : (S.ai.active === 'local' ? S.ai.active_server : null));
    return chatgptView(st);
  }
  function afterSave(j) { if (j && j.ok && !j.stale && !j.unavailable_model && guided && S.ai && S.ai.ready) next('ai'); return j; }
  // The OpenAI key a lane needs (OpenCode Go, servers): asked right here
  // when none is saved, with the same automatic check as Other settings.
  function openAIInline(kind) {
    if (kind !== 'opencode' && kind !== 'local') return null;
    if (S.ai && S.ai.openai_key) return h('p', { class: 'small keyline', id: 'openai-inline-saved', text: T('Uses your saved OpenAI key', 'Usa la tua chiave OpenAI salvata') + (S.keys.openai ? ' (' + S.keys.openai + ')' : '') + '.' });
    return h('div', { class: 'inlinekey', id: 'openai-inline' }, [
      h('div', { class: 'ititle', text: T('OpenAI key (needed for this provider)', 'Chiave OpenAI (serve per questo fornitore)') }),
      h('p', { class: 'small' }, [T('With this provider Briglia reads web pages with OpenAI, so it can’t be used without the key. Get one at ', 'Con questo fornitore Briglia legge le pagine web con OpenAI, quindi senza la chiave non si può usare. La trovi su '),
        link('https://platform.openai.com/api-keys', 'platform.openai.com/api-keys'), T(' (add a few dollars of credit).', ' (aggiungi qualche dollaro di credito).')]),
      field('ai-openai', { secret: true, placeholder: 'sk-…', label: null, checkingText: T('Checking your key…', 'Controllo la chiave…'), onSubmit: function (v, current) {
        return act('key', { kind: 'openai', key: v }, 'ai', current).then(afterSave);
      } }),
    ]);
  }
  function newKeyButton(st) {
    return h('div', { class: 'actions' }, [h('button', { class: 'btn secondary', type: 'button', onclick: function () { st.editing = true; st.value = ''; st.notice = null; render(); } }, [T('Paste a new key', 'Incolla una nuova chiave')])]);
  }

  function opencodeView(st) {
    var p = S.ai.providers.opencode || {};
    var out = stepHeader('ai', null, p.configured ? 'OpenCode Go' : T('Connect OpenCode Go', 'Collega OpenCode Go'), T('OpenCode Go is a low-cost monthly subscription with many AI models. One key covers all of them.', 'OpenCode Go è un abbonamento mensile economico con tanti modelli AI. Una sola chiave li copre tutti.'));
    out.push(keepCurrent());
    out.push(notice('ai'));
    if (p.configured && !st.editing) {
      out.push(savedBox(p.active ? T('Connected', 'Collegato') : T('Saved, not in use', 'Salvato, non in uso'), p.key ? T('Key ', 'Chiave ') + p.key : ''));
      out.push(useButton('opencode', 'OpenCode Go'));
      out.push(h('p', { class: 'small', text: T('Model — all included in your plan.', 'Modello: tutti inclusi nel tuo abbonamento.') }));
      out.push(h('div', { class: 'choices' }, (S.ai.opencode_models || []).map(function (m) {
        return h('button', { class: 'choice' + (m.id === p.model ? ' sel' : ''), type: 'button', disabled: inflight > 0, 'data-model': m.id,
          onclick: function () { if (m.id !== p.model) act('provider_model', { profile: 'opencode', model: m.id }, 'ai'); } },
          [h('div', { class: 'n', text: m.label }), h('div', { class: 's', text: m.id === p.model ? T('In use', 'In uso') : (m.recommended ? T('Recommended', 'Consigliato') : '') })]);
      })));
      if (p.active) out.push(effortRow('opencode'));
      out.push(openAIInline('opencode'));
      out.push(newKeyButton(st));
      out.push(switchRow());
      out.push(navButtons('ai'));
      return out;
    }
    out.push(h('ol', { class: 'howto' }, [
      h('li', {}, [T('Open ', 'Apri '), link('https://opencode.ai', 'opencode.ai'), T(' and sign in.', ' e accedi.')]),
      h('li', {}, [T('Subscribe to ', 'Abbonati a '), h('b', { text: 'OpenCode Go' }), '.']),
      h('li', {}, [T('Create an ', 'Crea una '), h('b', { text: 'API key' }), T(' in your workspace and copy it.', ' nel tuo workspace e copiala.')]),
      h('li', {}, [T('Paste it below. It’s checked automatically.', 'Incollala qui sotto. Viene controllata in automatico.')]),
    ]));
    out.push(field('ai', { secret: true, label: T('Your OpenCode key', 'La tua chiave OpenCode'), placeholder: 'sk-…', checkingText: T('Checking your key…', 'Controllo la chiave…'), onSubmit: function (v, current) {
      return act('provider_key', { profile: 'opencode', key: v }, 'ai', current).then(afterSave);
    } }));
    if (st.editing && !st.checking && p.configured) out.push(h('button', { class: 'btn ghost', type: 'button', onclick: function () { cancelEdit(st); } }, [T('Cancel', 'Annulla')]));
    out.push(openAIInline('opencode'));
    out.push(switchRow());
    out.push(navButtons('ai'));
    return out;
  }

  // Host wording shared by the picker and the per-model toggle (EN/IT).
  function orHostText(x) {
    var hosts = (x.hosts || []).join(', ');
    switch (x.host_state) {
      case 'auto_will_pin': return T('Host: ' + hosts + ', pinned automatically when picked', 'Host: ' + hosts + ', fissato in automatico quando lo scegli');
      case 'auto_pinned': return T('Host: ' + hosts + ' (pinned automatically)', 'Host: ' + hosts + ' (fissato in automatico)');
      case 'auto_unavailable': return T('Host: chosen by OpenRouter (no host chosen; Briglia suggests ' + hosts + ')', 'Host: lo sceglie OpenRouter (nessun host scelto; Briglia suggerisce ' + hosts + ')');
      case 'upgrade_pending': return T('Host: ' + hosts + ' will be applied when OpenRouter confirms it', 'Host: ' + hosts + ' verrà applicato quando OpenRouter lo conferma');
      case 'user_host': return T('Host: ' + hosts + ' (your choice)', 'Host: ' + hosts + ' (scelto da te)');
      case 'user_automatic': return T('Host: chosen by OpenRouter (your choice)', 'Host: lo sceglie OpenRouter (scelto da te)');
      case 'released': return T('Host: chosen by OpenRouter (' + hosts + ' stopped serving this model)', 'Host: lo sceglie OpenRouter (' + hosts + ' non offre più questo modello)');
      case 'corrupt': case 'unsupported': return T('Saved OpenRouter hosts are unreadable, so routing is automatic until you choose a host again.', 'Gli host salvati di OpenRouter non sono leggibili, quindi l’instradamento è automatico finché non scegli di nuovo un host.');
      case 'pending_legacy': return T('Old host pin ' + hosts + ' still in use: choose a host below before switching model.', 'Vecchio host fissato ' + hosts + ' ancora in uso: scegli un host qui sotto prima di cambiare modello.');
      default: return T('Host: chosen by OpenRouter (nothing pinned automatically)', 'Host: lo sceglie OpenRouter (nessun host fissato in automatico)');
    }
  }
  // D5: per-model host toggle for the model in use.
  function orHostToggle() {
    var c = S.ai.openrouter_current_host || {};
    if (!c.model) return null;
    var st = c.host_state, preset = c.preset_host;
    var briglia = st === 'auto_pinned';
    var auto = st === 'user_automatic' || st === 'released' || (!preset && st === 'none');
    var opts = [];
    if (preset) opts.push(h('button', { class: 'btn ' + (briglia ? 'primary' : 'secondary') + ' small', type: 'button', id: 'or-host-briglia', disabled: inflight > 0,
      onclick: function () { act('provider_host', { model: c.model, choice: 'default' }, 'ai'); } }, [T('Briglia’s host (' + preset + ')', 'Host di Briglia (' + preset + ')')]));
    if (preset || st === 'user_host' || st === 'pending_legacy' || st === 'corrupt' || st === 'unsupported') opts.push(h('button', { class: 'btn ' + (auto ? 'primary' : 'secondary') + ' small', type: 'button', id: 'or-host-auto', disabled: inflight > 0,
      onclick: function () { act('provider_host', { model: c.model, choice: 'automatic' }, 'ai'); } }, [T('Let OpenRouter choose', 'Lascia scegliere a OpenRouter')]));
    opts.push(h('button', { class: 'btn secondary small', type: 'button', id: 'or-host-list', disabled: inflight > 0,
      onclick: function () { act('provider_hosts', { model: c.model }, 'ai'); } }, [T('Choose another company…', 'Scegli un’altra azienda…')]));
    var lines = [h('p', { class: 'small', id: 'or-host' }, [orHostText(c)])];
    if (st === 'user_host') lines.push(h('p', { class: 'small', text: T('Your host: ' + (c.hosts || []).join(', '), 'Il tuo host: ' + (c.hosts || []).join(', ')) }));
    if (opts.length) lines.push(h('div', { class: 'actions' }, opts));
    var list = orCompanies(c);
    if (list) lines.push(list);
    return h('div', { id: 'or-host-toggle' }, lines);
  }

  // Host picker (§10.3): the companies serving the model in use, the same
  // rows the phone shows. A pick is checked again against a fresh list.
  function orMoney(micro) {
    var v = micro / 1e6;
    var text = v === 0 ? '0' : v >= 0.01 ? v.toFixed(2) : String(+v.toPrecision(2));
    return '$' + (lang() === 'it' ? text.replace('.', ',') : text);
  }
  function orCompanyLine(r) {
    var parts = [];
    if (r.in_micro !== undefined && r.out_micro !== undefined) parts.push(T(orMoney(r.in_micro) + ' in · ' + orMoney(r.out_micro) + ' out per 1M tokens', orMoney(r.in_micro) + ' in entrata · ' + orMoney(r.out_micro) + ' in uscita per 1M di token'));
    if (r.cache_micro !== undefined) parts.push('cache ' + orMoney(r.cache_micro));
    if (r.uptime_bp !== undefined) { var up = (r.uptime_bp / 100).toFixed(1); parts.push(T(up + '% up', 'attivo ' + up.replace('.', ',') + '%')); }
    if (r.speed_tps !== undefined) parts.push(T('about ' + r.speed_tps + ' tokens/s', 'circa ' + r.speed_tps + ' token/s'));
    if (r.degraded) parts.push(T('slower than usual', 'più lento del solito'));
    return parts.join(' · ');
  }
  function orCompanies(c) {
    var x = S.ai.openrouter_companies;
    if (!x || x.model !== c.model) return null;
    if (x.state === 'checking') return h('p', { class: 'small', id: 'or-companies', text: T('Asking OpenRouter…', 'Chiedo a OpenRouter…') });
    if (x.state !== 'ok') return h('p', { class: 'small', id: 'or-companies', text: T('Couldn’t get the list from OpenRouter.', 'Non è stato possibile avere l’elenco da OpenRouter.') });
    var rows = (x.rows || []).filter(function (r) { return !r.preset; });
    if (!rows.length) return h('p', { class: 'small', id: 'or-companies', text: T('OpenRouter lists no other companies for this model.', 'OpenRouter non elenca altre aziende per questo modello.') });
    var pinned = x.pinned || [];
    var items = rows.map(function (r) {
      var current = c.host_state === 'user_host' && pinned.length === 1 && pinned[0] === r.slug;
      return h('div', { class: 'company' }, [
        h('button', { class: 'btn ' + (current ? 'primary' : 'secondary') + ' small', type: 'button', id: 'or-company-' + r.slug, disabled: inflight > 0 || current,
          onclick: function () { act('provider_host', { model: c.model, choice: 'pin', host: r.slug }, 'ai'); } }, [r.name]),
        h('span', { class: 'small', text: ' ' + orCompanyLine(r) })]);
    });
    var head = h('p', { class: 'small', text: T('Companies that run ' + c.label + '. Prices are OpenRouter’s, per million tokens. Each model remembers its own choice. If the chosen company stops working, replies fail until you choose again.',
      'Aziende che fanno girare ' + c.label + '. I prezzi sono quelli di OpenRouter, per milione di token. Ogni modello ricorda la propria scelta. Se l’azienda scelta smette di funzionare, le risposte non arrivano finché non scegli di nuovo.') });
    return h('div', { id: 'or-companies' }, [head].concat(items));
  }

  function openrouterView(st) {
    var p = S.ai.providers.openrouter || {};
    var out = stepHeader('ai', null, p.configured ? 'OpenRouter' : T('Connect OpenRouter', 'Collega OpenRouter'), T('OpenRouter gives Briglia access to hundreds of models. You pay only for what you use.', 'OpenRouter dà a Briglia accesso a centinaia di modelli. Paghi solo quello che usi.'));
    out.push(keepCurrent());
    out.push(notice('ai'));
    if (p.configured && !st.editing) {
      out.push(savedBox(p.active ? T('Connected', 'Collegato') : T('Saved, not in use', 'Salvato, non in uso'), p.key ? T('Key ', 'Chiave ') + p.key : ''));
      out.push(useButton('openrouter', 'OpenRouter'));
      var ms = local['or-model'] = local['or-model'] || {};
      var presets = S.ai.openrouter_presets || [];
      var known = S.ai.openrouter_known || [];
      function listedId(v) {
        var id = String(v || '').trim();
        return known.find(function (pr) { return pr.id === id; });
      }
      var isPreset = !!listedId(p.model);
      function modelFields(id) {
        var listed = listedId(id);
        return { profile: 'openrouter', model: listed ? listed.id : id, text_only: listed ? !listed.vision : !!ms.textOnly };
      }
      if (ms.other === undefined) ms.other = !isPreset;
      if (ms.value === undefined || ms.value === null) ms.value = isPreset ? '' : (p.model || '');
      out.push(h('p', { class: 'small', id: 'or-picker-help', text: T('Model — each one remembers its own host. Change the host below, or with /orprovider on Telegram.', 'Modello: ognuno ricorda il proprio host. Lo cambi qui sotto, oppure con /orprovider su Telegram.') }));
      out.push(h('div', { class: 'choices', id: 'or-presets' }, presets.map(function (pr, i) {
        return h('button', { class: 'choice' + (pr.id === p.model ? ' sel' : ''), type: 'button', disabled: inflight > 0, 'data-model': pr.id,
          onclick: function () { ms.other = false; if (pr.id !== p.model) act('provider_model', modelFields(pr.id), 'ai'); else render(); } },
          [h('div', { class: 'n', text: pr.label + (i === 0 ? T(' · default', ' · predefinito') : '') }), h('div', { class: 's', text: orHostText(pr) })]);
      }).concat([h('button', { class: 'choice' + (!isPreset || ms.other ? ' sel' : ''), type: 'button', disabled: inflight > 0, id: 'or-other',
        onclick: function () { ms.other = true; render(); } },
        [h('div', { class: 'n', text: T('Other model…', 'Altro modello…') }), h('div', { class: 's', text: T('Any OpenRouter model ID. Briglia recognizes older presets too and uses their image and host settings. Other IDs get no automatic host pin.', 'Qualsiasi ID di modello OpenRouter. Briglia riconosce anche i modelli predefiniti meno recenti e usa le loro impostazioni per immagini e host. Per gli altri ID non fissa un host in automatico.') })])])));
      if (ms.other || !isPreset) {
        out.push(field('or-model', { label: T('Model id', 'ID del modello'), placeholder: 'moonshotai/kimi-k3', auto: false, button: T('Use this model', 'Usa questo modello'),
          onInput: function (v) {
            var more = $('or-vision');
            if (!more) return;
            if (listedId(v)) more.setAttribute('hidden', ''); else more.removeAttribute('hidden');
          },
          onSubmit: function (v, current) {
            var listed = listedId(v);
            return act('provider_model', modelFields(v), 'ai', current).then(function (j) {
              // A listed model now in use: the picker shows it selected, not the "Other" field.
              if (listed && j && j.ok && !j.stale) ms.other = false;
              return j;
            });
          } }));
        out.push(h('p', { class: 'small' }, [link('https://openrouter.ai/models', T('Browse models', 'Sfoglia i modelli'))]));
      }
      out.push(h('p', { class: 'small' }, [T('In use: ', 'In uso: '), h('b', { text: p.model })]));
      out.push(orHostToggle());
      if (ms.other || !isPreset) out.push(visionToggle('or-model', 'or-vision', listedId(ms.value)));
      if (p.active) out.push(effortRow('openrouter'));
      out.push(newKeyButton(st));
      out.push(switchRow());
      out.push(navButtons('ai'));
      return out;
    }
    out.push(h('ol', { class: 'howto' }, [
      h('li', {}, [T('Open ', 'Apri '), link('https://openrouter.ai/settings/credits', 'openrouter.ai'), T(', sign in and add a little credit.', ', accedi e aggiungi un po’ di credito.')]),
      h('li', {}, [T('Open ', 'Apri '), link('https://openrouter.ai/keys', 'openrouter.ai/keys'), T(', create a key and copy it.', ', crea una chiave e copiala.')]),
      h('li', {}, [T('Paste it below.', 'Incollala qui sotto.')]),
    ]));
    // One inline span: .notice is a flex row, so loose text/bold children would become columns.
    var storedLabel = S.ai.openrouter_stored_label;
    if (!p.configured && (storedLabel || !(S.ai.openrouter_pin || []).length)) {
      // https://openrouter.ai/api/v1/endpoints/zdr listed Fireworks for 1214 on 2026-12-14.
      // Setup only pins a confirmed host. Automatic routing makes no retention guarantee.
      var noticeText = storedLabel ? [
        T('Briglia will keep using ', 'Briglia continuerà a usare '), h('b', { text: storedLabel }), '.'
      ] : [
        T('Briglia will use ', 'Briglia userà '), h('b', { text: orDefaultLabel() }),
        T('. Suggested host: ', '. Host suggerito: '), h('b', { text: orDefaultHost() }),
        T(", which OpenRouter lists as Zero Data Retention. If it isn't available, OpenRouter picks the host. You can change it later.",
          ", che OpenRouter indica come Zero Data Retention. Se non è disponibile, è OpenRouter a scegliere l'host. Puoi cambiarlo più tardi.")
      ];
      out.push(h('div', { class: 'notice info', id: 'or-default' }, [h('span', {}, noticeText)]));
    }
    out.push(field('ai', { secret: true, label: T('Your OpenRouter key', 'La tua chiave OpenRouter'), placeholder: 'sk-or-…', checkingText: T('Checking your key…', 'Controllo la chiave…'), onSubmit: function (v, current) {
      return act('provider_key', { profile: 'openrouter', key: v }, 'ai', current).then(afterSave);
    } }));
    if (st.editing && !st.checking && p.configured) out.push(h('button', { class: 'btn ghost', type: 'button', onclick: function () { cancelEdit(st); } }, [T('Cancel', 'Annulla')]));
    out.push(switchRow());
    out.push(navButtons('ai'));
    return out;
  }

  // Optional API key for a server that needs one. It goes to the menu only
  // with "Find models" (the menu remembers it for picking a model) and is
  // never shown back; editing a server with a saved key, leaving it empty
  // keeps the saved key (for the same address only).
  function localKeyField(sv) {
    var st = local['local-key'] = local['local-key'] || {};
    var input = h('input', { type: st.show ? 'text' : 'password', id: 'f-local-key', autocomplete: 'off', spellcheck: 'false',
      placeholder: sv && sv.keyed ? T('Leave empty to keep the saved key', 'Lascia vuoto per tenere la chiave salvata') : T('Only if the server needs one', 'Solo se il server la richiede'),
      'aria-label': 'API key' });
    input.value = st.value || '';
    input.addEventListener('input', function () { st.value = input.value; });
    return h('div', { class: 'input-wrap' }, [h('label', { for: 'f-local-key', text: T('API key (optional)', 'Chiave API (facoltativa)') }),
      h('div', { class: 'input-row' }, [input, h('button', { class: 'btn secondary small', type: 'button', onclick: function () { st.value = input.value; st.show = !st.show; render(); } }, [st.show ? T('Hide', 'Nascondi') : T('Show', 'Mostra')])]),
      h('p', { class: 'small', text: T('Servers on your computer usually need none. Paste a key here for an online provider that asks for one, then press Find models.', 'Di solito i server sul tuo computer non ne hanno bisogno. Incolla qui la chiave di un fornitore online che la richiede, poi premi Trova i modelli.') })]);
  }

  function visionToggle(key, id, hidden) {
    var st = local[key] = local[key] || {};
    var box = h('input', { type: 'checkbox', id: 'to-' + key });
    box.checked = !!st.textOnly;
    box.addEventListener('change', function () { st.textOnly = box.checked; });
    return h('details', { class: 'more', id: id || null, hidden: hidden ? true : null, open: st.textOnly ? true : null }, [h('summary', { text: T('More options', 'Altre opzioni') }),
      h('label', { class: 'check', for: 'to-' + key }, [box, ' ' + T('This model can’t see images (text-only)', 'Questo modello non vede le immagini (solo testo)')])]);
  }

  // One named server: add (id null) or edit. Name, address + "Find models",
  // optional key, the model, vision; Save writes it all at once.
  function serverView(id) {
    var sv = id ? (S.ai.servers || []).filter(function (x) { return x.id === id; })[0] : null;
    if (id && !sv) {
      return [h('h1', { text: T('This server was removed', 'Questo server è stato rimosso') }), notice('ai'),
        h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', onclick: backToDashboard }, [T('← Your AI providers', '← I tuoi fornitori AI')])])];
    }
    var tag = id || 'new';
    var f = local.srv && local.srv.tag === tag ? local.srv : (local.srv = { tag: tag, name: sv ? sv.name : '', model: sv ? sv.model : '', textOnly: sv ? !!sv.text_only : false });
    var l = S.ai.local;
    var mine = l && (l.server_id || null) === (id || null) ? l : null;
    var listed = mine && mine.state === 'ok' ? mine : null;
    var out = stepHeader('ai', sv ? T('Server', 'Server') : (guided ? null : T('New provider', 'Nuovo fornitore')), sv ? sv.name : T('Add a server', 'Aggiungi un server'),
      sv ? null : T('A model running on this computer or your network — LM Studio, Ollama, vLLM and similar (it needs a powerful computer) — or any online provider that works like OpenAI’s API. Give it a name you’ll recognize.', 'Un modello in esecuzione su questo computer o nella tua rete (LM Studio, Ollama, vLLM e simili: serve un computer potente), oppure un fornitore online che funziona come l’API di OpenAI. Dagli un nome che riconosci.'));
    if (!sv) out.push(keepCurrent());
    out.push(notice('ai'));
    if (sv) {
      out.push(savedBox(sv.active ? T('In use', 'In uso') : T('Saved, not in use', 'Salvato, non in uso'), sv.model + ' · ' + sv.endpoint + (sv.key ? ' · ' + T('key ', 'chiave ') + sv.key : '')));
      if (!sv.active) out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', disabled: inflight > 0, onclick: function () { act('server_use', { id: sv.id }, 'ai'); } }, [T('Use ' + sv.name + ' for Briglia', 'Usa ' + sv.name + ' per Briglia')])]));
      if (sv.active) out.push(effortRow(sv));
    }
    // Name
    var nameInput = h('input', { type: 'text', id: 'f-srv-name', autocomplete: 'off', spellcheck: 'false', maxlength: '40',
      placeholder: T('e.g. Home GPU, Work server', 'es. GPU di casa, Server di lavoro'), 'aria-label': T('Name', 'Nome') });
    nameInput.value = f.name || '';
    nameInput.addEventListener('input', function () { f.name = nameInput.value; var b = $('srv-save'); if (b) b.disabled = !canSave(); });
    out.push(h('div', { class: 'input-wrap' }, [h('label', { for: 'f-srv-name', text: T('Name', 'Nome') }), h('div', { class: 'input-row' }, [nameInput])]));
    // Address + Find models
    var as = local['srv-url'] = local['srv-url'] || {};
    if (as.value === undefined || as.value === null) as.value = sv ? sv.endpoint : 'http://localhost:1234/v1';
    out.push(field('srv-url', { label: T('Server address', 'Indirizzo del server'), placeholder: 'http://localhost:1234/v1', auto: false, button: T('Find models', 'Trova i modelli'),
      checkingText: T('Asking the server…', 'Chiedo al server…'), onSubmit: function (v, current) {
        // Listing saves nothing: keep the address in the field.
        return act('local_models', { base_url: v, api_key: ((local['local-key'] || {}).value || '').trim(), server_id: id || '' }, 'ai', current).then(function () { return { ok: false, stale: true }; });
      } }));
    out.push(localKeyField(sv));
    out.push(h('p', { class: 'small', text: 'LM Studio: http://localhost:1234/v1 · Ollama: http://localhost:11434/v1' }));
    // Model
    var models = listed ? listed.models : (sv ? [sv.model] : []);
    if (listed && models.indexOf(f.model) < 0) f.model = '';
    if (models.length) {
      out.push(h('p', { class: 'small', text: listed ? T('Pick the model Briglia should use:', 'Scegli il modello che Briglia deve usare:') : T('Model (press Find models to pick another):', 'Modello (premi Trova i modelli per sceglierne un altro):') }));
      out.push(h('div', { class: 'choices' }, models.map(function (m) {
        return h('button', { class: 'choice' + (m === f.model ? ' sel' : ''), type: 'button', disabled: inflight > 0, 'data-model': m,
          onclick: function () { f.model = m; render(); } },
          [h('div', { class: 'n', text: m }), h('div', { class: 's', text: m === f.model ? T('Selected', 'Selezionato') : '' })]);
      })));
    } else {
      out.push(h('p', { class: 'small', text: T('Type the address, then press Find models to see what the server offers.', 'Scrivi l’indirizzo, poi premi Trova i modelli per vedere cosa offre il server.') }));
    }
    // Vision
    var box = h('input', { type: 'checkbox', id: 'to-srv' });
    box.checked = !!f.textOnly;
    box.addEventListener('change', function () { f.textOnly = box.checked; });
    out.push(h('details', { class: 'more', open: f.textOnly ? true : null }, [h('summary', { text: T('More options', 'Altre opzioni') }),
      h('label', { class: 'check', for: 'to-srv' }, [box, ' ' + T('This model can’t see images (text-only)', 'Questo modello non vede le immagini (solo testo)')])]));
    out.push(openAIInline('local'));
    function canSave() { return inflight === 0 && !!(f.name || '').trim() && !!f.model && (!!listed || !!sv); }
    out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', id: 'srv-save', disabled: !canSave(), onclick: function () {
      var body = { id: id || '', name: (f.name || '').trim(), base_url: listed ? listed.base : sv.endpoint, model: f.model, text_only: !!f.textOnly };
      act('server_save', body, 'ai').then(function (j) {
        if (!j.ok || j.stale) return;
        delete local['local-key'];
        if (!id) {
          delete local.srv; delete local['srv-url'];
          if (guided) { next('ai'); return; }
          edit = null; view = { kind: 'dashboard' };
          local.dashboard = { notice: j.message ? { kind: 'ok', text: j.message } : null };
          render();
        }
      });
    } }, [sv ? T('Save changes', 'Salva le modifiche') : T('Add this server', 'Aggiungi questo server')])]));
    out.push(switchRow());
    out.push(navButtons('ai'));
    return out;
  }

  // ---------- Sign in with ChatGPT (SIWC plan §2.1, §3.2, §3.10, §5.1) ----------
  // method: 'legacy' = the legacy method is shown while Sign in with
  // ChatGPT is still the route (nothing switches until the user does).
  var siwcRevision = 0;
  var siwcUI = { selector: false, firstUseSeen: false, paste: '', method: null, account: null };
  function siwcAttempt() {
    var f = ((S.chatgpt || {}).siwc || {}).flow || {};
    return f.state + '/' + (f.pending || '');
  }

  // Only while the computer's official card is visible. This result never
  // enters S, settings, notices or storage. A late reply cannot restore a
  // panel that has been closed or replaced.
  function siwcAccount(sw) {
    var previous = siwcUI.account;
    if (previous && (previous.view !== view || previous.sw.login !== sw.login)) previous = null;
    if (previous && previous.sw === sw) return previous;
    // Keep an unchanged review in place during polling, with approval
    // disabled until the current reply has been compared.
    var panel = { sw: sw, view: view, loading: true, data: previous && previous.data, review: previous && previous.review };
    siwcUI.account = panel;
    function received(data) {
      if (gone || redirected || siwcUI.account !== panel) return;
      panel.loading = false;
      if (!data || data.login !== sw.login || typeof data.basis !== 'string' || !data.basis.trim() ||
          typeof data.switch_required !== 'boolean') data = null;
      if (!data || JSON.stringify(panel.data) !== JSON.stringify(data)) panel.review = false;
      panel.data = data;
      render();
    }
    api('POST', '/api/menu', { action: 'siwc_account' }).then(function (r) {
      received(r.status === 200 && r.json.ok === true && r.json.siwc_account);
    }, function () { received(null); });
    return panel;
  }
  function siwcProposal(data) {
    return data && data.switch_required === true &&
      typeof data.switch_confirmation === 'string' && data.switch_confirmation.trim() !== '' &&
      Array.isArray(data.names) && data.names.length > 0 && data.names.length === data.name_count &&
      data.names.every(function (name, i) {
        return typeof name === 'string' && name.trim() !== '' && data.names.indexOf(name) === i;
      });
  }
  function siwcConfirmation(panel) {
    var data = panel.data;
    return h('div', { id: 'siwc-review', role: 'group', tabindex: '-1', 'aria-labelledby': 'siwc-question' }, [
      h('p', { id: 'siwc-question', text: T('Switch the ChatGPT account for these assistants?', 'Cambiare l’account ChatGPT per questi assistenti?') }),
      h('ul', {}, data.names.map(function (name) {
        return h('li', {}, [h('pre', {}, [h('bdi', { text: name })])]);
      })),
      h('p', { text: T('New work uses the new account. Each assistant keeps its own model and thinking effort.',
        'I nuovi lavori useranno il nuovo account. Ogni assistente mantiene il proprio modello e il proprio impegno di ragionamento.') }),
      h('div', { class: 'actions' }, [
        h('button', { type: 'button', class: 'btn secondary', id: 'siwc-back', onclick: function () {
          if (siwcUI.account === panel) { panel.review = false; render(); }
        } }, [T('Cancel', 'Annulla')]),
        h('button', { type: 'button', class: 'btn primary', id: 'siwc-confirm', disabled: inflight > 0 || panel.loading, onclick: function (e) {
          if (e.detail > 1 || e.target !== $('siwc-confirm') || siwcUI.account !== panel || panel.loading || !panel.review || !siwcProposal(data)) return;
          siwcOpen({ 'new': true, switch_confirmation: data.switch_confirmation, account_basis: data.basis });
        } }, [T('Switch account', 'Cambia account')]),
      ]),
    ]);
  }
  function siwcOpen(extra) {
    if (inflight || gone || redirected || S.closing) return;
    var here = view;
    // Open the tab inside the click (popup blockers), point it once the
    // server has the link; with no tab the link is shown on the page.
    var tab = (S.browser_likely !== false && !(extra && extra.mode === 'paste')) ? window.open('', '_blank') : null;
    act('siwc_continue', extra || {}, 'ai').then(function (j) {
      if (!tab) return;
      var f = (((j.status || {}).chatgpt || {}).siwc || {}).flow || {};
      if (j.ok && !j.stale && j.status === S && view === here && !gone && !redirected && !S.closing &&
          $('siwc-paste') && f.state === 'waiting' && f.mode === 'browser' && f.pending && f.pending === j.siwc_started && f.url) {
        try { tab.location = f.url; return; } catch (e) {}
      }
      try { tab.close(); } catch (e) {}
    });
  }
  function methodSelector() {
    var sw = (S.chatgpt || {}).siwc || {};
    var pick = function (route) { return function () { siwcUI.selector = false; siwcUI.method = route === 'legacy' ? 'legacy' : null; act('siwc_method', { route: route }, 'ai'); }; };
    return h('div', { class: 'siwc-selector' }, [
      h('p', { class: 'small', text: T('Choose how Briglia signs in to ChatGPT. Choosing doesn’t switch anything until you sign in.', 'Scegli come Briglia accede a ChatGPT. La scelta non cambia nulla finché non accedi.') }),
      h('div', { class: 'choices' }, [
        h('button', { class: 'choice' + (sw.opted_in && siwcUI.method !== 'legacy' ? ' sel' : ''), type: 'button', id: 'siwc-pick-siwc', onclick: pick('siwc') },
          [h('div', { class: 'n', text: T('ChatGPT (Sign in with ChatGPT)', 'ChatGPT (Accedi con ChatGPT)') }), h('div', { class: 's', text: T('OpenAI’s official sign-in for apps. Preview.', 'L’accesso ufficiale di OpenAI per le app. Anteprima.') })]),
        h('button', { class: 'choice' + (!sw.opted_in || siwcUI.method === 'legacy' ? ' sel' : ''), type: 'button', id: 'siwc-pick-legacy', onclick: pick('legacy') },
          [h('div', { class: 'n', text: T('ChatGPT (legacy Codex sign-in)', 'ChatGPT (accesso Codex precedente)') }), h('div', { class: 's', text: T('The sign-in Briglia has used so far.', 'L’accesso usato finora da Briglia.') })]),
      ]),
      h('div', { class: 'actions' }, [h('button', { class: 'btn ghost small', type: 'button', onclick: function () { siwcUI.selector = false; render(); } }, [T('Close', 'Chiudi')])]),
    ]);
  }
  function chooseMethodButton() {
    return h('button', { class: 'btn ghost small', type: 'button', id: 'siwc-choose', onclick: function () { siwcUI.selector = true; render(); } }, [T('Choose sign-in method', 'Scegli il metodo di accesso')]);
  }
  function siwcWaiting(sw, f) {
    var out = [];
    if (f.state === 'finishing') { out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('Signed in — getting Briglia ready…', 'Accesso fatto: preparo Briglia…')])); return out; }
    if (f.mode === 'paste') {
      out.push(h('p', { text: T('Open this link on any device and sign in:', 'Apri questo link su qualsiasi dispositivo e accedi:') }));
      out.push(h('p', {}, [link(f.url, T('Sign-in page', 'Pagina di accesso'))]));
      out.push(h('p', { class: 'small', text: T('After you approve, the browser shows a page that can’t load. That’s expected: copy its address and paste it below within about 5 minutes.', 'Dopo l’approvazione il browser mostra una pagina che non si carica. È normale: copia il suo indirizzo e incollalo qui sotto entro circa 5 minuti.') }));
    } else {
      out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('A ChatGPT tab opened — sign in there and approve Briglia.', 'Si è aperta una scheda di ChatGPT: accedi lì e approva Briglia.')]));
      out.push(h('p', { class: 'small' }, [T('Nothing opened? ', 'Non si è aperto nulla? '), h('a', { href: f.url, target: '_blank', rel: 'noopener noreferrer', text: T('Open the sign-in page', 'Apri la pagina di accesso') }), '.']));
      out.push(h('p', { class: 'small', text: T('Signing in on another device? Paste the address its browser ends on:', 'Accedi da un altro dispositivo? Incolla l’indirizzo su cui finisce il suo browser:') }));
    }
    var box = h('input', { type: 'text', id: 'siwc-paste', value: siwcUI.paste, autocomplete: 'off', spellcheck: 'false', placeholder: '127.0.0.1:…/auth/callback?code=…',
      oninput: function (e) { siwcUI.paste = e.target.value; } });
    out.push(h('div', { class: 'input-wrap' }, [h('div', { class: 'input-row' }, [box])]));
    out.push(h('div', { class: 'actions' }, [
      h('button', { class: 'btn primary', type: 'button', id: 'siwc-paste-go', disabled: inflight > 0, onclick: function () { var t = siwcUI.paste; siwcUI.paste = ''; act('siwc_paste', { text: t, pending: f.pending }, 'ai'); } }, [T('Finish sign-in', 'Completa l’accesso')]),
      h('button', { class: 'btn secondary', type: 'button', id: 'siwc-failed', onclick: function () { act('siwc_failed', { pending: f.pending }, 'ai'); } }, [T('Sign-in failed in the browser', 'L’accesso non è riuscito nel browser')]),
      h('button', { class: 'btn ghost', type: 'button', onclick: function () { act('siwc_cancel', { pending: f.pending }, 'ai'); } }, [T('Cancel', 'Annulla')]),
    ]));
    return out;
  }
  function siwcView(out) {
    var sw = (S.chatgpt || {}).siwc || {};
    var f = sw.flow || {};
    out.push(h('div', { class: 'eyebrow', id: 'siwc-route', text: T('ChatGPT (Sign in with ChatGPT)', 'ChatGPT (Accedi con ChatGPT)') + (sw.scope ? ' · ' + sw.scope : '') }));
    if (siwcUI.selector) { out.push(methodSelector()); return out; }
    if (f.state === 'starting' || f.state === 'cancelling') {
      out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('One moment…', 'Un momento…')]));
      return out;
    }
    if (f.state === 'waiting' || f.state === 'finishing') {
      if (siwcUI.pending !== f.pending) { siwcUI.pending = f.pending; siwcUI.paste = ''; }
      siwcWaiting(sw, f).forEach(function (n) { out.push(n); }); return out;
    }
    if (sw.notice) out.push(h('div', { class: 'notice warn' }, [sw.notice]));
    // The flow's own outcome (a browser callback error, the timeout, saved
    // but not switched): shown after polling, not only after a button.
    if (sw.flow_message && (f.state === 'failed' || f.state === 'cancelled' || (f.state === 'done' && f.outcome !== 'signed_in'))) {
      out.push(h('div', { class: 'notice ' + (f.state === 'done' ? 'info' : 'warn'), id: 'siwc-flow-message', 'data-siwc-final': f.pending || null }, [sw.flow_message]));
      renderedSiwcFinal = f.pending || null;
    }
    if (f.first_use && f.state === 'done' && !siwcUI.firstUseSeen) {
      out.push(h('div', { class: 'notice info', id: 'siwc-first-use' }, [h('div', {}, [
        h('strong', { text: T('You’re using your ChatGPT plan', 'Stai usando il tuo piano ChatGPT') }),
        h('p', { class: 'small', text: T('Briglia appears in ChatGPT Settings → Usage, where you can set its limit. If “use credits after reaching plan limits” is on for Briglia, ChatGPT may keep answering on credits and Briglia can’t see it.', 'Briglia compare in Impostazioni ChatGPT → Utilizzo, dove puoi impostarne il limite. Se “usa i crediti dopo aver raggiunto i limiti del piano” è attivo per Briglia, ChatGPT può continuare a rispondere con i crediti e Briglia non può saperlo.') }),
        h('div', { class: 'actions' }, [link(sw.manage_usage, T('Manage usage', 'Gestisci utilizzo')),
          h('button', { class: 'btn secondary small', type: 'button', onclick: function () { siwcUI.firstUseSeen = true; render(); } }, [T('Got it', 'Ho capito')])])])]));
    }
    if (sw.plan_text && sw.login === 'signed_in') {
      var ok = sw.plan_state === 'ok';
      out.push(h('div', { class: ok ? 'small siwc-plan' : 'notice warn', id: 'siwc-plan' }, [sw.plan_text, ' ', link(sw.manage_usage, T('Manage usage', 'Gestisci utilizzo'))]));
    }
    if (sw.two_entries) out.push(h('p', { class: 'small', text: sw.two_entries }));
    var renew = sw.login === 'signed_out' || sw.login === 'sign_in_required';
    var individual = S.menu_child || sw.individual;
    var needsCard = !individual && (renew || sw.login === 'invalid_client' || sw.login === 'plan_usage_off' ||
      (sw.login === 'signed_in' && sw.selected));
    var panel = needsCard && !inflight ? siwcAccount(sw) : null;
    var data = panel && panel.data;
    var canSwitch = data && (data.switch_required ? siwcProposal(data) :
      data.switch_confirmation == null && data.names == null && data.name_count == null);
    if (panel) {
      var details = h('div', { id: 'siwc-account' });
      if (renew && data && typeof data.email === 'string' && data.email) {
        details.appendChild(h('p', {}, [T('Saved account', 'Account salvato') + ' ', h('bdi', { text: data.email })]));
      }
      if (panel.loading && !data) details.appendChild(h('p', { class: 'small', text: T('Checking account…', 'Controllo dell’account…') }));
      else if (!canSwitch) details.appendChild(h('p', { class: 'notice warn', text: T('Couldn’t verify the account and assistants. Check them before switching.',
        'Non è stato possibile verificare l’account e gli assistenti. Controllali prima di cambiare account.') }));
      out.push(details);
    }
    function cont(label, extra, cls, id) {
      id = id || 'siwc-continue';
      var disabled = inflight > 0 || (needsCard && !data) || (extra.new && !canSwitch) || (panel && (panel.loading || panel.review));
      return h('button', { class: 'btn ' + (cls || 'dark'), type: 'button', id: id, disabled: !!disabled, onclick: function (e) {
        if (disabled || inflight || e.target !== $(id) || (panel && siwcUI.account !== panel)) return;
        if (extra.new && data.switch_required) {
          panel.review = true;
          render();
          var review = $('siwc-review');
          if (review && review.focus) review.focus();
          return;
        }
        if (data) extra.account_basis = data.basis;
        siwcOpen(extra);
      } }, [label]);
    }
    function different() {
      return individual ? null : cont(T('Use a different account', 'Usa un altro account'), { 'new': true }, 'secondary', 'siwc-different');
    }
    var continueLabel = T('Continue with ChatGPT', 'Continua con ChatGPT');
    if (sw.login === 'signed_in' && sw.selected) {
      var c0 = S.chatgpt || {};
      out.push(savedBox(T('Signed in', 'Accesso fatto'), c0.active ? T('Briglia thinks with ', 'Briglia ragiona con ') + (c0.model_label || '') : T('Briglia uses your ChatGPT plan', 'Briglia usa il tuo piano ChatGPT')));
      if (c0.active) {
        out.push(h('div', { class: 'choices' }, (c0.models || []).map(function (m) {
          return h('button', { class: 'choice' + (m.id === c0.model ? ' sel' : ''), type: 'button', disabled: inflight > 0,
            onclick: function () { if (m.id !== c0.model) act('chatgpt_model', { model: m.id }, 'ai'); } },
            [h('div', { class: 'n', text: m.label }), h('div', { class: 's', text: m.id === c0.model ? T('In use', 'In uso') : (m.recommended ? T('Recommended', 'Consigliato') : '') })]);
        })));
        out.push(effortRow('chatgpt'));
      }
      out.push(h('div', { class: 'actions' }, [
        different(),
        h('button', { class: 'btn danger', type: 'button', id: 'siwc-logout', onclick: function () { act('siwc_logout', {}, 'ai'); } }, [T('Sign out', 'Esci')]),
      ]));
      if (sw.legacy_login) out.push(h('p', { class: 'small' }, [T('Your legacy ChatGPT login is still saved on this computer. ', 'Il tuo accesso ChatGPT precedente è ancora salvato su questo computer. '),
        h('a', { href: '#', id: 'siwc-legacy-signout', onclick: function (e) { e.preventDefault(); act('chatgpt_logout', {}, 'ai'); } }, [T('Sign out of it', 'Esci da quello')]), '.']));
    } else if (sw.login === 'signed_in') {
      if (sw.invitation) out.push(h('div', { class: 'notice info' }, [T('Use your ChatGPT plan in this app · Continue with ChatGPT', 'Usa il tuo piano ChatGPT in questa app · Continua con ChatGPT')]));
      out.push(savedBox(T('Signed in, but not in use', 'Accesso fatto, ma non in uso'), ''));
      out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', id: 'siwc-use', onclick: function () { act('siwc_use', {}, 'ai'); } }, [T('Use ChatGPT for Briglia', 'Usa ChatGPT per Briglia')])]));
    } else if (sw.login === 'plan_usage_off') {
      out.push(h('div', { class: 'notice warn' }, [T('This sign-in doesn’t include plan usage. Allow it to use your ChatGPT plan, or choose another method.', 'Questo accesso non include l’uso del piano. Consentilo per usare il piano ChatGPT, o scegli un altro metodo.')]));
      out.push(h('div', { class: 'actions' }, [cont(T('Allow plan usage', 'Consenti l’uso del piano'), { consent: true })]));
    } else if (sw.login === 'invalid_client') {
      out.push(h('div', { class: 'notice warn' }, [T('This ChatGPT sign-in’s app registration is broken. Register Briglia again; nothing is replaced until you do.', 'La registrazione di questa app in ChatGPT non funziona. Registra di nuovo Briglia; nulla viene sostituito finché non lo fai.')]));
      if (!individual) out.push(h('div', { class: 'actions' }, [cont(T('Register Briglia again', 'Registra di nuovo Briglia'), { 'new': true })]));
    } else {
      if (sw.invitation) out.push(h('div', { class: 'notice info' }, [T('Use your ChatGPT plan in this app · Continue with ChatGPT', 'Usa il tuo piano ChatGPT in questa app · Continua con ChatGPT')]));
      if (sw.login === 'sign_in_required') out.push(h('div', { class: 'notice warn' }, [T('Your ChatGPT sign-in for Briglia has expired or was revoked. Sign in again.', 'L’accesso a ChatGPT per Briglia è scaduto o è stato revocato. Accedi di nuovo.')]));
      out.push(h('p', { class: 'small', text: T('Briglia uses your ChatGPT plan through OpenAI’s official sign-in. Tested on a personal plan; some workspaces may not allow it.', 'Briglia usa il tuo piano ChatGPT tramite l’accesso ufficiale di OpenAI. Provato su un piano personale; alcuni spazi di lavoro potrebbero non consentirlo.') }));
      out.push(h('div', { class: 'actions' }, [cont(continueLabel, {}),
        cont(T('Sign in on another device', 'Accedi da un altro dispositivo'), { mode: 'paste' }, 'secondary', 'siwc-other-device'),
        renew ? different() : null]));
    }
    if (panel && panel.review && siwcProposal(data)) out.push(siwcConfirmation(panel));
    out.push(h('div', { class: 'actions' }, [chooseMethodButton()]));
    return out;
  }

  // The legacy method while Sign in with ChatGPT is the route (Codex D-R7).
  function legacyPanel(out, sw) {
    out.push(h('div', { class: 'eyebrow', id: 'siwc-legacy-route', text: T('ChatGPT (legacy Codex sign-in)', 'ChatGPT (accesso Codex precedente)') }));
    out.push(h('p', { class: 'small', text: T('Briglia uses Sign in with ChatGPT until you switch here.', 'Briglia usa Accedi con ChatGPT finché non cambi qui.') }));
    if (sw.legacy_login) {
      out.push(savedBox(T('Your legacy ChatGPT login is saved', 'Il tuo accesso ChatGPT precedente è salvato'), ''));
      out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', id: 'siwc-switch-legacy', disabled: inflight > 0, onclick: function () { act('siwc_switch_legacy', {}, 'ai').then(function (j) { if (j.ok) siwcUI.method = null; render(); }); } }, [T('Switch to the legacy sign-in', 'Passa all’accesso precedente')])]));
    } else {
      out.push(h('div', { class: 'actions' }, [
        h('button', { class: 'btn dark', type: 'button', id: 'siwc-legacy-browser', disabled: inflight > 0, onclick: function () { act('chatgpt_browser', {}, 'ai'); } }, [T('Sign in (legacy)', 'Accedi (precedente)')]),
        h('button', { class: 'btn secondary', type: 'button', disabled: inflight > 0, onclick: function () { act('chatgpt_code', {}, 'ai'); } }, [T('Use a code instead', 'Usa un codice')]),
      ]));
      out.push(h('p', { class: 'small', text: T('Signing in here switches Briglia to the legacy sign-in.', 'Accedendo qui Briglia passa all’accesso precedente.') }));
    }
    out.push(h('div', { class: 'actions' }, [chooseMethodButton()]));
    return out;
  }

  function chatgptView(st) {
    var c = S.chatgpt || {};
    var out = stepHeader('ai', null, T('Sign in to ChatGPT', 'Accedi a ChatGPT'), T('Briglia thinks with your ChatGPT subscription (Plus or Pro). You don’t pay per message: it counts toward your normal ChatGPT limits, and Briglia’s web research uses it too.', 'Briglia ragiona con il tuo abbonamento ChatGPT (Plus o Pro). Non paghi a messaggio: conta nei normali limiti di ChatGPT, e anche le ricerche web di Briglia lo usano.'));
    out.push(notice('ai'));
    var sw = c.siwc || {};
    var legacyShown = siwcUI.method === 'legacy' && sw.route === 'siwc';
    // An open selector wins over either panel (Codex D-R7 round 2).
    if (siwcUI.selector && !c.login) { out.push(methodSelector()); out.push(navButtons('ai')); return out; }
    if (legacyShown && !c.login) { legacyPanel(out, sw); out.push(navButtons('ai')); return out; }
    if (!legacyShown && (sw.opted_in || sw.route === 'siwc' || ((sw.flow || {}).state === 'waiting'))) {
      siwcView(out);
      out.push(switchRow());
      out.push(navButtons('ai'));
      return out;
    }
    if (siwcUI.selector) { out.push(methodSelector()); out.push(navButtons('ai')); return out; }
    var login = c.login;
    if (login && login.state === 'error' && login.message) out.push(h('div', { class: 'notice bad' }, [login.message]));
    if (login && (login.state === 'waiting' || login.state === 'finishing')) {
      if (login.state === 'finishing') out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('Signed in — getting Briglia ready…', 'Accesso fatto: preparo Briglia…')]));
      else if (login.code) {
        out.push(h('p', { text: T('On your phone or any computer, open this page and type the code:', 'Sul telefono o su qualsiasi computer, apri questa pagina e scrivi il codice:') }));
        out.push(h('p', {}, [link(login.url)]));
        out.push(h('div', { class: 'code-box' }, [login.code, h('button', { class: 'btn secondary small', type: 'button', onclick: function () { if (navigator.clipboard) navigator.clipboard.writeText(login.code); } }, [T('Copy', 'Copia')])]));
        out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('Waiting for you to enter the code…', 'Aspetto che tu inserisca il codice…')]));
        out.push(h('p', { class: 'small', text: T('Code sign-in needs one setting: in ChatGPT (in the browser) open Settings → Security and Login and turn on “Enable device code authorization for Codex”.', 'L’accesso con codice richiede un’impostazione: in ChatGPT (nel browser) apri Impostazioni → Sicurezza e accesso e attiva “Enable device code authorization for Codex”.') }));
      } else {
        out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('A ChatGPT tab opened — sign in there and approve Briglia.', 'Si è aperta una scheda di ChatGPT: accedi lì e approva Briglia.')]));
        out.push(h('p', { class: 'small' }, [T('Nothing opened? ', 'Non si è aperto nulla? '), h('a', { href: login.url, target: '_blank', rel: 'noopener noreferrer', text: T('Open the sign-in page', 'Apri la pagina di accesso') }), '.']));
      }
      out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn ghost', type: 'button', onclick: function () { act('chatgpt_cancel', {}, 'ai'); } }, [T('Cancel', 'Annulla')])]));
      return out;
    }
    if (c.state === 'signed_in') {
      out.push(savedBox(c.active ? T('Signed in', 'Accesso fatto') : T('Signed in, but not in use', 'Accesso fatto, ma non in uso'), c.active ? T('Briglia thinks with ', 'Briglia ragiona con ') + c.model_label : ''));
      if (!c.active && c.other_provider) {
        out.push(h('p', { text: T('Right now Briglia uses ', 'Adesso Briglia usa ') + c.other_provider + '.' }));
        out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', onclick: function () { act('chatgpt_use', {}, 'ai'); } }, [T('Use ChatGPT for Briglia', 'Usa ChatGPT per Briglia')])]));
      }
      out.push(h('p', { class: 'small', text: T('Model — GPT-6.2 Sol is recommended. Not every plan includes every model.', 'Modello: consigliato GPT-6.2 Sol. Non tutti i piani includono tutti i modelli.') }));
      out.push(h('div', { class: 'choices' }, (c.models || []).map(function (m) {
        return h('button', { class: 'choice' + (m.id === c.model ? ' sel' : ''), type: 'button', disabled: inflight > 0,
          onclick: function () { if (m.id !== c.model) act('chatgpt_model', { model: m.id }, 'ai'); } },
          [h('div', { class: 'n', text: m.label }), h('div', { class: 's', text: m.id === c.model ? T('In use', 'In uso') : (m.recommended ? T('Recommended', 'Consigliato') : '') })]);
      })));
      if (c.active) out.push(effortRow('chatgpt'));
      out.push(h('div', { class: 'actions' }, [
        h('button', { class: 'btn secondary', type: 'button', onclick: function () { act('chatgpt_logout', { again: true }, 'ai'); } }, [T('Use a different account', 'Usa un altro account')]),
        h('button', { class: 'btn danger', type: 'button', onclick: function () { act('chatgpt_logout', {}, 'ai'); } }, [T('Sign out', 'Esci')]),
        chooseMethodButton(),
      ]));
      out.push(switchRow());
      out.push(navButtons('ai'));
      return out;
    }
    if (c.state === 'login_required') out.push(h('div', { class: 'notice warn' }, [T('Your ChatGPT sign-in has expired. Please sign in again.', 'L’accesso a ChatGPT è scaduto. Accedi di nuovo.')]));
    if (c.other_provider) out.push(h('p', { class: 'small', text: T('Right now Briglia uses ' + c.other_provider + '. Signing in switches it to ChatGPT.', 'Adesso Briglia usa ' + c.other_provider + '. Accedendo passerà a ChatGPT.') }));
    var browserBtn = h('button', { class: 'btn dark', type: 'button', disabled: inflight > 0, onclick: function () { act('chatgpt_browser', {}, 'ai'); } }, [T('Sign in with ChatGPT', 'Accedi con ChatGPT')]);
    var codeBtn = h('button', { class: 'btn secondary', type: 'button', disabled: inflight > 0, onclick: function () { act('chatgpt_code', {}, 'ai'); } }, [T('Use a code instead', 'Usa un codice')]);
    out.push(h('div', { class: 'actions' }, S.browser_likely === false ? [codeBtn, browserBtn] : [browserBtn, codeBtn]));
    out.push(h('p', { class: 'small', text: T('“Use a code” works from your phone or another computer.', '“Usa un codice” funziona dal telefono o da un altro computer.') }));
    out.push(h('div', { class: 'actions' }, [chooseMethodButton()]));
    out.push(switchRow());
    out.push(navButtons('ai'));
    return out;
  }

  function telegramView(st) {
    var t = S.telegram || {};
    var p = t.pending;
    var out = stepHeader('telegram', null, T('Connect Telegram', 'Collega Telegram'), T('You talk to Briglia on Telegram, through your own private bot. Making one takes a minute.', 'Parli con Briglia su Telegram, tramite un tuo bot privato. Crearlo richiede un minuto.'));
    out.push(notice('telegram'));
    if (!p && t.error) out.push(h('div', { class: 'notice bad' }, [t.error]));
    if (p && p.state === 'found') {
      out.push(h('div', { class: 'found' }, [h('div', { class: 'avatar', text: (p.name || '?').charAt(0).toUpperCase() }),
        h('div', {}, [h('div', { class: 'who', text: p.name }), h('div', { class: 'q', text: T('sent a message to @' + p.bot + '. Is this you?', 'ha scritto a @' + p.bot + '. Sei tu?') })])]));
      out.push(h('div', { class: 'actions' }, [
        h('button', { class: 'btn primary', type: 'button', disabled: inflight > 0, onclick: function () { act('telegram_confirm', { chat_id: p.chat_id }, 'telegram').then(function (j) { if (j.ok && guided) next('telegram'); }); } }, [T('Yes, that’s me', 'Sì, sono io')]),
        h('button', { class: 'btn secondary', type: 'button', onclick: function () { act('telegram_wait', {}, 'telegram'); } }, [T('No', 'No')]),
      ]));
      return out;
    }
    if (p && (p.state === 'waiting' || p.state === 'manual')) {
      out.push(savedBox(T('Your bot: @', 'Il tuo bot: @') + p.bot));
      if (p.state === 'manual') {
        out.push(h('p', { text: T('Type your numeric Telegram ID. To find it, open @userinfobot in Telegram and send it any message: it replies with your ID (a number like 123456789).', 'Scrivi il tuo ID Telegram numerico. Per trovarlo apri @userinfobot su Telegram e mandagli un messaggio qualsiasi: ti risponde con il tuo ID (un numero tipo 123456789).') }));
        out.push(field('telegram-id', { label: T('Your Telegram ID', 'Il tuo ID Telegram'), placeholder: '123456789', auto: false, button: T('Connect', 'Collega'), onSubmit: function (v, current) {
          return act('telegram_confirm', { chat_id: v }, 'telegram', current).then(function (j) { if (j.ok && !j.stale && guided) next('telegram'); return j; });
        } }));
        out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn ghost', type: 'button', onclick: function () { act('telegram_wait', {}, 'telegram'); } }, [T('← Detect it automatically instead', '← Rilevalo in automatico')])]));
        return out;
      }
      out.push(h('p', { class: 'lead', text: T('Last step: open your bot and send it any message, like “hello”.', 'Ultimo passo: apri il tuo bot e mandagli un messaggio qualsiasi, tipo “ciao”.') }));
      out.push(h('div', { class: 'actions' }, [h('a', { class: 'btn primary', href: 'https://t.me/' + p.bot, target: '_blank', rel: 'noopener noreferrer' }, [T('Open @' + p.bot + ' in Telegram ↗', 'Apri @' + p.bot + ' su Telegram ↗')])]));
      out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('Waiting for your message…', 'Aspetto il tuo messaggio…')]));
      out.push(h('p', { class: 'small', text: T('Briglia will answer that message once it’s running.', 'Briglia risponderà a quel messaggio quando sarà in funzione.') }));
      if (S.pairing_holds_off) out.push(h('p', { class: 'small', text: T('Briglia stays off while you connect Telegram: it can start again as soon as this step is finished or cancelled.', 'Briglia resta spento mentre colleghi Telegram: può ripartire appena questo passaggio è finito o annullato.') }));
      out.push(h('div', { class: 'links' }, [
        h('button', { class: 'btn ghost small', type: 'button', onclick: function () { act('telegram_manual', {}, 'telegram'); } }, [T('Type my Telegram ID instead', 'Scrivo io il mio ID Telegram')]),
        h('button', { class: 'btn ghost small', type: 'button', onclick: function () { act('telegram_reset', {}, 'telegram'); } }, [T('Use another bot', 'Usa un altro bot')])]));
      return out;
    }
    if (t.configured && !st.editing) {
      out.push(savedBox(T('Connected', 'Collegato'), t.bot ? '@' + t.bot : ''));
      out.push(h('p', { class: 'small', text: T('Your Telegram ID: ', 'Il tuo ID Telegram: ') + t.chat_id }));
      if (S.running) out.push(h('p', { class: 'small', text: T('Briglia is using this bot now. To connect a different one, stop Briglia first, or send /switchbot to Briglia on Telegram.', 'Briglia sta usando questo bot. Per collegarne un altro ferma prima Briglia, oppure invia /switchbot a Briglia su Telegram.') }));
      else out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn secondary', type: 'button', onclick: function () { st.editing = true; render(); } }, [T('Connect a different bot', 'Collega un altro bot')])]));
      out.push(navButtons('telegram'));
      return out;
    }
    out.push(h('ol', { class: 'howto' }, [
      h('li', {}, [T('In Telegram, open ', 'Su Telegram apri '), link('https://t.me/BotFather', '@BotFather'), '.']),
      h('li', {}, [T('Send ', 'Invia '), h('b', { text: '/newbot' }), T(', then pick a name and a username that ends in “bot”.', ', poi scegli un nome e un nome utente che finisca con “bot”.')]),
      h('li', {}, [T('BotFather replies with a ', 'BotFather ti risponde con un '), h('b', { text: 'token' }), T(' — a long code like 123456789:AAE… Copy it and paste it below.', ': un codice lungo tipo 123456789:AAE… Copialo e incollalo qui sotto.')]),
    ]));
    out.push(field('telegram', { secret: true, label: T('Bot token', 'Token del bot'), placeholder: '123456789:AAE…', minAuto: 30, checkingText: T('Checking the token…', 'Controllo il token…'), onSubmit: function (v, current) {
      return act('telegram_token', { token: v }, 'telegram', current);
    } }));
    if (st.editing && !st.checking) out.push(h('button', { class: 'btn ghost', type: 'button', onclick: function () { cancelEdit(st); } }, [T('Cancel', 'Annulla')]));
    out.push(navButtons('telegram'));
    return out;
  }

  function computerView(st) {
    var c = S.computer || {};
    var mac = S.platform !== 'linux';
    var out = stepHeader('computer', null, T('Prepare this computer', 'Prepara questo computer'), mac ? T('Briglia needs permission to work with your files, and it keeps the Mac awake while it runs.', 'Briglia ha bisogno del permesso per lavorare con i tuoi file, e tiene sveglio il Mac mentre è in funzione.') : T('Briglia runs around the clock, so this computer must not go to sleep by itself.', 'Briglia funziona giorno e notte, quindi questo computer non deve andare in sospensione da solo.'));
    out.push(notice('computer'));
    var items = [];
    if (mac) {
      items.push(h('li', { class: c.fda ? 'ok' : 'bad' }, [h('span', { class: 'ic' }, [c.fda ? svg(CHECK, { width: '3' }) : '!']),
        h('div', {}, [h('div', { class: 't', text: T('Full Disk Access', 'Accesso completo al disco') }), h('div', { class: 'd', text: c.fda ? T('On — Briglia can work with your Documents, Downloads and Desktop.', 'Attivo: Briglia può lavorare con Documenti, Download e Scrivania.') : T('Off — needed so Briglia can work with your files.', 'Disattivo: serve perché Briglia possa lavorare con i tuoi file.') })])]));
    }
    items.push(h('li', { class: c.keep_awake_ok ? 'ok' : 'bad' }, [h('span', { class: 'ic' }, [c.keep_awake_ok ? svg(CHECK, { width: '3' }) : '!']),
      h('div', {}, [h('div', { class: 't', text: T('Stays awake', 'Resta sveglio') }), h('div', { class: 'd', text: c.keep_awake_summary || '' })])]));
    out.push(h('ul', { class: 'checks' }, items));
    if (mac && !c.fda) {
      out.push(h('ol', { class: 'howto' }, [
        h('li', {}, [T('Click ', 'Clicca '), h('b', { text: T('Open System Settings', 'Apri Impostazioni di Sistema') }), T(' below.', ' qui sotto.')]),
        h('li', {}, [T('Turn on ', 'Attiva '), h('b', { text: c.terminal_app || 'Terminal' }), T(' in the list (click + to add it if it’s missing).', ' nell’elenco (clicca + per aggiungerlo se manca).')]),
        c.for_app
          ? h('li', {}, [T('If macOS asks to quit and reopen Briglia, do it, then open these settings again from the Briglia app. Everything is saved.', 'Se macOS chiede di chiudere e riaprire Briglia, fallo, poi riapri queste impostazioni dall’app Briglia. È tutto salvato.')])
          : h('li', {}, [T('If macOS asks to quit and reopen ' + (c.terminal_app || 'Terminal') + ', do it, then type ', 'Se macOS chiede di chiudere e riaprire ' + (c.terminal_app || 'Terminal') + ', fallo, poi scrivi di nuovo '), h('b', { text: 'briglia menu' }), T(' again. Everything is saved.', '. È tutto salvato.')]),
      ]));
      out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', onclick: function () { act('fda_open', {}, 'computer'); } }, [T('Open System Settings', 'Apri Impostazioni di Sistema')]),
        h('span', { class: 'small', text: T('This page notices by itself when it’s on.', 'Questa pagina se ne accorge da sola quando è attivo.') })]));
    }
    if (!mac && !c.keep_awake_ok) {
      var fixes = [];
      if (c.can_fix_gnome) fixes.push(h('button', { class: 'btn primary', type: 'button', onclick: function () { act('keepawake', { how: 'gnome' }, 'computer'); } }, [T('Turn off automatic suspend', 'Disattiva la sospensione automatica')]));
      if (c.can_mask && !S.running) fixes.push(h('button', { class: 'btn secondary', type: 'button', onclick: function () { act('keepawake', { how: 'mask' }, 'computer'); } }, [T('Never sleep (asks for your password in the terminal)', 'Mai in sospensione (chiede la password nel terminale)')]));
      fixes.push(h('button', { class: 'btn ghost', type: 'button', onclick: function () { act('recheck', {}, 'computer'); } }, [T('Check again', 'Ricontrolla')]));
      out.push(h('div', { class: 'actions' }, fixes));
    }
    out.push(navButtons('computer'));
    return out;
  }

  function toolsView(st) {
    var t = S.tools || {};
    var mac = S.platform !== 'linux';
    var out = stepHeader('tools', null, T('Document & media tools', 'Strumenti per documenti e media'), T('Briglia uses a few free programs to read and create documents (PDF, Word, Excel, PowerPoint) and to work with audio and video.', 'Briglia usa alcuni programmi gratuiti per leggere e creare documenti (PDF, Word, Excel, PowerPoint) e per lavorare con audio e video.'));
    out.push(notice('tools'));
    if (t.error && !t.installing) out.push(h('div', { class: 'notice bad' }, [t.error]));
    if (t.checking) { out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), T('Checking what’s installed…', 'Controllo cosa è installato…')])); out.push(navButtons('tools')); return out; }
    if (t.installing) {
      out.push(h('div', { class: 'waiting' }, [h('span', { class: 'spinner' }), t.label || T('Installing…', 'Installazione…')]));
      if (!mac) out.push(h('p', { class: 'small', text: T('If the terminal asks for your password, type it there and press Enter.', 'Se il terminale chiede la password, scrivila lì e premi Invio.') }));
      out.push(h('details', { open: true }, [h('summary', { text: T('Details', 'Dettagli') }), h('div', { class: 'log', text: (t.lines || []).slice(-40).join('\n') })]));
      return out;
    }
    if (t.complete) out.push(savedBox(T('Everything is installed', 'È tutto installato')));
    else {
      out.push(h('ul', { class: 'checks' }, (t.missing || []).map(function (m) {
        return h('li', { class: 'bad' }, [h('span', { class: 'ic', text: '!' }), h('div', {}, [h('div', { class: 't', text: m }), h('div', { class: 'd', text: T('not installed yet', 'non ancora installato') })])]);
      })));
      out.push(h('p', { class: 'small', text: T('Installing takes a few minutes the first time; LibreOffice and the PDF printer install when first needed.', 'La prima installazione richiede qualche minuto; LibreOffice e la stampante PDF si installano al primo uso.') + (mac ? '' : T(' You may be asked for your password in the terminal.', ' Potrebbe esserti chiesta la password nel terminale.')) }));
      if (t.lines && t.lines.length) out.push(h('details', {}, [h('summary', { text: T('Last output', 'Ultimo output') }), h('div', { class: 'log', text: t.lines.slice(-40).join('\n') })]));
      out.push(h('div', { class: 'actions' }, [h('button', { class: 'btn primary', type: 'button', disabled: inflight > 0, onclick: function () { act('tools_install', {}, 'tools'); } }, [T('Install what’s missing', 'Installa ciò che manca')]),
        h('button', { class: 'btn ghost', type: 'button', onclick: function () { act('recheck', {}, 'tools'); } }, [T('Check again', 'Ricontrolla')])]));
    }
    out.push(navButtons('tools'));
    return out;
  }

  // ---------- polling ----------
  function tick() {
    if (gone || redirected) return;
    var fast = S && (S.busy || (S.chatgpt && S.chatgpt.login) || (S.chatgpt && S.chatgpt.siwc && S.chatgpt.siwc.flow && /waiting|finishing/.test(S.chatgpt.siwc.flow.state || '')) || (S.telegram && S.telegram.pending && S.telegram.pending.state === 'waiting') ||
      (S.tools && (S.tools.checking || S.tools.installing)) || (view.kind === 'step' && view.step === 'computer'));
    // Don't redraw under the user's typing.
    var typing = document.activeElement && document.activeElement.tagName === 'INPUT';
    if (!typing || fast) refresh();
    var moving = S && S.assistants && (S.assistants.cards || []).some(function (c) { return c.starting || c.stopping; });
    setTimeout(tick, fast || moving ? 1500 : 5000);
  }
  document.addEventListener('click', function (e) {
    if (selOpen && !(e.target && e.target.closest && e.target.closest('#usingbar'))) { selOpen = false; render(); }
  });
  document.addEventListener('keydown', function (e) { if (selOpen && e.key === 'Escape') { selOpen = false; render(); } });
  refresh().then(function () { setTimeout(tick, 1500); });
})();
