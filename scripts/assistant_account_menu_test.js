// Offline production menu.js with a minimal DOM, explicit poll ticks and
// in-memory responses. Run with node scripts/assistant_account_menu_test.js.
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const assert = require('assert').strict;
const source = fs.readFileSync(path.join(__dirname, '../TelegramConcierge/Resources/QuickSetup/menu.js'), 'utf8');
const settle = () => new Promise(resolve => setImmediate(resolve));
const names = ['Main', '<img src=x onerror=bad()>', 'A & B', '東京 🐼', 'One, Two', 'وَرْد', 'Two  spaces', '"Final"'];
const email = '<saved>&owner@example.invalid';
const proof = 'opaque-switch-value';
const url = 'https://auth.example.invalid/authorize?state=one';
let count = 0;
function check(label, condition) {
  assert.ok(condition, label);
  console.log('ok', ++count, label);
}

class Element {
  constructor(tag, text = '') {
    this.tagName = tag.toUpperCase();
    this.children = [];
    this.attrs = {};
    this.handlers = {};
    this.style = {};
    this.valueText = text;
  }
  get id() { return this.attrs.id; }
  get firstChild() { return this.children[0]; }
  get textContent() { return this.valueText + this.children.map(x => x.textContent).join(''); }
  set textContent(value) { this.children = []; this.valueText = String(value); }
  set innerHTML(_) { throw Error('unexpected HTML rendering'); }
  setAttribute(key, value) { this.attrs[key] = value; }
  appendChild(child) { this.children.push(child); return child; }
  removeChild(child) { this.children.splice(this.children.indexOf(child), 1); }
  addEventListener(type, handler) { this.handlers[type] = handler; }
  all() { return [this].concat(...this.children.map(child => child.all())); }
}

async function page(login, options = {}) {
  const roots = {};
  for (const id of ['logo', 'brand-tag', 'steps', 'm-progress', 'm-left', 'm-step', 'side-note', 'footer', 'power', 'lang-switch', 'card']) {
    roots[id] = new Element('div');
  }
  const el = id => roots[id] || roots.card.all().find(n => n.id === id);
  const document = {
    documentElement: {}, addEventListener() {}, getElementById: el,
    createElement: tag => new Element(tag), createElementNS: (_, tag) => new Element(tag),
    createTextNode: text => new Element('#text', text)
  };
  const sw = { login, selected: true, route: 'siwc', opted_in: true, flow: { state: 'idle' }, ...options.sw };
  const status = {
    lang: options.lang || 'en', complete: false, browser_likely: options.browser !== false,
    steps: [{ id: 'name', title: 'Name', required: true, done: true }, { id: 'ai', title: 'ChatGPT', required: true, done: true }],
    ai: { lane: 'chatgpt', providers: { chatgpt: { active: true, effort: 'high', efforts: ['high'] } } },
    chatgpt: { state: login, active: true, model: 'gpt-6.1-sol', effort: 'high', models: [], siwc: sw },
    menu_child: !!options.child
  };
  const card = { login, basis: 'displayed', email, switch_required: true, names, name_count: names.length,
    switch_confirmation: proof, ...options.card };
  const posts = [], tabs = [], timers = [], errors = [];
  let gesture = false, release;
  const window = {
    scrollTo() {},
    open(address, target) {
      if (!gesture || address !== '' || target !== '_blank') errors.push('tab outside click');
      const tab = { location: '', close() { this.closed = true; } };
      tabs.push(tab);
      return tab;
    }
  };
  async function fetch(route, request) {
    if (request.credentials !== 'same-origin') errors.push('missing credentials');
    let body = status;
    let code = 200;
    if (request.method === 'POST') {
      if (route !== '/api/menu' || request.headers['X-Briglia-Quick-Setup'] !== '1' ||
          request.headers['Content-Type'] !== 'application/json') errors.push('wrong POST');
      const req = JSON.parse(request.body);
      posts.push(req);
      if (req.action === 'siwc_account') {
        if (Object.keys(req).length !== 1) errors.push('unexpected private request data');
        body = options.noCard ? { ok: false } : { ok: true, siwc_account: card };
      } else if (req.action === 'siwc_continue') {
        if (options.revoked) code = 404;
        if (!options.refused) sw.flow = { state: 'waiting', pending: 'A', mode: req.mode || (status.browser_likely ? 'browser' : 'paste'), url };
        body = { ok: !options.refused, status, siwc_started: options.other ? 'B' : 'A' };
      } else {
        if (req.action === 'siwc_cancel') sw.flow = { state: 'cancelled', pending: 'A' };
        body = { ok: true, status };
      }
    } else if (route !== '/api/menu/status') errors.push('unexpected request');
    const text = JSON.stringify(body);
    if (options.hold && request.method === 'POST' && posts[posts.length - 1].action === options.hold) {
      options.hold = null;
      await new Promise(resolve => { release = resolve; });
    }
    return { status: code, text: async () => text };
  }
  function fire(node, detail = 1) {
    assert.ok(node && node.handlers.click, 'missing control');
    gesture = true;
    try { node.handlers.click({ target: node, detail, preventDefault() {} }); } finally { gesture = false; }
  }
  async function click(id) { fire(el(id)); await settle(); }
  async function step(name) {
    fire(roots.steps.all().find(n => n.tagName === 'BUTTON' && n.textContent.includes(name)));
    await settle();
  }
  vm.runInNewContext(source, { document, window, fetch, navigator: {}, setTimeout: f => timers.push(f), clearTimeout() {} });
  await settle();
  assert.equal(posts.length, 0, 'account requested before opening the panel');
  await step('ChatGPT');
  return {
    el, click, step, fire, posts, tabs, card, sw, errors,
    starts: () => posts.filter(p => p.action === 'siwc_continue'),
    text: () => roots.card.textContent,
    button: text => roots.card.all().find(n => n.tagName === 'BUTTON' && n.textContent === text),
    poll: async () => { timers.shift()(); await settle(); },
    release: async () => { release(); await settle(); }
  };
}

