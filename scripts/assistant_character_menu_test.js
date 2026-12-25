#!/usr/bin/env node
// Run with node scripts/assistant_character_menu_test.js. The real page sees
// only an in-memory DOM, manually advanced polling and a local fetch stub.
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const source = fs.readFileSync(path.join(__dirname, '../TelegramConcierge/Resources/QuickSetup/menu.js'), 'utf8');
const token = '8107:AAsyntheticMenuCharacterToken_xxxxxxxxx';
let checks = 0;
function check(label, condition) {
  if (!condition) throw new Error(label);
  checks++;
}

class Element {
  constructor(tag, text = '') {
    this.tagName = tag.toUpperCase();
    this.children = [];
    this.style = {};
    this.attrs = {};
    this.listeners = {};
    this.text = text;
  }
  get id() { return this.attrs.id; }
  get firstChild() { return this.children[0]; }
  get textContent() { return this.text + this.children.map(c => c.textContent).join(''); }
  set textContent(value) { this.text = value; this.children = []; }
  setAttribute(key, value) {
    this.attrs[key] = value;
    if (key === 'value') this.value = value;
  }
  appendChild(child) { this.children.push(child); return child; }
  removeChild(child) { this.children.splice(this.children.indexOf(child), 1); }
  addEventListener(type, handler) { (this.listeners[type] = this.listeners[type] || []).push(handler); }
  fire(type) { for (const handler of this.listeners[type] || []) handler({ target: this }); }
  all() { return [this, ...this.children.flatMap(child => child.all())]; }
}

const settle = () => new Promise(resolve => setImmediate(resolve));
async function session(lang, assistants, extra) {
  const status = { lang, assistants, complete: true, steps: [], running: true, ...extra };
  const posts = [], calls = [], timers = [], logs = [];
  const root = new Element('body');
  for (const id of ['logo', 'brand-tag', 'steps', 'm-progress', 'm-left', 'm-step', 'side-note',
                    'footer', 'power', 'lang-switch', 'card']) {
    root.appendChild(new Element('div')).setAttribute('id', id);
  }
  const el = id => root.all().find(n => n.id === id);
  const document = {
    body: root, activeElement: root, documentElement: {}, getElementById: el,
    createElement: tag => new Element(tag), createElementNS: (_, tag) => new Element(tag),
    createTextNode: text => new Element('#text', text), addEventListener() {}
  };
  const server = { reply: () => ({ ok: true, message: 'OK' }) };
  async function fetch(url, opts) {
    calls.push([opts.method, url, opts.headers]);
    let response = status;
    if (opts.method === 'POST') {
      posts.push(JSON.parse(opts.body));
      response = { ...server.reply(), status };
    }
    const text = JSON.stringify(response);
    return { status: 200, text: async () => text };
  }
  const log = (...args) => logs.push(args);
  vm.runInNewContext(source, {
    document, window: { scrollTo() {} }, navigator: {}, fetch,
    console: { log, warn: log, error: log, info: log, debug: log },
    setTimeout(fn) { timers.push(fn); return timers.length; }, clearTimeout() {}
  }, { filename: 'menu.js' });
  await settle();
  function safe() {
    check('only the two menu endpoints', calls.every(([method, url]) =>
      (method === 'POST' && url === '/api/menu') || (method === 'GET' && url === '/api/menu/status')));
    check('no token in page text, attributes, headers, URL, status or console',
      !JSON.stringify([root.textContent, root.all().map(n => n.attrs), calls, status, logs]).includes(token));
  }
  async function click(id) {
    const button = el(id);
    check('enabled button ' + id, button && button.tagName === 'BUTTON' && !('disabled' in button.attrs));
    button.fire('click');
    await settle();
    safe();
  }
  function type(id, value) {
    const field = el(id);
    field.value = value;
    field.fire('input');
  }
  async function poll() {
    const tick = timers.shift();
    check('page poll scheduled', typeof tick === 'function');
    tick();
    await settle();
    safe();
  }
  return { el, click, type, poll, posts, server, text: () => el('card').textContent };
}

