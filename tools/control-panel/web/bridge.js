// The one interface the views use. Polls the master `owo ui` host bridge for events and folds them into a state,
// and posts the human's answers and instructions back.
// The fold and its helpers are pure; the bridge is the only part that talks to the host.
// Loaded as a plain script in the page (window.cp) and as a CommonJS module by the tests.
(function () {
  const POLL_MS = 500;
  const MAX_RETRY_MS = 5000;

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

  const REDACTED = '[REDACTED]';
  const SENSITIVE_KEY_PARTS = [
    'token', 'secret', 'password', 'passwd', 'credential', 'authorization',
    'api_key', 'apikey', 'access_code', 'clipboard', 'transcript', 'raw_text',
    'characters', 'private_key', 'cookie',
  ];
  const SENSITIVE_VAL_PREFIXES = [
    '-----BE' + 'GIN ', 'gh' + 'p_', 'gh' + 'o_', 'sk-' + 'ant-', 'sk-' + 'proj-',
    'xoxb-', 'xoxp-', 'xoxa-', 'xoxr-', 'xoxs-',
  ];
  const MAX_REDACT_DEPTH = 8;

  const isSensitiveKey = (key) => {
    const lower = String(key).toLowerCase();
    return SENSITIVE_KEY_PARTS.some((part) => lower.includes(part));
  };

  const isSensitiveString = (value) =>
    SENSITIVE_VAL_PREFIXES.some((prefix) => value.includes(prefix)) || /\bbearer\s/i.test(value);

  const redactLogValue = (value, seen = new WeakSet(), depth = 0) => {
    if (typeof value === 'string') {
      return isSensitiveString(value) ? REDACTED : value;
    }
    if (!value || typeof value !== 'object') return value;
    if (depth >= MAX_REDACT_DEPTH || seen.has(value)) return '[TRUNCATED]';
    if (Array.isArray(value)) {
      seen.add(value);
      return value.map((item) => redactLogValue(item, seen, depth + 1));
    }
    return redactLogFields(value, seen, depth + 1);
  };

  const redactLogFields = (fields, seen = new WeakSet(), depth = 0) => {
    if (!fields || typeof fields !== 'object' || Array.isArray(fields)) return {};
    if (depth >= MAX_REDACT_DEPTH || seen.has(fields)) return {};
    seen.add(fields);
    const out = {};
    Object.keys(fields).forEach((k) => {
      out[k] = isSensitiveKey(k) ? REDACTED : redactLogValue(fields[k], seen, depth + 1);
    });
    return out;
  };

  const createOwoLogger = ({
    service = 'harness',
    target = 'harness::web',
    getHost = () => detectOwoUiHost(typeof window !== 'undefined' ? window : null),
    consoleImpl = console,
    debugEnabled = false,
  } = {}) => {
    let debugOn = Boolean(debugEnabled);
    const fallback = (level, event, safeFields) => {
      if (!consoleImpl) return;
      const fn = typeof consoleImpl[level] === 'function' ? consoleImpl[level] : consoleImpl.log;
      if (typeof fn === 'function') fn.call(consoleImpl, `[owo:${service}] ${event}`, safeFields);
    };

    const emit = (level, event, fields = {}, opts = {}) => {
      const norm = String(level || 'info').toLowerCase();
      if ((norm === 'debug' || norm === 'trace') && !debugOn) return false;
      const safeFields = redactLogFields(fields);
      const host = typeof getHost === 'function' ? getHost() : null;
      const shouldIngest = Boolean(host) && (norm === 'warn' || norm === 'error' || ((norm === 'debug' || norm === 'trace') && debugOn));
      if (shouldIngest) {
        const payload = {
          service,
          level: norm,
          target: opts.target || target,
          event: String(event || 'ui.event'),
          fields: safeFields,
        };
        if (opts.sessionId) payload.session_id = String(opts.sessionId);
        if (opts.requestId) payload.request_id = String(opts.requestId);
        try {
          Promise.resolve(host.call('/api/logs/ingest', payload)).catch(() => fallback(norm, event, safeFields));
          return true;
        } catch (_err) {
          fallback(norm, event, safeFields);
          return false;
        }
      }
      fallback(norm, event, safeFields);
      return false;
    };

    return {
      emit,
      debug: (event, fields, opts) => emit('debug', event, fields, opts),
      warn: (event, fields, opts) => emit('warn', event, fields, opts),
      error: (event, fields, opts) => emit('error', event, fields, opts),
      setDebugEnabled: (enabled) => { debugOn = Boolean(enabled); },
    };
  };

  const owoLog = createOwoLogger();

  // status: 'live', 'disconnected' (the host is unreachable; retrying) or 'ended' (403: the session ended).
  const createBridge = ({
    flow,
    hostBridge = null,
    onStatus,
    onTheme = null,
    setTimer = (fn, ms) => setTimeout(fn, ms),
  }) => {
    const events = [];
    const subscribers = [];
    let folded = emptyState();
    let stopped = false;
    let status = 'live';
    const mode = 'owo-ui';

    const setStatus = (next) => {
      if (next === status || status === 'ended') return;
      status = next;
      onStatus(next);
    };

    const deliver = (fn, event) => {
      try { fn(event); } catch (err) {
        owoLog.error('view.event_failed', { event_type: event && event.type, error: String(err && err.message || err) });
      }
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

    const poll = async (after, delay) => {
      if (stopped) return;
      if (!hostBridge) {
        setStatus('disconnected');
        return;
      }
      let next = after;
      let backoff = 0;
      try {
        const body = await hostBridge.pollEvents(after, flow);
        if (!body || !Array.isArray(body.events) || !Number.isInteger(body.next)) {
          throw new Error('host bridge returned a body without events and next');
        }
        if (stopped) return;
        setStatus('live');
        body.events.forEach(emit);
        next = body.next;
      } catch (err) {
        if (err && err.status === 403) {
          setStatus('ended');
          return;
        }
        owoLog.warn('bridge.poll_failed', { error: String(err && err.message || err) });
        setStatus('disconnected');
        backoff = retryDelay(delay);
      }
      if (!stopped) setTimer(() => poll(next, backoff), backoff || POLL_MS);
    };

    // Posts until the host takes it: a transient failure retries with backoff, a 403 ends the session.
    const post = async (label, body, delay = 0, hostSend = null) => {
      if (stopped) return;
      if (!hostBridge || !hostSend) {
        setStatus('disconnected');
        return;
      }
      try {
        await hostSend(body);
      } catch (err) {
        if (stopped) return;
        if (err && err.status === 403) {
          setStatus('ended');
          return;
        }
        owoLog.warn('bridge.post_failed', { label, error: String(err && err.message || err) });
        setStatus('disconnected');
        const wait = retryDelay(delay);
        if (!stopped) setTimer(() => post(label, body, wait, hostSend), wait);
      }
    };

    const answer = (questionId, value, note) => {
      if (!folded.questions.some((q) => q.id === questionId)) return;
      const body = { type: 'answer', id: questionId, value, ...(note ? { note } : {}) };
      post('answer', body, 0, hostBridge ? hostBridge.sendAnswer : null);
    };

    // Run sends run true; a note (a stepper screen's Notes box) sends run false: the agent takes it on board.
    const instruct = (area, text, keep = [], run = true) => {
      const body = { type: 'instruction', area, text, keep, run };
      post('instruction', body, 0, hostBridge ? hostBridge.sendInstruction : null);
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

  const WORKFLOW_NAV = Object.freeze([
    ['principles', 'Core Principles & Workflow'],
    ['doctor', 'Doctor & Setup'],
  ]);

  const tabForRoute = (route) => {
    const r = String(route || '').trim().toLowerCase();
    if (r === 'doctor' || r === 'update' || r === 'install') return 'doctor';
    return 'principles';
  };

  const workflowNavHtml = (activeRoute) => {
    const activeTab = tabForRoute(activeRoute);
    return `<nav class="owo-subnav p-nav" aria-label="OwO Harness views">${WORKFLOW_NAV.map(
      ([r, label]) => `<a class="p-tab" href="#${r}" ${activeTab === r ? 'aria-current="page"' : ''}>${label}</a>`,
    ).join('')}</nav>`;
  };

  const mountHarnessBadge = (container) => {
    if (!container || typeof window === 'undefined') return;
    if (window.OwOUI && typeof window.OwOUI.mountProductBadge === 'function') {
      window.OwOUI.mountProductBadge({ slug: 'owo-harness', name: 'OwO Harness', iconBase: './icons', container });
    }
  };

  const restoreFocus = (root, saved) => {
    if (!saved || !root) return;
    const el = root.querySelector(saved.sel);
    if (el && typeof el.focus === 'function') {
      el.focus();
      if (saved.caret) {
        try { el.setSelectionRange(saved.caret[0], saved.caret[1]); } catch (_err) { /* not a text field */ }
      }
    }
  };

  const api = {
    esc, emptyState, fold, foldAll, answerValue, nextPick, retryDelay,
    detectOwoUiHost, createOwoUiTransport, createBridge,
    redactLogFields, createOwoLogger, owoLog,
    WORKFLOW_NAV, tabForRoute, workflowNavHtml, mountHarnessBadge, restoreFocus,
  };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else {
    window.cp = api;
    window.owoLog = owoLog;
  }
})();
