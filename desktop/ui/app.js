'use strict';
/* global Terminal, FitAddon */
// app.js: the page. A terminal that shows the fleet (xterm.js; its bytes come from the Rust core),
// and a sidebar drawn from what the core says the fleet holds. Text from the fleet (names, titles)
// is only ever set as text, never as HTML. Everything the page asks of the core is in `acf` below;
// the core checks each call (src-tauri/src/main.rs).

const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;
const IS_MAC = /Mac/.test(navigator.userAgent);
// Characters of typed or pasted text in one message to the core. The core takes 1 MiB of bytes
// (MAX_INPUT in main.rs) and a character here is at most 3 bytes there, so this stays under it.
const SEND_MAX = 300000;

// Typed text goes to the core one message at a time, in the order it was typed: a key's bytes must
// never overtake the bytes before them. What is typed while a message is on its way waits and
// goes in the next one, as long as both fit in one message.
const outbox = [];
let sending = false;
async function flushOutbox() {
  if (sending) return;
  sending = true;
  while (outbox.length) {
    const { cmd } = outbox[0];
    let data = outbox.shift().data;
    while (outbox.length && outbox[0].cmd === cmd && data.length + outbox[0].data.length <= SEND_MAX) data += outbox.shift().data;
    try {
      await invoke(cmd, { data });
    } catch (e) {
      toast(`could not send ${data.length} characters to the terminal: ${e}`);
    }
  }
  sending = false;
}
/** `data` in pieces of at most SEND_MAX characters, none of which ends in half a character. */
function splitForCore(data) {
  const parts = [];
  let i = 0;
  while (i < data.length) {
    let end = Math.min(i + SEND_MAX, data.length);
    const last = data.charCodeAt(end - 1);
    if (end < data.length && last >= 0xd800 && last <= 0xdbff) end -= 1;   // never cut a character in two
    parts.push(data.slice(i, end));
    i = end;
  }
  return parts;
}
function post(cmd, data) {
  for (const part of splitForCore(data)) outbox.push({ cmd, data: part });
  flushOutbox();
}
const fromBase64 = (text) => Uint8Array.from(atob(text), (c) => c.charCodeAt(0));
const quiet = (promise) => promise.catch(() => {});

const acf = {
  // the terminal
  ptyStart: (cols, rows) => invoke('pty_start', { cols, rows }),
  ptyInput: (data) => post('pty_input', data),
  ptyBinary: (data) => post('pty_binary', data),
  ptyResize: (cols, rows) => quiet(invoke('pty_resize', { cols, rows })),
  onPtyData: (fn) => listen('pty-data', (e) => fn(fromBase64(e.payload))),
  onPtyExit: (fn) => listen('pty-exit', (e) => fn({ code: e.payload })),
  // the fleet
  state: () => invoke('fleet_state'),
  select: (windowId, paneId) => invoke('fleet_select', { windowId, paneId }),
  action: (name, paneId) => invoke('fleet_action', { name, paneId }),
  addProject: () => invoke('fleet_add_project'),
  report: (name) => invoke('fleet_report', { name }),
  fleetMenu: () => quiet(invoke('fleet_menu')),
  onMenu: (fn) => listen('menu', (e) => fn(e.payload)),
};

const POLL_MS = 2000;
const TOAST_MS = 6000;
const FONT_MIN = 9, FONT_MAX = 24, FONT_NORMAL = 13;
const THEME = {                 // config/alacritty/alacritty.toml
  background: '#1a1b26', foreground: '#c0caf5', cursor: '#c0caf5', cursorAccent: '#1a1b26',
  selectionBackground: '#33467c',
  black: '#15161e', red: '#f7768e', green: '#9ece6a', yellow: '#e0af68',
  blue: '#7aa2f7', magenta: '#bb9af7', cyan: '#7dcfff', white: '#a9b1d6',
  brightBlack: '#414868', brightRed: '#f7768e', brightGreen: '#9ece6a', brightYellow: '#e0af68',
  brightBlue: '#7aa2f7', brightMagenta: '#bb9af7', brightCyan: '#7dcfff', brightWhite: '#c0caf5',
};
// Keys no terminal sends by itself; the fleet's Alacritty config gives them these sequences, and
// tmux.conf binds the sequences. meta is Cmd on a Mac, Super elsewhere.
const KEYS = [
  { code: 'Escape', meta: true, alt: false, seq: '\x1b[99~' },
  { code: 'KeyQ', meta: true, alt: true, seq: '\x1b[98~' },
  { code: 'KeyR', meta: true, alt: true, seq: '\x1b[97~' },
  { code: 'KeyW', meta: false, alt: true, seq: '\x1b[96~' },
];
const STATE_WORDS = {
  working: 'working', waiting: 'waiting for you', unseen: 'done, not looked at', done: 'done',
  idle: 'idle', asleep: 'asleep',
};

