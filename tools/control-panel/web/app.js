// Routes: #principles (and #panel) open Core Principles & Workflow; #doctor, #update, and #install open Doctor & Setup.
// A route only picks the view: the agent decides what runs, so a route with no live host stays calm and readable.
// Also shows the connection: "Disconnected - retrying" while the server is down, and an ended session on a 403.
(function () {
  const ROUTES = {
    principles: { view: 'principles', css: 'panel.css', flow: 'panel' },
    panel: { view: 'principles', css: 'panel.css', flow: 'panel' },
    doctor: { view: 'panel', css: 'panel.css', flow: 'doctor' },
    update: { view: 'panel', css: 'panel.css', flow: 'update' },
    install: { view: 'panel', css: 'panel.css', flow: 'install' },
  };
  const HINTS = {
    principles: 'Ask your agent to open the control panel.',
    panel: 'Ask your agent to open the control panel.',
    update: 'Ask your agent to run update.',
    doctor: 'Ask your agent to run doctor.',
    install: 'Ask your agent to run the install.',
  };
  const HINT_AFTER_MS = 4000;
  const routeOf = () => {
    const name = location.hash.slice(1).toLowerCase();
    return name in ROUTES ? name : 'principles';
  };

  const boot = () => {
    if (window.OwOUI && typeof window.OwOUI.syncEmbeddedMode === 'function') {
      window.OwOUI.syncEmbeddedMode();
    }
    const { esc, createBridge, detectOwoUiHost, createOwoUiTransport } = window.cp;
    const owoUiHost = detectOwoUiHost(window);
    const hostBridge = window.owoHarnessBridge || (owoUiHost ? createOwoUiTransport(owoUiHost) : null);
    const css = document.getElementById('view-css');
    const notice = document.getElementById('cp-notice');
    let bridge = null;
    let connection = 'live';
    let hintDue = false;
    let hintTimer = null;

    const noticeFor = (route) => {
      if (connection === 'ended') return { tone: 'ended', title: 'This session has ended', text: 'Reopen the Harness panel via `owo ui harness`.' };
      const target = ROUTES[route];
      const hello = bridge.state().hello;
      if (connection === 'disconnected') {
        if (target.view === 'principles' && !hello) return null;
        return { tone: 'down', title: 'Disconnected - retrying', text: 'Waiting for `owo ui` / `owod` to answer. This panel reconnects by itself.' };
      }
      if (!hostBridge) return null;
      if (hintDue && (!hello || hello.flow !== target.flow)) return { tone: 'hint', title: 'Nothing running here yet', text: HINTS[route] };
      return null;
    };

    const showNotice = () => {
      const shown = noticeFor(routeOf());
      notice.hidden = !shown;
      if (!shown) return;
      notice.className = `cp-notice is-${shown.tone}`;
      notice.innerHTML = `<div class="cp-notice-card" role="${shown.tone === 'hint' ? 'status' : 'alert'}"><b>${esc(shown.title)}</b><span>${esc(shown.text)}</span></div>`;
    };

    // The stepper's Done button returns to Core Principles & Workflow.
    window.openControlPanel = () => { location.hash = '#principles'; };

    const mount = () => {
      const route = routeOf();
      const target = ROUTES[route];
      if (bridge) bridge.stop();
      clearTimeout(hintTimer);
      hintDue = false;
      if (connection !== 'ended') connection = 'live';
      document.documentElement.classList.remove('p-sheet-open');
      const mine = createBridge({
        flow: target.flow,
        hostBridge,
        onTheme: (event) => { if (window.cpTheme) window.cpTheme.applyHostEvent(event); },
        onStatus: (status) => { if (bridge === mine) { connection = status; showNotice(); } },
      });
      bridge = mine;
      window.bridge = mine;
      css.href = target.css;
      const old = document.getElementById('root');
      const fresh = old.cloneNode(false);  // a fresh node drops the old view's listeners
      old.replaceWith(fresh);
      window.cpViews[target.view](fresh, mine, route);
      mine.subscribe(showNotice);
      hintTimer = setTimeout(() => { hintDue = true; showNotice(); }, HINT_AFTER_MS);
      showNotice();
      if (hostBridge) mine.start();
    };

    window.addEventListener('hashchange', mount);
    mount();
  };

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();
})();
