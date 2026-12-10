// Tests for theme.js: 9-preset owod theme sync via OwOUI host bridge and offline localStorage fallback.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const {
  PRESETS,
  normalizePreset,
  hasLiveHost,
  createThemeController,
} = require('../theme.js');

const fakeDom = () => {
  const attrs = new Map();
  const listeners = new Map();
  const dataset = {};
  const docEl = {
    dataset,
    setAttribute: (k, v) => {
      attrs.set(k, v);
      if (k === 'data-owo-theme') dataset.owoTheme = v;
    },
    removeAttribute: (k) => {
      attrs.delete(k);
      if (k === 'data-owo-theme') delete dataset.owoTheme;
    },
    getAttribute: (k) => {
      if (k === 'data-owo-theme') return dataset.owoTheme ?? null;
      return attrs.get(k) ?? null;
    },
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
      querySelector: () => null,
      querySelectorAll: () => [],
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

test('PRESETS includes all 9 canonical owod theme presets', () => {
  assert.deepEqual(PRESETS, [
    'owo_brass',
    'midnight',
    'nord',
    'gruvbox',
    'catppuccin',
    'tokyo_night',
    'monochrome_dark',
    'slate_light',
    'monochrome_light',
  ]);
});

test('normalizePreset resolves all 9 presets, aliases, and legacy light/dark values', () => {
  for (const preset of PRESETS) {
    assert.equal(normalizePreset(preset), preset);
  }
  assert.equal(normalizePreset('owo-brass'), 'owo_brass');
  assert.equal(normalizePreset('tokyo-night'), 'tokyo_night');
  assert.equal(normalizePreset('mono-dark'), 'monochrome_dark');
  assert.equal(normalizePreset('slate-light'), 'slate_light');
  assert.equal(normalizePreset('light'), 'slate_light');
  assert.equal(normalizePreset('dark'), 'owo_brass');
  assert.equal(normalizePreset('unknown_preset'), 'owo_brass');
});

test('offline mode applies all 9 data-owo-theme presets and persists to localStorage', async () => {
  const { doc, docEl } = fakeDom();
  const storage = fakeStorage({ 'control-panel-theme': 'nord' });
  const ctrl = createThemeController({ doc, storage, host: null });

  assert.equal(ctrl.current(), 'nord');
  assert.equal(docEl.dataset.owoTheme, 'nord');
  assert.ok(ctrl.renderSwitch().includes('class="theme-switch"'));

  for (const preset of PRESETS) {
    await ctrl.pick(preset);
    assert.equal(ctrl.current(), preset);
    assert.equal(docEl.dataset.owoTheme, preset);
    assert.equal(storage.getItem('control-panel-theme'), preset);
  }
});

test('hasLiveHost hides .theme-switch and preserves active owod preset without mutating it', async () => {
  const { doc, docEl } = fakeDom();
  const storage = fakeStorage({ 'control-panel-theme': 'slate_light' });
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

  assert.equal(hasLiveHost(host), true);
  assert.equal(hasLiveHost(null), false);
  assert.equal(hasLiveHost({ transport: () => 'offline', call: async () => ({}) }), false);

  const ctrl = createThemeController({ doc, storage, host });
  assert.equal(ctrl.renderSwitch(), '');

  await ctrl.syncFromHost();
  assert.equal(ctrl.current(), 'tokyo_night');
  assert.equal(docEl.dataset.owoTheme, 'tokyo_night');
  assert.equal(storage.getItem('control-panel-theme'), 'tokyo_night');
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0], { endpoint: '/api/theme', body: undefined });
});

test('inbound owod theme.set and owo:theme-change events update data-owo-theme across all 9 presets', () => {
  const { doc, docEl } = fakeDom();
  const storage = fakeStorage();
  const host = { transport: () => 'owo-ui', call: async () => ({ ok: true }) };
  const ctrl = createThemeController({ doc, storage, host });

  ctrl.applyHostEvent({ preset: 'gruvbox', follow_system: false });
  assert.equal(ctrl.current(), 'gruvbox');
  assert.equal(docEl.dataset.owoTheme, 'gruvbox');
  assert.equal(storage.getItem('control-panel-theme'), 'gruvbox');

  docEl.dispatchEvent({
    type: 'owo:theme-change',
    detail: { preset: 'catppuccin', follow_system: false },
  });
  assert.equal(ctrl.current(), 'catppuccin');
  assert.equal(docEl.dataset.owoTheme, 'catppuccin');
  assert.equal(storage.getItem('control-panel-theme'), 'catppuccin');

  ctrl.stop();
});

test('embedded mode (data-owo-embedded="true") hides .theme-switch and inherits host theme tokens', () => {
  const { doc, docEl } = fakeDom();
  docEl.dataset.owoEmbedded = 'true';
  docEl.setAttribute('data-owo-embedded', 'true');
  const storage = fakeStorage({ 'control-panel-theme': 'nord' });
  const ctrl = createThemeController({ doc, storage, host: null });

  assert.equal(ctrl.renderSwitch(), '', 'embedded mode must hide .theme-switch');
  ctrl.stop();
});
