// Tier 1 unit tests for UI standardization (#139): strict CSP, canonical tokens/kit, HTML/ARIA validity,
// top-right product badge, shared workflow nav, Space/Enter tile activation, and focus restoration.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const webDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const readWeb = (name) => fs.readFileSync(path.join(webDir, name), 'utf8');

test('index.html enforces strict CSP (zero inline <style>/<script>) and loads canonical owo-spec kit', () => {
  const html = readWeb('index.html');
  assert.doesNotMatch(html, /<style[\s>]/i, 'index.html must not contain inline <style> tags');
  assert.doesNotMatch(html, /<script(?![^>]*\bsrc=)[^>]*>/i, 'index.html must not contain inline <script> tags');
  assert.match(html, /<title>OwO Harness — Control Panel<\/title>/);

  const tokensIdx = html.indexOf('./tokens/tokens.css');
  const themesIdx = html.indexOf('./themes/themes.css');
  const uiCssIdx = html.indexOf('./ui-kit/owo-ui.css');
  const viewCssIdx = html.indexOf('panel.css');
  const uiJsIdx = html.indexOf('./ui-kit/owo-ui.js');

  assert.ok(tokensIdx !== -1, 'tokens.css must be loaded');
  assert.ok(themesIdx > tokensIdx, 'themes.css must load after tokens.css');
  assert.ok(uiCssIdx > themesIdx, 'owo-ui.css must load after themes.css');
  assert.ok(viewCssIdx > uiCssIdx, 'panel.css must load after owo-ui.css');
  assert.ok(uiJsIdx !== -1, 'owo-ui.js must be loaded');
});