const names = ['Bree', 'Ginger', 'Tofu', 'Domino', 'Rigatoni', 'Hugo', 'Mango', 'Verdi'];
const animals = {
  en: ['pony', 'fox', 'rabbit', 'panda', 'kitten', 'elephant', 'duckling', 'turtle'],
  it: ['pony', 'volpe', 'coniglio', 'panda', 'gattino', 'elefante', 'anatroccolo', 'tartaruga']
};
const prefix = 'assistant-character-';
const create = 'assistant-create';
function automatic(body) { return !('character' in body) && !('character_basis' in body); }

async function exercise(lang) {
  const it = lang === 'it';
  const work = it ? 'Lavoro' : 'Work';
  const base = { cards: [{ profile: 'default', name: 'Tofu', is_default: true, state: 'active' }],
    max: 8, templates: [{ id: 'work', name: work }] };
  const available = names.map(name => name.toLowerCase()).filter(id => id !== 'mango');
  const a = { ...base, free_characters: available, character_basis: 'first' };
  const s = await session(lang, a);
  await s.click('assistant-add');
  const notes = it
    ? ['ambito diverso', 'uno può annullare le modifiche', 'leggere tutti questi messaggi e i file degli altri']
    : ['its own area', 'one can undo', 'read all of these messages, and the others’ files'];
  check(lang + ' separate areas, overlapping edits, access to messages and files', notes.every(part => s.text().includes(part)));
  check(lang + ' labelled optional group', s.el('card').all().some(n => n.attrs.role === 'group'
    && n.attrs['aria-labelledby'] === prefix + 'label') &&
    s.el(prefix + 'label').textContent === (it ? 'Personaggio (facoltativo)' : 'Character (optional)'));
  const buttons = s.el('card').all().filter(n => n.tagName === 'BUTTON' && (n.id || '').startsWith(prefix));
  check(lang + ' auto selected, only free characters in declaration order',
    buttons[0].attrs['aria-pressed'] === 'true' && buttons[0].textContent === (it ? 'Assegna automaticamente' : 'Assign automatically')
    && buttons.slice(1).map(n => n.id).join() === available.map(id => prefix + id).join());
  names.forEach((name, i) => {
    if (name !== 'Mango') check(lang + ' label ' + name,
      s.el(prefix + name.toLowerCase()).textContent === name + ' (' + animals[lang][i] + ')');
  });
  await s.click(prefix + 'tofu');
  check('character supplies editable name and id', s.el('assistant-name').value === 'Tofu'
    && s.el('assistant-profile').value === 'tofu' && s.el(prefix + 'tofu').attrs['aria-pressed'] === 'true');
  s.type('assistant-name', 'My Office');
  check('normal automatic id follows edits', s.el('assistant-profile').value === 'my-office');
  s.type('assistant-profile', 'desk');
  s.el('card').all().find(n => n.tagName === 'BUTTON' && n.textContent === work).fire('click');
  check('template keeps manual id and choice', s.el('assistant-name').value === work
    && s.el('assistant-profile').value === 'desk' && s.el(prefix + 'tofu').attrs['aria-pressed'] === 'true');
  await s.click(prefix + 'hugo');
  check('new choice respects manual id', s.el('assistant-name').value === 'Hugo' && s.el('assistant-profile').value === 'desk');
  s.type('assistant-name', 'Office');
  s.el('assistant-copy').checked = false;
  s.el('assistant-copy').fire('change');
  s.type('assistant-token', ' ' + token + ' ');
  await s.poll();
  check('poll preserves edits and masked field', s.el('assistant-name').value === 'Office'
    && s.el('assistant-token').attrs.type === 'password' && !s.el('assistant-copy').checked);
  s.server.reply = () => {
    a.free_characters = ['mango', 'verdi'];
    a.character_basis = 'second';
    return { ok: false, message: it ? 'Personaggio occupato' : 'Character taken' };
  };
  await s.click(create);
  const sent = s.posts[0];
  check('one explicit request including edited name, manual id, copy setting, template and bot',
    s.posts.length === 1 && sent.action === 'assistant_add' && sent.character === 'hugo' && sent.character_basis === 'first'
    && sent.name === 'Office' && sent.profile === 'desk' && sent.template === 'work' && sent.copy_keys === false && sent.token === token);
  check(lang + ' race response blocks create, shows localized reset and newly available character',
    !s.el(prefix + 'hugo') && s.el(prefix + 'stale').attrs.role === 'alert' && 'disabled' in s.el(create).attrs
    && s.el(prefix + 'stale').textContent.includes(it ? 'Scegli di nuovo' : 'Choose a character again')
    && s.el(prefix + 'mango').textContent === 'Mango (' + animals[lang][6] + ')');
  s.el(create).fire('click');
  check('even direct dispatch cannot fall back', s.posts.length === 1);
  await s.click(prefix + 'mango');
  check('explicit retry resolves stale state', !s.el(prefix + 'stale') && s.el('assistant-name').value === 'Mango'
    && s.el('assistant-profile').value === 'desk');
  s.server.reply = () => ({ ok: true, message: 'OK' });
  await s.click(create);
  check('retry uses fresh selection and returns to dashboard', s.posts.length === 2 && s.posts[1].character === 'mango'
    && s.posts[1].character_basis === 'second' && s.el('assistant-add'));

  await s.click('assistant-add');
  await s.click(prefix + 'verdi');
  s.type('assistant-name', 'Notes');
  a.character_basis = 'third';
  await s.poll();
  check('changed roster blocks even when slug is still present', s.el(prefix + 'stale') && 'disabled' in s.el(create).attrs);
  check('invalidating a choice preserves the edited name', s.el('assistant-name').value === 'Notes');
  await s.click(prefix + 'verdi');
  delete a.free_characters;
  delete a.character_basis;
  await s.poll();
  check('unavailable read keeps reset, no guessed buttons', s.el(prefix + 'auto') && !s.el(prefix + 'verdi')
    && 'disabled' in s.el(create).attrs);
  a.free_characters = ['verdi'];
  a.character_basis = 'third';
  await s.poll();
  check('a later poll cannot clear the stale warning', s.el(prefix + 'stale') && s.posts.length === 2);
  await s.click(prefix + 'auto');
  await s.click(create);
  check('explicit reset keeps the name but omits choice and basis', s.posts.length === 3 && automatic(s.posts[2])
    && s.posts[2].name === 'Verdi' && s.posts[2].token === '' && s.posts[2].copy_keys === true);

  await s.click('assistant-add');
  await s.click(prefix + 'verdi');
  a.gate = true;
  await s.poll();
  check('restore gate prevents selection and submission', 'disabled' in s.el(create).attrs
    && 'disabled' in s.el(prefix + 'auto').attrs);
  a.gate = false;
  await s.poll();
  await s.click(create);
  check('tokenless selection retains defaults', s.posts.length === 4 && s.posts[3].character === 'verdi'
    && s.posts[3].name === 'Verdi' && s.posts[3].profile === 'verdi' && s.posts[3].copy_keys === true
    && s.posts[3].template === '' && s.posts[3].token === '');

  for (const roster of [a, base]) {
    const legacy = await session(lang, roster);
    await legacy.click('assistant-add');
    if (roster === base) check('older status has no invented picker', !legacy.el(prefix + 'label'));
    legacy.type('assistant-name', 'Verdi');
    await legacy.click(create);
    check('typed character name never opts in', legacy.posts.length === 1 && automatic(legacy.posts[0])
      && legacy.posts[0].profile === 'verdi' && legacy.posts[0].template === '' && legacy.posts[0].token === '');
  }
}

