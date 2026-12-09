// Tests for bridge.js: the fold, the answer and pick helpers, the escaper and the live bridge's polling.
// Run from tools/control-panel/web: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { esc, emptyState, fold, foldAll, answerValue, nextPick, retryDelay, createBridge } = require('../bridge.js');

const foldEvents = (...events) => foldAll(events);

// ---- esc ----

test('esc turns hostile markup into inert text', () => {
  assert.equal(esc('<img src=x onerror=alert(1)>'), '&lt;img src=x onerror=alert(1)&gt;');
  assert.equal(esc('"><script>alert(1)</script>'), '&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;');
  assert.equal(esc("' onmouseover='x"), '&#39; onmouseover=&#39;x');
  assert.equal(esc('a & b'), 'a &amp; b');
});

test('esc prints nothing for null and undefined, and strings for the rest', () => {
  assert.equal(esc(null), '');
  assert.equal(esc(undefined), '');
  assert.equal(esc(0), '0');
  assert.equal(esc(false), 'false');
  assert.equal(esc({ toString: () => '<b>' }), '&lt;b&gt;');
});

// ---- fold: one test per event type ----

test('hello sets the session', () => {
  const s = foldEvents({ type: 'hello', machine: 'm1', harness: 'alpha', harnessVersion: '2', flow: 'panel' });
  assert.equal(s.hello.machine, 'm1');
  assert.equal(s.hello.flow, 'panel');
  assert.equal(s.hello.seq, 0);
});

test('a new hello starts a new flow but keeps panels, left for you and open questions', () => {
  const s = foldEvents(
    { type: 'hello', flow: 'panel' },
    { type: 'panel', area: 'skills', title: 'Skills', items: [] },
    { type: 'leftForYou', items: [{ what: 'Bind keys' }] },
    { type: 'question', id: 'q1', area: 'rules', prompt: 'Go?' },
    { type: 'step', id: 's1', area: 'skills', title: 'Link', status: 'done' },
    { type: 'log', area: 'skills', level: 'info', text: 'linked' },
    { type: 'done', summary: 'ok', checks: [], ok: true },
    { type: 'instruction', area: 'skills', text: 'go', keep: [], run: true },
    { type: 'hello', flow: 'doctor' },
  );
  assert.equal(s.hello.flow, 'doctor');
  assert.deepEqual(Object.keys(s.panels), ['skills']);
  assert.equal(s.leftForYou.length, 1);
  assert.equal(s.questions.length, 1);
  assert.deepEqual([s.steps, s.logs, s.instructions, s.done], [[], [], [], null]);
});

test('settings keep options and multi, and replace the list', () => {
  const s = foldEvents(
    { type: 'settings', items: [{ key: 'A', value: '1' }, { key: 'B', value: '2' }] },
    { type: 'settings', items: [{
      key: 'HARNESSES', label: 'Harnesses', value: 'alpha beta', multi: true, editable: true,
      options: [{ value: 'alpha', label: 'Alpha' }, { value: 'beta', label: 'Beta' }, { value: 'gamma', label: 'Gamma', disabled: true }],
    }] },
  );
  assert.equal(s.settings.length, 1);
  assert.equal(s.settings[0].multi, true);
  assert.deepEqual(s.settings[0].options.map((o) => o.value), ['alpha', 'beta', 'gamma']);
  assert.equal(s.settings[0].options[2].disabled, true);
});

test('settings with merge update only those keys', () => {
  const s = foldEvents(
    { type: 'settings', items: [{ key: 'A', value: '1', source: 'found' }, { key: 'B', value: '2' }] },
    { type: 'settings', merge: true, items: [{ key: 'A', value: '9', source: 'you' }, { key: 'C', value: '3' }] },
  );
  assert.deepEqual(s.settings.map((x) => `${x.key}=${x.value}`), ['A=9', 'B=2', 'C=3']);
  assert.equal(s.settings[0].source, 'you');
});

test('crawl is kept as sent', () => {
  const s = foldEvents({ type: 'crawl', deletes: [{ path: '~/old' }], keeps: [], backup: { path: '~/b', size: '1M' } });
  assert.equal(s.crawl.deletes[0].path, '~/old');
});

