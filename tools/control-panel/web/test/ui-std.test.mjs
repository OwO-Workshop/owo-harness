// Tier 1 unit tests for UI Overhaul Wave 3 (#158) & UI standardization (#139):
// strict CSP, canonical tokens/kit, [data-owo-embedded="true"] chrome contract,
// 32px 2-tab strip (Core Principles & Workflow · Doctor & Setup), 3 inline SVG diagrams,
// 8-point Doctor checklist + Setup stepper integration, ARIA validity, and focus restoration.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const webDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const specDir = path.resolve(webDir, '..', '..', '..', '.owo-spec');
const readWeb = (name) => fs.readFileSync(path.join(webDir, name), 'utf8');
const readSpec = (rel) => fs.readFileSync(path.join(specDir, rel), 'utf8');

test('index.html enforces strict CSP (zero inline <style>/<script>) and loads canonical owo-spec kit + principles.js', () => {
  const html = readWeb('index.html');
  assert.doesNotMatch(html, /<style[\s>]/i, 'index.html must not contain inline <style> tags');
  assert.doesNotMatch(html, /<script(?![^>]*\bsrc=)[^>]*>/i, 'index.html must not contain inline <script> tags');
  assert.match(html, /<title>OwO Harness — Control Panel<\/title>/);

  const tokensIdx = html.indexOf('./tokens/tokens.css');
  const themesIdx = html.indexOf('./themes/themes.css');
  const uiCssIdx = html.indexOf('./ui-kit/owo-ui.css');
  const viewCssIdx = html.indexOf('panel.css');
  const uiJsIdx = html.indexOf('./ui-kit/owo-ui.js');
  const principlesIdx = html.indexOf('principles.js');

  assert.ok(tokensIdx !== -1, 'tokens.css must be loaded');
  assert.ok(themesIdx > tokensIdx, 'themes.css must load after tokens.css');
  assert.ok(uiCssIdx > themesIdx, 'owo-ui.css must load after themes.css');
  assert.ok(viewCssIdx > uiCssIdx, 'panel.css must load after owo-ui.css');
  assert.ok(uiJsIdx !== -1, 'owo-ui.js must be loaded');
  assert.ok(principlesIdx !== -1, 'principles.js must be loaded');
});