// The first step of a new installation, and the same step afterwards.
async function firstAssistant(lang) {
  const it = lang === 'it';
  const open = async (assistant, name = '') => {
    const s = await session(lang, undefined, { name, assistant,
      steps: [{ id: 'name', title: 'Name', required: true, done: false }] });
    s.el('card').all().find(n => n.tagName === 'BUTTON' && n.className === 'tile').fire('click');
    return s;
  };
  const save = async s => {
    s.el('card').all().find(n => n.tagName === 'BUTTON' && n.textContent === (it ? 'Salva' : 'Save')).fire('click');
    await settle();
  };
  const fresh = await open({ name: 'Bree', is_new: true });
  check(lang + ' eight characters, Bree already chosen', names.every((name, i) =>
    fresh.el('first-' + name.toLowerCase()).textContent === name + ' (' + animals[lang][i] + ')')
    && fresh.el('first-bree').attrs['aria-pressed'] === 'true' && fresh.el('first-name').value === 'Bree');
  await fresh.click('first-verdi');
  check('a character fills in its name', fresh.el('first-name').value === 'Verdi');
  fresh.type('first-name', 'Nonna');
  fresh.type('f-name', 'Sofia');
  await save(fresh);
  check('one save with the user name, the character and the changed name', fresh.posts.length === 1
    && fresh.posts[0].action === 'name' && fresh.posts[0].name === 'Sofia'
    && fresh.posts[0].character === 'verdi' && fresh.posts[0].assistant_name === 'Nonna');
  const half = await open({ name: 'Bree', is_new: true }, 'Sofia');
  check('a user name saved earlier does not hide the choice', half.el('first-ginger') && half.el('f-name').value === 'Sofia');
  await half.click('first-ginger');
  await save(half);
  check('and both are saved together', half.posts.length === 1 && half.posts[0].name === 'Sofia'
    && half.posts[0].character === 'ginger' && half.posts[0].assistant_name === 'Ginger');
  const old = await open({ name: 'Nora', is_new: false });
  check(lang + ' an existing installation is asked only for the user name, by its own assistant',
    !old.el('first-name') && old.text().includes(it ? 'Come deve chiamarti Nora?' : 'What should Nora call you?'));
  old.type('f-name', 'Sofia');
  await save(old);
  check('and nothing about the assistant is sent', !('character' in old.posts[0]) && !('assistant_name' in old.posts[0]));
}

