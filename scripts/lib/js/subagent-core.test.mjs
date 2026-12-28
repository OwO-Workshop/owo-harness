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

  it('formats a 20-cell 4-state drive bar and classifies survey buckets without counting foreign claims closed', () => {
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
    const mixedBar = mixed.split('\n')[0];
    const mixedCells = mixedBar.slice(mixedBar.indexOf('[') + 1, mixedBar.indexOf(']'));
    assert.equal([...mixedCells].length, 20);
    assert.equal([...mixedCells].filter((ch) => ch === '█').length, 8);
    assert.equal([...mixedCells].filter((ch) => ch === '▓').length, 3);
    assert.equal([...mixedCells].filter((ch) => ch === '▒').length, 4);
    assert.equal([...mixedCells].filter((ch) => ch === '░').length, 5);
    assert.match(mixed, /8\/20 \(40%\)/);
    assert.match(mixed, /4 needs attention \(20%\)/);
    assert.match(mixed, /Legend: █ closed/);
    assert.match(mixed, /main at 9b7f6f3/);

    const empty = formatDriveProgressBar({ closed: [], active: [], needsAttention: [], hopper: [] });
    const emptyBar = empty.split('\n')[0];
    const emptyCells = emptyBar.slice(emptyBar.indexOf('[') + 1, emptyBar.indexOf(']'));
    assert.equal([...emptyCells].length, 20);
    assert.match(empty, /0\/0 \(0%\)/);

    const tinyNeeds = formatDriveProgressBar({
      closed: [],
      active: [],
      needsAttention: [{ id: '#1', note: 'ready-for-human' }],
      hopper: Array.from({ length: 49 }, (_, i) => ({ id: `#${i + 2}`, note: 'queued' })),
    });
    const tinyNeedsCells = tinyNeeds.split('\n')[0].slice(
      tinyNeeds.split('\n')[0].indexOf('[') + 1,
      tinyNeeds.split('\n')[0].indexOf(']'),
    );
    assert.equal([...tinyNeedsCells].length, 20);
    assert.ok([...tinyNeedsCells].filter((ch) => ch === '▒').length >= 1);

    const tinyActive = formatDriveProgressBar({
      closed: [],
      active: [{ id: '#1', note: 'runbook:01-plan' }],
      needsAttention: [],
      hopper: Array.from({ length: 49 }, (_, i) => ({ id: `#${i + 2}`, note: 'queued' })),
    });
    const tinyActiveCells = tinyActive.split('\n')[0].slice(
      tinyActive.split('\n')[0].indexOf('[') + 1,
      tinyActive.split('\n')[0].indexOf(']'),
    );
    assert.equal([...tinyActiveCells].length, 20);
    assert.ok([...tinyActiveCells].filter((ch) => ch === '▓').length >= 1);

    const allNeeds = formatDriveProgressBar({
      closed: [],
      active: [],
      needsAttention: Array.from({ length: 5 }, (_, i) => ({ id: `#${i + 1}`, note: 'ready-for-human' })),
      hopper: [],
    });
    const allNeedsCells = allNeeds.split('\n')[0].slice(
      allNeeds.split('\n')[0].indexOf('[') + 1,
      allNeeds.split('\n')[0].indexOf(']'),
    );
    assert.equal([...allNeedsCells].length, 20);
    assert.equal([...allNeedsCells].every((ch) => ch === '▒'), true);
    assert.match(allNeeds, /5 needs attention \(100%\)/);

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
