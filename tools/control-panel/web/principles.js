// Core Principles & Workflow tab (Figma Page 15): visual learning guide with 3 strict-CSP inline SVG diagrams
// (Plan -> Ticket -> Parallel Waves, 4 Test Tiers, Native-First / Walled-Garden) and core harness rules.
// Zero inline style attributes; all SVG styling binds to --owo-* theme tokens via CSS classes in panel.css.
window.cpViews = window.cpViews || {};

window.cpViews.principles = (root, bridge, route) => {
  const { esc, workflowNavHtml, mountHarnessBadge } = window.cp;

  const WORKFLOW_SVG = `<svg class="pr-svg" viewBox="0 0 880 210" role="img" aria-label="Plan to Ticket to Parallel Waves workflow diagram">
    <defs>
      <marker id="pr-arrow-brass" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
        <path class="svg-arrow-brass" d="M 0 1.5 L 9 5 L 0 8.5 z" />
      </marker>
      <marker id="pr-arrow-blue" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
        <path class="svg-arrow-blue" d="M 0 1.5 L 9 5 L 0 8.5 z" />
      </marker>
      <marker id="pr-arrow-green" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
        <path class="svg-arrow-green" d="M 0 1.5 L 9 5 L 0 8.5 z" />
      </marker>
    </defs>

    <rect class="svg-frame" x="12" y="12" width="856" height="186" rx="10" />

    <!-- Stage 1: Plan -->
    <rect class="svg-node svg-node-accent" x="28" y="64" width="132" height="82" rx="8" />
    <text class="svg-step-tag svg-tag-accent" x="42" y="84">01 · RULE-005</text>
    <text class="svg-node-title" x="42" y="106">Plan</text>
    <text class="svg-node-sub" x="42" y="124">Grill &amp; Wayfinder</text>
    <text class="svg-node-sub" x="42" y="138">Invariants locked</text>

    <line class="svg-conn svg-conn-brass" x1="160" y1="105" x2="188" y2="105" marker-end="url(#pr-arrow-brass)" />

    <!-- Stage 2: Ticket -->
    <rect class="svg-node svg-node-blue" x="192" y="64" width="132" height="82" rx="8" />
    <text class="svg-step-tag svg-tag-blue" x="206" y="84">02 · RULE-006</text>
    <text class="svg-node-title" x="206" y="106">Ticket</text>
    <text class="svg-node-sub" x="206" y="124">Scoped issues</text>
    <text class="svg-node-sub" x="206" y="138">Dependency waves</text>

    <!-- Fan-out connectors to 3 Parallel Wave Lanes -->
    <path class="svg-conn svg-conn-blue" d="M 324 105 C 344 105, 344 50, 366 50" marker-end="url(#pr-arrow-blue)" />
    <line class="svg-conn svg-conn-blue" x1="324" y1="105" x2="366" y2="105" marker-end="url(#pr-arrow-blue)" />
    <path class="svg-conn svg-conn-blue" d="M 324 105 C 344 105, 344 160, 366 160" marker-end="url(#pr-arrow-blue)" />

    <!-- Stage 3: Parallel Waves -->
    <rect class="svg-lane-box" x="370" y="26" width="178" height="46" rx="7" />
    <circle class="svg-dot-green" cx="386" cy="49" r="4" />
    <text class="svg-lane-title" x="398" y="46">Wave A · Worktree 1</text>
    <text class="svg-node-sub" x="398" y="61">Subagent TDD + PR</text>

    <rect class="svg-lane-box" x="370" y="82" width="178" height="46" rx="7" />
    <circle class="svg-dot-brass" cx="386" cy="105" r="4" />
    <text class="svg-lane-title" x="398" y="102">Wave B · Worktree 2</text>
    <text class="svg-node-sub" x="398" y="117">Subagent TDD + PR</text>

    <rect class="svg-lane-box" x="370" y="138" width="178" height="46" rx="7" />
    <circle class="svg-dot-purple" cx="386" cy="161" r="4" />
    <text class="svg-lane-title" x="398" y="158">Wave C · Worktree 3</text>
    <text class="svg-node-sub" x="398" y="173">Subagent TDD + PR</text>

    <!-- Fan-in connectors to Review & Proof -->
    <path class="svg-conn svg-conn-green" d="M 548 50 C 568 50, 568 105, 588 105" marker-end="url(#pr-arrow-green)" />
    <line class="svg-conn svg-conn-green" x1="548" y1="105" x2="588" y2="105" marker-end="url(#pr-arrow-green)" />
    <path class="svg-conn svg-conn-green" d="M 548 160 C 568 160, 568 105, 588 105" marker-end="url(#pr-arrow-green)" />

    <!-- Stage 4: Review & Proof -->
    <rect class="svg-node svg-node-purple" x="592" y="64" width="132" height="82" rx="8" />
    <text class="svg-step-tag svg-tag-purple" x="606" y="84">04 · RULE-042</text>
    <text class="svg-node-title" x="606" y="106">Review</text>
    <text class="svg-node-sub" x="606" y="124">4-lens diff audit</text>
    <text class="svg-node-sub" x="606" y="138">Proof Artifact</text>

    <line class="svg-conn svg-conn-green" x1="724" y1="105" x2="746" y2="105" marker-end="url(#pr-arrow-green)" />

    <!-- Stage 5: Clean Slate -->
    <rect class="svg-node svg-node-green" x="750" y="64" width="104" height="82" rx="8" />
    <text class="svg-step-tag svg-tag-green" x="764" y="84">05 · MAIN</text>
    <text class="svg-node-title" x="764" y="106">Clean</text>
    <text class="svg-node-sub" x="764" y="124">Serial merge</text>
    <text class="svg-node-sub" x="764" y="138">Zero backlog</text>
  </svg>`;

  const TEST_TIERS_SVG = `<svg class="pr-svg" viewBox="0 0 880 198" role="img" aria-label="4 Test Tiers diagram: Unit, Integration, Simulation, and Agent Fuzzing">
    <rect class="svg-frame" x="12" y="12" width="856" height="174" rx="10" />

    <!-- Tier 1: Unit -->
    <rect class="svg-node svg-node-green" x="28" y="34" width="192" height="106" rx="8" />
    <text class="svg-step-tag svg-tag-green" x="42" y="54">TIER 1 · MILLISECONDS</text>
    <text class="svg-node-title" x="42" y="76">Unit Tests</text>
    <text class="svg-node-sub" x="42" y="96">Pure functions &amp; reducers</text>
    <text class="svg-node-sub" x="42" y="112">Parsers, guards, CSP rules</text>
    <text class="svg-node-sub" x="42" y="128">Run on every edit</text>

    <!-- Tier 2: Integration -->
    <rect class="svg-node svg-node-blue" x="238" y="34" width="192" height="106" rx="8" />
    <text class="svg-step-tag svg-tag-blue" x="252" y="54">TIER 2 · SECONDS</text>
    <text class="svg-node-title" x="252" y="76">Integration</text>
    <text class="svg-node-sub" x="252" y="96">AF_UNIX IPC &amp; CLI bins</text>
    <text class="svg-node-sub" x="252" y="112">WebView + host bridge</text>
    <text class="svg-node-sub" x="252" y="128">Real temp directories</text>

    <!-- Tier 3: Simulation -->
    <rect class="svg-node svg-node-accent" x="448" y="34" width="192" height="106" rx="8" />
    <text class="svg-step-tag svg-tag-accent" x="462" y="54">TIER 3 · DETERMINISTIC</text>
    <text class="svg-node-title" x="462" y="76">Simulation</text>
    <text class="svg-node-sub" x="462" y="96">Seeded state machines</text>
    <text class="svg-node-sub" x="462" y="112">Retry, timeout &amp; fault paths</text>
    <text class="svg-node-sub" x="462" y="128">Replayable transcripts</text>

    <!-- Tier 4: Agent Fuzzing -->
    <rect class="svg-node svg-node-purple" x="658" y="34" width="194" height="106" rx="8" />
    <text class="svg-step-tag svg-tag-purple" x="672" y="54">TIER 4 · ADVERSARIAL</text>
    <text class="svg-node-title" x="672" y="76">Agent Fuzzing</text>
    <text class="svg-node-sub" x="672" y="96">Hostile boundary probes</text>
    <text class="svg-node-sub" x="672" y="112">Prompt &amp; secret-guard tests</text>
    <text class="svg-node-sub" x="672" y="128">Filed findings + ratchets</text>

    <!-- TDD baseline rail -->
    <line class="svg-rail" x1="28" y1="162" x2="852" y2="162" />
    <circle class="svg-dot-green" cx="124" cy="162" r="4" />
    <circle class="svg-dot-blue" cx="334" cy="162" r="4" />
    <circle class="svg-dot-brass" cx="544" cy="162" r="4" />
    <circle class="svg-dot-purple" cx="755" cy="162" r="4" />
    <text class="svg-rail-label" x="440" y="178" text-anchor="middle">RULE-030 · Red (failing test) → Green (smallest fix) → Refactor → CI Proof</text>
  </svg>`;

  const ARCH_SVG = `<svg class="pr-svg" viewBox="0 0 880 212" role="img" aria-label="Native-First Walled-Garden architecture diagram">
    <rect class="svg-frame" x="12" y="12" width="856" height="188" rx="10" />

    <!-- Column 1: $OWO_HOME Layer 0 -->
    <rect class="svg-node svg-node-accent" x="28" y="28" width="248" height="156" rx="8" />
    <text class="svg-step-tag svg-tag-accent" x="42" y="48">LAYER 0 · $OWO_HOME (0700)</text>
    <text class="svg-node-title" x="42" y="68">Pull-Only Harness</text>
    <rect class="svg-chip-box" x="42" y="80" width="104" height="24" rx="5" />
    <text class="svg-chip-text" x="94" y="96" text-anchor="middle">rules/ &amp; guides/</text>
    <rect class="svg-chip-box" x="156" y="80" width="106" height="24" rx="5" />
    <text class="svg-chip-text" x="209" y="96" text-anchor="middle">skills/ &amp; tools/</text>
    <rect class="svg-chip-box svg-chip-warn" x="42" y="114" width="220" height="26" rx="5" />
    <text class="svg-chip-text" x="152" y="131" text-anchor="middle">credentials/ · secret-access/</text>
    <text class="svg-node-sub" x="42" y="164">machine.env (0600) · zero SaaS lock-in</text>

    <!-- Connector 1 -> 2 -->
    <line class="svg-conn svg-conn-brass" x1="276" y1="106" x2="314" y2="106" />
    <circle class="svg-dot-brass" cx="314" cy="106" r="3.5" />

    <!-- Column 2: Any Coding Agent -->
    <rect class="svg-node svg-node-blue" x="318" y="28" width="244" height="156" rx="8" />
    <text class="svg-step-tag svg-tag-blue" x="332" y="48">NATIVE-FIRST RUNTIME</text>
    <text class="svg-node-title" x="332" y="68">Any Coding Agent</text>
    <text class="svg-node-sub" x="332" y="90">Claude · Codex · Antigravity</text>
    <text class="svg-node-sub" x="332" y="106">OpenCode · Goose · Cursor</text>
    <rect class="svg-chip-box" x="332" y="120" width="216" height="24" rx="5" />
    <text class="svg-chip-text" x="440" y="136" text-anchor="middle">secret-guard · git-guard · MCP</text>
    <text class="svg-node-sub" x="332" y="164">100% Agent-User Action Parity</text>

    <!-- Connector 2 -> 3 -->
    <line class="svg-conn svg-conn-purple" x1="562" y1="106" x2="600" y2="106" />
    <circle class="svg-dot-purple" cx="600" cy="106" r="3.5" />

    <!-- Column 3: OwO Mux Walled Garden -->
    <rect class="svg-node svg-node-purple" x="604" y="28" width="248" height="156" rx="8" />
    <text class="svg-step-tag svg-tag-purple" x="618" y="48">WALLED-GARDEN CHROME</text>
    <text class="svg-node-title" x="618" y="68">OwO Mux Shell</text>
    <text class="svg-node-sub" x="618" y="90">owo-ui:// over 0600 AF_UNIX</text>
    <text class="svg-node-sub" x="618" y="106">data-owo-embedded=&quot;true&quot;</text>
    <rect class="svg-chip-box" x="618" y="120" width="220" height="24" rx="5" />
    <text class="svg-chip-text" x="728" y="136" text-anchor="middle">24-Slot Themes · 32px Sub-Nav</text>
    <text class="svg-node-sub" x="618" y="164">Zero MCP visual or CSS overrides</text>
  </svg>`;

  const PRINCIPLES = [
    { rule: 'RULE-003', title: 'Plan → Ticket → Work', detail: 'Every code change locks invariants in a plan, cuts dependency-ordered tickets, and executes in isolated worktrees.' },
    { rule: 'RULE-025', title: 'Handle Every Error', detail: 'Zero bare excepts or production panics. Propagate typed context or recover deliberately at trust boundaries.' },
    { rule: 'RULE-030', title: 'Test First (4 Tiers)', detail: 'Write the failing check before the fix and climb Unit → Integration → Simulation → Agent Fuzzing.' },
    { rule: 'RULE-036', title: 'Secrets Out of Git', detail: 'Credentials stay in $OWO_HOME/credentials/ and flow only through scoped secret-access scripts.' },
    { rule: 'RULE-041 / 042', title: 'Proof Over Prose', detail: 'Lead with plain outcomes and back every done claim with commands, screenshots, and Proof Artifacts.' },
  ];

  const render = () => {
    const s = bridge.state();
    const h = s.hello;
    const meta = h
      ? `${esc(h.machine)} · ${esc(h.harness)} ${esc(h.harnessVersion)}`
      : 'Layer 0 · Standalone visual guide';

    root.innerHTML = `<div class="p-app p-principles">
      <header class="owo-topbar p-head"><div class="p-head-inner">
        <div class="p-head-left">
          <div class="p-meta">${meta}</div>
        </div>
        <div class="owo-topbar-actions">${window.themeSwitch ? window.themeSwitch() : ''}</div>
      </div></header>
      ${workflowNavHtml(route)}
      <main class="p-page pr-page">
        <section class="pr-hero">
          <div class="pr-hero-copy">
            <div class="p-eyebrow">Layer 0 · Agent-Agnostic Workflow</div>
            <h1 class="pr-title">Core Principles &amp; Workflow</h1>
            <p class="pr-lead">OwO Harness sits above every coding agent as a pull-only rulebook, skill library, and verification loop. Every visual surface inherits OwO Mux theme tokens with zero MCP chrome overrides.</p>
          </div>
          <div class="pr-hero-actions">
            <a class="p-btn p-btn-primary" href="#doctor">Open Doctor &amp; Setup →</a>
          </div>
        </section>

        <section class="pr-diagrams" aria-label="Architecture and workflow diagrams">
          <article class="pr-diagram-card" data-diagram="workflow">
            <header class="pr-diagram-head">
              <div>
                <h2>Plan → Ticket → Parallel Waves</h2>
                <p>One driver plans and dispatches; isolated subagents build, verify, and open PRs in parallel waves.</p>
              </div>
              <span class="pr-badge">RULE-003 · RULE-053</span>
            </header>
            <div class="pr-svg-wrap">${WORKFLOW_SVG}</div>
          </article>

          <article class="pr-diagram-card" data-diagram="test-tiers">
            <header class="pr-diagram-head">
              <div>
                <h2>4 Test Tiers</h2>
                <p>Fast unit feedback up front, climbing through IPC integration, seeded simulation, and adversarial fuzzing.</p>
              </div>
              <span class="pr-badge">RULE-030 · TDD</span>
            </header>
            <div class="pr-svg-wrap">${TEST_TIERS_SVG}</div>
          </article>

          <article class="pr-diagram-card" data-diagram="architecture">
            <header class="pr-diagram-head">
              <div>
                <h2>Native-First / Walled-Garden</h2>
                <p>Pull-only local files under <code>$OWO_HOME</code> power any coding CLI while OwO Mux owns embedded chrome and theme tokens.</p>
              </div>
              <span class="pr-badge">CHARTER · PILLAR 5–6</span>
            </header>
            <div class="pr-svg-wrap">${ARCH_SVG}</div>
          </article>
        </section>

        <section class="pr-rules" aria-label="Core harness principles">
          <h2 class="p-col-title">Core Harness Principles</h2>
          <div class="pr-rule-grid">
            ${PRINCIPLES.map((item) => `<article class="pr-rule-card">
              <span class="pr-rule-id">${esc(item.rule)}</span>
              <h3>${esc(item.title)}</h3>
              <p>${esc(item.detail)}</p>
            </article>`).join('')}
          </div>
        </section>
      </main>
    </div>`;

    mountHarnessBadge(root.querySelector('.owo-topbar-actions'));
  };

  bridge.subscribe(render);
  render();
};
