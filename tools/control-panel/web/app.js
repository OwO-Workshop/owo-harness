// Routes: #install is the stepper; #panel, #update and #doctor are the control panel. A route only picks the view:
// the agent decides what runs, so a route with no events for its flow shows a hint to ask the agent.
// Also shows the connection: "Disconnected - retrying" while the server is down, and an ended session on a 403.
(function () {
  const ROUTES = { install: 'stepper', panel: 'panel', update: 'panel', doctor: 'panel' };
  const HINTS = {
    install: 'Ask your agent to run the install.',
    panel: 'Ask your agent to open the control panel.',
    update: 'Ask your agent to run update.',
    doctor: 'Ask your agent to run doctor.',
  };
  const HINT_AFTER_MS = 4000;
  const token = new URLSearchParams(location.search).get('t') || '';
  const routeOf = () => { const name = location.hash.slice(1); return name in ROUTES ? name : 'panel'; };

  const boot = () => {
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
      if (connection === 'disconnected') return { tone: 'down', title: 'Disconnected - retrying', text: 'Waiting for `owo ui` / `owod` to answer. This panel reconnects by itself.' };
      const hello = bridge.state().hello;
      if (hintDue && (!hello || hello.flow !== route)) return { tone: 'hint', title: 'Nothing running here yet', text: HINTS[route] };
      return null;
    };

    const showNotice = () => {
      const shown = noticeFor(routeOf());
      notice.hidden = !shown;
      if (!shown) return;
      notice.className = `cp-notice is-${shown.tone}`;
      notice.innerHTML = `<div class="cp-notice-card" role="${shown.tone === 'hint' ? 'status' : 'alert'}"><b>${esc(shown.title)}</b><span>${esc(shown.text)}</span></div>`;
    };

    // The stepper's Done button. The agent opens the panel flow; until it does, the hint says so.
    window.openControlPanel = () => { location.hash = '#panel'; };

    const mount = () => {
      const route = routeOf();
      if (bridge) bridge.stop();
      clearTimeout(hintTimer);
      hintDue = false;
      if (connection !== 'ended') connection = 'live';
      document.documentElement.classList.remove('p-sheet-open');
      const mine = createBridge({
        flow: route,
        token,
        hostBridge,
        onTheme: (event) => { if (window.cpTheme) window.cpTheme.applyHostEvent(event); },
        onStatus: (status) => { if (bridge === mine) { connection = status; showNotice(); } },
      });
      bridge = mine;
      window.bridge = mine;
      css.href = `${ROUTES[route]}.css`;
      const old = document.getElementById('root');
      const fresh = old.cloneNode(false);  // a fresh node drops the old view's listeners
      old.replaceWith(fresh);
      window.cpViews[ROUTES[route]](fresh, mine, route);
      mine.subscribe(showNotice);
      hintTimer = setTimeout(() => { hintDue = true; showNotice(); }, HINT_AFTER_MS);
      showNotice();
      if (hostBridge || token) mine.start();
    };

    window.addEventListener('hashchange', mount);
    mount();
  };

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();
})();