test('a question opens, and the same id asked again replaces it', () => {
  const s = foldEvents(
    { type: 'question', id: 'q1', prompt: 'First?' },
    { type: 'question', id: 'q2', prompt: 'Other?' },
    { type: 'question', id: 'q1', prompt: 'Again?' },
  );
  assert.deepEqual(s.questions.map((q) => `${q.id}:${q.prompt}`), ['q2:Other?', 'q1:Again?']);
});

test('an answer closes its question and keeps its note', () => {
  const s = foldEvents(
    { type: 'question', id: 'q1', prompt: 'Rule scope?' },
    { type: 'answer', id: 'q1', value: 'every machine', note: 'teammates lost work' },
  );
  assert.deepEqual(s.questions, []);
  assert.equal(s.answers.q1, 'every machine');
  assert.equal(s.notes.q1, 'teammates lost work');
});

test('an answer without a note leaves the notes alone', () => {
  const s = foldEvents({ type: 'question', id: 'q1' }, { type: 'answer', id: 'q1', value: 'yes' });
  assert.deepEqual(s.notes, {});
});

test('a multi answer with an Other value folds as an array', () => {
  const s = foldEvents(
    { type: 'question', id: 'carry', kind: 'multi' },
    { type: 'answer', id: 'carry', value: ['branches', 'Run the tests first'] },
  );
  assert.deepEqual(s.answers.carry, ['branches', 'Run the tests first']);
});

test('steps arrive partial and merge by id', () => {
  const s = foldEvents(
    { type: 'step', id: '1', area: 'rules', title: 'Copy rules', status: 'running' },
    { type: 'step', id: '1', status: 'done', check: [{ part: 'diff', result: 'pass', output: '' }] },
  );
  assert.equal(s.steps.length, 1);
  assert.equal(s.steps[0].title, 'Copy rules');
  assert.equal(s.steps[0].status, 'done');
  assert.equal(s.steps[0].check[0].result, 'pass');
});

test('logs, diffs and errors append with their seq', () => {
  const s = foldEvents(
    { type: 'log', level: 'info', text: 'a' },
    { type: 'diff', title: 'd', upstream: true, items: [{ path: 'p', area: 'rules', change: 'modify' }] },
    { type: 'error', step: '5', area: 'hooks', message: 'boom', fix: 'retry' },
    { type: 'log', level: 'warn', text: 'b' },
  );
  assert.deepEqual(s.logs.map((l) => `${l.seq}:${l.text}`), ['0:a', '3:b']);
  assert.equal(s.diffs[0].upstream, true);
  assert.equal(s.errors[0].message, 'boom');
});

test('leftForYou adds items and the same what replaces the older one', () => {
  const s = foldEvents(
    { type: 'leftForYou', items: [{ what: 'Quit', done: false }, { what: 'Bind keys' }] },
    { type: 'leftForYou', items: [{ what: 'Quit', done: true }] },
  );
  assert.deepEqual(s.leftForYou.map((i) => `${i.what}:${!!i.done}`), ['Quit:true', 'Bind keys:false']);
});

test('done is kept as sent', () => {
  const s = foldEvents({ type: 'done', summary: 'Installed', checks: [{ name: 'rules', ok: true }], ok: null });
  assert.equal(s.done.summary, 'Installed');
  assert.equal(s.done.ok, null);
});

test('panel creates, then replaces that area whole', () => {
  const s = foldEvents(
    { type: 'panel', area: 'skills', title: 'Skills', status: 'idle', items: [{ id: 'a' }, { id: 'b' }] },
    { type: 'panel', area: 'rules', title: 'Rules', items: [] },
    { type: 'panel', area: 'skills', title: 'Skills', status: 'ok', items: [{ id: 'c' }] },
  );
  assert.deepEqual(Object.keys(s.panels).sort(), ['rules', 'skills']);
  assert.equal(s.panels.skills.status, 'ok');
  assert.deepEqual(s.panels.skills.items.map((i) => i.id), ['c']);
  assert.equal(s.panels.skills.seq, 2);
});

test('instruction appends, run and note alike', () => {
  const s = foldEvents(
    { type: 'instruction', area: 'skills', text: 'relink', keep: ['x'], run: true },
    { type: 'instruction', area: 'machine', text: 'leave beta running', keep: [], run: false },
  );
  assert.deepEqual(s.instructions.map((i) => `${i.area}:${i.run}`), ['skills:true', 'machine:false']);
});