test('shared.css, panel.css, and stepper.css use canonical --owo-* tokens, fix layout regressions, and drop bespoke hexes', () => {
  const sharedCss = readWeb('shared.css');
  const panelCss = readWeb('panel.css');
  const stepperCss = readWeb('stepper.css');

  for (const [name, css] of [['shared.css', sharedCss], ['panel.css', panelCss], ['stepper.css', stepperCss]]) {
    assert.doesNotMatch(css, /font-weight:\s*650/, `${name} must not use font-weight: 650`);
    assert.doesNotMatch(css, /#f4f3ef|#121211|#2c55c9|#8fabff/i, `${name} must not hardcode legacy hex palette`);
    assert.doesNotMatch(css, /stroke='white'/, `${name} must not hardcode white SVG checkbox stroke`);
  }
  assert.match(sharedCss, /--owo-border-accent/, 'shared.css must use --owo-border-accent');
  assert.match(sharedCss, /\.cp-notice/, 'shared.css must style .cp-notice externally');

  assert.match(panelCss, /repeat\(auto-fit,\s*minmax\(260px,\s*1fr\)\)/, 'panel.css must use responsive auto-fit grid');
  assert.match(panelCss, /html\.p-sheet-open\s*\{[^}]*overflow:\s*hidden/, 'panel.css must define html.p-sheet-open scroll lock');
  assert.doesNotMatch(panelCss, /\.p-items\s+li\.is-done\s*>\s*div\s*\{[^}]*opacity:/, 'done items must not dim container via opacity');

  assert.doesNotMatch(stepperCss, /bottom:\s*64px/, 'stepper.css must not have bottom: 64px sticky footer gap');
  assert.match(stepperCss, /min-height:\s*28px/, 'stepper.css mobile rail buttons must have >= 28px hit target');
  assert.match(stepperCss, /@media\s*\(max-width:\s*960px\)/, 'stepper.css must define <= 960px tablet breakpoint');
  assert.doesNotMatch(stepperCss, /\.sb-left-done\s*\{[^}]*opacity:/, 'sb-left-done must not dim via opacity');
});

test('panel.js and stepper.js omit gradient logos, share workflow nav, fix HTML/ARIA, and support Space activation', () => {
  const panelJs = readWeb('panel.js');
  const stepperJs = readWeb('stepper.js');
  const bridgeJs = readWeb('bridge.js');

  for (const [name, src] of [['panel.js', panelJs], ['stepper.js', stepperJs], ['bridge.js', bridgeJs]]) {
    assert.doesNotMatch(src, /\bstyle\s*=\s*["']/, `${name} must not emit inline style="..." attributes (strict CSP style-src 'self')`);
  }

  assert.doesNotMatch(panelJs, /class="p-logo"/, 'panel.js must remove .p-logo gradient box');
  assert.doesNotMatch(stepperJs, /class="sb-logo"/, 'stepper.js must remove .sb-logo gradient box');
  assert.doesNotMatch(panelJs, /<label[^>]*>\s*<h4/i, 'panel.js must not nest <h4> inside <label>');

  assert.match(panelJs, /role="progressbar"/, 'panel.js progress bar must have role="progressbar"');
  assert.match(panelJs, /aria-valuenow=/, 'panel.js progress bar must have aria-valuenow');
  assert.match(panelJs, /role="status"/, 'panel.js banner must have role="status"');
  assert.match(panelJs, /aria-live="polite"/, 'panel.js banner must have aria-live="polite"');
  assert.match(panelJs, /role="dialog"/, 'panel.js overlay drawer must support role="dialog"');
  assert.match(panelJs, /aria-modal=/, 'panel.js overlay drawer must support aria-modal');
  assert.match(panelJs, /e\.key\s*===\s*['"] ['"]/, 'panel.js must handle Space key on tiles');

  assert.match(bridgeJs, /Control panel/, 'bridge.js must define shared workflow nav');
  assert.match(bridgeJs, /Reinstall/, 'bridge.js must include Reinstall nav link');
  assert.match(panelJs, /workflowNavHtml/, 'panel.js must render shared workflow nav');
  assert.match(stepperJs, /workflowNavHtml/, 'stepper.js must render shared workflow nav');
  assert.match(stepperJs, /role="status"/, 'stepper.js banner must have role="status"');
  assert.match(stepperJs, /aria-label=/, 'stepper.js rail buttons must have descriptive aria-label');
  assert.match(bridgeJs, /OwO Harness/, 'bridge.js must mount OwO Harness product badge');
});

test('panel.js omits empty columns, activates tile on Space/Enter, and mounts top-right product badge', () => {
  const bridgeSrc = readWeb('bridge.js');
  const panelSrc = readWeb('panel.js');

  const listeners = {};
  let badgeMountCalls = [];
  let lastHtml = '';
  let focusCalls = [];
  const fakeBadgeTarget = { appendChild: () => {} };
  const fakeTileEl = {
    matches: (sel) => sel === '.p-tile',
    dataset: { open: 'rules' },
    focus: () => focusCalls.push('tile:rules'),
  };
  const fakeCloseEl = {
    focus: () => focusCalls.push('close'),
  };
  const fakeRoot = {
    set innerHTML(val) { lastHtml = val; },
    get innerHTML() { return lastHtml; },
    contains: () => false,
    querySelector: (sel) => {
      if (sel === '.owo-topbar-actions') return fakeBadgeTarget;
      if (sel === '[data-close]') return fakeCloseEl;
      if (sel === '.p-tile[data-open="rules"]') return fakeTileEl;
      return null;
    },
    querySelectorAll: () => [],
    addEventListener: (type, fn) => { listeners[type] = fn; },
  };
  const sandbox = {
    console,
    CSS: { escape: (s) => String(s) },
    requestAnimationFrame: (fn) => fn(),
    matchMedia: () => ({ matches: false }),
    window: {},
    document: {
      activeElement: null,
      documentElement: { classList: { toggle: () => {} } },
    },
  };
  sandbox.window = sandbox;
  sandbox.window.OwOUI = {
    mountProductBadge: (cfg) => {
      badgeMountCalls.push(cfg);
      return { element: {}, setState: () => {} };
    },
  };

  vm.runInNewContext(bridgeSrc, sandbox);
  vm.runInNewContext(panelSrc, sandbox);

  const state = sandbox.window.cp.foldAll([
    { type: 'hello', flow: 'panel', machine: 'mac-mini', harness: 'claude', harnessVersion: '1.0' },
    { type: 'panel', area: 'rules', title: 'Rules', summary: 'All set', items: [] },
  ]);
  const bridge = {
    state: () => state,
    subscribe: () => () => {},
    instruct: () => {},
    answer: () => {},
  };

  sandbox.window.cpViews.panel(fakeRoot, bridge, 'panel');

  // Empty columns ("Your files", "Around it") must be omitted; only "Agent home" (contains rules) renders
  assert.doesNotMatch(lastHtml, /Your files/);
  assert.doesNotMatch(lastHtml, /Around it/);
  assert.match(lastHtml, /Agent home/);

  // Product badge mounted with canonical slug & name
  assert.equal(badgeMountCalls.length, 1);
  assert.equal(badgeMountCalls[0].slug, 'owo-harness');
  assert.equal(badgeMountCalls[0].name, 'OwO Harness');

  // Space key on tile opens drawer and prevents scroll
  let prevented = false;
  listeners.keydown({
    key: ' ',
    target: fakeTileEl,
    preventDefault: () => { prevented = true; },
  });
  assert.equal(prevented, true, 'Space on tile must call preventDefault()');
  assert.match(lastHtml, /has-drawer/, 'Space on tile must open drawer');
  assert.ok(focusCalls.includes('close'), 'opening drawer must move focus into drawer');

  // Escape closes drawer and restores focus to trigger tile
  listeners.keydown({ key: 'Escape', target: fakeCloseEl, preventDefault: () => {} });
  assert.doesNotMatch(lastHtml, /has-drawer/, 'Escape must close drawer');
  assert.ok(focusCalls.includes('tile:rules'), 'closing drawer must restore focus to trigger tile');
});
