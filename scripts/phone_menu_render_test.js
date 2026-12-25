#!/usr/bin/env node
// Phone app card of the menu page, rendered (experimental phone channel,
// stage S6; plan §14.1 "menu browser test EN/IT"): the production menu.js
// runs against a tiny DOM shim and an in-process fake server, and the test
// clicks the real handlers. English and Italian. The card exists when the
// page status has a `phone` block (always, since PHONE_MENU_DEFAULT_ON_PLAN
// §3.3, except on another assistant's settings page).
// No network, no browser. Usage: node scripts/phone_menu_render_test.js
'use strict';
const fs = require('fs');
const path = require('path');
const src = fs.readFileSync(path.join(__dirname, '..', 'TelegramConcierge/Resources/QuickSetup/menu.js'), 'utf8');

let failures = 0, total = 0;
function check(label, ok, detail) {
  total++;
  if (!ok) failures++;
  console.log((ok ? '✔ ' : '✖ ') + label + (ok || !detail ? '' : ' — ' + detail));
}

// ---- DOM shim ----
class Node_ {
  constructor(tag) { this.tagName = (tag || '').toUpperCase(); this.children = []; this.attrs = {}; this.listeners = {}; this.style = {}; this._text = ''; this.className = ''; this.parent = null; }
  get id() { return this.attrs.id || ''; }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return this.attrs[k]; }
  addEventListener(t, f) { (this.listeners[t] = this.listeners[t] || []).push(f); }
  appendChild(c) { c.parent = this; this.children.push(c); return c; }
  removeChild(c) { this.children = this.children.filter(x => x !== c); return c; }
  get firstChild() { return this.children[0] || null; }
  set textContent(v) { this.children = []; this._text = String(v); }
  get textContent() { return this._text + this.children.map(c => c.textContent).join(''); }
  focus() {} setSelectionRange() {}
  click() { (this.listeners.click || []).forEach(f => f({ preventDefault() {}, target: this })); }
}
class Text_ extends Node_ { constructor(t) { super('#text'); this._text = t; } }
const statics = {};
for (const id of ['logo', 'brand-tag', 'steps', 'm-progress', 'm-left', 'm-step', 'side-note', 'footer', 'power', 'lang-switch', 'card']) {
  const n = new Node_('div'); n.attrs.id = id; statics[id] = n;
}
function find(root, pred) {
  if (pred(root)) return root;
  for (const c of root.children) { const r = find(c, pred); if (r) return r; }
  return null;
}
const documentShim = {
  activeElement: null, documentElement: {}, body: {},
  getElementById(id) { return statics[id] || find(statics.card, n => n.id === id) || find(statics.steps, n => n.id === id) || null; },
  createElement: t => new Node_(t), createElementNS: (_, t) => new Node_(t), createTextNode: t => new Text_(t),
  addEventListener() {},
};
const windowShim = { scrollTo() {}, open() { return null; }, location: { replace() {} } };

// ---- fake server ----
function makeServer(state) {
  return async function fetchShim(url, opts) {
    let body = state.status();
    if (opts && opts.method === 'POST') {
      const req = JSON.parse(opts.body || '{}');
      state.posts.push(req);
      body = Object.assign({ ok: true }, state.act(req), { status: state.status() });
    }
    const text = JSON.stringify(body);
    return { status: 200, text: async () => text };
  };
}
function baseStatus(lang, running, phone) {
  const s = {
    lang, complete: true, running, steps: [{ id: 'name', title: 'Name', required: true, done: true }, { id: 'ai', title: 'ChatGPT', required: true, done: true }],
    ai: { lane: 'chatgpt', providers: { chatgpt: { active: true, efforts: ['low', 'medium', 'high'], effort: 'high' } } }, browser_likely: true,
    chatgpt: { state: 'signed_in', active: true, model: 'gpt-6.1-sol', model_label: 'GPT-6.1 Sol', effort: 'high', models: [] },
  };
  if (phone) s.phone = phone;
  return s;
}

