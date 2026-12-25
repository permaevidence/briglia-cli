#!/usr/bin/env node
// The sign-in card's outcome on the menu page, rendered (0.2.80, A.2 item 9):
// a pasted sign-in's own final outcome (`siwc_outcome` in the reply) is
// shown exactly once: on the official panel's card when the page renders
// that very final there, otherwise as the step's notice (the legacy panel,
// another attempt). The production menu.js runs against the DOM shim of
// phone_menu_render_test.js and a fake server. No network, no browser.
// Usage: node scripts/siwc_outcome_render_test.js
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


function findText(root, text) {
  return find(root, n => n.tagName === 'BUTTON' && n.textContent.trim() === text);
}
function count(haystack, needle) { return haystack.split(needle).length - 1; }

const REFUSED = 'Sign-in was cancelled in the browser.';
const SAVED = "You're signed in, but this assistant doesn't use ChatGPT yet: not now. Choose “Use ChatGPT for Briglia” in briglia menu, or send /subscription use.";
function signInStatus(siwc) {
  return {
    lang: 'en', complete: false, running: true,
    steps: [{ id: 'name', title: 'Name', required: true, done: true }, { id: 'ai', title: 'ChatGPT', required: true, done: false }],
    ai: { lane: 'chatgpt', providers: { chatgpt: { active: false } } }, browser_likely: false,
    chatgpt: { state: 'signed_out', models: [], siwc: Object.assign({ label: 'ChatGPT (Sign in with ChatGPT)', legacy_label: 'ChatGPT (legacy Codex sign-in)' }, siwc) },
  };
}
const WAITING = { flow: { state: 'waiting', mode: 'paste', pending: 'P-A', url: 'https://auth.example/authorize?x=1', first_use: false } };

async function pasteThen(final, outcome, reply) {
  let current = signInStatus(Object.assign({}, WAITING, final.waitingExtra || {}));
  const state = { posts: [], status: () => current, act: () => { current = signInStatus(final.siwc); return Object.assign({ siwc_outcome: outcome }, reply || {}); } };
  const s = await session(state);
  const start = findText(statics.card, 'Continue') || findText(statics.card, 'Let’s start');
  if (start) { start.click(); await settle(); }
  const waitingShown = !!s.el('siwc-paste-go');
  await s.click('siwc-paste-go');
  return { s, waitingShown, posted: state.posts.some(p => p.action === 'siwc_paste') };
}

(async () => {
  // 1. Opted in: the official panel renders the final on its card; the
  // reply's own outcome is not shown a second time.
  {
    const r = await pasteThen({ siwc: { opted_in: true, flow: { state: 'failed', pending: 'P-A', outcome: 'browser_error' }, flow_message: REFUSED } },
                              { pending: 'P-A', state: 'failed', outcome: 'browser_error', ok: false, message: REFUSED });
    const text = r.s.text();
    check('opted in: the refusal is shown once, on the official panel’s card (data-siwc-final), not again as a notice',
          r.waitingShown && r.posted && count(text, REFUSED) === 1 && !!r.s.el('siwc-flow-message')
            && r.s.el('siwc-flow-message').getAttribute('data-siwc-final') === 'P-A', text.slice(0, 400));
  }
  // 2. Waiting without opt-in, then a failed final the page renders in the
  // legacy panel: the outcome is shown once, as the step's notice.
  {
    const r = await pasteThen({ siwc: { opted_in: false, flow: { state: 'failed', pending: 'P-A', outcome: 'browser_error' }, flow_message: REFUSED } },
                              { pending: 'P-A', state: 'failed', outcome: 'browser_error', ok: false, message: REFUSED });
    const text = r.s.text();
    check('waiting without opt-in, then a failed final shown by the legacy panel: the refusal appears exactly once (the notice)',
          r.waitingShown && r.posted && count(text, REFUSED) === 1 && !r.s.el('siwc-flow-message'), text.slice(0, 400));
  }
  // 3. The same for a saved-but-not-switched final (a success).
  {
    const r = await pasteThen({ siwc: { opted_in: false, flow: { state: 'done', pending: 'P-A', outcome: 'saved' }, flow_message: SAVED } },
                              { pending: 'P-A', state: 'done', outcome: 'saved', ok: true, message: SAVED });
    const text = r.s.text();
    check('waiting without opt-in, then a saved final shown by the legacy panel: the outcome appears exactly once',
          r.posted && count(text, SAVED) === 1 && !r.s.el('siwc-flow-message'), text.slice(0, 400));
  }
  // 4. Another attempt shown on the card: the earlier attempt's outcome is
  // the notice, once; the card shows the newer attempt.
  {
    const r = await pasteThen({ siwc: { opted_in: true, flow: { state: 'waiting', mode: 'paste', pending: 'P-B', url: 'https://auth.example/authorize?x=2' } } },
                              { pending: 'P-A', state: 'failed', outcome: 'browser_error', ok: false, message: REFUSED });
    const text = r.s.text();
    check('another attempt on the card: the earlier attempt’s refusal appears exactly once (the notice), beside the newer attempt',
          r.posted && count(text, REFUSED) === 1 && !!r.s.el('siwc-paste-go'), text.slice(0, 400));
  }
  // 5. The reply's own message (an ordinary signed-in success) is not
  // doubled by the outcome.
  {
    const done = 'Signed in. Briglia now uses ChatGPT (Sign in with ChatGPT).';
    const r = await pasteThen({ siwc: { opted_in: true, route: 'siwc', flow: { state: 'done', pending: 'P-A', outcome: 'signed_in' } } },
                              { pending: 'P-A', state: 'done', outcome: 'signed_in', ok: true, message: done }, { ok: true, message: done });
    const text = r.s.text();
    check('a signed-in success: its message appears exactly once (the reply’s own)', r.posted && count(text, done) === 1, text.slice(0, 400));
  }
  console.log(`Sign-in outcome render test: ${total - failures}/${total}`);
  process.exit(failures ? 1 : 0);
})().catch(e => { console.log('✖ render test crashed — ' + (e && e.stack || e)); process.exit(1); });