test('.owo-spec ui-kit provides [data-owo-embedded="true"] chrome suppression and syncEmbeddedMode', () => {
  const uiCss = readSpec('ui-kit/owo-ui.css');
  const uiJs = readSpec('ui-kit/owo-ui.js');
  assert.match(uiCss, /html\[data-owo-embedded="true"\]\s+\.owo-topbar\s*\{[^}]*display:\s*none/);
  assert.match(uiCss, /--owo-subnav-height:\s*32px/);
  assert.match(uiJs, /function isEmbedded\(/);
  assert.match(uiJs, /function syncEmbeddedMode\(/);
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

  assert.match(panelCss, /--owo-subnav-height/, 'panel.css must size the 32px inline tab strip with --owo-subnav-height');
  assert.match(panelCss, /repeat\(auto-fit,\s*minmax\(260px,\s*1fr\)\)/, 'panel.css must use responsive auto-fit grid');
  assert.match(panelCss, /html\.p-sheet-open\s*\{[^}]*overflow:\s*hidden/, 'panel.css must define html.p-sheet-open scroll lock');
  assert.doesNotMatch(panelCss, /\.p-items\s+li\.is-done\s*>\s*div\s*\{[^}]*opacity:/, 'done items must not dim container via opacity');

  assert.doesNotMatch(stepperCss, /bottom:\s*64px/, 'stepper.css must not have bottom: 64px sticky footer gap');
  assert.match(stepperCss, /min-height:\s*28px/, 'stepper.css mobile rail buttons must have >= 28px hit target');
  assert.match(stepperCss, /@media\s*\(max-width:\s*960px\)/, 'stepper.css must define <= 960px tablet breakpoint');
  assert.doesNotMatch(stepperCss, /\.sb-left-done\s*\{[^}]*opacity:/, 'sb-left-done must not dim via opacity');
});

test('all web JS files obey strict CSP (zero inline style="...") and use the locked 2-tab strip', () => {
  const files = ['bridge.js', 'app.js', 'principles.js', 'panel.js', 'stepper.js'];
  for (const name of files) {
    const src = readWeb(name);
    assert.doesNotMatch(src, /\bstyle\s*=\s*["']/, `${name} must not emit inline style="..." attributes (strict CSP style-src 'self')`);
  }

  const bridgeJs = readWeb('bridge.js');
  const panelJs = readWeb('panel.js');
  const stepperJs = readWeb('stepper.js');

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

  assert.match(bridgeJs, /Core Principles & Workflow/, 'bridge.js must define Core Principles & Workflow tab');
  assert.match(bridgeJs, /Doctor & Setup/, 'bridge.js must define Doctor & Setup tab');
  assert.doesNotMatch(bridgeJs, /'Reinstall'/, 'bridge.js must replace legacy 4-link Reinstall nav');
  assert.match(bridgeJs, /owo-subnav/, 'bridge.js must render .owo-subnav 32px tab strip');
  assert.match(bridgeJs, /OwO Harness/, 'bridge.js must mount OwO Harness product badge');
  assert.match(panelJs, /workflowNavHtml/, 'panel.js must render shared 2-tab nav');
  assert.match(stepperJs, /workflowNavHtml/, 'stepper.js must render shared 2-tab nav');
});

test('bridge.js WORKFLOW_NAV has exactly 2 locked tabs and backwards-compatible tabForRoute mapping', () => {
  const sandbox = { console, window: {} };
  sandbox.window = sandbox;
  vm.runInNewContext(readWeb('bridge.js'), sandbox);
  const { WORKFLOW_NAV, tabForRoute, workflowNavHtml } = sandbox.window.cp;

  assert.equal(WORKFLOW_NAV.length, 2, 'WORKFLOW_NAV must have exactly 2 tabs');
  assert.deepEqual([...WORKFLOW_NAV[0]], ['principles', 'Core Principles & Workflow']);
  assert.deepEqual([...WORKFLOW_NAV[1]], ['doctor', 'Doctor & Setup']);

  assert.equal(tabForRoute('principles'), 'principles');
  assert.equal(tabForRoute('panel'), 'principles');
  assert.equal(tabForRoute(''), 'principles');
  assert.equal(tabForRoute('doctor'), 'doctor');
  assert.equal(tabForRoute('update'), 'doctor');
  assert.equal(tabForRoute('install'), 'doctor');

  const navHtml = workflowNavHtml('panel');
  assert.match(navHtml, /class="owo-subnav p-nav"/);
  assert.match(navHtml, /href="#principles"[^>]*aria-current="page"/);
  assert.match(navHtml, /href="#doctor"/);
});

test('principles.js renders Core Principles & Workflow tab with all 3 strict-CSP inline SVG diagrams', () => {
  const bridgeSrc = readWeb('bridge.js');
  const principlesSrc = readWeb('principles.js');

  let lastHtml = '';
  const badgeMountCalls = [];
  const fakeBadgeTarget = { appendChild: () => {} };
  const fakeRoot = {
    set innerHTML(val) { lastHtml = val; },
    get innerHTML() { return lastHtml; },
    querySelector: (sel) => (sel === '.owo-topbar-actions' ? fakeBadgeTarget : null),
    querySelectorAll: () => [],
    addEventListener: () => {},
  };
  const sandbox = {
    console,
    window: {},
    document: { documentElement: { classList: { toggle: () => {} } } },
  };
  sandbox.window = sandbox;
  sandbox.window.OwOUI = {
    mountProductBadge: (cfg) => {
      badgeMountCalls.push(cfg);
      return { element: {}, setState: () => {} };
    },
  };

  vm.runInNewContext(bridgeSrc, sandbox);
  vm.runInNewContext(principlesSrc, sandbox);

  const state = sandbox.window.cp.foldAll([
    { type: 'hello', flow: 'panel', machine: 'mac-mini', harness: 'claude', harnessVersion: '1.0' },
  ]);
  const bridge = { state: () => state, subscribe: () => () => {} };

  sandbox.window.cpViews.principles(fakeRoot, bridge, 'principles');

  assert.match(lastHtml, /class="owo-topbar p-head"/, 'topbar must carry .owo-topbar for embedded hiding');
  assert.match(lastHtml, /class="owo-subnav p-nav"/, '32px inline subnav must render');
  assert.match(lastHtml, /data-diagram="workflow"/, 'must render Plan -> Ticket -> Parallel Waves diagram');
  assert.match(lastHtml, /data-diagram="test-tiers"/, 'must render 4 Test Tiers diagram');
  assert.match(lastHtml, /data-diagram="architecture"/, 'must render Native-First / Walled-Garden diagram');
  assert.match(lastHtml, /Plan\s*→\s*Ticket\s*→\s*Parallel Waves/);
  assert.match(lastHtml, /4 Test Tiers/);
  assert.match(lastHtml, /Native-First \/ Walled-Garden/);
  const svgMatches = lastHtml.match(/<svg\b[^>]*role="img"[^>]*>/g) || [];
  assert.ok(svgMatches.length >= 3, `expected at least 3 accessible inline <svg> diagrams, got ${svgMatches.length}`);
  assert.doesNotMatch(lastHtml, /\bstyle\s*=\s*["']/, 'rendered HTML/SVG must contain zero inline style="..." attributes');
  assert.equal(badgeMountCalls.length, 1);
  assert.equal(badgeMountCalls[0].slug, 'owo-harness');
});

test('panel.js renders Doctor & Setup with 8-point checklist, integrated Setup stepper, and preserves drawer keyboard/focus contract', () => {
  const bridgeSrc = readWeb('bridge.js');
  const panelSrc = readWeb('panel.js');

  const listeners = {};
  const badgeMountCalls = [];
  let lastHtml = '';
  const focusCalls = [];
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
    { type: 'hello', flow: 'doctor', machine: 'mac-mini', harness: 'claude', harnessVersion: '1.0' },
    { type: 'panel', area: 'rules', title: 'Rules', status: 'ok', summary: 'All set', items: [] },
    { type: 'panel', area: 'hooks', title: 'Guard Hooks', status: 'failed', summary: '1 issue', items: [{ id: 'sg', label: 'secret-guard.sh', detail: 'Not executable', finding: true }] },
  ]);
  const bridge = {
    state: () => state,
    subscribe: () => () => {},
    instruct: () => {},
    answer: () => {},
  };

  sandbox.window.cpViews.panel(fakeRoot, bridge, 'doctor');

  // 8-point Doctor checklist must render all 8 checks
  const checkItems = lastHtml.match(/<li class="doc-item\s/g) || [];
  assert.equal(checkItems.length, 8, `expected exactly 8 Doctor checklist items, got ${checkItems.length}`);
  assert.match(lastHtml, /doc-setup-section/, 'Doctor & Setup tab must integrate the Setup stepper section');
  assert.match(lastHtml, /class="owo-topbar p-head"/, 'topbar must carry .owo-topbar for embedded hiding');
  assert.match(lastHtml, /class="owo-subnav p-nav"/, '32px inline subnav must render');
  assert.doesNotMatch(lastHtml, /\bstyle\s*=\s*["']/, 'rendered Doctor & Setup HTML must contain zero inline style="..." attributes');

  // Empty columns ("Your files", "Around it") must be omitted; only "Agent home" (contains rules/hooks) renders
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
