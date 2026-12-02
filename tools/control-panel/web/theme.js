// The System / Light / Dark switch the stepper and the control panel share. One stored choice for both.
// System leaves <html> bare so prefers-color-scheme decides; Light and Dark set data-theme on <html>.
(function () {
  const KEY = 'control-panel-theme';
  const CHOICES = [['system', 'System'], ['light', 'Light'], ['dark', 'Dark']];
  const valid = (value) => CHOICES.some(([choice]) => choice === value);

  const readStored = () => {
    try {
      const value = localStorage.getItem(KEY);
      return valid(value) ? value : 'system';
    } catch (err) {
      return 'system';
    }
  };

  let current = readStored();

  const apply = () => {
    if (current === 'system') document.documentElement.removeAttribute('data-theme');
    else document.documentElement.setAttribute('data-theme', current);
    document.querySelectorAll('[data-theme-pick]').forEach((b) => b.setAttribute('aria-pressed', String(b.dataset.themePick === current)));
  };

  const pick = (choice) => {
    if (!valid(choice)) return;
    current = choice;
    try { localStorage.setItem(KEY, choice); } catch (err) { console.warn('theme choice not saved', err); }
    apply();
  };

  document.addEventListener('click', (event) => {
    const button = event.target.closest && event.target.closest('[data-theme-pick]');
    if (button) pick(button.dataset.themePick);
  });

  apply();

  // The switch's markup; each view styles .theme-switch with its own tokens.
  window.themeSwitch = () => `<div class="theme-switch" role="group" aria-label="Theme">${CHOICES.map(([choice, label]) =>
    `<button type="button" data-theme-pick="${choice}" aria-pressed="${choice === current}">${label}</button>`).join('')}</div>`;
})();
