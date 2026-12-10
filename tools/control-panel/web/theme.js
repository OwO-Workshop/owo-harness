// Unified 9-preset theme controller for the OwO Harness control panel.
// Primary source of truth: `owod` via `window.OwOUI` (`/api/theme` + `owo:theme-change`).
// `localStorage["control-panel-theme"]` is used solely as an offline fallback cache when `owod` is absent.
(function () {
  const FALLBACK_STORAGE_KEY = 'control-panel-theme';
  const PRESETS = Object.freeze([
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
  const PRESET_LABELS = Object.freeze({
    owo_brass: 'OwO Brass',
    midnight: 'Midnight',
    nord: 'Nord',
    gruvbox: 'Gruvbox',
    catppuccin: 'Catppuccin',
    tokyo_night: 'Tokyo Night',
    monochrome_dark: 'Mono Dark',
    slate_light: 'Slate Light',
    monochrome_light: 'Mono Light',
  });
  const LIGHT_PRESETS = new Set(['slate_light', 'monochrome_light']);
  const ALIASES = Object.freeze({
    'owo-brass': 'owo_brass',
    owobrass: 'owo_brass',
    default: 'owo_brass',
    dark: 'owo_brass',
    system: 'owo_brass',
    'gruvbox-dark': 'gruvbox',
    gruvbox_dark: 'gruvbox',
    'catppuccin-mocha': 'catppuccin',
    catppuccin_mocha: 'catppuccin',
    'tokyo-night': 'tokyo_night',
    'monochrome-dark': 'monochrome_dark',
    'mono-dark': 'monochrome_dark',
    mono_dark: 'monochrome_dark',
    'slate-light': 'slate_light',
    light: 'slate_light',
    'monochrome-light': 'monochrome_light',
    'mono-light': 'monochrome_light',
    mono_light: 'monochrome_light',
  });

  const normalizePreset = (raw) => {
    if (typeof raw !== 'string') return 'owo_brass';
    const key = raw.trim().toLowerCase().replace(/\s+/g, '_');
    if (PRESETS.includes(key)) return key;
    const dashed = key.replace(/_/g, '-');
    if (Object.prototype.hasOwnProperty.call(ALIASES, key)) return ALIASES[key];
    if (Object.prototype.hasOwnProperty.call(ALIASES, dashed)) return ALIASES[dashed];
    return 'owo_brass';
  };

  const hasLiveHost = (host) =>
    Boolean(host && typeof host.call === 'function' && (typeof host.transport !== 'function' || host.transport() !== 'offline'));

  const createThemeController = ({ doc, storage, host } = {}) => {
    const readFallback = () => {
      try {
        const value = storage && storage.getItem(FALLBACK_STORAGE_KEY);
        return value ? normalizePreset(value) : 'owo_brass';
      } catch (_err) {
        return 'owo_brass';
      }
    };

    const writeFallback = (preset) => {
      try {
        if (storage) storage.setItem(FALLBACK_STORAGE_KEY, preset);
      } catch (err) {
        console.warn('theme fallback cache not saved', err);
      }
    };

    const initialFromDom = doc && doc.documentElement && doc.documentElement.dataset && doc.documentElement.dataset.owoTheme;
    let current = initialFromDom ? normalizePreset(initialFromDom) : readFallback();

    const apply = () => {
      if (!doc || !doc.documentElement) return;
      if (doc.documentElement.dataset) {
        doc.documentElement.dataset.owoTheme = current;
      } else if (typeof doc.documentElement.setAttribute === 'function') {
        doc.documentElement.setAttribute('data-owo-theme', current);
      }
      if (typeof doc.documentElement.removeAttribute === 'function') {
        doc.documentElement.removeAttribute('data-theme');
      }
      if (typeof doc.querySelector === 'function') {
        const meta = doc.querySelector('meta[name="color-scheme"]');
        if (meta && typeof meta.setAttribute === 'function') {
          meta.setAttribute('content', LIGHT_PRESETS.has(current) ? 'light' : 'dark');
        }
      }
      if (typeof doc.querySelectorAll === 'function') {
        doc.querySelectorAll('[data-theme-select]').forEach((sel) => {
          if (sel.value !== current) sel.value = current;
        });
      }
    };

    const applyHostEvent = (payload) => {
      if (!payload || typeof payload !== 'object') return;
      const raw = typeof payload.preset === 'string' ? payload.preset : payload.choice;
      if (typeof raw !== 'string' || !raw.trim()) return;
      current = normalizePreset(raw);
      writeFallback(current);
      apply();
    };

    const syncFromHost = async () => {
      if (!hasLiveHost(host)) return current;
      try {
        const res = await host.call('/api/theme');
        if (res && typeof res === 'object') applyHostEvent(res);
      } catch (err) {
        console.warn('failed to read theme from owod; using fallback cache', err);
      }
      return current;
    };

    const pick = async (preset) => {
      current = normalizePreset(preset);
      writeFallback(current);
      apply();
      if (hasLiveHost(host)) {
        try {
          await host.call('/api/theme', { preset: current, follow_system: false });
        } catch (err) {
          console.warn('failed to publish theme.set to owod', err);
        }
      }
    };

    const onThemeChange = (event) => {
      if (event && event.detail) applyHostEvent(event.detail);
    };

    if (doc && doc.documentElement && typeof doc.documentElement.addEventListener === 'function') {
      doc.documentElement.addEventListener('owo:theme-change', onThemeChange);
    }

    apply();

    // Hide the local theme switcher when mounted inside a live `owo ui` host; the master shell owns it.
    const renderSwitch = () => {
      if (hasLiveHost(host)) return '';
      const options = PRESETS.map((id) =>
        `<option value="${id}"${id === current ? ' selected' : ''}>${PRESET_LABELS[id]}</option>`).join('');
      return `<div class="theme-switch"><select class="owo-select owo-select--inline" data-theme-select aria-label="Theme">${options}</select></div>`;
    };

    const stop = () => {
      if (doc && doc.documentElement && typeof doc.documentElement.removeEventListener === 'function') {
        doc.documentElement.removeEventListener('owo:theme-change', onThemeChange);
      }
    };

    return { current: () => current, pick, syncFromHost, applyHostEvent, renderSwitch, stop };
  };

  const api = { PRESETS, PRESET_LABELS, normalizePreset, hasLiveHost, createThemeController };
  if (typeof module === 'object' && module.exports) {
    module.exports = api;
  } else if (typeof window === 'object' && typeof document === 'object') {
    const controller = createThemeController({
      doc: document,
      storage: typeof localStorage === 'object' ? localStorage : null,
      host: window.OwOUI || null,
    });
    document.addEventListener('change', (event) => {
      const sel = event.target && event.target.closest && event.target.closest('[data-theme-select]');
      if (sel) controller.pick(sel.value);
    });
    controller.syncFromHost();
    window.cpTheme = controller;
    window.themeSwitch = controller.renderSwitch;
  }
})();