test('unknown types and junk leave the state alone', () => {
  const before = emptyState();
  assert.deepEqual(fold(before, { type: 'nope' }), before);
  assert.deepEqual(fold(before, null), before);
  assert.deepEqual(fold(before, 'text'), before);
});

test('events with missing lists fold without throwing', () => {
  const s = foldEvents(
    { type: 'settings' },
    { type: 'leftForYou' },
    { type: 'panel', area: 'skills' },
    { type: 'diff', title: 'd' },
  );
  assert.deepEqual(s.settings, []);
  assert.deepEqual(s.leftForYou, []);
  assert.deepEqual(s.panels.skills.items, []);
  assert.deepEqual(s.diffs[0].items, []);
});

test('a panel with no area is dropped', () => {
  assert.deepEqual(foldEvents({ type: 'panel', title: 'x' }).panels, {});
});

test('fold never mutates the state it is given', () => {
  const before = foldEvents({ type: 'panel', area: 'skills', items: [] });
  const frozen = JSON.stringify(before);
  fold(before, { type: 'panel', area: 'skills', items: [{ id: 'z' }] });
  fold(before, { type: 'log', text: 'x' });
  assert.equal(JSON.stringify(before), frozen);
});

// ---- picks and answers ----

test('answerValue: a single pick, or Other text in its place', () => {
  assert.equal(answerValue({ kind: 'choice', picked: 'install', other: '' }), 'install');
  assert.equal(answerValue({ kind: 'choice', picked: 'install', other: 'keep ~/old then install' }), 'keep ~/old then install');
  assert.equal(answerValue({ kind: 'confirm', picked: 'yes', other: '  ' }), 'yes');
  assert.equal(answerValue({ kind: 'text', picked: 'typed answer', other: '' }), 'typed answer');
});

test('answerValue: a multi pick adds Other text to the ticked ones, once', () => {
  assert.deepEqual(answerValue({ kind: 'multi', picked: ['branches'], other: 'Run the tests' }), ['branches', 'Run the tests']);
  assert.deepEqual(answerValue({ kind: 'multi', picked: ['branches'], other: 'branches' }), ['branches']);
  assert.deepEqual(answerValue({ kind: 'multi', picked: undefined, other: '' }), []);
});

test('nextPick: a single value replaces, a multi value toggles, Other adds', () => {
  assert.deepEqual(nextPick(['a'], 'b', { multi: false, toggle: true }), ['b']);
  assert.deepEqual(nextPick(['a', 'b'], 'b', { multi: true, toggle: true }), ['a']);
  assert.deepEqual(nextPick(['a'], 'b', { multi: true, toggle: true }), ['a', 'b']);
  assert.deepEqual(nextPick(['a', 'b'], 'b', { multi: true, toggle: false }), ['a', 'b']);
  assert.deepEqual(nextPick(['a'], 'zed', { multi: true, toggle: false }), ['a', 'zed']);
});

// ---- backoff ----

test('retryDelay backs off from 0.5s to 5s', () => {
  const delays = [];
  let delay = 0;
  for (let i = 0; i < 7; i += 1) { delay = retryDelay(delay); delays.push(delay); }
  assert.deepEqual(delays, [500, 1000, 2000, 4000, 5000, 5000, 5000]);
});

// ---- the live bridge, with a fake fetch and clock ----

const fakeHostTransport = ({ polls = [], answers = [], instructions = [] } = {}) => {
  const calls = [];
  const timers = [];
  const nextOr = (queue, fallback) => {
    if (queue.length === 0) return fallback();
    const item = queue.shift();
    if (item instanceof Error) throw item;
    return item;
  };
  const hostBridge = {
    pollEvents: async (after, flow) => {
      calls.push({ kind: 'poll', after, flow });
      return nextOr(polls, () => new Promise(() => {}));
    },
    sendAnswer: async (body) => {
      calls.push({ kind: 'answer', body });
      return nextOr(answers, () => ({ ok: true }));
    },
    sendInstruction: async (body) => {
      calls.push({ kind: 'instruction', body });
      return nextOr(instructions, () => ({ ok: true }));
    },
  };
  const setTimer = (fn, ms) => { timers.push({ fn, ms }); };
  const flush = () => new Promise((resolve) => setImmediate(resolve));
  const tick = async () => { const t = timers.shift(); if (t) t.fn(); await flush(); await flush(); return t; };
  return { calls, timers, hostBridge, setTimer, tick, flush };
};

