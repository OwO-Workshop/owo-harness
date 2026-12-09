// The one interface the views use. Polls the control-panel server for events and folds them into a state,
// and posts the human's answers and instructions back. Every request carries the session token.
// The fold and its helpers are pure; the bridge is the only part that talks to the network.
// Loaded as a plain script in the page (window.cp) and as a CommonJS module by the tests.
(function () {
  const POLL_MS = 500;
  const MAX_RETRY_MS = 5000;
  const TOKEN_HEADER = 'X-Control-Panel-Token';

  // Every value from an event goes through this before it touches innerHTML: agent text is untrusted.
  const esc = (value) => String(value == null ? '' : value)
    .replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  const list = (value) => (Array.isArray(value) ? value : []);

  const emptyState = () => ({
    hello: null, settings: [], crawl: null, steps: [], questions: [], answers: {}, notes: {},
    logs: [], diffs: [], errors: [], leftForYou: [], done: null, panels: {}, instructions: [],
  });

  const replaceOrAppend = (items, item, same) =>
    (items.some((x) => same(x, item)) ? items.map((x) => (same(x, item) ? { ...x, ...item } : x)) : [...items, item]);

  // One event into the state. Every folded item carries `seq`, its place in the stream, so a view can tell
  // what came after an instruction. A new `hello` starts a new flow: what the machine is (panels, Left for you)
  // and what's still being asked carry over; the last flow's steps, logs and verdict don't.
  const fold = (state, event) => {
    if (!event || typeof event !== 'object') return state;
    switch (event.type) {
      case 'hello': return {
        ...emptyState(),
        panels: state.panels, leftForYou: state.leftForYou, questions: state.questions, answers: state.answers, notes: state.notes,
        hello: event,
      };
      case 'settings': return {
        ...state,
        settings: event.merge
          ? list(event.items).reduce((items, item) => replaceOrAppend(items, item, (a, b) => a.key === b.key), state.settings)
          : list(event.items),
      };
      case 'crawl': return { ...state, crawl: { ...event, deletes: list(event.deletes), keeps: list(event.keeps) } };
      case 'question': return { ...state, questions: [...state.questions.filter((q) => q.id !== event.id), { ...event, options: list(event.options) }] };
      case 'answer': return {
        ...state,
        questions: state.questions.filter((q) => q.id !== event.id),
        answers: { ...state.answers, [event.id]: event.value },
        notes: event.note ? { ...state.notes, [event.id]: event.note } : state.notes,
      };
      case 'step': return { ...state, steps: replaceOrAppend(state.steps, event, (a, b) => a.id === b.id) };
      case 'log': return { ...state, logs: [...state.logs, event] };
      case 'diff': return { ...state, diffs: [...state.diffs, { ...event, items: list(event.items) }] };
      case 'error': return { ...state, errors: [...state.errors, event] };
      case 'leftForYou': return {
        ...state,
        leftForYou: list(event.items).reduce((items, item) => replaceOrAppend(items, item, (a, b) => a.what === b.what), state.leftForYou),
      };
      case 'done': return { ...state, done: { ...event, checks: list(event.checks) } };
      case 'panel':
        if (typeof event.area !== 'string' || !event.area) return state;
        return { ...state, panels: { ...state.panels, [event.area]: { ...event, items: list(event.items) } } };
      case 'instruction': return { ...state, instructions: [...state.instructions, event] };
      default: return state;
    }
  };

  const withSeq = (event, seq) => (event && typeof event === 'object' ? { ...event, seq } : event);
  const foldAll = (events) => events.reduce((state, event, seq) => fold(state, withSeq(event, seq)), emptyState());

  // A question's answer: the pick, or Other's text in its place; for multi, Other's text joins the ticked ones.
  const answerValue = ({ kind, picked, other }) => {
    const typed = String(other || '').trim();
    if (kind === 'multi') return [...new Set([...list(picked), ...(typed ? [typed] : [])])];
    return typed || picked;
  };

  // A setting or panel value after a pick: single replaces; multi toggles a chip (toggle) or adds Other's text.
  const nextPick = (values, picked, { multi, toggle }) => {
    if (!multi) return [picked];
    if (toggle && values.includes(picked)) return values.filter((v) => v !== picked);
    return [...new Set([...values, picked])];
  };

  const retryDelay = (previous) => (previous ? Math.min(previous * 2, MAX_RETRY_MS) : POLL_MS);

  const detectOwoUiHost = (win) => {
    if (!win || !win.OwOUI || typeof win.OwOUI.call !== 'function') return null;
    if (typeof win.OwOUI.transport === 'function' && win.OwOUI.transport() === 'offline') return null;
    return win.OwOUI;
  };

  // shortcut: harness.panel_* RPC handlers activate once owo-control mounts external bundle_dir panels.
  // Adapts the master `owo ui` shell's `window.OwOUI` host bridge so the panel never assumes a
  // standalone 127.0.0.1 `control-panel serve` HTTP daemon.
  const createOwoUiTransport = (owoUi) => ({
    pollEvents: async (after, flow) => {
      const res = await owoUi.call('/api/console/invoke', {
        command: 'harness.panel_events',
        arguments: { after, flow },
      });
      return res && res.output ? res.output : res;
    },
    sendAnswer: (body) => owoUi.call('/api/console/invoke', {
      command: 'harness.panel_answer',
      arguments: body,
    }),
    sendInstruction: (body) => owoUi.call('/api/console/invoke', {
      command: 'harness.panel_instruction',
      arguments: body,
    }),
  });

  // status: 'live', 'disconnected' (the host is unreachable; retrying) or 'ended' (403: the session ended).
  const createBridge = ({
    flow,
    token,
    hostBridge = null,
    onStatus,
    onTheme = null,
    fetchFn = (...args) => fetch(...args),
    setTimer = (fn, ms) => setTimeout(fn, ms),
  }) => {
    const events = [];
    const subscribers = [];
    let folded = emptyState();
    let stopped = false;
    let status = 'live';
    const mode = hostBridge ? 'owo-ui' : 'http';

    const setStatus = (next) => {
      if (next === status || status === 'ended') return;
      status = next;
      onStatus(next);
    };

    const deliver = (fn, event) => {
      try { fn(event); } catch (err) { console.error('a view failed on an event', event, err); }
    };

    const emit = (event) => {
      if (stopped) return;
      if (event && event.type === 'theme.set' && typeof onTheme === 'function') {
        deliver(onTheme, event);
      }
      const seq = events.length;
      events.push(event);
      folded = fold(folded, withSeq(event, seq));
      subscribers.slice().forEach((fn) => deliver(fn, event));
    };

    const request = (path, init = {}) => fetchFn(path, { ...init, headers: { ...(init.headers || {}), [TOKEN_HEADER]: token } });

    const poll = async (after, delay) => {
      if (stopped) return;
      let next = after;
      let backoff = 0;
      try {
        let body;
        if (hostBridge) {
          body = await hostBridge.pollEvents(after, flow);
        } else {
          const response = await request(`/events?after=${after}`);
          if (response.status === 403) { setStatus('ended'); return; }
          if (!response.ok) throw new Error(`/events answered ${response.status}`);
          body = await response.json();
        }
        if (!body || !Array.isArray(body.events) || !Number.isInteger(body.next)) {
          throw new Error('/events sent a body without events and next');
        }
        if (stopped) return;
        setStatus('live');
        body.events.forEach(emit);
        next = body.next;
      } catch (err) {
        console.warn('poll failed, retrying', err);
        setStatus('disconnected');
        backoff = retryDelay(delay);
      }
      if (!stopped) setTimer(() => poll(next, backoff), backoff || POLL_MS);
    };

    // Posts until the host takes it: a network failure retries with backoff, a 403 ends the session,
    // any other refusal is logged (the body was bad, which only a bug here can cause).
    const post = async (path, body, delay = 0, hostSend = null) => {
      if (stopped) return;
      try {
        if (hostBridge && hostSend) {
          await hostSend(body);
          return;
        }
        const response = await request(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
        if (response.status === 403) { setStatus('ended'); return; }
        if (!response.ok) { console.error(`${path} refused with ${response.status}`, body); return; }
      } catch (err) {
        if (stopped) return;
        console.warn(`${path} failed, retrying`, err);
        setStatus('disconnected');
        const wait = retryDelay(delay);
        if (!stopped) setTimer(() => post(path, body, wait, hostSend), wait);
      }
    };

    const answer = (questionId, value, note) => {
      if (!folded.questions.some((q) => q.id === questionId)) return;
      const body = { type: 'answer', id: questionId, value, ...(note ? { note } : {}) };
      post(`/answer?id=${encodeURIComponent(questionId)}`, body, 0, hostBridge ? hostBridge.sendAnswer : null);
    };

    // Run sends run true; a note (a stepper screen's Notes box) sends run false: the agent takes it on board.
    const instruct = (area, text, keep = [], run = true) => {
      const body = { type: 'instruction', area, text, keep, run };
      post('/instruction', body, 0, hostBridge ? hostBridge.sendInstruction : null);
    };

    const subscribe = (fn) => {
      events.slice().forEach((event) => deliver(fn, event));
      subscribers.push(fn);
      return () => { const i = subscribers.indexOf(fn); if (i !== -1) subscribers.splice(i, 1); };
    };

    return {
      flow,
      mode,
      subscribe,
      answer,
      instruct,
      state: () => folded,
      start: () => poll(0, 0),
      stop: () => { stopped = true; },
    };
  };

  const api = {
    esc, emptyState, fold, foldAll, answerValue, nextPick, retryDelay,
    detectOwoUiHost, createOwoUiTransport, createBridge,
  };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else window.cp = api;
})();
