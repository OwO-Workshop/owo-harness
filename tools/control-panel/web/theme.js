// Thin theme controller for OwO Harness control panel; delegates presets and normalization to `window.OwOUI` (`owo-ui.js`).
(function () {
  if (typeof globalThis === 'object' && !globalThis.OwOUI && typeof require === 'function') require('../../../.owo-spec/ui-kit/owo-ui.js');
  const UI = (typeof globalThis === 'object' && globalThis.OwOUI) || {};
  const FALLBACK_KEY = 'control-panel-theme', PRESETS = UI.PRESETS || Object.freeze(['owo_brass']), LIGHT = new Set(['slate_light', 'monochrome_light']);
  const PRESET_LABELS = Object.freeze({
    owo_brass: 'OwO Brass', midnight: 'Midnight', nord: 'Nord', gruvbox: 'Gruvbox', catppuccin: 'Catppuccin',
    tokyo_night: 'Tokyo Night', monochrome_dark: 'Mono Dark', slate_light: 'Slate Light', monochrome_light: 'Mono Light',
  });
  const normalizePreset = (raw) => (typeof UI.normalizeTheme === 'function' ? UI.normalizeTheme(raw) : 'owo_brass');
  const hasLiveHost = (host) => Boolean(host && typeof host.call === 'function' && (typeof host.transport !== 'function' || host.transport() !== 'offline'));

  const createThemeController = ({ doc, storage, host } = {}) => {
    const el = doc && doc.documentElement;
    const readFallback = () => { try { return normalizePreset(storage && storage.getItem(FALLBACK_KEY)); } catch (_e) { return 'owo_brass'; } };
    const writeFallback = (p) => { try { if (storage) storage.setItem(FALLBACK_KEY, p); } catch (err) { console.warn('theme fallback cache not saved', err); } };
    let current = (el && el.dataset && el.dataset.owoTheme) ? normalizePreset(el.dataset.owoTheme) : readFallback();
    let applying = false;

    const apply = () => {
      if (!el) return;
      if (typeof document !== 'undefined' && doc === document && typeof UI.applyTheme === 'function') {
        applying = true; try { UI.applyTheme(current); } finally { applying = false; }
      } else {
        if (el.dataset) el.dataset.owoTheme = current;
        else if (typeof el.setAttribute === 'function') el.setAttribute('data-owo-theme', current);
        const meta = typeof doc.querySelector === 'function' && doc.querySelector('meta[name="color-scheme"]');
        if (meta && typeof meta.setAttribute === 'function') meta.setAttribute('content', LIGHT.has(current) ? 'light' : 'dark');
      }
      if (typeof el.removeAttribute === 'function') el.removeAttribute('data-theme');
      if (typeof doc.querySelectorAll === 'function') doc.querySelectorAll('[data-theme-select]').forEach((s) => { if (s.value !== current) s.value = current; });
    };
    const applyHostEvent = (payload) => {
      const raw = payload && typeof payload === 'object' ? (typeof payload.preset === 'string' ? payload.preset : payload.choice) : '';
      if (typeof raw !== 'string' || !raw.trim()) return;
      current = normalizePreset(raw); writeFallback(current); apply();
    };
    const syncFromHost = async () => {
      if (!hasLiveHost(host)) return current;
      try { const res = await host.call('/api/theme'); if (res && typeof res === 'object') applyHostEvent(res); }
      catch (err) { console.warn('failed to read theme from owod; using fallback cache', err); }
      return current;
    };
    const pick = async (preset) => {
      current = normalizePreset(preset); writeFallback(current); apply();
      if (hasLiveHost(host)) {
        try { await host.call('/api/theme', { preset: current, follow_system: false }); }
        catch (err) { console.warn('failed to publish theme.set to owod', err); }
      }
    };
    const onThemeChange = (ev) => { if (!applying && ev && ev.detail) applyHostEvent(ev.detail); };
    if (el && typeof el.addEventListener === 'function') el.addEventListener('owo:theme-change', onThemeChange);
    apply();
    const renderSwitch = () => (hasLiveHost(host) || Boolean(el && ((el.dataset && el.dataset.owoEmbedded === 'true') || (typeof el.getAttribute === 'function' && el.getAttribute('data-owo-embedded') === 'true')))) ? '' :
      `<div class="theme-switch"><select class="owo-select owo-select--inline" data-theme-select aria-label="Theme">${PRESETS.map((id) => `<option value="${id}"${id === current ? ' selected' : ''}>${PRESET_LABELS[id]}</option>`).join('')}</select></div>`;
    const stop = () => { if (el && typeof el.removeEventListener === 'function') el.removeEventListener('owo:theme-change', onThemeChange); };
    return { current: () => current, pick, syncFromHost, applyHostEvent, renderSwitch, stop };
  };

  const api = { PRESETS, PRESET_LABELS, normalizePreset, hasLiveHost, createThemeController };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else if (typeof window === 'object' && typeof document === 'object') {
    const controller = createThemeController({ doc: document, storage: typeof localStorage === 'object' ? localStorage : null, host: window.OwOUI || null });
    document.addEventListener('change', (ev) => { const s = ev.target && ev.target.closest && ev.target.closest('[data-theme-select]'); if (s) controller.pick(s.value); });
    controller.syncFromHost();
    window.cpTheme = controller; window.themeSwitch = controller.renderSwitch;
  }
})();