const statusLog = () => { const seen = []; return { seen, onStatus: (s) => seen.push(s) }; };

test('the bridge polls the host bridge and folds what arrives', async () => {
  const t = fakeHostTransport({
    polls: [{ events: [{ type: 'hello', flow: 'panel' }, { type: 'panel', area: 'skills', items: [] }], next: 2 }],
  });
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: () => {} });
  bridge.start();
  await t.flush(); await t.flush();
  assert.deepEqual(t.calls[0], { kind: 'poll', after: 0, flow: 'panel' });
  assert.equal(bridge.state().hello.flow, 'panel');
  assert.ok(bridge.state().panels.skills);
  const timer = await t.tick();
  assert.equal(timer.ms, 500);
  assert.deepEqual(t.calls[1], { kind: 'poll', after: 2, flow: 'panel' });
});

test('a 403 error ends the session and stops polling', async () => {
  const forbidden = Object.assign(new Error('forbidden'), { status: 403 });
  const t = fakeHostTransport({ polls: [forbidden] });
  const s = statusLog();
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: s.onStatus });
  bridge.start();
  await t.flush(); await t.flush();
  assert.deepEqual(s.seen, ['ended']);
  assert.equal(t.timers.length, 0);
});

test('an unreachable host shows disconnected, backs off, and recovers by itself', async () => {
  const down = new TypeError('host unreachable');
  const t = fakeHostTransport({
    polls: [down, down, down, { events: [{ type: 'log', text: 'back' }], next: 1 }],
  });
  const s = statusLog();
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: s.onStatus });
  bridge.start();
  await t.flush(); await t.flush();
  const waits = [];
  for (let i = 0; i < 3; i += 1) waits.push((await t.tick()).ms);
  assert.deepEqual(waits, [500, 1000, 2000]);
  assert.deepEqual(s.seen, ['disconnected', 'live']);
  assert.equal(bridge.state().logs[0].text, 'back');
  assert.equal(t.timers[0].ms, 500);
});

test('answer sends the answer payload with the note via hostBridge', async () => {
  const t = fakeHostTransport({
    polls: [{ events: [{ type: 'question', id: 'q1', prompt: 'Go?' }], next: 1 }],
    answers: [{ ok: true }],
  });
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: () => {} });
  bridge.start();
  await t.flush(); await t.flush();
  bridge.answer('q1', 'yes', 'because');
  await t.flush();
  assert.deepEqual(t.calls[1], {
    kind: 'answer',
    body: { type: 'answer', id: 'q1', value: 'yes', note: 'because' },
  });
});

test('answer to a question that is not open sends nothing', async () => {
  const t = fakeHostTransport({ polls: [{ events: [], next: 0 }] });
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: () => {} });
  bridge.start();
  await t.flush(); await t.flush();
  bridge.answer('nope', 'yes');
  await t.flush();
  assert.equal(t.calls.length, 1);
});

test('instruct sends Run as run true and a note as run false', async () => {
  const t = fakeHostTransport({ instructions: [{ ok: true }, { ok: true }] });
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: () => {} });
  bridge.instruct('skills', 'Relink', ['old-deploy']);
  bridge.instruct('machine', 'Leave beta running', [], false);
  await t.flush();
  assert.deepEqual(t.calls.map((c) => c.kind), ['instruction', 'instruction']);
  assert.deepEqual(t.calls[0].body, { type: 'instruction', area: 'skills', text: 'Relink', keep: ['old-deploy'], run: true });
  assert.equal(t.calls[1].body.run, false);
});

test('a post the host refuses with 403 ends the session', async () => {
  const forbidden = Object.assign(new Error('forbidden'), { status: 403 });
  const t = fakeHostTransport({ instructions: [forbidden] });
  const s = statusLog();
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: s.onStatus });
  bridge.instruct('skills', 'Relink');
  await t.flush(); await t.flush();
  assert.deepEqual(s.seen, ['ended']);
});

