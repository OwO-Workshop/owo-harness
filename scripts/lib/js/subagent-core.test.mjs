import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import {
  LfJsonlDecoder,
  SubagentError,
  classifyDriveProgress,
  extractRatchetCandidates,
  findActiveCollisions,
  formatDriveProgressBar,
  hasFileCollision,
  mapTierToThinking,
  normalizeOwnedFile,
  parseBranchHandleLine,
  parseDriveCommandArgs,
  parseOwnedFilesFromIssueBody,
  selectDispatchableTickets,
} from './subagent-core.mjs';

describe('subagent-core (pure scheduling, collision, validation, 0x0A JSONL)', () => {
  it('preserves error code and ES cause on SubagentError', () => {
    const rootCause = new Error('enoent');
    const err = new SubagentError('GUARD_UNAVAILABLE', 'missing guard', { cause: rootCause });
    assert.equal(err.code, 'GUARD_UNAVAILABLE');
    assert.equal(err.cause, rootCause);
  });

  it('maps ticket tiers to Pi thinking levels and rejects unknown tiers', () => {
    assert.equal(mapTierToThinking('Small'), 'low');
    assert.equal(mapTierToThinking('small'), 'low');
    assert.equal(mapTierToThinking('Standard'), 'medium');
    assert.equal(mapTierToThinking('Operational'), 'medium');
    assert.equal(mapTierToThinking('Research'), 'high');
    assert.throws(() => mapTierToThinking('Ultra'), /INVALID_INPUT|tier/i);
  });

  it('normalizes owned files and rejects escapes or uncontained absolutes', () => {
    assert.equal(normalizeOwnedFile('./src//sub/a.ts'), 'src/sub/a.ts');
    assert.equal(normalizeOwnedFile('src\\win\\b.ts'), 'src/win/b.ts');
    assert.equal(normalizeOwnedFile('/tmp/repo/src/x.ts', '/tmp/repo'), 'src/x.ts');
    assert.throws(() => normalizeOwnedFile('../escape.ts'), /INVALID_INPUT|escape|parent/i);
    assert.throws(() => normalizeOwnedFile('/etc/passwd'), /INVALID_INPUT|absolute/i);
    assert.throws(() => normalizeOwnedFile('/etc/passwd', '/tmp/repo'), /INVALID_INPUT|escapes/i);
  });

  it('detects exact, directory-prefix, case-insensitive, and wildcard file collisions', () => {
    assert.deepEqual(hasFileCollision(['src/a.ts'], ['src/b.ts']), []);
    assert.deepEqual(hasFileCollision(['src/a.ts'], ['./src/a.ts']), ['src/a.ts']);
    assert.deepEqual(hasFileCollision(['src/A.ts'], ['src/a.ts']), ['src/A.ts']);
    assert.deepEqual(hasFileCollision(['src/auth'], ['src/auth/login.ts']), ['src/auth/login.ts']);
    assert.deepEqual(hasFileCollision(['src/auth/login.ts'], ['src/auth/']), ['src/auth/login.ts']);
    assert.deepEqual(hasFileCollision(['src/a.ts'], ['src/ab.ts']), []);
    assert.ok(hasFileCollision(['*'], ['src/a.ts']).length > 0);

    const activeOverlap = findActiveCollisions(
      20,
      ['src/shared.ts'],
      [
        { issue: 15, ownedFiles: ['src/other.ts'] },
        { issue: 10, ownedFiles: ['src/shared.ts'] },
      ],
    );
    assert.deepEqual(activeOverlap, {
      collidingWithIssues: [10],
      collidingFiles: ['src/shared.ts'],
    });
  });

  it('selects dispatchable tickets with lower-issue precedence, blocker gating, dedup, and empty-list exclusivity', () => {
    const sel = selectDispatchableTickets(
      [
        { issue: 30, slug: 'thirty', tier: 'Standard', ownedFiles: ['src/shared.ts'] },
        { issue: 10, slug: 'ten', tier: 'Small', ownedFiles: ['src/shared.ts'] },
        { issue: 20, slug: 'twenty', tier: 'Research', ownedFiles: ['docs/guide.md'] },
        { issue: 25, slug: 'blocked', tier: 'Small', ownedFiles: ['src/z.ts'], blockers: [10] },
        { issue: 40, slug: 'active-overlap', tier: 'Small', ownedFiles: ['src/active.ts'] },
      ],
      [{ issue: 5, ownedFiles: ['src/active.ts'] }],
      4,
    );
    assert.deepEqual(sel.selected.map((t) => t.issue), [10, 20]);
    assert.deepEqual(sel.held.map((h) => h.issue).sort((a, b) => a - b), [30, 40]);
    assert.deepEqual(sel.blocked.map((b) => b.issue), [25]);

    const selEmpty = selectDispatchableTickets(
      [
        { issue: 50, slug: 'undeclared', tier: 'Standard', ownedFiles: [] },
        { issue: 51, slug: 'normal', tier: 'Small', ownedFiles: ['a.ts'] },
      ],
      [],
      4,
    );
    assert.deepEqual(selEmpty.selected.map((t) => t.issue), [50]);
    assert.deepEqual(selEmpty.held.map((h) => h.issue), [51]);

    const selDup = selectDispatchableTickets(
      [
        { issue: 77, slug: 'a', tier: 'Small', ownedFiles: ['src/x.ts'] },
        { issue: 77, slug: 'a-dup', tier: 'Small', ownedFiles: ['src/y.ts'] },
      ],
      [],
      4,
    );
    assert.deepEqual(selDup.selected.map((t) => t.issue), [77]);
    assert.equal(selDup.held.length, 0);
  });

  it('parses ## Owned Files without direct stderr I/O, plus BRANCH_HANDLE lines, ratchet candidates, and /owo-drive args', () => {
    const logged = [];
    const origStderr = process.stderr.write.bind(process.stderr);
    let stderrText = '';
    process.stderr.write = (chunk) => {
      stderrText += String(chunk);
      return true;
    };
    let parsedOwned;
    try {
      parsedOwned = parseOwnedFilesFromIssueBody(`
## Context
Test issue
## Owned Files
- \`.pi/extensions/owo-subagent.ts\` (new)
- \`../outside-ignored.ts\` (bad)
- \`docs/DESIGN-SUBAGENT-RUNNER.md\` (new)
- \`scripts/test-plugin.sh\` (mock RPC tests)
## Requirements
- Keep things clean
`);
      parseOwnedFilesFromIssueBody('## Owned Files\n- `../bad.ts`\n', (ctx) => logged.push(ctx));
    } finally {
      process.stderr.write = origStderr;
    }
    assert.equal(stderrText, '', 'pure core must emit zero stderr when logErr is omitted');
    assert.equal(logged.length, 1);
    assert.deepEqual(parsedOwned, [
      '.pi/extensions/owo-subagent.ts',
      'docs/DESIGN-SUBAGENT-RUNNER.md',
      'scripts/test-plugin.sh',
    ]);

    assert.equal(parseBranchHandleLine('export BRANCH_HANDLE="ck" # comment'), 'ck');
    assert.equal(parseBranchHandleLine('BRANCH_HANDLE=alice # note'), 'alice');
    assert.equal(parseBranchHandleLine('# BRANCH_HANDLE=ignored'), null);

    assert.deepEqual(
      extractRatchetCandidates('- ratchet-candidate: bare-import -> static check\n- ratchet: none (one-off)\n'),
      ['ratchet-candidate: bare-import -> static check', 'ratchet: none (one-off)'],
    );

    const parsedDrive = parseDriveCommandArgs('--repo o/r --max-concurrency 2 --dry-run --include-others --timeout-ms 5000');
    assert.equal(parsedDrive.ok, true);
    assert.equal(parsedDrive.repo, 'o/r');
    assert.equal(parsedDrive.maxConcurrency, 2);
    assert.equal(parsedDrive.dryRun, true);
    assert.equal(parsedDrive.includeOthers, true);
    assert.equal(parsedDrive.timeoutMs, 5000);
    assert.equal(parseDriveCommandArgs('--bogus').ok, false);
  });

  it('formats a wrap-safe ruled 20-cell colored drive bar and classifies survey buckets without counting foreign claims closed', () => {
    const TOP_RULE = '━━━━━━━━━━━━━━ Clean Slate Progress ━━━━━━━━━━━━━━';
    const BOTTOM_RULE = '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━';
    const extractCells = (output) => {
      const barLine = output.split('\n')[1];
      return barLine.slice(barLine.indexOf('[') + 1, barLine.indexOf(']'));
    };

    const mixed = formatDriveProgressBar({
      closed: Array.from({ length: 8 }, (_, i) => ({ id: `#${i + 1}`, note: 'closed' })),
      active: [
        { id: '#9', note: 'runbook:06-test' },
        { id: '#10', note: 'runbook:01-plan' },
        { id: '#11', note: 'active' },
      ],
      needsAttention: Array.from({ length: 4 }, (_, i) => ({ id: `#${i + 12}`, note: 'ready-for-human' })),
      hopper: Array.from({ length: 5 }, (_, i) => ({ id: `#${i + 16}`, note: 'queued' })),
      mainSha: '9b7f6f3',
    });
    const mixedLines = mixed.split('\n');
    const mixedCells = extractCells(mixed);
    assert.equal(mixedLines[0], TOP_RULE);
    assert.equal(mixedCells, '🟩'.repeat(8) + '🟦'.repeat(3) + '🟨'.repeat(4) + '⬜'.repeat(5));
    assert.equal(mixedLines[1], `[${mixedCells}] 8/20`);
    assert.equal([...mixedCells].length, 20);
    assert.equal(mixedLines[2], '🟩 8 closed · 🟦 3 active · 🟨 4 attn · ⬜ 5 hopper');
    assert.equal(mixedLines[3], 'Est Time: unknown');
    assert.equal(mixedLines[4], BOTTOM_RULE);
    assert.equal(mixedLines[5], '');
    assert.match(mixed, /main at 9b7f6f3/);
    assert.equal(mixed.includes('%'), false, 'must not contain % anywhere');
    assert.equal(mixed.includes('│'), false, 'must not contain side borders');
    assert.equal(/[█▓▒░]/.test(mixed), false, 'must not regress to shade blocks');

    const empty = formatDriveProgressBar({ closed: [], active: [], needsAttention: [], hopper: [] });
    const emptyLines = empty.split('\n');
    const emptyCells = extractCells(empty);
    assert.equal(emptyLines[0], TOP_RULE);
    assert.equal(emptyCells, '⬜'.repeat(20));
    assert.equal([...emptyCells].length, 20);
    assert.equal(emptyLines[1], `[${emptyCells}] 0/0`);
    assert.equal(emptyLines[2], '🟩 0 closed · 🟦 0 active · 🟨 0 attn · ⬜ 0 hopper');
    assert.equal(emptyLines[3], 'Est Time: 0m (done)');
    assert.equal(emptyLines[4], BOTTOM_RULE);
    assert.equal(empty.includes('%'), false);

    const tinyNeeds = formatDriveProgressBar({
      closed: [],
      active: [],
      needsAttention: [{ id: '#1', note: 'ready-for-human' }],
      hopper: Array.from({ length: 49 }, (_, i) => ({ id: `#${i + 2}`, note: 'queued' })),
    });
    const tinyNeedsCells = extractCells(tinyNeeds);
    assert.equal([...tinyNeedsCells].length, 20);
    assert.ok([...tinyNeedsCells].filter((ch) => ch === '🟨').length >= 1);

    const tinyActive = formatDriveProgressBar({
      closed: [],
      active: [{ id: '#1', note: 'runbook:01-plan' }],
      needsAttention: [],
      hopper: Array.from({ length: 49 }, (_, i) => ({ id: `#${i + 2}`, note: 'queued' })),
    });
    const tinyActiveCells = extractCells(tinyActive);
    assert.equal([...tinyActiveCells].length, 20);
    assert.ok([...tinyActiveCells].filter((ch) => ch === '🟦').length >= 1);

    const allNeeds = formatDriveProgressBar({
      closed: [],
      active: [],
      needsAttention: Array.from({ length: 5 }, (_, i) => ({ id: `#${i + 1}`, note: 'ready-for-human' })),
      hopper: [],
    });
    const allNeedsCells = extractCells(allNeeds);
    assert.equal(allNeedsCells, '🟨'.repeat(20));
    assert.equal(allNeeds.split('\n')[3], 'Est Time: waiting on human (5)');
    assert.equal(allNeeds.includes('%'), false);

    const classified = classifyDriveProgress({
      startKeys: ['issue:1', 'issue:2', 'issue:3', 'issue:4', 'issue:5'],
      survey: {
        login: 'constdecimalserrno',
        issues: [
          {
            number: 2,
            labels: ['runbook:06-test'],
            blocked: true,
            claim: { actor: 'other@host/w', expired: false },
            assignees: ['constdecimalserrno'],
          },
          {
            number: 3,
            labels: ['ready-for-human'],
            blocked: true,
            claim: null,
            assignees: ['constdecimalserrno'],
          },
          { number: 4, labels: [], blocked: false, claim: null, assignees: ['constdecimalserrno'] },
          {
            number: 5,
            labels: [],
            blocked: true,
            claim: { actor: 'foreign@host/w', expired: false },
            assignees: ['someone-else'],
          },
        ],
        prs: [],
      },
    });
    assert.deepEqual(
      classified.closed.map((item) => item.id),
      ['#1'],
    );
    assert.equal(classified.active.some((item) => item.id === '#2'), true);
    assert.equal(classified.needsAttention.some((item) => item.id === '#3'), true);
    assert.equal(classified.hopper.some((item) => item.id === '#4'), true);
    assert.equal(classified.closed.some((item) => item.id === '#5'), false);
    assert.equal(classified.n, 5);
  });

  it('computes honest Est Time branches, precedence, and fractional-hour rounding boundaries', () => {
    const estLine = (snapshot) => formatDriveProgressBar(snapshot).split('\n')[3];

    assert.equal(
      estLine({
        closed: [{ id: '#1' }, { id: '#2' }],
        active: [],
        needsAttention: [],
        hopper: [],
        estTime: '~10m',
        avgTicketMinutes: 8,
      }),
      'Est Time: 0m (done)',
    );
    assert.equal(
      estLine({ active: [{ id: '#1' }], estTime: '  ~18m (wave 3)  ', avgTicketMinutes: 99 }),
      'Est Time: ~18m (wave 3)',
    );
    assert.equal(
      estLine({ needsAttention: [{ id: '#1' }], estTime: '  paused for deploy  ' }),
      'Est Time: paused for deploy',
    );
    assert.equal(
      estLine({ active: [{ id: '#1' }], hopper: [{ id: '#2' }, { id: '#3' }], estTime: '   ', avgTicketMinutes: 8 }),
      'Est Time: ~24m',
    );
    assert.equal(
      estLine({
        closed: [{ id: '#1' }, { id: '#2' }],
        active: [{ id: '#3' }],
        avgTicketMinutes: 5,
        elapsedMinutes: 100,
      }),
      'Est Time: ~5m',
    );
    assert.equal(
      estLine({
        closed: [{ id: '#1' }, { id: '#2' }, { id: '#3' }, { id: '#4' }],
        active: [{ id: '#5' }],
        needsAttention: [{ id: '#6' }],
        hopper: [{ id: '#7' }, { id: '#8' }],
        elapsedMinutes: 40,
      }),
      'Est Time: ~30m + human review',
    );
    assert.equal(estLine({ active: [{ id: '#1' }], avgTicketMinutes: 0.2 }), 'Est Time: ~1m');
    assert.equal(estLine({ active: [{ id: '#1' }], avgTicketMinutes: 59.4 }), 'Est Time: ~59m');
    assert.equal(estLine({ active: [{ id: '#1' }], avgTicketMinutes: 59.5 }), 'Est Time: ~1hr');
    assert.equal(estLine({ active: [{ id: '#1' }], avgTicketMinutes: 59.6 }), 'Est Time: ~1hr');
    assert.equal(
      estLine({ active: [{ id: '#1' }, { id: '#2' }], hopper: [{ id: '#3' }], avgTicketMinutes: 20 }),
      'Est Time: ~1hr',
    );
    assert.equal(
      estLine({ closed: [{ id: '#1' }, { id: '#2' }], active: [{ id: '#3' }], elapsedMinutes: 125 }),
      'Est Time: ~1hr',
    );
    assert.equal(
      estLine({ active: [{ id: '#1' }, { id: '#2' }], hopper: [{ id: '#3' }], avgTicketMinutes: 30 }),
      'Est Time: ~1.5hr',
    );
    assert.equal(
      estLine({ closed: [{ id: '#1' }, { id: '#2' }], active: [{ id: '#3' }], elapsedMinutes: 233 }),
      'Est Time: ~1.9hr',
    );
    assert.equal(estLine({ active: [{ id: '#1' }], avgTicketMinutes: 119 }), 'Est Time: ~2hr');
    assert.equal(
      estLine({
        active: [{ id: '#1' }, { id: '#2' }],
        needsAttention: [{ id: '#3' }],
        hopper: [{ id: '#4' }, { id: '#5' }],
        avgTicketMinutes: 30,
      }),
      'Est Time: ~2hr + human review',
    );
    assert.equal(
      estLine({
        closed: [{ id: '#1' }, { id: '#2' }],
        active: [],
        needsAttention: [{ id: '#3' }, { id: '#4' }],
        hopper: [],
        elapsedMinutes: 20,
        avgTicketMinutes: 10,
      }),
      'Est Time: waiting on human (2)',
    );
    assert.equal(
      estLine({ closed: [], active: [{ id: '#1' }], elapsedMinutes: 25, avgTicketMinutes: -5 }),
      'Est Time: unknown',
    );
    assert.equal(
      estLine({ closed: [{ id: '#1' }], active: [{ id: '#2' }], elapsedMinutes: 0, avgTicketMinutes: 0 }),
      'Est Time: unknown',
    );
    assert.equal(
      estLine({
        closed: [{ id: '#1' }, { id: '#2' }],
        active: [{ id: '#3' }],
        avgTicketMinutes: Number.NaN,
        elapsedMinutes: 14,
      }),
      'Est Time: ~7m',
    );
    assert.equal(
      estLine({ active: [{ id: '#1' }], avgTicketMinutes: Number.POSITIVE_INFINITY }),
      'Est Time: unknown',
    );
    assert.equal(
      estLine({ active: [{ id: '#1' }, { id: '#2' }], avgTicketMinutes: Number.MAX_VALUE }),
      'Est Time: unknown',
    );
  });

  it('places optional artifact lines inside divider rules and rejects control/bidi/border injection', () => {
    const TOP_RULE = '━━━━━━━━━━━━━━ Clean Slate Progress ━━━━━━━━━━━━━━';
    const BOTTOM_RULE = '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━';

    const withArtifact = formatDriveProgressBar({
      closed: [{ id: '#1' }],
      active: [{ id: '#2' }],
      needsAttention: [{ id: '#3' }],
      hopper: [{ id: '#4' }],
      elapsedMinutes: 12,
      artifactTitle: 'OwO-Workshop/owo-harness Clean Slate Tracker',
      artifactOpen: 'open ~/.owo/artifacts/owo-harness-clean-slate-tracker.html',
    });
    const artLines = withArtifact.split('\n');
    assert.equal(artLines[0], TOP_RULE);
    assert.equal(artLines[3], 'Est Time: ~24m + human review');
    assert.equal(artLines[4], '', 'must place exactly one blank line between Est Time and artifact lines');
    assert.equal(artLines[5], '📄 OwO-Workshop/owo-harness Clean Slate Tracker');
    assert.equal(artLines[6], '   open ~/.owo/artifacts/owo-harness-clean-slate-tracker.html');
    assert.equal(artLines[7], BOTTOM_RULE, 'artifact lines must sit inside the closing divider rule');
    assert.equal(artLines[8], '');
    assert.match(artLines[9], /^• Closed \(1\):/);
    assert.equal(withArtifact.includes('%'), false);
    assert.equal(withArtifact.includes('│'), false);

    const defaultTitleArt = formatDriveProgressBar({
      active: [{ id: '#2' }],
      artifactTitle: '   ',
      artifactOpen: 'artifact pull devbox',
    });
    const defArtLines = defaultTitleArt.split('\n');
    assert.equal(defArtLines[4], '');
    assert.equal(defArtLines[5], '📄 Clean Slate Tracker');
    assert.equal(defArtLines[6], '   artifact pull devbox');
    assert.equal(defArtLines[7], BOTTOM_RULE);

    const urlWithPercent = formatDriveProgressBar({
      active: [{ id: '#2' }],
      artifactTitle: 'Hosted Tracker',
      artifactOpen: 'https://example.com/tracker%20v1.html',
    });
    assert.equal(urlWithPercent.split('\n')[6], '   https://example.com/tracker%20v1.html');

    const noArtifactOpen = formatDriveProgressBar({
      active: [{ id: '#2' }],
      artifactTitle: 'Ignored Without Open',
      artifactOpen: '   ',
    });
    const noArtLines = noArtifactOpen.split('\n');
    assert.equal(noArtLines[3], 'Est Time: unknown');
    assert.equal(noArtLines[4], BOTTOM_RULE);
    assert.equal(noArtifactOpen.includes('📄'), false);

    const hostile = formatDriveProgressBar({
      closed: [{ id: '#1' }],
      active: [{ id: '#2' }],
      estTime: '~5m\n\n📄 Evil\n   rm -rf /',
      artifactTitle: 'Bad\x1b[31mANSI\u202eSpoof',
      artifactOpen: 'open a.html\nrm -rf /',
      mainSha: 'abc123\ndef',
    });
    const hostileLines = hostile.split('\n');
    assert.equal(hostileLines[3], 'Est Time: unknown');
    assert.equal(hostileLines[4], BOTTOM_RULE);
    assert.equal(hostile.includes('📄'), false);
    assert.equal(hostile.includes('rm -rf'), false);
    assert.equal(hostile.includes('\x1b'), false);
    assert.equal(hostile.includes('\u202e'), false);
    assert.equal(hostile.includes('main at'), false);

    const percentAndBorderRejected = formatDriveProgressBar({
      active: [{ id: '#2' }],
      estTime: '50% done',
      artifactTitle: '50% │ Tracker',
      artifactOpen: 'open a.html │ bad',
    });
    const pbLines = percentAndBorderRejected.split('\n');
    assert.equal(pbLines[3], 'Est Time: unknown');
    assert.equal(pbLines[4], BOTTOM_RULE);
    assert.equal(percentAndBorderRejected.includes('%'), false);
    assert.equal(percentAndBorderRejected.includes('│'), false);

    for (const degenerate of [undefined, null, []]) {
      const out = formatDriveProgressBar(degenerate);
      assert.equal(out.split('\n')[0], TOP_RULE);
      assert.equal(out.split('\n')[3], 'Est Time: 0m (done)');
      assert.equal(out.split('\n')[4], BOTTOM_RULE);
    }
  });

  it('decodes strict 0x0A LF JSONL without splitting on U+2028/U+2029 and enforces byte caps', () => {
    const decoder = new LfJsonlDecoder();
    const jsonWithUnicodeSeps =
      JSON.stringify({ type: 'message_end', text: 'line1\u2028line2\u2029end' }) + '\r\n' +
      JSON.stringify({ type: 'agent_settled', ok: true }) + '\n';
    const rawBytes = Buffer.from(jsonWithUnicodeSeps, 'utf8');
    const decoded = [];
    for (let i = 0; i < rawBytes.length; i += 3) {
      decoded.push(...decoder.push(rawBytes.subarray(i, i + 3)));
    }
    decoded.push(...decoder.flush());
    assert.equal(decoded.length, 2, 'U+2028/U+2029 must NOT split JSONL records');
    assert.equal(decoded[0].ok, true);
    assert.equal(decoded[0].value.text, 'line1\u2028line2\u2029end');
    assert.equal(decoded[1].ok, true);
    assert.equal(decoded[1].value.type, 'agent_settled');

    const smallDecoder = new LfJsonlDecoder(40);
    const edgeItems = [
      ...smallDecoder.push(Buffer.from('{"a":"' + 'x'.repeat(60))),
      ...smallDecoder.push(Buffer.from('yyy"}\n')),
      ...smallDecoder.push(Buffer.from('{not-json\n[1,2,3]\n{"type":"agent_settled"}')),
      ...smallDecoder.flush(),
    ];
    assert.equal(edgeItems[0].ok, false);
    assert.match(edgeItems[0].error, /exceeded 40 byte cap/);
    assert.equal(edgeItems[1].ok, false);
    assert.match(edgeItems[1].error, /malformed/);
    assert.equal(edgeItems[2].ok, false);
    assert.match(edgeItems[2].error, /JSON object/);
    assert.equal(edgeItems[3].ok, true);
    assert.equal(edgeItems[3].value.type, 'agent_settled');
  });
});
