// Tests for theme.js: owod theme.set sync via master owo ui host bridge and offline localStorage fallback.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const {
  presetToChoice,
  choiceToThemeSetPayload,
  createThemeController,
} = require('../theme.js');

const fakeDom = () => {
  const attrs = new Map();
  const listeners = new Map();
  const buttons = [];
  const docEl = {
    setAttribute: (k, v) => attrs.set(k, v),
    removeAttribute: (k) => attrs.delete(k),
    getAttribute: (k) => attrs.get(k) ?? null,
    addEventListener: (type, fn) => {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    removeEventListener: (type, fn) => {
      const list = listeners.get(type) || [];
      const idx = list.indexOf(fn);
      if (idx !== -1) list.splice(idx, 1);
    },
    dispatchEvent: (ev) => {
      (listeners.get(ev.type) || []).forEach((fn) => fn(ev));
    },
  };
  return {
    attrs,
    docEl,
    doc: {
      documentElement: docEl,
      querySelectorAll: () => buttons,
    },
  };
};

const fakeStorage = (initial = {}) => {
  const map = new Map(Object.entries(initial));
  return {
    getItem: (k) => (map.has(k) ? map.get(k) : null),
    setItem: (k, v) => map.set(k, String(v)),
    dump: () => Object.fromEntries(map),
  };
};

test('presetToChoice maps owod theme presets and follow_system cleanly', () => {
  assert.equal(presetToChoice('owo_brass', true), 'system');
  assert.equal(presetToChoice('slate_light', false), 'light');
  assert.equal(presetToChoice('monochrome_light', false), 'light');
  assert.equal(presetToChoice('owo_brass', false), 'dark');
  assert.equal(presetToChoice('tokyo_night', false), 'dark');
  assert.equal(presetToChoice('unknown_preset', false), 'system');
});

test('choiceToThemeSetPayload emits canonical owod theme.set payloads', () => {
  assert.deepEqual(choiceToThemeSetPayload('system'), { preset: 'owo_brass', follow_system: true });
  assert.deepEqual(choiceToThemeSetPayload('light'), { preset: 'slate_light', follow_system: false });
  assert.deepEqual(choiceToThemeSetPayload('dark'), { preset: 'owo_brass', follow_system: false });
});

test('offline mode falls back to localStorage when owod host is absent', async () => {
  const { attrs, doc } = fakeDom();
  const storage = fakeStorage({ 'control-panel-theme': 'light' });
  const ctrl = createThemeController({ doc, storage, host: null });

  assert.equal(ctrl.current(), 'light');
  assert.equal(attrs.get('data-theme'), 'light');

  await ctrl.pick('dark');
  assert.equal(ctrl.current(), 'dark');
  assert.equal(attrs.get('data-theme'), 'dark');
  assert.equal(storage.getItem('control-panel-theme'), 'dark');
});

test('master owo ui host syncs initial theme from owod and publishes user picks via POST /api/theme', async () => {
  const { attrs, doc } = fakeDom();
  const storage = fakeStorage({ 'control-panel-theme': 'light' });
  const calls = [];
  const host = {
    transport: () => 'owo-ui',
    call: async (endpoint, body) => {
      calls.push({ endpoint, body });
      if (endpoint === '/api/theme' && !body) {
        return { preset: 'tokyo_night', follow_system: false };
      }
      return { ok: true };
    },
  };

  const ctrl = createThemeController({ doc, storage, host });
  await ctrl.syncFromHost();
  assert.equal(ctrl.current(), 'dark');
  assert.equal(attrs.get('data-theme'), 'dark');
  assert.equal(storage.getItem('control-panel-theme'), 'dark');

  await ctrl.pick('light');
  assert.equal(ctrl.current(), 'light');
  assert.equal(attrs.get('data-theme'), 'light');
  assert.deepEqual(calls[1], {
    endpoint: '/api/theme',
    body: { preset: 'slate_light', follow_system: false },
  });
});

test('inbound owod theme.set and owo:theme-change events update DOM and fallback cache', () => {
  const { attrs, doc, docEl } = fakeDom();
  const storage = fakeStorage();
  const host = { transport: () => 'owo-ui', call: async () => ({ ok: true }) };
  const ctrl = createThemeController({ doc, storage, host });

  ctrl.applyHostEvent({ preset: 'slate_light', follow_system: false });
  assert.equal(ctrl.current(), 'light');
  assert.equal(attrs.get('data-theme'), 'light');
  assert.equal(storage.getItem('control-panel-theme'), 'light');

  docEl.dispatchEvent({
    type: 'owo:theme-change',
    detail: { preset: 'owo_brass', follow_system: true },
  });
  assert.equal(ctrl.current(), 'system');
  assert.equal(attrs.get('data-theme'), undefined);
  assert.equal(storage.getItem('control-panel-theme'), 'system');

  ctrl.stop();
});
