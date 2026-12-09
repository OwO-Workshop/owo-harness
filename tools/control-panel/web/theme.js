// Unified theme controller for the Harness control panel mounted inside the master `owo ui` shell.
// Primary source of truth: `owod` via `window.OwOUI` (`/api/theme` + `owo:theme-change` / `theme.set`).
// `localStorage["control-panel-theme"]` is used solely as an offline fallback cache when `owod` is absent.
(function () {
  const FALLBACK_STORAGE_KEY = 'control-panel-theme';
  const CHOICES = [['system', 'System'], ['light', 'Light'], ['dark', 'Dark']];
  const LIGHT_PRESETS = new Set(['slate_light', 'monochrome_light']);
  const DARK_PRESETS = new Set([
    'owo_brass', 'midnight', 'nord', 'gruvbox', 'catppuccin', 'tokyo_night', 'monochrome_dark',
  ]);
  const valid = (value) => CHOICES.some(([choice]) => choice === value);

  const presetToChoice = (preset, followSystem) => {
    if (followSystem === true) return 'system';
    if (LIGHT_PRESETS.has(preset)) return 'light';
    if (DARK_PRESETS.has(preset)) return 'dark';
    return 'system';
  };

  const choiceToThemeSetPayload = (choice) => {
    if (choice === 'light') return { preset: 'slate_light', follow_system: false };
    if (choice === 'dark') return { preset: 'owo_brass', follow_system: false };
    return { preset: 'owo_brass', follow_system: true };
  };

  const hasLiveHost = (host) =>
    Boolean(host && typeof host.call === 'function' && (typeof host.transport !== 'function' || host.transport() !== 'offline'));

  const createThemeController = ({ doc, storage, host } = {}) => {
    const readFallback = () => {
      try {
        const value = storage && storage.getItem(FALLBACK_STORAGE_KEY);
        return valid(value) ? value : 'system';
      } catch (err) {
        return 'system';
      }
    };

    const writeFallback = (choice) => {
      try {
        if (storage) storage.setItem(FALLBACK_STORAGE_KEY, choice);
      } catch (err) {
        console.warn('theme fallback cache not saved', err);
      }
    };

    let current = readFallback();

    const apply = () => {
      if (!doc || !doc.documentElement) return;
      if (current === 'system') doc.documentElement.removeAttribute('data-theme');
      else doc.documentElement.setAttribute('data-theme', current);
      if (typeof doc.querySelectorAll === 'function') {
        doc.querySelectorAll('[data-theme-pick]').forEach((b) =>
          b.setAttribute('aria-pressed', String(b.dataset.themePick === current)));
      }
    };

    const applyHostEvent = (payload) => {
      if (!payload || typeof payload !== 'object') return;
      const choice = payload.choice && valid(payload.choice)
        ? payload.choice
        : presetToChoice(payload.preset, payload.follow_system);
      current = choice;
      writeFallback(choice);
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

    const pick = async (choice) => {
      if (!valid(choice)) return;
      current = choice;
      writeFallback(choice);
      apply();
      if (hasLiveHost(host)) {
        const payload = choiceToThemeSetPayload(choice);
        try {
          await host.call('/api/theme', payload);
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

    const renderSwitch = () => `<div class="theme-switch" role="group" aria-label="Theme">${CHOICES.map(([choice, label]) =>
      `<button type="button" data-theme-pick="${choice}" aria-pressed="${choice === current}">${label}</button>`).join('')}</div>`;

    const stop = () => {
      if (doc && doc.documentElement && typeof doc.documentElement.removeEventListener === 'function') {
        doc.documentElement.removeEventListener('owo:theme-change', onThemeChange);
      }
    };

    return { current: () => current, pick, syncFromHost, applyHostEvent, renderSwitch, stop };
  };

  const api = { CHOICES, presetToChoice, choiceToThemeSetPayload, createThemeController };
  if (typeof module === 'object' && module.exports) {
    module.exports = api;
  } else if (typeof window === 'object' && typeof document === 'object') {
    const controller = createThemeController({
      doc: document,
      storage: typeof localStorage === 'object' ? localStorage : null,
      host: window.OwOUI || null,
    });
    document.addEventListener('click', (event) => {
      const button = event.target.closest && event.target.closest('[data-theme-pick]');
      if (button) controller.pick(button.dataset.themePick);
    });
    controller.syncFromHost();
    window.cpTheme = controller;
    window.themeSwitch = controller.renderSwitch;
  }
})();