async function settle() { for (let i = 0; i < 20; i++) await new Promise(r => setImmediate(r)); }

async function session(state) {
  for (const k in statics) statics[k].children = [];
  const sandbox = { document: documentShim, window: windowShim, fetch: makeServer(state), setTimeout: () => 0, clearTimeout() {}, navigator: {}, console };
  new Function('document', 'window', 'fetch', 'setTimeout', 'clearTimeout', 'navigator', src)(
    sandbox.document, sandbox.window, sandbox.fetch, sandbox.setTimeout, sandbox.clearTimeout, sandbox.navigator);
  await settle();
  return {
    el: id => documentShim.getElementById(id),
    text: () => statics.card.textContent,
    click: async id => { const n = documentShim.getElementById(id); if (!n) return false; n.click(); await settle(); return true; },
  };
}

// The running Briglia's own switch state (PHONE_MENU_DEFAULT_ON_PLAN §3.3).
const ON = { on: true, source: 'default' };
// (0.2.80) Each row carries its opaque pairing id: the confirmation, the
// buttons' ids and the removal request use it, never the short id.
const PHONES = [{ id: '0a0b0c0d', pairing: '5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e', name: 'iPhone di Matteo', paired_at: 1800000000 },
  { id: '11223344', pairing: 'a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7', name: 'iPad', paired_at: 1800000100 }];
const words = {
  en: { stopped: 'Briglia is not running', pair: 'Pair a phone', another: 'Pair another phone', fresh: 'This phone starts a new chat', erase: 'Remove and erase', lost: 'lost phone', stays: 'stays readable', reset: 'Every phone is removed', paired: 'Paired: iPhone di Matteo', owed: 'will be told to erase its chat', never: 'will erase its chat', kept: '30 days', everywhere: 'for all assistants on this computer', after: 'will not be told after the reset' },
  it: { stopped: 'non è in funzione', pair: 'Abbina un telefono', another: 'Abbina un altro telefono', fresh: 'inizia una chat nuova', erase: 'Rimuovi e cancella', lost: 'smarrito', stays: 'resta leggibile', reset: 'Tutti i telefoni vengono rimossi', paired: 'Abbinato: iPhone di Matteo', owed: 'verrà detto di cancellare la chat', never: 'cancellerà la sua chat', kept: '30 giorni', everywhere: 'per tutti gli assistenti su questo computer', after: 'non verrà più detto di farlo' },
};

