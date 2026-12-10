// The install stepper. A classic installer: one screen per phase, Back and Next, and a progress rail.
// The agent drives; the rail follows the first phase that isn't done (the frontier). Back lets the human look over past phases.
// Every value from an event is agent text, so it goes through esc before it touches innerHTML.
window.cpViews = window.cpViews || {};

window.cpViews.stepper = (root, bridge, flow) => {
  const { esc, answerValue: pickedAnswer, nextPick } = window.cp;
  // Keyed by agent ids, so no prototype: an id like __proto__ is just a key.
  const map = () => Object.create(null);
  const ui = { view: null, selected: map(), drafts: map(), other: map(), warnAfter: map(), copied: null };
  const CHECK_ICON = { __proto__: null, pass: '✓', fail: '✕', unverified: '?' };

  const stepById = (s, id) => s.steps.find((step) => step.id === id) || {};
  const stepDone = (s, id) => ['done', 'skipped'].includes(stepById(s, id).status);
  const openQuestion = (s, id) => s.questions.find((q) => q.id === id);
  const answered = (s, id) => id in s.answers;
  const cardFinal = (s) => ['clean-slate', 'install'].includes(s.answers['install-card']) && !openQuestion(s, 'install-card');
  const allStepsFinished = (s) => s.steps.length > 0 && s.steps.every((step) => ['done', 'skipped'].includes(step.status));
  const verdictOf = (done) => ({ true: 'ok', false: 'bad' }[String(done.ok)] || 'unv');
  const selectedFor = (q) => (q.id in ui.selected ? ui.selected[q.id] : q.default);

  // ---------- shared pieces ----------

  const sourceBadge = (source) => `<span class="sb-src sb-src-${esc(source)}">${esc(source)}</span>`;

  const working = (s, text) => {
    const running = s.steps.find((step) => step.status === 'running');
    const lastLog = s.logs[s.logs.length - 1];
    return `<div class="sb-work" role="status">
      <span class="sb-pulse" aria-hidden="true"></span>
      <div class="sb-work-text">
        <strong>${esc(text)}</strong>
        ${running ? `<div>${esc(running.title)}${running.detail ? ` <span class="sb-muted">- ${esc(running.detail)}</span>` : ''}</div>` : ''}
        ${lastLog ? `<code class="sb-lastlog">${esc(lastLog.text)}</code>` : ''}
      </div>
    </div>`;
  };

  const checkList = (checks) => (Array.isArray(checks) && checks.length ? `<ul class="sb-checks">${checks.map((c) => `
      <li class="sb-check-${esc(c.result)}"><span class="sb-check-icon">${CHECK_ICON[c.result] || '·'}</span>
        <span>${esc(c.part)}</span><code>${esc(c.output)}</code></li>`).join('')}</ul>` : '');

  const stepsList = (s, ids) => `<ol class="sb-steps">${s.steps.filter((step) => !ids || ids.includes(step.id)).map((step) => {
    const errors = s.errors.filter((e) => e.step === step.id);
    const lastError = errors[errors.length - 1];
    return `<li class="sb-step sb-step-${esc(step.status)}">
      <span class="sb-step-dot" aria-hidden="true"></span>
      <div class="sb-step-body">
        <div class="sb-step-title">${esc(step.title)} <span class="sb-step-status">${esc(step.status)}</span></div>
        ${step.detail ? `<div class="sb-muted">${esc(step.detail)}</div>` : ''}
        ${step.status === 'failed' && lastError ? `<div class="sb-error"><strong>${esc(lastError.message)}</strong><div>${esc(lastError.fix)}</div></div>` : ''}
        ${step.status !== 'failed' && lastError ? `<div class="sb-recovered">Recovered from: <code>${esc(lastError.message)}</code></div>` : ''}
        ${step.status !== 'queued' ? checkList(step.check) : ''}
      </div>
    </li>`;
  }).join('')}</ol>`;

  const diffList = (diffs, open) => diffs.map((diff) => `
    <details class="sb-diff" ${open ? 'open' : ''}>
      <summary>${esc(diff.title)} <span class="sb-muted">${diff.items.length} change${diff.items.length === 1 ? '' : 's'}</span></summary>
      <ul>${diff.items.map((item) => `<li>
        <span class="sb-chg sb-chg-${esc(item.change)}">${esc(item.change)}</span>
        <code class="sb-path">${esc(item.path)}</code>
        <div class="sb-ba">${item.before ? `<span class="sb-before">${esc(item.before)}</span>` : ''}${item.before && item.after ? ' → ' : ''}${item.after ? `<span class="sb-after">${esc(item.after)}</span>` : ''}</div>
      </li>`).join('')}</ul>
    </details>`).join('');

  const optionsHtml = (q, disabled) => {
    if (q.kind === 'text') {
      return `<input class="sb-input" data-key="q:${esc(q.id)}" value="${esc(ui.drafts['q:' + q.id] ?? q.default ?? '')}" placeholder="Type an answer" ${disabled ? 'disabled' : ''}>`;
    }
    const selected = selectedFor(q);
    const otherOn = !!ui.other['q:' + q.id];
    const isOn = (value) => (Array.isArray(selected) ? selected.includes(value) : selected === value && !otherOn);
    return `<div class="sb-opts ${q.kind === 'multi' ? 'sb-opts-multi' : ''}">${q.options.map((o) => `
      <button type="button" class="sb-opt" data-act="pick" data-q="${esc(q.id)}" data-v="${esc(o.value)}" aria-pressed="${isOn(o.value)}" ${disabled ? 'disabled' : ''}>
        <span class="sb-opt-mark" aria-hidden="true"></span>
        <span class="sb-opt-text"><span class="sb-opt-label">${esc(o.label)}</span>
        ${o.detail ? `<span class="sb-opt-detail">${esc(o.detail)}</span>` : ''}</span>
        ${(Array.isArray(q.default) ? q.default.includes(o.value) : q.default === o.value) ? '<span class="sb-tag">default</span>' : ''}
      </button>`).join('')}
      <button type="button" class="sb-opt sb-opt-other" data-act="pick-other" data-q="${esc(q.id)}" aria-pressed="${otherOn}" ${disabled ? 'disabled' : ''}>
        <span class="sb-opt-mark" aria-hidden="true"></span>
        <span class="sb-opt-text"><span class="sb-opt-label">Other…</span>
        <span class="sb-opt-detail">${q.kind === 'multi' ? 'Add one of your own' : 'Type your own answer'}</span></span>
      </button>
      ${otherOn ? `<input class="sb-input sb-other-input" data-key="other:q:${esc(q.id)}" value="${esc(ui.drafts['other:q:' + q.id] ?? '')}" placeholder="${q.kind === 'multi' ? 'Your own, added to the ones ticked' : 'Your answer'} - Enter sends it" aria-label="Other answer">` : ''}</div>`;
  };

  // What a question's answer is right now: the picks, plus Other's text when Other is on.
  const answerValue = (q) => pickedAnswer({
    kind: q.kind,
    picked: q.kind === 'text' ? ui.drafts['q:' + q.id] ?? '' : selectedFor(q),
    other: ui.other['q:' + q.id] ? ui.drafts['other:q:' + q.id] : '',
  });

  // A setting as a pick: what the agent found, the current value pressed, and Other to type your own.
  // Picking sends "KEY value" (multi values space-joined), as a typed change did; the agent re-asks the card.
  const settingValues = (x) => (x.multi ? String(x.value).split(/\s+/).filter(Boolean) : [String(x.value)]);
  const settingPick = (x, enabled) => {
    const values = settingValues(x);
    const known = x.options.map((o) => o.value);
    const typed = values.filter((v) => !known.includes(v)).map((v) => ({ value: v, label: v, detail: 'you typed this' }));
    const otherOn = !!ui.other['set:' + x.key];
    return `<div class="sb-chips ${x.multi ? 'sb-opts-multi' : ''}" role="group" aria-label="${esc(x.label)}">${[...x.options, ...typed].map((o) => `
      <button type="button" class="sb-chip" data-act="set-pick" data-k="${esc(x.key)}" data-v="${esc(o.value)}" aria-pressed="${values.includes(o.value) && !(otherOn && !x.multi)}" ${!enabled || o.disabled ? 'disabled' : ''}>
        <span class="sb-opt-mark" aria-hidden="true"></span>
        <span class="sb-chip-text"><span class="sb-chip-label">${esc(o.label)}</span>${o.detail ? `<span class="sb-chip-detail">${esc(o.detail)}</span>` : ''}</span>
      </button>`).join('')}
      <button type="button" class="sb-chip sb-chip-other" data-act="set-other" data-k="${esc(x.key)}" aria-pressed="${otherOn}" ${enabled ? '' : 'disabled'}>
        <span class="sb-chip-text"><span class="sb-chip-label">Other…</span></span></button></div>
      ${otherOn && enabled ? `<div class="sb-row sb-other-row"><input class="sb-input" data-key="other:set:${esc(x.key)}" value="${esc(ui.drafts['other:set:' + x.key] ?? '')}" placeholder="${x.multi ? 'Add another' : 'Your own value'} - Enter uses it" aria-label="Other ${esc(x.label)}">
        <button class="sb-btn sb-btn-quiet" data-act="set-other-send" data-k="${esc(x.key)}">Use</button></div>` : ''}`;
  };

  const context = (q) => (q.context ? `<div class="sb-context">${esc(q.context)}</div>` : '');
  const warnFor = (id) => (ui.warnAfter[id] ? `<div class="sb-warn">${esc(ui.warnAfter[id])}</div>` : '');

  // A question as a full focused screen: prompt is the heading, Next submits it.
  const questionScreen = (s, id, workingText, doneText) => {
    const q = openQuestion(s, id);
    if (q) {
      return {
        heading: q.prompt,
        body: `${context(q)}${optionsHtml(q)}${warnFor(id)}`,
        primary: { label: q.kind === 'confirm' ? 'Confirm' : 'Continue', act: 'submit', q: id },
      };
    }
    if (answered(s, id)) {
      const value = s.answers[id];
      return { body: `<div class="sb-answered">You answered: <strong>${esc(Array.isArray(value) ? value.join(', ') || 'none' : value)}</strong></div>${doneText || ''}` };
    }
    return { body: working(s, workingText) };
  };

  const sideQuestions = (s, ownedIds) => s.questions.filter((q) => !q.blocking && !ownedIds.includes(q.id)).map((q) => `
    <aside class="sb-side">
      <div class="sb-side-head">Optional - the agent is carrying on without this</div>
      <div class="sb-side-q">${esc(q.prompt)}</div>${context(q)}
      <div class="sb-row">${optionsHtml(q)}<button class="sb-btn" data-act="submit" data-q="${esc(q.id)}">Send</button></div>
    </aside>`).join('');

  const leftList = (items) => (items.length ? `<ol class="sb-left">${items.map((item, i) => `
    <li class="${item.done ? 'sb-left-done' : ''}">
      <div class="sb-left-what">${esc(item.what)}</div>
      <div class="sb-muted">${esc(item.why)}</div>
      ${item.command ? `<div class="sb-cmd"><code>${esc(item.command)}</code><button class="sb-btn sb-btn-quiet" data-act="copy" data-i="${i}">${ui.copied === i ? 'Copied' : 'Copy'}</button></div>` : ''}
    </li>`).join('')}</ol>` : '<p class="sb-muted">Nothing yet. Anything only you can do will land here.</p>');

  // ---------- install phases ----------

  const installPhases = [
    {
      id: 'found', label: 'Found', area: 'machine',
      sub: (s) => (s.hello ? s.hello.machine : ''),
      done: (s) => !!s.crawl,
      render: (s) => {
        if (!s.hello) return { body: working(s, 'Connecting to the agent') };
        const warns = s.logs.filter((l) => l.level === 'warn');
        return {
          heading: 'What I found on this machine',
          body: `
          <dl class="sb-kv"><dt>Machine</dt><dd>${esc(s.hello.machine)}</dd>
            <dt>Running in</dt><dd>${esc(s.hello.harness)} ${esc(s.hello.harnessVersion)}</dd>
            ${s.crawl ? `<dt>Old context</dt><dd>${s.crawl.deletes.length} folders could go, ${s.crawl.keeps.length} stay</dd>` : ''}</dl>
          ${s.settings.length ? `<h3>Settings I worked out</h3><ul class="sb-found">${s.settings.map((x) => `
            <li><span>${esc(x.label)}</span><code>${esc(x.value)}</code>${sourceBadge(x.source)}<span class="sb-muted sb-how">${esc(x.how)}</span></li>`).join('')}</ul>` : ''}
          ${warns.map((w) => `<div class="sb-warn">${esc(w.text)}</div>`).join('')}
          ${s.crawl ? '' : working(s, 'Looking around')}`,
        };
      },
    },
    {
      id: 'slate', label: 'Clean slate', area: 'machine', q: ['install-card'],
      sub: (s) => (cardFinal(s) ? (s.answers['install-card'] === 'clean-slate' ? 'Clean slate' : 'Install over') : ''),
      done: cardFinal,
      render: (s) => {
        const q = openQuestion(s, 'install-card');
        const crawl = s.crawl;
        if (!crawl) return { body: working(s, 'Crawling for old context') };
        const choice = q ? selectedFor(q) : s.answers['install-card'];
        const backupSetting = s.settings.find((x) => x.key === 'BACKUP_FOLDER');
        const backupPath = (backupSetting || {}).value || (crawl.backup || {}).path;
        const list = `
          <h3>${cardFinal(s) && choice === 'clean-slate' ? 'Saved to backups' : 'A clean slate saves these to backups'}</h3>
          <ul class="sb-paths">${crawl.deletes.map((d) => `<li><code>${esc(d.path)}</code><span class="sb-size">${esc(d.size)}</span>
            <span class="sb-muted">${esc(d.what)}</span></li>`).join('')}</ul>
          <h3>Stays where it is</h3>
          <ul class="sb-paths sb-paths-keep">${crawl.keeps.map((k) => `<li><code>${esc(k.path)}</code><span class="sb-muted">${esc(k.why)}</span></li>`).join('')}</ul>
          ${crawl.backup ? (q && backupSetting && Array.isArray(backupSetting.options)
            ? `<div class="sb-set"><div class="sb-set-label">Backups folder <span class="sb-muted">${esc(crawl.backup.size)}, saved before anything changes</span></div>
                ${settingPick(backupSetting, true)}</div>`
            : `<p class="sb-muted">Backups folder: <code>${esc(backupPath)}</code> (${esc(crawl.backup.size)}).</p>`) : ''}`;
        if (!q) return { heading: 'Start from a clean slate, or install over what\'s here?', body: `${cardFinal(s) ? `<div class="sb-answered">You chose <strong>${esc(choice)}</strong>.</div>` : working(s, 'Applying your change')}${list}` };
        return {
          heading: 'Start from a clean slate, or install over what\'s here?',
          body: `${optionsHtml(q)}${warnFor('install-card')}${list}`,
          primary: { label: 'Next: settings', act: 'goto', to: 'settings' },
        };
      },
    },
    {
      id: 'settings', label: 'Settings', area: 'machine', q: ['install-card'],
      sub: (s) => (s.settings.length ? `${s.settings.filter((x) => x.source === 'you').length || 'none'} changed` : ''),
      done: cardFinal,
      render: (s) => {
        const q = openQuestion(s, 'install-card');
        const rows = s.settings.map((x) => `
          <div class="sb-set">
            <div class="sb-set-label">${esc(x.label)} <code>${esc(x.key)}</code></div>
            ${x.editable && Array.isArray(x.options) && !cardFinal(s) ? settingPick(x, !!q) : `<div class="sb-set-value">${esc(x.value)}</div>`}
            <div class="sb-set-how">${sourceBadge(x.source)} <span class="sb-muted">${esc(x.how)}</span></div>
          </div>`).join('');
        if (!q) return { heading: 'Settings', body: `${cardFinal(s) ? '<div class="sb-answered">Saved to <code>$OWO_HOME/machine.env</code>.</div>' : working(s, 'Applying your change')}<div class="sb-sets">${rows}</div>` };
        const choice = answerValue(q);
        return {
          heading: 'Check the settings, then install',
          body: `<p class="sb-lede">I picked each one from what I found. Pick another, or Other to type your own; I re-check after each change.</p>
            <div class="sb-sets">${rows}</div>${warnFor('install-card')}`,
          primary: { label: { 'clean-slate': 'Clean slate and install', install: 'Install over' }[choice] || 'Send your reply', act: 'commit-card' },
        };
      },
    },
    {
      id: 'carry', label: 'Carry-over rules', area: 'rules', q: ['carry-over'],
      sub: (s) => (Array.isArray(s.answers['carry-over']) ? `${s.answers['carry-over'].length} carried` : ''),
      done: (s) => answered(s, 'carry-over') || stepDone(s, '3'),
      render: (s) => questionScreen(s, 'carry-over', 'Laying down $OWO_HOME and reading your old rules file'),
    },
    {
      id: 'packs', label: 'Pack review', area: 'packs', q: ['pack-hooks'],
      sub: (s) => ({ yes: 'Trusted', no: 'Not trusted' }[s.answers['pack-hooks']] || ''),
      done: (s) => answered(s, 'pack-hooks') || stepDone(s, '4'),
      render: (s) => questionScreen(s, 'pack-hooks', 'Reading each skill pack\'s hooks'),
    },
    {
      id: 'installing', label: 'Installing', area: 'context',
      sub: (s) => (s.steps.length ? `${s.steps.filter((x) => ['done', 'skipped'].includes(x.status)).length} of ${s.steps.length} steps` : ''),
      done: (s) => allStepsFinished(s) || !!s.done,
      render: (s) => ({
        heading: allStepsFinished(s) ? 'Every step ran' : 'Installing',
        body: `${allStepsFinished(s) ? '' : working(s, 'Working - nothing needs you right now')}
          ${stepsList(s)}
          ${s.diffs.length ? `<h3>Changes on disk</h3>${diffList(s.diffs)}` : ''}`,
      }),
    },
    {
      id: 'left', label: 'Left for you', area: 'left',
      sub: (s) => (s.leftForYou.length ? `${s.leftForYou.length} items` : ''),
      done: (s) => !!s.done,
      render: (s) => ({
        heading: 'Left for you',
        body: `<p class="sb-lede">Things only you can do. The list grows while I install.</p>${leftList(s.leftForYou)}${s.done ? '' : working(s, 'Wrapping up')}`,
      }),
    },
    {
      id: 'done', label: 'Done', area: 'context',
      sub: (s) => (s.done ? { ok: 'Verified', bad: 'Failed', unv: 'Partly verified' }[verdictOf(s.done)] : ''),
      done: (s) => !!s.done && verdictOf(s.done) === 'ok',
      render: (s) => doneScreen(s),
    },
  ];

  // ---------- update phases ----------

  const updatePhases = [
    {
      id: 'changed', label: 'What changed', area: 'context',
      sub: (s) => (stepById(s, 'pull').detail || ''),
      done: (s) => stepDone(s, 'pull'),
      render: (s) => {
        const upstream = s.diffs[0];
        const commits = s.logs.filter((l) => /^[0-9a-f]{7} /.test(l.text));
        return {
          heading: 'What changed upstream',
          body: `${stepDone(s, 'pull') ? '' : working(s, 'Pulling the harness')}
            ${commits.length ? `<ul class="sb-commits">${commits.map((c) => `<li><code>${esc(c.text.slice(0, 7))}</code> ${esc(c.text.slice(8))}</li>`).join('')}</ul>` : ''}
            ${upstream ? diffList([upstream], true) : ''}
            ${s.crawl ? `<h3>Untouched</h3><ul class="sb-paths sb-paths-keep">${s.crawl.keeps.map((k) => `<li><code>${esc(k.path)}</code><span class="sb-muted">${esc(k.why)}</span></li>`).join('')}</ul>
              ${s.crawl.backup ? `<p class="sb-muted">Backup: <code>${esc(s.crawl.backup.path)}</code> (${esc(s.crawl.backup.size)})</p>` : ''}` : ''}`,
        };
      },
    },
    {
      id: 'packhooks', label: 'Review pack hooks', area: 'packs', q: ['pack-hook-update'],
      sub: (s) => ({ yes: 'Accepted', no: 'Pinned' }[s.answers['pack-hook-update']] || ''),
      done: (s) => answered(s, 'pack-hook-update') || stepDone(s, 'packs'),
      render: (s) => questionScreen(s, 'pack-hook-update', 'Re-copying rules and linking skills - pack review is next'),
    },
    {
      id: 'apply', label: 'Apply', area: 'rules',
      sub: (s) => `${['rules', 'skills', 'hooks'].filter((id) => stepDone(s, id)).length} of 3`,
      done: (s) => stepDone(s, 'hooks'),
      render: (s) => ({
        heading: 'Applying the update',
        body: `${stepDone(s, 'hooks') ? '' : working(s, 'Working - nothing needs you right now')}
          ${stepsList(s, ['rules', 'skills', 'packs', 'hooks'])}
          ${s.diffs.length > 1 ? `<h3>Changes on disk</h3>${diffList(s.diffs.slice(1))}` : ''}`,
      }),
    },
    {
      id: 'check', label: 'Check', area: 'context',
      sub: (s) => stepById(s, 'check').status || '',
      done: (s) => !!s.done,
      render: (s) => ({
        heading: 'Checking the result',
        body: `${s.done ? '' : working(s, 'Running the checks')}${stepsList(s, ['check'])}`,
      }),
    },
    {
      id: 'done', label: 'Done', area: 'context',
      sub: (s) => (s.done ? { ok: 'Verified', bad: 'Failed', unv: 'Partly verified' }[verdictOf(s.done)] : ''),
      done: (s) => !!s.done && verdictOf(s.done) === 'ok',
      render: (s) => doneScreen(s),
    },
  ];

  const doneScreen = (s) => {
    if (!s.done) return { body: working(s, 'Not finished yet') };
    const tone = verdictOf(s.done);
    const verdict = { ok: 'Everything checked out', bad: 'Something failed', unv: 'Finished - some checks need a fresh session' }[tone];
    return {
      heading: s.done.summary,
      body: `<div class="sb-verdict sb-verdict-${tone}">${verdict}</div>
        <ul class="sb-checks sb-checks-done">${s.done.checks.map((c) => {
          const result = { true: 'pass', false: 'fail' }[String(c.ok)] || 'unverified';
          return `<li class="sb-check-${result}"><span class="sb-check-icon">${CHECK_ICON[result]}</span><span>${esc(c.name)}</span><code>${result === 'unverified' ? 'unverified' : ''}</code></li>`;
        }).join('')}</ul>
        ${s.leftForYou.length ? `<h3>Before you close this tab</h3>${leftList(s.leftForYou)}` : ''}`,
      // v2 (app.js): Done hands over to the control panel, carrying the installed state.
      primary: window.openControlPanel ? { label: 'Open the control panel', act: 'open-panel' } : undefined,
    };
  };

  // ---------- notes for the agent: one box per screen, always at the foot ----------

  // Clean slate and Settings share the install card, so they share its note.
  const noteKey = (phase) => `note:${(phase.q || [])[0] || `phase-${phase.id}`}`;

  const masterHtml = (s, phase) => {
    const asking = (phase.q || []).some((id) => openQuestion(s, id));
    const key = noteKey(phase);
    const sent = s.instructions.filter((i) => i.run === false && i.area === phase.area).pop();
    const reply = sent && s.logs.filter((l) => l.area === phase.area && l.level === 'you' && l.seq > sent.seq).pop();
    return `<section class="sb-master">
      <label class="sb-notes" for="master-${esc(phase.id)}"><span>Notes for the agent <span class="sb-muted">optional</span></span></label>
      <textarea id="master-${esc(phase.id)}" class="sb-input sb-textarea" data-key="${esc(key)}" rows="2" placeholder="Anything the agent should know about this step">${esc(ui.drafts[key] ?? '')}</textarea>
      <div class="sb-master-foot"><small class="sb-muted">${asking ? 'Sent with your answer.' : 'The agent reads it and carries on.'}</small>
        ${asking ? '' : `<button class="sb-btn sb-btn-quiet" data-act="send-note" data-note="${esc(key)}" data-area="${esc(phase.area)}">Send</button>`}</div>
      ${sent ? `<div class="sb-master-sent"><div><span class="sb-muted">You:</span> ${esc(sent.text)}</div>
        <div>${reply ? `<span class="sb-muted">Agent:</span> ${esc(reply.text)}` : '<span class="sb-muted">Sent - waiting for the agent</span>'}</div></div>` : ''}
    </section>`;
  };

  // ---------- frame ----------

  const phasesFor = (s) => ((s.hello ? s.hello.flow : flow) === 'update' ? updatePhases : installPhases);

  const statusOf = (s, phases, i, frontier) => {
    const phase = phases[i];
    if ((phase.q || []).some((id) => { const q = openQuestion(s, id); return q && q.blocking; })) return 'you';
    if (phase.done(s) || (phase.id === 'done' && s.done)) return 'done';
    if (i === frontier) return phase.id === 'done' ? 'you' : 'agent';
    return 'wait';
  };

  const draw = () => {
    const s = bridge.state();
    const phases = phasesFor(s);
    const firstOpen = phases.findIndex((p) => !p.done(s));
    const frontier = firstOpen === -1 ? phases.length - 1 : firstOpen;
    const frontierQs = phases[frontier].q || [];
    const reachable = (i) => i <= frontier || (phases[i].q || []).some((id) => frontierQs.includes(id) && openQuestion(s, id));
    if (ui.view === frontier) ui.view = null;
    // an unreachable view (a change reply in flight) shows the frontier but keeps the human's place
    const current = ui.view === null || !reachable(ui.view) ? frontier : ui.view;
    const phase = phases[current];
    const statuses = phases.map((_, i) => statusOf(s, phases, i, frontier));
    const screen = phase.render(s);

    const ownedIds = phases.flatMap((p) => p.q || []);
    const orphan = s.questions.filter((q) => q.blocking && !ownedIds.includes(q.id));
    const orphanHtml = orphan.map((q) => `<div class="sb-orphan"><div class="sb-side-head">The agent asks</div>
      <div class="sb-side-q">${esc(q.prompt)}</div>${context(q)}${optionsHtml(q)}
      <button class="sb-btn sb-btn-primary" data-act="submit" data-q="${esc(q.id)}">Send</button></div>`).join('');
    const sharesQuestion = (i) => (phases[i].q || []).some((id) => (phase.q || []).includes(id));
    const waitingElsewhere = statuses.findIndex((st, i) => st === 'you' && i !== current && !sharesQuestion(i) && phases[i].id !== 'done');
    const banner = ui.view !== null && current !== frontier && !(phase.q || []).some((id) => frontierQs.includes(id))
      ? `<div class="sb-banner" role="status" aria-live="polite"><span>${waitingElsewhere !== -1 ? `The agent is waiting on you at <strong>${esc(phases[waitingElsewhere].label)}</strong>.` : `You're looking back. The agent is on <strong>${esc(phases[frontier].label)}</strong>.`}</span>
         <button class="sb-btn sb-btn-quiet" data-act="follow">Go there</button></div>`
      : (waitingElsewhere !== -1 && waitingElsewhere > current ? `<div class="sb-banner" role="status" aria-live="polite"><span>A question is waiting at <strong>${esc(phases[waitingElsewhere].label)}</strong>.</span><button class="sb-btn sb-btn-quiet" data-act="view" data-i="${waitingElsewhere}">Open it</button></div>` : '');

    const nextEnabled = current < phases.length - 1 && reachable(current + 1);
    const primary = screen.primary
      ? `<button class="sb-btn sb-btn-primary ${screen.primary.danger ? 'sb-btn-danger' : ''}" data-act="${screen.primary.act}" ${screen.primary.q ? `data-q="${esc(screen.primary.q)}"` : ''} ${screen.primary.to ? `data-to="${screen.primary.to}"` : ''}>${esc(screen.primary.label)}</button>`
      : `<button class="sb-btn sb-btn-primary" data-act="next" ${nextEnabled ? '' : 'disabled'}>${nextEnabled ? `Next: ${esc(phases[current + 1].label)}` : (phase.id === 'done' ? 'Finished' : 'Waiting on the agent')}</button>`;

    const statusText = { done: 'Done', you: 'Your turn', agent: 'Agent working', wait: 'Waiting' };
    const hello = s.hello;
    const nav = [['panel', 'Control panel'], ['update', 'Update'], ['doctor', 'Doctor'], ['install', 'Reinstall']];
    const meta = hello ? `${esc(hello.machine)} · ${esc(hello.harness)} ${esc(hello.harnessVersion)}` : 'waiting for the agent';

    // keep focus and caret across the re-render for text and interactive controls
    const active = document.activeElement;
    let savedFocus = null;
    if (active && root.contains(active)) {
      const d = active.dataset || {};
      if (d.key) savedFocus = { sel: `[data-key="${CSS.escape(d.key)}"]`, caret: [active.selectionStart, active.selectionEnd] };
      else if (d.act === 'view' && d.i !== undefined) savedFocus = { sel: `[data-act="view"][data-i="${CSS.escape(d.i)}"]` };
      else if (d.act && d.q && d.v !== undefined) savedFocus = { sel: `[data-act="${CSS.escape(d.act)}"][data-q="${CSS.escape(d.q)}"][data-v="${CSS.escape(d.v)}"]` };
      else if (d.act && d.q) savedFocus = { sel: `[data-act="${CSS.escape(d.act)}"][data-q="${CSS.escape(d.q)}"]` };
      else if (d.act) savedFocus = { sel: `[data-act="${CSS.escape(d.act)}"]` };
      else if (active.hasAttribute && active.hasAttribute('data-theme-select')) savedFocus = { sel: '[data-theme-select]' };
      else if (active.tagName === 'A' && active.getAttribute) savedFocus = { sel: `a[href="${CSS.escape(active.getAttribute('href') || '')}"]` };
    }

    root.innerHTML = `
    <div class="sb">
      <header class="sb-top"><div class="sb-top-inner">
        <div class="sb-top-left">
          <nav class="p-nav" aria-label="Workflows">${nav.map(([r, label]) => `<a href="#${r}" ${r === 'install' ? 'aria-current="page"' : ''}>${label}</a>`).join('')}</nav>
          <div class="sb-meta">${meta}</div>
        </div>
        <div class="owo-topbar-actions"><div class="sb-mobile-progress">${current + 1} / ${phases.length}</div>${window.themeSwitch ? window.themeSwitch() : ''}</div>
      </div></header>
      <div class="sb-body">
        <nav class="sb-rail" aria-label="Install phases">
          <ol>${phases.map((p, i) => `
            <li class="sb-rail-item sb-st-${statuses[i]} ${i === current ? 'sb-current' : ''}">
              <button data-act="view" data-i="${i}" ${reachable(i) ? '' : 'disabled'} aria-current="${i === current ? 'step' : 'false'}" aria-label="Step ${i + 1} of ${phases.length}: ${esc(p.label)} (${esc(statusText[statuses[i]])})">
                <span class="sb-rail-dot" aria-hidden="true">${statuses[i] === 'done' ? '✓' : i + 1}</span>
                <span class="sb-rail-text"><span class="sb-rail-label">${esc(p.label)}</span>
                <span class="sb-rail-sub">${esc(statuses[i] === 'done' ? p.sub(s) || 'Done' : statusText[statuses[i]])}</span></span>
              </button></li>`).join('')}</ol>
        </nav>
        <main class="sb-main">
          ${banner}
          <section class="sb-screen">
            <div class="sb-eyebrow">Step ${current + 1} of ${phases.length} · ${esc(phase.label)}</div>
            <h1>${esc(screen.heading || phase.label)}</h1>
            ${orphanHtml}
            ${screen.body}
            ${sideQuestions(s, [])}
            ${masterHtml(s, phase)}
          </section>
          <footer class="sb-nav">
            <button class="sb-btn" data-act="back" ${current === 0 ? 'disabled' : ''}>Back</button>
            <span class="sb-nav-status sb-st-${statuses[current]}">${statusText[statuses[current]]}</span>
            ${primary}
          </footer>
        </main>
      </div>
    </div>`;

    const badgeContainer = root.querySelector('.owo-topbar-actions');
    if (badgeContainer) {
      if (window.OwOUI && typeof window.OwOUI.mountProductBadge === 'function') {
        window.OwOUI.mountProductBadge({ slug: 'owo-harness', name: 'OwO Harness', iconBase: './icons', container: badgeContainer });
      } else if (typeof document.createElement === 'function') {
        const badge = document.createElement('div');
        badge.className = 'owo-product-badge';
        const icon = document.createElement('img');
        icon.className = 'owo-product-badge-icon';
        icon.setAttribute('src', './icons/owo-harness.svg');
        icon.setAttribute('alt', '');
        icon.setAttribute('width', '24');
        icon.setAttribute('height', '24');
        const title = document.createElement('span');
        title.className = 'owo-product-badge-title';
        title.textContent = 'OwO Harness';
        badge.appendChild(icon);
        badge.appendChild(title);
        badgeContainer.appendChild(badge);
      }
    }

    if (savedFocus) {
      const el = root.querySelector(savedFocus.sel);
      if (el && typeof el.focus === 'function') {
        el.focus();
        if (savedFocus.caret) {
          try { el.setSelectionRange(savedFocus.caret[0], savedFocus.caret[1]); } catch (_err) { /* not a text input */ }
        }
      }
    }
    ui.lastRender = { phases, frontier, current, state: s };
  };

  // A render that throws on a malformed event is logged, and the last good screen stays up.
  const render = () => {
    try { draw(); } catch (err) { console.error('the stepper could not render the latest event', err); }
  };

  // ---------- actions ----------

  const submit = (s, id) => {
    const q = openQuestion(s, id);
    if (!q) return;
    const value = answerValue(q);
    const note = (ui.drafts['note:' + id] || '').trim();
    forget(id);
    ui.view = null;
    bridge.answer(id, value, note);
  };

  const forget = (id) => {
    delete ui.selected[id];
    delete ui.other['q:' + id];
    ['q:', 'other:q:', 'note:'].forEach((prefix) => delete ui.drafts[prefix + id]);
  };

  const sendChange = (text) => {
    ui.warnAfter['install-card'] = null;
    bridge.answer('install-card', text);
  };

  root.addEventListener('input', (event) => {
    if (event.target.dataset.key) ui.drafts[event.target.dataset.key] = event.target.value;
  });

  root.addEventListener('keydown', (event) => {
    if (event.key !== 'Enter' || !event.target.dataset.key) return;
    const key = event.target.dataset.key;
    const s = bridge.state();
    if (key.startsWith('other:set:')) root.querySelector(`[data-act="set-other-send"][data-k="${CSS.escape(key.slice(10))}"]`).click();
    else if (key.startsWith('q:') || key.startsWith('other:q:')) submit(s, key.replace(/^(other:)?q:/, ''));
  });

  root.addEventListener('click', (event) => {
    const el = event.target.closest('[data-act]');
    if (!el || el.disabled) return;
    const s = bridge.state();
    const { phases, frontier, current } = ui.lastRender;
    const act = el.dataset.act;
    if (act === 'back') ui.view = Math.max(0, current - 1);
    if (act === 'next') ui.view = current + 1 === frontier ? null : current + 1;
    if (act === 'view') ui.view = Number(el.dataset.i) === frontier ? null : Number(el.dataset.i);
    if (act === 'follow') ui.view = null;
    if (act === 'goto') ui.view = phases.findIndex((p) => p.id === el.dataset.to);
    if (act === 'pick') {
      const q = openQuestion(s, el.dataset.q);
      if (q && q.kind === 'multi') {
        const now = selectedFor(q) || [];
        ui.selected[q.id] = now.includes(el.dataset.v) ? now.filter((v) => v !== el.dataset.v) : [...now, el.dataset.v];
      } else if (q) { ui.selected[q.id] = el.dataset.v; delete ui.other['q:' + q.id]; }
    }
    if (act === 'pick-other') {
      ui.other['q:' + el.dataset.q] = !ui.other['q:' + el.dataset.q];
      render();
      const box = root.querySelector(`[data-key="other:q:${CSS.escape(el.dataset.q)}"]`);
      if (box) box.focus();
      return;
    }
    if (act === 'open-panel') return window.openControlPanel(s);
    if (act === 'submit') return submit(s, el.dataset.q);
    if (act === 'commit-card') return submit(s, 'install-card');
    if (act === 'keep') return sendChange(`keep ${el.dataset.path}`);
    if (act === 'set-pick' || act === 'set-other-send') {
      const key = el.dataset.k;
      const setting = s.settings.find((x) => x.key === key);
      if (!setting) return render();
      const values = settingValues(setting);
      const typed = (ui.drafts['other:set:' + key] || '').trim();
      if (act === 'set-other-send' && !typed) return;
      const picked = act === 'set-pick' ? el.dataset.v : typed;
      const next = nextPick(values, picked, { multi: !!setting.multi, toggle: act === 'set-pick' });
      delete ui.other['set:' + key];
      delete ui.drafts['other:set:' + key];
      if (!next.length || next.join(' ') === setting.value) { render(); return; }
      return sendChange(`${key} ${next.join(' ')}`);
    }
    if (act === 'set-other') {
      ui.other['set:' + el.dataset.k] = !ui.other['set:' + el.dataset.k];
      render();
      const box = root.querySelector(`[data-key="other:set:${CSS.escape(el.dataset.k)}"]`);
      if (box) box.focus();
      return;
    }
    if (act === 'send-note') {
      const text = (ui.drafts[el.dataset.note] || '').trim();
      if (!text) return;
      delete ui.drafts[el.dataset.note];
      bridge.instruct(el.dataset.area, text, [], false);
      render();
      return;
    }
    if (act === 'copy') {
      const item = s.leftForYou[Number(el.dataset.i)];
      if (!item) return render();
      try { navigator.clipboard.writeText(item.command).catch((err) => console.warn('copy failed', err)); } catch (err) { console.warn('copy failed', err); }
      ui.copied = Number(el.dataset.i);
      setTimeout(() => { ui.copied = null; render(); }, 1200);
    }
    render();
  });

  // A warn log right after a change reply means the agent didn't understand it: show it on the card.
  let lastAnswerId = null;
  bridge.subscribe((event) => {
    if (event.type === 'answer') lastAnswerId = event.id;
    if (event.type === 'log' && event.level === 'warn' && lastAnswerId) ui.warnAfter[lastAnswerId] = event.text;
    if (event.type === 'question') lastAnswerId = null;
    render();
  });
};