// Name and character of assistants that exist already.
async function edit(lang) {
  const it = lang === 'it';
  const work = { profile: 'work', name: 'Work', state: 'active', character: 'ginger', autostart: true, failed: true };
  const a = { cards: [{ profile: 'default', name: 'Nora', is_default: true, state: 'active', running: true, character: 'bree' }, work],
    max: 8, templates: [], free_characters: ['tofu', 'verdi'], character_basis: 'first' };
  const chips = s => s.el('card').all().filter(n => (n.id || '').startsWith('rename-character-')).map(n => n.id.slice(17)).join();
  const s = await session(lang, a);
  const failed = it ? 'Non si è avviato' : 'Didn’t start';
  check(lang + ' an assistant that did not start says so', s.text().includes(failed));
  check('one button for both', s.el('edit-work').textContent === (it ? 'Nome e personaggio' : 'Name and character'));
  await s.click('edit-work');
  check(lang + ' its own character is chosen, the others are the free ones', chips(s) === 'ginger,tofu,verdi'
    && s.el('rename-character-ginger').attrs['aria-pressed'] === 'true' && s.el('rename-work').value === 'Work');
  s.type('rename-work', 'Office');
  await s.click('rename-character-verdi');
  await s.poll();
  check('the new name stays while a character is chosen', s.el('rename-work').value === 'Office'
    && s.el('rename-character-verdi').attrs['aria-pressed'] === 'true');
  s.server.reply = () => ({ ok: false, message: 'Open `briglia menu`.' });
  await s.click('rename-save');
  check('a refusal keeps both on the page', s.el('rename-work').value === 'Office'
    && s.el('rename-character-verdi').attrs['aria-pressed'] === 'true');
  check('a command in a message has no code marks', s.text().includes('Open briglia menu.') && !s.text().includes('`'));
  s.server.reply = () => ({ ok: true, message: 'OK' });
  await s.click('rename-save');
  check('name and character are saved together', s.posts.length === 2 && s.posts.every(b => b.action === 'assistant_rename'
    && b.profile === 'work' && b.name === 'Office' && b.character === 'verdi') && !s.el('rename-work'));
  await s.click('edit-default');
  check('a second row starts from its own assistant', s.el('rename-default').value === 'Nora'
    && s.el('rename-character-bree').attrs['aria-pressed'] === 'true');
  s.type('rename-default', 'Nina');
  await s.click('rename-save');
  check('an unchanged character is not sent', s.posts[2].name === 'Nina' && !('character' in s.posts[2]));
  delete a.free_characters;
  work.failed = false;
  await s.poll();
  await s.click('edit-work');
  check('without the list only the name can be changed', chips(s) === '' && s.el('rename-work') && !s.text().includes(failed));

  const lone = { cards: [], max: 8, templates: [], free_characters: ['ginger', 'verdi'], character_basis: 'first' };
  const one = await session(lang, lone, { assistant: { name: 'Bree', is_new: false, character: 'bree' } });
  await one.click('edit-default');
  check(lang + ' the only assistant can be changed later too', chips(one) === 'bree,ginger,verdi');
  await one.click('rename-character-verdi');
  await one.click('rename-save');
  check('as the first assistant', one.posts.length === 1 && one.posts[0].profile === 'default' && one.posts[0].name === 'Bree'
    && one.posts[0].character === 'verdi' && one.el('edit-default'));
  const note = it ? 'Work è ancora acceso.' : 'Work is still on.';
  for (const running of [true, false]) {
    const end = await session(lang, { ...lone, stays_on: note }, { closing: 'stop', running });
    check(lang + ' after Stop the page names who is still on', end.el('stays-on').textContent === note);
  }
  const fresh = await session(lang, lone, { assistant: { name: 'Bree', is_new: true, character: 'bree' } });
  check('a new installation asks in its first step instead', !fresh.el('edit-default') && fresh.el('assistant-add'));
}