(async () => {
  for (const running of [false, true]) {
    const s = await session({ posts: [], status: () => baseStatus('en', running, null), act: () => ({}) });
    check(`no phone block (an older page status), Briglia ${running ? 'running' : 'stopped'}: the page has no Phone app card`, !s.el('phone-section') && !/Phone app/.test(s.text()));
  }
  for (const lang of ['en', 'it']) {
    const w = words[lang];
    {
      const state = { posts: [], status: () => Object.assign(baseStatus(lang, true, null), { assistants: { cards: [], max: 8 } }), act: () => ({}) };
      const s = await session(state);
      await s.click('assistant-add');
      check(`${lang}: Add an assistant says who can read the messages between assistants`,
            !!s.el('assistant-create') && s.text().includes(lang === 'it' ? 'Ognuno può leggere tutti questi messaggi' : 'Each can read all of these messages'));
    }
    for (const phones of [[], PHONES]) {
      const warning = lang === 'it' ? 'Avviso di abbinamento' : 'Pairing warning';
      const phone = { running: true, switch_running: ON, phones, known: true, pair_warning: warning };
      const state = { posts: [], status: () => baseStatus(lang, true, phone), act: req => {
        if (req.action === 'phone_pair') phone.code = { payload: 'test-code', qr: ['1'], seconds_left: 600 };
        if (req.action === 'phone_pair_cancel') delete phone.code;
        return {};
      } };
      const s = await session(state);
      const label = `${lang}: extra assistant with ${phones.length} paired phones`;
      const quiet = !s.text().includes(warning);
      await s.click('phone-pair');
      const show = s.el('phone-pair-show'), dismiss = s.el('phone-pair-dismiss');
      check(label + ' asks before making a code', quiet && s.text().includes(warning) && !state.posts.length && !s.el('phone-pairing')
            && show && show.textContent === (lang === 'it' ? 'Mostra codice di abbinamento' : 'Show pairing code')
            && dismiss && dismiss.textContent === (lang === 'it' ? 'Annulla' : 'Cancel'));
      await s.click('phone-pair-dismiss');
      check(label + ' cancels locally', !state.posts.length && !s.text().includes(warning) && !!s.el('phone-pair'));
      await s.click('phone-pair');
      await s.click('phone-pair-show');
      const box = s.el('phone-code-text');
      check(label + ' sends one confirmation and shows the code without asking again', state.posts.length === 1
            && state.posts[0].action === 'phone_pair' && state.posts[0].pair_confirmation === 'show_code'
            && box && box.value === 'test-code' && !s.text().includes(warning));
      await s.click('phone-pair-cancel');
      await s.click('phone-pair');
      check(label + ' asks again on re-pair', state.posts.length === 2 && state.posts[1].action === 'phone_pair_cancel'
            && s.text().includes(warning) && !s.el('phone-pairing'));
      await s.click('phone-reset');
      check(label + ' resets only its own phones', s.text().includes(w.reset) && !s.text().includes(w.everywhere));
    }
    {
      const s = await session({ posts: [], status: () => baseStatus(lang, false, { running: false }), act: () => ({}) });
      check(`${lang}: Briglia stopped — the card says Briglia must run, and offers no button`, !!s.el('phone-section') && s.text().includes(w.stopped) && !s.el('phone-pair') && !s.el('phone-reset'), s.text().slice(0, 300));
    }
    {
      const state = { posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: [], known: true, pairing_open: false, erase_owed: 0 }), act: () => ({}) };
      const s = await session(state);
      const button = s.el('phone-pair');
      await s.click('phone-pair');
      check(`${lang}: no phone paired — “${w.pair}” is offered and asks the server for a code`,
            !!button && button.textContent.includes(w.pair) && state.posts.some(p => p.action === 'phone_pair'), s.text().slice(0, 300));
    }
    {
      const code = { payload: 'briglia://pair?v=1&a=KEY&r=0&s=SECRET&n=Bree&e=1', expires_at: 1, seconds_left: 581, qr: ['101', '010', '101'] };
      const state = { posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: [], known: true, pairing_open: true, code }), act: () => ({}) };
      const s = await session(state);
      const picture = s.el('phone-qr');
      const dark = picture && find(picture, n => n.tagName === 'PATH');
      const box = s.el('phone-code-text');
      await s.click('phone-pair-cancel');
      check(`${lang}: a code is shown — its picture has one square per dark module, its text can be copied, the time left is shown, the new-chat sentence is there, Cancel ends it`,
            !!picture && !!dark && (dark.attrs.d.match(/M/g) || []).length === 5 && !!box && box.value === code.payload && s.text().includes('9:41')
              && s.text().includes(w.fresh) && !s.el('phone-pair') && state.posts.some(p => p.action === 'phone_pair_cancel'), s.text().slice(0, 300));
    }
    {
      const state = { posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: PHONES, known: true, pairing_open: false, erase_owed: 1 }), act: () => ({}) };
      const s = await session(state);
      const listed = s.text().includes('iPhone di Matteo') && s.text().includes('iPad') && s.text().includes('2027') && !s.text().includes('0a0b0c0d') && s.text().includes(w.another) && s.text().includes(w.owed)
        && !s.text().includes(w.never) && s.text().includes(w.kept);
      await s.click('phone-erase-5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e');
      const asked = s.text().includes(w.lost) && s.text().includes(w.kept) && !state.posts.length;
      await s.click('phone-confirm-5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e');
      const erased = state.posts.some(p => p.action === 'phone_remove' && p.pairing === '5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e' && p.erase === true);
      await s.click('phone-remove-a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7');
      const askedPlain = s.text().includes(w.stays);
      await s.click('phone-confirm-a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7');
      const removed = state.posts.some(p => p.action === 'phone_remove' && p.pairing === 'a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7' && p.erase === false);
      check(`${lang}: two phones — each is listed by its name and date; “${w.erase}” and Remove each ask first, in their own words, and then send the right form`,
            listed && asked && erased && askedPlain && removed, JSON.stringify({ listed, asked, erased, askedPlain, removed }));
      await s.click('phone-reset');
      const warned = s.text().includes(w.reset) && s.text().includes(w.everywhere) && s.text().includes(w.after) && !state.posts.some(p => p.action === 'phone_reset');
      await s.click('phone-reset-confirm-yes');
      check(`${lang}: Reset phone link asks first, for all assistants, and then sends the reset`, warned && state.posts.some(p => p.action === 'phone_reset'), s.text().slice(0, 200));
    }
    {
      const same = PHONES.concat([{ id: '55667788', pairing: '6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b', name: 'iPad', paired_at: 1800000100 }]);
      const s = await session({ posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: same, known: true, pairing_open: false }), act: () => ({}) });
      check(`${lang}: two phones with the same name are told apart by their id, the others show none`,
            s.text().includes('11223344') && s.text().includes('55667788') && !s.text().includes('0a0b0c0d'), s.text().slice(0, 300));
    }
    {
      const s = await session({ posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: PHONES, known: true, pairing_open: false, just_paired: '0a0b0c0d' }), act: () => ({}) });
      check(`${lang}: a phone used the code — the page says which one`, s.text().includes(w.paired), s.text().slice(0, 300));
    }
    {
      const ended = await session({ posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: [], known: true, pairing_open: false, code_ended: true }), act: () => ({}) });
      const validWords = lang === 'en' ? 'The code is no longer valid' : 'Il codice non è più valido';
      const trackedWords = lang === 'en' ? 'no longer tracked here' : 'non è più seguito qui';
      check(`${lang}: a code that ended (ran out, used up, cancelled, replaced) — the page says it is no longer valid and offers a new one`,
            ended.text().includes(validWords) && !ended.text().includes(trackedWords) && !!ended.el('phone-pair'), ended.text().slice(0, 300));
      const lost = await session({ posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: [], known: true, pairing_open: true, code_untracked: true }), act: () => ({}) });
      check(`${lang}: a code the assistant no longer tracks (it recovered its phone link) — the page says so and does not call the code invalid`,
            lost.text().includes(trackedWords) && !lost.text().includes(validWords) && !lost.el('phone-qr'), lost.text().slice(0, 300));
    }
    {
      // (0.2.80) A reset that did not finish, with a code showing whose news
      // arrives with the same answer: the reset's instruction stays, the
      // code's news is shown beside it.
      const code = { payload: 'briglia://pair?v=1&a=KEY&r=0&s=SECRET&n=Bree&e=1', expires_at: 1, seconds_left: 300, qr: ['1'] };
      let after = false;
      const runAgain = lang === 'en' ? 'The reset did not finish (the disk reported a problem). Run it again.'
                                     : 'L’azzeramento non è finito (il disco ha segnalato un problema). Eseguilo di nuovo.';
      const state = { posts: [], status: () => baseStatus(lang, true, after
                        ? { running: true, switch_running: ON, phones: PHONES, known: true, pairing_open: false, code_untracked: true }
                        : { running: true, switch_running: ON, phones: PHONES, known: true, pairing_open: true, code }),
                      act: req => { if (req.action === 'phone_reset') { after = true; return { ok: false, message: runAgain }; } return {}; } };
      const s = await session(state);
      await s.click('phone-reset');
      await s.click('phone-reset-confirm-yes');
      const trackedWords = lang === 'en' ? 'no longer tracked here' : 'non è più seguito qui';
      check(`${lang}: a reset that did not finish, with the code's news in the same answer — the run-it-again instruction stays visible, and the code's news is shown beside it`,
            s.text().includes(runAgain) && s.text().includes(trackedWords) && !!s.el('phone-code-news'), s.text().slice(0, 400));
    }
    {
      // Stage S11: the relays in one line, and the user's own relay.
      const relays = { list: ['wss://relay.primal.net', 'wss://relay.example.org'], custom: true, pending: true, kept: [],
        health: [{ address: 'wss://relay.primal.net', up: true, last_ok: 1800000000 }, { address: 'wss://relay.example.org', up: false }] };
      const state = { posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: PHONES, known: true, pairing_open: false, relays }), act: () => ({}) };
      const s = await session(state);
      const line = s.el('phone-relay-health');
      const lineWords = lang === 'en' ? ['Relays: 1/2 connected', 'your own list', 'the old relays stay'] : ['Relay: 1/2 connessi', 'il tuo elenco', 'i relay precedenti restano'];
      const box = s.el('phone-relay-address');
      if (box) box.value = 'wss://relay.mine.example';
      await s.click('phone-relay-add');
      const added = state.posts.some(p => p.action === 'phone_relay_add' && p.address === 'wss://relay.mine.example');
      await s.click('phone-relay-reset');
      const reset = state.posts.some(p => p.action === 'phone_relay_reset');
      check(`${lang}: the card says the relays' health in one line (connected of all, the user's own list, a change on its way); “Use my own relay” sends the address, and the default set can be restored`,
            !!line && lineWords.every(w => line.textContent.includes(w)) && !!s.el('phone-relay-own') && added && reset,
            JSON.stringify({ line: line && line.textContent, added, reset }));
    }
    {
      const s = await session({ posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: [], known: true, pairing_open: false }), act: () => ({}) });
      check(`${lang}: no phone paired and the default list: no relay line (nothing to say), the own-relay section is there`,
            !s.el('phone-relay-health') && !!s.el('phone-relay-own') && !s.el('phone-relay-reset'));
    }
    {
      const s = await session({ posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, phones: PHONES, known: true, pairing_open: false, held: 'restoring' }), act: () => ({}) });
      const pair = s.el('phone-pair'), remove = s.el('phone-remove-5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e'), reset = s.el('phone-reset');
      check(`${lang}: while Briglia replaces its memory every phone button is off`, !!pair && 'disabled' in pair.attrs && !!remove && 'disabled' in remove.attrs && !!reset && 'disabled' in reset.attrs);
    }
  }

  // ---- The switch (PHONE_MENU_DEFAULT_ON_PLAN §3.3) ----
  const sw = {
    en: { on: 'Phone app: on.', off: 'Phone app: off.', offNote: 'Briglia does not connect to the relays', pending: 'It takes effect when Briglia restarts', forced: 'Set by BRIGLIA_EXPERIMENTAL_PHONE',
          confirm: 'won’t reach Briglia', child: 'briglia --profile tom menu', unit: 'Run briglia service install', start: 'Takes effect when Briglia starts', relays: 'connects to the relays only while' },
    it: { on: 'App per il telefono: attiva.', off: 'App per il telefono: disattivata.', offNote: 'Briglia non si collega ai relay', pending: 'Ha effetto quando Briglia si riavvia', forced: 'Impostata da BRIGLIA_EXPERIMENTAL_PHONE',
          confirm: 'non raggiunger', child: 'briglia --profile tom menu', unit: 'Esegui briglia service install', start: 'Ha effetto quando Briglia si avvia', relays: 'si collega ai relay solo mentre' },
  };
  for (const lang of ['en', 'it']) {
    const w = sw[lang];
    {
      const state = { posts: [], status: () => baseStatus(lang, false, { running: false, saved: { on: true, source: 'default' } }), act: () => ({}) };
      const s = await session(state);
      const row = s.el('phone-switch-row');
      await s.click('phone-switch-toggle');
      check(`${lang}: stopped, the default — the card shows the switch on with the relay sentence; Turn off saves off (no phones, no question)`,
            !!row && row.textContent.includes(w.on) && s.text().includes(w.relays) && state.posts.some(p => p.action === 'phone_switch' && p.on === false), s.text().slice(0, 400));
    }
    {
      const s = await session({ posts: [], status: () => baseStatus(lang, false, { running: false, saved: { on: false, source: 'stored' }, unit_forces_on: true }), act: () => ({}) });
      check(`${lang}: stopped, saved off, a service unit still forcing it on — off shown, the next-start note and the service-install hint`,
            s.text().includes(w.off) && s.text().includes(w.start) && !!s.el('phone-switch-unit') && s.text().includes(w.unit), s.text().slice(0, 400));
    }
    {
      const state = { posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: { on: false, source: 'stored' }, saved: { on: false, source: 'stored' }, pending: false }), act: () => ({}) };
      const s = await session(state);
      await s.click('phone-switch-toggle');
      check(`${lang}: running with the app off — the off notice, no pairing button, no phone list; Turn on saves on`,
            s.text().includes(w.offNote) && !s.el('phone-pair') && !s.el('phone-reset') && state.posts.some(p => p.action === 'phone_switch' && p.on === true), s.text().slice(0, 400));
    }
    {
      const s = await session({ posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, saved: { on: false, source: 'stored' }, pending: true, phones: [], known: true, pairing_open: false }), act: () => ({}) });
      check(`${lang}: saved off while the running Briglia is on — pairing still offered (the owner is on), with the restart note`,
            !!s.el('phone-switch-pending') && s.text().includes(w.pending) && !!s.el('phone-pair'), s.text().slice(0, 400));
    }
    {
      const s = await session({ posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: { on: true, source: 'environment_on' }, saved: { on: false, source: 'stored' }, pending: false, phones: [], known: true }), act: () => ({}) });
      check(`${lang}: forced on by the environment — no toggle, the environment sentence, no pending note`,
            !s.el('phone-switch-toggle') && s.text().includes(w.forced) && !s.el('phone-switch-pending') && s.text().includes(w.on), s.text().slice(0, 400));
    }
    {
      const state = { posts: [], status: () => baseStatus(lang, true, { running: true, switch_running: ON, saved: { on: true, source: 'default' }, phones: PHONES, known: true }), act: () => ({}) };
      const s = await session(state);
      await s.click('phone-switch-toggle');
      const asked = s.text().includes(w.confirm) && !state.posts.some(p => p.action === 'phone_switch');
      await s.click('phone-switch-off-yes');
      check(`${lang}: turning off with phones paired asks first (they won’t reach Briglia), then saves off`,
            asked && state.posts.some(p => p.action === 'phone_switch' && p.on === false), s.text().slice(0, 400));
    }
    {
      const s = await session({ posts: [], status: () => baseStatus(lang, true, { child: true, profile: 'tom' }), act: () => ({}) });
      check(`${lang}: another assistant's settings page — a pointer to its own menu, no switch, no pairing`,
            !!s.el('phone-child') && s.text().includes(w.child) && !s.el('phone-switch-row') && !s.el('phone-pair'), s.text().slice(0, 300));
    }
    {
      const top = lang === 'it' ? 'in alto a destra' : 'top right', first = lang === 'it' ? 'primo assistente' : 'first assistant';
      const page = extra => session({ posts: [], status: () => Object.assign(baseStatus(lang, true, null), { run_mode: 'service', platform: 'linux' }, extra), act: () => ({}) });
      const own = await page({});
      check(`${lang}: the first assistant's live page has Stop and says where it is`, !!own.el('power') && statics.power.textContent.includes('■') && own.text().includes(top));
      const other = await page({ menu_child: true, assistant_name: 'Tom' });
      check(`${lang}: another assistant's live page has no Stop and says where to turn it off`,
            !statics.power.textContent && !other.text().includes(top) && other.text().includes('Tom') && other.text().includes(first), other.text().slice(0, 300));
    }
  }
  console.log(`Phone menu render test: ${total - failures}/${total}`);
  process.exit(failures ? 1 : 0);
})().catch(e => { console.log('✖ render test crashed — ' + (e && e.stack || e)); process.exit(1); });