const $ = (id) => document.getElementById(id);
const ui = { state: null, collapsed: new Set(), toastTimer: 0, exited: false, ticking: false, drawn: '' };
document.body.classList.add(IS_MAC ? 'mac' : 'other');

// ---- the terminal ---------------------------------------------------------------------------------
const term = new Terminal({
  fontFamily: '"JetBrains Mono", Menlo, "DejaVu Sans Mono", monospace', fontSize: FONT_NORMAL,
  theme: THEME, cursorBlink: false, macOptionIsMeta: true, scrollback: 1000,
});
const fit = new FitAddon.FitAddon();
term.loadAddon(fit);

function refit() {
  fit.fit();
  acf.ptyResize(term.cols, term.rows);
}

function specialKey(e) {
  return KEYS.find((k) => e.code === k.code && e.metaKey === k.meta && e.altKey === k.alt && !e.ctrlKey);
}

term.attachCustomKeyEventHandler((e) => {
  if (e.type !== 'keydown') return true;
  if (appShortcut(e)) return false;
  const hit = specialKey(e);
  if (!hit) return true;
  acf.ptyInput(hit.seq);
  e.preventDefault();
  return false;
});
term.onData((d) => acf.ptyInput(d));
term.onBinary((d) => acf.ptyBinary(d));
function showLeft(text) {
  ui.exited = true;
  $('overlay-text').textContent = text;
  $('overlay').hidden = false;
}
// The core's events. Asking for them takes a moment; the terminal is started only once they are
// all in place (see the start, below), so its first bytes and an early end are never missed.
const listening = [
  acf.onPtyData((d) => term.write(d)),
  acf.onPtyExit(() => showLeft('This window left the fleet. The agents keep running.')),
];

async function openFleet() {
  ui.exited = false;
  $('overlay').hidden = true;
  term.reset();
  fit.fit();
  try {
    await acf.ptyStart(term.cols, term.rows);
  } catch (e) {
    showLeft(`The terminal could not start: ${e}`);
  }
  term.focus();
}

// ---- the sidebar ----------------------------------------------------------------------------------
function el(tag, cls, text) {
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text !== undefined) n.textContent = text;
  return n;
}

function toast(text) {
  $('toast').textContent = text || '';
  clearTimeout(ui.toastTimer);
  if (text) ui.toastTimer = setTimeout(() => { $('toast').textContent = ''; }, TOAST_MS);
}

async function act(name, paneId) {
  const r = await acf.action(name, paneId);
  toast(r.text.split('\n').slice(0, 2).join(' · '));
  await tick();
}

async function goTo(windowId, paneId) {
  const r = await acf.select(windowId, paneId);
  if (!r.ok) toast(r.text);
  term.focus();
  tick();
}