test('a post that cannot reach the host retries until it lands', async () => {
  const t = fakeHostTransport({ instructions: [new TypeError('host down'), { ok: true }] });
  const s = statusLog();
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: s.onStatus });
  bridge.instruct('skills', 'Relink');
  await t.flush(); await t.flush();
  assert.deepEqual(s.seen, ['disconnected']);
  assert.equal((await t.tick()).ms, 500);
  assert.equal(t.calls.length, 2);
  assert.equal(t.calls[1].kind, 'instruction');
});

test('missing hostBridge reports disconnected without attempting retired HTTP polling', async () => {
  const s = statusLog();
  const timers = [];
  const bridge = createBridge({ flow: 'panel', hostBridge: null, setTimer: (fn, ms) => timers.push({ fn, ms }), onStatus: s.onStatus });
  assert.equal(bridge.mode, 'owo-ui');
  bridge.start();
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(s.seen, ['disconnected']);
  assert.equal(timers.length, 0);
});

test('a subscriber that throws does not stop the others', async () => {
  const t = fakeHostTransport({ polls: [{ events: [{ type: 'log', text: 'a' }], next: 1 }] });
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: () => {} });
  const seen = [];
  const quiet = console.error;
  console.error = () => {};
  try {
    bridge.subscribe(() => { throw new Error('view bug'); });
    bridge.subscribe((e) => seen.push(e.text));
    bridge.start();
    await t.flush(); await t.flush();
  } finally { console.error = quiet; }
  assert.deepEqual(seen, ['a']);
});

test('a stopped bridge folds nothing more and polls no more', async () => {
  const t = fakeHostTransport({ polls: [{ events: [{ type: 'log', text: 'late' }], next: 1 }] });
  const bridge = createBridge({ flow: 'panel', hostBridge: t.hostBridge, setTimer: t.setTimer, onStatus: () => {} });
  bridge.start();
  bridge.stop();
  await t.flush(); await t.flush();
  assert.deepEqual(bridge.state().logs, []);
  assert.equal(t.timers.length, 0);
});

// ---- master owo ui host bridge ----

test('hostBridge mode mounts without standalone HTTP token and routes theme.set events', async () => {
  const { createOwoUiTransport, detectOwoUiHost } = require('../bridge.js');
  const calls = [];
  const owoUi = {
    transport: () => 'owo-ui',
    call: async (endpoint, body) => {
      calls.push({ endpoint, body });
      if (body.command === 'harness.panel_events') {
        return {
          output: {
            events: [
              { type: 'hello', flow: 'panel' },
              { type: 'theme.set', preset: 'slate_light', follow_system: false },
              { type: 'question', id: 'q1', prompt: 'Proceed?' },
            ],
            next: 3,
          },
        };
      }
      return { ok: true };
    },
  };
  assert.equal(detectOwoUiHost({ OwOUI: owoUi }), owoUi);
  assert.equal(detectOwoUiHost({ OwOUI: { transport: () => 'offline', call: () => {} } }), null);

  const timers = [];
  const themes = [];
  const statuses = [];
  const bridge = createBridge({
    flow: 'panel',
    hostBridge: createOwoUiTransport(owoUi),
    onStatus: (s) => statuses.push(s),
    onTheme: (ev) => themes.push(ev),
    setTimer: (fn, ms) => timers.push({ fn, ms }),
  });
  assert.equal(bridge.mode, 'owo-ui');
  bridge.start();
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));

  assert.equal(calls[0].endpoint, '/api/console/invoke');
  assert.equal(calls[0].body.command, 'harness.panel_events');
  assert.equal(bridge.state().hello.flow, 'panel');
  assert.deepEqual(themes, [{ type: 'theme.set', preset: 'slate_light', follow_system: false }]);

  bridge.answer('q1', 'yes');
  bridge.instruct('skills', 'Sync');
  await new Promise((r) => setImmediate(r));
  assert.equal(calls[1].body.command, 'harness.panel_answer');
  assert.equal(calls[2].body.command, 'harness.panel_instruction');
  assert.deepEqual(statuses, []);
  bridge.stop();
});
