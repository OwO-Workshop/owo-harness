// The control panel. One tile per area of the agentic setup, filled by `panel` events; a tile opens a drawer
// (a bottom sheet on a phone) with its details, any question, an instruction box with Run, the live run log,
// and what the step is for. Used by #panel, #update and #doctor.
// Every value from an event is agent text, so it goes through esc before it touches innerHTML.
window.cpViews = window.cpViews || {};

window.cpViews.panel = (root, bridge, route) => {
  const { esc, answerValue, nextPick, workflowNavHtml, mountHarnessBadge, restoreFocus } = window.cp;
  const list = (value) => (Array.isArray(value) ? value : []);
  const COLUMNS = [
    { title: 'Your files', areas: ['context', 'machine', 'repos'] },
    { title: 'Agent home', areas: ['rules', 'skills', 'packs', 'hooks'] },
    { title: 'Around it', areas: ['tools', 'left'] },
  ];
  const KNOWN = COLUMNS.flatMap((c) => c.areas);
  const PILL = { __proto__: null, ok: 'ok', running: 'running', needs: 'needs you', failed: 'finding', unverified: 'unverified', idle: 'idle', todo: 'to do' };
  const CHANGE_WORD = { __proto__: null, create: 'new', modify: 'changed', delete: 'removed', backup: 'backed up', link: 'linked' };
  const PLACEHOLDER = {
    __proto__: null,
    rules: 'e.g. Add a rule: never force-push to a shared branch',
    skills: 'e.g. Relink every skill and clear out the strays I don\'t keep',
    machine: 'e.g. Set BRANCH_HANDLE to alex',
    left: 'e.g. Walk me through binding the macro keys',
  };

  const DOCTOR_CHECKS = [
    { id: 'owo-home', num: '01', title: '$OWO_HOME & Permissions', detail: 'Mode 0700 home directory, non-symlink, and 0600 machine.env.', areas: ['machine', 'context'], primaryArea: 'machine', fix: 'chmod 700 "$OWO_HOME" && chmod 600 "$OWO_HOME/machine.env"' },
    { id: 'checkout', num: '02', title: 'Harness Checkout', detail: 'Pull-only $OWO_HOME/harness/ clone is clean and up to date.', areas: ['repos'], primaryArea: 'repos', fix: 'owo harness sync' },
    { id: 'rules', num: '03', title: 'Rules & Guides', detail: 'rules/AGENTS.md and guides/ linked across installed coding agents.', areas: ['rules'], primaryArea: 'rules', fix: 'owo harness sync --rules' },
    { id: 'skills', num: '04', title: 'Skills & Packs', detail: 'Canonical agentskills.io skills linked with zero stray symlinks.', areas: ['skills', 'packs'], primaryArea: 'skills', fix: 'owo harness sync --skills' },
    { id: 'hooks', num: '05', title: 'Guard Hooks', detail: 'secret-guard.sh (RULE-036) and git-guard.sh active and executable.', areas: ['hooks'], primaryArea: 'hooks', fix: 'chmod +x scripts/secret-guard.sh scripts/git-guard.sh' },
    { id: 'tools', num: '06', title: 'CLI & Local Tools', detail: 'owo, control-panel, owo-monitor, artifact, and ticket binaries healthy.', areas: ['tools'], primaryArea: 'tools', fix: 'bash scripts/ci.sh --check' },
    { id: 'secrets', num: '07', title: 'Secrets Boundary', detail: 'credentials/ and secret-access/ stay outside git and pass leak checks.', areas: ['credentials', 'left'], primaryArea: 'left', fix: 'owo harness doctor --secrets' },
    { id: 'bridge', num: '08', title: 'OwO Mux & MCP Bridge', detail: 'owo-ctl/v1 AF_UNIX socket (0600) and owo_harness_* MCP parity.', areas: ['mux', 'mcp'], primaryArea: 'tools', fix: 'owo control status' },
  ];
  const SETUP_PHASES = [
    { num: '1', label: 'Check machine', sub: 'Inspect OS, $OWO_HOME, and agent CLIs' },
    { num: '2', label: 'Your setup', sub: 'Confirm paths, harnesses, and defaults' },
    { num: '3', label: 'Review plan', sub: 'Inspect exact links and file changes' },
    { num: '4', label: 'Install', sub: 'Apply links, guards, and local tools' },
    { num: '5', label: 'Verify & finish', sub: 'Run 8-point Doctor and confirm green' },
  ];

  // Things only this view tracks: the open drawer, drafts, picks, keep boxes, ticks on Left for you, and setup expansion.
  // Keyed by agent ids, so no prototype: an id like __proto__ is just a key.
  const map = () => Object.create(null);
  const ui = { open: null, setupOpen: route === 'install', unsubSetup: null, drafts: map(), picks: map(), keep: map(), leftDone: map(), context: map(), itemOther: map(), itemValue: map(), scrollToRun: false, asking: null };

  // ---- reading the state ----
  const areasOf = (s) => {
    const extra = [...Object.keys(s.panels), ...s.questions.map((q) => q.area)].filter((a) => a && !KNOWN.includes(a));
    return COLUMNS.map((c, i) => ({ ...c, areas: [...c.areas, ...(i === 2 ? [...new Set(extra)] : [])] }));
  };
  const panelOf = (s, area) => s.panels[area] || { area, title: area, summary: '', items: [], about: '' };
  const findings = (s, area) => panelOf(s, area).items.filter((i) => i.finding);
  const leftOpen = (s) => s.leftForYou.filter((i) => !i.done && !ui.leftDone[i.what]);

  const runOf = (s, area) => {
    const ins = s.instructions.filter((i) => i.area === area && i.run !== false).pop();
    if (!ins) return null;
    const after = (x) => x.area === area && x.seq > ins.seq;
    const steps = s.steps.filter(after);
    const asking = s.questions.some((q) => q.area === area);
    // Going until the agent finishes its steps; with no steps, until it sends this panel back.
    const answered = (s.panels[area] || {}).seq > ins.seq;
    const going = asking || steps.some((st) => st.status === 'running' || st.status === 'queued') || (!steps.length && !answered);
    return { ins, steps, logs: s.logs.filter(after), diffs: s.diffs.flatMap((d) => (d.seq > ins.seq ? d.items : [])).filter((i) => i.area === area), going };
  };

  const statusOf = (s, area) => {
    if (s.questions.some((q) => q.area === area)) return 'needs';
    const run = runOf(s, area);
    if ((run && run.going) || s.steps.some((st) => st.area === area && st.status === 'running')) return 'running';
    if (area === 'left') return leftOpen(s).length ? 'todo' : 'ok';
    return panelOf(s, area).status || 'idle';
  };
  const pillText = (s, area, status) => {
    if (status === 'failed') { const n = findings(s, area).length || 1; return `${n} finding${n === 1 ? '' : 's'}`; }
    if (status === 'todo') return `${leftOpen(s).length} to do`;
    return PILL[status] || status;
  };

  const keepSet = (s, area) => {
    const removable = panelOf(s, area).items.filter((i) => i.removable);
    if (!ui.keep[area]) ui.keep[area] = new Set(removable.filter((i) => i.kept).map((i) => i.id));
    return ui.keep[area];
  };

  const upstreamItems = (s, area) => s.diffs.filter((d) => d.upstream).flatMap((d) => d.items).filter((i) => i.area === area);

  // ---- shell ----
  const flowOf = (s) => (s.hello ? s.hello.flow : route);

  const header = (s) => {
    const h = s.hello;
    const meta = h ? `${esc(h.machine)} · ${esc(h.harness)} ${esc(h.harnessVersion)}` : 'Doctor & Setup · local harness health';
    return `<header class="owo-topbar p-head"><div class="p-head-inner">
      <div class="p-head-left">
        <div class="p-meta">${meta}</div>
      </div>
      <div class="owo-topbar-actions">${window.themeSwitch ? window.themeSwitch() : ''}</div>
    </div></header>
    ${workflowNavHtml(route)}`;
  };

  const doctorCheckState = (s, check) => {
    const matched = check.areas.filter((a) => s.panels[a] || s.questions.some((q) => q.area === a));
    if (!matched.length) {
      return { status: 'unverified', label: 'unverified', detail: check.detail, fix: check.fix, area: check.primaryArea };
    }
    const areaFindings = matched.flatMap((a) => findings(s, a));
    const statuses = matched.map((a) => statusOf(s, a));
    let status = 'pass';
    if (statuses.includes('failed') || areaFindings.length) status = 'fail';
    else if (statuses.includes('needs') || statuses.includes('todo') || statuses.includes('running')) status = 'warn';
    else if (!statuses.includes('ok')) status = 'unverified';
    const liveSummary = matched.map((a) => panelOf(s, a).summary).filter(Boolean).join(' · ');
    const fixText = areaFindings.length ? `${areaFindings[0].label} — ${areaFindings[0].detail}` : check.fix;
    return {
      status,
      label: status,
      detail: liveSummary || check.detail,
      fix: fixText,
      area: matched[0],
    };
  };

  const doctorChecklistHtml = (s) => {
    const rows = DOCTOR_CHECKS.map((check) => ({ check, state: doctorCheckState(s, check) }));
    const counts = { pass: 0, warn: 0, fail: 0, unverified: 0 };
    rows.forEach(({ state }) => { counts[state.status] = (counts[state.status] || 0) + 1; });
    const summaryText = `${counts.pass}/8 passing · ${counts.warn} warn · ${counts.fail} fail${counts.unverified ? ` · ${counts.unverified} unverified` : ''}`;
    return `<section class="doc-checklist" aria-label="8-point Doctor checklist">
      <header class="doc-section-head">
        <div>
          <h1 class="doc-title">8-Point Doctor Checklist</h1>
          <p class="doc-subtitle">${esc(summaryText)}</p>
        </div>
        <div class="doc-head-actions">
          <button type="button" class="p-btn p-btn-primary" data-rerun-doctor>Run 8-Point Doctor</button>
        </div>
      </header>
      <ol class="doc-list">
        ${rows.map(({ check, state }) => `<li class="doc-item is-${esc(state.status)}">
          <span class="doc-num" aria-hidden="true">${esc(check.num)}</span>
          <div class="doc-item-body">
            <div class="doc-item-top">
              <strong class="doc-item-title">${esc(check.title)}</strong>
              <span class="doc-badge doc-badge-${esc(state.status)}">${esc(state.label)}</span>
            </div>
            <p class="doc-item-detail">${esc(state.detail)}</p>
            <div class="doc-item-fix"><span class="doc-fix-label">Fix:</span> <code>${esc(state.fix)}</code></div>
          </div>
          <div class="doc-item-actions">
            <button type="button" class="p-btn p-btn-quiet" data-open="${esc(state.area)}">${state.status === 'fail' ? 'Fix' : 'Details'}</button>
          </div>
        </li>`).join('')}
      </ol>
    </section>`;
  };

  const setupSectionHtml = (s) => {
    const activeSteps = s.steps.length;
    const doneSteps = s.steps.filter((st) => ['done', 'skipped'].includes(st.status)).length;
    const statusLine = activeSteps
      ? `${doneSteps}/${activeSteps} setup steps completed`
      : 'Walk through machine checks, harness links, and verification in 5 guided steps.';
    return `<section class="doc-setup-section" aria-label="Setup stepper">
      <header class="doc-section-head">
        <div>
          <h2 class="doc-title">Setup Stepper</h2>
          <p class="doc-subtitle">${esc(statusLine)}</p>
        </div>
        <div class="doc-head-actions">
          <button type="button" class="p-btn" data-toggle-setup aria-expanded="${ui.setupOpen ? 'true' : 'false'}">${ui.setupOpen ? 'Collapse Stepper' : 'Open Setup Stepper'}</button>
        </div>
      </header>
      <ol class="doc-setup-rail">
        ${SETUP_PHASES.map((phase) => `<li class="doc-setup-step">
          <span class="doc-setup-dot" aria-hidden="true">${esc(phase.num)}</span>
          <div>
            <strong>${esc(phase.label)}</strong>
            <span>${esc(phase.sub)}</span>
          </div>
        </li>`).join('')}
      </ol>
      ${ui.setupOpen ? '<div class="doc-setup-mount" data-setup-mount></div>' : ''}
    </section>`;
  };

  const progressPct = (s) => {
    const steps = s.steps.filter((st) => !/^run-/.test(st.id));
    if (!steps.length) return null;
    const finished = steps.filter((st) => ['done', 'skipped', 'failed'].includes(st.status)).length;
    return s.done ? 100 : Math.round((finished / steps.length) * 100);
  };

  const progress = (s) => {
    const pct = progressPct(s);
    if (pct === null) return '';
    return `<div class="p-progress" role="progressbar" aria-label="Workflow progress" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${pct}"><div class="p-progress-fill ${s.done ? 'is-done' : ''}"></div></div>`;
  };

  const banner = (s) => {
    const blocking = s.questions.find((q) => q.blocking);
    const flow = flowOf(s);
    const totalFindings = Object.keys(s.panels).reduce((n, area) => n + findings(s, area).length, 0);
    const running = s.steps.find((st) => st.status === 'running' && !/^run-/.test(st.id));
    let tone = 'info';
    let title;
    let text;
    let action = '';
    if (blocking) {
      tone = 'needs'; title = 'The agent is asking'; text = `${blocking.prompt} · ${panelOf(s, blocking.area).title}`;
      action = `<button class="p-btn p-btn-primary" data-open="${esc(blocking.area)}">Open</button>`;
    } else if (flow === 'doctor') {
      tone = s.done ? (totalFindings ? 'failed' : 'ok') : 'info';
      const plural = `${totalFindings} finding${totalFindings === 1 ? '' : 's'}`;
      title = s.done ? (totalFindings ? (s.instructions.length ? `${plural} left` : `${plural} · nothing was changed`) : 'All clear - every finding is fixed') : 'Doctor is checking every panel';
      text = s.done ? (totalFindings ? 'Open a red panel and press Fix, or write your own instruction, then Run.' : 'Every finding is fixed.') : (running ? `${running.title} - ${running.detail || ''}` : 'checks only - nothing changes unless you press Run');
    } else if (flow === 'update') {
      tone = s.done ? 'ok' : 'info';
      const touched = [...new Set(s.diffs.filter((d) => d.upstream).flatMap((d) => d.items.map((i) => panelOf(s, i.area).title)))];
      title = s.done ? s.done.summary : 'Updating the harness';
      text = touched.length ? `This update touches ${touched.join(', ')}.` : 'reading upstream…';
    } else {
      tone = 'ok';
      const open = leftOpen(s).length;
      title = s.hello && s.hello.from === 'install' ? 'Installed just now. This is your control panel.' : 'Everything is installed and checks out.';
      text = `${open ? `${open} thing${open === 1 ? '' : 's'} left for you. ` : ''}Open any panel to see it, tell the agent what to change, and press Run.`;
      if (open) action = '<button class="p-btn" data-open="left">Left for you</button>';
    }
    return `<div class="p-banner is-${tone}" role="status" aria-live="polite"><div class="p-banner-main"><b>${esc(title)}</b><span>${esc(text)}</span></div>${action}</div>`;
  };

  const tile = (s, area) => {
    const p = panelOf(s, area);
    const status = statusOf(s, area);
    const run = runOf(s, area);
    const q = s.questions.find((x) => x.area === area);
    const lastLog = run && run.going ? run.logs[run.logs.length - 1] : null;
    const runningStep = s.steps.find((st) => st.area === area && st.status === 'running');
    const preview = area === 'left'
      ? leftOpen(s).slice(0, 3).map((i) => `<li>${esc(i.what)}</li>`).join('')
      : p.items.filter((i) => !i.finding).slice(0, 3).map((i) => `<li><code>${esc(i.label)}</code></li>`).join('');
    const more = area === 'left' ? leftOpen(s).length - 3 : p.items.filter((i) => !i.finding).length - 3;
    const chips = [...new Set(upstreamItems(s, area).map((i) => `${CHANGE_WORD[i.change] || i.change} upstream`))];
    return `<article class="p-tile is-${esc(status)} ${ui.open === area ? 'is-open' : ''}" data-open="${esc(area)}" tabindex="0" role="button" aria-label="${esc(p.title)}">
      <header><h3>${esc(p.title)}</h3><span class="p-pill p-pill-${esc(status)}">${esc(pillText(s, area, status))}</span></header>
      ${p.summary ? `<p class="p-tile-summary">${esc(p.summary)}</p>` : ''}
      ${chips.length ? `<div class="p-chips">${chips.map((c) => `<span class="p-chip">${esc(c)}</span>`).join('')}</div>` : ''}
      ${q ? `<div class="p-ask"><span>${esc(q.prompt)}</span><b>Answer →</b></div>` : ''}
      ${findings(s, area).map((f) => `<div class="p-finding"><b>${esc(f.label)}</b><span>${esc(f.detail)}</span></div>`).join('')}
      ${status === 'running' ? `<div class="p-live"><span class="p-pulse" aria-hidden="true"></span><code>${esc(lastLog ? lastLog.text : (runningStep ? `${runningStep.title} - ${runningStep.detail || ''}` : 'sent - waiting for the agent'))}</code></div>` : ''}
      ${preview ? `<ul class="p-preview">${preview}${more > 0 ? `<li class="p-muted">+ ${more} more</li>` : ''}</ul>` : ''}
    </article>`;
  };

  // ---- drawer ----
  const checkIcon = { __proto__: null, pass: '✓', fail: '✕', unverified: '?' };
  const stepsHtml = (steps) => (steps.length ? `<ol class="p-steps">${steps.map((st) => `
    <li class="is-${esc(st.status)}"><span class="p-dot" aria-hidden="true"></span><div><b>${esc(st.title)}</b> <small>${esc(st.status)}${st.detail ? ` · ${esc(st.detail)}` : ''}</small>
      ${list(st.check).length ? `<ul class="p-checks">${st.check.map((c) => `<li class="is-${esc(c.result)}"><span>${checkIcon[c.result] || '·'}</span><code>${esc(c.part)}</code><small>${esc(c.output)}</small></li>`).join('')}</ul>` : ''}
    </div></li>`).join('')}</ol>` : '');

  const changesHtml = (items) => (items.length ? `<ul class="p-changes">${items.map((i) => `
    <li><span class="p-chg p-chg-${esc(i.change)}">${esc(CHANGE_WORD[i.change] || i.change)}</span><code>${esc(i.path)}</code>
    <small>${i.before ? `<s>${esc(i.before)}</s>${i.after ? ' → ' : ''}` : ''}${esc(i.after || '')}</small></li>`).join('')}</ul>` : '');

  const itemsHtml = (s, area) => {
    if (area === 'left') {
      return s.leftForYou.length ? `<ul class="p-items">${s.leftForYou.map((i) => {
        const done = i.done || ui.leftDone[i.what];
        return `<li class="${done ? 'is-done' : ''}"><label class="p-check"><input type="checkbox" data-left="${esc(i.what)}" ${done ? 'checked' : ''} ${i.done ? 'disabled' : ''}><span class="p-box" aria-hidden="true"></span></label>
          <div><b>${esc(i.what)}</b><code>${esc(i.command)}</code><small>${esc(i.why)}</small></div></li>`;
      }).join('')}</ul>` : '<p class="p-muted">Nothing left for you.</p>';
    }
    const items = panelOf(s, area).items;
    const keep = keepSet(s, area);
    const removable = items.filter((i) => i.removable);
    const allKept = removable.length && removable.every((i) => keep.has(i.id));
    return `${removable.length ? `<label class="p-keepall"><span class="p-check"><input type="checkbox" data-keepall="${esc(area)}" ${allKept ? 'checked' : ''}><span class="p-box" aria-hidden="true"></span></span>
        <span><b>Keep everything</b><small>A run may remove or replace what isn't kept. ${keep.size} of ${removable.length} kept.</small></span></label>` : ''}
      <ul class="p-items">${items.map((i) => `<li class="${i.finding ? 'is-finding' : ''}">
        ${i.removable ? `<label class="p-check" title="Keep"><input type="checkbox" data-keep="${esc(i.id)}" ${keep.has(i.id) ? 'checked' : ''} aria-label="Keep ${esc(i.label)}"><span class="p-box" aria-hidden="true"></span></label>` : `<span class="p-bullet ${i.finding ? 'is-finding' : ''}" aria-hidden="true"></span>`}
        <div><b>${esc(i.label)}</b><small>${esc(i.detail)}${i.removable ? ` · <em>${keep.has(i.id) ? 'kept' : 'can be removed'}</em>` : ''}</small>
        ${Array.isArray(i.options) ? itemPick(i) : ''}
        ${i.finding ? `<button class="p-link" data-fix="${esc(i.id)}">Fix with the agent →</button>` : ''}</div></li>`).join('')}</ul>`;
  };

  // An item with options is an editable value: pick one, or Other to type your own. Picking runs "Set KEY to value".
  const itemValues = (i) => {
    const value = ui.itemValue[i.id] ?? i.value ?? '';
    return i.multi ? String(value).split(/\s+/).filter(Boolean) : [String(value)];
  };
  const itemPick = (i) => {
    const values = itemValues(i);
    const known = i.options.map((o) => o.value);
    const typed = values.filter((v) => v && !known.includes(v)).map((v) => ({ value: v, label: v }));
    return `<div class="p-picks" role="group" aria-label="${esc(i.label)}">${[...i.options, ...typed].map((o) => `
      <button type="button" class="p-pick" data-itempick="${esc(i.id)}" data-v="${esc(o.value)}" aria-pressed="${values.includes(o.value)}" ${o.disabled ? 'disabled' : ''} title="${esc(o.detail || '')}">${esc(o.label)}</button>`).join('')}
      <button type="button" class="p-pick p-pick-other" data-itemother="${esc(i.id)}" aria-pressed="${!!ui.itemOther[i.id]}">Other…</button></div>
      ${ui.itemOther[i.id] ? `<div class="p-row p-other"><input class="p-input" data-key="itemother:${esc(i.id)}" value="${esc(ui.drafts[`itemother:${i.id}`] || '')}" placeholder="Your own value - Enter sets it" aria-label="Other ${esc(i.label)}">
        <button type="button" class="p-btn" data-itemsend="${esc(i.id)}">Set</button></div>` : ''}`;
  };

  const OTHER = '__other';
  const questionHtml = (q) => {
    const picked = q.id in ui.picks ? ui.picks[q.id] : q.default;
    const on = (v) => (Array.isArray(picked) ? picked.includes(v) : picked === v);
    const input = q.kind === 'text'
      ? `<input class="p-input" data-key="answer:${esc(q.id)}" value="${esc(ui.drafts[`answer:${q.id}`] ?? q.default ?? '')}" placeholder="Your answer">`
      : `<div class="p-opts">${[...(q.options || []), { value: OTHER, label: 'Other…', detail: q.kind === 'multi' ? 'Add one of your own' : 'Type your own answer' }].map((o) => `<label class="p-opt ${on(o.value) ? 'is-on' : ''} ${o.value === OTHER ? 'p-opt-other' : ''}">
          <input type="${q.kind === 'multi' ? 'checkbox' : 'radio'}" name="pick:${esc(q.id)}" value="${esc(o.value)}" ${on(o.value) ? 'checked' : ''}>
          <span><b>${esc(o.label)}</b>${o.detail ? `<small>${esc(o.detail)}</small>` : ''}</span></label>`).join('')}
          ${on(OTHER) ? `<input class="p-input" data-key="other:${esc(q.id)}" value="${esc(ui.drafts[`other:${q.id}`] || '')}" placeholder="Your own answer" aria-label="Other answer">` : ''}</div>`;
    const contextOpen = ui.context[q.id] || ui.drafts[`note:${q.id}`];
    return `<form class="p-question" data-question="${esc(q.id)}">
      <div class="p-eyebrow">${q.blocking ? 'The agent is waiting on you' : 'Optional - the agent carries on without it'}</div>
      <h4>${esc(q.prompt)}</h4>${q.context ? `<p class="p-muted">${esc(q.context)}</p>` : ''}
      ${input}
      ${contextOpen ? `<label class="p-field"><span>Context <small>optional - sent with your answer</small></span>
        <input class="p-input" data-key="note:${esc(q.id)}" value="${esc(ui.drafts[`note:${q.id}`] || '')}" placeholder="Why, or anything the agent should know"></label>`
        : `<button type="button" class="p-link p-ctx" data-ctx="${esc(q.id)}">Add context</button>`}
      <div class="p-row"><button class="p-btn p-btn-primary" type="submit">Send answer</button></div></form>`;
  };

  const drawerHtml = (s, area) => {
    const p = panelOf(s, area);
    const status = statusOf(s, area);
    const run = runOf(s, area);
    const runSteps = new Set(run ? run.steps.map((st) => st.id) : []);
    const steps = s.steps.filter((st) => st.area === area && !runSteps.has(st.id) && !/^run-/.test(st.id));
    const errors = s.errors.filter((e) => e.area === area && (status === 'failed' || status === 'running'));
    const runDiffItems = new Set(run ? run.diffs : []);
    const changes = s.diffs.filter((d) => !d.upstream).flatMap((d) => d.items).filter((i) => i.area === area && !runDiffItems.has(i));
    const upstream = upstreamItems(s, area);
    const qs = s.questions.filter((q) => q.area === area);
    const keepCount = area === 'left' ? 0 : keepSet(s, area).size;
    const going = run && run.going;
    return `<header class="p-drawer-head"><div><div class="p-eyebrow">${esc(area)}</div><h2>${esc(p.title)}</h2></div>
        <span class="p-pill p-pill-${esc(status)}">${esc(pillText(s, area, status))}</span>
        <button class="p-close" data-close aria-label="Close">✕</button></header>
      <div class="p-drawer-body">
        <section class="p-sec">
          <p class="p-summary">${esc(p.summary || 'No summary yet.')}</p>
          ${errors.map((e) => `<div class="p-error"><b>${esc(e.message)}</b><span>${esc(e.fix)}</span></div>`).join('')}
          ${stepsHtml(steps)}
        </section>
        <section class="p-sec"><h4>${area === 'left' ? 'Only you can do these' : 'What\'s here'}</h4>${itemsHtml(s, area)}
          ${upstream.length ? `<h4>Upstream changes</h4>${changesHtml(upstream)}` : ''}
          ${changes.length ? `<h4>Changes on disk</h4>${changesHtml(changes)}` : ''}</section>
        ${qs.map(questionHtml).join('')}
        <section class="p-sec p-instruct">
          <h4 class="p-sec-heading"><label for="ins-${esc(area)}">Instructions for the agent</label></h4>
          <textarea id="ins-${esc(area)}" class="p-input p-textarea" data-key="ins:${esc(area)}" rows="3" placeholder="${esc(PLACEHOLDER[area] || 'Tell the agent what to change, check or explain here')}">${esc(ui.drafts[`ins:${area}`] || '')}</textarea>
          <div class="p-row"><small class="p-muted">${area === 'left' ? 'The agent reads this with the list above.' : `Sent with this panel${keepCount ? ` and ${keepCount} kept item${keepCount === 1 ? '' : 's'}` : ''}.`}</small>
            <button class="p-btn p-btn-primary" data-run="${esc(area)}" ${going ? 'disabled' : ''}>${going ? 'Running…' : 'Run'}</button></div>
        </section>
        ${run ? `<section class="p-sec p-run ${going ? 'is-going' : ''}" aria-live="polite">
          <h4>${going ? '<span class="p-pulse" aria-hidden="true"></span> Running now' : 'Last run · finished'}</h4>
          <blockquote>${esc(run.ins.text)}</blockquote>
          ${stepsHtml(run.steps)}
          ${run.logs.length ? `<ol class="p-log">${run.logs.map((l) => `<li class="is-${esc(l.level)}">${esc(l.text)}</li>`).join('')}</ol>` : '<p class="p-muted">Sent. Waiting for the agent to pick it up.</p>'}
          ${changesHtml(run.diffs)}
        </section>` : ''}
        <section class="p-about"><h4>About this step</h4><p>${esc(p.about || 'The agent hasn\'t described this step yet.')}</p></section>
      </div>`;
  };

  const overlayMq = typeof window.matchMedia === 'function' ? window.matchMedia('(max-width: 1359px)') : null;
  const isOverlayDrawer = () => Boolean(overlayMq && overlayMq.matches);

  const syncOverlayState = () => {
    const modal = Boolean(ui.open) && isOverlayDrawer();
    document.documentElement.classList.toggle('p-sheet-open', modal);
    const drawer = root.querySelector('.p-drawer');
    if (drawer && typeof drawer.setAttribute === 'function') {
      if (modal) {
        drawer.setAttribute('role', 'dialog');
        drawer.setAttribute('aria-modal', 'true');
      } else {
        drawer.setAttribute('role', 'region');
        if (typeof drawer.removeAttribute === 'function') drawer.removeAttribute('aria-modal');
      }
    }
    const head = root.querySelector('.p-head');
    const page = root.querySelector('.p-page');
    if (head) head.inert = modal;
    if (page) page.inert = modal;
  };

  if (overlayMq && typeof overlayMq.addEventListener === 'function') {
    const onBreakpoint = () => {
      if (typeof document.body === 'object' && document.body && typeof document.body.contains === 'function' && !document.body.contains(root)) {
        overlayMq.removeEventListener('change', onBreakpoint);
        return;
      }
      syncOverlayState();
    };
    overlayMq.addEventListener('change', onBreakpoint);
  }

  const captureFocus = () => {
    const active = document.activeElement;
    if (!active || !root.contains(active)) return null;
    const d = active.dataset || {};
    if (d.key) return { sel: `[data-key="${CSS.escape(d.key)}"]`, caret: [active.selectionStart, active.selectionEnd] };
    if (d.keep) return { sel: `[data-keep="${CSS.escape(d.keep)}"]` };
    if (d.keepall) return { sel: `[data-keepall="${CSS.escape(d.keepall)}"]` };
    if (d.left) return { sel: `[data-left="${CSS.escape(d.left)}"]` };
    if (d.open) {
      const isTile = typeof active.matches === 'function' && active.matches('.p-tile');
      return { sel: isTile ? `.p-tile[data-open="${CSS.escape(d.open)}"]` : `.p-banner [data-open="${CSS.escape(d.open)}"]` };
    }
    if (d.run) return { sel: `[data-run="${CSS.escape(d.run)}"]` };
    if (d.fix) return { sel: `[data-fix="${CSS.escape(d.fix)}"]` };
    if (d.itempick) return { sel: `[data-itempick="${CSS.escape(d.itempick)}"][data-v="${CSS.escape(d.v || '')}"]` };
    if (d.itemother) return { sel: `[data-itemother="${CSS.escape(d.itemother)}"]` };
    if (d.ctx) return { sel: `[data-ctx="${CSS.escape(d.ctx)}"]` };
    if (active.hasAttribute && active.hasAttribute('data-close')) return { sel: '[data-close]' };
    if (active.hasAttribute && active.hasAttribute('data-theme-select')) return { sel: '[data-theme-select]' };
    if (active.name && active.value !== undefined) return { sel: `[name="${CSS.escape(active.name)}"][value="${CSS.escape(active.value)}"]` };
    if (active.tagName === 'A' && active.getAttribute) return { sel: `a[href="${CSS.escape(active.getAttribute('href') || '')}"]` };
    return null;
  };

  // ---- render ----
  const draw = () => {
    const s = bridge.state();
    if (ui.asking && s.questions.some((q) => q.id === ui.asking.id)) ui.open = ui.asking.area;
    ui.asking = null;
    const savedFocus = captureFocus();
    const oldBody = root.querySelector('.p-drawer-body');
    const scrollTop = oldBody ? oldBody.scrollTop : 0;
    const columns = areasOf(s)
      .map((c) => ({ ...c, activeAreas: c.areas.filter((a) => s.panels[a] || s.questions.some((q) => q.area === a)) }))
      .filter((c) => c.activeAreas.length > 0);
    const drawerRole = ui.open && isOverlayDrawer() ? 'role="dialog" aria-modal="true"' : 'role="region"';
    if (ui.unsubSetup) { ui.unsubSetup(); ui.unsubSetup = null; }
    root.innerHTML = `<div class="p-app ${ui.open ? 'has-drawer' : ''}">
      ${progress(s)}${header(s)}
      <div class="p-page">${banner(s)}
        ${doctorChecklistHtml(s)}
        ${columns.length ? `<section class="p-map" aria-label="Live harness panels">${columns.map((c) => `<section class="p-col"><h2 class="p-col-title">${esc(c.title)}</h2>
          ${c.activeAreas.map((a) => tile(s, a)).join('')}</section>`).join('')}</section>` : ''}
        ${setupSectionHtml(s)}
      </div>
      <aside class="p-drawer" ${drawerRole} aria-hidden="${!ui.open}" aria-label="Panel details">${ui.open ? drawerHtml(s, ui.open) : ''}</aside>
      <div class="p-scrim" data-close></div>
    </div>`;
    const pct = progressPct(s);
    const fill = root.querySelector('.p-progress-fill');
    if (pct !== null && fill && fill.style) fill.style.width = `${Math.max(pct, 2)}%`;
    mountHarnessBadge(root.querySelector('.owo-topbar-actions'));
    if (ui.setupOpen && window.cpViews && typeof window.cpViews.stepper === 'function') {
      const mountEl = root.querySelector('[data-setup-mount]');
      if (mountEl) ui.unsubSetup = window.cpViews.stepper(mountEl, bridge, 'install', { inline: true }) || null;
    }
    syncOverlayState();
    const body = root.querySelector('.p-drawer-body');
    if (body) body.scrollTop = scrollTop;
    const run = root.querySelector('.p-run');
    if (ui.scrollToRun && run) { run.scrollIntoView({ block: 'start' }); ui.scrollToRun = false; }
    if (ui.pendingFocus) {
      const target = root.querySelector(ui.pendingFocus);
      ui.pendingFocus = null;
      if (target && typeof target.focus === 'function') { target.focus(); return; }
    }
    restoreFocus(root, savedFocus);
  };

  let queued = false;
  // A render that throws on a malformed event is logged, and the last good screen stays up.
  const render = () => {
    try { draw(); } catch (err) {
      if (window.owoLog) window.owoLog.error('panel.render_failed', { error: String(err && err.message || err) });
      else console.error('the control panel could not render the latest event', err);
    }
  };
  const schedule = () => { if (!queued) { queued = true; requestAnimationFrame(() => { queued = false; render(); }); } };

  bridge.subscribe((event) => {
    // A blocking question opens its panel, unless you're typing in another one.
    // The agent's kept flags join your ticks; your ticks stay until you change them.
    if (event.type === 'panel' && ui.keep[event.area]) (event.items || []).filter((i) => i.removable && i.kept).forEach((i) => ui.keep[event.area].add(i.id));
    // It opens at the next render, and only if no answer came in the same batch (a reload replays old questions).
    if (event.type === 'question' && event.blocking && event.area && !(ui.open && root.querySelector('.p-drawer').contains(document.activeElement))) ui.asking = event;
    schedule();
  });

  // ---- actions ----
  const closeDrawer = () => {
    const prev = ui.open;
    if (!prev) return;
    ui.open = null;
    ui.pendingFocus = `.p-tile[data-open="${CSS.escape(prev)}"]`;
    render();
  };
  const openArea = (area) => {
    if (ui.open === area) { closeDrawer(); return; }
    ui.open = area;
    ui.pendingFocus = '[data-close]';
    render();
  };

  root.addEventListener('input', (e) => { if (e.target.dataset.key) ui.drafts[e.target.dataset.key] = e.target.value; });

  root.addEventListener('change', (e) => {
    const t = e.target;
    const s = bridge.state();
    if (t.name && t.name.startsWith('pick:')) {
      const id = t.name.slice(5);
      ui.picks[id] = t.type === 'checkbox' ? [...root.querySelectorAll(`[name="${CSS.escape(t.name)}"]:checked`)].map((x) => x.value) : t.value;
    } else if (t.dataset.keep) {
      const keep = keepSet(s, ui.open);
      if (t.checked) keep.add(t.dataset.keep); else keep.delete(t.dataset.keep);
    } else if (t.dataset.keepall) {
      const keep = keepSet(s, ui.open);
      panelOf(s, ui.open).items.filter((i) => i.removable).forEach((i) => (t.checked ? keep.add(i.id) : keep.delete(i.id)));
    } else if (t.dataset.left) {
      ui.leftDone[t.dataset.left] = t.checked;
    } else return;
    render();
  });

  root.addEventListener('click', (e) => {
    const t = e.target.closest('[data-run],[data-fix],[data-close],[data-open],[data-ctx],[data-itempick],[data-itemother],[data-itemsend],[data-toggle-setup],[data-rerun-doctor]');
    if (!t) return;
    if (t.hasAttribute('data-toggle-setup')) {
      ui.setupOpen = !ui.setupOpen;
      render();
      return;
    }
    if (t.hasAttribute('data-rerun-doctor')) {
      bridge.instruct('doctor', 'Run 8-point Doctor check across $OWO_HOME, rules, skills, guard hooks, CLI tools, secrets boundary, and OwO Mux bridge.', []);
      return;
    }
    if (t.dataset.ctx) {
      ui.context[t.dataset.ctx] = true;
      render();
      root.querySelector(`[data-key="note:${CSS.escape(t.dataset.ctx)}"]`).focus();
      return;
    }
    if (t.dataset.itemother) {
      ui.itemOther[t.dataset.itemother] = !ui.itemOther[t.dataset.itemother];
      render();
      const box = root.querySelector(`[data-key="itemother:${CSS.escape(t.dataset.itemother)}"]`);
      if (box) box.focus();
      return;
    }
    if (t.dataset.itempick || t.dataset.itemsend) {
      const area = ui.open;
      const item = panelOf(bridge.state(), area).items.find((i) => i.id === (t.dataset.itempick || t.dataset.itemsend));
      if (!item) return;
      const picked = t.dataset.itempick ? t.dataset.v : (ui.drafts[`itemother:${item.id}`] || '').trim();
      if (!picked) return;
      const values = itemValues(item);
      const next = nextPick(values, picked, { multi: !!item.multi, toggle: !!t.dataset.itempick });
      delete ui.itemOther[item.id];
      delete ui.drafts[`itemother:${item.id}`];
      if (!next.length || next.join(' ') === values.join(' ')) { render(); return; }
      ui.itemValue[item.id] = next.join(' ');
      ui.scrollToRun = true;
      bridge.instruct(area, `Set ${item.id} to ${next.join(' ')}`, area === 'left' ? [] : [...keepSet(bridge.state(), area)]);
      return;
    }
    if (t.dataset.run) {
      const area = t.dataset.run;
      const text = (ui.drafts[`ins:${area}`] || '').trim() || 'Check this panel again and fix what\'s wrong';
      const keep = area === 'left' ? [] : [...keepSet(bridge.state(), area)];
      delete ui.drafts[`ins:${area}`];
      ui.scrollToRun = true;
      bridge.instruct(area, text, keep);
      return;
    }
    if (t.dataset.fix) {
      const item = panelOf(bridge.state(), ui.open).items.find((i) => i.id === t.dataset.fix);
      if (!item) return;
      ui.drafts[`ins:${ui.open}`] = `Fix: ${item.label} - ${item.detail}`;
      render();
      const box = root.querySelector('.p-textarea');
      box.focus();
      box.scrollIntoView({ block: 'center' });
      return;
    }
    if (t.hasAttribute('data-close')) { closeDrawer(); return; }
    if (t.dataset.open) openArea(t.dataset.open);
  });

  root.addEventListener('submit', (e) => {
    e.preventDefault();
    const id = e.target.dataset.question;
    const q = bridge.state().questions.find((x) => x.id === id);
    if (!q) return;
    const picked = id in ui.picks ? ui.picks[id] : q.default;
    const otherOn = Array.isArray(picked) ? picked.includes(OTHER) : picked === OTHER;
    const value = answerValue({
      kind: q.kind,
      picked: q.kind === 'text' ? (ui.drafts[`answer:${id}`] ?? q.default ?? '')
        : Array.isArray(picked) ? picked.filter((v) => v !== OTHER) : (picked === OTHER ? q.default : picked),
      other: otherOn ? ui.drafts[`other:${id}`] : '',
    });
    const note = (ui.drafts[`note:${id}`] || '').trim();
    delete ui.picks[id]; delete ui.context[id];
    ['answer:', 'note:', 'other:'].forEach((prefix) => delete ui.drafts[prefix + id]);
    bridge.answer(id, value, note);
  });

  root.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && ui.open) { closeDrawer(); }
    if ((e.key === 'Enter' || e.key === ' ') && e.target.matches('.p-tile')) {
      if (e.key === ' ') e.preventDefault();
      openArea(e.target.dataset.open);
    }
    if (e.key === 'Enter' && (e.metaKey || e.ctrlKey) && e.target.matches('.p-textarea')) root.querySelector('[data-run]').click();
    if (e.key === 'Enter' && /^itemother:/.test(e.target.dataset.key || '')) root.querySelector(`[data-itemsend="${CSS.escape(e.target.dataset.key.slice(10))}"]`).click();
  });

  render();
};