function agentRow(tab, p, client) {
  const current = client && client.paneId === p.paneId;
  const row = el('button', `agent ${p.isAgent ? p.state : 'plain'}${current ? ' current' : ''}`);
  row.title = `${p.agent ? '@' + p.agent : p.paneId}: ${p.isAgent ? STATE_WORDS[p.state] : 'a terminal'}`;
  row.append(el('span', 'dot'));
  const text = el('span', 'text');
  const line1 = el('span', 'line1');
  if (p.agent) line1.append(el('span', 'who', `@${p.agent}`));
  line1.append(el('span', 'title', p.isAgent ? (p.title || STATE_WORDS[p.state]) : 'terminal'));
  text.append(line1);
  if (p.isAgent) text.append(el('span', 'line2', p.state === 'asleep' ? 'asleep: its memory is free' : p.header));
  const tools = el('span', 'tools');
  if (p.isAgent) {
    const nap = el('span', '', p.state === 'asleep' ? 'wake' : 'sleep');
    nap.title = p.state === 'asleep' ? 'Wake it on its own chat' : 'Put it to sleep: memory freed, chat kept';
    nap.onclick = (e) => { e.stopPropagation(); act(p.state === 'asleep' ? 'wake' : 'sleep', p.paneId); };
    tools.append(nap);
  }
  row.append(text, tools);
  row.onclick = () => goTo(tab.windowId, p.paneId);
  return row;
}

function tabGroup(tab, client) {
  const agentsHere = tab.panes.filter((p) => p.isAgent);
  const open = !ui.collapsed.has(tab.windowId);
  const group = el('section', `tab${client && client.windowId === tab.windowId ? ' current' : ''}`);
  const head = el('button', 'tab-head');
  const chev = el('span', 'chev', open ? '▾' : '▸');
  head.append(chev, el('span', 'name', tab.name), el('span', 'n', String(agentsHere.length)));
  chev.onclick = (e) => {                       // the arrow folds the tab; its name brings it in front
    e.stopPropagation();
    if (open) ui.collapsed.add(tab.windowId); else ui.collapsed.delete(tab.windowId);
    render(ui.state);
  };
  const front = tab.panes.find((p) => p.active) || tab.panes[0];
  head.onclick = () => { if (front) goTo(tab.windowId, front.paneId); };
  group.append(head);
  if (open) for (const p of tab.panes) group.append(agentRow(tab, p, client));
  return group;
}

function crumb(state) {
  const c = $('crumb');
  c.replaceChildren();
  const tab = state.client && state.tree.find((t) => t.windowId === state.client.windowId);
  const pane = tab && tab.panes.find((p) => p.paneId === state.client.paneId);
  if (!tab) { c.textContent = state.up ? 'Agentic CLI Fleet' : 'The fleet is not running'; return; }
  c.append(el('b', '', tab.name));
  if (pane) c.append(document.createTextNode(`  ›  ${pane.agent ? '@' + pane.agent : 'terminal'}  ·  ${STATE_WORDS[pane.state]}`));
}

function drawTree(state) {
  // Rebuilt only when what it shows changed: a look every 2 seconds must not take a row away from
  // under the mouse (a click on its sleep or wake would be lost) or from the keyboard.
  const shown = JSON.stringify([state.up, state.tree, state.client, [...ui.collapsed]]);
  if (shown === ui.drawn) return;
  ui.drawn = shown;
  const tree = $('tree');
  const keep = tree.scrollTop;
  tree.replaceChildren();
  if (!state.up) tree.append(el('div', 'note', 'The fleet is not running yet. It starts in the window on the right.'));
  for (const tab of state.tree) tree.append(tabGroup(tab, state.client));
  tree.scrollTop = keep;
}

function render(state) {
  if (!state) return;
  drawTree(state);
  const n = state.counts;
  $('counts').textContent = `${n.working} working · ${n.waiting} waiting · ${n.unseen + n.done + n.idle} at rest · ${n.asleep} asleep`;
  $('mem').textContent = state.mem;
  crumb(state);
}

async function tick() {
  // One look at a time: a slow fleet must not have the next looks pile up behind it.
  if (document.hidden || ui.ticking) return;
  ui.ticking = true;
  try {
    ui.state = await acf.state();
    render(ui.state);
  } catch (e) {
    toast(`could not read the fleet: ${e}`);
  } finally {
    ui.ticking = false;
  }
}

// ---- reports and menus ----------------------------------------------------------------------------
async function showReport(name) {
  $('report-title').textContent = name.charAt(0).toUpperCase() + name.slice(1);
  $('report-text').textContent = 'asking the fleet…';
  if (!$('report').open) $('report').showModal();
  const r = await acf.report(name);
  $('report-text').textContent = r.text;
}