(async () => {
  for (const [login, lang, label] of [['signed_out', 'en', 'Use a different account'], ['sign_in_required', 'it', 'Usa un altro account']]) {
    const p = await page(login, { lang });
    check(login + ' shows saved email and localized choice', p.el('siwc-account').textContent.includes(email) &&
      p.el('siwc-different').textContent === label && p.posts.length === 1 && !p.text().includes(proof));
    const first = p.el('siwc-different');
    p.fire(first);
    p.fire(first, 2);
    p.fire(p.el('siwc-confirm'), 2);
    const review = p.el('siwc-review');
    const rows = review.all().filter(n => n.tagName === 'LI').map(n => n.textContent);
    const words = lang === 'en' ? ['new account', 'New work', 'model', 'thinking effort'] :
      ['nuovo account', 'nuovi lavori', 'modello', 'ragionamento'];
    check(lang + ' lists all exact names safely and explains the change once', JSON.stringify(rows) === JSON.stringify(names) &&
      words.every(word => review.textContent.includes(word)) && !review.all().some(n => n.tagName === 'IMG') &&
      !p.tabs.length && !p.starts().length);
    const stale = p.el('siwc-confirm');
    await p.click('siwc-back');
    p.fire(stale);
    check(lang + ' cancel and detached confirm are inert', !p.el('siwc-review') && !p.starts().length && !p.tabs.length);
    await p.click('siwc-different');
    const approve = p.el('siwc-confirm');
    p.fire(approve);
    p.fire(approve);
    await settle();
    const [request] = p.starts();
    check(lang + ' one click sends only evidence and opens its own tab once', p.starts().length === 1 &&
      request.new === true && request.switch_confirmation === proof && request.account_basis === 'displayed' &&
      Object.keys(request).length === 4 && p.tabs.length === 1 && p.tabs[0].location === url &&
      !p.text().includes(email) && !p.errors.length);
    p.fire(p.button(lang === 'en' ? 'Cancel' : 'Annulla'));
    await settle();
    check(lang + ' cancel names the attempt and forgets consent', p.posts.some(r => r.action === 'siwc_cancel' && r.pending === 'A') &&
      !p.el('siwc-review') && !p.text().includes(proof));
  }
  for (const login of ['signed_in', 'invalid_client']) {
    const p = await page(login);
    await p.click(login === 'signed_in' ? 'siwc-different' : 'siwc-continue');
    check(login + ' requires the same confirmation', p.el('siwc-review') && !p.starts().length && !p.tabs.length);
    await p.click('siwc-confirm');
    check(login + ' confirms fresh registration', p.starts()[0].new && p.starts()[0].switch_confirmation === proof);
  }
  for (const [label, opts] of [['absent card', { noCard: true }], ['missing proof', { card: { switch_confirmation: null } }],
    ['partial list', { card: { names: names.slice(1) } }], ['empty list', { card: { names: [], name_count: 0 } }],
    ['duplicated row', { card: { names: ['Main', 'Main'], name_count: 2 } }], ['contradictory rule', { card: { switch_required: false } }],
    ['stale login', { card: { login: 'signed_in' } }], ['missing rule', { card: { switch_required: undefined } }]]) {
    const p = await page('signed_out', opts);
    await p.click('siwc-different');
    check(label + ' blocks switching even if handler fires', !p.starts().length && !p.tabs.length && !p.el('siwc-confirm'));
  }
  {
    const p = await page('signed_out');
    await p.click('siwc-different');
    await p.poll();
    check('unchanged poll preserves review without approving it', p.el('siwc-confirm') && !p.starts().length);
    const old = p.el('siwc-confirm');
    p.card.names = ['Replacement'];
    p.card.name_count = 1;
    p.card.basis = 'new-basis';
    p.card.switch_confirmation = 'new-proof';
    await p.poll();
    p.fire(old);
    check('poll cannot transfer confirmation to a changed proposal', !p.el('siwc-review') && !p.starts().length && !p.tabs.length);
    await p.click('siwc-different');
    check('fresh review shows only current names', p.el('siwc-review').textContent.includes('Replacement') && !p.text().includes(names[1]));
  }
  {
    const p = await page('signed_out', { hold: 'siwc_account' });
    await p.step('Name');
    await p.release();
    check('late card cannot follow navigation', !p.text().includes(email) && !p.el('siwc-account') && !p.tabs.length);
  }
  {
    const p = await page('signed_out', { hold: 'siwc_continue' });
    await p.click('siwc-different');
    await p.click('siwc-confirm');
    await p.step('Name');
    await p.release();
    check('late success after navigation closes blank tab', p.tabs.length === 1 && p.tabs[0].closed && !p.tabs[0].location);
  }
  {
    const p = await page('signed_out', { hold: 'siwc_continue' });
    await p.click('siwc-different');
    await p.click('siwc-confirm');
    p.sw.flow = { state: 'cancelled', pending: 'A' };
    await p.poll();
    await p.release();
    check('polled cancellation wins over a late waiting link', p.tabs[0].closed && !p.tabs[0].location && !p.el('siwc-paste'));
  }
  for (const problem of ['other', 'refused', 'revoked']) {
    const p = await page('signed_out', { [problem]: true });
    await p.click('siwc-different');
    await p.click('siwc-confirm');
    check(problem + ' never navigates or retries', p.tabs[0].closed && !p.tabs[0].location && p.starts().length === 1);
  }
  {
    const p = await page('signed_out', { card: { switch_required: false, switch_confirmation: undefined, names: undefined, name_count: undefined } });
    await p.click('siwc-different');
    check('solo can register without shared consent', p.starts()[0].new && !('switch_confirmation' in p.starts()[0]) && !p.el('siwc-review'));
  }
  {
    const p = await page('sign_in_required');
    await p.click('siwc-other-device');
    const req = p.starts()[0];
    check('another device renews without switching or opening locally', req.mode === 'paste' && !req.new && !req.switch_confirmation &&
      req.account_basis === 'displayed' && p.el('siwc-paste') && !p.tabs.length);
  }
  {
    const p = await page('invalid_client', { browser: false });
    await p.click('siwc-continue');
    await p.click('siwc-confirm');
    check('headless approved registration keeps paste mode', p.el('siwc-paste') && !p.tabs.length && p.starts()[0].switch_confirmation === proof);
  }
  {
    const p = await page('none');
    await p.click('siwc-continue');
    check('ordinary first use skips private account data', p.posts.length === 1 && Object.keys(p.starts()[0]).length === 1 &&
      !p.el('siwc-different') && p.tabs[0].location === url);
  }
  {
    const p = await page('signed_out', { sw: { opted_in: false, route: 'legacy' } });
    check('legacy panel stays independent', !p.posts.length && p.button('Sign in with ChatGPT') && p.button('Use a code instead') && !p.el('siwc-different'));
  }
  {
    const p = await page('signed_out', { child: true });
    check('individual assistant has no account chooser', !p.posts.length && !p.el('siwc-different') && !p.text().includes(email));
  }
  console.log('Menu account checks:', count);
})().catch(error => { console.error(error); process.exitCode = 1; });