// On its way on or off: the card says so, and offers neither.
async function moving(lang) {
  const it = lang === 'it';
  const work = { profile: 'work', name: 'Work', state: 'active', running: false, autostart: false };
  const s = await session(lang, { max: 8, templates: [],
    cards: [{ profile: 'default', name: 'Nora', is_default: true, state: 'active', running: true }, work] });
  const starting = it ? 'Avvio…' : 'Starting…', stopping = it ? 'Spegnimento…' : 'Turning off…';
  const shows = (word, button) => ['start-work', 'stop-work'].filter(id => s.el(id)).join() === button
    && [starting, stopping].filter(w => s.text().includes(w)).join() === word;
  check(lang + ' an assistant that is off can be turned on', shows('', 'start-work'));
  Object.assign(work, { autostart: true, starting: true });
  s.el('start-work').fire('click');
  check('the click shows before Briglia has answered', shows(starting, ''));
  await settle();
  check(lang + ' it stays so while it starts', shows(starting, ''));
  Object.assign(work, { running: true, starting: undefined });
  await s.poll();
  check('and can be turned off once it is on', shows('', 'stop-work'));
  Object.assign(work, { autostart: false, stopping: true });
  s.el('stop-work').fire('click');
  check('so does turning it off', shows(stopping, ''));
  await settle();
  check(lang + ' it stays so until it has ended', shows(stopping, ''));
  Object.assign(work, { running: false, stopping: undefined });
  await s.poll();
  check('then it is off', shows('', 'start-work') && s.posts.map(b => b.action).join() === 'assistant_start,assistant_stop');

  Object.assign(work, { running: true, autostart: true, older: true });
  await s.poll();
  check(lang + ' one that runs the previous version says so and can be turned off', s.el('older-work') && shows('', 'stop-work'));
  work.older = undefined;
  await s.poll();
  check('one on this version does not', !s.el('older-work'));
}

// After Create: green if it is on its way, not if it stays off.
async function created(lang) {
  for (const starting of [true, false]) {
    const cards = [{ profile: 'default', name: 'Nora', is_default: true, state: 'active', running: true }];
    const s = await session(lang, { max: 8, templates: [], cards });
    await s.click('assistant-add');
    s.type('assistant-name', 'Work');
    s.server.reply = () => {
      cards.push({ profile: 'work', name: 'Work', state: 'active', running: false, autostart: true, starting });
      return { ok: true, message: 'What happened' };
    };
    await s.click(create);
    const note = s.el('card').all().find(n => /^notice /.test(n.attrs.class || n.className || '') && n.textContent === 'What happened');
    check(lang + ' the answer after Create, starting: ' + starting,
      note && /\bok\b/.test(note.attrs.class || note.className) === starting && !!s.el('start-work') === !starting);
  }
}

(async () => {
  const hidden = await session('en', undefined);
  check('disabled section stays hidden', !hidden.el('assistant-add'));
  for (const lang of ['en', 'it']) { await exercise(lang); await firstAssistant(lang); await edit(lang); await moving(lang); await created(lang); }
  console.log(checks + ' assistant character menu checks passed');
})().catch(error => {
  console.error(String(error.message).split(token).join('[redacted]'));
  process.exitCode = 1;
});