function zoom(step) {
  const size = step === 0 ? FONT_NORMAL : Math.max(FONT_MIN, Math.min(FONT_MAX, term.options.fontSize + step));
  term.options.fontSize = size;
  refit();
}

const currentPane = () => (ui.state && ui.state.client ? ui.state.client.paneId : '');

function needPane(fn) {
  const pane = currentPane();
  if (pane) fn(pane); else toast('no split of the fleet is in front yet');
}

async function addProject() {
  const r = await acf.addProject();
  if (r.text) toast(r.text.split('\n')[0]);
  tick();
}

const MENU = {
  newChat: () => needPane((p) => act('newChat', p)),
  sleep: () => needPane((p) => act('sleep', p)),
  sleepAll: () => act('sleepAll', ''),
  addProject,
  toggleSidebar: () => { document.body.classList.toggle('no-sidebar'); refit(); },
  zoomIn: () => zoom(1), zoomOut: () => zoom(-1), zoomReset: () => zoom(0),
};

function runMenu(name) {
  if (name.startsWith('report:')) showReport(name.slice(7));
  else if (MENU[name]) MENU[name]();
}
listening.push(acf.onMenu(runMenu));

// Outside macOS the window has no menu bar (it would take the Alt key, the fleet's key), so the
// page takes the menu's shortcuts itself. On a Mac the menu bar has them.
const SHORTCUTS = { KeyN: 'newChat', KeyO: 'addProject', KeyB: 'toggleSidebar' };
const ZOOM_KEYS = { Equal: 'zoomIn', Minus: 'zoomOut', Digit0: 'zoomReset' };
function copySelection() {
  const text = term.getSelection();
  if (text) navigator.clipboard.writeText(text).catch((e) => toast(`could not copy: ${e}`));
}
function appShortcut(e) {
  if (IS_MAC || !e.ctrlKey || e.altKey || e.metaKey) return false;
  // Ctrl+Shift+C is Copy, as in every terminal. Left to xterm.js it would go out as Ctrl+C and
  // interrupt the agent; so it is taken here even when nothing is selected.
  const copy = e.shiftKey && e.code === 'KeyC';
  const name = e.shiftKey ? SHORTCUTS[e.code] : ZOOM_KEYS[e.code];
  if (!copy && !name) return false;
  e.preventDefault();
  if (copy) copySelection(); else runMenu(name);
  return true;
}
document.addEventListener('keydown', (e) => { if (!e.target.closest('.xterm')) appShortcut(e); });
$('btn-new').onclick = MENU.newChat;
$('btn-project').onclick = MENU.addProject;
$('btn-sleep-all').onclick = MENU.sleepAll;
$('btn-more').onclick = () => acf.fleetMenu();
$('btn-reconnect').onclick = () => openFleet().then(tick);
$('report-close').onclick = () => { $('report').close(); term.focus(); };
for (const b of document.querySelectorAll('[data-report]')) b.onclick = () => showReport(b.dataset.report);

// What the window shows, for the tests (the core's --dump, in a program built with the
// test-hooks feature): never used by the app itself.
window.acfDump = () => {
  const lines = [];
  for (let i = 0; i < term.rows; i += 1) {
    const line = term.buffer.active.getLine(term.buffer.active.viewportY + i);
    lines.push(line ? line.translateToString(true) : '');
  }
  return {
    cols: term.cols, rows: term.rows, lines, exited: ui.exited,
    crumb: $('crumb').textContent, counts: $('counts').textContent, mem: $('mem').textContent,
    report: $('report-text').textContent, left: !$('overlay').hidden, sidebarRows: document.querySelectorAll('.agent').length,
    state: ui.state, seen: window.acfSeen || null,
  };
};

// ---- start ----------------------------------------------------------------------------------------
let resizeTimer = 0;
new ResizeObserver(() => {
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(refit, 60);
}).observe($('term-wrap'));

document.fonts.ready.then(async () => {
  term.open($('term'));
  try {
    await Promise.all(listening);
  } catch (e) {
    showLeft(`The app could not listen to its core: ${e}`);
    return;
  }
  await openFleet();
  tick();
  setInterval(tick, POLL_MS);
});
